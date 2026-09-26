defmodule SunxiCedar.ErrorAndProtocolTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{Error, Frame, Packet, Protocol}

  describe "Error" do
    test "constructs structured errors from keywords, atoms, and binaries with Inspect" do
      err = Error.new(:stale_handle, stage: :worker)
      assert %Error{reason: :stale_handle, stage: :worker, code: nil} = err
      assert err.message =~ "stopped worker"
      assert inspect(err) =~ "#SunxiCedar.Error<reason: :stale_handle, stage: :worker"

      err2 =
        Error.exception(
          reason: :decode_failed,
          stage: :decoder_decode,
          code: -1,
          message: "bad frame"
        )

      assert err2.code == -1
      assert err2.message == "bad frame"
      assert inspect(err2) =~ "code: -1"

      err_atom = Error.exception(:nif_not_loaded)
      assert %Error{reason: :nif_not_loaded} = err_atom
      assert err_atom.message =~ "NIF"

      err_bin = Error.exception("custom failure")
      assert %Error{reason: :error, message: "custom failure"} = err_bin

      err_errno = Error.from_nif({:errno, 13}, :dma_heap)
      assert %Error{reason: {:errno, 13}, stage: :dma_heap, code: 13} = err_errno
    end
  end

  describe "Protocol" do
    test "decodes structured worker error frames including dmabuf_desync and rejects malformed frames" do
      err_frame =
        <<8::8, 42::unsigned-big-32, 5::8, -1::signed-big-32, 4::unsigned-big-16, "boom">>

      assert {:error, 42,
              %Error{
                reason: :decode_failed,
                stage: :decoder_decode,
                code: -1,
                message: "boom"
              }} = Protocol.decode_response(:dec_push, err_frame)

      desync_frame =
        <<14::8, 43::unsigned-big-32, 10::8, 0::signed-big-32, 6::unsigned-big-16, "desync">>

      assert {:error, 43, %Error{reason: :dmabuf_desync, stage: :dmabuf, message: "desync"}} =
               Protocol.decode_response(:enc_encode_dmabuf, desync_frame)

      assert {:error, 99, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:ping, <<0::8, 99::unsigned-big-32, 1, 2>>)

      assert {:error, nil, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:ping, <<1, 2>>)
    end

    test "decodes valid frames and packets and rejects invalid frame geometry or count" do
      valid_data = :binary.copy(<<0x5A>>, div(16 * 16 * 3, 2))

      frame_payload =
        <<0::8, 7::unsigned-big-32, 1::unsigned-big-32, 16::unsigned-big-32, 16::unsigned-big-32,
          2::8, 1::8, 500::signed-big-64, byte_size(valid_data)::unsigned-big-32,
          valid_data::binary>>

      assert {:ok, 7,
              [
                %Frame{
                  width: 16,
                  height: 16,
                  format: :nv12,
                  error: true,
                  pts: 500,
                  data: ^valid_data
                }
              ]} = Protocol.decode_response(:dec_push, frame_payload)

      # Mismatched byte size for 16x16 frame
      bad_len_payload =
        <<0::8, 7::unsigned-big-32, 1::unsigned-big-32, 16::unsigned-big-32, 16::unsigned-big-32,
          2::8, 0::8, 500::signed-big-64, 4::unsigned-big-32, 1, 2, 3, 4>>

      assert {:error, 7, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:dec_push, bad_len_payload)

      # Odd width rejected
      odd_dim_data = :binary.copy(<<0>>, div(15 * 16 * 3, 2))

      odd_dim_payload =
        <<0::8, 7::unsigned-big-32, 1::unsigned-big-32, 15::unsigned-big-32, 16::unsigned-big-32,
          2::8, 0::8, 0::signed-big-64, byte_size(odd_dim_data)::unsigned-big-32,
          odd_dim_data::binary>>

      assert {:error, 7, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:dec_push, odd_dim_payload)

      # Frame count > 64 rejected
      too_many_frames = <<0::8, 7::unsigned-big-32, 65::unsigned-big-32>>

      assert {:error, 7, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:dec_flush, too_many_frames)

      # Aliases in codec/format tables
      assert {:ok, 3} = Protocol.dec_codec_code(:jpeg)
      assert {:ok, 1} = Protocol.dec_format_code(:i420)

      pkt_payload =
        <<0::8, 8::unsigned-big-32, 123::signed-big-64, 1::8, 3::unsigned-big-32, 9, 8, 7>>

      assert {:ok, 8, %Packet{codec: :h264, pts: 123, keyframe: true, data: <<9, 8, 7>>}} =
               Protocol.decode_response(:enc_encode, pkt_payload, :h264)
    end
  end
end
