/* SPDX-License-Identifier: GPL-2.0-or-later WITH Linux-syscall-note */
/*
 * Minimal Linux kernel UAPI definitions for Allwinner sunxi-g2d (/dev/g2d).
 *
 * Only the enhanced G2D 2.0 ioctl structures and constants used by
 * sunxi_cedar_nif.c are declared here. All buffers are passed exclusively
 * via Linux DMA-BUF file descriptors (use_phy_addr = 0, bbuff = 1).
 */

#ifndef SUNXI_CEDAR_G2D_UAPI_H
#define SUNXI_CEDAR_G2D_UAPI_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __linux__
#include <sys/ioctl.h>
#endif

typedef enum {
    G2D_FORMAT_ARGB8888           = 0x00,
    G2D_FORMAT_ABGR8888           = 0x01,
    G2D_FORMAT_RGBA8888           = 0x02,
    G2D_FORMAT_BGRA8888           = 0x03,
    G2D_FORMAT_XRGB8888           = 0x04,
    G2D_FORMAT_XBGR8888           = 0x05,
    G2D_FORMAT_RGBX8888           = 0x06,
    G2D_FORMAT_BGRX8888           = 0x07,
    G2D_FORMAT_RGB888             = 0x08,
    G2D_FORMAT_BGR888             = 0x09,
    G2D_FORMAT_RGB565             = 0x0A,
    G2D_FORMAT_BGR565             = 0x0B,
    G2D_FORMAT_ARGB4444           = 0x0C,
    G2D_FORMAT_ABGR4444           = 0x0D,
    G2D_FORMAT_RGBA4444           = 0x0E,
    G2D_FORMAT_BGRA4444           = 0x0F,
    G2D_FORMAT_ARGB1555           = 0x10,
    G2D_FORMAT_ABGR1555           = 0x11,
    G2D_FORMAT_RGBA5551           = 0x12,
    G2D_FORMAT_BGRA5551           = 0x13,
    G2D_FORMAT_ARGB2101010        = 0x14,
    G2D_FORMAT_ABGR2101010        = 0x15,
    G2D_FORMAT_RGBA1010102        = 0x16,
    G2D_FORMAT_BGRA1010102        = 0x17,

    /* Packed YUV 4:2:2 (named MSB-to-LSB within 32-bit little-endian word) */
    G2D_FORMAT_IYUV422_V0Y1U0Y0   = 0x20, /* YUYV in memory */
    G2D_FORMAT_IYUV422_Y1V0Y0U0   = 0x21, /* UYVY in memory */
    G2D_FORMAT_IYUV422_U0Y1V0Y0   = 0x22, /* YVYU in memory */
    G2D_FORMAT_IYUV422_Y1U0Y0V0   = 0x23, /* VYUY in memory */

    /* Semi-planar & planar YUV 4:2:2 */
    G2D_FORMAT_YUV422UVC_V1U1V0U0 = 0x24, /* NV16 (U first in memory) */
    G2D_FORMAT_YUV422UVC_U1V1U0V0 = 0x25, /* NV61 (V first in memory) */
    G2D_FORMAT_YUV422_PLANAR      = 0x26, /* YUV422P */

    /* Semi-planar & planar YUV 4:2:0 */
    G2D_FORMAT_YUV420UVC_V1U1V0U0 = 0x28, /* NV12 (U first in memory) */
    G2D_FORMAT_YUV420UVC_U1V1U0V0 = 0x29, /* NV21 (V first in memory) */
    G2D_FORMAT_YUV420_PLANAR      = 0x2A, /* YUV420P / I420 */

    G2D_FORMAT_YUV411UVC_V1U1V0U0 = 0x2C,
    G2D_FORMAT_YUV411UVC_U1V1U0V0 = 0x2D,
    G2D_FORMAT_YUV411_PLANAR      = 0x2E,

    G2D_FORMAT_Y8                 = 0x30,
    G2D_FORMAT_MAX                = 0x3A
} g2d_fmt_enh;

typedef enum {
    G2D_BLT_NONE_H = 0x00000000,
    G2D_ROT_90     = 0x00000100,
    G2D_ROT_180    = 0x00000200,
    G2D_ROT_270    = 0x00000300,
    G2D_ROT_0      = 0x00000400,
    G2D_ROT_H      = 0x00001000,
    G2D_ROT_V      = 0x00002000
} g2d_blt_flags_h;

