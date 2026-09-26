defmodule SunxiCedar.DmaBuf do
  @moduledoc """
  GC-managed handle to a Linux DMA-BUF allocation backed by `mmap(2)` and
  cache-coherent `DMA_BUF_IOCTL_SYNC` CPU access.

  Buffers allocated through `SunxiCedar.DmaHeap.alloc/2` can be passed directly
  to `SunxiCedar.G2D` surfaces, `SunxiCedar.Encoder.encode/3`, or any Linux
  DMA-BUF consumer (such as DRM/KMS via `with_fd/2` or `fd/1`).

  All concurrent CPU reads/writes and G2D ioctls pin an internal reference count
  and acquire reader/writer synchronization locks so calling `close/1` while an
  operation is in flight safely defers `munmap(2)` and `close(2)` until the last
  active operation finishes.
  """

  alias SunxiCedar.{Error, NIF}

  @enforce_keys [:ref, :size]
  defstruct [:ref, :size]

  @type t :: %__MODULE__{
          ref: reference(),
          size: pos_integer()
        }

  @type fill_pattern :: {:byte, 0..255} | {:u32, non_neg_integer()} | <<_::32>>

  @doc """
  Returns the currently open OS file descriptor, or `{:error, %SunxiCedar.Error{reason: :closed}}`
  once closed.

  Prefer `with_fd/2` when passing the descriptor to an external consumer so the
  owning `%SunxiCedar.DmaBuf{}` struct stays referenced until the call completes.
  """
  @spec fd(t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def fd(%__MODULE__{ref: ref}) do
    with :ok <- ensure_nif_loaded() do
      case NIF.dmabuf_fd(ref) do
        {:ok, raw_fd} -> {:ok, raw_fd}
        {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
      end
    end
  end

  @doc """
  Invokes `fun` with the live OS file descriptor while keeping `buf` referenced
  for the duration of the callback so GC cannot finalize the underlying buffer
  mid-operation.
  """
  @spec with_fd(t(), (non_neg_integer() -> result)) :: result | {:error, Error.t()}
        when result: var
  def with_fd(%__MODULE__{} = buf, fun) when is_function(fun, 1) do
    case fd(buf) do
      {:ok, raw_fd} ->
        try do
          fun.(raw_fd)
        after
          _ = :erlang.phash2(buf.ref)
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns the total byte size of the DMA-BUF allocation.
  """
  @spec size(t()) :: pos_integer()
  def size(%__MODULE__{size: sz}), do: sz

  @doc """
  Reads the entire buffer contents with `DMA_BUF_IOCTL_SYNC` (`START|READ` .. `END|READ`).
  """
  @spec read(t()) :: {:ok, binary()} | {:error, Error.t()}
  def read(%__MODULE__{size: sz} = buf), do: read(buf, 0, sz)

  @doc """
  Reads `length` bytes starting at `offset` with `DMA_BUF_IOCTL_SYNC` cache coherence.
  """
  @spec read(t(), non_neg_integer(), non_neg_integer()) :: {:ok, binary()} | {:error, Error.t()}
  def read(%__MODULE__{ref: ref, size: sz}, offset, len)
      when is_integer(offset) and is_integer(len) do
    cond do
      offset < 0 or len < 0 ->
        {:error, Error.new(:out_of_bounds, stage: :dma_heap)}

      offset > sz or len > sz - offset ->
        {:error, Error.new(:out_of_bounds, stage: :dma_heap)}

      true ->
        with :ok <- ensure_nif_loaded() do
          case NIF.dmabuf_read(ref, offset, len) do
            {:ok, bin} -> {:ok, bin}
            {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
          end
        end
    end
  end

  def read(%__MODULE__{}, _offset, _len) do
    {:error, Error.new(:invalid_options, stage: :dma_heap)}
  end

  @doc """
  Writes `iodata` at offset `0` with `DMA_BUF_IOCTL_SYNC` (`START|WRITE` .. `END|WRITE`).
  """
  @spec write(t(), iodata()) :: :ok | {:error, Error.t()}
  def write(%__MODULE__{} = buf, iodata), do: write(buf, 0, iodata)

  @doc """
  Writes `iodata` starting at `offset` with `DMA_BUF_IOCTL_SYNC` cache coherence.
  """
  @spec write(t(), non_neg_integer(), iodata()) :: :ok | {:error, Error.t()}
  def write(%__MODULE__{ref: ref, size: sz}, offset, iodata)
      when is_integer(offset) and (is_binary(iodata) or is_list(iodata)) do
    len = IO.iodata_length(iodata)

    cond do
      offset < 0 ->
        {:error, Error.new(:out_of_bounds, stage: :dma_heap)}

      offset > sz or len > sz - offset ->
        {:error, Error.new(:out_of_bounds, stage: :dma_heap)}

      true ->
        with :ok <- ensure_nif_loaded() do
          case NIF.dmabuf_write(ref, offset, iodata) do
            :ok -> :ok
            {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
          end
        end
    end
  rescue
    ArgumentError ->
      {:error, Error.new(:invalid_options, stage: :dma_heap, message: "Invalid iodata")}
  end

  def write(%__MODULE__{}, _offset, _iodata) do
    {:error, Error.new(:invalid_options, stage: :dma_heap)}
  end

  @doc """
  Fills every byte of the buffer with `byte` (`0..255`).
  """
  @spec fill_byte(t(), 0..255) :: :ok | {:error, Error.t()}
  def fill_byte(%__MODULE__{ref: ref}, byte)
      when is_integer(byte) and byte >= 0 and byte <= 255 do
    with :ok <- ensure_nif_loaded() do
      case NIF.dmabuf_fill_byte(ref, byte) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
      end
    end
  end

  def fill_byte(%__MODULE__{}, _byte) do
    {:error,
     Error.new(:invalid_options, stage: :dma_heap, message: "Byte fill value must be in 0..255")}
  end

  @doc """
  Fills the buffer with repeating native-endian 32-bit `word` (`0..0xFFFFFFFF`).
  """
  @spec fill_u32(t(), non_neg_integer()) :: :ok | {:error, Error.t()}
  def fill_u32(%__MODULE__{ref: ref}, word)
      when is_integer(word) and word >= 0 and word <= 0xFFFFFFFF do
    with :ok <- ensure_nif_loaded() do
      case NIF.dmabuf_fill_u32(ref, word) do
        :ok -> :ok
        {:error, reason} -> {:error, Error.from_nif(reason, :dma_heap)}
      end
    end
  end

  def fill_u32(%__MODULE__{}, _word) do
    {:error,
     Error.new(:invalid_options,
       stage: :dma_heap,
       message: "32-bit fill value must be in 0..0xFFFFFFFF"
     )}
  end

  @doc """
  Fills the entire buffer with an explicit pattern: `{:byte, 0..255}`,
  `{:u32, 0..0xFFFFFFFF}`, or a 4-byte binary (`<<_::32>>`).
  """
  @spec fill(t(), fill_pattern()) :: :ok | {:error, Error.t()}
  def fill(%__MODULE__{} = buf, {:byte, byte}), do: fill_byte(buf, byte)
  def fill(%__MODULE__{} = buf, {:u32, word}), do: fill_u32(buf, word)

  def fill(%__MODULE__{} = buf, <<word::native-unsigned-32>>) do
    fill_u32(buf, word)
  end

  def fill(%__MODULE__{}, _pattern) do
    {:error,
     Error.new(:invalid_options,
       stage: :dma_heap,
       message: "Fill pattern must be {:byte, 0..255}, {:u32, u32}, or a 4-byte binary"
     )}
  end

  @doc """
  Deterministically unmaps and closes the underlying DMA-BUF file descriptor.
  Safe to call multiple times and safe under concurrent reads or G2D operations.
  """
  @spec close(t()) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{ref: ref}) do
    with :ok <- ensure_nif_loaded() do
      case NIF.dmabuf_close(ref) do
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

    def inspect(%SunxiCedar.DmaBuf{size: size}, _opts) do
      concat(["#SunxiCedar.DmaBuf<size=", to_string(size), ">"])
    end
  end
end
