defmodule SunxiCedar.DmaBuf do
  @moduledoc """
  GC-managed handle to a Linux DMA-BUF allocation backed by `mmap(2)` and
  cache-coherent `DMA_BUF_IOCTL_SYNC` CPU access.

  Buffers allocated through `SunxiCedar.DmaHeap.alloc/2` can be passed directly
  to `SunxiCedar.G2D` surfaces, `SunxiCedar.Encoder.encode/3`, or any Linux
  DMA-BUF consumer (such as DRM/KMS via `fd/1`).

  All concurrent CPU reads/writes and G2D ioctls pin an internal reference count
  so calling `close/1` while an operation is in flight safely defers `munmap(2)`
  and `close(2)` until the last active operation finishes.
  """

  alias SunxiCedar.NIF

  @enforce_keys [:ref, :fd, :size]
  defstruct [:ref, :fd, :size]

  @type t :: %__MODULE__{
          ref: reference(),
          fd: non_neg_integer(),
          size: pos_integer()
        }

  @type fill_pattern :: non_neg_integer() | {:u32, non_neg_integer()} | <<_::32>>

  @doc """
  Returns the currently open OS file descriptor, or `{:error, :closed}` once closed.
  """
  @spec fd(t()) :: {:ok, non_neg_integer()} | {:error, :closed | :unsupported_platform}
  def fd(%__MODULE__{ref: ref}), do: NIF.dmabuf_fd(ref)

  @doc """
  Returns the total byte size of the DMA-BUF allocation.
  """
  @spec size(t()) :: pos_integer()
  def size(%__MODULE__{size: sz}), do: sz

  @doc """
  Reads the entire buffer contents with `DMA_BUF_IOCTL_SYNC` (`START|READ` .. `END|READ`).
  """
  @spec read(t()) :: {:ok, binary()} | {:error, atom() | {:errno, integer()}}
  def read(%__MODULE__{size: sz} = buf), do: read(buf, 0, sz)

  @doc """
  Reads `length` bytes starting at `offset` with `DMA_BUF_IOCTL_SYNC` cache coherence.
  """
  @spec read(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary()} | {:error, atom() | {:errno, integer()}}
  def read(%__MODULE__{ref: ref, size: sz}, offset, len)
      when is_integer(offset) and is_integer(len) do
    cond do
      offset < 0 or len < 0 ->
        {:error, :out_of_bounds}

      offset > sz or len > sz - offset ->
        {:error, :out_of_bounds}

      true ->
        NIF.dmabuf_read(ref, offset, len)
    end
  end

  def read(%__MODULE__{}, _offset, _len), do: {:error, :invalid_options}

  @doc """
  Writes `iodata` at offset `0` with `DMA_BUF_IOCTL_SYNC` (`START|WRITE` .. `END|WRITE`).
  """
  @spec write(t(), iodata()) :: :ok | {:error, atom() | {:errno, integer()}}
  def write(%__MODULE__{} = buf, iodata), do: write(buf, 0, iodata)

  @doc """
  Writes `iodata` starting at `offset` with `DMA_BUF_IOCTL_SYNC` cache coherence.
  """
  @spec write(t(), non_neg_integer(), iodata()) :: :ok | {:error, atom() | {:errno, integer()}}
  def write(%__MODULE__{ref: ref, size: sz}, offset, iodata)
      when is_integer(offset) and (is_binary(iodata) or is_list(iodata)) do
    len = IO.iodata_length(iodata)

    cond do
      offset < 0 ->
        {:error, :out_of_bounds}

      offset > sz or len > sz - offset ->
        {:error, :out_of_bounds}

      true ->
        NIF.dmabuf_write(ref, offset, iodata)
    end
  rescue
    ArgumentError -> {:error, :invalid_options}
  end

  def write(%__MODULE__{}, _offset, _iodata), do: {:error, :invalid_options}

  @doc """
  Fills the entire buffer with either a single byte (`0..255`), a 4-byte binary,
  or a 32-bit pattern (`{:u32, value}` or an integer in `256..0xFFFFFFFF`).
  """
  @spec fill(t(), fill_pattern()) :: :ok | {:error, atom() | {:errno, integer()}}
  def fill(%__MODULE__{ref: ref}, byte) when is_integer(byte) and byte >= 0 and byte <= 255 do
    NIF.dmabuf_fill_byte(ref, byte)
  end

  def fill(%__MODULE__{ref: ref}, {:u32, word})
      when is_integer(word) and word >= 0 and word <= 0xFFFFFFFF do
    NIF.dmabuf_fill_u32(ref, word)
  end

  def fill(%__MODULE__{ref: ref}, <<word::native-unsigned-32>>) do
    NIF.dmabuf_fill_u32(ref, word)
  end

  def fill(%__MODULE__{ref: ref}, word)
      when is_integer(word) and word > 255 and word <= 0xFFFFFFFF do
    NIF.dmabuf_fill_u32(ref, word)
  end

  def fill(%__MODULE__{}, _pattern), do: {:error, :invalid_options}

  @doc """
  Deterministically unmaps and closes the underlying DMA-BUF file descriptor.
  Safe to call multiple times and safe under concurrent reads or G2D operations.
  """
  @spec close(t()) :: :ok | {:error, :unsupported_platform}
  def close(%__MODULE__{ref: ref}), do: NIF.dmabuf_close(ref)

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%SunxiCedar.DmaBuf{fd: fd, size: size}, _opts) do
      concat(["#SunxiCedar.DmaBuf<fd=", to_string(fd), ", size=", to_string(size), ">"])
    end
  end
end
