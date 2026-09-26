defmodule SunxiCedar.Decoder do
  @moduledoc """
  Hardware video decoder backed by the isolated `SunxiCedar.Worker`.

  Supports `:h264`, `:hevc` (alias `:h265`), `:mjpeg` (alias `:jpeg`), `:vp8`,
  and `:vp9` decoding to packed `:yuv420p` (alias `:i420`) or `:nv12`
  `%SunxiCedar.Frame{}` structs.

  For `:hevc`, `:vp8`, and `:vp9`, requesting `:yuv420p` output automatically
  configures CedarX for `NV12` and deinterleaves chroma planes in C using
  `nLineStride`, avoiding hardware planar chroma alignment issues.
  """

  alias SunxiCedar.{BitStream, Error, Frame, Protocol, Worker}

  @default_vbv_size 4 * 1024 * 1024
  @default_smooth_frames 2
  @max_dim 8192
  @max_packet_bytes 32 * 1024 * 1024
  @min_i64 -0x8000000000000000
  @max_i64 0x7FFFFFFFFFFFFFFF

  @enforce_keys [:worker, :worker_ref, :id, :codec, :format]
  defstruct [:worker, :worker_ref, :id, :codec, :format, width: 0, height: 0]

  @type codec :: :h264 | :hevc | :h265 | :mjpeg | :jpeg | :vp8 | :vp9
  @type output_format :: :yuv420p | :i420 | :nv12

  @type t :: %__MODULE__{
          worker: GenServer.server(),
          worker_ref: reference(),
          id: pos_integer(),
          codec: :h264 | :hevc | :mjpeg | :vp8 | :vp9,
          format: :yuv420p | :nv12,
          width: non_neg_integer(),
          height: non_neg_integer()
        }

  @doc """
  Opens a hardware decoder instance on `worker`.

  ## Options

    * `:codec` (required) - `:h264`, `:hevc` (`:h265`), `:mjpeg` (`:jpeg`), `:vp8`, or `:vp9`.
    * `:format` - Output pixel format (`:yuv420p`, `:i420`, or `:nv12`, default `:yuv420p`).
    * `:width` - Optional initial width hint (`0..8192`, default `0`).
    * `:height` - Optional initial height hint (`0..8192`, default `0`).
    * `:vbv_size` - Stream ring buffer size in bytes (default `4_194_304`).
    * `:smooth_frames` - Extra reference/smooth display buffers (`0..16`, default `2`).
    * `:timeout` - RPC timeout in milliseconds, `:infinity`, or `:default`.
  """
  @spec open(GenServer.server(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def open(worker, opts) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :decoder_open)},
         codec_opt <- Keyword.get(opts, :codec),
         {:ok, codec_code} <- fetch_codec(codec_opt),
         fmt <- Keyword.get(opts, :format, :yuv420p),
         {:ok, fmt_code} <- fetch_format(fmt),
         {:ok, width} <- validate_dim(Keyword.get(opts, :width, 0)),
         {:ok, height} <- validate_dim(Keyword.get(opts, :height, 0)),
         {:ok, vbv_size} <- validate_pos_u32(Keyword.get(opts, :vbv_size, @default_vbv_size)),
         {:ok, smooth} <-
           validate_smooth(Keyword.get(opts, :smooth_frames, @default_smooth_frames)),
         {:ok, timeout} <- Worker.parse_timeout_opt(opts),
         {:ok, {id, worker_ref}} <-
           Worker.rpc(
             worker,
             :dec_open,
             :none,
             {codec_code, fmt_code, width, height, vbv_size, smooth},
             nil,
             timeout
           ) do
      {:ok,
       %__MODULE__{
         worker: worker,
         worker_ref: worker_ref,
         id: id,
         codec: normalize_codec(codec_opt),
         format: normalize_format(fmt),
         width: width,
         height: height
       }}
    end
  end

  @doc """
  Opens a decoder with `opts`, passes it to `fun.(decoder)`, and guarantees
  deterministic cleanup via `close/2` afterward.
  """
  @spec with_decoder(GenServer.server(), keyword(), (t() -> result)) ::
          result | {:error, Error.t()}
        when result: var
  def with_decoder(worker, opts, fun) when is_list(opts) and is_function(fun, 1) do
    case open(worker, opts) do
      {:ok, dec} ->
        call_opts = Keyword.take(opts, [:timeout])

        try do
          fun.(dec)
        after
          try do
            _ = close(dec, call_opts)
          catch
            _, _ -> :ok
          end
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Pushes one encoded access unit or frame packet into `decoder` and returns any
  decoded `%SunxiCedar.Frame{}`s ready so far.

  ## Options

    * `:pts` - Signed 64-bit presentation timestamp in microseconds (default `0`).
    * `:timeout` - RPC timeout in milliseconds, `:infinity`, or `:default`.
  """
  @spec push(t(), binary(), keyword()) :: {:ok, [Frame.t()]} | {:error, Error.t()}
  def push(%__MODULE__{} = dec, data, opts \\ []) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :decoder_push)},
         :ok <- validate_packet_data(data),
         {:ok, pts} <- validate_pts(Keyword.get(opts, :pts, 0)),
         {:ok, timeout} <- Worker.parse_timeout_opt(opts) do
      Worker.rpc(
        dec.worker,
        :dec_push,
        {:handle, dec.id, dec.worker_ref},
        {pts, 0, data},
        nil,
        timeout
      )
    end
  end

  @doc """
  Signals end-of-stream and drains all remaining buffered frames from `decoder`.
  """
  @spec flush(t(), keyword()) :: {:ok, [Frame.t()]} | {:error, Error.t()}
  def flush(%__MODULE__{} = dec, opts \\ []) when is_list(opts) do
    with {:ok, timeout} <- Worker.parse_timeout_opt(opts) do
      Worker.rpc(dec.worker, :dec_flush, {:handle, dec.id, dec.worker_ref}, :empty, nil, timeout)
    end
  end

  @doc """
  Closes `decoder` and releases its CedarX decoder context inside the worker.

  Idempotent on the live owning worker (closing an already-closed handle returns `:ok`).
  Returns `{:error, %SunxiCedar.Error{reason: :stale_handle}}` if the worker restarted.
  """
  @spec close(t(), keyword()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{} = dec, opts \\ []) when is_list(opts) do
    with {:ok, timeout} <- Worker.parse_timeout_opt(opts) do
      case Worker.rpc(
             dec.worker,
             :dec_close,
             {:handle, dec.id, dec.worker_ref},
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

  @doc """
  Convenience helper that splits an entire Annex-B H.264/HEVC bitstream, MJPEG
  stream, or VP8/VP9 IVF container into packets, decodes all frames, flushes,
  and guarantees decoder cleanup.

  ## Options

    * `:codec` - `:h264`, `:hevc` (`:h265`), `:mjpeg` (`:jpeg`), `:vp8`, `:vp9`, or `:auto`
      (auto-detects IVF `"DKIF"` and JPEG SOI `0xFF 0xD8`; default `:auto`).
    * All `open/2` options (`:format`, `:width`, `:height`, `:vbv_size`, `:smooth_frames`, `:timeout`).
  """
  @spec decode_all(GenServer.server(), binary(), keyword()) ::
          {:ok, [Frame.t()]} | {:error, Error.t()}
  def decode_all(worker, bitstream, opts \\ []) when is_binary(bitstream) and is_list(opts) do
    with true <-
           Keyword.keyword?(opts) ||
             {:error, Error.new(:invalid_options, stage: :bitstream)},
         {:ok, codec, open_hints, packets} <- extract_packets(bitstream, opts),
         open_opts <- opts |> Keyword.merge(open_hints) |> Keyword.put(:codec, codec) do
      call_opts = Keyword.take(opts, [:timeout])

      with_decoder(worker, open_opts, fn dec ->
        with {:ok, pushed_frames} <- push_packets(dec, packets, call_opts, []),
             {:ok, flushed_frames} <- flush(dec, call_opts) do
          {:ok, pushed_frames ++ flushed_frames}
        end
      end)
    end
  end

  defp extract_packets(bitstream, opts) do
    requested = Keyword.get(opts, :codec, :auto)

    case requested do
      :auto ->
        cond do
          bitstream == <<>> ->
            {:error,
             Error.new(:invalid_bitstream, stage: :bitstream, message: "Empty video bitstream")}

          match?(<<"DKIF", _::binary>>, bitstream) ->
            extract_ivf_packets(bitstream, nil)

          match?(<<0xFF, 0xD8, _::binary>>, bitstream) ->
            extract_jpeg_packets(bitstream)

          BitStream.split_annex_b(bitstream) != [] ->
            {:error,
             Error.new(:invalid_options,
               stage: :bitstream,
               message: "Detected Annex-B start codes; specify :codec (:h264 or :hevc)"
             )}

          true ->
            {:error,
             Error.new(:invalid_bitstream,
               stage: :bitstream,
               message: "Unrecognized video bitstream format"
             )}
        end

      codec when codec in [:h264, :hevc, :h265] ->
        units = BitStream.split_access_units(bitstream, codec)

        if units == [] do
          {:error,
           Error.new(:invalid_bitstream,
             stage: :bitstream,
             message: "No Annex-B NAL units found"
           )}
        else
          packets =
            units
            |> Enum.with_index()
            |> Enum.map(fn {u, idx} -> {idx, u} end)

          {:ok, normalize_codec(codec), [], packets}
        end

      codec when codec in [:mjpeg, :jpeg] ->
        extract_jpeg_packets(bitstream)

      codec when codec in [:vp8, :vp9] ->
        if match?(<<"DKIF", _::binary>>, bitstream) do
          extract_ivf_packets(bitstream, codec)
        else
          {:error,
           Error.new(:invalid_bitstream,
             stage: :bitstream,
             message: "Expected IVF container for #{inspect(codec)} decode_all/3"
           )}
        end

      other ->
        {:error,
         Error.new(:invalid_options,
           stage: :decoder_open,
           message: "Unsupported codec: #{inspect(other)}"
         )}
    end
  end

  defp extract_jpeg_packets(bitstream) do
    case BitStream.split_jpeg(bitstream) do
      {:ok, frames} ->
        packets =
          frames
          |> Enum.with_index()
          |> Enum.map(fn {f, idx} -> {idx, f} end)

        {:ok, :mjpeg, [], packets}

      {:error, :invalid_bitstream} ->
        {:error, Error.new(:invalid_bitstream, stage: :bitstream, message: "Invalid JPEG stream")}
    end
  end

  defp extract_ivf_packets(bitstream, expected_codec) do
    case BitStream.parse_ivf(bitstream) do
      {:ok, %{codec: codec, width: w, height: h, frames: frames}} ->
        cond do
          expected_codec != nil and codec != expected_codec ->
            {:error,
             Error.new(:invalid_bitstream,
               stage: :bitstream,
               message: "IVF codec #{inspect(codec)} does not match #{inspect(expected_codec)}"
             )}

          frames == [] ->
            {:error,
             Error.new(:invalid_bitstream, stage: :bitstream, message: "IVF has no frames")}

          true ->
            packets = Enum.map(frames, fn %{pts: pts, data: data} -> {pts, data} end)
            {:ok, codec, [width: w, height: h], packets}
        end

      {:error, :invalid_bitstream} ->
        {:error, Error.new(:invalid_bitstream, stage: :bitstream, message: "Invalid IVF stream")}
    end
  end

  defp push_packets(_dec, [], _call_opts, acc), do: {:ok, Enum.reverse(acc)}

  defp push_packets(dec, [{pts, data} | rest], call_opts, acc) do
    case push(dec, data, Keyword.put(call_opts, :pts, pts)) do
      {:ok, frames} -> push_packets(dec, rest, call_opts, Enum.reverse(frames, acc))
      {:error, %Error{} = err} -> {:error, err}
    end
  end

  defp normalize_codec(:h265), do: :hevc
  defp normalize_codec(:jpeg), do: :mjpeg
  defp normalize_codec(c), do: c

  defp normalize_format(:i420), do: :yuv420p
  defp normalize_format(f), do: f

  defp fetch_codec(codec) do
    case Protocol.dec_codec_code(codec) do
      {:ok, code} ->
        {:ok, code}

      :error ->
        {:error,
         Error.new(:invalid_options,
           stage: :decoder_open,
           message: "Invalid decoder :codec #{inspect(codec)}"
         )}
    end
  end

  defp fetch_format(fmt) do
    case Protocol.dec_format_code(fmt) do
      {:ok, code} ->
        {:ok, code}

      :error ->
        {:error,
         Error.new(:invalid_options,
           stage: :decoder_open,
           message: "Invalid decoder :format #{inspect(fmt)}"
         )}
    end
  end

  defp validate_dim(d) when is_integer(d) and d >= 0 and d <= @max_dim, do: {:ok, d}

  defp validate_dim(d) do
    {:error,
     Error.new(:invalid_dimensions,
       stage: :decoder_open,
       message: "Decoder dimension out of range 0..#{@max_dim}: #{inspect(d)}"
     )}
  end

  defp validate_pos_u32(v) when is_integer(v) and v > 0 and v <= 0xFFFFFFFF, do: {:ok, v}

  defp validate_pos_u32(v) do
    {:error,
     Error.new(:invalid_options, stage: :decoder_open, message: "Invalid :vbv_size #{inspect(v)}")}
  end

  defp validate_smooth(v) when is_integer(v) and v >= 0 and v <= 16, do: {:ok, v}

  defp validate_smooth(v) do
    {:error,
     Error.new(:invalid_options,
       stage: :decoder_open,
       message: "Invalid :smooth_frames #{inspect(v)}"
     )}
  end

  defp validate_packet_data(data) when is_binary(data) do
    cond do
      byte_size(data) == 0 ->
        {:error,
         Error.new(:invalid_request, stage: :decoder_push, message: "Empty packet binary")}

      byte_size(data) > @max_packet_bytes ->
        {:error, Error.new(:frame_too_large, stage: :decoder_push)}

      true ->
        :ok
    end
  end

  defp validate_packet_data(_) do
    {:error,
     Error.new(:invalid_request, stage: :decoder_push, message: "Packet data must be a binary")}
  end

  defp validate_pts(pts) when is_integer(pts) and pts >= @min_i64 and pts <= @max_i64,
    do: {:ok, pts}

  defp validate_pts(other) do
    {:error,
     Error.new(:invalid_options,
       stage: :decoder_push,
       message: "Invalid :pts (must be signed 64-bit integer): #{inspect(other)}"
     )}
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.Decoder{} = d, _opts) do
      concat([
        "#SunxiCedar.Decoder<id=",
        to_string(d.id),
        ", codec=",
        inspect(d.codec),
        ", format=",
        inspect(d.format),
        ">"
      ])
    end
  end
end
