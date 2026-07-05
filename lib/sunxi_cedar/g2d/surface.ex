defmodule SunxiCedar.G2D.Surface do
  @moduledoc """
  Validated 2D surface descriptor for `SunxiCedar.G2D` operations.

  Wraps either a `%SunxiCedar.DmaBuf{}` (which pins its internal `active_ops`
  refcount across the G2D ioctl) or an external Linux DMA-BUF file descriptor
  (an integer fd or any struct/map with `:fd`, such as `%Phosphor.DmaBuf{}`).
  """

  alias SunxiCedar.DmaBuf

  @min_dim 2
  @max_dim 8192
  @max_fd 0x7FFFFFFF

  @format_codes %{
    argb8888: 0x00,
    abgr8888: 0x01,
    rgba8888: 0x02,
    bgra8888: 0x03,
    xrgb8888: 0x04,
    xbgr8888: 0x05,
    rgbx8888: 0x06,
    bgrx8888: 0x07,
    rgb888: 0x08,
    bgr888: 0x09,
    rgb565: 0x0A,
    bgr565: 0x0B,
    argb4444: 0x0C,
    abgr4444: 0x0D,
    rgba4444: 0x0E,
    bgra4444: 0x0F,
    argb1555: 0x10,
    abgr1555: 0x11,
    rgba5551: 0x12,
    bgra5551: 0x13,
    argb2101010: 0x14,
    abgr2101010: 0x15,
    rgba1010102: 0x16,
    bgra1010102: 0x17,
    yuyv: 0x20,
    uyvy: 0x21,
    yvyu: 0x22,
    vyuy: 0x23,
    nv16: 0x24,
    nv61: 0x25,
    yuv422p: 0x26,
    nv12: 0x28,
    nv21: 0x29,
    yuv420p: 0x2A,
    i420: 0x2A,
    y8: 0x30
  }

  @gamut_codes %{
    bt601: 0,
    bt709: 1,
    bt2020: 2
  }

  @color_range_codes %{
    full: 0,
    limited: 1
  }

  @alpha_mode_codes %{
    pixel: 0,
    global: 1,
    mixer: 2
  }

  @type format ::
          :argb8888
          | :abgr8888
          | :rgba8888
          | :bgra8888
          | :xrgb8888
          | :xbgr8888
          | :rgbx8888
          | :bgrx8888
          | :rgb888
          | :bgr888
          | :rgb565
          | :bgr565
          | :argb4444
          | :abgr4444
          | :rgba4444
          | :bgra4444
          | :argb1555
          | :abgr1555
          | :rgba5551
          | :bgra5551
          | :argb2101010
          | :abgr2101010
          | :rgba1010102
          | :bgra1010102
          | :yuyv
          | :uyvy
          | :yvyu
          | :vyuy
          | :nv16
          | :nv61
          | :yuv422p
          | :nv12
          | :nv21
          | :yuv420p
          | :i420
          | :y8

  @type gamut :: :bt601 | :bt709 | :bt2020
  @type color_range :: :full | :limited
  @type alpha_mode :: :pixel | :global | :mixer

  @type buffer_handle ::
          DmaBuf.t()
          | non_neg_integer()
          | %{required(:fd) => non_neg_integer()}

  @enforce_keys [:buf, :format, :width, :height]
  defstruct [
    :buf,
    :format,
    :width,
    :height,
    gamut: :bt601,
    color_range: :full,
    alpha: 255,
    alpha_mode: :pixel
  ]

  @type t :: %__MODULE__{
          buf: buffer_handle(),
          format: format(),
          width: pos_integer(),
          height: pos_integer(),
          gamut: gamut(),
          color_range: color_range(),
          alpha: 0..255,
          alpha_mode: alpha_mode()
        }

  @doc """
  Lists all supported G2D surface pixel format atoms.
  """
  @spec formats() :: [format()]
  def formats, do: Map.keys(@format_codes)

  @doc """
  Returns the minimum required DMA-BUF byte size for a `(format, width, height)` surface.

  Enforces `2..8192` dimensions, even width for 4:2:2 YUV formats, and even width
  and height for 4:2:0 YUV formats.
  """
  @spec min_bytes(format(), pos_integer(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :invalid_format | :invalid_dimensions}
  def min_bytes(format, width, height)
      when is_atom(format) and is_integer(width) and is_integer(height) do
    case Map.fetch(@format_codes, format) do
      :error ->
        {:error, :invalid_format}

      {:ok, code} ->
        compute_min_bytes(code, width, height)
    end
  end

  def min_bytes(_, _, _), do: {:error, :invalid_dimensions}

  @doc """
  Constructs and validates a `%SunxiCedar.G2D.Surface{}`.

  If `buf` is a `%SunxiCedar.DmaBuf{}` or a map/struct exposing `:size`, verifies
  that the buffer size is at least `min_bytes(format, width, height)`.

  ## Options

    * `:gamut` - Color gamut (`:bt601`, `:bt709`, `:bt2020`, default `:bt601`).
    * `:color_range` - Quantization range (`:full` or `:limited`, default `:full`).
    * `:alpha` - Global/plane alpha `0..255` (default `255`).
    * `:alpha_mode` - Alpha mode (`:pixel`, `:global`, `:mixer`, default `:pixel`).
  """
  @spec new(buffer_handle(), format(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, atom()}
  def new(buf, format, width, height, opts \\ []) when is_list(opts) do
    if Keyword.keyword?(opts) do
      gamut = Keyword.get(opts, :gamut, :bt601)
      color_range = Keyword.get(opts, :color_range, :full)
      alpha = Keyword.get(opts, :alpha, 255)
      alpha_mode = Keyword.get(opts, :alpha_mode, :pixel)

      with {:ok, req_bytes} <- min_bytes(format, width, height),
           :ok <- validate_buffer(buf, req_bytes),
           :ok <- validate_gamut(gamut),
           :ok <- validate_color_range(color_range),
           :ok <- validate_alpha(alpha),
           :ok <- validate_alpha_mode(alpha_mode) do
        {:ok,
         %__MODULE__{
           buf: buf,
           format: format,
           width: width,
           height: height,
           gamut: gamut,
           color_range: color_range,
           alpha: alpha,
           alpha_mode: alpha_mode
         }}
      end
    else
      {:error, :invalid_options}
    end
  end

  @doc false
  @spec to_nif_tuple(t(), map()) :: {:ok, tuple()} | {:error, atom()}
  def to_nif_tuple(%__MODULE__{} = surf, overrides \\ %{}) do
    gamut = Map.get(overrides, :gamut, surf.gamut)
    color_range = Map.get(overrides, :color_range, surf.color_range)
    alpha = Map.get(overrides, :alpha, surf.alpha)
    alpha_mode = Map.get(overrides, :alpha_mode, surf.alpha_mode)

    with {:ok, req_bytes} <- min_bytes(surf.format, surf.width, surf.height),
         :ok <- validate_buffer(surf.buf, req_bytes),
         {:ok, buf_spec} <- buffer_to_nif_spec(surf.buf),
         {:ok, fmt_code} <- fetch_code(@format_codes, surf.format, :invalid_format),
         {:ok, gamut_code} <- fetch_code(@gamut_codes, gamut, :invalid_options),
         {:ok, range_code} <- fetch_code(@color_range_codes, color_range, :invalid_options),
         :ok <- validate_alpha(alpha),
         {:ok, amode_code} <- fetch_code(@alpha_mode_codes, alpha_mode, :invalid_options) do
      {:ok,
       {buf_spec, fmt_code, surf.width, surf.height, gamut_code, range_code, alpha, amode_code}}
    end
  end

  defp compute_min_bytes(_code, w, h)
       when w < @min_dim or w > @max_dim or h < @min_dim or h > @max_dim do
    {:error, :invalid_dimensions}
  end

  defp compute_min_bytes(code, w, h)
       when code <= 0x07 or (code >= 0x14 and code <= 0x17) do
    {:ok, w * h * 4}
  end

  defp compute_min_bytes(code, w, h) when code in [0x08, 0x09] do
    {:ok, w * h * 3}
  end

  defp compute_min_bytes(code, w, h) when code >= 0x0A and code <= 0x13 do
    {:ok, w * h * 2}
  end

  defp compute_min_bytes(code, w, h) when code >= 0x20 and code <= 0x26 do
    if rem(w, 2) == 0, do: {:ok, w * h * 2}, else: {:error, :invalid_dimensions}
  end

  defp compute_min_bytes(code, w, h) when code >= 0x28 and code <= 0x2A do
    if rem(w, 2) == 0 and rem(h, 2) == 0 do
      {:ok, div(w * h * 3, 2)}
    else
      {:error, :invalid_dimensions}
    end
  end

  defp compute_min_bytes(0x30, w, h), do: {:ok, w * h}
  defp compute_min_bytes(_, _, _), do: {:error, :invalid_format}

  defp validate_buffer(%DmaBuf{size: sz}, req_bytes) do
    if is_integer(sz) and sz >= req_bytes, do: :ok, else: {:error, :buffer_too_small}
  end

  defp validate_buffer(fd, _req_bytes)
       when is_integer(fd) and fd >= 0 and fd <= @max_fd do
    :ok
  end

  defp validate_buffer(%{fd: fd} = map, req_bytes)
       when is_integer(fd) and fd >= 0 and fd <= @max_fd do
    case Map.get(map, :size, Map.get(map, :byte_size)) do
      nil -> :ok
      sz when is_integer(sz) and sz >= req_bytes -> :ok
      sz when is_integer(sz) -> {:error, :buffer_too_small}
      _ -> {:error, :invalid_dmabuf}
    end
  end

  defp validate_buffer(_, _), do: {:error, :invalid_dmabuf}

  defp buffer_to_nif_spec(%DmaBuf{ref: ref}), do: {:ok, {:dmabuf, ref}}

  defp buffer_to_nif_spec(fd) when is_integer(fd) and fd >= 0 and fd <= @max_fd,
    do: {:ok, {:fd, fd}}

  defp buffer_to_nif_spec(%{fd: fd}) when is_integer(fd) and fd >= 0 and fd <= @max_fd,
    do: {:ok, {:fd, fd}}

  defp buffer_to_nif_spec(_), do: {:error, :invalid_dmabuf}

  defp validate_gamut(g) when is_map_key(@gamut_codes, g), do: :ok
  defp validate_gamut(_), do: {:error, :invalid_options}

  defp validate_color_range(r) when is_map_key(@color_range_codes, r), do: :ok
  defp validate_color_range(_), do: {:error, :invalid_options}

  defp validate_alpha(a) when is_integer(a) and a >= 0 and a <= 255, do: :ok
  defp validate_alpha(_), do: {:error, :invalid_options}

  defp validate_alpha_mode(m) when is_map_key(@alpha_mode_codes, m), do: :ok
  defp validate_alpha_mode(_), do: {:error, :invalid_options}

  defp fetch_code(map, key, err) do
    case Map.fetch(map, key) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, err}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.G2D.Surface{} = s, _opts) do
      concat([
        "#SunxiCedar.G2D.Surface<",
        to_string(s.width),
        "x",
        to_string(s.height),
        " ",
        inspect(s.format),
        ", ",
        inspect(s.gamut),
        "/",
        inspect(s.color_range),
        ">"
      ])
    end
  end
end
