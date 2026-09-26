/*
 * cedar_abi.h - Clean-room minimal C ABI definitions for dynamic loading of
 * Allwinner CedarX video decoder/encoder libraries via dlopen(3).
 *
 * Copyright (c) 2026 Haruno Haru
 * Licensed under the MIT License.
 *
 * Struct sizes and field offsets match the verified 64-bit LP64 CedarX ABI
 * and are checked at compile time with _Static_assert on 64-bit targets.
 */

#ifndef SUNXI_CEDAR_ABI_H
#define SUNXI_CEDAR_ABI_H

#include <stddef.h>
#include <stdint.h>

/* ========================================================================= */
/* Memory adapter operations table                                           */
/* ========================================================================= */

typedef struct ScMemOpsS {
    int (*open)(void);
    void *rsv_08;
    void (*close)(void);
    void *rsv_24[4];
    void (*flush_cache)(void *mem, int size);
    void *rsv_64[16];
} ScMemOpsS;

/* ========================================================================= */
/* Decoder ABI constants & structs                                           */
/* ========================================================================= */

enum {
    CEDAR_VDEC_CODEC_MJPEG = 0x101,
    CEDAR_VDEC_CODEC_VP8   = 0x112,
    CEDAR_VDEC_CODEC_VP9   = 0x113,
    CEDAR_VDEC_CODEC_H264  = 0x115,
    CEDAR_VDEC_CODEC_H265  = 0x116
};

enum {
    CEDAR_PIX_YUV_PLANER_420 = 1,
    CEDAR_PIX_NV21           = 5,
    CEDAR_PIX_NV12           = 6
};

enum {
    CEDAR_VDEC_UNSUPPORTED       = -1,
    CEDAR_VDEC_OK                = 0,
    CEDAR_VDEC_FRAME_DECODED     = 1,
    CEDAR_VDEC_CONTINUE          = 2,
    CEDAR_VDEC_KEYFRAME_DECODED  = 3,
    CEDAR_VDEC_NO_FRAME_BUFFER   = 4,
    CEDAR_VDEC_NO_BITSTREAM      = 5,
    CEDAR_VDEC_RESOLUTION_CHANGE = 6
};

typedef struct VideoStreamInfo {
    int      eCodecFormat;
    int      nWidth;
    int      nHeight;
    int      nFrameRate;
    uint64_t rsv_16_47[4];
    int      bIsFramePackage;
    uint8_t  rsv_52_71[20];
} VideoStreamInfo;

typedef struct VConfig {
    uint8_t    rsv_0_47[48];
    int        eOutputPixelFormat;
    uint8_t    rsv_52_71[20];
    int        nVbvBufferSize;
    uint8_t    rsv_76_87[12];
    int        nAlignStride;
    uint8_t    rsv_92_115[24];
    int        nDecodeSmoothFrameBufferNum;
    uint8_t    rsv_120_127[8];
    ScMemOpsS *memops;
    uint8_t    rsv_136_223[88];
} VConfig;

typedef struct VideoStreamDataInfo {
    char   *pData;
    int     nLength;
    int     pad_12;
    int64_t nPts;
    int64_t nPcr;
    int     bIsFirstPart;
    int     bIsLastPart;
    int     nID;
    int     nStreamIndex;
    int     bValid;
    uint8_t rsv_52_63[12];
} VideoStreamDataInfo;

typedef struct VideoPicture {
    uint8_t rsv_0_7[8];
    int     ePixelFormat;
    int     nWidth;
    int     nHeight;
    int     nLineStride;
    int     nTopOffset;
    int     nLeftOffset;
    int     nBottomOffset;
    int     nRightOffset;
    uint8_t rsv_40_63[24];
    int64_t nPts;
    uint8_t rsv_72_79[8];
    char   *pData0;
    char   *pData1;
    char   *pData2;
    uint8_t rsv_104_167[64];
    int     nBufFd;
    uint8_t rsv_172_187[16];
    int     bFrameErrorFlag;
    uint8_t rsv_192_319[128];
} VideoPicture;

/* ========================================================================= */
/* Encoder ABI constants & structs                                           */
/* ========================================================================= */

