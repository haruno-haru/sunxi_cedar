/*
 * fake_cedar.c - Mock Allwinner CedarX shared library for end-to-end testing
 * of sunxi_cedar_worker on macOS and Linux without proprietary vendor binaries.
 *
 * Copyright (c) 2026 Haruno Haru
 * Licensed under the MIT License.
 */

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../c_src/cedar_abi.h"

/* ========================================================================= */
/* Global memops accounting                                                  */
/* ========================================================================= */

static int g_memops_open_count = 0;
static int g_vd_plugin_count = 0;
static int g_flush_cache_count = 0;

static int fake_mem_open(void) {
    g_memops_open_count++;
    return 0;
}

static void fake_mem_close(void) {
    if (g_memops_open_count > 0) {
        g_memops_open_count--;
    }
}

static void fake_mem_flush_cache(void *mem, int size) {
    (void)mem;
    (void)size;
    g_flush_cache_count++;
}

static ScMemOpsS g_fake_memops = {
    .open = fake_mem_open,
    .close = fake_mem_close,
    .flush_cache = fake_mem_flush_cache
};

void AddVDPlugin(void) {
    g_vd_plugin_count++;
}

ScMemOpsS *MemAdapterGetOpsS(void) {
    return &g_fake_memops;
}

/* ========================================================================= */
/* Fake Decoder                                                              */
/* ========================================================================= */

#define FAKE_RING_SIZE 4096u
#define FAKE_MAX_Q     16u

typedef struct {
    int64_t  pts;
    uint32_t pkt_len;
    uint8_t  first_byte;
    bool     bad_pkt;
    bool     delay_to_flush;
    bool     force_planar;
    bool     bad_pixfmt;
    bool     odd_stride;
} fake_dec_pkt_t;

typedef struct {
    int      codec;
    int      out_pix_fmt;
    int      width;
    int      height;
    int      stride;
    uint8_t  ring[FAKE_RING_SIZE];
    uint32_t ring_write_pos;
    uint32_t pending_req_len;

    fake_dec_pkt_t pending[FAKE_MAX_Q];
    size_t         pending_count;

    fake_dec_pkt_t delayed[FAKE_MAX_Q];
    size_t         delayed_count;

    VideoPicture   pics[FAKE_MAX_Q];
    uint8_t       *pic_bufs[FAKE_MAX_Q];
    uint8_t       *pic_u_bufs[FAKE_MAX_Q];
    uint8_t       *pic_v_bufs[FAKE_MAX_Q];
    bool           pic_ready[FAKE_MAX_Q];
    bool           pic_borrowed[FAKE_MAX_Q];
    uint32_t       decoded_seq;
} fake_decoder_t;

void *CreateVideoDecoder(void) {
    fake_decoder_t *d = (fake_decoder_t *)calloc(1, sizeof(fake_decoder_t));
    if (d) {
        /* Start near end of ring buffer so wraparound happens immediately */
        d->ring_write_pos = FAKE_RING_SIZE - 8u;
    }
    return d;
}

int InitializeVideoDecoder(void *pDecoder, VideoStreamInfo *pVideoInfo, VConfig *pVconfig) {
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d || !pVideoInfo || !pVconfig || !pVconfig->memops) {
        return -1;
    }
    /* Verify HEVC/VP8/VP9 never request raw planar 420 from CedarX */
    if ((pVideoInfo->eCodecFormat == CEDAR_VDEC_CODEC_H265 ||
         pVideoInfo->eCodecFormat == CEDAR_VDEC_CODEC_VP8 ||
         pVideoInfo->eCodecFormat == CEDAR_VDEC_CODEC_VP9) &&
        pVconfig->eOutputPixelFormat == CEDAR_PIX_YUV_PLANER_420) {
        return -2;
    }
    /* Verify bIsFramePackage: 0 for Annex-B H.264/H.265, 1 for MJPEG/VP8/VP9 */
    int expected_frame_pkg =
        (pVideoInfo->eCodecFormat == CEDAR_VDEC_CODEC_H264 ||
         pVideoInfo->eCodecFormat == CEDAR_VDEC_CODEC_H265) ? 0 : 1;
    if (pVideoInfo->bIsFramePackage != expected_frame_pkg) {
        return -3;
    }

    d->codec = pVideoInfo->eCodecFormat;
    d->out_pix_fmt = pVconfig->eOutputPixelFormat;
    d->width = pVideoInfo->nWidth > 0 ? pVideoInfo->nWidth : 20;
    d->height = pVideoInfo->nHeight > 0 ? pVideoInfo->nHeight : 12;
    /* Intentionally pad stride > width (16-aligned + extra 16 bytes) to exercise stride handling */
    d->stride = ((d->width + 15) & ~15) + 16;
    return 0;
}

