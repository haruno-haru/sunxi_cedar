defmodule SunxiCedar.DmaHeap do
  @moduledoc """
  Pure Linux kernel UAPI client for `/dev/dma_heap/*` (`DMA_HEAP_IOCTL_ALLOC`).

  Allocates contiguous or system-backed DMA-BUF buffers without any vendor
  ION wrapper libraries, returning GC-managed `%SunxiCedar.DmaBuf{}` handles.
  """

  alias SunxiCedar.{DmaBuf, NIF}

  @default_path "/dev/dma_heap/reserved"
  @max_alloc_bytes 256 * 1024 * 1024

  @enforce_keys [:ref, :path]
  defstruct [:ref, :path]

  @type heap_target :: :reserved | :system | String.t()

  @type t :: %__MODULE__{
          ref: reference(),
          path: String.t()
        }

  @doc """
  Returns the maximum single DMA-BUF allocation size enforced by the NIF (256 MiB).
  """
  @spec max_alloc_bytes() :: pos_integer()
  def max_alloc_bytes, do: @max_alloc_bytes

  @doc """
  Resolves a heap shorthand (`:reserved`, `:system`) or custom device path.
  """
  @spec resolve_path(heap_target()) :: {:ok, String.t()} | {:error, :invalid_path}
  def resolve_path(:reserved), do: {:ok, "/dev/dma_heap/reserved"}
  def resolve_path(:system), do: {:ok, "/dev/dma_heap/system"}

  def resolve_path(path) when is_binary(path) do
    if byte_size(path) > 0 and byte_size(path) < 4096 and :binary.match(path, <<0>>) == :nomatch do
      {:ok, path}
    else
      {:error, :invalid_path}
    end
  end

  def resolve_path(_), do: {:error, :invalid_path}

  @doc """
  Returns `true` if the target DMA-BUF heap character device exists and is accessible.
  """
  @spec available?(heap_target()) :: boolean()
  def available?(target \\ @default_path) do
    with true <- NIF.loaded?(),
         {:ok, path} <- resolve_path(target) do
      NIF.char_device_available(path)
    else
      _ -> false
    end
  end

  @doc """
  Opens a Linux DMA-BUF heap device (default `"/dev/dma_heap/reserved"`).

  Accepts `:reserved`, `:system`, or an explicit device path. Verifies that the
  opened descriptor is a character device (`S_ISCHR`).
  """
  @spec open(heap_target()) :: {:ok, t()} | {:error, atom() | {:errno, integer()}}
  def open(target \\ @default_path) do
    with {:ok, path} <- resolve_path(target),
         {:ok, ref} <- NIF.dma_heap_open(path) do
      {:ok, %__MODULE__{ref: ref, path: path}}
    end
  end

  @doc """
  Allocates a new DMA-BUF of `size` bytes (`1..268_435_456`) and maps it into
  CPU virtual memory for synchronized access via `SunxiCedar.DmaBuf`.
  """
  @spec alloc(t(), pos_integer()) ::
          {:ok, DmaBuf.t()} | {:error, atom() | {:errno, integer()}}
  def alloc(%__MODULE__{ref: ref}, size) when is_integer(size) do
    if size > 0 and size <= @max_alloc_bytes do
      case NIF.dma_heap_alloc(ref, size) do
        {:ok, {buf_ref, fd, actual_size}} ->
          {:ok, %DmaBuf{ref: buf_ref, fd: fd, size: actual_size}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :invalid_size}
    end
  end

  def alloc(%__MODULE__{}, _size), do: {:error, :invalid_size}

  @doc """
  Closes the DMA-BUF heap device descriptor. Idempotent and safe under concurrent allocations.
  """
  @spec close(t()) :: :ok | {:error, :unsupported_platform}
  def close(%__MODULE__{ref: ref}), do: NIF.dma_heap_close(ref)

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.DmaHeap{path: path}, _opts) do
      concat(["#SunxiCedar.DmaHeap<", path, ">"])
    end
  end
end
