defmodule SunxiCedar.ErrorAndProtocolTest do
  use ExUnit.Case, async: true

  alias SunxiCedar.{Error, Frame, Packet, Protocol}

  describe "Error" do
    test "constructs structured errors with default and custom messages and Inspect" do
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
    end
  end

  describe "Protocol" do
    test "decodes structured worker error frames and rejects truncated/malformed frames" do
      err_frame =
        <<8::8, 42::unsigned-big-32, 5::8, -1::signed-big-32, 4::unsigned-big-16, "boom">>

      assert {:error, 42,
              %Error{
                reason: :decode_failed,
                stage: :decoder_decode,
                code: -1,
                message: "boom"
              }} = Protocol.decode_response(:dec_push, err_frame)

      assert {:error, 99, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:ping, <<0::8, 99::unsigned-big-32, 1, 2>>)

      assert {:error, nil, %Error{reason: :malformed_response}} =
               Protocol.decode_response(:ping, <<1, 2>>)
    end

    test "decodes OK frames and packets" do
      frame_payload =
        <<0::8, 7::unsigned-big-32, 1::unsigned-big-32, 16::unsigned-big-32, 16::unsigned-big-32,
          2::8, 1::8, 500::signed-big-64, 4::unsigned-big-32, 1, 2, 3, 4>>

      assert {:ok, 7,
              [
                %Frame{
                  width: 16,
                  height: 16,
                  format: :nv12,
                  error: true,
                  pts: 500,
                  data: <<1, 2, 3, 4>>
                }
              ]} =
               Protocol.decode_response(:dec_push, frame_payload)

      pkt_payload =
        <<0::8, 8::unsigned-big-32, 123::signed-big-64, 1::8, 3::unsigned-big-32, 9, 8, 7>>

      assert {:ok, 8, %Packet{codec: :h264, pts: 123, keyframe: true, data: <<9, 8, 7>>}} =
               Protocol.decode_response(:enc_encode, pkt_payload, :h264)
    end
  end
end