int RequestVideoStreamBuffer(void *pDecoder, int nRequireSize,
                             char **ppBuf, int *pBufSize,
                             char **ppRingBuf, int *pRingBufSize,
                             int nStreamBufIndex) {
    (void)nStreamBufIndex;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d || nRequireSize <= 0 || (uint32_t)nRequireSize > FAKE_RING_SIZE) {
        return -1;
    }

    uint32_t tail = FAKE_RING_SIZE - d->ring_write_pos;
    if (tail >= (uint32_t)nRequireSize) {
        *ppBuf = (char *)(d->ring + d->ring_write_pos);
        *pBufSize = nRequireSize;
        *ppRingBuf = NULL;
        *pRingBufSize = 0;
    } else {
        *ppBuf = (char *)(d->ring + d->ring_write_pos);
        *pBufSize = (int)tail;
        *ppRingBuf = (char *)d->ring;
        *pRingBufSize = nRequireSize - (int)tail;
    }
    d->pending_req_len = (uint32_t)nRequireSize;
    return 0;
}

int SubmitVideoStreamData(void *pDecoder, VideoStreamDataInfo *pDataInfo, int nStreamBufIndex) {
    (void)nStreamBufIndex;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d || !pDataInfo || pDataInfo->nLength <= 0 || d->pending_count >= FAKE_MAX_Q) {
        return -1;
    }

    /* Reconstruct submitted bytes across ring wraparound */
    uint32_t len = (uint32_t)pDataInfo->nLength;
    uint8_t tmp[64];
    uint32_t check_len = len < sizeof(tmp) ? len : (uint32_t)sizeof(tmp);
    for (uint32_t i = 0; i < check_len; i++) {
        tmp[i] = d->ring[(d->ring_write_pos + i) % FAKE_RING_SIZE];
    }
    d->ring_write_pos = (d->ring_write_pos + len) % FAKE_RING_SIZE;

    /* Ignore standard non-picture flush delimiter NALs (H.264 EOS / HEVC AUD) */
    static const uint8_t h264_eos[] = {0x00, 0x00, 0x00, 0x01, 0x0A};
    static const uint8_t hevc_aud[] = {0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50};
    if ((len == sizeof(h264_eos) && memcmp(tmp, h264_eos, sizeof(h264_eos)) == 0) ||
        (len == sizeof(hevc_aud) && memcmp(tmp, hevc_aud, sizeof(hevc_aud)) == 0)) {
        return 0;
    }

    fake_dec_pkt_t pkt;
    memset(&pkt, 0, sizeof(pkt));
    pkt.pts = pDataInfo->nPts;
    pkt.pkt_len = len;
    pkt.first_byte = check_len > 0 ? tmp[0] : 0;
    pkt.bad_pkt = (len == 7 && memcmp(tmp, "BAD_PKT", 7) == 0);
    pkt.delay_to_flush = (len >= 5 && memcmp(tmp, "DELAY", 5) == 0);
    pkt.force_planar = (len >= 12 && memcmp(tmp, "FORCE_PLANAR", 12) == 0);
    pkt.bad_pixfmt = (len >= 10 && memcmp(tmp, "BAD_PIXFMT", 10) == 0);
    pkt.odd_stride = (len >= 10 && memcmp(tmp, "ODD_STRIDE", 10) == 0);

    d->pending[d->pending_count++] = pkt;
    return 0;
}

