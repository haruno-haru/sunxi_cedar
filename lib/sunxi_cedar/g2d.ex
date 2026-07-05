defmodule SunxiCedar.G2D do
  @moduledoc """
  Allwinner G2D 2D hardware accelerator interface via Linux kernel `/dev/g2d` UAPI.

  Supports hardware-accelerated solid rectangle fills (`fill_rect/4`), scaling,
  format conversion, rotation, and flipping (`blit/4`), and Porter-Duff alpha
  compositing (`blend/4`).

  All operations pass buffers exclusively via Linux DMA-BUF file descriptors
  (`use_phy_addr = 0, bbuff = 1`) and validate surface dimensions, clipping
  rectangles, and buffer byte sizes before invoking any kernel ioctl.
  """

  import Bitwise

  alias SunxiCedar.G2D.Surface
  alias SunxiCedar.NIF

  @default_path "/dev/g2d"

  @rot_flags %{
    0 => 0x00000000,
    90 => 0x00000100,
    180 => 0x00000200,
    270 => 0x00000300
  }

  @flip_flags %{
    none: 0x00000000,
    horizontal: 0x00001000,
    vertical: 0x00002000,
    rot90_h: 0x00001100,
    rot90_v: 0x00002100
  }

  @blend_modes %{
    clear: 0x01,
    copy: 0x02,
    src: 0x02,
    dst: 0x03,
    src_over: 0x04,
    dst_over: 0x05,
    src_in: 0x06,
    dst_in: 0x07,
    src_out: 0x08,
    dst_out: 0x09,
    src_atop: 0x0A,
    dst_atop: 0x0B,
    xor: 0x0C
  }

  @enforce_keys [:ref, :path]
  defstruct [:ref, :path]

  @type t :: %__MODULE__{
          ref: reference(),
          path: String.t()
        }

  @type rect :: {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()}
  @type rotation :: 0 | 90 | 180 | 270
  @type flip :: :none | :horizontal | :vertical | :rot90_h | :rot90_v
  @type blend_mode ::
          :clear
          | :copy
          | :src
          | :dst
          | :src_over
          | :dst_over
          | :src_in
          | :dst_in
          | :src_out
          | :dst_out
          | :src_atop
          | :dst_atop
          | :xor

  @doc """
  Returns `true` if the G2D character device (default `"/dev/g2d"`) exists and is accessible.
  """
  @spec available?(String.t()) :: boolean()
  def available?(path \\ @default_path) when is_binary(path) do
    NIF.loaded?() and valid_path?(path) and NIF.char_device_available(path)
  end

  @doc """
  Opens the Allwinner G2D device node (default `"/dev/g2d"`), verifying `S_ISCHR`.
  """
  @spec open(String.t()) :: {:ok, t()} | {:error, atom() | {:errno, integer()}}
  def open(path \\ @default_path) do
    if valid_path?(path) do
      case NIF.g2d_open(path) do
        {:ok, ref} -> {:ok, %__MODULE__{ref: ref, path: path}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_path}
    end
  end

  @doc """
  Closes the G2D device descriptor. Safe to call multiple times and safe under concurrent ioctls.
  """
  @spec close(t()) :: :ok | {:error, :unsupported_platform}
  def close(%__MODULE__{ref: ref}), do: NIF.g2d_close(ref)

  @doc """
  Queries the G2D hardware IP revision and SoC chip version (`G2D_CMD_QUERY_VERSION`).
  """
  @spec version(t()) ::
          {:ok, %{g2d_version: non_neg_integer(), chip_version: non_neg_integer()}}
          | {:error, atom() | {:errno, integer()}}
  def version(%__MODULE__{ref: ref}) do
    case NIF.g2d_version(ref) do
      {:ok, {g2d_ver, chip_ver}} ->
        {:ok, %{g2d_version: g2d_ver, chip_version: chip_ver}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Fills a rectangle on `dst_surface` with an ARGB8888 `color_argb` (`0xAARRGGBB`).

  ## Options

    * `:rect` - `{x, y, w, h}` clipping rectangle (defaults to full surface).
    * `:alpha_mode` - Override surface `:alpha_mode` (`:pixel | :global | :mixer`).
    * `:alpha` - Override surface `:alpha` (`0..255`).
  """
  @spec fill_rect(t(), Surface.t(), non_neg_integer(), keyword()) ::
          :ok | {:error, atom() | {:errno, integer()}}
  def fill_rect(%__MODULE__{ref: ref}, %Surface{} = dst, color_argb, opts \\ [])
      when is_list(opts) do
    with true <- Keyword.keyword?(opts) || {:error, :invalid_options},
         :ok <- validate_color(color_argb),
         {:ok, rect} <- resolve_rect(Keyword.get(opts, :rect), dst),
         overrides <- extract_surface_overrides(opts, [:alpha_mode, :alpha]),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, overrides) do
      NIF.g2d_fill_rect(ref, dst_tuple, rect, color_argb)
    end
  end

  @doc """
  Performs a hardware BitBlt from `src_surface` to `dst_surface` with optional
  scaling, color space conversion, rotation, and flipping (`G2D_CMD_BITBLT_H`).

  ## Options

    * `:src_rect` - Source `{x, y, w, h}` rectangle (defaults to full `src_surface`).
    * `:dst_rect` - Destination `{x, y, w, h}` rectangle (defaults to full `dst_surface`).
    * `:rotate` - Rotation in degrees (`0 | 90 | 180 | 270`, default `0`).
    * `:flip` - Flip mode (`:none | :horizontal | :vertical | :rot90_h | :rot90_v`, default `:none`).
    * `:gamut` - Override source/destination color gamut (`:bt601 | :bt709 | :bt2020`).
    * `:color_range` - Override color range (`:full | :limited`).
    * `:alpha_mode` - Override alpha mode (`:pixel | :global | :mixer`).
    * `:alpha` - Override alpha (`0..255`).
  """
  @spec blit(t(), Surface.t(), Surface.t(), keyword()) ::
          :ok | {:error, atom() | {:errno, integer()}}
  def blit(%__MODULE__{ref: ref}, %Surface{} = src, %Surface{} = dst, opts \\ [])
      when is_list(opts) do
    with true <- Keyword.keyword?(opts) || {:error, :invalid_options},
         {:ok, src_rect} <- resolve_rect(Keyword.get(opts, :src_rect), src),
         {:ok, dst_rect} <- resolve_rect(Keyword.get(opts, :dst_rect), dst),
         {:ok, flag_h} <- resolve_blit_flags(opts),
         overrides <- extract_surface_overrides(opts, [:gamut, :color_range, :alpha_mode, :alpha]),
         {:ok, src_tuple} <- Surface.to_nif_tuple(src, overrides),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, overrides) do
      NIF.g2d_blit(ref, src_tuple, dst_tuple, src_rect, dst_rect, flag_h)
    end
  end

  @doc """
  Composites `src_surface` (foreground) onto `dst_surface` (background and output)
  using a Porter-Duff blend mode (`G2D_CMD_BLD_H`).

  ## Options

    * `:mode` - Porter-Duff mode (`:src_over`, `:dst_over`, `:src`, `:dst`, `:clear`,
      `:copy`, `:src_in`, `:dst_in`, `:src_out`, `:dst_out`, `:src_atop`, `:dst_atop`,
      `:xor`; default `:src_over`).
    * `:src_rect` - Source `{x, y, w, h}` rectangle (defaults to full `src_surface`).
    * `:dst_rect` - Destination `{x, y, w, h}` rectangle (defaults to full `dst_surface`).
    * `:alpha` - Override foreground alpha (`0..255`).
    * `:alpha_mode` - Override foreground alpha mode (`:pixel | :global | :mixer`).
  """
  @spec blend(t(), Surface.t(), Surface.t(), keyword()) ::
          :ok | {:error, atom() | {:errno, integer()}}
  def blend(%__MODULE__{ref: ref}, %Surface{} = src, %Surface{} = dst, opts \\ [])
      when is_list(opts) do
    with true <- Keyword.keyword?(opts) || {:error, :invalid_options},
         {:ok, bld_cmd} <- resolve_blend_mode(Keyword.get(opts, :mode, :src_over)),
         {:ok, src_rect} <- resolve_rect(Keyword.get(opts, :src_rect), src),
         {:ok, dst_rect} <- resolve_rect(Keyword.get(opts, :dst_rect), dst),
         src_overrides <- extract_surface_overrides(opts, [:alpha, :alpha_mode]),
         {:ok, src_tuple} <- Surface.to_nif_tuple(src, src_overrides),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, %{}) do
      NIF.g2d_blend(ref, src_tuple, dst_tuple, src_rect, dst_rect, bld_cmd)
    end
  end

  defp valid_path?(path) when is_binary(path) do
    byte_size(path) > 0 and byte_size(path) < 4096 and :binary.match(path, <<0>>) == :nomatch
  end

  defp valid_path?(_), do: false

  defp validate_color(c) when is_integer(c) and c >= 0 and c <= 0xFFFFFFFF, do: :ok
  defp validate_color(_), do: {:error, :invalid_options}

  defp resolve_rect(nil, %Surface{width: w, height: h}), do: {:ok, {0, 0, w, h}}

  defp resolve_rect({x, y, w, h}, %Surface{width: sw, height: sh})
       when is_integer(x) and is_integer(y) and is_integer(w) and is_integer(h) do
    if x >= 0 and y >= 0 and w > 0 and h > 0 and x + w <= sw and y + h <= sh do
      {:ok, {x, y, w, h}}
    else
      {:error, :invalid_rect}
    end
  end

  defp resolve_rect(_, _), do: {:error, :invalid_rect}

  defp resolve_blit_flags(opts) do
    rotate = Keyword.get(opts, :rotate, 0)
    flip = Keyword.get(opts, :flip, :none)

    with {:ok, rot_bits} <- fetch_map(@rot_flags, rotate),
         {:ok, flip_bits} <- fetch_map(@flip_flags, flip) do
      if flip in [:rot90_h, :rot90_v] and rotate != 0 do
        {:error, :invalid_options}
      else
        {:ok, rot_bits ||| flip_bits}
      end
    end
  end

  defp resolve_blend_mode(mode), do: fetch_map(@blend_modes, mode)

  defp fetch_map(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, :invalid_options}
    end
  end

  defp extract_surface_overrides(opts, keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      case Keyword.fetch(opts, key) do
        {:ok, val} -> Map.put(acc, key, val)
        :error -> acc
      end
    end)
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.G2D{path: path}, _opts) do
      concat(["#SunxiCedar.G2D<", path, ">"])
    end
  end
end
