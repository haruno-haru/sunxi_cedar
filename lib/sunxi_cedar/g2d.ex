defmodule SunxiCedar.G2D do
  @moduledoc """
  Allwinner G2D 2D hardware accelerator interface via Linux kernel `/dev/g2d` UAPI.

  Supports hardware-accelerated solid rectangle fills (`fill_rect/4`), scaling,
  format conversion, rotation, and flipping (`blit/4`), and Porter-Duff alpha
  compositing (`blend/4`).

  All operations pass buffers exclusively via Linux DMA-BUF file descriptors
  (`use_phy_addr = 0, bbuff = 1`) and validate surface dimensions, clipping
  rectangles, alignment, and buffer byte sizes before invoking any kernel ioctl.
  """

  alias SunxiCedar.{Error, NIF}
  alias SunxiCedar.G2D.Surface

  @default_path "/dev/g2d"
  @g2d_prefix "/dev/g2d"

  @fill_rect_opts [:rect, :alpha_mode, :alpha]
  @blit_opts [
    :src_rect,
    :dst_rect,
    :rotate,
    :flip,
    :gamut,
    :color_range,
    :alpha_mode,
    :alpha,
    :src_gamut,
    :dst_gamut,
    :src_color_range,
    :dst_color_range,
    :src_alpha,
    :src_alpha_mode,
    :dst_alpha,
    :dst_alpha_mode
  ]
  @blend_opts [:mode, :src_rect, :dst_rect, :alpha, :alpha_mode]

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
  @type flip :: :none | :horizontal | :vertical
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
  @spec available?(term()) :: boolean()
  def available?(path \\ @default_path) do
    NIF.loaded?() and valid_path?(path) and NIF.char_device_available(path)
  end

  @doc """
  Opens the Allwinner G2D device node (default `"/dev/g2d"`), verifying `/dev/g2d*`
  prefix and `S_ISCHR`.
  """
  @spec open(String.t()) :: {:ok, t()} | {:error, Error.t()}
  def open(path \\ @default_path) do
    if valid_path?(path) do
      with :ok <- ensure_nif_loaded() do
        case NIF.g2d_open(path) do
          {:ok, ref} -> {:ok, %__MODULE__{ref: ref, path: path}}
          {:error, reason} -> {:error, Error.from_nif(reason, :g2d)}
        end
      end
    else
      {:error,
       Error.new(:invalid_path,
         stage: :g2d,
         message: "G2D device path must match /dev/g2d*"
       )}
    end
  end

  @doc """
  Opens the G2D device, passes it to `fun.(g2d)`, and closes the device afterward.
  """
  @spec with_device(String.t(), (t() -> result)) :: result | {:error, Error.t()}
        when result: var
  def with_device(path \\ @default_path, fun) when is_function(fun, 1) do
    case open(path) do
      {:ok, g2d} ->
        try do
          fun.(g2d)
        after
          _ = close(g2d)
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Closes the G2D device descriptor. Safe to call multiple times and safe under concurrent ioctls.
  """
  @spec close(t()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{ref: ref}) do
    with :ok <- ensure_nif_loaded() do
      case NIF.g2d_close(ref) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :g2d)}
      end
    end
  end

  @doc """
  Queries the G2D hardware IP revision and SoC chip version (`G2D_CMD_QUERY_VERSION`).
  """
  @spec version(t()) ::
          {:ok, %{g2d_version: non_neg_integer(), chip_version: non_neg_integer()}}
          | {:error, Error.t()}
  def version(%__MODULE__{ref: ref}) do
    with :ok <- ensure_nif_loaded() do
      case NIF.g2d_version(ref) do
        {:ok, {g2d_ver, chip_ver}} ->
          {:ok, %{g2d_version: g2d_ver, chip_version: chip_ver}}

        {:error, reason} ->
          {:error, Error.from_nif(reason, :g2d)}
      end
    end
  end

  @doc """
  Fills a rectangle on `dst_surface` with an ARGB8888 `color_argb` (`0xAARRGGBB`).

  ## Options

    * `:rect` - `{x, y, w, h}` clipping rectangle (defaults to full surface).
    * `:alpha_mode` - Override surface `:alpha_mode` (`:pixel | :global | :mixer`).
    * `:alpha` - Override surface `:alpha` (`0..255`).
  """
  @spec fill_rect(t(), Surface.t(), non_neg_integer(), keyword()) :: :ok | {:error, Error.t()}
  def fill_rect(%__MODULE__{ref: ref}, %Surface{} = dst, color_argb, opts \\ [])
      when is_list(opts) do
    with :ok <- validate_opts_keys(opts, @fill_rect_opts),
         :ok <- validate_color(color_argb),
         {:ok, rect} <- resolve_rect(Keyword.get(opts, :rect), dst),
         overrides <- extract_surface_overrides(opts, [:alpha_mode, :alpha]),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, overrides),
         :ok <- ensure_nif_loaded() do
      case NIF.g2d_fill_rect(ref, dst_tuple, rect, color_argb) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :g2d)}
      end
    end
  end

  @doc """
  Performs a hardware BitBlt from `src_surface` to `dst_surface` with optional
  scaling, color space conversion, rotation, and flipping (`G2D_CMD_BITBLT_H`).

  When `:rotate` is non-zero or `:flip` is not `:none`, the Allwinner G2D
  hardware rotator is used, which requires matching pixel formats and matching
  rect dimensions (`dst_w == src_h` and `dst_h == src_w` for 90/270-degree
  rotations; `dst_w == src_w` and `dst_h == src_h` for 180-degree rotation or
  horizontal/vertical flips).

  ## Options

    * `:src_rect` - Source `{x, y, w, h}` rectangle (defaults to full `src_surface`).
    * `:dst_rect` - Destination `{x, y, w, h}` rectangle (defaults to full `dst_surface`).
    * `:rotate` - Rotation in degrees (`0 | 90 | 180 | 270`, default `0`).
    * `:flip` - Flip mode (`:none | :horizontal | :vertical`, default `:none`).
      Combining `rotate: 90` with `flip: :horizontal` or `flip: :vertical` is
      supported by the hardware rotator.
    * `:src_gamut`, `:dst_gamut`, `:gamut` - Override source, destination, or both
      color gamuts (`:bt601 | :bt709 | :bt2020`).
    * `:src_color_range`, `:dst_color_range`, `:color_range` - Override source,
      destination, or both quantization ranges (`:full | :limited`).
    * `:src_alpha`, `:dst_alpha`, `:alpha` - Override source, destination, or both
      alpha values (`0..255`).
    * `:src_alpha_mode`, `:dst_alpha_mode`, `:alpha_mode` - Override source,
      destination, or both alpha modes (`:pixel | :global | :mixer`).
  """
  @spec blit(t(), Surface.t(), Surface.t(), keyword()) :: :ok | {:error, Error.t()}
  def blit(%__MODULE__{ref: ref}, %Surface{} = src, %Surface{} = dst, opts \\ [])
      when is_list(opts) do
    with :ok <- validate_opts_keys(opts, @blit_opts),
         {:ok, src_rect} <- resolve_rect(Keyword.get(opts, :src_rect), src),
         {:ok, dst_rect} <- resolve_rect(Keyword.get(opts, :dst_rect), dst),
         {:ok, flag_h} <- resolve_blit_flags(opts),
         :ok <- validate_rotator_constraints(flag_h, src, dst, src_rect, dst_rect),
         src_overrides <- extract_directional_overrides(opts, :src),
         dst_overrides <- extract_directional_overrides(opts, :dst),
         {:ok, src_tuple} <- Surface.to_nif_tuple(src, src_overrides),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, dst_overrides),
         :ok <- ensure_nif_loaded() do
      case NIF.g2d_blit(ref, src_tuple, dst_tuple, src_rect, dst_rect, flag_h) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :g2d)}
      end
    end
  end

  @doc """
  Composites `src_surface` (RGB foreground) onto `dst_surface` (background)
  using a Porter-Duff blend mode (`G2D_CMD_BLD_H`), writing the composited
  result **in place into `dst_surface`**.

  The Allwinner G2D `OVL_U` blender requires `src_surface` to use an RGB pixel
  format and `src_rect` and `dst_rect` to have identical `{w, h}` dimensions.

  When `:alpha` is explicitly passed below `255` and `:alpha_mode` is omitted,
  foreground `:alpha_mode` defaults to `:mixer` so global alpha attenuation
  takes effect immediately.

  ## Options

    * `:mode` - Porter-Duff mode (`:src_over`, `:dst_over`, `:src`, `:dst`, `:clear`,
      `:copy`, `:src_in`, `:dst_in`, `:src_out`, `:dst_out`, `:src_atop`, `:dst_atop`,
      `:xor`; default `:src_over`).
    * `:src_rect` - Source `{x, y, w, h}` rectangle (defaults to full `src_surface`).
    * `:dst_rect` - Destination `{x, y, w, h}` rectangle (defaults to full `dst_surface`).
    * `:alpha` - Override foreground alpha (`0..255`).
    * `:alpha_mode` - Override foreground alpha mode (`:pixel | :global | :mixer`).
  """
  @spec blend(t(), Surface.t(), Surface.t(), keyword()) :: :ok | {:error, Error.t()}
  def blend(%__MODULE__{ref: ref}, %Surface{} = src, %Surface{} = dst, opts \\ [])
      when is_list(opts) do
    with :ok <- validate_opts_keys(opts, @blend_opts),
         {:ok, bld_cmd} <- resolve_blend_mode(Keyword.get(opts, :mode, :src_over)),
         :ok <- validate_blend_foreground(src),
         {:ok, src_rect} <- resolve_rect(Keyword.get(opts, :src_rect), src),
         {:ok, dst_rect} <- resolve_rect(Keyword.get(opts, :dst_rect), dst),
         :ok <- validate_blend_rects(src_rect, dst_rect),
         src_overrides <- extract_blend_src_overrides(opts),
         {:ok, src_tuple} <- Surface.to_nif_tuple(src, src_overrides),
         {:ok, dst_tuple} <- Surface.to_nif_tuple(dst, %{}),
         :ok <- ensure_nif_loaded() do
      case NIF.g2d_blend(ref, src_tuple, dst_tuple, src_rect, dst_rect, bld_cmd) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :g2d)}
      end
    end
  end

  defp ensure_nif_loaded do
    if NIF.loaded?() do
      :ok
    else
      {:error, Error.new(:nif_not_loaded, stage: :g2d)}
    end
  end

  defp valid_path?(@g2d_prefix <> suffix = path) when is_binary(path) do
    byte_size(path) < 4096 and
      :binary.match(path, <<0>>) == :nomatch and
      not String.contains?(suffix, "/") and
      not String.contains?(suffix, "..")
  end

  defp valid_path?(_), do: false

  defp validate_opts_keys(opts, allowed) do
    if Keyword.keyword?(opts) do
      unknown = Keyword.keys(opts) -- allowed

      if unknown == [] do
        :ok
      else
        {:error,
         Error.new(:invalid_options,
           stage: :g2d,
           message: "Unknown G2D option(s): #{inspect(unknown)}"
         )}
      end
    else
      {:error,
       Error.new(:invalid_options, stage: :g2d, message: "Options must be a keyword list")}
    end
  end

  defp validate_color(c) when is_integer(c) and c >= 0 and c <= 0xFFFFFFFF, do: :ok
  defp validate_color(_), do: {:error, Error.new(:invalid_options, stage: :g2d)}

  defp resolve_rect(nil, %Surface{width: w, height: h}), do: {:ok, {0, 0, w, h}}

  defp resolve_rect({x, y, w, h}, %Surface{format: fmt, width: sw, height: sh})
       when is_integer(x) and is_integer(y) and is_integer(w) and is_integer(h) do
    in_bounds? = x >= 0 and y >= 0 and w >= 2 and h >= 2 and x + w <= sw and y + h <= sh

    aligned? =
      case Surface.subsampling(fmt) do
        :none -> true
        :yuv422 -> rem(x, 2) == 0 and rem(w, 2) == 0
        :yuv420 -> rem(x, 2) == 0 and rem(y, 2) == 0 and rem(w, 2) == 0 and rem(h, 2) == 0
      end

    if in_bounds? and aligned? do
      {:ok, {x, y, w, h}}
    else
      {:error, Error.new(:invalid_rect, stage: :g2d)}
    end
  end

  defp resolve_rect(_, _), do: {:error, Error.new(:invalid_rect, stage: :g2d)}

  defp resolve_blit_flags(opts) do
    rotate = Keyword.get(opts, :rotate, 0)
    flip = Keyword.get(opts, :flip, :none)

    case {rotate, flip} do
      {0, :none} ->
        {:ok, 0x0000}

      {90, :none} ->
        {:ok, 0x0100}

      {180, :none} ->
        {:ok, 0x0200}

      {270, :none} ->
        {:ok, 0x0300}

      {0, :horizontal} ->
        {:ok, 0x1000}

      {0, :vertical} ->
        {:ok, 0x2000}

      {90, :horizontal} ->
        {:ok, 0x1100}

      {90, :vertical} ->
        {:ok, 0x2100}

      _ ->
        {:error,
         Error.new(:invalid_options,
           stage: :g2d,
           message: "Unsupported rotate/flip combination: #{inspect({rotate, flip})}"
         )}
    end
  end

  defp validate_rotator_constraints(0, _src, _dst, _src_rect, _dst_rect), do: :ok

  defp validate_rotator_constraints(
         flag_h,
         %Surface{format: src_fmt},
         %Surface{format: dst_fmt},
         {_sx, _sy, sw, sh},
         {_dx, _dy, dw, dh}
       ) do
    with {:ok, src_code} <- Surface.format_code(src_fmt),
         {:ok, dst_code} <- Surface.format_code(dst_fmt) do
      cond do
        src_code != dst_code ->
          {:error,
           Error.new(:invalid_options,
             stage: :g2d,
             message: "G2D rotator requires matching source and destination pixel formats"
           )}

        flag_h in [0x0100, 0x0300, 0x1100, 0x2100] and (dw != sh or dh != sw) ->
          {:error,
           Error.new(:invalid_dimensions,
             stage: :g2d,
             message: "G2D 90/270-degree rotation requires swapped dst dimensions (#{sh}x#{sw})"
           )}

        flag_h in [0x0200, 0x1000, 0x2000] and (dw != sw or dh != sh) ->
          {:error,
           Error.new(:invalid_dimensions,
             stage: :g2d,
             message:
               "G2D 180-degree rotation or flip requires matching dst dimensions (#{sw}x#{sh})"
           )}

        true ->
          :ok
      end
    end
  end

  defp validate_blend_foreground(%Surface{format: fmt}) do
    if Surface.rgb_format?(fmt) do
      :ok
    else
      {:error,
       Error.new(:invalid_options,
         stage: :g2d,
         message: "G2D blend foreground surface must use an RGB pixel format, got #{inspect(fmt)}"
       )}
    end
  end

  defp validate_blend_rects({_sx, _sy, sw, sh}, {_dx, _dy, dw, dh}) when sw == dw and sh == dh,
    do: :ok

  defp validate_blend_rects(_, _) do
    {:error,
     Error.new(:invalid_rect,
       stage: :g2d,
       message: "G2D blend source and destination rectangles must have equal dimensions"
     )}
  end

  defp resolve_blend_mode(mode) do
    case Map.fetch(@blend_modes, mode) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, Error.new(:invalid_options, stage: :g2d)}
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

  defp extract_directional_overrides(opts, :src) do
    extract_dir_map(opts, [
      {:src_gamut, :gamut},
      {:src_color_range, :color_range},
      {:src_alpha, :alpha},
      {:src_alpha_mode, :alpha_mode}
    ])
  end

  defp extract_directional_overrides(opts, :dst) do
    extract_dir_map(opts, [
      {:dst_gamut, :gamut},
      {:dst_color_range, :color_range},
      {:dst_alpha, :alpha},
      {:dst_alpha_mode, :alpha_mode}
    ])
  end

  defp extract_dir_map(opts, pairs) do
    Enum.reduce(pairs, %{}, fn {dir_key, base_key}, acc ->
      cond do
        Keyword.has_key?(opts, dir_key) ->
          Map.put(acc, base_key, Keyword.fetch!(opts, dir_key))

        Keyword.has_key?(opts, base_key) ->
          Map.put(acc, base_key, Keyword.fetch!(opts, base_key))

        true ->
          acc
      end
    end)
  end

  defp extract_blend_src_overrides(opts) do
    base = extract_surface_overrides(opts, [:alpha, :alpha_mode])

    case {Keyword.fetch(opts, :alpha), Keyword.has_key?(opts, :alpha_mode)} do
      {{:ok, a}, false} when is_integer(a) and a >= 0 and a < 255 ->
        Map.put(base, :alpha_mode, :mixer)

      _ ->
        base
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.G2D{path: path}, _opts) do
      concat(["#SunxiCedar.G2D<", path, ">"])
    end
  end
end
