defmodule SunxiCedar.G2DTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{DmaBuf, G2D}
  alias SunxiCedar.G2D.Surface

  describe "Surface.min_bytes/3" do
    test "computes exact byte sizes across RGB, YUV422, YUV420, and Y8 formats" do
      assert Surface.min_bytes(:argb8888, 1920, 1080) == {:ok, 1920 * 1080 * 4}
      assert Surface.min_bytes(:rgb888, 640, 480) == {:ok, 640 * 480 * 3}
      assert Surface.min_bytes(:rgb565, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:yuyv, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:nv16, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:nv12, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:nv21, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:yuv420p, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:y8, 100, 50) == {:ok, 100 * 50}
    end

    test "enforces dimension bounds and YUV subsampling alignment" do
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:argb8888, 1, 100)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:argb8888, 100, 1)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:argb8888, 8193, 100)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:argb8888, 100, 8193)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:nv12, 101, 100)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:nv12, 100, 101)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:yuv420p, 63, 64)
      assert {:error, :invalid_dimensions} = Surface.min_bytes(:yuyv, 63, 64)
      assert Surface.min_bytes(:yuyv, 64, 63) == {:ok, 64 * 63 * 2}
      assert {:error, :invalid_format} = Surface.min_bytes(:not_a_format, 64, 64)
    end
  end

  describe "Surface.new/4,5" do
    test "accepts owned DmaBuf, external fd maps, and raw integer fds" do
      owned = %DmaBuf{ref: make_ref(), fd: 7, size: 64 * 64 * 4}

      assert {:ok, %Surface{width: 64, height: 64, format: :argb8888} = s1} =
               Surface.new(owned, :argb8888, 64, 64,
                 gamut: :bt709,
                 color_range: :limited,
                 alpha: 128
               )

      assert inspect(s1) =~ "#SunxiCedar.G2D.Surface<64x64 :argb8888, :bt709/:limited>"

      ext_map = %{fd: 12, size: div(64 * 64 * 3, 2)}
      assert {:ok, %Surface{format: :nv12}} = Surface.new(ext_map, :nv12, 64, 64)

      assert {:ok, %Surface{buf: 15}} = Surface.new(15, :rgb565, 32, 32)
    end

    test "rejects undersized buffers and invalid options" do
      too_small = %DmaBuf{ref: make_ref(), fd: 7, size: 100}
      assert {:error, :buffer_too_small} = Surface.new(too_small, :argb8888, 64, 64)

      ext_too_small = %{fd: 9, size: 100}
      assert {:error, :buffer_too_small} = Surface.new(ext_too_small, :nv12, 64, 64)

      assert {:error, :invalid_dmabuf} = Surface.new(-1, :argb8888, 64, 64)
      assert {:error, :invalid_dmabuf} = Surface.new(:bad, :argb8888, 64, 64)
      assert {:error, :invalid_options} = Surface.new(5, :argb8888, 64, 64, gamut: :srgb)
      assert {:error, :invalid_options} = Surface.new(5, :argb8888, 64, 64, color_range: :wide)
      assert {:error, :invalid_options} = Surface.new(5, :argb8888, 64, 64, alpha: 300)
      assert {:error, :invalid_options} = Surface.new(5, :argb8888, 64, 64, alpha_mode: :invalid)
    end
  end

  describe "G2D validation and platform behavior" do
    test "validates paths, rects, rotation/flip combinations, and blend modes before NIF calls" do
      assert {:error, :invalid_path} = G2D.open("")
      assert {:error, :invalid_path} = G2D.open("/dev/g2d\0bad")

      fake_g2d = %G2D{ref: make_ref(), path: "/dev/g2d"}
      assert inspect(fake_g2d) == "#SunxiCedar.G2D</dev/g2d>"

      {:ok, surf} = Surface.new(5, :argb8888, 64, 64)

      # Out-of-bounds and negative rects
      assert {:error, :invalid_rect} =
               G2D.fill_rect(fake_g2d, surf, 0xFF0000FF, rect: {60, 0, 10, 10})

      assert {:error, :invalid_rect} =
               G2D.fill_rect(fake_g2d, surf, 0xFF0000FF, rect: {-1, 0, 10, 10})

      assert {:error, :invalid_rect} =
               G2D.fill_rect(fake_g2d, surf, 0xFF0000FF, rect: {0, 0, 0, 10})

      assert {:error, :invalid_options} = G2D.fill_rect(fake_g2d, surf, -1)
      assert {:error, :invalid_options} = G2D.fill_rect(fake_g2d, surf, 0x1_0000_0000)

      # Conflicting rotation + rot90_h flip
      assert {:error, :invalid_options} = G2D.blit(fake_g2d, surf, surf, rotate: 45)
      assert {:error, :invalid_options} = G2D.blit(fake_g2d, surf, surf, flip: :diagonal)

      assert {:error, :invalid_options} =
               G2D.blit(fake_g2d, surf, surf, rotate: 90, flip: :rot90_h)

      assert {:error, :invalid_rect} = G2D.blit(fake_g2d, surf, surf, src_rect: {0, 0, 65, 64})
      assert {:error, :invalid_rect} = G2D.blit(fake_g2d, surf, surf, dst_rect: {0, 10, 64, 60})

      # Invalid blend mode
      assert {:error, :invalid_options} = G2D.blend(fake_g2d, surf, surf, mode: :multiply)
    end

    test "returns clean error on non-Linux or missing /dev/g2d" do
      if :os.type() != {:unix, :linux} do
        assert G2D.available?() == false
        assert {:error, :unsupported_platform} = G2D.open()
      else
        assert {:error, :enoent} = G2D.open("/dev/sunxi_g2d_nonexistent_device")
        # Regular file is rejected by S_ISCHR check
        tmp = Path.join(System.tmp_dir!(), "g2d_not_chr_#{System.unique_integer([:positive])}")
        File.write!(tmp, "x")
        on_exit(fn -> File.rm(tmp) end)
        assert {:error, :not_char_device} = G2D.open(tmp)
      end
    end
  end
end
