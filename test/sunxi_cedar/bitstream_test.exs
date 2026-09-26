defmodule SunxiCedar.BitStreamTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.BitStream

  describe "split_annex_b/1" do
    test "splits 3-byte and 4-byte Annex-B start codes preserving prefixes" do
      sps = <<0, 0, 0, 1, 0x67, 0x64, 0x00, 0x29>>
      pps = <<0, 0, 1, 0x68, 0xEE, 0x3C>>
      idr = <<0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, 0x00, 0x02>>

      stream = sps <> pps <> idr
      assert BitStream.split_annex_b(stream) == [sps, pps, idr]
    end

    test "ignores leading garbage bytes before first start code and handles empty binary" do
      nal = <<0, 0, 1, 0x41, 0x9A>>
      assert BitStream.split_annex_b(<<0xAA, 0xBB, 0xCC>> <> nal) == [nal]
      assert BitStream.split_annex_b(<<0xAA, 0xBB, 0x00>> <> nal) == [<<0>> <> nal]
      assert BitStream.split_annex_b(<<>>) == []
      assert BitStream.split_annex_b(<<1, 2, 3, 4>>) == []
    end
  end

  describe "split_access_units/2" do
    test "groups H.264 parameter sets with their VCL slice and splits subsequent frames" do
      sps = <<0, 0, 0, 1, 0x67, 0x64, 0x00, 0x29>>
      pps = <<0, 0, 0, 1, 0x68, 0xEE, 0x3C>>
      # first_mb_in_slice = 0 -> MSB is 1 (0x88)
      idr_slice1 = <<0, 0, 0, 1, 0x65, 0x88, 0x01>>
      # second slice of same picture: first_mb_in_slice > 0 -> MSB is 0 (0x40)
      idr_slice2 = <<0, 0, 1, 0x65, 0x40, 0x02>>
      # next frame (P-slice, first_mb_in_slice = 0 -> 0x9A)
      p_frame = <<0, 0, 0, 1, 0x41, 0x9A, 0x03>>
      # AUD-delimited third frame
      aud = <<0, 0, 0, 1, 0x09, 0x30>>
      p_frame2 = <<0, 0, 0, 1, 0x41, 0x9A, 0x04>>

      stream = sps <> pps <> idr_slice1 <> idr_slice2 <> p_frame <> aud <> p_frame2

      assert BitStream.split_access_units(stream, :h264) == [
               sps <> pps <> idr_slice1 <> idr_slice2,
               p_frame,
               aud <> p_frame2
             ]
    end

    test "groups HEVC VPS/SPS/PPS with IDR, keeps SUFFIX_SEI_NUT (40) with its AU, and attaches trailing non-VCL" do
      # HEVC NAL header: type = (byte0 >>> 1) &&& 0x3F
      # VPS=32 -> 0x40, SPS=33 -> 0x42, PPS=34 -> 0x44, PREFIX_SEI=39 -> 0x4E,
      # SUFFIX_SEI=40 -> 0x50, EOS=36 -> 0x48, EOB=37 -> 0x4A,
      # IDR_W_RADL=19 -> 0x26, TRAIL_R=1 -> 0x02
      vps = <<0, 0, 0, 1, 0x40, 0x01, 0xAA>>
      sps = <<0, 0, 0, 1, 0x42, 0x01, 0xBB>>
      pps = <<0, 0, 0, 1, 0x44, 0x01, 0xCC>>
      prefix_sei = <<0, 0, 0, 1, 0x4E, 0x01, 0x05>>
      idr = <<0, 0, 0, 1, 0x26, 0x01, 0x80, 0x11>>
      suffix_sei = <<0, 0, 0, 1, 0x50, 0x01, 0x84, 0x99>>
      trail = <<0, 0, 0, 1, 0x02, 0x01, 0x80, 0x22>>
      eos = <<0, 0, 0, 1, 0x48, 0x01>>
      eob = <<0, 0, 0, 1, 0x4A, 0x01>>
      trailing_aud = <<0, 0, 0, 1, 0x46, 0x01, 0x50>>

      stream =
        vps <>
          sps <> pps <> prefix_sei <> idr <> suffix_sei <> trail <> eos <> eob <> trailing_aud

      assert BitStream.split_access_units(stream, :hevc) == [
               vps <> sps <> pps <> prefix_sei <> idr <> suffix_sei,
               trail <> eos <> eob <> trailing_aud
             ]

      assert BitStream.split_access_units(stream, :h265) == [
               vps <> sps <> pps <> prefix_sei <> idr <> suffix_sei,
               trail <> eos <> eob <> trailing_aud
             ]
    end
  end

  describe "split_jpeg/1" do
    test "splits concatenated JPEG frames while respecting marker lengths and stuffed 0xFF00" do
      # COM marker (0xFF 0xFE) whose body intentionally contains 0xFF 0xD9
      com_seg = <<0xFF, 0xFE, 0x00, 0x06, 0xFF, 0xD9, 0x12, 0x34>>
      # SOS marker (0xFF 0xDA, len=4) + entropy data containing 0xFF 0x00 stuffing + RST0
      sos_seg = <<0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0xAA, 0xFF, 0x00, 0xD9, 0xFF, 0xD0, 0x55>>

      jpeg1 = <<0xFF, 0xD8>> <> com_seg <> sos_seg <> <<0xFF, 0xD9>>
      jpeg2 = <<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x04, 0xAB, 0xCD, 0xFF, 0xD9>>

      assert {:ok, [^jpeg1, ^jpeg2]} = BitStream.split_jpeg(jpeg1 <> jpeg2)
    end

    test "rejects truncated or non-JPEG input" do
      assert {:error, :invalid_bitstream} = BitStream.split_jpeg(<<>>)
      assert {:error, :invalid_bitstream} = BitStream.split_jpeg(<<"not a jpeg">>)

      assert {:error, :invalid_bitstream} =
               BitStream.split_jpeg(<<0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x10>>)

      assert {:error, :invalid_bitstream} =
               BitStream.split_jpeg(<<0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0x01>>)
    end
  end

  describe "parse_ivf/1" do
    test "parses valid VP8 and VP9 IVF streams" do
      vp8_ivf = build_ivf("VP80", 320, 240, 30, 1, [{0, <<1, 2, 3, 4>>}, {1, <<5, 6, 7>>}])

      assert {:ok,
              %{
                codec: :vp8,
                width: 320,
                height: 240,
                fps_num: 30,
                fps_den: 1,
                frames: [
                  %{pts: 0, data: <<1, 2, 3, 4>>},
                  %{pts: 1, data: <<5, 6, 7>>}
                ]
              }} = BitStream.parse_ivf(vp8_ivf)

      vp9_ivf = build_ivf("VP90", 640, 360, 60, 1, [{100, <<9, 8, 7, 6, 5>>}])

      assert {:ok,
              %{
                codec: :vp9,
                width: 640,
                height: 360,
                frames: [%{pts: 100, data: <<9, 8, 7, 6, 5>>}]
              }} = BitStream.parse_ivf(vp9_ivf)
    end

    test "rejects malformed, truncated, odd-dimension, zero-frame, and zero-fps_den IVF inputs" do
      # Bad magic
      assert {:error, :invalid_bitstream} = BitStream.parse_ivf(<<"NOPE", 0::224>>)
      # Unsupported fourcc
      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("AV01", 320, 240, 30, 1, []))

      # Oversized / zero / odd dimensions
      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP90", 9000, 240, 30, 1, []))

      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP90", 0, 240, 30, 1, []))

      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP90", 321, 240, 30, 1, []))

      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP90", 320, 241, 30, 1, []))

      # Zero fps_den
      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP90", 320, 240, 30, 0, [{0, <<1, 2>>}]))

      # Zero-byte frame payload
      assert {:error, :invalid_bitstream} =
               BitStream.parse_ivf(build_ivf("VP80", 320, 240, 30, 1, [{0, <<>>}]))

      # Truncated frame payload
      valid_hdr = build_ivf("VP80", 320, 240, 30, 1, [])
      truncated_frame = valid_hdr <> <<100::little-unsigned-32, 0::little-unsigned-64, 1, 2, 3>>
      assert {:error, :invalid_bitstream} = BitStream.parse_ivf(truncated_frame)
    end
  end

  defp build_ivf(fourcc, w, h, fps_num, fps_den, frames) do
    hdr =
      <<"DKIF", 0::little-unsigned-16, 32::little-unsigned-16, fourcc::binary-size(4),
        w::little-unsigned-16, h::little-unsigned-16, fps_num::little-unsigned-32,
        fps_den::little-unsigned-32, length(frames)::little-unsigned-32, 0::little-unsigned-32>>

    body =
      Enum.map(frames, fn {pts, data} ->
        <<byte_size(data)::little-unsigned-32, pts::little-unsigned-64, data::binary>>
      end)

    IO.iodata_to_binary([hdr | body])
  end
end