static bool produce_picture(fake_decoder_t *d, const fake_dec_pkt_t *pkt) {
    size_t slot = FAKE_MAX_Q;
    for (size_t i = 0; i < FAKE_MAX_Q; i++) {
        if (!d->pic_ready[i] && !d->pic_borrowed[i]) {
            slot = i;
            break;
        }
    }
    if (slot == FAKE_MAX_Q) {
        return false;
    }

    int w = d->width;
    int h = d->height;
    int stride = pkt->odd_stride ? (d->stride + 1) : d->stride;
    int eff_pix_fmt = pkt->bad_pixfmt
                          ? 99
                          : (pkt->force_planar ? CEDAR_PIX_YUV_PLANER_420 : d->out_pix_fmt);
    size_t y_bytes = (size_t)stride * (size_t)h;
    size_t c_bytes = (size_t)stride * (size_t)(h / 2);

    free(d->pic_bufs[slot]);
    free(d->pic_u_bufs[slot]);
    free(d->pic_v_bufs[slot]);
    d->pic_bufs[slot] = NULL;
    d->pic_u_bufs[slot] = NULL;
    d->pic_v_bufs[slot] = NULL;

    uint8_t *buf = (uint8_t *)malloc(y_bytes + c_bytes);
    if (!buf) {
        return false;
    }
    /* Poison entire allocation (including stride padding) with 0xEE */
    memset(buf, 0xEE, y_bytes + c_bytes);

    uint32_t seq = d->decoded_seq++;

    /* Deterministic Y pattern */
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            buf[(size_t)y * (size_t)stride + (size_t)x] =
                (uint8_t)((x + y * 3 + (int)seq * 7 + (int)pkt->first_byte) & 0xFF);
        }
    }

    int cw = w / 2;
    int ch = h / 2;
    VideoPicture *pic = &d->pics[slot];
    memset(pic, 0, sizeof(*pic));
    pic->ePixelFormat = eff_pix_fmt;
    pic->nWidth = w;
    pic->nHeight = h;
    pic->nLineStride = stride;
    pic->nPts = pkt->pts;
    pic->pData0 = (char *)buf;
    pic->nBufFd = -1;
    pic->bFrameErrorFlag = 0;

    if (eff_pix_fmt == CEDAR_PIX_NV12) {
        uint8_t *uv = buf + y_bytes;
        for (int y = 0; y < ch; y++) {
            for (int x = 0; x < cw; x++) {
                uv[(size_t)y * (size_t)stride + (size_t)(2 * x)] =
                    (uint8_t)((0x40 + x + y * 2 + (int)seq) & 0xFF);
                uv[(size_t)y * (size_t)stride + (size_t)(2 * x + 1)] =
                    (uint8_t)((0xA0 + x * 2 + y + (int)seq) & 0xFF);
            }
        }
        pic->pData1 = (char *)uv;
        pic->pData2 = NULL;
    } else if (eff_pix_fmt == CEDAR_PIX_YUV_PLANER_420) {
        size_t c_stride = (size_t)(stride / 2);
        size_t u_plane_bytes = c_stride * (size_t)ch;
        /* Allocate exact planar-sized U/V buffers so any 2x NV12 OOB read traps under ASan */
        uint8_t *u = (uint8_t *)malloc(u_plane_bytes);
        uint8_t *v = (uint8_t *)malloc(u_plane_bytes);
        if (!u || !v) {
            free(buf);
            free(u);
            free(v);
            return false;
        }
        memset(u, 0xEE, u_plane_bytes);
        memset(v, 0xEE, u_plane_bytes);
        for (int y = 0; y < ch; y++) {
            for (int x = 0; x < cw; x++) {
                u[(size_t)y * c_stride + (size_t)x] =
                    (uint8_t)((0x40 + x + y * 2 + (int)seq) & 0xFF);
                v[(size_t)y * c_stride + (size_t)x] =
                    (uint8_t)((0xA0 + x * 2 + y + (int)seq) & 0xFF);
            }
        }
        d->pic_u_bufs[slot] = u;
        d->pic_v_bufs[slot] = v;
        pic->pData1 = (char *)u;
        pic->pData2 = (char *)v;
    } else {
        pic->pData1 = (char *)(buf + y_bytes);
        pic->pData2 = NULL;
    }

    d->pic_bufs[slot] = buf;
    d->pic_ready[slot] = true;
    return true;
}

