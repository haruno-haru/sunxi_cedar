defmodule SunxiCedar.Error do
  @moduledoc """
  Structured error and exception returned by `SunxiCedar` operations.

  Preserves the semantic `:reason` for pattern matching, the `:stage` where
  the failure occurred, any native driver/errno `:code`, and a diagnostic `:message`.
  """

  @type stage ::
          :none
          | :dlopen
          | :memops
          | :decoder_open
          | :decoder_push
          | :decoder_decode
          | :decoder_picture
          | :encoder_open
          | :encoder_config
          | :encoder_encode
          | :dmabuf
          | :protocol
          | :worker
          | :g2d
          | :dma_heap
          | :bitstream

  @type reason ::
          :unsupported_platform
          | :nif_not_loaded
          | :closed
          | :out_of_bounds
          | :buffer_too_small
          | :not_char_device
          | :invalid_path
          | :invalid_size
          | :invalid_dimensions
          | :invalid_format
          | :invalid_fd
          | :invalid_rect
          | :invalid_surface
          | :invalid_dmabuf
          | :invalid_options
          | :invalid_request
          | :invalid_bitstream
          | :library_not_found
          | :symbol_missing
          | :init_failed
          | :unknown_opcode
          | :slot_not_found
          | :slot_limit_reached
          | :decode_failed
          | :encode_failed
          | :dmabuf_failed
          | :dmabuf_desync
          | :out_of_memory
          | :not_supported
          | :stale_handle
          | :timeout
          | :frame_too_large
          | :malformed_response
          | {:errno, integer()}
          | {:port_exited, term()}
          | {:req_id_mismatch, keyword()}
          | atom()

  @type t :: %__MODULE__{
          reason: reason(),
          stage: stage() | nil,
          code: integer() | nil,
          message: String.t()
        }

  defexception [:reason, :stage, :code, :message]

  @impl true
  def exception(opts) when is_list(opts) do
    reason =
      case Keyword.fetch(opts, :reason) do
        {:ok, r} ->
          r

        :error ->
          if Keyword.has_key?(opts, :message), do: :error, else: Keyword.fetch!(opts, :reason)
      end

    stage = Keyword.get(opts, :stage)
    code = Keyword.get(opts, :code)
    message = Keyword.get(opts, :message)
    new(reason, stage: stage, code: code, message: message)
  end

  def exception(reason) when is_atom(reason), do: new(reason)
  def exception(message) when is_binary(message), do: new(:error, message: message)

  @doc false
  @spec from_nif(term(), stage()) :: t()
  def from_nif(%__MODULE__{} = err, _stage), do: err

  def from_nif({:errno, code}, stage) when is_integer(code) do
    new({:errno, code}, stage: stage, code: code)
  end

  def from_nif(reason, stage) do
    new(reason, stage: stage)
  end

  @doc """
  Builds a `%SunxiCedar.Error{}` with a default diagnostic message when none is given.
  """
  @spec new(reason(), keyword()) :: t()
  def new(reason, opts \\ []) when is_list(opts) do
    stage = Keyword.get(opts, :stage)
    code = Keyword.get(opts, :code)
    message = Keyword.get(opts, :message)

    resolved_message =
      case message do
        msg when is_binary(msg) and byte_size(msg) > 0 -> msg
        _ -> default_message(reason, stage, code)
      end

    %__MODULE__{
      reason: reason,
      stage: stage,
      code: code,
      message: resolved_message
    }
  end

  defp default_message(:unsupported_platform, _, _),
    do: "Hardware operation is only supported on Linux"

  defp default_message(:nif_not_loaded, _, _),
    do: "SunxiCedar native NIF library is not loaded"

  defp default_message(:closed, _, _), do: "Resource handle is closed"
  defp default_message(:out_of_bounds, _, _), do: "Offset or length exceeds DMA-BUF bounds"

  defp default_message(:buffer_too_small, _, _),
    do: "DMA-BUF size is smaller than required surface dimensions"

  defp default_message(:not_char_device, _, _), do: "Target path is not a character device"
  defp default_message(:invalid_path, _, _), do: "Invalid filesystem path"
  defp default_message(:invalid_size, _, _), do: "Invalid buffer or frame byte size"
  defp default_message(:invalid_dimensions, _, _), do: "Invalid surface or frame dimensions"
  defp default_message(:invalid_format, _, _), do: "Unsupported or invalid pixel format"
  defp default_message(:invalid_fd, _, _), do: "Invalid OS file descriptor"
  defp default_message(:invalid_rect, _, _), do: "Invalid or out-of-bounds rectangle"
  defp default_message(:invalid_surface, _, _), do: "Invalid G2D surface"
  defp default_message(:invalid_dmabuf, _, _), do: "Invalid DMA-BUF descriptor"
  defp default_message(:invalid_options, _, _), do: "Invalid options"
  defp default_message(:invalid_request, _, _), do: "Invalid worker RPC request"
  defp default_message(:invalid_bitstream, _, _), do: "Invalid or truncated video bitstream"
  defp default_message(:library_not_found, _, _), do: "CedarX shared libraries not found"
  defp default_message(:symbol_missing, _, _), do: "Required CedarX library symbols missing"
  defp default_message(:init_failed, _, _), do: "CedarX hardware initialization failed"
  defp default_message(:unknown_opcode, _, _), do: "Unknown worker RPC opcode"
  defp default_message(:slot_not_found, _, _), do: "Codec handle not found in worker"
  defp default_message(:slot_limit_reached, _, _), do: "Maximum concurrent codec handles reached"
  defp default_message(:decode_failed, _, _), do: "CedarX video decode failed"
  defp default_message(:encode_failed, _, _), do: "CedarX video encode failed"
  defp default_message(:dmabuf_failed, _, _), do: "DMA-BUF transfer or mapping failed"

  defp default_message(:dmabuf_desync, _, _),
    do: "DMA-BUF SCM_RIGHTS channel lost synchronization with worker"

  defp default_message(:out_of_memory, _, _), do: "Out of memory"
  defp default_message(:not_supported, _, _), do: "Operation not supported"
  defp default_message(:stale_handle, _, _), do: "Handle belongs to a stopped worker instance"
  defp default_message(:timeout, _, _), do: "Cedar worker RPC timed out"
  defp default_message(:frame_too_large, _, _), do: "RPC frame exceeds maximum 64 MiB limit"
  defp default_message(:malformed_response, _, _), do: "Malformed response from Cedar worker"

  defp default_message({:errno, code}, _, _),
    do: "OS syscall failed with errno #{code}"

  defp default_message({:port_exited, status}, _, _),
    do: "Cedar worker process exited (#{inspect(status)})"

  defp default_message({:req_id_mismatch, details}, _, _),
    do: "Cedar worker RPC request ID mismatch (#{inspect(details)})"

  defp default_message(reason, nil, nil), do: "SunxiCedar error: #{inspect(reason)}"

  defp default_message(reason, stage, nil),
    do: "SunxiCedar error at #{inspect(stage)}: #{inspect(reason)}"

  defp default_message(reason, stage, code),
    do: "SunxiCedar error at #{inspect(stage)}: #{inspect(reason)} (code=#{code})"

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.Error{reason: reason, stage: stage, code: code, message: msg}, opts) do
      parts =
        ["#SunxiCedar.Error<reason: ", to_doc(reason, opts)]
        |> maybe_append(", stage: ", stage, opts)
        |> maybe_append(", code: ", code, opts)
        |> Kernel.++([", message: ", to_doc(msg, opts), ">"])

      concat(parts)
    end

    defp maybe_append(parts, _label, nil, _opts), do: parts
    defp maybe_append(parts, label, val, opts), do: parts ++ [label, to_doc(val, opts)]
  end
end
