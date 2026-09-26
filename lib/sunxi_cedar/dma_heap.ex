defmodule SunxiCedar.DmaHeap do
  @moduledoc """
  Pure Linux kernel UAPI client for `/dev/dma_heap/*` (`DMA_HEAP_IOCTL_ALLOC`).

  Allocates contiguous or system-backed DMA-BUF buffers without any vendor
  ION wrapper libraries, returning GC-managed `%SunxiCedar.DmaBuf{}` handles.
  """

  alias SunxiCedar.{DmaBuf, Error, NIF}

  @default_path "/dev/dma_heap/reserved"
  @heap_prefix "/dev/dma_heap/"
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
  Resolves a heap shorthand (`:reserved`, `:system`) or custom `/dev/dma_heap/*` path.
  """
  @spec resolve_path(heap_target()) :: {:ok, String.t()} | {:error, Error.t()}
  def resolve_path(:reserved), do: {:ok, "/dev/dma_heap/reserved"}
  def resolve_path(:system), do: {:ok, "/dev/dma_heap/system"}

  def resolve_path(@heap_prefix <> suffix = path) when is_binary(path) do
    valid? =
      byte_size(suffix) > 0 and
        byte_size(path) < 4096 and
        :binary.match(path, <<0>>) == :nomatch and
        not String.contains?(suffix, "/") and
        suffix not in [".", ".."] and
        not String.contains?(suffix, "..")

    if valid? do
      {:ok, path}
    else
      {:error,
       Error.new(:invalid_path,
         stage: :dma_heap,
         message: "DMA-BUF heap path must be a direct device under /dev/dma_heap/"
       )}
    end
  end

  def resolve_path(_) do
    {:error,
     Error.new(:invalid_path,
       stage: :dma_heap,
       message: "DMA-BUF heap path must be :reserved, :system, or /dev/dma_heap/<name>"
     )}
  end

  @doc """
  Lists accessible DMA-BUF heap character device paths under `/dev/dma_heap`.
  """
  @spec list() :: [String.t()]
  def list do
    if NIF.loaded?() and NIF.platform_supported() do
      case File.ls("/dev/dma_heap") do
        {:ok, entries} ->
          entries
          |> Enum.sort()
          |> Enum.map(&Path.join("/dev/dma_heap", &1))
          |> Enum.filter(&NIF.char_device_available/1)

        {:error, _} ->
          []
      end
    else
      []
    end
  end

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

  Accepts `:reserved`, `:system`, or an explicit `/dev/dma_heap/<name>` path.
  Verifies that the opened descriptor is a character device (`S_ISCHR`).
  """
  @spec open(heap_target()) :: {:ok, t()} | {:error, Error.t()}
  def open(target \\ @default_path) do
    with {:ok, path} <- resolve_path(target),
         :ok <- ensure_nif_loaded() do
      case NIF.dma_heap_open(path) do
        {:ok, ref} -> {:ok, %__MODULE__{ref: ref, path: path}}
        {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
      end
    end
  end

  @doc """
  Opens a DMA-BUF heap, passes it to `fun`, and closes the heap deterministically afterward.
  """
  @spec with_heap(heap_target(), (t() -> result)) :: result | {:error, Error.t()}
        when result: var
  def with_heap(target \\ @default_path, fun) when is_function(fun, 1) do
    case open(target) do
      {:ok, heap} ->
        try do
          fun.(heap)
        after
          _ = close(heap)
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Allocates a new DMA-BUF of `size` bytes (`1..268_435_456`) and maps it into
  CPU virtual memory for synchronized access via `SunxiCedar.DmaBuf`.
  """
  @spec alloc(t(), pos_integer()) :: {:ok, DmaBuf.t()} | {:error, Error.t()}
  def alloc(%__MODULE__{ref: ref}, size) when is_integer(size) do
    if size > 0 and size <= @max_alloc_bytes do
      with :ok <- ensure_nif_loaded() do
        case NIF.dma_heap_alloc(ref, size) do
          {:ok, {buf_ref, actual_size}} ->
            {:ok, %DmaBuf{ref: buf_ref, size: actual_size}}

          {:error, reason} ->
            {:error, Error.from_nif(reason, :dma_heap)}
        end
      end
    else
      {:error, Error.new(:invalid_size, stage: :dma_heap)}
    end
  end

  def alloc(%__MODULE__{}, _size) do
    {:error, Error.new(:invalid_size, stage: :dma_heap)}
  end

  @doc """
  Allocates a DMA-BUF of `size` bytes from `heap`, invokes `fun.(buf)`, and
  closes the buffer deterministically afterward.
  """
  @spec with_alloc(t(), pos_integer(), (DmaBuf.t() -> result)) :: result | {:error, Error.t()}
        when result: var
  def with_alloc(%__MODULE__{} = heap, size, fun) when is_function(fun, 1) do
    case alloc(heap, size) do
      {:ok, buf} ->
        try do
          fun.(buf)
        after
          _ = DmaBuf.close(buf)
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Closes the DMA-BUF heap device descriptor. Idempotent and safe under concurrent allocations.
  """
  @spec close(t()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{ref: ref}) do
    with :ok <- ensure_nif_loaded() do
      case NIF.dma_heap_close(ref) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
      end
    end
  end

  defp ensure_nif_loaded do
    if NIF.loaded?() do
      :ok
    else
      {:error, Error.new(:nif_not_loaded, stage: :dma_heap)}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.DmaHeap{path: path}, _opts) do
      concat(["#SunxiCedar.DmaHeap<", path, ">"])
    end
  end
end