int DecodeVideoStream(void *pDecoder, int bEndOfStream,
                      int bDecodeKeyFrameOnly, int bDropBFrameIfDelay,
                      int64_t nCurrentTimeUs) {
    (void)bDecodeKeyFrameOnly;
    (void)bDropBFrameIfDelay;
    (void)nCurrentTimeUs;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d) {
        return CEDAR_VDEC_UNSUPPORTED;
    }

    if (d->pending_count > 0) {
        fake_dec_pkt_t pkt = d->pending[0];
        memmove(&d->pending[0], &d->pending[1], (d->pending_count - 1) * sizeof(fake_dec_pkt_t));
        d->pending_count--;

        if (pkt.bad_pkt) {
            return CEDAR_VDEC_UNSUPPORTED;
        }
        if (pkt.delay_to_flush && !bEndOfStream) {
            if (d->delayed_count < FAKE_MAX_Q) {
                d->delayed[d->delayed_count++] = pkt;
            }
            return CEDAR_VDEC_CONTINUE;
        }
        if (!produce_picture(d, &pkt)) {
            return CEDAR_VDEC_NO_FRAME_BUFFER;
        }
        return CEDAR_VDEC_FRAME_DECODED;
    }

    if (bEndOfStream && d->delayed_count > 0) {
        fake_dec_pkt_t pkt = d->delayed[0];
        memmove(&d->delayed[0], &d->delayed[1], (d->delayed_count - 1) * sizeof(fake_dec_pkt_t));
        d->delayed_count--;
        if (!produce_picture(d, &pkt)) {
            return CEDAR_VDEC_NO_FRAME_BUFFER;
        }
        return CEDAR_VDEC_FRAME_DECODED;
    }

    return bEndOfStream ? CEDAR_VDEC_OK : CEDAR_VDEC_NO_BITSTREAM;
}

VideoPicture *RequestPicture(void *pDecoder, int nStreamIndex) {
    (void)nStreamIndex;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d) {
        return NULL;
    }
    for (size_t i = 0; i < FAKE_MAX_Q; i++) {
        if (d->pic_ready[i]) {
            d->pic_ready[i] = false;
            d->pic_borrowed[i] = true;
            return &d->pics[i];
        }
    }
    return NULL;
}

int ReturnPicture(void *pDecoder, VideoPicture *pPicture) {
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d || !pPicture) {
        return -1;
    }
    for (size_t i = 0; i < FAKE_MAX_Q; i++) {
        if (&d->pics[i] == pPicture && d->pic_borrowed[i]) {
            d->pic_borrowed[i] = false;
            return 0;
        }
    }
    return -1;
}

int VideoStreamDataSize(void *pDecoder, int nStreamBufIndex) {
    (void)nStreamBufIndex;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d) {
        return 0;
    }
    return (int)(d->pending_count + d->delayed_count);
}

int ValidPictureNum(void *pDecoder, int nStreamIndex) {
    (void)nStreamIndex;
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d) {
        return 0;
    }
    int count = 0;
    for (size_t i = 0; i < FAKE_MAX_Q; i++) {
        if (d->pic_ready[i]) {
            count++;
        }
    }
    return count;
}

