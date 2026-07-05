defmodule SunxiCedar.Frame do
  @moduledoc """
  Decoded raw YUV video frame returned by `SunxiCedar.Decoder`.
  """

  @enforce_keys [:width, :height, :format, :pts, :data]
  defstruct [:width, :height, :format, :pts, :data, error: false]

  @type pixel_format :: :yuv420p | :nv12

  @type t :: %__MODULE__{
          width: pos_integer(),
          height: pos_integer(),
          format: pixel_format(),
          pts: integer(),
          error: boolean(),
          data: binary()
        }

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.Frame{} = f, _opts) do
      concat([
        "#SunxiCedar.Frame<",
        to_string(f.width),
        "x",
        to_string(f.height),
        " ",
        inspect(f.format),
        ", pts=",
        to_string(f.pts),
        ", bytes=",
        to_string(byte_size(f.data)),
        if(f.error, do: ", error=true", else: ""),
        ">"
      ])
    end
  end
end
