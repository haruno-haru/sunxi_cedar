defmodule SunxiCedar.NIF do
  @moduledoc false

  @on_load :load_nif

  @doc false
  def load_nif do
    path = Application.app_dir(:sunxi_cedar, "priv/sunxi_cedar_nif")

    case :erlang.load_nif(String.to_charlist(path), 0) do
      :ok ->
        :persistent_term.put({__MODULE__, :loaded}, true)
        :persistent_term.put({__MODULE__, :load_error}, nil)
        :ok

      {:error, reason} ->
        :persistent_term.put({__MODULE__, :loaded}, false)
        :persistent_term.put({__MODULE__, :load_error}, reason)
        :ok
    end
  end

  @doc false
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get({__MODULE__, :loaded}, false)

  @doc false
  @spec load_error() :: term() | nil
  def load_error, do: :persistent_term.get({__MODULE__, :load_error}, nil)

  def platform_supported, do: :erlang.nif_error(:nif_not_loaded)
  def char_device_available(_path), do: :erlang.nif_error(:nif_not_loaded)

  def dma_heap_open(_path), do: :erlang.nif_error(:nif_not_loaded)
  def dma_heap_close(_heap), do: :erlang.nif_error(:nif_not_loaded)
  def dma_heap_alloc(_heap, _size), do: :erlang.nif_error(:nif_not_loaded)

  def dmabuf_fd(_buf), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_dup_fd(_buf), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_size(_buf), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_read(_buf, _offset, _len), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_write(_buf, _offset, _iodata), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_fill_byte(_buf, _byte), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_fill_u32(_buf, _pattern), do: :erlang.nif_error(:nif_not_loaded)
  def dmabuf_close(_buf), do: :erlang.nif_error(:nif_not_loaded)

  def close_raw_fd(_fd), do: :erlang.nif_error(:nif_not_loaded)
  def unix_peer_cred(_os_fd), do: :erlang.nif_error(:nif_not_loaded)
  def unix_euid, do: :erlang.nif_error(:nif_not_loaded)

  def g2d_open(_path), do: :erlang.nif_error(:nif_not_loaded)
  def g2d_close(_g2d), do: :erlang.nif_error(:nif_not_loaded)
  def g2d_version(_g2d), do: :erlang.nif_error(:nif_not_loaded)
  def g2d_fill_rect(_g2d, _dst_surface, _rect, _color), do: :erlang.nif_error(:nif_not_loaded)

  def g2d_blit(_g2d, _src_surface, _dst_surface, _src_rect, _dst_rect, _flag_h),
    do: :erlang.nif_error(:nif_not_loaded)

  def g2d_blend(_g2d, _src_surface, _dst_surface, _src_rect, _dst_rect, _bld_cmd),
    do: :erlang.nif_error(:nif_not_loaded)
end