void DestroyVideoDecoder(void *pDecoder) {
    fake_decoder_t *d = (fake_decoder_t *)pDecoder;
    if (!d) {
        return;
    }
    for (size_t i = 0; i < FAKE_MAX_Q; i++) {
        free(d->pic_bufs[i]);
        free(d->pic_u_bufs[i]);
        free(d->pic_v_bufs[i]);
    }
    free(d);
}

/* ========================================================================= */
/* Fake Encoder                                                              */
/* ========================================================================= */

#define FAKE_ENC_POOL 2u

typedef struct {
    int            codec;
    int            gop;
    int            quality;
    bool           force_key;
    bool           inited;
    VencBaseConfig base_cfg;

    uint32_t       size_y;
    uint32_t       size_c;
    uint8_t       *pool_y[FAKE_ENC_POOL];
    uint8_t       *pool_c[FAKE_ENC_POOL];
    bool           pool_checked_out[FAKE_ENC_POOL];

    bool           has_submitted;
    VencInputBuffer submitted;

    bool           has_bitstream;
    uint8_t        seg0[16];
    uint8_t        seg1[12];
    uint8_t        seg2[8];
    uint32_t       seg0_len;
    uint32_t       seg1_len;
    uint32_t       seg2_len;
    int64_t        out_pts;
    uint32_t       out_flags;
    uint32_t       frame_index;
} fake_encoder_t;

static unsigned char g_h264_sps_pps[] = {
    0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x29,
    0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80
};

static unsigned char g_hevc_vps_sps_pps[] = {
    0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01,
    0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01, 0x01,
    0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xC1, 0x73
};

void *VideoEncCreate(int eCodecType) {
    if (eCodecType != CEDAR_VENC_CODEC_H264 &&
        eCodecType != CEDAR_VENC_CODEC_H265 &&
        eCodecType != CEDAR_VENC_CODEC_JPEG) {
        return NULL;
    }
    fake_encoder_t *e = (fake_encoder_t *)calloc(1, sizeof(fake_encoder_t));
    if (e) {
        e->codec = eCodecType;
        e->gop = 30;
        e->quality = 80;
    }
    return e;
}

int VideoEncSetParameter(void *pEncoder, int indexType, void *paramData) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !paramData) {
        return -1;
    }
    switch (indexType) {
        case CEDAR_VENC_IDX_H264Param: {
            if (((uintptr_t)paramData & 7u) != 0) {
                return -10;
            }
            const VencH264Param *p = (const VencH264Param *)paramData;
            if (p->sQPRange.nMinqp > p->sQPRange.nQpInit ||
                p->sQPRange.nQpInit > p->sQPRange.nMaxqp) {
                return -11;
            }
            e->gop = p->nMaxKeyInterval > 0 ? p->nMaxKeyInterval : 30;
            return 0;
        }
        case CEDAR_VENC_IDX_H265Param: {
            if (((uintptr_t)paramData & 7u) != 0) {
                return -10;
            }
            const VencH265Param *p = (const VencH265Param *)paramData;
            if (p->sQPRange.nMinqp > p->sQPRange.nQpInit ||
                p->sQPRange.nQpInit > p->sQPRange.nMaxqp) {
                return -11;
            }
            e->gop = p->idr_period > 0 ? p->idr_period : 30;
            return 0;
        }
        case CEDAR_VENC_IDX_JpegQuality:
            e->quality = *(const int *)paramData;
            return 0;
        case CEDAR_VENC_IDX_JpegEncMode:
        case CEDAR_VENC_IDX_SetVbvSize:
        case CEDAR_VENC_IDX_Bitrate:
        case CEDAR_VENC_IDX_Framerate:
        case CEDAR_VENC_IDX_MaxKeyInterval:
            return 0;
        case CEDAR_VENC_IDX_ForceKeyFrame:
            e->force_key = (*(const int *)paramData) != 0;
            return 0;
        default:
            return -1;
    }
}

