defmodule SunxiCedar do
  @moduledoc """
  Hardware video codec, G2D 2D graphics acceleration, and Linux DMA-BUF heap
  library for Allwinner SoCs in Elixir.

  `SunxiCedar` is structured into three independent subsystems with zero
  link-time vendor dependencies and zero Nerves coupling, running identically
  on standard Linux distributions (Debian, Armbian, Buildroot) and embedded targets:

  1. **DMA-BUF Heap (`SunxiCedar.DmaHeap`, `SunxiCedar.DmaBuf`)**: Pure Linux
     `<linux/dma-heap.h>` and `<linux/dma-buf.h>` NIF providing GC-managed,
     refcounted, `DMA_BUF_IOCTL_SYNC`-coherent buffers.
  2. **Allwinner G2D (`SunxiCedar.G2D`, `SunxiCedar.G2D.Surface`)**: Pure Linux
     `/dev/g2d` UAPI NIF for hardware fills, color-space conversion, scaling,
     rotation, flipping, and Porter-Duff alpha blending strictly over DMA-BUF fds.
  3. **Cedar Video Engine (`SunxiCedar.Worker`, `SunxiCedar.Decoder`,
     `SunxiCedar.Encoder`, `SunxiCedar.BitStream`)**: Process-isolated C worker
     loading CedarX shared libraries dynamically via `dlopen(3)`, supporting
     H.264, HEVC, MJPEG, VP8, and VP9 decoding and H.264, HEVC, and JPEG encoding
     from binaries or DMA-BUF file descriptors over `AF_UNIX` `SCM_RIGHTS`.

  ## Quick Start

      # 1. Allocate a DMA-BUF and draw with G2D
      {:ok, heap} = SunxiCedar.DmaHeap.open(:reserved)
      {:ok, buf} = SunxiCedar.DmaHeap.alloc(heap, 1920 * 1080 * 4)
      {:ok, g2d} = SunxiCedar.G2D.open()
      {:ok, surf} = SunxiCedar.G2D.Surface.new(buf, :argb8888, 1920, 1080)
      :ok = SunxiCedar.G2D.fill_rect(g2d, surf, 0xFF112233)

      # 2. Decode or encode video through the isolated Cedar worker
      {:ok, worker} = SunxiCedar.Worker.start_link()
      {:ok, frames} = SunxiCedar.Decoder.decode_all(worker, h264_bytes, codec: :h264)
  """

  alias SunxiCedar.{DmaHeap, Error, G2D, NIF, Worker}

  @doc """
  Returns a child specification for supervising a `SunxiCedar.Worker`.
  """
  @spec child_spec([Worker.option()]) :: Supervisor.child_spec()
  def child_spec(opts \\ []), do: Worker.child_spec(opts)

  @doc """
  Starts a linked `SunxiCedar.Worker`. See `SunxiCedar.Worker.start_link/1`.
  """
  @spec start_link([Worker.option()]) :: GenServer.on_start()
  def start_link(opts \\ []), do: Worker.start_link(opts)

  @doc """
  Stops a running `SunxiCedar.Worker`.
  """
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(server, timeout \\ 5_000), do: Worker.stop(server, timeout)

  @doc """
  Returns `true` if CedarX video libraries can be loaded and initialized in an
  isolated probe worker on this host.
  """
  @spec available?([Worker.option()]) :: boolean()
  def available?(opts \\ []) when is_list(opts) do
    case probe_worker(opts) do
      %{loaded: true} -> true
      _ -> false
    end
  end

  @doc """
  Probes all three subsystems (NIF/DMA-BUF heap, G2D, and Cedar video libraries)
  using a temporary isolated worker and returns a diagnostic summary map.
  """
  @spec probe([Worker.option()]) :: {:ok, map()}
  def probe(opts \\ []) when is_list(opts) do
    cedar = probe_worker(opts)
    {:ok, build_summary(cedar)}
  end

  @doc """
  Returns a diagnostic summary map for all three subsystems (NIF/DMA-BUF heap,
  G2D, and Cedar video libraries).

  Accepts either a keyword list of probe options (delegating to `probe/1`) or a
  running `SunxiCedar.Worker` server (pid, registered name, or `{:via, ...}` tuple),
  querying the running worker directly without spawning a temporary process.
  """
  @spec info(GenServer.server() | [Worker.option()]) :: {:ok, map()} | {:error, Error.t()}
  def info(server_or_opts \\ [])

  def info(opts) when is_list(opts) do
    probe(opts)
  end

  def info(server) when is_pid(server) or is_atom(server) or is_tuple(server) do
    with {:ok, cedar} <- Worker.info(server) do
      {:ok, build_summary(cedar)}
    end
  end

  defp build_summary(cedar) do
    nif_loaded = NIF.loaded?()
    platform_supported = nif_loaded and NIF.platform_supported()
    dma_heap_reserved = DmaHeap.available?(:reserved)
    dma_heap_system = DmaHeap.available?(:system)
    g2d_avail = G2D.available?()
    g2d_version = probe_g2d_version(g2d_avail)

    %{
      nif_loaded: nif_loaded,
      platform_supported: platform_supported,
      dma_heap: %{
        reserved: dma_heap_reserved,
        system: dma_heap_system
      },
      g2d: %{
        available: g2d_avail,
        version: g2d_version
      },
      cedar: cedar
    }
  end

  defp probe_g2d_version(false), do: nil

  defp probe_g2d_version(true) do
    case G2D.open() do
      {:ok, g2d} ->
        try do
          case G2D.version(g2d) do
            {:ok, ver} -> ver
            _ -> nil
          end
        after
          _ = G2D.close(g2d)
        end

      _ ->
        nil
    end
  end

  defp probe_worker(opts) do
    probe_opts = Keyword.drop(opts, [:name])

    case Worker.start(probe_opts) do
      {:ok, pid} ->
        try do
          case Worker.info(pid, timeout: 5_000) do
            {:ok, map} ->
              map

            {:error, err} ->
              %{
                loaded: false,
                decoder_ready: false,
                encoder_ready: false,
                dmabuf_ready: false,
                error: err.message
              }
          end
        after
          try do
            Worker.stop(pid, 2_000)
          catch
            :exit, _ -> :ok
          end
        end

      {:error, reason} ->
        %{
          loaded: false,
          decoder_ready: false,
          encoder_ready: false,
          dmabuf_ready: false,
          error: inspect(reason)
        }
    end
  end
end
