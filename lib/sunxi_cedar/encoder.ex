defmodule SunxiCedar.Encoder do
  @moduledoc """
  Hardware video encoder backed by the isolated `SunxiCedar.Worker`.

  Supports `:h264`, `:hevc` (alias `:h265`), and `:jpeg` encoding from raw
  Elixir binaries, `%SunxiCedar.Frame{}` structs, `%SunxiCedar.G2D.Surface{}`
  structs, `%SunxiCedar.DmaBuf{}` handles, or external Linux DMA-BUF descriptors.

  For DMA-BUF inputs, the file descriptor is transferred out-of-band over the
  private `AF_UNIX` `SCM_RIGHTS` channel (avoiding BEAM heap copies and Erlang
  Port pipe serialization of raw YUV frames); inside the isolated worker, the
  DMA-BUF is mapped (`mmap` + `DMA_BUF_IOCTL_SYNC`) and copied into CedarX's
  16-byte-aligned encoder input buffer pool.
  """

  alias SunxiCedar.{DmaBuf, Error, Frame, Packet, Protocol, Worker}
  alias SunxiCedar.G2D.Surface

  @min_dim 16
  @max_dim 4096
  @max_fd 0x7FFFFFFF
  @max_u32 0xFFFFFFFF
  @min_i64 -0x8000000000000000
  @max_i64 0x7FFFFFFFFFFFFFFF

  @enforce_keys [:worker, :worker_ref, :id, :codec, :width, :height, :input_format, :header]
  defstruct [:worker, :worker_ref, :id, :codec, :width, :height, :input_format, :header]

  @type codec :: :h264 | :hevc | :h265 | :jpeg
  @type input_format :: :nv12 | :nv21 | :yuv420p | :i420 | :yv12

  @type dmabuf_input ::
          DmaBuf.t()
          | Surface.t()
          | {:dmabuf, pos_integer() | map(), pos_integer()}
          | {:dmabuf, map()}
          | struct()
          | %{required(:fd) => pos_integer(), required(:size) => pos_integer()}
          | %{required(:fd) => pos_integer(), required(:byte_size) => pos_integer()}

  @type frame_input :: binary() | Frame.t() | dmabuf_input()

  @type t :: %__MODULE__{
          worker: GenServer.server(),
          worker_ref: reference(),
          id: pos_integer(),
          codec: :h264 | :hevc | :jpeg,
          width: pos_integer(),
          height: pos_integer(),
          input_format: :nv12 | :nv21 | :yuv420p | :yv12,
          header: binary()
        }

  @doc """
  Opens and initializes a hardware encoder on `worker`.

  Retrieves the H.264 SPS/PPS or HEVC VPS/SPS/PPS header immediately; access it
  via `header/1`.

  ## Options

    * `:codec` (required) - `:h264`, `:hevc` (`:h265`), or `:jpeg`.
    * `:width` (required) - Even integer in `16..4096`.
    * `:height` (required) - Even integer in `16..4096`.
    * `:input_format` - `:nv12`, `:nv21`, `:yuv420p` (`:i420`), or `:yv12` (default `:nv12`).
    * `:fps` - Target framerate in `1..240` (default `30`).
    * `:bitrate` - Target bitrate in bits/sec in `10_000..200_000_000` (default `2_000_000`).
    * `:gop` - Keyframe interval in frames in `1..10_000` (default `30`).
    * `:quality` - JPEG quality `1..100` (default `80`).
    * `:qp_min` - Minimum QP `1..51` (default `10`).
    * `:qp_max` - Maximum QP `qp_min..51` (defaults to `max(48, qp_min)` when omitted).
    * `:qp_init` - Initial QP `qp_min..qp_max` (defaults to `30` clamped into `qp_min..qp_max`).
    * `:profile` - H.264 `:baseline | :main | :high` or integer profile code.
    * `:level` - Integer codec level (defaults to `41`/`123` for up to 1080p,
      `51`/`153` when `width > 1920` or `height > 1088`).
    * `:timeout` - RPC timeout in milliseconds, `:infinity`, or `:default`.
  """
  @spec open(GenServer.server(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def open(worker, opts) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :encoder_open)},
         codec_opt <- Keyword.get(opts, :codec),
         {:ok, codec_code} <- fetch_codec(codec_opt),
         norm_codec <- normalize_codec(codec_opt),
         in_fmt_opt <- Keyword.get(opts, :input_format, :nv12),
         {:ok, in_fmt_code} <- fetch_input_format(in_fmt_opt),
         {:ok, width} <- validate_enc_dim(Keyword.get(opts, :width), :width),
         {:ok, height} <- validate_enc_dim(Keyword.get(opts, :height), :height),
         {:ok, fps} <- validate_u32_range(Keyword.get(opts, :fps, 30), 1, 240, :fps),
         {:ok, bitrate} <-
           validate_u32_range(
             Keyword.get(opts, :bitrate, 2_000_000),
             10_000,
             200_000_000,
             :bitrate
           ),
         {:ok, gop} <- validate_u32_range(Keyword.get(opts, :gop, 30), 1, 10_000, :gop),
         {:ok, quality} <- validate_u32_range(Keyword.get(opts, :quality, 80), 1, 100, :quality),
         {:ok, qp_min} <- validate_u32_range(Keyword.get(opts, :qp_min, 10), 1, 51, :qp_min),
         default_qp_max <- max(48, qp_min),
         {:ok, qp_max} <-
           validate_u32_range(Keyword.get(opts, :qp_max, default_qp_max), qp_min, 51, :qp_max),
         default_qp_init <- 30 |> max(qp_min) |> min(qp_max),
         {:ok, qp_init} <-
           validate_u32_range(
             Keyword.get(opts, :qp_init, default_qp_init),
             qp_min,
             qp_max,
             :qp_init
           ),
         {:ok, profile} <- resolve_profile(norm_codec, Keyword.get(opts, :profile)),
         {:ok, level} <- resolve_level(norm_codec, Keyword.get(opts, :level), width, height),
         {:ok, timeout} <- Worker.parse_timeout_opt(opts),
         {:ok, {id, hdr, worker_ref}} <-
           Worker.rpc(
             worker,
             :enc_open,
             :none,
             {codec_code, in_fmt_code, width, height, fps, bitrate, gop, quality, qp_min, qp_max,
              qp_init, profile, level},
             nil,
             timeout
           ) do
      {:ok,
       %__MODULE__{
         worker: worker,
         worker_ref: worker_ref,
         id: id,
         codec: norm_codec,
         width: width,
         height: height,
         input_format: normalize_input_format(in_fmt_opt),
         header: hdr
       }}
    end
  end

  @doc """
  Opens an encoder with `opts`, invokes `fun.(encoder)`, and guarantees
  deterministic cleanup via `close/2` afterward.
  """
  @spec with_encoder(GenServer.server(), keyword(), (t() -> result)) ::
          result | {:error, Error.t()}
        when result: var
  def with_encoder(worker, opts, fun) when is_list(opts) and is_function(fun, 1) do
    case open(worker, opts) do
      {:ok, enc} ->
        call_opts = Keyword.take(opts, [:timeout])

        try do
          fun.(enc)
        after
          try do
            _ = close(enc, call_opts)
          catch
            _, _ -> :ok
          end
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns the codec parameter set header (H.264 SPS/PPS or HEVC VPS/SPS/PPS)
  obtained when opening the encoder. Returns `<<>>` for `:jpeg`.
  """
  @spec header(t()) :: binary()
  def header(%__MODULE__{header: hdr}), do: hdr

  @doc """
  Returns the exact packed byte size required for one raw input frame.
  """
  @spec frame_bytes(t()) :: pos_integer()
  def frame_bytes(%__MODULE__{width: w, height: h}), do: div(w * h * 3, 2)

  @doc """
  Encodes a single raw YUV frame from a packed binary, `%SunxiCedar.Frame{}`,
  `%SunxiCedar.G2D.Surface{}`, `%SunxiCedar.DmaBuf{}`, or external DMA-BUF
  descriptor (`{:dmabuf, fd, size}`, `%{fd: fd, size: size}`, or a struct
  implementing `fd/1`).

  When `input` is a `%SunxiCedar.Frame{}`, its `:width`, `:height`, and `:format`
  are validated against the encoder and `:pts` defaults to `frame.pts`.

  ## Options

    * `:pts` - Signed 64-bit presentation timestamp in microseconds (defaults to
      `frame.pts` for `%SunxiCedar.Frame{}` inputs, or `0`).
    * `:force_keyframe` - Request an IDR/keyframe for this frame (default `false`).
    * `:prepend_header` - When `true`, prepends `header(enc)` onto emitted
      keyframes for H.264/HEVC streams (default `false`).
    * `:timeout` - RPC timeout in milliseconds, `:infinity`, or `:default`.
  """
  @spec encode(t(), frame_input(), keyword()) :: {:ok, Packet.t()} | {:error, Error.t()}
  def encode(%__MODULE__{} = enc, input, opts \\ []) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :encoder_encode)},
         default_pts <- default_input_pts(input),
         {:ok, pts} <- validate_pts(Keyword.get(opts, :pts, default_pts)),
         {:ok, flags} <- resolve_encode_flags(opts),
         {:ok, prepend_header} <- validate_bool_opt(opts, :prepend_header, false),
         {:ok, timeout} <- Worker.parse_timeout_opt(opts),
         {:ok, op, payload} <- prepare_input(enc, input, pts, flags),
         {:ok, %Packet{} = pkt} <-
           Worker.rpc(
             enc.worker,
             op,
             {:handle, enc.id, enc.worker_ref},
             payload,
             enc.codec,
             timeout
           ) do
      if prepend_header and pkt.keyframe and byte_size(enc.header) > 0 do
        {:ok, %Packet{pkt | data: enc.header <> pkt.data}}
      else
        {:ok, pkt}
      end
    end
  end

  @doc """
  Convenience one-shot helper that opens a `:jpeg` encoder, encodes a single
  frame (binary, `%SunxiCedar.Frame{}`, `%SunxiCedar.G2D.Surface{}`, or DMA-BUF),
  closes the encoder, and returns the raw JPEG binary.

  When `input` is a `%SunxiCedar.Frame{}` or `%SunxiCedar.G2D.Surface{}`,
  `:width`, `:height`, and `:input_format` are inferred automatically if omitted.
  """
  @spec encode_jpeg(GenServer.server(), frame_input(), keyword()) ::
          {:ok, binary()} | {:error, Error.t()}
  def encode_jpeg(worker, input, opts \\ []) when is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, Error.new(:invalid_options, stage: :encoder_open)}
    else
      inferred = infer_jpeg_opts(input)
      open_opts = inferred |> Keyword.merge(opts) |> Keyword.put(:codec, :jpeg)
      encode_opts = Keyword.take(opts, [:pts, :timeout])

      with_encoder(worker, open_opts, fn enc ->
        case encode(enc, input, encode_opts) do
          {:ok, %Packet{data: jpeg_bytes}} -> {:ok, jpeg_bytes}
          {:error, _} = err -> err
        end
      end)
    end
  end

  @doc """
  Closes `encoder` and releases its allocated input buffers and CedarX context.

  Idempotent on the live owning worker (closing an already-closed handle returns `:ok`).
  Returns `{:error, %SunxiCedar.Error{reason: :stale_handle}}` if the worker restarted.
  """
  @spec close(t(), keyword()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{} = enc, opts \\ []) when is_list(opts) do
    with {:ok, timeout} <- Worker.parse_timeout_opt(opts) do
      case Worker.rpc(
             enc.worker,
             :enc_close,
             {:handle, enc.id, enc.worker_ref},
             :empty,
             nil,
             timeout
           ) do
        {:ok, :ok} -> :ok
        {:error, %Error{reason: :slot_not_found}} -> :ok
        {:error, %Error{}} = err -> err
      end
    end
  end

  defp default_input_pts(%Frame{pts: pts}), do: pts
  defp default_input_pts(_), do: 0

  defp infer_jpeg_opts(%Frame{width: w, height: h, format: fmt}),
    do: [width: w, height: h, input_format: fmt]

  defp infer_jpeg_opts(%Surface{width: w, height: h, format: fmt}),
    do: [width: w, height: h, input_format: fmt]

  defp infer_jpeg_opts(_), do: []

  defp prepare_input(enc, %Frame{width: w, height: h, format: fmt, data: bin}, pts, flags) do
    cond do
      w != enc.width or h != enc.height ->
        {:error,
         Error.new(:invalid_dimensions,
           stage: :encoder_encode,
           message: "Frame dimensions #{w}x#{h} do not match encoder #{enc.width}x#{enc.height}"
         )}

      normalize_input_format(fmt) != enc.input_format ->
        {:error,
         Error.new(:invalid_format,
           stage: :encoder_encode,
           message:
             "Frame format #{inspect(fmt)} does not match encoder input_format #{inspect(enc.input_format)}"
         )}

      true ->
        prepare_input(enc, bin, pts, flags)
    end
  end

  defp prepare_input(
         enc,
         %Surface{width: w, height: h, format: fmt, align: align, buf: buf},
         pts,
         flags
       ) do
    cond do
      w != enc.width or h != enc.height ->
        {:error,
         Error.new(:invalid_dimensions,
           stage: :encoder_encode,
           message: "Surface dimensions #{w}x#{h} do not match encoder #{enc.width}x#{enc.height}"
         )}

      normalize_input_format(fmt) != enc.input_format ->
        {:error,
         Error.new(:invalid_format,
           stage: :encoder_encode,
           message:
             "Surface format #{inspect(fmt)} does not match encoder input_format #{inspect(enc.input_format)}"
         )}

      align != {0, 0, 0} ->
        {:error,
         Error.new(:invalid_surface,
           stage: :encoder_encode,
           message: "Encoder requires a tightly packed surface (align: {0, 0, 0})"
         )}

      true ->
        prepare_surface_buf(enc, buf, pts, flags)
    end
  end

  defp prepare_input(enc, bin, pts, flags) when is_binary(bin) do
    expected = frame_bytes(enc)

    cond do
      byte_size(bin) != expected ->
        {:error,
         Error.new(:invalid_size,
           stage: :encoder_encode,
           message:
             "Expected #{expected} bytes for #{enc.width}x#{enc.height} #{enc.input_format}, got #{byte_size(bin)}"
         )}

      byte_size(bin) + 25 > Protocol.max_frame_bytes() ->
        {:error, Error.new(:frame_too_large, stage: :encoder_encode)}

      true ->
        {:ok, :enc_encode, {pts, flags, bin}}
    end
  end

  defp prepare_input(enc, %DmaBuf{ref: ref, size: sz}, pts, flags) do
    expected = frame_bytes(enc)

    if is_integer(sz) and sz >= expected do
      {:ok, :enc_encode_dmabuf, {pts, flags, {:owned_dmabuf, ref}, sz}}
    else
      {:error,
       Error.new(:invalid_size,
         stage: :dmabuf,
         message: "DMA-BUF size #{inspect(sz)} is smaller than required #{expected} bytes"
       )}
    end
  end

  defp prepare_input(enc, desc, pts, flags) do
    expected = frame_bytes(enc)

    case extract_dmabuf_desc(desc) do
      {:ok, fd, sz} when sz >= expected ->
        {:ok, :enc_encode_dmabuf, {pts, flags, fd, sz}}

      {:ok, _fd, sz} ->
        {:error,
         Error.new(:invalid_size,
           stage: :dmabuf,
           message: "DMA-BUF size #{sz} is smaller than required #{expected} bytes"
         )}

      {:error, %Error{} = err} ->
        {:error, err}

      :error ->
        {:error,
         Error.new(:invalid_dmabuf,
           stage: :dmabuf,
           message:
             "Input must be a frame binary, %SunxiCedar.Frame{}, %SunxiCedar.G2D.Surface{}, %SunxiCedar.DmaBuf{}, or DMA-BUF descriptor"
         )}
    end
  end

  defp prepare_surface_buf(enc, %DmaBuf{} = dmabuf, pts, flags),
    do: prepare_input(enc, dmabuf, pts, flags)

  defp prepare_surface_buf(enc, fd, pts, flags)
       when is_integer(fd) and fd > 2 and fd <= @max_fd do
    {:ok, :enc_encode_dmabuf, {pts, flags, fd, frame_bytes(enc)}}
  end

  defp prepare_surface_buf(enc, buf, pts, flags) when is_map(buf) do
    if Map.has_key?(buf, :size) or Map.has_key?(buf, :byte_size) do
      prepare_input(enc, buf, pts, flags)
    else
      prepare_input(enc, {:dmabuf, buf, frame_bytes(enc)}, pts, flags)
    end
  end

  defp prepare_surface_buf(_enc, _buf, _pts, _flags) do
    {:error, Error.new(:invalid_dmabuf, stage: :dmabuf)}
  end

  defp extract_dmabuf_desc({:dmabuf, fd, sz})
       when is_integer(fd) and fd > 2 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc({:dmabuf, buf, sz})
       when is_struct(buf) and is_integer(sz) and sz > 0 and sz <= @max_u32 do
    with {:ok, fd} <- resolve_struct_fd(buf) do
      {:ok, fd, sz}
    end
  end

  defp extract_dmabuf_desc({:dmabuf, %{fd: fd}, sz})
       when is_integer(fd) and fd > 2 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc({:dmabuf, map}) when is_map(map), do: extract_dmabuf_desc(map)

  defp extract_dmabuf_desc(buf) when is_struct(buf) do
    with {:ok, fd} <- resolve_struct_fd(buf),
         {:ok, sz} <- extract_map_size(buf) do
      {:ok, fd, sz}
    end
  end

  defp extract_dmabuf_desc(%{fd: fd, size: sz})
       when is_integer(fd) and fd > 2 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc(%{fd: fd, byte_size: sz})
       when is_integer(fd) and fd > 2 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc(_), do: :error

  defp resolve_struct_fd(buf) do
    mod = buf.__struct__

    if function_exported?(mod, :fd, 1) do
      case mod.fd(buf) do
        {:ok, fd} when is_integer(fd) and fd > 2 and fd <= @max_fd ->
          {:ok, fd}

        {:error, %Error{} = err} ->
          {:error, err}

        {:error, reason} ->
          {:error, Error.from_nif(reason, :dmabuf)}

        _ ->
          :error
      end
    else
      case Map.fetch(buf, :fd) do
        {:ok, fd} when is_integer(fd) and fd > 2 and fd <= @max_fd -> {:ok, fd}
        _ -> :error
      end
    end
  end

  defp extract_map_size(map) do
    case Map.get(map, :size, Map.get(map, :byte_size)) do
      sz when is_integer(sz) and sz > 0 and sz <= @max_u32 -> {:ok, sz}
      _ -> :error
    end
  end

  defp normalize_codec(:h265), do: :hevc
  defp normalize_codec(c), do: c

  defp normalize_input_format(:i420), do: :yuv420p
  defp normalize_input_format(f), do: f

  defp fetch_codec(codec) do
    case Protocol.enc_codec_code(codec) do
      {:ok, code} ->
        {:ok, code}

      :error ->
        {:error,
         Error.new(:invalid_options,
           stage: :encoder_open,
           message: "Invalid encoder :codec #{inspect(codec)}"
         )}
    end
  end

  defp fetch_input_format(fmt) do
    case Protocol.enc_input_format_code(fmt) do
      {:ok, code} ->
        {:ok, code}

      :error ->
        {:error,
         Error.new(:invalid_options,
           stage: :encoder_open,
           message: "Invalid encoder :input_format #{inspect(fmt)}"
         )}
    end
  end

  defp validate_enc_dim(v, _name)
       when is_integer(v) and v >= @min_dim and v <= @max_dim and rem(v, 2) == 0 do
    {:ok, v}
  end

  defp validate_enc_dim(v, name) do
    {:error,
     Error.new(:invalid_dimensions,
       stage: :encoder_open,
       message:
         "Encoder #{inspect(name)} must be an even integer in #{@min_dim}..#{@max_dim}, got #{inspect(v)}"
     )}
  end

  defp validate_u32_range(v, min_v, max_v, _name)
       when is_integer(v) and v >= min_v and v <= max_v do
    {:ok, v}
  end

  defp validate_u32_range(v, min_v, max_v, name) do
    {:error,
     Error.new(:invalid_options,
       stage: :encoder_open,
       message: "Invalid #{inspect(name)} (expected #{min_v}..#{max_v}), got #{inspect(v)}"
     )}
  end

  defp resolve_profile(:h264, nil), do: {:ok, 100}
  defp resolve_profile(:h264, :baseline), do: {:ok, 66}
  defp resolve_profile(:h264, :main), do: {:ok, 77}
  defp resolve_profile(:h264, :high), do: {:ok, 100}
  defp resolve_profile(:hevc, nil), do: {:ok, 1}
  defp resolve_profile(:hevc, :main), do: {:ok, 1}
  defp resolve_profile(:jpeg, nil), do: {:ok, 0}

  defp resolve_profile(_codec, p) when is_integer(p) and p >= 0 and p <= 0xFFFF, do: {:ok, p}

  defp resolve_profile(_codec, p) do
    {:error,
     Error.new(:invalid_options, stage: :encoder_open, message: "Invalid :profile #{inspect(p)}")}
  end

  defp resolve_level(:h264, nil, w, h) when w > 1920 or h > 1088, do: {:ok, 51}
  defp resolve_level(:h264, nil, _w, _h), do: {:ok, 41}
  defp resolve_level(:hevc, nil, w, h) when w > 1920 or h > 1088, do: {:ok, 153}
  defp resolve_level(:hevc, nil, _w, _h), do: {:ok, 123}
  defp resolve_level(:jpeg, nil, _w, _h), do: {:ok, 0}

  defp resolve_level(_codec, l, _w, _h) when is_integer(l) and l >= 0 and l <= 0xFFFF,
    do: {:ok, l}

  defp resolve_level(_codec, l, _w, _h) do
    {:error,
     Error.new(:invalid_options, stage: :encoder_open, message: "Invalid :level #{inspect(l)}")}
  end

  defp validate_pts(pts) when is_integer(pts) and pts >= @min_i64 and pts <= @max_i64,
    do: {:ok, pts}

  defp validate_pts(other) do
    {:error,
     Error.new(:invalid_options,
       stage: :encoder_encode,
       message: "Invalid :pts (must be signed 64-bit integer): #{inspect(other)}"
     )}
  end

  defp resolve_encode_flags(opts) do
    with {:ok, force?} <- validate_bool_opt(opts, :force_keyframe, false) do
      {:ok, if(force?, do: 1, else: 0)}
    end
  end

  defp validate_bool_opt(opts, key, default) do
    case Keyword.get(opts, key, default) do
      v when is_boolean(v) ->
        {:ok, v}

      other ->
        {:error,
         Error.new(:invalid_options,
           stage: :encoder_encode,
           message: "Invalid #{inspect(key)} #{inspect(other)}"
         )}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.Encoder{} = e, _opts) do
      concat([
        "#SunxiCedar.Encoder<id=",
        to_string(e.id),
        ", codec=",
        inspect(e.codec),
        ", ",
        to_string(e.width),
        "x",
        to_string(e.height),
        " ",
        inspect(e.input_format),
        ">"
      ])
    end
  end
end