int VideoEncGetParameter(void *pEncoder, int indexType, void *paramData) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !paramData) {
        return -1;
    }
    if (indexType == CEDAR_VENC_IDX_H264SPSPPS && e->codec == CEDAR_VENC_CODEC_H264) {
        VencHeaderData *h = (VencHeaderData *)paramData;
        h->pBuffer = g_h264_sps_pps;
        h->nLength = (unsigned int)sizeof(g_h264_sps_pps);
        return 0;
    }
    if (indexType == CEDAR_VENC_IDX_H265Header && e->codec == CEDAR_VENC_CODEC_H265) {
        VencHeaderData *h = (VencHeaderData *)paramData;
        h->pBuffer = g_hevc_vps_sps_pps;
        h->nLength = (unsigned int)sizeof(g_hevc_vps_sps_pps);
        return 0;
    }
    return -1;
}

int VideoEncInit(void *pEncoder, VencBaseConfig *pConfig) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pConfig || !pConfig->memops) {
        return -1;
    }
    e->base_cfg = *pConfig;
    e->inited = true;
    return 0;
}

int AllocInputBuffer(void *pEncoder, VencAllocateBufferParam *pBufferParam) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pBufferParam || pBufferParam->nSizeY == 0 || pBufferParam->nSizeC == 0) {
        return -1;
    }
    e->size_y = pBufferParam->nSizeY;
    e->size_c = pBufferParam->nSizeC;
    for (uint32_t i = 0; i < FAKE_ENC_POOL; i++) {
        e->pool_y[i] = (uint8_t *)calloc(1, e->size_y);
        e->pool_c[i] = (uint8_t *)calloc(1, e->size_c);
        e->pool_checked_out[i] = false;
        if (!e->pool_y[i] || !e->pool_c[i]) {
            return -1;
        }
    }
    return 0;
}

int GetOneAllocInputBuffer(void *pEncoder, VencInputBuffer *pInputBuffer) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pInputBuffer) {
        return -1;
    }
    for (uint32_t i = 0; i < FAKE_ENC_POOL; i++) {
        if (!e->pool_checked_out[i] && e->pool_y[i] && e->pool_c[i]) {
            e->pool_checked_out[i] = true;
            memset(pInputBuffer, 0, sizeof(*pInputBuffer));
            pInputBuffer->nID = i + 1u;
            pInputBuffer->pAddrVirY = e->pool_y[i];
            pInputBuffer->pAddrVirC = e->pool_c[i];
            pInputBuffer->nWidth = (int)e->base_cfg.nInputWidth;
            pInputBuffer->nHeight = (int)e->base_cfg.nInputHeight;
            pInputBuffer->nAlign = 16;
            return 0;
        }
    }
    return -1;
}

int FlushCacheAllocInputBuffer(void *pEncoder, VencInputBuffer *pInputBuffer) {
    (void)pEncoder;
    (void)pInputBuffer;
    g_flush_cache_count++;
    return 0;
}

int AddOneInputBuffer(void *pEncoder, VencInputBuffer *pInputBuffer) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pInputBuffer) {
        return -1;
    }
    e->submitted = *pInputBuffer;
    e->has_submitted = true;
    return 0;
}

