defmodule SunxiCedar.Protocol do
  @moduledoc false

  alias SunxiCedar.{Error, Frame, Packet}

  @op_ping 0x01
  @op_info 0x02
  @op_dec_open 0x10
  @op_dec_push 0x11
  @op_dec_flush 0x12
  @op_dec_close 0x13
  @op_enc_open 0x20
  @op_enc_encode 0x21
  @op_enc_encode_dmabuf 0x22
  @op_enc_close 0x23
  @op_shutdown 0xFF

  @max_frame_bytes 64 * 1024 * 1024

  @type op ::
          :ping
          | :info
          | :dec_open
          | :dec_push
          | :dec_flush
          | :dec_close
          | :enc_open
          | :enc_encode
          | :enc_encode_dmabuf
          | :enc_close
          | :shutdown

  @spec max_frame_bytes() :: pos_integer()
  def max_frame_bytes, do: @max_frame_bytes

  @spec dec_codec_code(atom()) :: {:ok, pos_integer()} | :error
  def dec_codec_code(:h264), do: {:ok, 1}
  def dec_codec_code(:hevc), do: {:ok, 2}
  def dec_codec_code(:h265), do: {:ok, 2}
  def dec_codec_code(:mjpeg), do: {:ok, 3}
  def dec_codec_code(:jpeg), do: {:ok, 3}
  def dec_codec_code(:vp8), do: {:ok, 4}
  def dec_codec_code(:vp9), do: {:ok, 5}
  def dec_codec_code(_), do: :error

  @spec dec_format_code(atom()) :: {:ok, pos_integer()} | :error
  def dec_format_code(:yuv420p), do: {:ok, 1}
  def dec_format_code(:i420), do: {:ok, 1}
  def dec_format_code(:nv12), do: {:ok, 2}
  def dec_format_code(_), do: :error

  @spec enc_codec_code(atom()) :: {:ok, pos_integer()} | :error
  def enc_codec_code(:h264), do: {:ok, 1}
  def enc_codec_code(:hevc), do: {:ok, 2}
  def enc_codec_code(:h265), do: {:ok, 2}
  def enc_codec_code(:jpeg), do: {:ok, 3}
  def enc_codec_code(_), do: :error

  @spec enc_input_format_code(atom()) :: {:ok, non_neg_integer()} | :error
  def enc_input_format_code(:nv12), do: {:ok, 0}
  def enc_input_format_code(:nv21), do: {:ok, 1}
  def enc_input_format_code(:yuv420p), do: {:ok, 2}
  def enc_input_format_code(:i420), do: {:ok, 2}
  def enc_input_format_code(:yv12), do: {:ok, 3}
  def enc_input_format_code(_), do: :error

  def encode_ping(req_id), do: <<@op_ping::8, req_id::unsigned-big-32>>
  def encode_info(req_id), do: <<@op_info::8, req_id::unsigned-big-32>>
  def encode_shutdown(req_id), do: <<@op_shutdown::8, req_id::unsigned-big-32>>

  def encode_dec_open(req_id, codec_code, fmt_code, width, height, vbv_size, smooth_frames) do
    <<@op_dec_open::8, req_id::unsigned-big-32, codec_code::8, fmt_code::8,
      width::unsigned-big-32, height::unsigned-big-32, vbv_size::unsigned-big-32,
      smooth_frames::unsigned-big-32>>
  end

  def encode_dec_push(req_id, dec_id, pts, flags, data) do
    [
      <<@op_dec_push::8, req_id::unsigned-big-32, dec_id::unsigned-big-32, pts::signed-big-64,
        flags::unsigned-big-32, byte_size(data)::unsigned-big-32>>,
      data
    ]
  end

  def encode_dec_flush(req_id, dec_id) do
    <<@op_dec_flush::8, req_id::unsigned-big-32, dec_id::unsigned-big-32>>
  end

  def encode_dec_close(req_id, dec_id) do
    <<@op_dec_close::8, req_id::unsigned-big-32, dec_id::unsigned-big-32>>
  end

  def encode_enc_open(
        req_id,
        codec_code,
        input_fmt_code,
        width,
        height,
        fps,
        bitrate,
        gop,
        quality,
        qp_min,
        qp_max,
        qp_init,
        profile,
        level
      ) do
    <<@op_enc_open::8, req_id::unsigned-big-32, codec_code::8, input_fmt_code::8,
      width::unsigned-big-32, height::unsigned-big-32, fps::unsigned-big-32,
      bitrate::unsigned-big-32, gop::unsigned-big-32, quality::unsigned-big-32,
      qp_min::unsigned-big-32, qp_max::unsigned-big-32, qp_init::unsigned-big-32,
      profile::unsigned-big-32, level::unsigned-big-32>>
  end

  def encode_enc_encode(req_id, enc_id, pts, flags, data) do
    [
      <<@op_enc_encode::8, req_id::unsigned-big-32, enc_id::unsigned-big-32, pts::signed-big-64,
        flags::unsigned-big-32, byte_size(data)::unsigned-big-32>>,
      data
    ]
  end

  def encode_enc_encode_dmabuf(req_id, enc_id, pts, flags, buf_size) do
    <<@op_enc_encode_dmabuf::8, req_id::unsigned-big-32, enc_id::unsigned-big-32,
      pts::signed-big-64, flags::unsigned-big-32, buf_size::unsigned-big-32>>
  end

  def encode_enc_close(req_id, enc_id) do
    <<@op_enc_close::8, req_id::unsigned-big-32, enc_id::unsigned-big-32>>
  end

  @spec decode_response(op(), binary(), term()) ::
          {:ok, non_neg_integer(), term()}
          | {:error, non_neg_integer() | nil, Error.t()}
  def decode_response(op, frame, ctx \\ nil)

  def decode_response(op, <<0::8, req_id::unsigned-big-32, payload::binary>>, ctx) do
    case decode_ok_payload(op, payload, ctx) do
      {:ok, value} -> {:ok, req_id, value}
      {:error, %Error{} = err} -> {:error, req_id, err}
    end
  end

  def decode_response(
        _op,
        <<err_code::8, req_id::unsigned-big-32, stage_code::8, native_code::signed-big-32,
          msg_len::unsigned-big-16, msg::binary-size(msg_len)>>,
        _ctx
      )
      when err_code != 0 do
    err =
      Error.new(
        error_reason(err_code),
        stage: stage_atom(stage_code),
        code: if(native_code == 0, do: nil, else: native_code),
        message: if(msg_len > 0, do: msg, else: nil)
      )

    {:error, req_id, err}
  end

  def decode_response(_op, <<_::8, req_id::unsigned-big-32, _rest::binary>>, _ctx) do
    {:error, req_id, Error.new(:malformed_response, stage: :protocol)}
  end

  def decode_response(_op, _binary, _ctx) do
    {:error, nil, Error.new(:malformed_response, stage: :protocol)}
  end

  defp decode_ok_payload(
         :ping,
         <<loaded::8, proto::unsigned-big-32, dec::8, enc::8, dmabuf::8>>,
         _ctx
       ) do
    {:ok,
     %{
       loaded: loaded != 0,
       protocol_version: proto,
       decoder_ready: dec != 0,
       encoder_ready: enc != 0,
       dmabuf_ready: dmabuf != 0
     }}
  end

  defp decode_ok_payload(
         :info,
         <<loaded::8, dec::8, enc::8, dmabuf::8, proto::unsigned-big-32, lib_len::unsigned-big-16,
           lib_path::binary-size(lib_len), err_len::unsigned-big-16,
           err_msg::binary-size(err_len)>>,
         _ctx
       ) do
    {:ok,
     %{
       loaded: loaded != 0,
       decoder_ready: dec != 0,
       encoder_ready: enc != 0,
       dmabuf_ready: dmabuf != 0,
       protocol_version: proto,
       library_path: if(lib_len > 0, do: lib_path, else: nil),
       error: if(err_len > 0, do: err_msg, else: nil)
     }}
  end

  defp decode_ok_payload(:dec_open, <<dec_id::unsigned-big-32>>, _ctx) when dec_id > 0 do
    {:ok, dec_id}
  end

  defp decode_ok_payload(op, <<count::unsigned-big-32, rest::binary>>, _ctx)
       when op in [:dec_push, :dec_flush] and count <= 64 do
    decode_frames(rest, count, [])
  end

  defp decode_ok_payload(:dec_close, <<>>, _ctx), do: {:ok, :ok}

  defp decode_ok_payload(
         :enc_open,
         <<enc_id::unsigned-big-32, hdr_len::unsigned-big-32, hdr::binary-size(hdr_len)>>,
         _ctx
       )
       when enc_id > 0 do
    {:ok, {enc_id, hdr}}
  end

  defp decode_ok_payload(
         op,
         <<pts::signed-big-64, key::8, data_len::unsigned-big-32, data::binary-size(data_len)>>,
         codec
       )
       when op in [:enc_encode, :enc_encode_dmabuf] do
    {:ok,
     %Packet{
       codec: codec,
       pts: pts,
       keyframe: key != 0,
       data: data
     }}
  end

  defp decode_ok_payload(:enc_close, <<>>, _ctx), do: {:ok, :ok}
  defp decode_ok_payload(:shutdown, <<>>, _ctx), do: {:ok, :ok}

  defp decode_ok_payload(_op, _payload, _ctx) do
    {:error, Error.new(:malformed_response, stage: :protocol)}
  end

  defp decode_frames(<<>>, 0, acc), do: {:ok, Enum.reverse(acc)}

  defp decode_frames(
         <<w::unsigned-big-32, h::unsigned-big-32, fmt::8, err_flag::8, pts::signed-big-64,
           data_len::unsigned-big-32, data::binary-size(data_len), rest::binary>>,
         remaining,
         acc
       )
       when remaining > 0 and w >= 2 and w <= 8192 and h >= 2 and h <= 8192 and
              rem(w, 2) == 0 and rem(h, 2) == 0 and data_len == div(w * h * 3, 2) do
    case dec_format_atom(fmt) do
      {:ok, fmt_atom} ->
        frame = %Frame{
          width: w,
          height: h,
          format: fmt_atom,
          pts: pts,
          error: err_flag != 0,
          data: data
        }

        decode_frames(rest, remaining - 1, [frame | acc])

      :error ->
        {:error, Error.new(:malformed_response, stage: :protocol)}
    end
  end

  defp decode_frames(_, _, _), do: {:error, Error.new(:malformed_response, stage: :protocol)}

  defp dec_format_atom(1), do: {:ok, :yuv420p}
  defp dec_format_atom(2), do: {:ok, :nv12}
  defp dec_format_atom(_), do: :error

  defp error_reason(1), do: :library_not_found
  defp error_reason(2), do: :symbol_missing
  defp error_reason(3), do: :init_failed
  defp error_reason(4), do: :invalid_request
  defp error_reason(5), do: :unknown_opcode
  defp error_reason(6), do: :slot_not_found
  defp error_reason(7), do: :slot_limit_reached
  defp error_reason(8), do: :decode_failed
  defp error_reason(9), do: :encode_failed
  defp error_reason(10), do: :dmabuf_failed
  defp error_reason(11), do: :out_of_memory
  defp error_reason(12), do: :not_supported
  defp error_reason(13), do: :invalid_size
  defp error_reason(14), do: :dmabuf_desync
  defp error_reason(_), do: :malformed_response

  defp stage_atom(0), do: :none
  defp stage_atom(1), do: :dlopen
  defp stage_atom(2), do: :memops
  defp stage_atom(3), do: :decoder_open
  defp stage_atom(4), do: :decoder_push
  defp stage_atom(5), do: :decoder_decode
  defp stage_atom(6), do: :decoder_picture
  defp stage_atom(7), do: :encoder_open
  defp stage_atom(8), do: :encoder_config
  defp stage_atom(9), do: :encoder_encode
  defp stage_atom(10), do: :dmabuf
  defp stage_atom(11), do: :protocol
  defp stage_atom(_), do: :none
end
