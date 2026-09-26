defmodule SunxiCedar.DmaHeapTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{DmaBuf, DmaHeap, Error, NIF}

  describe "DmaHeap path and size validation" do
    test "resolves /dev/dma_heap/* paths and rejects unsafe or malformed paths" do
      assert {:ok, "/dev/dma_heap/reserved"} = DmaHeap.resolve_path(:reserved)
      assert {:ok, "/dev/dma_heap/system"} = DmaHeap.resolve_path(:system)
      assert {:ok, "/dev/dma_heap/custom"} = DmaHeap.resolve_path("/dev/dma_heap/custom")

      for bad <- [
            "",
            "/dev/dma_heap/",
            "/dev/dma_heap/\0bad",
            "/dev/dma_heap/..",
            "/dev/dma_heap/.",
            "/dev/dma_heap/../tty0",
            "/dev/dma_heap/sub/dev",
            "/tmp/fake_heap",
            :unknown_heap
          ] do
        assert {:error, %Error{reason: :invalid_path, stage: :dma_heap}} =
                 DmaHeap.resolve_path(bad)
      end

      assert {:error, %Error{reason: :invalid_path, stage: :dma_heap}} = DmaHeap.open("")

      assert {:error, %Error{reason: :invalid_path, stage: :dma_heap}} =
               DmaHeap.open("/tmp/not_a_heap")

      assert {:error, %Error{reason: :invalid_path, stage: :dma_heap}} =
               DmaHeap.open(:unknown_heap)
    end

    test "validates allocation size bounds before invoking NIF" do
      fake_heap = %DmaHeap{ref: make_ref(), path: "/dev/dma_heap/reserved"}
      assert inspect(fake_heap) == "#SunxiCedar.DmaHeap</dev/dma_heap/reserved>"

      assert {:error, %Error{reason: :invalid_size, stage: :dma_heap}} =
               DmaHeap.alloc(fake_heap, 0)

      assert {:error, %Error{reason: :invalid_size, stage: :dma_heap}} =
               DmaHeap.alloc(fake_heap, -16)

      assert {:error, %Error{reason: :invalid_size, stage: :dma_heap}} =
               DmaHeap.alloc(fake_heap, DmaHeap.max_alloc_bytes() + 1)

      assert {:error, %Error{reason: :invalid_size, stage: :dma_heap}} =
               DmaHeap.alloc(fake_heap, :bad)
    end

    test "lists heaps and propagates errors cleanly in with_heap/2" do
      assert is_list(DmaHeap.list())

      assert {:error, %Error{stage: :dma_heap}} =
               DmaHeap.with_heap("/dev/dma_heap/nonexistent_test_heap", fn _heap -> :ok end)
    end
  end

  describe "DmaBuf bounds checking, fill patterns, and Inspect" do
    test "enforces overflow-safe offset/length bounds and unambiguous fill patterns" do
      buf = %DmaBuf{ref: make_ref(), size: 1024}
      assert DmaBuf.size(buf) == 1024
      assert inspect(buf) == "#SunxiCedar.DmaBuf<size=1024>"
      refute Map.has_key?(buf, :fd)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.read(buf, -1, 10)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.read(buf, 10, -1)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.read(buf, 1025, 0)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.read(buf, 1000, 25)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.read(buf, 0xFFFF_FFFF_FFFF_FFFF, 1)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.write(buf, -1, <<1, 2>>)

      assert {:error, %Error{reason: :out_of_bounds, stage: :dma_heap}} =
               DmaBuf.write(buf, 1020, <<1, 2, 3, 4, 5>>)

      # Bare integers are rejected to avoid the byte vs u32 ambiguity
      for bad_pat <- [0, 255, 256, -1, 0x1_0000_0000, <<1, 2, 3>>, :invalid] do
        assert {:error, %Error{reason: :invalid_options, stage: :dma_heap}} =
                 DmaBuf.fill(buf, bad_pat)
      end

      assert {:error, %Error{reason: :invalid_options, stage: :dma_heap}} =
               DmaBuf.fill_byte(buf, 256)

      assert {:error, %Error{reason: :invalid_options, stage: :dma_heap}} =
               DmaBuf.fill_byte(buf, -1)

      assert {:error, %Error{reason: :invalid_options, stage: :dma_heap}} =
               DmaBuf.fill_u32(buf, -1)

      assert {:error, %Error{reason: :invalid_options, stage: :dma_heap}} =
               DmaBuf.fill_u32(buf, 0x1_0000_0000)
    end
  end

  describe "NIF platform and Unix credential helpers" do
    test "loads NIF cleanly, reports platform support, and validates peer credentials" do
      assert NIF.loaded?() == true
      assert is_integer(NIF.unix_euid()) and NIF.unix_euid() >= 0

      # Refuse closing stdin/stdout/stderr
      assert {:error, :invalid_fd} = NIF.close_raw_fd(0)
      assert {:error, :invalid_fd} = NIF.close_raw_fd(1)
      assert {:error, :invalid_fd} = NIF.close_raw_fd(2)

      # Verify AF_UNIX peer credentials against a local socketpair
      tmp_dir = Path.join(System.tmp_dir!(), "sc_cred_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      sock_path = Path.join(tmp_dir, "s")

      try do
        {:ok, listen} = :socket.open(:local, :stream, :default)
        {:ok, client} = :socket.open(:local, :stream, :default)

        try do
          :ok = :socket.bind(listen, %{family: :local, path: sock_path})
          :ok = :socket.listen(listen, 1)
          :ok = :socket.connect(client, %{family: :local, path: sock_path})
          {:ok, server} = :socket.accept(listen, 1_000)

          try do
            {:ok, os_fd} = :socket.getopt(server, {:otp, :fd})
            own_pid = :os.getpid() |> List.to_integer()
            own_uid = NIF.unix_euid()
            assert {:ok, {^own_pid, ^own_uid}} = NIF.unix_peer_cred(os_fd)
          after
            :socket.close(server)
          end
        after
          :socket.close(client)
          :socket.close(listen)
        end
      after
        File.rm_rf(tmp_dir)
      end

      if :os.type() != {:unix, :linux} do
        assert NIF.platform_supported() == false
        assert DmaHeap.available?(:reserved) == false

        assert {:error, %Error{reason: :unsupported_platform, stage: :dma_heap}} =
                 DmaHeap.open(:reserved)

        fake_buf = %DmaBuf{ref: make_ref(), size: 64}

        assert {:error, %Error{reason: :unsupported_platform, stage: :dma_heap}} =
                 DmaBuf.with_fd(fake_buf, fn _fd -> :ok end)
      else
        assert NIF.platform_supported() == true

        assert {:error, %Error{reason: :enoent, stage: :dma_heap}} =
                 DmaHeap.open("/dev/dma_heap/nonexistent_heap")
      end
    end
  end
end