int VideoEncodeOneFrame(void *pEncoder) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !e->has_submitted) {
        return -1;
    }

    uint32_t w = e->base_cfg.nInputWidth;
    uint32_t h = e->base_cfg.nInputHeight;
    uint32_t stride = e->base_cfg.nStride;
    const uint8_t *py = e->submitted.pAddrVirY;
    const uint8_t *pc = e->submitted.pAddrVirC;

    /* Special failure sentinel to exercise input-pool cleanup on encode failure */
    if (w >= 4u && py[0] == 'F' && py[1] == 'A' && py[2] == 'I' && py[3] == 'L') {
        e->has_submitted = false;
        return -5;
    }

    /* Verify chroma stride padding uses neutral 0x80 rather than 0x00 */
    if (stride > w) {
        uint8_t pad_byte = (e->base_cfg.eInputFormat == CEDAR_VENC_PIX_YUV420SP ||
                            e->base_cfg.eInputFormat == CEDAR_VENC_PIX_YVU420SP)
                               ? pc[w]
                               : pc[w / 2u];
        if (pad_byte != 0x80u) {
            return -9;
        }
    }

    uint32_t sum_y = 0;
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            sum_y = (sum_y + py[y * stride + x]) & 0xFFFFFFFFu;
        }
    }

    uint32_t sum_c = 0;
    uint32_t ch = h / 2u;
    if (e->base_cfg.eInputFormat == CEDAR_VENC_PIX_YUV420SP ||
        e->base_cfg.eInputFormat == CEDAR_VENC_PIX_YVU420SP) {
        for (uint32_t y = 0; y < ch; y++) {
            for (uint32_t x = 0; x < w; x++) {
                sum_c = (sum_c + pc[y * stride + x]) & 0xFFFFFFFFu;
            }
        }
    } else {
        uint32_t cw = w / 2u;
        uint32_t c_stride = stride / 2u;
        uint32_t h16 = (h + 15u) & ~15u;
        size_t plane_sz = (size_t)c_stride * (size_t)(h16 / 2u);
        for (uint32_t y = 0; y < ch; y++) {
            for (uint32_t x = 0; x < cw; x++) {
                sum_c = (sum_c + pc[y * c_stride + x] + pc[plane_sz + y * c_stride + x]) & 0xFFFFFFFFu;
            }
        }
    }

    bool key = e->force_key || (e->codec == CEDAR_VENC_CODEC_JPEG) ||
               (e->frame_index % (uint32_t)e->gop == 0);
    e->force_key = false;

    /* Split encoded packet across pData0, pData1, pData2 to exercise 3-segment gather */
    if (e->codec == CEDAR_VENC_CODEC_JPEG) {
        e->seg0[0] = 0xFF; e->seg0[1] = 0xD8;
        e->seg0[2] = 0xFF; e->seg0[3] = 0xFE;
        e->seg0[4] = 0x00; e->seg0[5] = 0x0A;
        e->seg0[6] = (uint8_t)(e->quality & 0xFF);
        e->seg0[7] = (uint8_t)(e->frame_index & 0xFF);
        e->seg0_len = 8;

        e->seg1[0] = (uint8_t)((sum_y >> 24) & 0xFF);
        e->seg1[1] = (uint8_t)((sum_y >> 16) & 0xFF);
        e->seg1[2] = (uint8_t)((sum_y >> 8) & 0xFF);
        e->seg1[3] = (uint8_t)(sum_y & 0xFF);
        e->seg1[4] = (uint8_t)((sum_c >> 8) & 0xFF);
        e->seg1[5] = (uint8_t)(sum_c & 0xFF);
        e->seg1_len = 6;

        e->seg2[0] = 0xFF; e->seg2[1] = 0xD9;
        e->seg2_len = 2;
    } else if (e->codec == CEDAR_VENC_CODEC_H264) {
        e->seg0[0] = 0x00; e->seg0[1] = 0x00; e->seg0[2] = 0x00; e->seg0[3] = 0x01;
        e->seg0[4] = key ? 0x65 : 0x41;
        e->seg0[5] = 0x88;
        e->seg0_len = 6;

        e->seg1[0] = (uint8_t)((sum_y >> 24) & 0xFF);
        e->seg1[1] = (uint8_t)((sum_y >> 16) & 0xFF);
        e->seg1[2] = (uint8_t)((sum_y >> 8) & 0xFF);
        e->seg1[3] = (uint8_t)(sum_y & 0xFF);
        e->seg1_len = 4;

        e->seg2[0] = (uint8_t)((sum_c >> 24) & 0xFF);
        e->seg2[1] = (uint8_t)((sum_c >> 16) & 0xFF);
        e->seg2[2] = (uint8_t)((sum_c >> 8) & 0xFF);
        e->seg2[3] = (uint8_t)(sum_c & 0xFF);
        e->seg2_len = 4;
    } else {
        /* HEVC */
        e->seg0[0] = 0x00; e->seg0[1] = 0x00; e->seg0[2] = 0x00; e->seg0[3] = 0x01;
        e->seg0[4] = key ? 0x26 : 0x02;
        e->seg0[5] = 0x01;
        e->seg0_len = 6;

        e->seg1[0] = (uint8_t)((sum_y >> 24) & 0xFF);
        e->seg1[1] = (uint8_t)((sum_y >> 16) & 0xFF);
        e->seg1[2] = (uint8_t)((sum_y >> 8) & 0xFF);
        e->seg1[3] = (uint8_t)(sum_y & 0xFF);
        e->seg1_len = 4;

        e->seg2[0] = (uint8_t)((sum_c >> 24) & 0xFF);
        e->seg2[1] = (uint8_t)((sum_c >> 16) & 0xFF);
        e->seg2[2] = (uint8_t)((sum_c >> 8) & 0xFF);
        e->seg2[3] = (uint8_t)(sum_c & 0xFF);
        e->seg2_len = 4;
    }

    e->out_pts = e->submitted.nPts;
    e->out_flags = key ? CEDAR_VENC_FLAG_KEYFRAME : 0u;
    e->has_bitstream = true;
    e->frame_index++;
    return 0;
}

