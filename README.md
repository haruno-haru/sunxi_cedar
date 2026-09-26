# SunxiCedar

Allwinner Cedar hardware video codec, G2D 2D graphics accelerator, and Linux
DMA-BUF heap library for Elixir.

`SunxiCedar` runs cleanly on standard Linux distributions (Debian, Armbian,
Buildroot, Yocto) and Nerves targets alike, with zero link-time dependencies
on proprietary Allwinner shared libraries and zero Nerves runtime coupling.

## Architecture

`SunxiCedar` is organized into three independent subsystems:

- **DMA-BUF Heap (`SunxiCedar.DmaHeap`, `SunxiCedar.DmaBuf`)**:
  Pure Linux kernel UAPI (`<linux/dma-heap.h>` and `<linux/dma-buf.h>`) NIF
  linking only against `libc`. Allocates physically contiguous or system-backed
  DMA-BUF buffers (`:reserved` or `:system`), exposes GC-managed `DmaBuf`
  handles with `active_ops` reference counting, and provides cache-coherent
  CPU access via `DMA_BUF_IOCTL_SYNC` (`read/3`, `write/3`, `fill/2`).
- **Allwinner G2D (`SunxiCedar.G2D`, `SunxiCedar.G2D.Surface`)**:
  Pure Linux kernel `/dev/g2d` UAPI NIF for hardware-accelerated solid fills
  (`fill_rect/4`), scaling, color space conversion, rotation, and flipping
  (`blit/4`), and Porter-Duff alpha compositing (`blend/4`). All buffers are
  passed exclusively via DMA-BUF file descriptors (`use_phy_addr = 0, bbuff = 1`)
  with surface geometry, clipping rectangle, and buffer size validation before
  every ioctl.
- **Process-Isolated Cedar Video Engine (`SunxiCedar.Worker`, `SunxiCedar.Decoder`,
  `SunxiCedar.Encoder`, `SunxiCedar.BitStream`)**:
  Dedicated C Port worker (`priv/sunxi_cedar_worker`) that dynamically loads
  the CedarX shared libraries at runtime via `dlopen(3)`. Vendor driver faults
  cannot crash the BEAM VM, stale handles fail safely with `:stale_handle` after
  supervisor restarts, HEVC/VP8/VP9 planar YUV420P output automatically
  deinterleaves `NV12` using `nLineStride`, and `Encoder.encode/3` supports
  DMA-BUF file descriptor input over peer-authenticated `AF_UNIX` `SCM_RIGHTS`
  (avoiding BEAM heap copies and Erlang Port serialization of raw YUV frames).

## Installation

Add `sunxi_cedar` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:sunxi_cedar, "~> 0.1.0"}
  ]
end
```

On non-Linux hosts (such as macOS), `sunxi_cedar_nif.so` compiles as a stub NIF
returning `{:error, %SunxiCedar.Error{reason: :unsupported_platform}}` while
`sunxi_cedar_worker` builds natively so the full test suite and pure-Elixir
bitstream parsers run everywhere.

## Quick Start

### DMA-BUF Allocation and G2D Acceleration

```elixir
{:ok, heap} = SunxiCedar.DmaHeap.open(:reserved)
{:ok, src_buf} = SunxiCedar.DmaHeap.alloc(heap, 1920 * 1080 * 4)
{:ok, dst_buf} = SunxiCedar.DmaHeap.alloc(heap, 640 * 360 * 4)

{:ok, src} = SunxiCedar.G2D.Surface.new(src_buf, :argb8888, 1920, 1080)
{:ok, dst} = SunxiCedar.G2D.Surface.new(dst_buf, :argb8888, 640, 360)

{:ok, g2d} = SunxiCedar.G2D.open()
:ok = SunxiCedar.G2D.fill_rect(g2d, src, 0xFF102030)
:ok = SunxiCedar.G2D.blit(g2d, src, dst)
```

### Hardware Video Decoding

```elixir
{:ok, worker} = SunxiCedar.Worker.start_link()

# Decode an entire Annex-B stream, MJPEG stream, or VP8/VP9 IVF container
{:ok, frames} = SunxiCedar.Decoder.decode_all(worker, h264_bytes, codec: :h264)

# Or stream packets incrementally
{:ok, dec} = SunxiCedar.Decoder.open(worker, codec: :hevc, format: :yuv420p)
{:ok, frames_1} = SunxiCedar.Decoder.push(dec, access_unit, pts: 0)
{:ok, tail_frames} = SunxiCedar.Decoder.flush(dec)
:ok = SunxiCedar.Decoder.close(dec)
```

### Hardware Video Encoding (Binary or DMA-BUF)

```elixir
{:ok, worker} = SunxiCedar.Worker.start_link()

{:ok, enc} =
  SunxiCedar.Encoder.open(worker,
    codec: :h264,
    width: 1280,
    height: 720,
    input_format: :nv12,
    fps: 30,
    bitrate: 2_000_000,
    gop: 30
  )

sps_pps = SunxiCedar.Encoder.header(enc)

# Encode from a raw NV12 binary or directly from a %SunxiCedar.DmaBuf{}
{:ok, pkt} = SunxiCedar.Encoder.encode(enc, nv12_dmabuf, pts: 0, force_keyframe: true)
:ok = SunxiCedar.Encoder.close(enc)
```

## Library Resolution Order

When `:lib_dir` (or `SUNXI_CEDAR_LIB_DIR`) is configured:

1. If it points to a directory, `sunxi_cedar_worker` loads `libcdc_base.so`,
   `libVE.so`, `libMemAdapter.so`, `libfbm.so`, `libsbm.so`, `libvideoengine.so`,
   `libvdecoder.so`, `libvenc_base.so`, `libvenc_codec.so`, and `libvencoder.so`
   in dependency order from that directory.
2. If it points to a shared library file, `sunxi_cedar_worker` opens that exact
   file directly via `dlopen(3)`.

When unset, `sunxi_cedar_worker` searches `/usr/lib`, `/usr/lib/aarch64-linux-gnu`,
`/usr/lib/arm-linux-gnueabihf`, `/usr/local/lib`, and default dynamic linker paths.

## License

MIT License. See [LICENSE](LICENSE).