enum {
    CEDAR_VENC_CODEC_H264 = 0,
    CEDAR_VENC_CODEC_JPEG = 1,
    CEDAR_VENC_CODEC_H265 = 3
};

enum {
    CEDAR_VENC_PIX_YUV420SP = 0, /* NV12 */
    CEDAR_VENC_PIX_YVU420SP = 1, /* NV21 */
    CEDAR_VENC_PIX_YUV420P  = 2, /* I420 */
    CEDAR_VENC_PIX_YVU420P  = 3  /* YV12 */
};

enum {
    CEDAR_VENC_IDX_Bitrate        = 0,
    CEDAR_VENC_IDX_Framerate      = 1,
    CEDAR_VENC_IDX_MaxKeyInterval = 2,
    CEDAR_VENC_IDX_ForceKeyFrame  = 6,
    CEDAR_VENC_IDX_SetVbvSize     = 15,
    CEDAR_VENC_IDX_H264Param      = 0x100,
    CEDAR_VENC_IDX_H264SPSPPS     = 0x101,
    CEDAR_VENC_IDX_JpegQuality    = 0x200,
    CEDAR_VENC_IDX_JpegEncMode    = 0x202,
    CEDAR_VENC_IDX_H265Param      = 0x300,
    CEDAR_VENC_IDX_H265Header     = 0x304
};

enum {
    CEDAR_VENC_FLAG_KEYFRAME = 0x00000001u
};

typedef struct VencBaseConfig {
    uint32_t   rsv_0;
    uint32_t   nInputWidth;
    uint32_t   nInputHeight;
    uint32_t   nDstWidth;
    uint32_t   nDstHeight;
    uint32_t   nStride;
    int        eInputFormat;
    uint32_t   pad_28;
    ScMemOpsS *memops;
    uint8_t    rsv_40_79[40];
} VencBaseConfig;

typedef struct VencAllocateBufferParam {
    uint32_t nBufferNum;
    uint32_t nSizeY;
    uint32_t nSizeC;
} VencAllocateBufferParam;

typedef struct VencInputBuffer {
    uint64_t       nID;
    int64_t        nPts;
    uint32_t       nFlag;
    uint32_t       pad_20;
    unsigned char *pAddrPhyY;
    unsigned char *pAddrPhyC;
    unsigned char *pAddrVirY;
    unsigned char *pAddrVirC;
    int            nWidth;
    int            nHeight;
    int            nAlign;
    int            bEnableCorp;
    uint8_t        rsv_72_355[284];
    int            bAllocMemSelf;
    int            nShareBufFd;
    uint8_t        rsv_364_375[12];
} VencInputBuffer;

typedef struct VencOutputBuffer {
    int            nID;
    uint32_t       pad_4;
    int64_t        nPts;
    uint32_t       nFlag;
    uint32_t       nSize0;
    uint32_t       nSize1;
    uint32_t       pad_28;
    unsigned char *pData0;
    unsigned char *pData1;
    uint8_t        frame_info[24];
    uint32_t       nSize2;
    uint32_t       pad_76;
    unsigned char *pData2;
    uint8_t        rsv_88_215[128];
} VencOutputBuffer;

typedef struct VencHeaderData {
    unsigned char *pBuffer;
    unsigned int   nLength;
    uint32_t       pad_12;
} VencHeaderData;

typedef struct VencProfileLevel {
    int nProfile;
    int nLevel;
} VencProfileLevel;

typedef struct VencQPRange {
    int nMaxqp;
    int nMinqp;
    int nMaxPqp;
    int nMinPqp;
    int nQpInit;
    int bEnMbQpLimit;
} VencQPRange;

typedef struct VencGopParam {
    uint8_t bUseGopCtrlEn;
    uint8_t _pad_gop[3];
    int     eGopMode;
    int     nVirtualIFrameInterval;
    int     nSpInterval;
    uint8_t rsv_16_31[16];
} VencGopParam;

typedef struct VencFixQP {
    int32_t bEnable;
    int32_t nIQp;
    int32_t nPQp;
} VencFixQP;

typedef struct VencRcParam {
    _Alignas(8) int eRcMode;
    uint8_t         rsv_4_119[116];
    VencFixQP       sFixQp;
    int32_t         _pad_fixqp;
    uint8_t         rsv_136_319[184];
} VencRcParam;

