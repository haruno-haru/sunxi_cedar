defmodule SunxiCedar.WorkerCodecTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SunxiCedar.{Decoder, DmaBuf, Encoder, Error, Frame, Packet, Worker}
  alias SunxiCedar.G2D.Surface

  defmodule ClosedExternalDmaBuf do
    defstruct [:fd, :size, closed: true]
    def fd(%__MODULE__{closed: true}), do: {:error, :closed}
    def fd(%__MODULE__{fd: fd}), do: {:ok, fd}
  end

  describe "worker option hardening and missing CedarX libraries" do
    test "supports name: nil, rejects unsafe lib_dir and huge timeouts, and reports unloaded status" do
      spec = SunxiCedar.child_spec(name: nil)
      assert spec.id == SunxiCedar.Worker

      missing = "/nonexistent/cedar_libs"
      assert SunxiCedar.available?(lib_dir: missing) == false

      {:ok, summary} = SunxiCedar.probe(lib_dir: missing)
      assert summary.nif_loaded == true
      assert summary.cedar.loaded == false

      {:ok, worker} = Worker.start_link(name: nil, lib_dir: missing)

      assert {:ok, summary_from_pid} = SunxiCedar.info(worker)
      assert summary_from_pid.cedar.loaded == false

      assert {:ok,
              %{loaded: false, protocol_version: 1, decoder_ready: false, encoder_ready: false}} =
               Worker.ping(worker)

      assert {:ok, %{loaded: false, decoder_ready: false, encoder_ready: false, error: err_msg}} =
               Worker.info(worker)

      assert is_binary(err_msg) and byte_size(err_msg) > 0

      # Timeout cap enforced (<= 86_400_000 ms)
      assert {:error, %Error{reason: :invalid_options, stage: :worker}} =
               Worker.ping(worker, timeout: 86_400_001)

      assert {:error, %Error{reason: :library_not_found}} =
               Decoder.open(worker, codec: :h264)

      assert {:error, %Error{reason: :library_not_found}} =
               Encoder.open(worker, codec: :h264, width: 32, height: 32)

      assert :ok = Worker.stop(worker)

      # Unsafe lib_dir containing ':' or NUL rejected at startup
      Process.flag(:trap_exit, true)
      assert {:error, {:invalid_lib_dir, _}} = Worker.start_link(lib_dir: "/tmp/a:/tmp/b")
      assert {:error, {:invalid_lib_dir, _}} = Worker.start_link(lib_dir: "/tmp/a\0b")
    end
  end

  describe "end-to-end worker against compiled fake_cedar shared library" do
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "sunxi_cedar_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      ext = if :os.type() == {:unix, :darwin}, do: "dylib", else: "so"
      lib_path = Path.join(tmp_dir, "libfake_cedar.#{ext}")
      src_path = Path.expand("../support/fake_cedar.c", __DIR__)

      flags =
        if :os.type() == {:unix, :darwin} do
          [
            "-std=c11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-dynamiclib",
            "-o",
            lib_path,
            src_path
          ]
        else
          [
            "-std=c11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-shared",
            "-fPIC",
            "-o",
            lib_path,
            src_path
          ]
        end

      cc = System.get_env("CC") || "cc"
      {out, status} = System.cmd(cc, flags, stderr_to_stdout: true)
      assert status == 0, "Failed to compile fake_cedar.c: #{out}"

      on_exit(fn -> File.rm_rf(tmp_dir) end)
      %{tmp_dir: tmp_dir, lib_path: lib_path}
    end

    test "decodes all codecs, guards planar pixel format safety, and handles aliases/idempotent close",
         %{lib_path: lib_path} do
      assert SunxiCedar.available?(lib_dir: lib_path) == true

      {:ok, worker} = Worker.start_link(lib_dir: lib_path)

      assert {:ok,
              %{
                loaded: true,
                decoder_ready: true,
                encoder_ready: true,
                dmabuf_ready: true,
                library_path: ^lib_path,
                error: nil
              }} = Worker.info(worker)

      assert {:ok, %{cedar: %{loaded: true, decoder_ready: true}}} = SunxiCedar.info(worker)

      # 1. H.264 streaming decode with :i420 alias, delayed frame on flush, ring wraparound
      {:ok, dec} = Decoder.open(worker, codec: :h264, format: :i420, width: 20, height: 12)
      assert dec.format == :yuv420p
      assert inspect(dec) =~ "#SunxiCedar.Decoder<"

      assert {:ok,
              [%Frame{width: 20, height: 12, format: :yuv420p, pts: 1000, error: false} = f0]} =
               Decoder.push(dec, <<0, 0, 0, 1, 0x65, 0x88, 1, 2, 3, 4, 5, 6>>, pts: 1000)

      assert byte_size(f0.data) == div(20 * 12 * 3, 2)
      assert f0.data == expected_yuv420p_frame(20, 12, 0, 0)
      assert inspect(f0) =~ "#SunxiCedar.Frame<20x12 :yuv420p, pts=1000"

      # Delayed packet emits on flush (exercises VideoStreamDataSize / ValidPictureNum)
      assert {:ok, []} = Decoder.push(dec, <<"DELAY_PKT_DATA">>, pts: 2000)
      assert {:ok, [%Frame{pts: 2000} = f1]} = Decoder.flush(dec)
      assert f1.data == expected_yuv420p_frame(20, 12, 1, ?D)

      # Out-of-range PTS rejected before RPC
      assert {:error, %Error{reason: :invalid_options, stage: :decoder_push}} =
               Decoder.push(dec, <<1, 2, 3>>, pts: 0x8000000000000000)

      # Error propagation from decoder
      assert {:error, %Error{reason: :decode_failed, stage: :decoder_decode, code: -1}} =
               Decoder.push(dec, <<"BAD_PKT">>)

      # Idempotent close on live worker
      assert :ok = Decoder.close(dec)
      assert :ok = Decoder.close(dec)
      assert {:error, %Error{reason: :slot_not_found}} = Decoder.flush(dec)

      # 2. HEVC / VP8 / VP9 requesting :yuv420p use NV12 internally and deinterleave
      #    using padded nLineStride with zero 0xEE stride padding leakage.
      for codec <- [:hevc, :vp8, :vp9] do
        assert :ok =
                 Decoder.with_decoder(
                   worker,
                   [codec: codec, format: :yuv420p, width: 20, height: 12],
                   fn d ->
                     {:ok, [frame]} = Decoder.push(d, <<0x26, 0x01, 0x80, 0x55>>, pts: 42)
                     assert frame.format == :yuv420p
                     assert frame.width == 20 and frame.height == 12
                     assert frame.data == expected_yuv420p_frame(20, 12, 0, 0x26)
                     :ok
                   end
                 )
      end

      # 3. Planar-format safety when deinterleave_nv12 is set (HEVC + :yuv420p receiving a
      #    real CEDAR_PIX_YUV_PLANER_420 frame MUST read planar U/V safely without OOB!)
      Decoder.with_decoder(
        worker,
        [codec: :hevc, format: :yuv420p, width: 20, height: 12],
        fn d ->
          assert {:ok, [%Frame{format: :yuv420p, width: 20, height: 12} = planar_frame]} =
                   Decoder.push(d, <<"FORCE_PLANAR">>, pts: 55)

          assert planar_frame.data == expected_yuv420p_frame(20, 12, 0, ?F)

          # Unsupported pixel format and odd stride rejected cleanly
          assert {:error, %Error{reason: :decode_failed, stage: :decoder_picture}} =
                   Decoder.push(d, <<"BAD_PIXFMT">>)

          assert {:error, %Error{reason: :decode_failed, stage: :decoder_picture}} =
                   Decoder.push(d, <<"ODD_STRIDE">>)
        end
      )

      # 4. Direct NV12 output format also strips padded stride cleanly
      {:ok, d_nv12} = Decoder.open(worker, codec: :hevc, format: :nv12, width: 20, height: 12)
      {:ok, [nv12_frame]} = Decoder.push(d_nv12, <<0x10, 0x20, 0x30>>, pts: 7)
      assert nv12_frame.format == :nv12
      assert nv12_frame.data == expected_nv12_frame(20, 12, 0, 0x10)
      assert :ok = Decoder.close(d_nv12)

      # 5. decode_all/3 across Annex-B H.264, Annex-B HEVC, MJPEG/:jpeg, VP8 IVF, VP9 IVF, and :auto errors
      h264_stream =
        <<0, 0, 0, 1, 0x67, 0x64>> <>
          <<0, 0, 0, 1, 0x68, 0xEE>> <>
          <<0, 0, 0, 1, 0x65, 0x88, 0x01>> <>
          <<0, 0, 0, 1, 0x41, 0x9A, 0x02>>

      assert {:ok, [_, _]} = Decoder.decode_all(worker, h264_stream, codec: :h264)

      hevc_stream =
        <<0, 0, 0, 1, 0x40, 0x01>> <>
          <<0, 0, 0, 1, 0x42, 0x01>> <>
          <<0, 0, 0, 1, 0x26, 0x01, 0x80>> <>
          <<0, 0, 0, 1, 0x02, 0x01, 0x80>>

      assert {:ok, [_, _]} = Decoder.decode_all(worker, hevc_stream, codec: :hevc)

      mjpeg_stream =
        <<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x04, 0x11, 0x22, 0xFF, 0xD9>> <>
          <<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x04, 0x33, 0x44, 0xFF, 0xD9>>

      assert {:ok, [_, _]} = Decoder.decode_all(worker, mjpeg_stream)
      assert {:ok, [_, _]} = Decoder.decode_all(worker, mjpeg_stream, codec: :jpeg)

      vp8_ivf = build_ivf("VP80", 20, 12, [{10, <<1, 2, 3>>}, {20, <<4, 5, 6>>}])
      assert {:ok, [%Frame{pts: 10}, %Frame{pts: 20}]} = Decoder.decode_all(worker, vp8_ivf)

      vp9_ivf = build_ivf("VP90", 20, 12, [{30, <<7, 8, 9>>}])
      assert {:ok, [%Frame{pts: 30}]} = Decoder.decode_all(worker, vp9_ivf, codec: :vp9)

      # :auto distinguishes garbage (:invalid_bitstream) from Annex-B (:invalid_options)
      assert {:error, %Error{reason: :invalid_bitstream}} =
               Decoder.decode_all(worker, <<"not a valid video bitstream">>)

      assert {:error, %Error{reason: :invalid_bitstream}} = Decoder.decode_all(worker, <<>>)

      assert {:error, %Error{reason: :invalid_options}} =
               Decoder.decode_all(worker, h264_stream)

      assert :ok = Worker.stop(worker)
    end

    test "encodes H.264/HEVC/JPEG with QP clamping, %Frame{}/%Surface{}, prepend_header, pool recovery, and SCM_RIGHTS",
         %{tmp_dir: tmp_dir, lib_path: lib_path} do
      {:ok, worker} = Worker.start_link(lib_dir: lib_path, allow_regular_fd: true)

      # Non-16-aligned dimensions (20x18) exercise 16-aligned stride/height16 copying + 0x80 chroma pad check
      w = 20
      h = 18
      raw_nv12 = build_pattern_frame(w, h)

      # 1. QP clamping when qp_init / qp_max are omitted & 4K auto level selection
      assert :ok =
               Encoder.with_encoder(
                 worker,
                 [codec: :h264, width: 32, height: 32, qp_min: 10, qp_max: 25],
                 fn _e -> :ok end
               )

      assert :ok =
               Encoder.with_encoder(
                 worker,
                 [codec: :h264, width: 32, height: 32, qp_min: 50],
                 fn _e -> :ok end
               )

      assert :ok =
               Encoder.with_encoder(
                 worker,
                 [codec: :hevc, width: 2560, height: 1440],
                 fn _e -> :ok end
               )

      # 2. H.264 encoder: SPS/PPS header + prepend_header + %Frame{} input + pool recovery
      {:ok, h264_enc} =
        Encoder.open(worker,
          codec: :h264,
          width: w,
          height: h,
          input_format: :nv12,
          fps: 30,
          bitrate: 1_500_000,
          gop: 10
        )

      assert inspect(h264_enc) =~ "#SunxiCedar.Encoder<"
      sps_pps = Encoder.header(h264_enc)
      assert <<0, 0, 0, 1, 0x67, _::binary>> = sps_pps
      assert Encoder.frame_bytes(h264_enc) == div(w * h * 3, 2)

      assert {:ok, %Packet{codec: :h264, pts: 0, keyframe: true, data: pkt0_data} = pkt0} =
               Encoder.encode(h264_enc, raw_nv12, pts: 0)

      assert inspect(pkt0) =~ "keyframe"
      assert byte_size(pkt0_data) == 14
      assert <<0, 0, 0, 1, 0x65, 0x88, _::binary>> = pkt0_data

      # P-frame does NOT prepend header even when prepend_header: true
      assert {:ok, %Packet{codec: :h264, pts: 33_333, keyframe: false, data: pkt1_data}} =
               Encoder.encode(h264_enc, raw_nv12, pts: 33_333, prepend_header: true)

      assert <<0, 0, 0, 1, 0x41, 0x88, _::binary>> = pkt1_data

      # Keyframe prepends SPS/PPS when prepend_header: true
      assert {:ok, %Packet{codec: :h264, pts: 66_666, keyframe: true, data: pkt2_data}} =
               Encoder.encode(h264_enc, raw_nv12,
                 pts: 66_666,
                 force_keyframe: true,
                 prepend_header: true
               )

      assert pkt2_data == sps_pps <> pkt0_data

      # %Frame{} input inherits frame.pts and validates dimensions/format
      frame_in = %Frame{width: w, height: h, format: :nv12, pts: 77_777, data: raw_nv12}

      assert {:ok, %Packet{codec: :h264, pts: 77_777, keyframe: true, data: ^pkt0_data}} =
               Encoder.encode(h264_enc, frame_in, force_keyframe: true)

      bad_dim_frame = %Frame{
        width: 16,
        height: 16,
        format: :nv12,
        pts: 0,
        data: build_pattern_frame(16, 16)
      }

      assert {:error, %Error{reason: :invalid_dimensions}} =
               Encoder.encode(h264_enc, bad_dim_frame)

      bad_fmt_frame = %Frame{width: w, height: h, format: :yuv420p, pts: 0, data: raw_nv12}
      assert {:error, %Error{reason: :invalid_format}} = Encoder.encode(h264_enc, bad_fmt_frame)

      # Out-of-range PTS rejected
      assert {:error, %Error{reason: :invalid_options}} =
               Encoder.encode(h264_enc, raw_nv12, pts: -0x8000000000000001)

      # Encode failure pool cleanup: fail 3 times in a row (> 2-buffer pool), then succeed!
      fail_frame = <<"FAIL">> <> binary_part(raw_nv12, 4, byte_size(raw_nv12) - 4)

      for _ <- 1..3 do
        assert {:error, %Error{reason: :encode_failed, code: -5}} =
                 Encoder.encode(h264_enc, fail_frame)
      end

      assert {:ok, %Packet{data: ^pkt0_data}} =
               Encoder.encode(h264_enc, raw_nv12, force_keyframe: true)

      # Input size validation
      assert {:error, %Error{reason: :invalid_size}} = Encoder.encode(h264_enc, <<1, 2, 3>>)

      # Closed external struct implementing fd/1 rejected before IPC
      closed_ext = %ClosedExternalDmaBuf{fd: 10, size: byte_size(raw_nv12), closed: true}

      assert {:error, %Error{reason: :closed, stage: :dmabuf}} =
               Encoder.encode(h264_enc, closed_ext)

      # Owned %DmaBuf{} goes through atomic dmabuf_dup_fd path in Worker
      if :os.type() != {:unix, :linux} do
        owned_dmabuf = %DmaBuf{ref: make_ref(), size: byte_size(raw_nv12)}

        assert {:error, %Error{reason: :unsupported_platform, stage: :dmabuf}} =
                 Encoder.encode(h264_enc, owned_dmabuf)
      end

      # 3. SCM_RIGHTS fd-passing encode (direct descriptor, map, and %G2D.Surface{})
      frame_file = Path.join(tmp_dir, "dmabuf_frame.nv12")
      File.write!(frame_file, raw_nv12)
      {:ok, fd_handle} = :file.open(frame_file, [:read, :write, :raw, :binary])

      try do
        raw_fd = find_open_fd!(frame_file)
        frame_sz = byte_size(raw_nv12)

        assert {:ok, %Packet{codec: :h264, pts: 99_999, keyframe: true, data: fd_pkt_data}} =
                 Encoder.encode(h264_enc, {:dmabuf, raw_fd, frame_sz},
                   pts: 99_999,
                   force_keyframe: true
                 )

        assert fd_pkt_data == pkt0_data

        # Map descriptor (like %Phosphor.DmaBuf{}) also works
        assert {:ok, %Packet{codec: :h264, pts: 120_000, keyframe: true, data: ^pkt0_data}} =
                 Encoder.encode(h264_enc, %{fd: raw_fd, size: frame_sz},
                   pts: 120_000,
                   force_keyframe: true
                 )

        # %G2D.Surface{} input works seamlessly
        {:ok, nv12_surf} = Surface.new(%{fd: raw_fd, size: frame_sz}, :nv12, w, h)

        assert {:ok, %Packet{codec: :h264, pts: 130_000, keyframe: true, data: ^pkt0_data}} =
                 Encoder.encode(h264_enc, nv12_surf, pts: 130_000, force_keyframe: true)

        # Aligned surface rejected by encoder (requires packed layout)
        {:ok, aligned_surf} = Surface.new(raw_fd, :nv12, w, h, align: {16, 16, 0})

        assert {:error, %Error{reason: :invalid_surface}} =
                 Encoder.encode(h264_enc, aligned_surf)

        # Declared size exceeding real fd size rejected without desyncing socket
        assert {:error, %Error{reason: :invalid_size}} =
                 Encoder.encode(h264_enc, {:dmabuf, raw_fd, frame_sz + 4096})

        # Invalid fd rejected cleanly by sendmsg without desyncing worker
        assert {:error, %Error{reason: :dmabuf_failed}} =
                 Encoder.encode(h264_enc, {:dmabuf, 999_999, frame_sz})

        # Subsequent fd-passing encode still succeeds cleanly!
        assert {:ok, %Packet{data: ^pkt0_data}} =
                 Encoder.encode(h264_enc, {:dmabuf, raw_fd, frame_sz}, force_keyframe: true)
      after
        :file.close(fd_handle)
      end

      # Idempotent close
      assert :ok = Encoder.close(h264_enc)
      assert :ok = Encoder.close(h264_enc)

      # 4. HEVC encoder with YUV420P planar input format
      {:ok, hevc_enc} =
        Encoder.open(worker, codec: :hevc, width: w, height: h, input_format: :yuv420p)

      assert <<0, 0, 0, 1, 0x40, _::binary>> = Encoder.header(hevc_enc)

      assert {:ok,
              %Packet{codec: :hevc, keyframe: true, data: <<0, 0, 0, 1, 0x26, 0x01, _::binary>>}} =
               Encoder.encode(hevc_enc, raw_nv12, pts: 10)

      assert :ok = Encoder.close(hevc_enc)

      # 5. JPEG encoder & one-shot encode_jpeg/3 helper
      {:ok, jpeg_enc} =
        Encoder.open(worker, codec: :jpeg, width: w, height: h, input_format: :nv12, quality: 92)

      assert Encoder.header(jpeg_enc) == <<>>

      assert {:ok, %Packet{codec: :jpeg, keyframe: true, data: jpeg_bytes}} =
               Encoder.encode(jpeg_enc, raw_nv12, pts: 5)

      assert <<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x0A, 92, _::binary>> = jpeg_bytes
      assert binary_part(jpeg_bytes, byte_size(jpeg_bytes) - 2, 2) == <<0xFF, 0xD9>>
      assert :ok = Encoder.close(jpeg_enc)

      assert {:ok, one_shot_jpeg} = Encoder.encode_jpeg(worker, frame_in, quality: 88)
      assert <<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x0A, 88, _::binary>> = one_shot_jpeg
      assert binary_part(one_shot_jpeg, byte_size(one_shot_jpeg) - 2, 2) == <<0xFF, 0xD9>>

      assert :ok = Worker.stop(worker)
    end

    test "loads CedarX libraries from a directory containing standard .so filenames and supports concurrent slots",
         %{tmp_dir: tmp_dir, lib_path: lib_path} do
      dir = Path.join(tmp_dir, "cedar_so_dir")
      File.mkdir_p!(dir)
      File.cp!(lib_path, Path.join(dir, "libMemAdapter.so"))
      File.cp!(lib_path, Path.join(dir, "libvdecoder.so"))
      File.cp!(lib_path, Path.join(dir, "libvencoder.so"))

      {:ok, worker} = Worker.start_link(lib_dir: dir)

      assert {:ok, %{loaded: true, decoder_ready: true, encoder_ready: true, library_path: ^dir}} =
               Worker.info(worker)

      {:ok, d1} = Decoder.open(worker, codec: :h264, width: 16, height: 16)
      {:ok, d2} = Decoder.open(worker, codec: :hevc, width: 16, height: 16)
      {:ok, e1} = Encoder.open(worker, codec: :h264, width: 16, height: 16)
      {:ok, e2} = Encoder.open(worker, codec: :jpeg, width: 16, height: 16)

      assert d1.id != d2.id
      assert e1.id != e2.id

      assert {:ok, [%Frame{}]} = Decoder.push(d1, <<0, 0, 0, 1, 0x65>>)
      assert {:ok, [%Frame{}]} = Decoder.push(d2, <<0, 0, 0, 1, 0x26>>)
      raw = build_pattern_frame(16, 16)
      assert {:ok, %Packet{codec: :h264}} = Encoder.encode(e1, raw)
      assert {:ok, %Packet{codec: :jpeg}} = Encoder.encode(e2, raw)

      # Stop worker with open slots to verify clean shutdown teardown
      assert :ok = Worker.stop(worker)
    end

    test "recovers from OS worker kill -9 under Supervisor and rejects stale handles",
         %{lib_path: lib_path} do
      name = :"sunxi_cedar_sup_worker_#{System.unique_integer([:positive])}"

      {:ok, sup} =
        Supervisor.start_link(
          [{SunxiCedar, name: name, lib_dir: lib_path}],
          strategy: :one_for_one
        )

      {:ok, old_dec} = Decoder.open(name, codec: :h264, width: 20, height: 18)
      {:ok, old_enc} = Encoder.open(name, codec: :h264, width: 20, height: 18)

      pid_before = Process.whereis(name)
      %{os_pid: os_pid} = :sys.get_state(pid_before)
      assert is_integer(os_pid) and os_pid > 0

      capture_log(fn ->
        {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
        wait_for_restart(name, pid_before, 80)
      end)

      # Old handles from crashed worker MUST fail cleanly with :stale_handle
      assert {:error, %Error{reason: :stale_handle}} = Decoder.push(old_dec, <<1, 2, 3, 4>>)
      assert {:error, %Error{reason: :stale_handle}} = Decoder.flush(old_dec)
      assert {:error, %Error{reason: :stale_handle}} = Decoder.close(old_dec)

      assert {:error, %Error{reason: :stale_handle}} =
               Encoder.encode(old_enc, build_pattern_frame(20, 18))

      assert {:error, %Error{reason: :stale_handle}} = Encoder.close(old_enc)

      # New handles on restarted worker work immediately
      {:ok, new_dec} = Decoder.open(name, codec: :hevc, width: 20, height: 12)
      assert {:ok, [%Frame{}]} = Decoder.push(new_dec, <<0x26, 0x01, 0x80>>)
      assert :ok = Decoder.close(new_dec)

      Supervisor.stop(sup)
    end

    test "restarts cleanly on SCM_RIGHTS framing desync (:dmabuf_desync)",
         %{tmp_dir: tmp_dir, lib_path: lib_path} do
      name = :"sunxi_cedar_desync_worker_#{System.unique_integer([:positive])}"

      {:ok, sup} =
        Supervisor.start_link(
          [{SunxiCedar, name: name, lib_dir: lib_path, allow_regular_fd: true}],
          strategy: :one_for_one
        )

      {:ok, enc} = Encoder.open(name, codec: :h264, width: 16, height: 16)
      pid_before = Process.whereis(name)

      raw = build_pattern_frame(16, 16)
      frame_file = Path.join(tmp_dir, "desync_frame.nv12")
      File.write!(frame_file, raw)
      {:ok, fd_handle} = :file.open(frame_file, [:read, :write, :raw, :binary])

      try do
        raw_fd = find_open_fd!(frame_file)
        # Establish fd_sock via one normal encode first
        assert {:ok, %Packet{}} = Encoder.encode(enc, {:dmabuf, raw_fd, byte_size(raw)})

        %{fd_sock: fd_sock} = :sys.get_state(pid_before)
        assert fd_sock != nil

        capture_log(fn ->
          # Inject corrupt framing (4 bytes with wrong req_id and zero fds) directly on fd_sock
          :ok = :socket.send(fd_sock, <<0xDE, 0xAD, 0xBE, 0xEF>>)

          assert {:error, %Error{reason: :dmabuf_desync, stage: :dmabuf}} =
                   Encoder.encode(enc, {:dmabuf, raw_fd, byte_size(raw)})

          wait_for_restart(name, pid_before, 80)
        end)

        # Restarted worker is healthy and rejects old handle as :stale_handle
        assert {:error, %Error{reason: :stale_handle}} = Encoder.encode(enc, raw)
        assert {:ok, %{loaded: false}} = Worker.ping(name)
        assert {:ok, %{loaded: true}} = Worker.info(name)
      after
        :file.close(fd_handle)
        Supervisor.stop(sup)
      end
    end

    test "rejects rogue peer connecting to fd socket with wrong OS PID", %{tmp_dir: tmp_dir} do
      script_path = Path.join(tmp_dir, "idle_worker.sh")

      File.write!(script_path, """
      #!/bin/sh
      while true; do
        sleep 1
      done
      """)

      File.chmod!(script_path, 0o755)

      {:ok, worker} = Worker.start_link(worker_executable: script_path)

      try do
        state = :sys.get_state(worker)
        assert is_binary(state.fd_sock_path)
        assert state.fd_sock == nil

        # Connect from BEAM's own PID (which != worker's os_pid); worker MUST reject it!
        {:ok, rogue} =
          case :socket.open(:local, :seqpacket, :default) do
            {:ok, sock} -> {:ok, sock}
            {:error, _} -> :socket.open(:local, :stream, :default)
          end

        try do
          :ok = :socket.connect(rogue, %{family: :local, path: state.fd_sock_path})
          Process.sleep(50)
          state_after = :sys.get_state(worker)
          assert state_after.fd_sock == nil
        after
          :socket.close(rogue)
        end
      after
        Worker.stop(worker)
      end
    end

    test "escalates SIGTERM to SIGKILL on a hung worker process", %{tmp_dir: tmp_dir} do
      Process.flag(:trap_exit, true)
      script_path = Path.join(tmp_dir, "hung_cedar_worker.sh")
      pid_file = Path.join(tmp_dir, "hung_cedar.pid")

      File.write!(script_path, """
      #!/bin/sh
      trap '' TERM
      echo $$ > "#{pid_file}"
      while true; do
        sleep 1
      done
      """)

      File.chmod!(script_path, 0o755)

      capture_log(fn ->
        {:ok, pid} = Worker.start_link(worker_executable: script_path, request_timeout: 150)
        wait_for_file(pid_file, 40)
        hung_os_pid = pid_file |> File.read!() |> String.trim()

        assert {:error, %Error{reason: :timeout}} = Worker.ping(pid)
        assert_receive {:EXIT, ^pid, :port_timeout}, 2_000

        Process.sleep(60)
        {_, status} = System.cmd("kill", ["-0", hung_os_pid], stderr_to_stdout: true)
        assert status != 0
      end)
    end
  end

  # Test data helpers

  defp expected_yuv420p_frame(w, h, seq, first_byte) do
    y_plane =
      for y <- 0..(h - 1), x <- 0..(w - 1), into: <<>> do
        <<rem(x + y * 3 + seq * 7 + first_byte, 256)>>
      end

    cw = div(w, 2)
    ch = div(h, 2)

    u_plane =
      for y <- 0..(ch - 1), x <- 0..(cw - 1), into: <<>> do
        <<rem(0x40 + x + y * 2 + seq, 256)>>
      end

    v_plane =
      for y <- 0..(ch - 1), x <- 0..(cw - 1), into: <<>> do
        <<rem(0xA0 + x * 2 + y + seq, 256)>>
      end

    y_plane <> u_plane <> v_plane
  end

  defp expected_nv12_frame(w, h, seq, first_byte) do
    y_plane =
      for y <- 0..(h - 1), x <- 0..(w - 1), into: <<>> do
        <<rem(x + y * 3 + seq * 7 + first_byte, 256)>>
      end

    cw = div(w, 2)
    ch = div(h, 2)

    uv_plane =
      for y <- 0..(ch - 1), x <- 0..(cw - 1), into: <<>> do
        <<rem(0x40 + x + y * 2 + seq, 256), rem(0xA0 + x * 2 + y + seq, 256)>>
      end

    y_plane <> uv_plane
  end

  defp build_pattern_frame(w, h) do
    total = div(w * h * 3, 2)
    for i <- 0..(total - 1), into: <<>>, do: <<rem(i * 13 + 7, 256)>>
  end

  defp build_ivf(fourcc, w, h, frames) do
    hdr =
      <<"DKIF", 0::little-unsigned-16, 32::little-unsigned-16, fourcc::binary-size(4),
        w::little-unsigned-16, h::little-unsigned-16, 30::little-unsigned-32,
        1::little-unsigned-32, length(frames)::little-unsigned-32, 0::little-unsigned-32>>

    body =
      Enum.map(frames, fn {pts, data} ->
        <<byte_size(data)::little-unsigned-32, pts::little-unsigned-64, data::binary>>
      end)

    IO.iodata_to_binary([hdr | body])
  end

  defp find_open_fd!(target_path) do
    if :os.type() == {:unix, :linux} do
      File.ls!("/proc/self/fd")
      |> Enum.find_value(fn entry ->
        case File.read_link("/proc/self/fd/#{entry}") do
          {:ok, ^target_path} -> String.to_integer(entry)
          _ -> nil
        end
      end) || raise "Could not locate open fd for #{target_path}"
    else
      # macOS: resolve /var -> /private/var or /tmp -> /private/tmp via basename/suffix match
      pid = List.to_string(:os.getpid())
      {out, 0} = System.cmd("lsof", ["-n", "-P", "-p", pid, "-F", "fn"])
      canonical = resolve_macos_realpath(target_path)

      out
      |> String.split("\n", trim: true)
      |> parse_lsof_fd(nil, canonical, target_path) ||
        raise "Could not locate open fd for #{target_path} in lsof output"
    end
  end

  defp resolve_macos_realpath(path) do
    case System.cmd("python3", ["-c", "import os,sys; print(os.path.realpath(sys.argv[1]))", path]) do
      {real, 0} -> String.trim(real)
      _ -> path
    end
  end

  defp parse_lsof_fd([], _cur_fd, _canonical, _raw), do: nil

  defp parse_lsof_fd(["f" <> fd_str | rest], _cur_fd, canonical, raw) do
    cur_fd =
      case Integer.parse(fd_str) do
        {n, ""} -> n
        _ -> nil
      end

    parse_lsof_fd(rest, cur_fd, canonical, raw)
  end

  defp parse_lsof_fd(["n" <> name | rest], cur_fd, canonical, raw) do
    if is_integer(cur_fd) and (name == canonical or name == raw) do
      cur_fd
    else
      parse_lsof_fd(rest, cur_fd, canonical, raw)
    end
  end

  defp parse_lsof_fd([_ | rest], cur_fd, canonical, raw) do
    parse_lsof_fd(rest, cur_fd, canonical, raw)
  end

  defp wait_for_restart(_name, _old_pid, 0), do: flunk("worker did not restart")

  defp wait_for_restart(name, old_pid, tries) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        :ok

      _ ->
        Process.sleep(15)
        wait_for_restart(name, old_pid, tries - 1)
    end
  end

  defp wait_for_file(_path, 0), do: flunk("pid file did not appear")

  defp wait_for_file(path, tries) do
    if File.regular?(path) and byte_size(File.read!(path)) > 0 do
      :ok
    else
      Process.sleep(20)
      wait_for_file(path, tries - 1)
    end
  end
end
