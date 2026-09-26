defmodule SunxiCedar.G2DTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{DmaBuf, Error, G2D}
  alias SunxiCedar.G2D.Surface

  defmodule FakeExternalDmaBuf do
    defstruct [:fd, :size, closed: false]

    def fd(%__MODULE__{closed: true}), do: {:error, :closed}
    def fd(%__MODULE__{fd: fd}), do: {:ok, fd}
  end

  describe "Surface.formats/0, fourcc/1, min_bytes/3,4, and phosphor_planes/1" do
    test "returns sorted formats and DRM FourCC mappings" do
      fmts = Surface.formats()
      assert fmts == Enum.sort(fmts)
      assert :argb8888 in fmts
      assert :nv12 in fmts

      assert {:ok, "AR24"} = Surface.fourcc(:argb8888)
      assert {:ok, "XR24"} = Surface.fourcc(:xrgb8888)
      assert {:ok, "NV12"} = Surface.fourcc(:nv12)
      assert {:ok, "YU12"} = Surface.fourcc(:yuv420p)
      assert {:ok, "YU12"} = Surface.fourcc(:i420)
      assert {:ok, "R8  "} = Surface.fourcc(:y8)

      assert {:error, %Error{reason: :invalid_format, stage: :g2d}} =
               Surface.fourcc(:not_a_format)
    end

    test "computes exact byte sizes with and without plane alignment" do
      assert Surface.min_bytes(:argb8888, 1920, 1080) == {:ok, 1920 * 1080 * 4}
      assert Surface.min_bytes(:rgb888, 640, 480) == {:ok, 640 * 480 * 3}
      assert Surface.min_bytes(:rgb565, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:yuyv, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:nv16, 640, 480) == {:ok, 640 * 480 * 2}
      assert Surface.min_bytes(:nv12, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:nv21, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:yuv420p, 1920, 1080) == {:ok, div(1920 * 1080 * 3, 2)}
      assert Surface.min_bytes(:y8, 100, 50) == {:ok, 100 * 50}

      # With 16-byte plane alignment on 20x12 NV12: Y stride=32, UV stride=32
      assert Surface.min_bytes(:nv12, 20, 12, {16, 16, 0}) == {:ok, 32 * 12 + 32 * 6}
    end

    test "builds Phosphor-compatible plane lists for RGB, NV12, and YUV420P surfaces" do
      {:ok, rgb} = Surface.new(10, :argb8888, 64, 32)
      assert {:ok, "AR24"} = Surface.fourcc(rgb)

      assert {:ok, [%{fd: 10, pitch: 256, offset: 0, modifier: 0}]} =
               Surface.phosphor_planes(rgb)

      {:ok, nv12} = Surface.new(11, :nv12, 20, 12, align: {16, 16, 0})

      assert {:ok,
              [
                %{fd: 11, pitch: 32, offset: 0, modifier: 0},
                %{fd: 11, pitch: 32, offset: 384, modifier: 0}
              ]} = Surface.phosphor_planes(nv12)

      {:ok, i420} = Surface.new(12, :yuv420p, 20, 12)

      assert {:ok,
              [
                %{fd: 12, pitch: 20, offset: 0, modifier: 0},
                %{fd: 12, pitch: 10, offset: 240, modifier: 0},
                %{fd: 12, pitch: 10, offset: 300, modifier: 0}
              ]} = Surface.phosphor_planes(i420)
    end

    test "enforces dimension bounds and YUV subsampling alignment" do
      for {fmt, w, h} <- [
            {:argb8888, 1, 100},
            {:argb8888, 100, 1},
            {:argb8888, 8193, 100},
            {:argb8888, 100, 8193},
            {:nv12, 101, 100},
            {:nv12, 100, 101},
            {:yuv420p, 63, 64},
            {:yuyv, 63, 64}
          ] do
        assert {:error, %Error{reason: :invalid_dimensions, stage: :g2d}} =
                 Surface.min_bytes(fmt, w, h)
      end

      assert Surface.min_bytes(:yuyv, 64, 63) == {:ok, 64 * 63 * 2}

      assert {:error, %Error{reason: :invalid_format, stage: :g2d}} =
               Surface.min_bytes(:not_a_format, 64, 64)
    end
  end

  describe "Surface.new/4,5" do
    test "accepts owned DmaBuf, external fd structs/maps, and raw integer fds" do
      owned = %DmaBuf{ref: make_ref(), size: 64 * 64 * 4}

      assert {:ok,
              %Surface{
                width: 64,
                height: 64,
                format: :argb8888,
                align: {16, 16, 16},
                premultiplied: true
              } = s1} =
               Surface.new(owned, :argb8888, 64, 64,
                 gamut: :bt709,
                 color_range: :limited,
                 alpha: 128,
                 align: 16,
                 premultiplied: true
               )

      assert inspect(s1) =~ "#SunxiCedar.G2D.Surface<64x64 :argb8888, :bt709/:limited>"

      ext_map = %{fd: 12, size: div(64 * 64 * 3, 2)}
      assert {:ok, %Surface{format: :nv12}} = Surface.new(ext_map, :nv12, 64, 64)

      ext_live = %FakeExternalDmaBuf{fd: 14, size: 64 * 64 * 4, closed: false}
      assert {:ok, %Surface{}} = Surface.new(ext_live, :argb8888, 64, 64)

      # Closed external struct implementing fd/1 fails cleanly with :closed
      ext_closed = %FakeExternalDmaBuf{fd: 14, size: 64 * 64 * 4, closed: true}

      assert {:error, %Error{reason: :closed, stage: :g2d}} =
               Surface.new(ext_closed, :argb8888, 64, 64)

      assert {:ok, %Surface{buf: 15}} = Surface.new(15, :rgb565, 32, 32)
    end

    test "rejects undersized buffers, stdio fds, unknown options, and invalid options" do
      too_small = %DmaBuf{ref: make_ref(), size: 100}

      assert {:error, %Error{reason: :buffer_too_small, stage: :g2d}} =
               Surface.new(too_small, :argb8888, 64, 64)

      ext_too_small = %{fd: 9, size: 100}

      assert {:error, %Error{reason: :buffer_too_small, stage: :g2d}} =
               Surface.new(ext_too_small, :nv12, 64, 64)

      for bad_buf <- [-1, 0, 1, 2, :bad] do
        assert {:error, %Error{reason: :invalid_dmabuf, stage: :g2d}} =
                 Surface.new(bad_buf, :argb8888, 64, 64)
      end

      for bad_opts <- [
            [gamut: :srgb],
            [color_range: :wide],
            [alpha: 300],
            [alpha_mode: :invalid],
            [align: 3],
            [premultiplied: :yes],
            [unknown_opt: 123]
          ] do
        assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
                 Surface.new(5, :argb8888, 64, 64, bad_opts)
      end
    end
  end

  describe "G2D validation and platform behavior" do
    test "validates paths, rects, rotator constraints, directional options, and blend rules" do
      assert G2D.available?(:not_a_path) == false
      assert G2D.available?("/tmp/not_g2d") == false

      for bad_path <- ["", "/dev/g2d\0bad", "/tmp/file", "/dev/g2d/../mem"] do
        assert {:error, %Error{reason: :invalid_path, stage: :g2d}} = G2D.open(bad_path)
      end

      fake_g2d = %G2D{ref: make_ref(), path: "/dev/g2d"}
      assert inspect(fake_g2d) == "#SunxiCedar.G2D</dev/g2d>"

      {:ok, rgb64} = Surface.new(5, :argb8888, 64, 64)
      {:ok, rgb_rect} = Surface.new(6, :argb8888, 64, 32)
      {:ok, rgb_rot} = Surface.new(7, :argb8888, 32, 64)
      {:ok, nv12_64} = Surface.new(8, :nv12, 64, 64)

      # Out-of-bounds, negative, too-small, and odd YUV rects
      for bad_rect <- [{60, 0, 10, 10}, {-1, 0, 10, 10}, {0, 0, 0, 10}, {0, 0, 1, 10}] do
        assert {:error, %Error{reason: :invalid_rect, stage: :g2d}} =
                 G2D.fill_rect(fake_g2d, rgb64, 0xFF0000FF, rect: bad_rect)
      end

      assert {:error, %Error{reason: :invalid_rect, stage: :g2d}} =
               G2D.fill_rect(fake_g2d, nv12_64, 0xFF0000FF, rect: {1, 0, 16, 16})

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.fill_rect(fake_g2d, rgb64, -1)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.fill_rect(fake_g2d, rgb64, 0x1_0000_0000)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.fill_rect(fake_g2d, rgb64, 0xFF0000FF, bogus: true)

      # Rotation & flip validation
      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, rotate: 45)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, flip: :rot90_h)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, rotate: 180, flip: :horizontal)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, unknown_opt: true)

      # Hardware rotator format & dimension checks
      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blit(fake_g2d, nv12_64, rgb64, rotate: 90)

      assert {:error, %Error{reason: :invalid_dimensions, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb_rect, rgb_rect, rotate: 90)

      assert {:error, %Error{reason: :invalid_dimensions, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb_rect, rgb_rot, flip: :horizontal)

      # Directional gamut/range + valid 90-degree rotation passes Elixir validation to NIF
      if :os.type() != {:unix, :linux} do
        assert {:error, %Error{reason: :unsupported_platform, stage: :g2d}} =
                 G2D.blit(fake_g2d, nv12_64, rgb64,
                   src_gamut: :bt709,
                   src_color_range: :limited,
                   dst_gamut: :bt601,
                   dst_color_range: :full
                 )

        assert {:error, %Error{reason: :unsupported_platform, stage: :g2d}} =
                 G2D.blit(fake_g2d, rgb_rect, rgb_rot, rotate: 90, flip: :horizontal)
      end

      assert {:error, %Error{reason: :invalid_rect, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, src_rect: {0, 0, 65, 64})

      assert {:error, %Error{reason: :invalid_rect, stage: :g2d}} =
               G2D.blit(fake_g2d, rgb64, rgb64, dst_rect: {0, 10, 64, 60})

      # Blend rules: valid mode, RGB foreground, equal rect sizes, unknown opt check
      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blend(fake_g2d, rgb64, rgb64, mode: :multiply)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blend(fake_g2d, nv12_64, rgb64, mode: :src_over)

      assert {:error, %Error{reason: :invalid_rect, stage: :g2d}} =
               G2D.blend(fake_g2d, rgb64, rgb_rect, mode: :src_over)

      assert {:error, %Error{reason: :invalid_options, stage: :g2d}} =
               G2D.blend(fake_g2d, rgb64, rgb64, bad_key: 1)

      if :os.type() != {:unix, :linux} do
        assert {:error, %Error{reason: :unsupported_platform, stage: :g2d}} =
                 G2D.blend(fake_g2d, rgb64, rgb64, alpha: 128)
      end
    end

    test "returns structured Error on non-Linux or missing /dev/g2d" do
      if :os.type() != {:unix, :linux} do
        assert G2D.available?() == false
        assert {:error, %Error{reason: :unsupported_platform, stage: :g2d}} = G2D.open()

        assert {:error, %Error{reason: :unsupported_platform, stage: :g2d}} =
                 G2D.with_device(fn _ -> :ok end)
      else
        assert {:error, %Error{reason: :enoent, stage: :g2d}} =
                 G2D.open("/dev/g2d_nonexistent_device")
      end
    end
  end
end