typedef struct VencH264Param {
    VencProfileLevel sProfileLevel;
    int              bEntropyCodingCABAC;
    VencQPRange      sQPRange;
    int              nFramerate;
    int              nSrcFramerate;
    int              nBitrate;
    int              nMaxKeyInterval;
    int              nCodingMode;
    VencGopParam     sGopParam;
    VencRcParam      sRcParam;
} VencH264Param;

typedef struct VencH265Param {
    int              idr_period;
    VencProfileLevel sProfileLevel;
    VencQPRange      sQPRange;
    int              nFramerate;
    int              nSrcFramerate;
    int              nBitrate;
    int              nIntraPeriod;
    int              nGopSize;
    int              nQPInit;
    int              pad_60;
    VencRcParam      sRcParam;
    VencGopParam     sGopParam;
} VencH265Param;

/* ========================================================================= */
/* Compile-time 64-bit ABI layout assertions                                 */
/* ========================================================================= */

#if defined(__LP64__) || defined(__aarch64__) || defined(__x86_64__)
_Static_assert(sizeof(ScMemOpsS) == 192, "ScMemOpsS size mismatch");
_Static_assert(offsetof(ScMemOpsS, open) == 0, "ScMemOpsS.open offset");
_Static_assert(offsetof(ScMemOpsS, close) == 16, "ScMemOpsS.close offset");
_Static_assert(offsetof(ScMemOpsS, flush_cache) == 56, "ScMemOpsS.flush_cache offset");

_Static_assert(sizeof(VideoStreamInfo) == 72, "VideoStreamInfo size mismatch");
_Static_assert(offsetof(VideoStreamInfo, eCodecFormat) == 0, "VideoStreamInfo.eCodecFormat");
_Static_assert(offsetof(VideoStreamInfo, nWidth) == 4, "VideoStreamInfo.nWidth");
_Static_assert(offsetof(VideoStreamInfo, nHeight) == 8, "VideoStreamInfo.nHeight");
_Static_assert(offsetof(VideoStreamInfo, nFrameRate) == 12, "VideoStreamInfo.nFrameRate");
_Static_assert(offsetof(VideoStreamInfo, bIsFramePackage) == 48, "VideoStreamInfo.bIsFramePackage");

_Static_assert(sizeof(VConfig) == 224, "VConfig size mismatch");
_Static_assert(offsetof(VConfig, eOutputPixelFormat) == 48, "VConfig.eOutputPixelFormat");
_Static_assert(offsetof(VConfig, nVbvBufferSize) == 72, "VConfig.nVbvBufferSize");
_Static_assert(offsetof(VConfig, nAlignStride) == 88, "VConfig.nAlignStride");
_Static_assert(offsetof(VConfig, nDecodeSmoothFrameBufferNum) == 116, "VConfig.nDecodeSmoothFrameBufferNum");
_Static_assert(offsetof(VConfig, memops) == 128, "VConfig.memops");

_Static_assert(sizeof(VideoStreamDataInfo) == 64, "VideoStreamDataInfo size mismatch");
_Static_assert(offsetof(VideoStreamDataInfo, pData) == 0, "VideoStreamDataInfo.pData");
_Static_assert(offsetof(VideoStreamDataInfo, nLength) == 8, "VideoStreamDataInfo.nLength");
_Static_assert(offsetof(VideoStreamDataInfo, nPts) == 16, "VideoStreamDataInfo.nPts");
_Static_assert(offsetof(VideoStreamDataInfo, bIsFirstPart) == 32, "VideoStreamDataInfo.bIsFirstPart");
_Static_assert(offsetof(VideoStreamDataInfo, bIsLastPart) == 36, "VideoStreamDataInfo.bIsLastPart");
_Static_assert(offsetof(VideoStreamDataInfo, nID) == 40, "VideoStreamDataInfo.nID");
_Static_assert(offsetof(VideoStreamDataInfo, nStreamIndex) == 44, "VideoStreamDataInfo.nStreamIndex");
_Static_assert(offsetof(VideoStreamDataInfo, bValid) == 48, "VideoStreamDataInfo.bValid");

