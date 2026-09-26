defmodule SunxiCedar.G2D.Surface do
  @moduledoc """
  Validated 2D surface descriptor for `SunxiCedar.G2D` operations.

  Wraps either a `%SunxiCedar.DmaBuf{}` (which pins its internal `active_ops`
  refcount and reader/writer lock across the G2D ioctl) or an external Linux
  DMA-BUF file descriptor (an integer fd `> 2`, a struct implementing `fd/1`
  such as `%Phosphor.DmaBuf{}`, or a map with `:fd`).
  """

  import Bitwise

  alias SunxiCedar.{DmaBuf, DmaHeap, Error}

  @min_dim 2
  @max_dim 8192
  @max_fd 0x7FFFFFFF
  @max_align 4096

  @allowed_opts [:gamut, :color_range, :alpha, :alpha_mode, :align, :premultiplied]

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

  @fourcc_names %{
    argb8888: "AR24",
    abgr8888: "AB24",
    rgba8888: "RA24",
    bgra8888: "BA24",
    xrgb8888: "XR24",
    xbgr8888: "XB24",
    rgbx8888: "RX24",
    bgrx8888: "BX24",
    rgb888: "RG24",
    bgr888: "BG24",
    rgb565: "RG16",
    bgr565: "BG16",
    argb4444: "AR12",
    abgr4444: "AB12",
    rgba4444: "RA12",
    bgra4444: "BA12",
    argb1555: "AR15",
    abgr1555: "AB15",
    rgba5551: "RA15",
    bgra5551: "BA15",
    argb2101010: "AR30",
    abgr2101010: "AB30",
    rgba1010102: "RA30",
    bgra1010102: "BA30",
    yuyv: "YUYV",
    uyvy: "UYVY",
    yvyu: "YVYU",
    vyuy: "VYUY",
    nv16: "NV16",
    nv61: "NV61",
    yuv422p: "YU16",
    nv12: "NV12",
    nv21: "NV21",
    yuv420p: "YU12",
    i420: "YU12",
    y8: "R8  "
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
  @type align :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @type buffer_handle ::
          DmaBuf.t()
          | pos_integer()
          | struct()
          | %{required(:fd) => pos_integer()}

  @enforce_keys [:buf, :format, :width, :height]
  defstruct [
    :buf,
    :format,
    :width,
    :height,
    gamut: :bt601,
    color_range: :full,
    alpha: 255,
    alpha_mode: :pixel,
    align: {0, 0, 0},
    premultiplied: false
  ]

  @type t :: %__MODULE__{
          buf: buffer_handle(),
          format: format(),
          width: pos_integer(),
          height: pos_integer(),
          gamut: gamut(),
          color_range: color_range(),
          alpha: 0..255,
          alpha_mode: alpha_mode(),
          align: align(),
          premultiplied: boolean()
        }

  @doc """
  Lists all supported G2D surface pixel format atoms in sorted order.
  """
  @spec formats() :: [format()]
  def formats, do: @format_codes |> Map.keys() |> Enum.sort()

  @doc """
  Returns the 4-character Linux DRM FourCC code for a G2D pixel format atom or `%Surface{}`
  (for example `"AR24"` for `:argb8888` or `"NV12"` for `:nv12`), suitable for passing
  directly to `Phosphor.Buffer.import_dmabuf/4`.
  """
  @spec fourcc(format() | t()) :: {:ok, String.t()} | {:error, Error.t()}
  def fourcc(%__MODULE__{format: format}), do: fourcc(format)

  def fourcc(format) when is_atom(format) do
    case Map.fetch(@fourcc_names, format) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, Error.new(:invalid_format, stage: :g2d)}
    end
  end

  def fourcc(_), do: {:error, Error.new(:invalid_format, stage: :g2d)}

  @doc """
  Builds the plane list (`[%{fd: fd, pitch: pitch, offset: offset, modifier: 0}, ...]`)
  for importing this surface's backing DMA-BUF into `Phosphor.Buffer.import_dmabuf/4`.
  """
  @spec phosphor_planes(t()) :: {:ok, [map()]} | {:error, Error.t()}
  def phosphor_planes(%__MODULE__{} = surf) do
    with {:ok, code} <- format_code(surf.format),
         {:ok, fd} <- resolve_live_fd(surf.buf) do
      {:ok, build_planes(code, surf.width, surf.height, surf.align, fd)}
    end
  end

  @doc """
  Returns the minimum required DMA-BUF byte size for a `(format, width, height)` surface,
  optionally taking per-plane byte alignment (`0` or a power of 2 in `1..4096`).

  Enforces `2..8192` dimensions, even width for 4:2:2 YUV formats, and even width
  and height for 4:2:0 YUV formats.
  """
  @spec min_bytes(format(), pos_integer(), pos_integer(), align() | non_neg_integer()) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def min_bytes(format, width, height, align \\ {0, 0, 0})

  def min_bytes(format, width, height, align)
      when is_atom(format) and is_integer(width) and is_integer(height) do
    with {:ok, code} <- format_code(format),
         {:ok, norm_align} <- normalize_align(align) do
      compute_min_bytes(code, width, height, norm_align)
    end
  end

  def min_bytes(_, _, _, _), do: {:error, Error.new(:invalid_dimensions, stage: :g2d)}

  @doc """
  Constructs and validates a `%SunxiCedar.G2D.Surface{}`.

  If `buf` is a `%SunxiCedar.DmaBuf{}` or a map/struct exposing `:size`, verifies
  that the buffer size is at least `min_bytes(format, width, height, align)`.
  External structs exporting `fd/1` (such as `%Phosphor.DmaBuf{}`) are checked
  dynamically so already-closed handles fail immediately with `:closed`.

  ## Options

    * `:gamut` - Color gamut (`:bt601`, `:bt709`, `:bt2020`, default `:bt601`).
    * `:color_range` - Quantization range (`:full` or `:limited`, default `:full`).
    * `:alpha` - Global/plane alpha `0..255` (default `255`).
    * `:alpha_mode` - Alpha mode (`:pixel`, `:global`, `:mixer`, default `:pixel`).
    * `:align` - Per-plane byte stride alignment as `{a0, a1, a2}` or single integer
      (each `0` or a power of two in `1..4096`; default `{0, 0, 0}`).
    * `:premultiplied` - Whether RGB alpha is premultiplied (`boolean()`, default `false`).
  """
  @spec new(buffer_handle(), format(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, Error.t()}
  def new(buf, format, width, height, opts \\ []) when is_list(opts) do
    with :ok <- validate_opts_keys(opts),
         {:ok, align} <- normalize_align(Keyword.get(opts, :align, {0, 0, 0})),
         {:ok, req_bytes} <- min_bytes(format, width, height, align),
         :ok <- validate_buffer(buf, req_bytes),
         gamut <- Keyword.get(opts, :gamut, :bt601),
         color_range <- Keyword.get(opts, :color_range, :full),
         alpha <- Keyword.get(opts, :alpha, 255),
         alpha_mode <- Keyword.get(opts, :alpha_mode, :pixel),
         premultiplied <- Keyword.get(opts, :premultiplied, false),
         :ok <- validate_gamut(gamut),
         :ok <- validate_color_range(color_range),
         :ok <- validate_alpha(alpha),
         :ok <- validate_alpha_mode(alpha_mode),
         :ok <- validate_premultiplied(premultiplied) do
      {:ok,
       %__MODULE__{
         buf: buf,
         format: format,
         width: width,
         height: height,
         gamut: gamut,
         color_range: color_range,
         alpha: alpha,
         alpha_mode: alpha_mode,
         align: align,
         premultiplied: premultiplied
       }}
    end
  end

  @doc """
  Allocates a properly sized DMA-BUF from `heap` and wraps it in a validated
  `%SunxiCedar.G2D.Surface{}`.

  Accepts the same options as `new/5`.
  """
  @spec alloc(DmaHeap.t(), format(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, Error.t()}
  def alloc(%DmaHeap{} = heap, format, width, height, opts \\ []) when is_list(opts) do
    with :ok <- validate_opts_keys(opts),
         {:ok, align} <- normalize_align(Keyword.get(opts, :align, {0, 0, 0})),
         {:ok, req_bytes} <- min_bytes(format, width, height, align),
         :ok <- validate_gamut(Keyword.get(opts, :gamut, :bt601)),
         :ok <- validate_color_range(Keyword.get(opts, :color_range, :full)),
         :ok <- validate_alpha(Keyword.get(opts, :alpha, 255)),
         :ok <- validate_alpha_mode(Keyword.get(opts, :alpha_mode, :pixel)),
         :ok <- validate_premultiplied(Keyword.get(opts, :premultiplied, false)),
         {:ok, buf} <- DmaHeap.alloc(heap, req_bytes) do
      case new(buf, format, width, height, opts) do
        {:ok, surf} ->
          {:ok, surf}

        {:error, _} = err ->
          _ = DmaBuf.close(buf)
          err
      end
    end
  end

  @doc false
  @spec format_code(format()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def format_code(format) when is_atom(format) do
    case Map.fetch(@format_codes, format) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, Error.new(:invalid_format, stage: :g2d)}
    end
  end

  def format_code(_), do: {:error, Error.new(:invalid_format, stage: :g2d)}

  @doc false
  @spec rgb_format?(format()) :: boolean()
  def rgb_format?(format) when is_atom(format) do
    case Map.fetch(@format_codes, format) do
      {:ok, code} -> code <= 0x17
      :error -> false
    end
  end

  def rgb_format?(_), do: false

  @doc false
  @spec subsampling(format()) :: :none | :yuv422 | :yuv420
  def subsampling(format) when is_atom(format) do
    case Map.fetch(@format_codes, format) do
      {:ok, code} when code >= 0x20 and code <= 0x26 -> :yuv422
      {:ok, code} when code >= 0x28 and code <= 0x2A -> :yuv420
      _ -> :none
    end
  end

  def subsampling(_), do: :none

  @doc false
  @spec to_nif_tuple(t(), map()) :: {:ok, tuple()} | {:error, Error.t()}
  def to_nif_tuple(%__MODULE__{} = surf, overrides \\ %{}) do
    gamut = Map.get(overrides, :gamut, surf.gamut)
    color_range = Map.get(overrides, :color_range, surf.color_range)
    alpha = Map.get(overrides, :alpha, surf.alpha)
    alpha_mode = Map.get(overrides, :alpha_mode, surf.alpha_mode)

    with {:ok, norm_align} <- normalize_align(surf.align),
         {:ok, req_bytes} <- min_bytes(surf.format, surf.width, surf.height, norm_align),
         :ok <- validate_buffer(surf.buf, req_bytes),
         {:ok, buf_spec} <- buffer_to_nif_spec(surf.buf),
         {:ok, fmt_code} <- format_code(surf.format),
         {:ok, gamut_code} <- fetch_code(@gamut_codes, gamut, :invalid_options),
         {:ok, range_code} <- fetch_code(@color_range_codes, color_range, :invalid_options),
         :ok <- validate_alpha(alpha),
         {:ok, amode_code} <- fetch_code(@alpha_mode_codes, alpha_mode, :invalid_options),
         :ok <- validate_premultiplied(surf.premultiplied) do
      bpremul = if surf.premultiplied, do: 1, else: 0

      {:ok,
       {buf_spec, fmt_code, surf.width, surf.height, gamut_code, range_code, alpha, amode_code,
        norm_align, bpremul}}
    end
  end

  defp align_up(v, 0), do: v
  defp align_up(v, a), do: div(v + a - 1, a) * a

  defp compute_min_bytes(_code, w, h, _align)
       when w < @min_dim or w > @max_dim or h < @min_dim or h > @max_dim do
    {:error, Error.new(:invalid_dimensions, stage: :g2d)}
  end

  defp compute_min_bytes(code, w, h, {a0, _a1, _a2})
       when code <= 0x07 or (code >= 0x14 and code <= 0x17) do
    {:ok, align_up(w * 4, a0) * h}
  end

  defp compute_min_bytes(code, w, h, {a0, _a1, _a2}) when code in [0x08, 0x09] do
    {:ok, align_up(w * 3, a0) * h}
  end

  defp compute_min_bytes(code, w, h, {a0, _a1, _a2}) when code >= 0x0A and code <= 0x13 do
    {:ok, align_up(w * 2, a0) * h}
  end

  defp compute_min_bytes(code, w, h, {a0, _a1, _a2}) when code >= 0x20 and code <= 0x23 do
    if rem(w, 2) == 0 do
      {:ok, align_up(w * 2, a0) * h}
    else
      {:error, Error.new(:invalid_dimensions, stage: :g2d)}
    end
  end

  defp compute_min_bytes(code, w, h, {a0, a1, _a2}) when code in [0x24, 0x25] do
    if rem(w, 2) == 0 do
      {:ok, (align_up(w, a0) + align_up(w, a1)) * h}
    else
      {:error, Error.new(:invalid_dimensions, stage: :g2d)}
    end
  end

  defp compute_min_bytes(0x26, w, h, {a0, a1, a2}) do
    if rem(w, 2) == 0 do
      cw = div(w, 2)
      {:ok, (align_up(w, a0) + align_up(cw, a1) + align_up(cw, a2)) * h}
    else
      {:error, Error.new(:invalid_dimensions, stage: :g2d)}
    end
  end

  defp compute_min_bytes(code, w, h, {a0, a1, _a2}) when code in [0x28, 0x29] do
    if rem(w, 2) == 0 and rem(h, 2) == 0 do
      {:ok, align_up(w, a0) * h + align_up(w, a1) * div(h, 2)}
    else
      {:error, Error.new(:invalid_dimensions, stage: :g2d)}
    end
  end

  defp compute_min_bytes(0x2A, w, h, {a0, a1, a2}) do
    if rem(w, 2) == 0 and rem(h, 2) == 0 do
      cw = div(w, 2)
      ch = div(h, 2)
      {:ok, align_up(w, a0) * h + (align_up(cw, a1) + align_up(cw, a2)) * ch}
    else
      {:error, Error.new(:invalid_dimensions, stage: :g2d)}
    end
  end

  defp compute_min_bytes(0x30, w, h, {a0, _a1, _a2}), do: {:ok, align_up(w, a0) * h}
  defp compute_min_bytes(_, _, _, _), do: {:error, Error.new(:invalid_format, stage: :g2d)}

  defp build_planes(code, w, _h, {a0, _a1, _a2}, fd)
       when code <= 0x07 or (code >= 0x14 and code <= 0x17) do
    [%{fd: fd, pitch: align_up(w * 4, a0), offset: 0, modifier: 0}]
  end

  defp build_planes(code, w, _h, {a0, _a1, _a2}, fd) when code in [0x08, 0x09] do
    [%{fd: fd, pitch: align_up(w * 3, a0), offset: 0, modifier: 0}]
  end

  defp build_planes(code, w, _h, {a0, _a1, _a2}, fd)
       when (code >= 0x0A and code <= 0x13) or (code >= 0x20 and code <= 0x23) do
    [%{fd: fd, pitch: align_up(w * 2, a0), offset: 0, modifier: 0}]
  end

  defp build_planes(code, w, h, {a0, a1, _a2}, fd) when code in [0x24, 0x25, 0x28, 0x29] do
    p0 = align_up(w, a0)
    p1 = align_up(w, a1)

    [
      %{fd: fd, pitch: p0, offset: 0, modifier: 0},
      %{fd: fd, pitch: p1, offset: p0 * h, modifier: 0}
    ]
  end

  defp build_planes(0x26, w, h, {a0, a1, a2}, fd) do
    cw = div(w, 2)
    p0 = align_up(w, a0)
    p1 = align_up(cw, a1)
    p2 = align_up(cw, a2)
    off1 = p0 * h
    off2 = off1 + p1 * h

    [
      %{fd: fd, pitch: p0, offset: 0, modifier: 0},
      %{fd: fd, pitch: p1, offset: off1, modifier: 0},
      %{fd: fd, pitch: p2, offset: off2, modifier: 0}
    ]
  end

  defp build_planes(0x2A, w, h, {a0, a1, a2}, fd) do
    cw = div(w, 2)
    ch = div(h, 2)
    p0 = align_up(w, a0)
    p1 = align_up(cw, a1)
    p2 = align_up(cw, a2)
    off1 = p0 * h
    off2 = off1 + p1 * ch

    [
      %{fd: fd, pitch: p0, offset: 0, modifier: 0},
      %{fd: fd, pitch: p1, offset: off1, modifier: 0},
      %{fd: fd, pitch: p2, offset: off2, modifier: 0}
    ]
  end

  defp build_planes(0x30, w, _h, {a0, _a1, _a2}, fd) do
    [%{fd: fd, pitch: align_up(w, a0), offset: 0, modifier: 0}]
  end

  defp validate_buffer(%DmaBuf{size: sz}, req_bytes) do
    if is_integer(sz) and sz >= req_bytes do
      :ok
    else
      {:error, Error.new(:buffer_too_small, stage: :g2d)}
    end
  end

  defp validate_buffer(fd, _req_bytes)
       when is_integer(fd) and fd > 2 and fd <= @max_fd do
    :ok
  end

  defp validate_buffer(buf, req_bytes) when is_struct(buf) do
    with {:ok, _fd} <- resolve_external_struct_fd(buf),
         :ok <- validate_optional_map_size(buf, req_bytes) do
      :ok
    end
  end

  defp validate_buffer(%{fd: fd} = map, req_bytes)
       when is_integer(fd) and fd > 2 and fd <= @max_fd do
    validate_optional_map_size(map, req_bytes)
  end

  defp validate_buffer(_, _), do: {:error, Error.new(:invalid_dmabuf, stage: :g2d)}

  defp validate_optional_map_size(map, req_bytes) do
    case Map.get(map, :size, Map.get(map, :byte_size)) do
      nil -> :ok
      sz when is_integer(sz) and sz >= req_bytes -> :ok
      sz when is_integer(sz) -> {:error, Error.new(:buffer_too_small, stage: :g2d)}
      _ -> {:error, Error.new(:invalid_dmabuf, stage: :g2d)}
    end
  end

  defp buffer_to_nif_spec(%DmaBuf{ref: ref}), do: {:ok, {:dmabuf, ref}}

  defp buffer_to_nif_spec(fd) when is_integer(fd) and fd > 2 and fd <= @max_fd,
    do: {:ok, {:fd, fd}}

  defp buffer_to_nif_spec(buf) when is_struct(buf) do
    with {:ok, fd} <- resolve_external_struct_fd(buf) do
      {:ok, {:fd, fd}}
    end
  end

  defp buffer_to_nif_spec(%{fd: fd}) when is_integer(fd) and fd > 2 and fd <= @max_fd,
    do: {:ok, {:fd, fd}}

  defp buffer_to_nif_spec(_), do: {:error, Error.new(:invalid_dmabuf, stage: :g2d)}

  defp resolve_live_fd(%DmaBuf{} = dmabuf) do
    case DmaBuf.fd(dmabuf) do
      {:ok, fd} -> {:ok, fd}
      {:error, %Error{} = err} -> {:error, err}
    end
  end

  defp resolve_live_fd(fd) when is_integer(fd) and fd > 2 and fd <= @max_fd, do: {:ok, fd}
  defp resolve_live_fd(buf) when is_struct(buf), do: resolve_external_struct_fd(buf)
  defp resolve_live_fd(%{fd: fd}) when is_integer(fd) and fd > 2 and fd <= @max_fd, do: {:ok, fd}
  defp resolve_live_fd(_), do: {:error, Error.new(:invalid_dmabuf, stage: :g2d)}

  defp resolve_external_struct_fd(buf) do
    mod = buf.__struct__

    if function_exported?(mod, :fd, 1) do
      case mod.fd(buf) do
        {:ok, fd} when is_integer(fd) and fd > 2 and fd <= @max_fd ->
          {:ok, fd}

        {:error, %Error{} = err} ->
          {:error, err}

        {:error, reason} ->
          {:error, Error.from_nif(reason, :g2d)}

        _ ->
          {:error, Error.new(:invalid_dmabuf, stage: :g2d)}
      end
    else
      case Map.fetch(buf, :fd) do
        {:ok, fd} when is_integer(fd) and fd > 2 and fd <= @max_fd ->
          {:ok, fd}

        _ ->
          {:error, Error.new(:invalid_dmabuf, stage: :g2d)}
      end
    end
  end

  defp validate_opts_keys(opts) do
    if Keyword.keyword?(opts) do
      unknown = Keyword.keys(opts) -- @allowed_opts

      if unknown == [] do
        :ok
      else
        {:error,
         Error.new(:invalid_options,
           stage: :g2d,
           message: "Unknown surface option(s): #{inspect(unknown)}"
         )}
      end
    else
      {:error,
       Error.new(:invalid_options, stage: :g2d, message: "Options must be a keyword list")}
    end
  end

  defp normalize_align(a) when is_integer(a) do
    if valid_align_val?(a) do
      {:ok, {a, a, a}}
    else
      {:error,
       Error.new(:invalid_options,
         stage: :g2d,
         message: "Surface :align must be 0 or a power of two in 1..#{@max_align}"
       )}
    end
  end

  defp normalize_align({a0, a1, a2})
       when is_integer(a0) and is_integer(a1) and is_integer(a2) do
    if valid_align_val?(a0) and valid_align_val?(a1) and valid_align_val?(a2) do
      {:ok, {a0, a1, a2}}
    else
      {:error,
       Error.new(:invalid_options,
         stage: :g2d,
         message: "Surface :align tuple entries must be 0 or a power of two in 1..#{@max_align}"
       )}
    end
  end

  defp normalize_align(_) do
    {:error,
     Error.new(:invalid_options,
       stage: :g2d,
       message: "Surface :align must be an integer or {a0, a1, a2} tuple"
     )}
  end

  defp valid_align_val?(0), do: true
  defp valid_align_val?(a) when a > 0 and a <= @max_align, do: (a &&& a - 1) == 0
  defp valid_align_val?(_), do: false

  defp validate_gamut(g) when is_map_key(@gamut_codes, g), do: :ok
  defp validate_gamut(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp validate_color_range(r) when is_map_key(@color_range_codes, r), do: :ok
  defp validate_color_range(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp validate_alpha(a) when is_integer(a) and a >= 0 and a <= 255, do: :ok
  defp validate_alpha(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp validate_alpha_mode(m) when is_map_key(@alpha_mode_codes, m), do: :ok
  defp validate_alpha_mode(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp validate_premultiplied(b) when is_boolean(b), do: :ok
  defp validate_premultiplied(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp fetch_code(map, key, err) do
    case Map.fetch(map, key) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, Error.new(err, stage: :g2d)}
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
