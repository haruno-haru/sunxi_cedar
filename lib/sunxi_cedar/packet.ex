defmodule SunxiCedar.Packet do
  @moduledoc """
  Encoded video bitstream packet returned by `SunxiCedar.Encoder`.
  """

  @enforce_keys [:codec, :pts, :keyframe, :data]
  defstruct [:codec, :pts, :keyframe, :data]

  @type codec :: :h264 | :hevc | :jpeg

  @type t :: %__MODULE__{
          codec: codec(),
          pts: integer(),
          keyframe: boolean(),
          data: binary()
        }

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.Packet{} = p, _opts) do
      concat([
        "#SunxiCedar.Packet<",
        inspect(p.codec),
        ", pts=",
        to_string(p.pts),
        if(p.keyframe, do: ", keyframe", else: ""),
        ", bytes=",
        to_string(byte_size(p.data)),
        ">"
      ])
    end
  end
end