_Static_assert(sizeof(VideoPicture) == 320, "VideoPicture size mismatch");
_Static_assert(offsetof(VideoPicture, ePixelFormat) == 8, "VideoPicture.ePixelFormat");
_Static_assert(offsetof(VideoPicture, nWidth) == 12, "VideoPicture.nWidth");
_Static_assert(offsetof(VideoPicture, nHeight) == 16, "VideoPicture.nHeight");
_Static_assert(offsetof(VideoPicture, nLineStride) == 20, "VideoPicture.nLineStride");
_Static_assert(offsetof(VideoPicture, nTopOffset) == 24, "VideoPicture.nTopOffset");
_Static_assert(offsetof(VideoPicture, nLeftOffset) == 28, "VideoPicture.nLeftOffset");
_Static_assert(offsetof(VideoPicture, nBottomOffset) == 32, "VideoPicture.nBottomOffset");
_Static_assert(offsetof(VideoPicture, nRightOffset) == 36, "VideoPicture.nRightOffset");
_Static_assert(offsetof(VideoPicture, nPts) == 64, "VideoPicture.nPts");
_Static_assert(offsetof(VideoPicture, pData0) == 80, "VideoPicture.pData0");
_Static_assert(offsetof(VideoPicture, pData1) == 88, "VideoPicture.pData1");
_Static_assert(offsetof(VideoPicture, pData2) == 96, "VideoPicture.pData2");
_Static_assert(offsetof(VideoPicture, nBufFd) == 168, "VideoPicture.nBufFd");
_Static_assert(offsetof(VideoPicture, bFrameErrorFlag) == 188, "VideoPicture.bFrameErrorFlag");

_Static_assert(sizeof(VencBaseConfig) == 80, "VencBaseConfig size mismatch");
_Static_assert(offsetof(VencBaseConfig, nInputWidth) == 4, "VencBaseConfig.nInputWidth");
_Static_assert(offsetof(VencBaseConfig, nInputHeight) == 8, "VencBaseConfig.nInputHeight");
_Static_assert(offsetof(VencBaseConfig, nDstWidth) == 12, "VencBaseConfig.nDstWidth");
_Static_assert(offsetof(VencBaseConfig, nDstHeight) == 16, "VencBaseConfig.nDstHeight");
_Static_assert(offsetof(VencBaseConfig, nStride) == 20, "VencBaseConfig.nStride");
_Static_assert(offsetof(VencBaseConfig, eInputFormat) == 24, "VencBaseConfig.eInputFormat");
_Static_assert(offsetof(VencBaseConfig, memops) == 32, "VencBaseConfig.memops");

_Static_assert(sizeof(VencAllocateBufferParam) == 12, "VencAllocateBufferParam size mismatch");

_Static_assert(sizeof(VencInputBuffer) == 376, "VencInputBuffer size mismatch");
_Static_assert(offsetof(VencInputBuffer, nID) == 0, "VencInputBuffer.nID");
_Static_assert(offsetof(VencInputBuffer, nPts) == 8, "VencInputBuffer.nPts");
_Static_assert(offsetof(VencInputBuffer, nFlag) == 16, "VencInputBuffer.nFlag");
_Static_assert(offsetof(VencInputBuffer, pAddrPhyY) == 24, "VencInputBuffer.pAddrPhyY");
_Static_assert(offsetof(VencInputBuffer, pAddrPhyC) == 32, "VencInputBuffer.pAddrPhyC");
_Static_assert(offsetof(VencInputBuffer, pAddrVirY) == 40, "VencInputBuffer.pAddrVirY");
_Static_assert(offsetof(VencInputBuffer, pAddrVirC) == 48, "VencInputBuffer.pAddrVirC");
_Static_assert(offsetof(VencInputBuffer, nWidth) == 56, "VencInputBuffer.nWidth");
_Static_assert(offsetof(VencInputBuffer, nHeight) == 60, "VencInputBuffer.nHeight");
_Static_assert(offsetof(VencInputBuffer, nAlign) == 64, "VencInputBuffer.nAlign");
_Static_assert(offsetof(VencInputBuffer, bEnableCorp) == 68, "VencInputBuffer.bEnableCorp");
_Static_assert(offsetof(VencInputBuffer, bAllocMemSelf) == 356, "VencInputBuffer.bAllocMemSelf");
_Static_assert(offsetof(VencInputBuffer, nShareBufFd) == 360, "VencInputBuffer.nShareBufFd");

