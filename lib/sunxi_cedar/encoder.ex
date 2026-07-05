defmodule SunxiCedar.Encoder do
  @moduledoc """
  Hardware video encoder backed by the isolated `SunxiCedar.Worker`.

  Supports `:h264`, `:hevc` (alias `:h265`), and `:jpeg` encoding from either
  raw Elixir binaries or zero-copy Linux DMA-BUF file descriptors transmitted
  over `AF_UNIX` `SCM_RIGHTS`.
  """

  alias SunxiCedar.{DmaBuf, Error, Packet, Protocol, Worker}

  @min_dim 16
  @max_dim 4096
  @max_fd 0x7FFFFFFF
  @max_u32 0xFFFFFFFF

  @enforce_keys [:worker, :worker_ref, :id, :codec, :width, :height, :input_format, :header]
  defstruct [:worker, :worker_ref, :id, :codec, :width, :height, :input_format, :header]

  @type codec :: :h264 | :hevc | :h265 | :jpeg
  @type input_format :: :nv12 | :nv21 | :yuv420p | :i420 | :yv12

  @type dmabuf_input ::
          DmaBuf.t()
          | {:dmabuf, non_neg_integer() | map(), pos_integer()}
          | {:dmabuf, map()}
          | %{required(:fd) => non_neg_integer(), required(:size) => pos_integer()}
          | %{required(:fd) => non_neg_integer(), required(:byte_size) => pos_integer()}

  @type frame_input :: binary() | dmabuf_input()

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
    * `:fps` - Target framerate (default `30`).
    * `:bitrate` - Target bitrate in bits/sec (default `2_000_000`).
    * `:gop` - Keyframe interval in frames (default `30`).
    * `:quality` - JPEG quality `1..100` (default `80`).
    * `:qp_min` - Minimum QP `1..51` (default `10`).
    * `:qp_max` - Maximum QP `1..51` (default `48`).
    * `:qp_init` - Initial QP `1..51` (default `30`).
    * `:profile` - H.264 `:baseline | :main | :high` or integer profile code.
    * `:level` - Integer codec level (default `41` for H.264 4.1, `123` for HEVC 4.1).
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
         {:ok, qp_max} <- validate_u32_range(Keyword.get(opts, :qp_max, 48), qp_min, 51, :qp_max),
         {:ok, qp_init} <-
           validate_u32_range(Keyword.get(opts, :qp_init, 30), qp_min, qp_max, :qp_init),
         {:ok, profile} <- resolve_profile(norm_codec, Keyword.get(opts, :profile)),
         {:ok, level} <- resolve_level(norm_codec, Keyword.get(opts, :level)),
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
  Encodes a single raw YUV frame from either a packed binary or a DMA-BUF
  descriptor (`%SunxiCedar.DmaBuf{}`, `{:dmabuf, fd, size}`, or `%{fd: fd, size: size}`).

  ## Options

    * `:pts` - Presentation timestamp in microseconds (default `0`).
    * `:force_keyframe` - Request an IDR/keyframe for this frame (default `false`).
    * `:timeout` - RPC timeout in milliseconds, `:infinity`, or `:default`.
  """
  @spec encode(t(), frame_input(), keyword()) :: {:ok, Packet.t()} | {:error, Error.t()}
  def encode(%__MODULE__{} = enc, input, opts \\ []) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :encoder_encode)},
         {:ok, pts} <- validate_pts(Keyword.get(opts, :pts, 0)),
         {:ok, flags} <- resolve_encode_flags(opts),
         {:ok, timeout} <- Worker.parse_timeout_opt(opts),
         {:ok, op, payload} <- prepare_input(enc, input, pts, flags) do
      Worker.rpc(
        enc.worker,
        op,
        {:handle, enc.id, enc.worker_ref},
        payload,
        enc.codec,
        timeout
      )
    end
  end

  @doc """
  Closes `encoder` and releases its allocated input buffers and CedarX context.
  """
  @spec close(t(), keyword()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{} = enc, opts \\ []) when is_list(opts) do
    with {:ok, timeout} <- Worker.parse_timeout_opt(opts),
         {:ok, :ok} <-
           Worker.rpc(
             enc.worker,
             :enc_close,
             {:handle, enc.id, enc.worker_ref},
             :empty,
             nil,
             timeout
           ) do
      :ok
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

  defp prepare_input(enc, %DmaBuf{size: sz} = dmabuf, pts, flags) do
    expected = frame_bytes(enc)

    with {:ok, fd} <- resolve_owned_dmabuf_fd(dmabuf) do
      if sz < expected do
        {:error,
         Error.new(:invalid_size,
           stage: :dmabuf,
           message: "DMA-BUF size #{sz} is smaller than required #{expected} bytes"
         )}
      else
        {:ok, :enc_encode_dmabuf, {pts, flags, fd, sz}}
      end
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

      :error ->
        {:error,
         Error.new(:invalid_dmabuf,
           stage: :dmabuf,
           message: "Input must be a frame binary, %SunxiCedar.DmaBuf{}, or DMA-BUF descriptor"
         )}
    end
  end

  defp resolve_owned_dmabuf_fd(%DmaBuf{} = dmabuf) do
    case DmaBuf.fd(dmabuf) do
      {:ok, fd} -> {:ok, fd}
      {:error, :closed} -> {:error, Error.new(:closed, stage: :dmabuf)}
      {:error, reason} -> {:error, Error.new(reason, stage: :dmabuf)}
    end
  end

  defp extract_dmabuf_desc({:dmabuf, fd, sz})
       when is_integer(fd) and fd >= 0 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc({:dmabuf, %{fd: fd}, sz})
       when is_integer(fd) and fd >= 0 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc({:dmabuf, map}) when is_map(map), do: extract_dmabuf_desc(map)

  defp extract_dmabuf_desc(%{fd: fd, size: sz})
       when is_integer(fd) and fd >= 0 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc(%{fd: fd, byte_size: sz})
       when is_integer(fd) and fd >= 0 and fd <= @max_fd and
              is_integer(sz) and sz > 0 and sz <= @max_u32 do
    {:ok, fd, sz}
  end

  defp extract_dmabuf_desc(_), do: :error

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

  defp resolve_level(:h264, nil), do: {:ok, 41}
  defp resolve_level(:hevc, nil), do: {:ok, 123}
  defp resolve_level(:jpeg, nil), do: {:ok, 0}
  defp resolve_level(_codec, l) when is_integer(l) and l >= 0 and l <= 0xFFFF, do: {:ok, l}

  defp resolve_level(_codec, l) do
    {:error,
     Error.new(:invalid_options, stage: :encoder_open, message: "Invalid :level #{inspect(l)}")}
  end

  defp validate_pts(pts) when is_integer(pts), do: {:ok, pts}

  defp validate_pts(other) do
    {:error,
     Error.new(:invalid_options,
       stage: :encoder_encode,
       message: "Invalid :pts #{inspect(other)}"
     )}
  end

  defp resolve_encode_flags(opts) do
    case Keyword.get(opts, :force_keyframe, false) do
      true ->
        {:ok, 1}

      false ->
        {:ok, 0}

      other ->
        {:error,
         Error.new(:invalid_options,
           stage: :encoder_encode,
           message: "Invalid :force_keyframe #{inspect(other)}"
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
