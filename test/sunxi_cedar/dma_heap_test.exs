defmodule SunxiCedar.DmaHeapTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{DmaBuf, DmaHeap, NIF}

  describe "DmaHeap path and size validation" do
    test "resolves shorthands and rejects malformed paths" do
      assert {:ok, "/dev/dma_heap/reserved"} = DmaHeap.resolve_path(:reserved)
      assert {:ok, "/dev/dma_heap/system"} = DmaHeap.resolve_path(:system)
      assert {:ok, "/dev/dma_heap/custom"} = DmaHeap.resolve_path("/dev/dma_heap/custom")

      assert {:error, :invalid_path} = DmaHeap.resolve_path("")
      assert {:error, :invalid_path} = DmaHeap.resolve_path("/dev/dma_heap/\0bad")
      assert {:error, :invalid_path} = DmaHeap.resolve_path(:unknown_heap)
      assert {:error, :invalid_path} = DmaHeap.open("")
      assert {:error, :invalid_path} = DmaHeap.open(:unknown_heap)
    end

    test "validates allocation size bounds before invoking NIF" do
      fake_heap = %DmaHeap{ref: make_ref(), path: "/dev/dma_heap/reserved"}
      assert inspect(fake_heap) == "#SunxiCedar.DmaHeap</dev/dma_heap/reserved>"

      assert {:error, :invalid_size} = DmaHeap.alloc(fake_heap, 0)
      assert {:error, :invalid_size} = DmaHeap.alloc(fake_heap, -16)
      assert {:error, :invalid_size} = DmaHeap.alloc(fake_heap, DmaHeap.max_alloc_bytes() + 1)
      assert {:error, :invalid_size} = DmaHeap.alloc(fake_heap, :bad)
    end
  end

  describe "DmaBuf bounds checking and Inspect" do
    test "enforces overflow-safe offset/length bounds and valid fill patterns" do
      buf = %DmaBuf{ref: make_ref(), fd: 9, size: 1024}
      assert DmaBuf.size(buf) == 1024
      assert inspect(buf) == "#SunxiCedar.DmaBuf<fd=9, size=1024>"

      assert {:error, :out_of_bounds} = DmaBuf.read(buf, -1, 10)
      assert {:error, :out_of_bounds} = DmaBuf.read(buf, 10, -1)
      assert {:error, :out_of_bounds} = DmaBuf.read(buf, 1025, 0)
      assert {:error, :out_of_bounds} = DmaBuf.read(buf, 1000, 25)
      assert {:error, :out_of_bounds} = DmaBuf.read(buf, 0xFFFF_FFFF_FFFF_FFFF, 1)

      assert {:error, :out_of_bounds} = DmaBuf.write(buf, -1, <<1, 2>>)
      assert {:error, :out_of_bounds} = DmaBuf.write(buf, 1020, <<1, 2, 3, 4, 5>>)
      assert {:error, :invalid_options} = DmaBuf.fill(buf, -1)
      assert {:error, :invalid_options} = DmaBuf.fill(buf, 0x1_0000_0000)
      assert {:error, :invalid_options} = DmaBuf.fill(buf, <<1, 2, 3>>)
      assert {:error, :invalid_options} = DmaBuf.fill(buf, :invalid)
    end
  end

  describe "NIF platform behavior" do
    test "loads NIF cleanly and reports platform support accurately" do
      assert NIF.loaded?() == true

      if :os.type() != {:unix, :linux} do
        assert NIF.platform_supported() == false
        assert DmaHeap.available?(:reserved) == false
        assert {:error, :unsupported_platform} = DmaHeap.open(:reserved)
      else
        assert NIF.platform_supported() == true
        assert {:error, :enoent} = DmaHeap.open("/dev/dma_heap/nonexistent_heap")
        tmp = Path.join(System.tmp_dir!(), "heap_not_chr_#{System.unique_integer([:positive])}")
        File.write!(tmp, "x")
        on_exit(fn -> File.rm(tmp) end)
        assert {:error, :not_char_device} = DmaHeap.open(tmp)
      end
    end
  end
end