_Static_assert(sizeof(VencOutputBuffer) == 216, "VencOutputBuffer size mismatch");
_Static_assert(offsetof(VencOutputBuffer, nID) == 0, "VencOutputBuffer.nID");
_Static_assert(offsetof(VencOutputBuffer, nPts) == 8, "VencOutputBuffer.nPts");
_Static_assert(offsetof(VencOutputBuffer, nFlag) == 16, "VencOutputBuffer.nFlag");
_Static_assert(offsetof(VencOutputBuffer, nSize0) == 20, "VencOutputBuffer.nSize0");
_Static_assert(offsetof(VencOutputBuffer, nSize1) == 24, "VencOutputBuffer.nSize1");
_Static_assert(offsetof(VencOutputBuffer, pData0) == 32, "VencOutputBuffer.pData0");
_Static_assert(offsetof(VencOutputBuffer, pData1) == 40, "VencOutputBuffer.pData1");
_Static_assert(offsetof(VencOutputBuffer, frame_info) == 48, "VencOutputBuffer.frame_info");
_Static_assert(offsetof(VencOutputBuffer, nSize2) == 72, "VencOutputBuffer.nSize2");
_Static_assert(offsetof(VencOutputBuffer, pData2) == 80, "VencOutputBuffer.pData2");

_Static_assert(sizeof(VencHeaderData) == 16, "VencHeaderData size mismatch");
_Static_assert(offsetof(VencHeaderData, pBuffer) == 0, "VencHeaderData.pBuffer");
_Static_assert(offsetof(VencHeaderData, nLength) == 8, "VencHeaderData.nLength");

_Static_assert(sizeof(VencFixQP) == 12, "VencFixQP size mismatch");
_Static_assert(sizeof(VencGopParam) == 32, "VencGopParam size mismatch");
_Static_assert(offsetof(VencGopParam, bUseGopCtrlEn) == 0, "VencGopParam.bUseGopCtrlEn");
_Static_assert(offsetof(VencGopParam, eGopMode) == 4, "VencGopParam.eGopMode");
_Static_assert(sizeof(VencRcParam) == 320, "VencRcParam size mismatch");
_Static_assert(_Alignof(VencRcParam) == 8, "VencRcParam alignment mismatch");
_Static_assert(offsetof(VencRcParam, eRcMode) == 0, "VencRcParam.eRcMode");
_Static_assert(offsetof(VencRcParam, sFixQp) == 120, "VencRcParam.sFixQp");
_Static_assert(_Alignof(VencH264Param) == 8 && _Alignof(VencH265Param) == 8,
               "VencH264Param and VencH265Param alignment mismatch");

_Static_assert(sizeof(VencH264Param) == 408, "VencH264Param size mismatch");
_Static_assert(offsetof(VencH264Param, sProfileLevel) == 0, "VencH264Param.sProfileLevel");
_Static_assert(offsetof(VencH264Param, bEntropyCodingCABAC) == 8, "VencH264Param.bEntropyCodingCABAC");
_Static_assert(offsetof(VencH264Param, sQPRange) == 12, "VencH264Param.sQPRange");
_Static_assert(offsetof(VencH264Param, nFramerate) == 36, "VencH264Param.nFramerate");
_Static_assert(offsetof(VencH264Param, nSrcFramerate) == 40, "VencH264Param.nSrcFramerate");
_Static_assert(offsetof(VencH264Param, nBitrate) == 44, "VencH264Param.nBitrate");
_Static_assert(offsetof(VencH264Param, nMaxKeyInterval) == 48, "VencH264Param.nMaxKeyInterval");
_Static_assert(offsetof(VencH264Param, nCodingMode) == 52, "VencH264Param.nCodingMode");
_Static_assert(offsetof(VencH264Param, sGopParam) == 56, "VencH264Param.sGopParam");
_Static_assert(offsetof(VencH264Param, sRcParam) == 88, "VencH264Param.sRcParam");