typedef enum {
    G2D_PIXEL_ALPHA  = 0,
    G2D_GLOBAL_ALPHA = 1,
    G2D_MIXER_ALPHA  = 2
} g2d_alpha_mode_enh;

typedef struct {
    int32_t  x;
    int32_t  y;
    uint32_t w;
    uint32_t h;
} g2d_rect;

typedef enum {
    G2D_BT601  = 0,
    G2D_BT709  = 1,
    G2D_BT2020 = 2
} g2d_color_gmt;

typedef struct {
    unsigned int x;
    unsigned int y;
} g2d_coor;

enum color_range {
    COLOR_RANGE_0_255  = 0,
    COLOR_RANGE_16_235 = 1
};

typedef struct {
    uint32_t w;
    uint32_t h;
} g2d_size;

typedef struct {
    int                bbuff;
    uint32_t           color;
    g2d_fmt_enh        format;
    uint32_t           laddr[3];
    uint32_t           haddr[3];
    uint32_t           width;
    uint32_t           height;
    uint32_t           align[3];
    g2d_rect           clip_rect;
    g2d_size           resize;
    g2d_coor           coor;
    g2d_color_gmt      gamut;
    int                bpremul;
    uint8_t            alpha;
    g2d_alpha_mode_enh mode;
    int                fd;
    uint32_t           use_phy_addr;
    enum color_range   color_range;
} g2d_image_enh;

typedef struct {
    g2d_image_enh dst_image_h;
} g2d_fillrect_h;

typedef struct {
    g2d_blt_flags_h flag_h;
    g2d_image_enh   src_image_h;
    g2d_image_enh   dst_image_h;
} g2d_blt_h;

typedef enum {
    G2D_BLD_CLEAR   = 0x00000001,
    G2D_BLD_COPY    = 0x00000002,
    G2D_BLD_DST     = 0x00000003,
    G2D_BLD_SRCOVER = 0x00000004,
    G2D_BLD_DSTOVER = 0x00000005,
    G2D_BLD_SRCIN   = 0x00000006,
    G2D_BLD_DSTIN   = 0x00000007,
    G2D_BLD_SRCOUT  = 0x00000008,
    G2D_BLD_DSTOUT  = 0x00000009,
    G2D_BLD_SRCATOP = 0x0000000A,
    G2D_BLD_DSTATOP = 0x0000000B,
    G2D_BLD_XOR     = 0x0000000C,
    G2D_CK_SRC      = 0x00010000,
    G2D_CK_DST      = 0x00020000
} g2d_bld_cmd_flag;

typedef struct {
    bool     match_rule;
    uint32_t max_color;
    uint32_t min_color;
} g2d_ck;

typedef struct {
    g2d_bld_cmd_flag bld_cmd;
    g2d_image_enh    dst_image;
    g2d_image_enh    src_image[4];
    g2d_ck           ck_para;
} g2d_bld;

struct g2d_hardware_version {
    uint32_t g2d_version;
    uint32_t chip_version;
};

#define SUNXI_G2D_IOC_MAGIC 'G'
#define G2D_CMD_BITBLT_H    0x55u
#define G2D_CMD_FILLRECT_H  0x56u
#define G2D_CMD_BLD_H       0x57u

#ifdef __linux__
#define G2D_CMD_QUERY_VERSION _IOR(SUNXI_G2D_IOC_MAGIC, 0x9F, struct g2d_hardware_version)
#endif

_Static_assert(sizeof(g2d_rect) == 16, "g2d_rect size mismatch");
_Static_assert(sizeof(g2d_size) == 8, "g2d_size size mismatch");
_Static_assert(sizeof(g2d_coor) == 8, "g2d_coor size mismatch");
_Static_assert(sizeof(g2d_image_enh) == 116, "g2d_image_enh size mismatch");
_Static_assert(sizeof(g2d_fillrect_h) == 116, "g2d_fillrect_h size mismatch");
_Static_assert(sizeof(g2d_blt_h) == 236, "g2d_blt_h size mismatch");
_Static_assert(sizeof(g2d_ck) == 12, "g2d_ck size mismatch");
_Static_assert(sizeof(g2d_bld) == 596, "g2d_bld size mismatch");
_Static_assert(sizeof(struct g2d_hardware_version) == 8, "g2d_hardware_version size mismatch");

#endif /* SUNXI_CEDAR_G2D_UAPI_H */