int AlreadyUsedInputBuffer(void *pEncoder, VencInputBuffer *pInputBuffer) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pInputBuffer || !e->has_submitted) {
        return -1;
    }
    *pInputBuffer = e->submitted;
    e->has_submitted = false;
    return 0;
}

int ReturnOneAllocInputBuffer(void *pEncoder, VencInputBuffer *pInputBuffer) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pInputBuffer) {
        return -1;
    }
    if (pInputBuffer->nID >= 1u && pInputBuffer->nID <= FAKE_ENC_POOL) {
        e->pool_checked_out[pInputBuffer->nID - 1u] = false;
        return 0;
    }
    return -1;
}

int GetOneBitstreamFrame(void *pEncoder, VencOutputBuffer *pBuffer) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e || !pBuffer || !e->has_bitstream) {
        return -1;
    }
    memset(pBuffer, 0, sizeof(*pBuffer));
    pBuffer->nID = (int)e->frame_index;
    pBuffer->nPts = e->out_pts;
    pBuffer->nFlag = e->out_flags;
    pBuffer->pData0 = e->seg0;
    pBuffer->nSize0 = e->seg0_len;
    pBuffer->pData1 = e->seg1;
    pBuffer->nSize1 = e->seg1_len;
    pBuffer->pData2 = e->seg2;
    pBuffer->nSize2 = e->seg2_len;
    return 0;
}

int FreeOneBitStreamFrame(void *pEncoder, VencOutputBuffer *pBuffer) {
    (void)pBuffer;
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e) {
        return -1;
    }
    e->has_bitstream = false;
    return 0;
}

int ReleaseAllocInputBuffer(void *pEncoder) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e) {
        return -1;
    }
    for (uint32_t i = 0; i < FAKE_ENC_POOL; i++) {
        free(e->pool_y[i]);
        free(e->pool_c[i]);
        e->pool_y[i] = NULL;
        e->pool_c[i] = NULL;
        e->pool_checked_out[i] = false;
    }
    return 0;
}

int VideoEncUnInit(void *pEncoder) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e) {
        return -1;
    }
    e->inited = false;
    return 0;
}

void VideoEncDestroy(void *pEncoder) {
    fake_encoder_t *e = (fake_encoder_t *)pEncoder;
    if (!e) {
        return;
    }
    (void)ReleaseAllocInputBuffer(e);
    free(e);
}