_Static_assert(sizeof(VencH265Param) == 416, "VencH265Param size mismatch");
_Static_assert(offsetof(VencH265Param, idr_period) == 0, "VencH265Param.idr_period");
_Static_assert(offsetof(VencH265Param, sProfileLevel) == 4, "VencH265Param.sProfileLevel");
_Static_assert(offsetof(VencH265Param, sQPRange) == 12, "VencH265Param.sQPRange");
_Static_assert(offsetof(VencH265Param, nFramerate) == 36, "VencH265Param.nFramerate");
_Static_assert(offsetof(VencH265Param, nSrcFramerate) == 40, "VencH265Param.nSrcFramerate");
_Static_assert(offsetof(VencH265Param, nBitrate) == 44, "VencH265Param.nBitrate");
_Static_assert(offsetof(VencH265Param, nIntraPeriod) == 48, "VencH265Param.nIntraPeriod");
_Static_assert(offsetof(VencH265Param, nGopSize) == 52, "VencH265Param.nGopSize");
_Static_assert(offsetof(VencH265Param, nQPInit) == 56, "VencH265Param.nQPInit");
_Static_assert(offsetof(VencH265Param, sRcParam) == 64, "VencH265Param.sRcParam");
_Static_assert(offsetof(VencH265Param, sGopParam) == 384, "VencH265Param.sGopParam");
#endif

/* ========================================================================= */
/* Function pointer types resolved via dlsym(3)                              */
/* ========================================================================= */

typedef void (*fn_AddVDPlugin_t)(void);
typedef ScMemOpsS *(*fn_MemAdapterGetOpsS_t)(void);

typedef void *(*fn_CreateVideoDecoder_t)(void);
typedef int (*fn_InitializeVideoDecoder_t)(void *dec, VideoStreamInfo *info, VConfig *cfg);
typedef int (*fn_RequestVideoStreamBuffer_t)(void *dec, int req_size, char **buf, int *buf_size,
                                             char **ring_buf, int *ring_buf_size, int stream_idx);
typedef int (*fn_SubmitVideoStreamData_t)(void *dec, VideoStreamDataInfo *data_info, int stream_idx);
typedef int (*fn_DecodeVideoStream_t)(void *dec, int eos, int key_only, int drop_b, int64_t cur_us);
typedef VideoPicture *(*fn_RequestPicture_t)(void *dec, int stream_idx);
typedef int (*fn_ReturnPicture_t)(void *dec, VideoPicture *pic);
typedef int (*fn_VideoStreamDataSize_t)(void *dec, int stream_idx);
typedef int (*fn_ValidPictureNum_t)(void *dec, int stream_idx);
typedef void (*fn_DestroyVideoDecoder_t)(void *dec);

typedef void *(*fn_VideoEncCreate_t)(int codec_type);
typedef int (*fn_VideoEncSetParameter_t)(void *enc, int index_type, void *param_data);
typedef int (*fn_VideoEncGetParameter_t)(void *enc, int index_type, void *param_data);
typedef int (*fn_VideoEncInit_t)(void *enc, VencBaseConfig *cfg);
typedef int (*fn_AllocInputBuffer_t)(void *enc, VencAllocateBufferParam *param);
typedef int (*fn_GetOneAllocInputBuffer_t)(void *enc, VencInputBuffer *buf);
typedef int (*fn_FlushCacheAllocInputBuffer_t)(void *enc, VencInputBuffer *buf);
typedef int (*fn_AddOneInputBuffer_t)(void *enc, VencInputBuffer *buf);
typedef int (*fn_VideoEncodeOneFrame_t)(void *enc);
typedef int (*fn_AlreadyUsedInputBuffer_t)(void *enc, VencInputBuffer *buf);
typedef int (*fn_ReturnOneAllocInputBuffer_t)(void *enc, VencInputBuffer *buf);
typedef int (*fn_GetOneBitstreamFrame_t)(void *enc, VencOutputBuffer *buf);
typedef int (*fn_FreeOneBitStreamFrame_t)(void *enc, VencOutputBuffer *buf);
typedef int (*fn_ReleaseAllocInputBuffer_t)(void *enc);
typedef int (*fn_VideoEncUnInit_t)(void *enc);
typedef void (*fn_VideoEncDestroy_t)(void *enc);

#endif /* SUNXI_CEDAR_ABI_H */
