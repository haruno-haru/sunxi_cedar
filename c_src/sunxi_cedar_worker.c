/*
 * sunxi_cedar_worker.c - Process-isolated Allwinner CedarX video codec worker.
 *
 * Copyright (c) 2026 Haruno Haru
 * Licensed under the MIT License.
 *
 * Loads Allwinner CedarX shared libraries (libcdc_base.so, libVE.so,
 * libMemAdapter.so, libvdecoder.so, libvencoder.so) dynamically at runtime via
 * dlopen(3), keeping zero link-time vendor dependencies and isolating vendor
 * faults from the BEAM VM.
 *
 * Communicates with SunxiCedar.Worker over Erlang Port {:packet, 4} framing
 * and receives DMA-BUF file descriptors over an AF_UNIX SCM_RIGHTS socket.
 */

#if !defined(__linux__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/vfs.h>
#ifndef DMA_BUF_FS_MAGIC
#define DMA_BUF_FS_MAGIC 0x444d4142u
#endif
#if defined(__has_include)
#if __has_include(<linux/dma-buf.h>)
#include <linux/dma-buf.h>
#define WORKER_HAS_DMA_BUF_H 1
#endif
#endif
#ifndef WORKER_HAS_DMA_BUF_H
struct dma_buf_sync {
    uint64_t flags;
};
#define DMA_BUF_SYNC_READ  (1u << 0)
#define DMA_BUF_SYNC_START (0u << 2)
#define DMA_BUF_SYNC_END   (1u << 2)
#define DMA_BUF_BASE       'b'
#define DMA_BUF_IOCTL_SYNC _IOW(DMA_BUF_BASE, 0, struct dma_buf_sync)
#endif
#endif

#include "cedar_abi.h"

/* Protocol and resource limits */
#define CEDAR_PROTOCOL_VERSION       1u
#define CEDAR_MAX_FRAME_BYTES        (64u * 1024u * 1024u)
#define CEDAR_REQ_SHRINK_BYTES       (4u * 1024u * 1024u)
#define CEDAR_MAX_DECODERS           16u
#define CEDAR_MAX_ENCODERS           16u
#define CEDAR_MAX_DL_HANDLES         16u
#define CEDAR_MAX_DECODE_ITERS       64u
#define CEDAR_MAX_EOS_DECODE_ITERS   256u
#define CEDAR_MAX_FRAMES_PER_RESP    64u
#define CEDAR_MAX_DIM                8192u
#define CEDAR_MIN_ENC_DIM            16u
#define CEDAR_MAX_ENC_DIM            4096u
#define CEDAR_DEFAULT_VBV_SIZE       (4u * 1024u * 1024u)
#define CEDAR_FD_RECV_TIMEOUT_MS     10000ULL
#define CEDAR_FD_POLL_SLICE_MS       250
#define CEDAR_EOS_FLUSH_DEADLINE_MS  10000ULL
#define CEDAR_DMABUF_SYNC_MAX_EAGAIN 32
#define CEDAR_WIRE_FRAME_HDR_BYTES   22u

/* Request opcodes */
enum {
    OP_PING              = 0x01,
    OP_INFO              = 0x02,
    OP_DEC_OPEN          = 0x10,
    OP_DEC_PUSH          = 0x11,
    OP_DEC_FLUSH         = 0x12,
    OP_DEC_CLOSE         = 0x13,
    OP_ENC_OPEN          = 0x20,
    OP_ENC_ENCODE        = 0x21,
    OP_ENC_ENCODE_DMABUF = 0x22,
    OP_ENC_CLOSE         = 0x23,
    OP_SHUTDOWN          = 0xFF
};

/* Response error codes */
enum {
    RES_OK                    = 0,
    RES_ERR_LIBRARY_NOT_FOUND = 1,
    RES_ERR_SYMBOL_MISSING    = 2,
    RES_ERR_INIT_FAILED       = 3,
    RES_ERR_INVALID_REQUEST   = 4,
    RES_ERR_UNKNOWN_OP        = 5,
    RES_ERR_SLOT_NOT_FOUND    = 6,
    RES_ERR_SLOT_LIMIT        = 7,
    RES_ERR_DECODE_FAILED     = 8,
    RES_ERR_ENCODE_FAILED     = 9,
    RES_ERR_DMABUF_FAILED     = 10,
    RES_ERR_OUT_OF_MEMORY     = 11,
    RES_ERR_NOT_SUPPORTED     = 12,
    RES_ERR_INVALID_SIZE      = 13,
    RES_ERR_DMABUF_DESYNC     = 14
};

/* Error stage codes */
enum {
    STAGE_NONE            = 0,
    STAGE_DLOPEN          = 1,
    STAGE_MEMOPS          = 2,
    STAGE_DECODER_OPEN    = 3,
    STAGE_DECODER_PUSH    = 4,
    STAGE_DECODER_DECODE  = 5,
    STAGE_DECODER_PICTURE = 6,
    STAGE_ENCODER_OPEN    = 7,
    STAGE_ENCODER_CONFIG  = 8,
    STAGE_ENCODER_ENCODE  = 9,
    STAGE_DMABUF          = 10,
    STAGE_PROTOCOL        = 11
};

/* Wire codec / pixel format tags */
enum {
    WIRE_DEC_CODEC_H264  = 1,
    WIRE_DEC_CODEC_HEVC  = 2,
    WIRE_DEC_CODEC_MJPEG = 3,
    WIRE_DEC_CODEC_VP8   = 4,
    WIRE_DEC_CODEC_VP9   = 5
};

enum {
    WIRE_DEC_FMT_YUV420P = 1,
    WIRE_DEC_FMT_NV12    = 2
};

enum {
    WIRE_ENC_CODEC_H264 = 1,
    WIRE_ENC_CODEC_HEVC = 2,
    WIRE_ENC_CODEC_JPEG = 3
};

typedef struct {
    void *handles[CEDAR_MAX_DL_HANDLES];
    size_t handle_count;
    bool attempted;
    bool loaded;
    bool mem_opened;
    bool vd_plugin_added;
    bool decoder_ready;
    bool encoder_ready;
    char library_path[PATH_MAX];
    char last_error[256];

    ScMemOpsS *memops;

    fn_AddVDPlugin_t              AddVDPlugin;
    fn_MemAdapterGetOpsS_t        MemAdapterGetOpsS;
    fn_CreateVideoDecoder_t       CreateVideoDecoder;
    fn_InitializeVideoDecoder_t   InitializeVideoDecoder;
    fn_RequestVideoStreamBuffer_t RequestVideoStreamBuffer;
    fn_SubmitVideoStreamData_t    SubmitVideoStreamData;
    fn_DecodeVideoStream_t        DecodeVideoStream;
    fn_RequestPicture_t           RequestPicture;
    fn_ReturnPicture_t            ReturnPicture;
    fn_VideoStreamDataSize_t      VideoStreamDataSize;
    fn_ValidPictureNum_t          ValidPictureNum;
    fn_DestroyVideoDecoder_t      DestroyVideoDecoder;

    fn_VideoEncCreate_t             VideoEncCreate;
    fn_VideoEncSetParameter_t       VideoEncSetParameter;
    fn_VideoEncGetParameter_t       VideoEncGetParameter;
    fn_VideoEncInit_t               VideoEncInit;
    fn_AllocInputBuffer_t           AllocInputBuffer;
    fn_GetOneAllocInputBuffer_t     GetOneAllocInputBuffer;
    fn_FlushCacheAllocInputBuffer_t FlushCacheAllocInputBuffer;
    fn_AddOneInputBuffer_t          AddOneInputBuffer;
    fn_VideoEncodeOneFrame_t        VideoEncodeOneFrame;
    fn_AlreadyUsedInputBuffer_t     AlreadyUsedInputBuffer;
    fn_ReturnOneAllocInputBuffer_t  ReturnOneAllocInputBuffer;
    fn_GetOneBitstreamFrame_t       GetOneBitstreamFrame;
    fn_FreeOneBitStreamFrame_t      FreeOneBitStreamFrame;
    fn_ReleaseAllocInputBuffer_t    ReleaseAllocInputBuffer;
    fn_VideoEncUnInit_t             VideoEncUnInit;
    fn_VideoEncDestroy_t            VideoEncDestroy;
} cedar_runtime_t;

typedef struct {
    bool     in_use;
    uint32_t id;
    void    *handle;
    uint8_t  wire_codec;
    uint8_t  wire_output_fmt;
    bool     deinterleave_nv12;
    bool     has_pushed;
    bool     flush_delimiter_sent;
} decoder_slot_t;

typedef struct {
    bool     in_use;
    uint32_t id;
    void    *handle;
    uint8_t  wire_codec;
    uint8_t  input_fmt;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t height16;
    uint32_t frame_bytes;
} encoder_slot_t;

typedef struct {
    int  in_fd;
    int  out_fd;
    int  fd_sock;
    bool fd_sock_is_stream;
    char configured_lib_dir[PATH_MAX];
    char fd_socket_path[PATH_MAX];
    cedar_runtime_t rt;
    decoder_slot_t decoders[CEDAR_MAX_DECODERS];
    encoder_slot_t encoders[CEDAR_MAX_ENCODERS];
    uint32_t next_slot_id;
} worker_state_t;

typedef struct {
    uint8_t *data;
    size_t   len;
    size_t   cap;
    bool     oom;
} byte_buf_t;

static volatile sig_atomic_t g_terminate_requested = 0;

static void handle_terminate_signal(int sig) {
    (void)sig;
    g_terminate_requested = 1;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void sleep_ms(long ms) {
    if (ms <= 0 || g_terminate_requested) {
        return;
    }
    struct timespec req;
    req.tv_sec = ms / 1000L;
    req.tv_nsec = (ms % 1000L) * 1000000L;
    (void)nanosleep(&req, NULL);
}

/* ========================================================================= */
/* Endian & byte buffer helpers                                              */
/* ========================================================================= */

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           (uint32_t)p[3];
}

static int64_t read_be_i64(const uint8_t *p) {
    uint64_t u = ((uint64_t)p[0] << 56) |
                 ((uint64_t)p[1] << 48) |
                 ((uint64_t)p[2] << 40) |
                 ((uint64_t)p[3] << 32) |
                 ((uint64_t)p[4] << 24) |
                 ((uint64_t)p[5] << 16) |
                 ((uint64_t)p[6] << 8) |
                 (uint64_t)p[7];
    int64_t s;
    memcpy(&s, &u, sizeof(s));
    return s;
}

static void write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFFu);
    p[1] = (uint8_t)(v & 0xFFu);
}

static void write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFu);
    p[1] = (uint8_t)((v >> 16) & 0xFFu);
    p[2] = (uint8_t)((v >> 8) & 0xFFu);
    p[3] = (uint8_t)(v & 0xFFu);
}

static void write_be64(uint8_t *p, uint64_t v) {
    p[0] = (uint8_t)((v >> 56) & 0xFFu);
    p[1] = (uint8_t)((v >> 48) & 0xFFu);
    p[2] = (uint8_t)((v >> 40) & 0xFFu);
    p[3] = (uint8_t)((v >> 32) & 0xFFu);
    p[4] = (uint8_t)((v >> 24) & 0xFFu);
    p[5] = (uint8_t)((v >> 16) & 0xFFu);
    p[6] = (uint8_t)((v >> 8) & 0xFFu);
    p[7] = (uint8_t)(v & 0xFFu);
}

static void bb_init(byte_buf_t *b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
    b->oom = false;
}

static void bb_free(byte_buf_t *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static bool bb_reserve(byte_buf_t *b, size_t extra) {
    if (b->oom) {
        return false;
    }
    if (extra > SIZE_MAX - b->len) {
        b->oom = true;
        return false;
    }
    size_t needed = b->len + extra;
    if (needed > CEDAR_MAX_FRAME_BYTES) {
        b->oom = true;
        return false;
    }
    if (needed <= b->cap) {
        return true;
    }
    size_t new_cap = b->cap == 0 ? 512u : b->cap;
    while (new_cap < needed) {
        if (new_cap > CEDAR_MAX_FRAME_BYTES / 2u) {
            new_cap = needed;
            break;
        }
        new_cap *= 2u;
    }
    uint8_t *next = (uint8_t *)realloc(b->data, new_cap);
    if (!next) {
        b->oom = true;
        return false;
    }
    b->data = next;
    b->cap = new_cap;
    return true;
}

static uint8_t *bb_alloc_tail(byte_buf_t *b, size_t n) {
    if (!bb_reserve(b, n)) {
        return NULL;
    }
    uint8_t *dst = b->data + b->len;
    b->len += n;
    return dst;
}

static void bb_put_u8(byte_buf_t *b, uint8_t v) {
    if (bb_reserve(b, 1)) {
        b->data[b->len++] = v;
    }
}

static void bb_put_u16(byte_buf_t *b, uint16_t v) {
    if (bb_reserve(b, 2)) {
        write_be16(b->data + b->len, v);
        b->len += 2;
    }
}

static void bb_put_u32(byte_buf_t *b, uint32_t v) {
    if (bb_reserve(b, 4)) {
        write_be32(b->data + b->len, v);
        b->len += 4;
    }
}

static void bb_put_i32(byte_buf_t *b, int32_t v) {
    uint32_t u;
    memcpy(&u, &v, sizeof(u));
    bb_put_u32(b, u);
}

static void bb_put_i64(byte_buf_t *b, int64_t v) {
    uint64_t u;
    memcpy(&u, &v, sizeof(u));
    if (bb_reserve(b, 8)) {
        write_be64(b->data + b->len, u);
        b->len += 8;
    }
}

static void bb_put_bytes(byte_buf_t *b, const void *src, size_t n) {
    if (n == 0) {
        return;
    }
    if (bb_reserve(b, n)) {
        memcpy(b->data + b->len, src, n);
        b->len += n;
    }
}

static void bb_put_str16(byte_buf_t *b, const char *s) {
    if (!s) {
        bb_put_u16(b, 0);
        return;
    }
    size_t n = strlen(s);
    if (n > UINT16_MAX) {
        n = UINT16_MAX;
    }
    bb_put_u16(b, (uint16_t)n);
    bb_put_bytes(b, s, n);
}

/* ========================================================================= */
/* POSIX framing I/O                                                         */
/* ========================================================================= */

static int read_exact(int fd, uint8_t *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        if (g_terminate_requested) {
            return -1;
        }
        ssize_t n = read(fd, buf + got, len - got);
        if (n == 0) {
            return got == 0 ? 0 : -1;
        }
        if (n < 0) {
            if (errno == EINTR) {
                if (g_terminate_requested) {
                    return -1;
                }
                continue;
            }
            return -1;
        }
        got += (size_t)n;
    }
    return 1;
}

static bool write_exact(int fd, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, buf + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) {
                if (g_terminate_requested) {
                    return false;
                }
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        sent += (size_t)n;
    }
    return true;
}

static bool send_frame(int out_fd, const uint8_t *payload, size_t len) {
    if (len > CEDAR_MAX_FRAME_BYTES) {
        return false;
    }
    uint8_t hdr[4];
    write_be32(hdr, (uint32_t)len);
    if (!write_exact(out_fd, hdr, sizeof(hdr))) {
        return false;
    }
    return len == 0 ? true : write_exact(out_fd, payload, len);
}

static bool send_error(int out_fd, uint32_t req_id, uint8_t err_code,
                       uint8_t stage, int32_t native_code, const char *msg) {
    byte_buf_t b;
    bb_init(&b);
    bb_put_u8(&b, err_code);
    bb_put_u32(&b, req_id);
    bb_put_u8(&b, stage);
    bb_put_i32(&b, native_code);
    bb_put_str16(&b, msg ? msg : "");
    bool ok = !b.oom && send_frame(out_fd, b.data, b.len);
    bb_free(&b);
    return ok;
}

static bool send_response_buf(int out_fd, uint32_t req_id, const byte_buf_t *b) {
    if (b->oom || b->len > CEDAR_MAX_FRAME_BYTES) {
        return send_error(out_fd, req_id, RES_ERR_OUT_OF_MEMORY, STAGE_PROTOCOL, 0,
                          "Response frame exceeds limit or out of memory");
    }
    return send_frame(out_fd, b->data, b->len);
}

/* ========================================================================= */
/* AF_UNIX SCM_RIGHTS fd socket                                              */
/* ========================================================================= */

static int connect_fd_socket(const char *path, bool use_stream) {
    if (!path || path[0] == '\0') {
        return -1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        return -1;
    }
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);

    int sock = -1;
#ifdef __linux__
    int sock_type = use_stream ? SOCK_STREAM : SOCK_SEQPACKET;
    sock = socket(AF_UNIX, sock_type | SOCK_CLOEXEC, 0);
#else
    (void)use_stream;
    sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock >= 0) {
        (void)fcntl(sock, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
        int one = 1;
        (void)setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    }
#endif
    if (sock < 0) {
        return -1;
    }

    for (;;) {
        if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            return sock;
        }
        if (errno == EINTR && !g_terminate_requested) {
            continue;
        }
        close(sock);
        return -1;
    }
}

static int wait_fd_readable(int fd, uint64_t deadline_ms) {
    for (;;) {
        if (g_terminate_requested) {
            errno = EINTR;
            return -1;
        }
        uint64_t now = monotonic_ms();
        if (now >= deadline_ms) {
            errno = ETIMEDOUT;
            return 0;
        }
        uint64_t rem = deadline_ms - now;
        int slice = rem > (uint64_t)CEDAR_FD_POLL_SLICE_MS
                        ? CEDAR_FD_POLL_SLICE_MS
                        : (int)rem;
        if (slice <= 0) {
            slice = 1;
        }
        struct pollfd pfd;
        memset(&pfd, 0, sizeof(pfd));
        pfd.fd = fd;
        pfd.events = POLLIN;
        int prc = poll(&pfd, 1, slice);
        if (prc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (prc == 0) {
            continue;
        }
        if ((pfd.revents & POLLNVAL) != 0) {
            errno = EBADF;
            return -1;
        }
        return 1;
    }
}

static void collect_cmsg_fds(const struct msghdr *msg, int rx_fds[4],
                             size_t *received, bool *extra_fds) {
    if (msg->msg_controllen == 0 || msg->msg_control == NULL) {
        return;
    }
    const unsigned char *ctrl_base = (const unsigned char *)msg->msg_control;
    const unsigned char *ctrl_end = ctrl_base + (size_t)msg->msg_controllen;

    for (struct cmsghdr *cmsg = CMSG_FIRSTHDR((struct msghdr *)msg);
         cmsg != NULL;
         cmsg = CMSG_NXTHDR((struct msghdr *)msg, cmsg)) {
        if (cmsg->cmsg_len < CMSG_LEN(0)) {
            continue;
        }
        const unsigned char *cmsg_start = (const unsigned char *)cmsg;
        if (cmsg_start < ctrl_base || cmsg_start >= ctrl_end) {
            break;
        }
        size_t avail = (size_t)(ctrl_end - cmsg_start);
        size_t clamped_len = (size_t)cmsg->cmsg_len < avail
                                 ? (size_t)cmsg->cmsg_len
                                 : avail;
        if (clamped_len < (size_t)CMSG_LEN(0)) {
            continue;
        }
        if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
            size_t data_len = clamped_len - (size_t)CMSG_LEN(0);
            size_t n_fds = data_len / sizeof(int);
            const unsigned char *src = CMSG_DATA(cmsg);
            if (src >= ctrl_end) {
                continue;
            }
            size_t max_fds = (size_t)(ctrl_end - src) / sizeof(int);
            if (n_fds > max_fds) {
                n_fds = max_fds;
            }
            for (size_t i = 0; i < n_fds; i++) {
                int fd_val = -1;
                memcpy(&fd_val, src + i * sizeof(int), sizeof(int));
                if (fd_val >= 0) {
#ifndef MSG_CMSG_CLOEXEC
                    (void)fcntl(fd_val, F_SETFD, FD_CLOEXEC);
#endif
                    if (*received < 4u) {
                        rx_fds[(*received)++] = fd_val;
                    } else {
                        close(fd_val);
                        *extra_fds = true;
                    }
                }
            }
        }
    }
}

static bool recv_single_fd(int fd_sock, bool is_stream, uint32_t expected_req_id,
                           int *out_fd, char *err_msg, size_t err_msg_size) {
    *out_fd = -1;
    uint8_t id_buf[4] = {0, 0, 0, 0};
    int rx_fds[4] = {-1, -1, -1, -1};
    size_t received = 0;
    bool extra_fds = false;
    size_t got_bytes = 0;

    int recv_flags = 0;
#ifdef MSG_CMSG_CLOEXEC
    recv_flags |= MSG_CMSG_CLOEXEC;
#endif

    uint64_t deadline_ms = monotonic_ms() + CEDAR_FD_RECV_TIMEOUT_MS;

    while (got_bytes < sizeof(id_buf)) {
        int ready = wait_fd_readable(fd_sock, deadline_ms);
        if (ready <= 0) {
            for (size_t i = 0; i < received; i++) {
                close(rx_fds[i]);
            }
            snprintf(err_msg, err_msg_size, "SCM_RIGHTS wait failed: %s",
                     ready == 0 ? "timed out" : strerror(errno));
            return false;
        }

        struct iovec iov;
        memset(&iov, 0, sizeof(iov));
        iov.iov_base = id_buf + got_bytes;
        iov.iov_len = sizeof(id_buf) - got_bytes;

        union {
            char buf[CMSG_SPACE(4 * sizeof(int))];
            struct cmsghdr align;
        } cmsg_buf;
        memset(&cmsg_buf, 0, sizeof(cmsg_buf));

        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cmsg_buf.buf;
        msg.msg_controllen = sizeof(cmsg_buf.buf);

        ssize_t n;
        for (;;) {
            if (g_terminate_requested) {
                for (size_t i = 0; i < received; i++) {
                    close(rx_fds[i]);
                }
                snprintf(err_msg, err_msg_size, "Worker terminating during SCM_RIGHTS recv");
                return false;
            }
            n = recvmsg(fd_sock, &msg, recv_flags);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            break;
        }

        if (n > 0) {
            collect_cmsg_fds(&msg, rx_fds, &received, &extra_fds);
        }

        if (n <= 0) {
            for (size_t i = 0; i < received; i++) {
                close(rx_fds[i]);
            }
            snprintf(err_msg, err_msg_size, "SCM_RIGHTS recvmsg failed: %s",
                     n == 0 ? "socket closed" : strerror(errno));
            return false;
        }

        if ((msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) != 0) {
            for (size_t i = 0; i < received; i++) {
                close(rx_fds[i]);
            }
            snprintf(err_msg, err_msg_size,
                     "Truncated SCM_RIGHTS packet (flags=0x%x, bytes=%zd, fds=%zu)",
                     (unsigned int)msg.msg_flags, n, received);
            return false;
        }

        got_bytes += (size_t)n;
        if (!is_stream) {
            break;
        }
    }

    if (got_bytes != sizeof(id_buf) || received != 1u || extra_fds) {
        for (size_t i = 0; i < received; i++) {
            close(rx_fds[i]);
        }
        snprintf(err_msg, err_msg_size,
                 "Invalid SCM_RIGHTS framing (bytes=%zu, fds=%zu, extra=%d)",
                 got_bytes, received, extra_fds ? 1 : 0);
        return false;
    }

    uint32_t rx_req_id = read_be32(id_buf);
    if (rx_req_id != expected_req_id) {
        close(rx_fds[0]);
        snprintf(err_msg, err_msg_size,
                 "SCM_RIGHTS req_id mismatch: expected %u, got %u",
                 expected_req_id, rx_req_id);
        return false;
    }

    *out_fd = rx_fds[0];
    return true;
}

#ifdef __linux__
static bool try_dmabuf_sync(int fd, uint64_t flags, bool is_dmabuf, int *err_out) {
    struct dma_buf_sync sync;
    sync.flags = flags;
    int eagain_retries = 0;
    for (;;) {
        if (g_terminate_requested) {
            if (err_out) *err_out = EINTR;
            return false;
        }
        int rc = ioctl(fd, DMA_BUF_IOCTL_SYNC, &sync);
        if (rc == 0) {
            return true;
        }
        int e = errno;
        if (e == EINTR) {
            continue;
        }
        if (e == EAGAIN) {
            if (++eagain_retries > CEDAR_DMABUF_SYNC_MAX_EAGAIN) {
                if (err_out) *err_out = EAGAIN;
                return false;
            }
            sleep_ms(1);
            continue;
        }
        if (!is_dmabuf && e == ENOTTY) {
            return true;
        }
        if (err_out) *err_out = e;
        return false;
    }
}
#endif

/* ========================================================================= */
/* Dynamic CedarX library loading                                            */
/* ========================================================================= */

static const char *const k_cedar_libs[] = {
    "libcdc_base.so",
    "libVE.so",
    "libMemAdapter.so",
    "libfbm.so",
    "libsbm.so",
    "libvideoengine.so",
    "libvdecoder.so",
    "libvenc_base.so",
    "libvenc_codec.so",
    "libvencoder.so"
};

static void *resolve_sym_in_runtime(const cedar_runtime_t *rt, const char *name) {
    for (size_t i = 0; i < rt->handle_count; i++) {
        if (rt->handles[i]) {
            void *s = dlsym(rt->handles[i], name);
            if (s) {
                return s;
            }
        }
    }
    return NULL;
}

#define LOAD_CEDAR_SYM(rt_ptr, field, sym_name)                    \
    do {                                                           \
        void *s_ = resolve_sym_in_runtime((rt_ptr), (sym_name));   \
        memcpy(&((rt_ptr)->field), &s_, sizeof((rt_ptr)->field));  \
    } while (0)

static void close_dl_handles(cedar_runtime_t *rt) {
    for (size_t i = rt->handle_count; i > 0; i--) {
        if (rt->handles[i - 1]) {
            dlclose(rt->handles[i - 1]);
            rt->handles[i - 1] = NULL;
        }
    }
    rt->handle_count = 0;
    rt->loaded = false;
    rt->mem_opened = false;
    rt->vd_plugin_added = false;
    rt->decoder_ready = false;
    rt->encoder_ready = false;
    rt->memops = NULL;

    rt->AddVDPlugin = NULL;
    rt->MemAdapterGetOpsS = NULL;
    rt->CreateVideoDecoder = NULL;
    rt->InitializeVideoDecoder = NULL;
    rt->RequestVideoStreamBuffer = NULL;
    rt->SubmitVideoStreamData = NULL;
    rt->DecodeVideoStream = NULL;
    rt->RequestPicture = NULL;
    rt->ReturnPicture = NULL;
    rt->VideoStreamDataSize = NULL;
    rt->ValidPictureNum = NULL;
    rt->DestroyVideoDecoder = NULL;

    rt->VideoEncCreate = NULL;
    rt->VideoEncSetParameter = NULL;
    rt->VideoEncGetParameter = NULL;
    rt->VideoEncInit = NULL;
    rt->AllocInputBuffer = NULL;
    rt->GetOneAllocInputBuffer = NULL;
    rt->FlushCacheAllocInputBuffer = NULL;
    rt->AddOneInputBuffer = NULL;
    rt->VideoEncodeOneFrame = NULL;
    rt->AlreadyUsedInputBuffer = NULL;
    rt->ReturnOneAllocInputBuffer = NULL;
    rt->GetOneBitstreamFrame = NULL;
    rt->FreeOneBitStreamFrame = NULL;
    rt->ReleaseAllocInputBuffer = NULL;
    rt->VideoEncUnInit = NULL;
    rt->VideoEncDestroy = NULL;
}

static bool try_load_from_dir(cedar_runtime_t *rt, const char *dir,
                              char *first_err, size_t first_err_size) {
    size_t opened = 0;
    for (size_t i = 0; i < sizeof(k_cedar_libs) / sizeof(k_cedar_libs[0]); i++) {
        char path[PATH_MAX];
        int w = snprintf(path, sizeof(path), "%s/%s", dir, k_cedar_libs[i]);
        if (w <= 0 || (size_t)w >= sizeof(path)) {
            continue;
        }
        struct stat st;
        if (stat(path, &st) != 0) {
            continue;
        }
        (void)dlerror();
        void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            if (rt->handle_count < CEDAR_MAX_DL_HANDLES) {
                rt->handles[rt->handle_count++] = h;
                opened++;
            } else {
                dlclose(h);
            }
        } else {
            const char *e = dlerror();
            if (e && first_err[0] == '\0') {
                snprintf(first_err, first_err_size, "%s", e);
            }
        }
    }

    bool resolved_mem = resolve_sym_in_runtime(rt, "MemAdapterGetOpsS") != NULL;
    if (opened > 0 && (rt->library_path[0] == '\0' || resolved_mem)) {
        snprintf(rt->library_path, sizeof(rt->library_path), "%s", dir);
    }
    return resolved_mem;
}

static uint8_t ensure_cedar_loaded(worker_state_t *st) {
    cedar_runtime_t *rt = &st->rt;
    if (rt->loaded && rt->mem_opened) {
        return RES_OK;
    }

    if (!rt->loaded) {
        rt->attempted = true;
        rt->last_error[0] = '\0';
        rt->library_path[0] = '\0';
        char first_err[256] = {0};

        const char *cfg = st->configured_lib_dir[0] != '\0'
                              ? st->configured_lib_dir
                              : getenv("SUNXI_CEDAR_LIB_DIR");

        if (cfg && cfg[0] != '\0') {
            struct stat cfg_st;
            if (stat(cfg, &cfg_st) == 0 && S_ISDIR(cfg_st.st_mode)) {
                (void)try_load_from_dir(rt, cfg, first_err, sizeof(first_err));
            } else {
                (void)dlerror();
                void *h = dlopen(cfg, RTLD_NOW | RTLD_GLOBAL);
                if (h) {
                    if (rt->handle_count < CEDAR_MAX_DL_HANDLES) {
                        rt->handles[rt->handle_count++] = h;
                        snprintf(rt->library_path, sizeof(rt->library_path), "%s", cfg);
                    } else {
                        dlclose(h);
                    }
                } else {
                    const char *e = dlerror();
                    if (e) {
                        snprintf(first_err, sizeof(first_err), "%s", e);
                    }
                }
            }
        } else {
            static const char *const default_dirs[] = {
                "/usr/lib",
                "/usr/lib/aarch64-linux-gnu",
                "/usr/lib/arm-linux-gnueabihf",
                "/usr/local/lib"
            };
            bool resolved_mem = false;
            for (size_t i = 0; i < sizeof(default_dirs) / sizeof(default_dirs[0]); i++) {
                if (try_load_from_dir(rt, default_dirs[i], first_err, sizeof(first_err))) {
                    resolved_mem = true;
                    break;
                }
            }
            if (!resolved_mem) {
                for (size_t i = 0; i < sizeof(k_cedar_libs) / sizeof(k_cedar_libs[0]); i++) {
                    (void)dlerror();
                    void *h = dlopen(k_cedar_libs[i], RTLD_NOW | RTLD_GLOBAL);
                    if (h) {
                        if (rt->handle_count < CEDAR_MAX_DL_HANDLES) {
                            rt->handles[rt->handle_count++] = h;
                        } else {
                            dlclose(h);
                        }
                    } else {
                        const char *e = dlerror();
                        if (e && first_err[0] == '\0') {
                            snprintf(first_err, sizeof(first_err), "%s", e);
                        }
                    }
                }
                if (rt->handle_count > 0 &&
                    (rt->library_path[0] == '\0' ||
                     resolve_sym_in_runtime(rt, "MemAdapterGetOpsS") != NULL)) {
                    snprintf(rt->library_path, sizeof(rt->library_path), "system");
                }
            }
        }

        if (rt->handle_count == 0) {
            snprintf(rt->last_error, sizeof(rt->last_error), "%s",
                     first_err[0] != '\0' ? first_err : "CedarX shared libraries not found");
            return RES_ERR_LIBRARY_NOT_FOUND;
        }

        LOAD_CEDAR_SYM(rt, AddVDPlugin, "AddVDPlugin");
        LOAD_CEDAR_SYM(rt, MemAdapterGetOpsS, "MemAdapterGetOpsS");

        LOAD_CEDAR_SYM(rt, CreateVideoDecoder, "CreateVideoDecoder");
        LOAD_CEDAR_SYM(rt, InitializeVideoDecoder, "InitializeVideoDecoder");
        LOAD_CEDAR_SYM(rt, RequestVideoStreamBuffer, "RequestVideoStreamBuffer");
        LOAD_CEDAR_SYM(rt, SubmitVideoStreamData, "SubmitVideoStreamData");
        LOAD_CEDAR_SYM(rt, DecodeVideoStream, "DecodeVideoStream");
        LOAD_CEDAR_SYM(rt, RequestPicture, "RequestPicture");
        LOAD_CEDAR_SYM(rt, ReturnPicture, "ReturnPicture");
        LOAD_CEDAR_SYM(rt, VideoStreamDataSize, "VideoStreamDataSize");
        LOAD_CEDAR_SYM(rt, ValidPictureNum, "ValidPictureNum");
        LOAD_CEDAR_SYM(rt, DestroyVideoDecoder, "DestroyVideoDecoder");

        LOAD_CEDAR_SYM(rt, VideoEncCreate, "VideoEncCreate");
        LOAD_CEDAR_SYM(rt, VideoEncSetParameter, "VideoEncSetParameter");
        LOAD_CEDAR_SYM(rt, VideoEncGetParameter, "VideoEncGetParameter");
        LOAD_CEDAR_SYM(rt, VideoEncInit, "VideoEncInit");
        LOAD_CEDAR_SYM(rt, AllocInputBuffer, "AllocInputBuffer");
        LOAD_CEDAR_SYM(rt, GetOneAllocInputBuffer, "GetOneAllocInputBuffer");
        LOAD_CEDAR_SYM(rt, FlushCacheAllocInputBuffer, "FlushCacheAllocInputBuffer");
        LOAD_CEDAR_SYM(rt, AddOneInputBuffer, "AddOneInputBuffer");
        LOAD_CEDAR_SYM(rt, VideoEncodeOneFrame, "VideoEncodeOneFrame");
        LOAD_CEDAR_SYM(rt, AlreadyUsedInputBuffer, "AlreadyUsedInputBuffer");
        LOAD_CEDAR_SYM(rt, ReturnOneAllocInputBuffer, "ReturnOneAllocInputBuffer");
        LOAD_CEDAR_SYM(rt, GetOneBitstreamFrame, "GetOneBitstreamFrame");
        LOAD_CEDAR_SYM(rt, FreeOneBitStreamFrame, "FreeOneBitStreamFrame");
        LOAD_CEDAR_SYM(rt, ReleaseAllocInputBuffer, "ReleaseAllocInputBuffer");
        LOAD_CEDAR_SYM(rt, VideoEncUnInit, "VideoEncUnInit");
        LOAD_CEDAR_SYM(rt, VideoEncDestroy, "VideoEncDestroy");

        if (!rt->MemAdapterGetOpsS) {
            close_dl_handles(rt);
            snprintf(rt->last_error, sizeof(rt->last_error),
                     "MemAdapterGetOpsS symbol missing from CedarX libraries");
            return RES_ERR_SYMBOL_MISSING;
        }

        rt->decoder_ready =
            rt->CreateVideoDecoder && rt->InitializeVideoDecoder &&
            rt->RequestVideoStreamBuffer && rt->SubmitVideoStreamData &&
            rt->DecodeVideoStream && rt->RequestPicture &&
            rt->ReturnPicture && rt->DestroyVideoDecoder;

        rt->encoder_ready =
            rt->VideoEncCreate && rt->VideoEncSetParameter &&
            rt->VideoEncGetParameter && rt->VideoEncInit &&
            rt->AllocInputBuffer && rt->GetOneAllocInputBuffer &&
            rt->FlushCacheAllocInputBuffer && rt->AddOneInputBuffer &&
            rt->VideoEncodeOneFrame && rt->AlreadyUsedInputBuffer &&
            rt->ReturnOneAllocInputBuffer &&
            rt->GetOneBitstreamFrame && rt->FreeOneBitStreamFrame &&
            rt->ReleaseAllocInputBuffer && rt->VideoEncUnInit &&
            rt->VideoEncDestroy;

        if (!rt->decoder_ready && !rt->encoder_ready) {
            close_dl_handles(rt);
            snprintf(rt->last_error, sizeof(rt->last_error),
                     "Required CedarX decoder and encoder symbols missing");
            return RES_ERR_SYMBOL_MISSING;
        }

        rt->loaded = true;
    }

    if (!rt->mem_opened) {
        rt->memops = rt->MemAdapterGetOpsS();
        if (!rt->memops || !rt->memops->open || !rt->memops->close) {
            snprintf(rt->last_error, sizeof(rt->last_error),
                     "MemAdapterGetOpsS returned invalid ops table");
            return RES_ERR_INIT_FAILED;
        }
        if (rt->memops->open() != 0) {
            snprintf(rt->last_error, sizeof(rt->last_error), "memops->open() failed");
            return RES_ERR_INIT_FAILED;
        }
        rt->mem_opened = true;
    }

    if (rt->decoder_ready && rt->AddVDPlugin && !rt->vd_plugin_added) {
        rt->AddVDPlugin();
        rt->vd_plugin_added = true;
    }

    rt->last_error[0] = '\0';
    return RES_OK;
}

/* ========================================================================= */
/* Slot lifecycle & teardown                                                 */
/* ========================================================================= */

static uint32_t next_slot_id(worker_state_t *st) {
    st->next_slot_id++;
    if (st->next_slot_id == 0) {
        st->next_slot_id = 1;
    }
    return st->next_slot_id;
}

static void destroy_decoder_slot(cedar_runtime_t *rt, decoder_slot_t *slot) {
    if (!slot || !slot->in_use) {
        return;
    }
    if (slot->handle && rt->DestroyVideoDecoder) {
        rt->DestroyVideoDecoder(slot->handle);
    }
    memset(slot, 0, sizeof(*slot));
}

static void destroy_encoder_slot(cedar_runtime_t *rt, encoder_slot_t *slot) {
    if (!slot || !slot->in_use) {
        return;
    }
    if (slot->handle) {
        if (rt->ReleaseAllocInputBuffer) {
            (void)rt->ReleaseAllocInputBuffer(slot->handle);
        }
        if (rt->VideoEncUnInit) {
            (void)rt->VideoEncUnInit(slot->handle);
        }
        if (rt->VideoEncDestroy) {
            rt->VideoEncDestroy(slot->handle);
        }
    }
    memset(slot, 0, sizeof(*slot));
}

static void shutdown_runtime(worker_state_t *st) {
    for (size_t i = 0; i < CEDAR_MAX_DECODERS; i++) {
        if (st->decoders[i].in_use) {
            destroy_decoder_slot(&st->rt, &st->decoders[i]);
        }
    }
    for (size_t i = 0; i < CEDAR_MAX_ENCODERS; i++) {
        if (st->encoders[i].in_use) {
            destroy_encoder_slot(&st->rt, &st->encoders[i]);
        }
    }
    if (st->rt.mem_opened && st->rt.memops && st->rt.memops->close) {
        st->rt.memops->close();
        st->rt.mem_opened = false;
    }
    close_dl_handles(&st->rt);
    st->rt.loaded = false;
    st->rt.decoder_ready = false;
    st->rt.encoder_ready = false;
}

static decoder_slot_t *find_decoder(worker_state_t *st, uint32_t id) {
    for (size_t i = 0; i < CEDAR_MAX_DECODERS; i++) {
        if (st->decoders[i].in_use && st->decoders[i].id == id) {
            return &st->decoders[i];
        }
    }
    return NULL;
}

static decoder_slot_t *alloc_decoder_slot(worker_state_t *st) {
    for (size_t i = 0; i < CEDAR_MAX_DECODERS; i++) {
        if (!st->decoders[i].in_use) {
            return &st->decoders[i];
        }
    }
    return NULL;
}

static encoder_slot_t *find_encoder(worker_state_t *st, uint32_t id) {
    for (size_t i = 0; i < CEDAR_MAX_ENCODERS; i++) {
        if (st->encoders[i].in_use && st->encoders[i].id == id) {
            return &st->encoders[i];
        }
    }
    return NULL;
}

static encoder_slot_t *alloc_encoder_slot(worker_state_t *st) {
    for (size_t i = 0; i < CEDAR_MAX_ENCODERS; i++) {
        if (!st->encoders[i].in_use) {
            return &st->encoders[i];
        }
    }
    return NULL;
}

/* ========================================================================= */
/* Decoder helpers & RPC handlers                                            */
/* ========================================================================= */

static bool map_dec_codec(uint8_t wire_codec, int *cedar_codec) {
    switch (wire_codec) {
        case WIRE_DEC_CODEC_H264:  *cedar_codec = CEDAR_VDEC_CODEC_H264;  return true;
        case WIRE_DEC_CODEC_HEVC:  *cedar_codec = CEDAR_VDEC_CODEC_H265;  return true;
        case WIRE_DEC_CODEC_MJPEG: *cedar_codec = CEDAR_VDEC_CODEC_MJPEG; return true;
        case WIRE_DEC_CODEC_VP8:   *cedar_codec = CEDAR_VDEC_CODEC_VP8;   return true;
        case WIRE_DEC_CODEC_VP9:   *cedar_codec = CEDAR_VDEC_CODEC_VP9;   return true;
        default: return false;
    }
}

static bool codec_requires_nv12_for_planar(uint8_t wire_codec) {
    return wire_codec == WIRE_DEC_CODEC_HEVC ||
           wire_codec == WIRE_DEC_CODEC_VP8 ||
           wire_codec == WIRE_DEC_CODEC_VP9;
}

typedef enum {
    APPEND_PIC_OK = 0,
    APPEND_PIC_LIMIT = 1,
    APPEND_PIC_ERR = 2
} append_pic_rc_t;

static append_pic_rc_t append_decoded_picture(cedar_runtime_t *rt, decoder_slot_t *slot,
                                              VideoPicture *pic, byte_buf_t *out,
                                              uint32_t frame_count,
                                              size_t *out_frame_wire_bytes,
                                              char *err_msg, size_t err_msg_size) {
    if (pic->ePixelFormat != CEDAR_PIX_YUV_PLANER_420 &&
        pic->ePixelFormat != CEDAR_PIX_NV12 &&
        pic->ePixelFormat != CEDAR_PIX_NV21) {
        snprintf(err_msg, err_msg_size,
                 "Unsupported decoded picture pixel format (%d)", pic->ePixelFormat);
        return APPEND_PIC_ERR;
    }

    int raw_w = pic->nWidth;
    int raw_h = pic->nHeight;
    int stride = pic->nLineStride > 0 ? pic->nLineStride : raw_w;

    if (raw_w < 2 || raw_h < 2 || stride < raw_w || (stride & 1) != 0 ||
        (uint32_t)raw_w > CEDAR_MAX_DIM || (uint32_t)raw_h > CEDAR_MAX_DIM ||
        (uint32_t)stride > CEDAR_MAX_DIM * 2u) {
        snprintf(err_msg, err_msg_size,
                 "Invalid decoded picture geometry (%dx%d stride=%d)",
                 raw_w, raw_h, stride);
        return APPEND_PIC_ERR;
    }

    int crop_x = 0;
    int crop_y = 0;
    int vis_w = raw_w;
    int vis_h = raw_h;

    if (pic->nLeftOffset >= 0 && pic->nRightOffset > pic->nLeftOffset &&
        pic->nRightOffset <= raw_w) {
        crop_x = pic->nLeftOffset;
        vis_w = pic->nRightOffset - pic->nLeftOffset;
    }
    if (pic->nTopOffset >= 0 && pic->nBottomOffset > pic->nTopOffset &&
        pic->nBottomOffset <= raw_h) {
        crop_y = pic->nTopOffset;
        vis_h = pic->nBottomOffset - pic->nTopOffset;
    }

    /* Enforce even dimensions and even crop offsets for 4:2:0 subsampling */
    crop_x &= ~1;
    crop_y &= ~1;
    vis_w &= ~1;
    vis_h &= ~1;
    if (vis_w < 2 || vis_h < 2 || crop_x + vis_w > stride || crop_y + vis_h > raw_h) {
        snprintf(err_msg, err_msg_size,
                 "Invalid decoded picture crop (%d,%d %dx%d in %dx%d)",
                 crop_x, crop_y, vis_w, vis_h, stride, raw_h);
        return APPEND_PIC_ERR;
    }

    if (!pic->pData0 || !pic->pData1) {
        snprintf(err_msg, err_msg_size, "Decoded picture missing plane pointers");
        return APPEND_PIC_ERR;
    }
    if (pic->ePixelFormat == CEDAR_PIX_YUV_PLANER_420 && !pic->pData2) {
        snprintf(err_msg, err_msg_size, "Planar YUV420 picture missing V plane");
        return APPEND_PIC_ERR;
    }

    size_t y_out_bytes = (size_t)vis_w * (size_t)vis_h;
    size_t cw = (size_t)(vis_w / 2);
    size_t ch = (size_t)(vis_h / 2);
    size_t total_out_bytes = y_out_bytes + (cw * ch * 2u);
    size_t frame_wire_bytes = (size_t)CEDAR_WIRE_FRAME_HDR_BYTES + total_out_bytes;

    if (frame_wire_bytes > CEDAR_MAX_FRAME_BYTES - out->len) {
        if (frame_count > 0) {
            return APPEND_PIC_LIMIT;
        }
        snprintf(err_msg, err_msg_size,
                 "Decoded frame (%zu bytes) exceeds maximum response size", frame_wire_bytes);
        return APPEND_PIC_ERR;
    }

    size_t y_plane_src_bytes = (size_t)stride * (size_t)raw_h;
    if (rt->memops && rt->memops->flush_cache) {
        rt->memops->flush_cache(pic->pData0, (int)y_plane_src_bytes);
        if (pic->ePixelFormat == CEDAR_PIX_YUV_PLANER_420) {
            size_t c_bytes = (size_t)(stride / 2) * (size_t)(raw_h / 2);
            rt->memops->flush_cache(pic->pData1, (int)c_bytes);
            rt->memops->flush_cache(pic->pData2, (int)c_bytes);
        } else {
            size_t uv_bytes = (size_t)stride * (size_t)(raw_h / 2);
            rt->memops->flush_cache(pic->pData1, (int)uv_bytes);
        }
    }

    if (!bb_reserve(out, frame_wire_bytes)) {
        snprintf(err_msg, err_msg_size, "Out of memory encoding decoded frame");
        return APPEND_PIC_ERR;
    }

    bb_put_u32(out, (uint32_t)vis_w);
    bb_put_u32(out, (uint32_t)vis_h);
    bb_put_u8(out, slot->wire_output_fmt);
    bb_put_u8(out, pic->bFrameErrorFlag != 0 ? 1u : 0u);
    bb_put_i64(out, pic->nPts);
    bb_put_u32(out, (uint32_t)total_out_bytes);

    uint8_t *dst = bb_alloc_tail(out, total_out_bytes);
    if (!dst) {
        snprintf(err_msg, err_msg_size, "Out of memory encoding decoded frame");
        return APPEND_PIC_ERR;
    }

    /* Copy Y plane row by row */
    const uint8_t *src_y = (const uint8_t *)pic->pData0;
    for (int y = 0; y < vis_h; y++) {
        memcpy(dst + (size_t)y * (size_t)vis_w,
               src_y + (size_t)(crop_y + y) * (size_t)stride + (size_t)crop_x,
               (size_t)vis_w);
    }

    uint8_t *dst_c = dst + y_out_bytes;
    int cx = crop_x / 2;
    int cy = crop_y / 2;

    if (slot->wire_output_fmt == WIRE_DEC_FMT_YUV420P) {
        uint8_t *dst_u = dst_c;
        uint8_t *dst_v = dst_c + cw * ch;

        if (pic->ePixelFormat == CEDAR_PIX_YUV_PLANER_420) {
            const uint8_t *src_u = (const uint8_t *)pic->pData1;
            const uint8_t *src_v = (const uint8_t *)pic->pData2;
            size_t c_stride = (size_t)(stride / 2);
            for (size_t y = 0; y < ch; y++) {
                memcpy(dst_u + y * cw,
                       src_u + ((size_t)cy + y) * c_stride + (size_t)cx,
                       cw);
                memcpy(dst_v + y * cw,
                       src_v + ((size_t)cy + y) * c_stride + (size_t)cx,
                       cw);
            }
        } else {
            /* Deinterleave NV12 (or NV21) UV plane row-by-row using nLineStride */
            bool is_nv21 = (pic->ePixelFormat == CEDAR_PIX_NV21);
            const uint8_t *src_uv = (const uint8_t *)pic->pData1;
            for (size_t y = 0; y < ch; y++) {
                const uint8_t *row = src_uv + ((size_t)cy + y) * (size_t)stride + (size_t)(cx * 2);
                uint8_t *u_row = dst_u + y * cw;
                uint8_t *v_row = dst_v + y * cw;
                if (is_nv21) {
                    for (size_t x = 0; x < cw; x++) {
                        v_row[x] = row[2u * x];
                        u_row[x] = row[2u * x + 1u];
                    }
                } else {
                    for (size_t x = 0; x < cw; x++) {
                        u_row[x] = row[2u * x];
                        v_row[x] = row[2u * x + 1u];
                    }
                }
            }
        }
    } else {
        /* Output NV12 */
        if (pic->ePixelFormat == CEDAR_PIX_YUV_PLANER_420) {
            const uint8_t *src_u = (const uint8_t *)pic->pData1;
            const uint8_t *src_v = (const uint8_t *)pic->pData2;
            size_t c_stride = (size_t)(stride / 2);
            for (size_t y = 0; y < ch; y++) {
                const uint8_t *u_row = src_u + ((size_t)cy + y) * c_stride + (size_t)cx;
                const uint8_t *v_row = src_v + ((size_t)cy + y) * c_stride + (size_t)cx;
                uint8_t *uv_row = dst_c + y * (size_t)vis_w;
                for (size_t x = 0; x < cw; x++) {
                    uv_row[2u * x] = u_row[x];
                    uv_row[2u * x + 1u] = v_row[x];
                }
            }
        } else if (pic->ePixelFormat == CEDAR_PIX_NV21) {
            const uint8_t *src_vu = (const uint8_t *)pic->pData1;
            for (size_t y = 0; y < ch; y++) {
                const uint8_t *vu_row = src_vu + ((size_t)cy + y) * (size_t)stride + (size_t)(cx * 2);
                uint8_t *uv_row = dst_c + y * (size_t)vis_w;
                for (size_t x = 0; x < cw; x++) {
                    uv_row[2u * x] = vu_row[2u * x + 1u];
                    uv_row[2u * x + 1u] = vu_row[2u * x];
                }
            }
        } else {
            const uint8_t *src_uv = (const uint8_t *)pic->pData1;
            for (size_t y = 0; y < ch; y++) {
                memcpy(dst_c + y * (size_t)vis_w,
                       src_uv + ((size_t)cy + y) * (size_t)stride + (size_t)(cx * 2),
                       (size_t)vis_w);
            }
        }
    }

    if (out_frame_wire_bytes) {
        *out_frame_wire_bytes = frame_wire_bytes;
    }
    return APPEND_PIC_OK;
}

static bool drain_decoder_pictures(cedar_runtime_t *rt, decoder_slot_t *slot,
                                   byte_buf_t *resp, uint32_t *frame_count,
                                   size_t *last_frame_wire_bytes, bool *hit_limit,
                                   char *err_msg, size_t err_msg_size) {
    while (*frame_count < CEDAR_MAX_FRAMES_PER_RESP) {
        /*
         * Predict projected size before calling RequestPicture so multi-frame
         * 4K drains stop cleanly while leaving remaining pictures queued for
         * the next push/flush call instead of discarding decoded frames.
         */
        if (*frame_count > 0 && *last_frame_wire_bytes > 0 &&
            *last_frame_wire_bytes > CEDAR_MAX_FRAME_BYTES - resp->len) {
            *hit_limit = true;
            return true;
        }

        VideoPicture *pic = rt->RequestPicture(slot->handle, 0);
        if (!pic) {
            return true;
        }

        size_t wire_bytes = 0;
        append_pic_rc_t arc = append_decoded_picture(
            rt, slot, pic, resp, *frame_count, &wire_bytes, err_msg, err_msg_size);
        (void)rt->ReturnPicture(slot->handle, pic);

        if (arc == APPEND_PIC_ERR) {
            return false;
        }
        if (arc == APPEND_PIC_LIMIT) {
            *hit_limit = true;
            return true;
        }

        *last_frame_wire_bytes = wire_bytes;
        (*frame_count)++;
    }

    *hit_limit = true;
    return true;
}

static bool run_decode_and_drain(worker_state_t *st, uint32_t req_id,
                                 decoder_slot_t *slot, int eos) {
    cedar_runtime_t *rt = &st->rt;
    byte_buf_t resp;
    bb_init(&resp);

    /* Pre-reserve the 9-byte response header and append frames directly */
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_u32(&resp, 0u);
    if (resp.oom) {
        bb_free(&resp);
        return send_error(st->out_fd, req_id, RES_ERR_OUT_OF_MEMORY,
                          STAGE_PROTOCOL, 0, "Out of memory allocating decode response");
    }

    uint32_t frame_count = 0;
    size_t last_frame_wire_bytes = 0;
    bool hit_limit = false;
    char err_msg[200] = {0};

    uint64_t deadline_ms = monotonic_ms() + CEDAR_EOS_FLUSH_DEADLINE_MS;
    uint32_t max_iters = eos ? CEDAR_MAX_EOS_DECODE_ITERS : CEDAR_MAX_DECODE_ITERS;
    uint32_t max_eos_idle = (rt->VideoStreamDataSize || rt->ValidPictureNum) ? 5u : 2u;
    uint32_t idle_ticks = 0;
    uint32_t no_fb_retries = 0;

    for (uint32_t iter = 0; iter < max_iters; iter++) {
        if (g_terminate_requested || monotonic_ms() >= deadline_ms) {
            break;
        }
        if (hit_limit || frame_count >= CEDAR_MAX_FRAMES_PER_RESP) {
            break;
        }

        uint32_t before_count = frame_count;
        int rc = rt->DecodeVideoStream(slot->handle, eos, 0, 0, 0);
        if (rc == CEDAR_VDEC_UNSUPPORTED || rc < 0) {
            bb_free(&resp);
            snprintf(err_msg, sizeof(err_msg), "DecodeVideoStream failed (rc=%d)", rc);
            return send_error(st->out_fd, req_id, RES_ERR_DECODE_FAILED,
                              STAGE_DECODER_DECODE, rc, err_msg);
        }

        if (!drain_decoder_pictures(rt, slot, &resp, &frame_count,
                                    &last_frame_wire_bytes, &hit_limit,
                                    err_msg, sizeof(err_msg))) {
            bb_free(&resp);
            return send_error(st->out_fd, req_id, RES_ERR_DECODE_FAILED,
                              STAGE_DECODER_PICTURE, 0, err_msg);
        }

        bool drained_any = (frame_count > before_count);
        if (hit_limit || frame_count >= CEDAR_MAX_FRAMES_PER_RESP) {
            break;
        }
        if (drained_any) {
            idle_ticks = 0;
            no_fb_retries = 0;
        }

        if (rc == CEDAR_VDEC_NO_FRAME_BUFFER) {
            if (!drained_any) {
                if (++no_fb_retries > 16u) {
                    break;
                }
                sleep_ms(1);
            }
            continue;
        }

        if (rc == CEDAR_VDEC_NO_BITSTREAM || (rc == CEDAR_VDEC_OK && eos)) {
            if (!eos) {
                break;
            }
            int stream_left = rt->VideoStreamDataSize ? rt->VideoStreamDataSize(slot->handle, 0) : 0;
            int valid_pics = rt->ValidPictureNum ? rt->ValidPictureNum(slot->handle, 0) : 0;
            if (drained_any || stream_left > 0 || valid_pics > 0) {
                idle_ticks = 0;
                if (!drained_any) {
                    sleep_ms(1);
                }
                continue;
            }
            idle_ticks++;
            if (idle_ticks >= max_eos_idle) {
                break;
            }
            sleep_ms(1);
            continue;
        }

        if (rc == CEDAR_VDEC_CONTINUE || rc == CEDAR_VDEC_RESOLUTION_CHANGE ||
            rc == CEDAR_VDEC_FRAME_DECODED || rc == CEDAR_VDEC_KEYFRAME_DECODED) {
            idle_ticks = 0;
            continue;
        }
        break;
    }

    if (!hit_limit && frame_count < CEDAR_MAX_FRAMES_PER_RESP) {
        if (!drain_decoder_pictures(rt, slot, &resp, &frame_count,
                                    &last_frame_wire_bytes, &hit_limit,
                                    err_msg, sizeof(err_msg))) {
            bb_free(&resp);
            return send_error(st->out_fd, req_id, RES_ERR_DECODE_FAILED,
                              STAGE_DECODER_PICTURE, 0, err_msg);
        }
    }

    write_be32(resp.data + 5, frame_count);
    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

static bool handle_dec_open(worker_state_t *st, uint32_t req_id,
                            const uint8_t *payload, size_t len) {
    if (len != 18) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_OPEN, 0, "Invalid dec_open payload length");
    }

    uint8_t ready = ensure_cedar_loaded(st);
    if (ready != RES_OK) {
        return send_error(st->out_fd, req_id, ready, STAGE_DLOPEN, 0, st->rt.last_error);
    }
    if (!st->rt.decoder_ready) {
        return send_error(st->out_fd, req_id, RES_ERR_SYMBOL_MISSING,
                          STAGE_DECODER_OPEN, 0, "CedarX decoder library not available");
    }

    uint8_t wire_codec = payload[0];
    uint8_t wire_fmt = payload[1];
    uint32_t width = read_be32(payload + 2);
    uint32_t height = read_be32(payload + 6);
    uint32_t vbv_size = read_be32(payload + 10);
    uint32_t smooth_frames = read_be32(payload + 14);

    int cedar_codec = 0;
    if (!map_dec_codec(wire_codec, &cedar_codec)) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_OPEN, 0, "Unsupported decoder codec");
    }
    if (wire_fmt != WIRE_DEC_FMT_YUV420P && wire_fmt != WIRE_DEC_FMT_NV12) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_OPEN, 0, "Unsupported decoder output format");
    }
    if (width > CEDAR_MAX_DIM || height > CEDAR_MAX_DIM) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_OPEN, 0, "Decoder dimensions out of range");
    }

    if (vbv_size == 0) {
        vbv_size = CEDAR_DEFAULT_VBV_SIZE;
    } else if (vbv_size < 65536u) {
        vbv_size = 65536u;
    } else if (vbv_size > 32u * 1024u * 1024u) {
        vbv_size = 32u * 1024u * 1024u;
    }
    if (smooth_frames > 16u) {
        smooth_frames = 16u;
    }

    decoder_slot_t *slot = alloc_decoder_slot(st);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_LIMIT,
                          STAGE_DECODER_OPEN, 0, "Maximum concurrent decoders reached");
    }

    void *dec = st->rt.CreateVideoDecoder();
    if (!dec) {
        return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                          STAGE_DECODER_OPEN, 0, "CreateVideoDecoder returned NULL");
    }

    bool deinterleave = (wire_fmt == WIRE_DEC_FMT_YUV420P) &&
                        codec_requires_nv12_for_planar(wire_codec);

    VideoStreamInfo sinfo;
    memset(&sinfo, 0, sizeof(sinfo));
    sinfo.eCodecFormat = cedar_codec;
    sinfo.nWidth = (int)width;
    sinfo.nHeight = (int)height;
    sinfo.bIsFramePackage =
        (wire_codec == WIRE_DEC_CODEC_H264 || wire_codec == WIRE_DEC_CODEC_HEVC) ? 0 : 1;

    VConfig vcfg;
    memset(&vcfg, 0, sizeof(vcfg));
    vcfg.eOutputPixelFormat =
        (wire_fmt == WIRE_DEC_FMT_NV12 || deinterleave)
            ? CEDAR_PIX_NV12
            : CEDAR_PIX_YUV_PLANER_420;
    vcfg.nVbvBufferSize = (int)vbv_size;
    vcfg.nAlignStride = 16;
    vcfg.nDecodeSmoothFrameBufferNum = (int)smooth_frames;
    vcfg.memops = st->rt.memops;

    int rc = st->rt.InitializeVideoDecoder(dec, &sinfo, &vcfg);
    if (rc != 0) {
        st->rt.DestroyVideoDecoder(dec);
        return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                          STAGE_DECODER_OPEN, rc, "InitializeVideoDecoder failed");
    }

    uint32_t new_id = next_slot_id(st);
    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_u32(&resp, new_id);
    if (resp.oom) {
        bb_free(&resp);
        st->rt.DestroyVideoDecoder(dec);
        return send_error(st->out_fd, req_id, RES_ERR_OUT_OF_MEMORY,
                          STAGE_DECODER_OPEN, 0, "Out of memory building dec_open response");
    }

    slot->in_use = true;
    slot->id = new_id;
    slot->handle = dec;
    slot->wire_codec = wire_codec;
    slot->wire_output_fmt = wire_fmt;
    slot->deinterleave_nv12 = deinterleave;
    slot->has_pushed = false;
    slot->flush_delimiter_sent = false;

    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

static bool submit_decoder_bytes(cedar_runtime_t *rt, void *handle,
                                 const uint8_t *data, uint32_t data_len, int64_t pts,
                                 int *out_rc, const char **out_err) {
    char *buf = NULL;
    char *ring_buf = NULL;
    int buf_size = 0;
    int ring_size = 0;

    int rc = rt->RequestVideoStreamBuffer(
        handle, (int)data_len, &buf, &buf_size, &ring_buf, &ring_size, 0);
    if (rc != 0) {
        *out_rc = rc;
        *out_err = "RequestVideoStreamBuffer failed";
        return false;
    }

    if (buf_size < 0 || ring_size < 0 ||
        (uint64_t)buf_size + (uint64_t)ring_size < (uint64_t)data_len) {
        *out_rc = 0;
        *out_err = "Insufficient stream ring buffer space";
        return false;
    }

    size_t first = data_len <= (uint32_t)buf_size ? (size_t)data_len : (size_t)buf_size;
    if (first > 0) {
        if (!buf) {
            *out_rc = 0;
            *out_err = "NULL stream buffer pointer";
            return false;
        }
        memcpy(buf, data, first);
    }
    if (first < data_len) {
        size_t second = (size_t)data_len - first;
        if (!ring_buf) {
            *out_rc = 0;
            *out_err = "NULL ring wraparound buffer pointer";
            return false;
        }
        memcpy(ring_buf, data + first, second);
    }

    VideoStreamDataInfo sdata;
    memset(&sdata, 0, sizeof(sdata));
    sdata.pData = (first > 0) ? buf : ring_buf;
    if (!sdata.pData) {
        *out_rc = 0;
        *out_err = "NULL stream data pointer";
        return false;
    }
    sdata.nLength = (int)data_len;
    sdata.nPts = pts;
    sdata.bIsFirstPart = 1;
    sdata.bIsLastPart = 1;
    sdata.nID = 0;
    sdata.nStreamIndex = 0;
    sdata.bValid = 1;

    rc = rt->SubmitVideoStreamData(handle, &sdata, 0);
    if (rc != 0) {
        *out_rc = rc;
        *out_err = "SubmitVideoStreamData failed";
        return false;
    }

    return true;
}

static bool handle_dec_push(worker_state_t *st, uint32_t req_id,
                            const uint8_t *payload, size_t len) {
    if (len < 20) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_PUSH, 0, "Truncated dec_push request");
    }

    uint32_t dec_id = read_be32(payload);
    int64_t pts = read_be_i64(payload + 4);
    uint32_t flags = read_be32(payload + 12);
    uint32_t data_len = read_be32(payload + 16);
    (void)flags;

    if ((size_t)data_len != len - 20 || data_len == 0 || data_len > 32u * 1024u * 1024u) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_PUSH, 0, "Invalid dec_push packet size");
    }

    decoder_slot_t *slot = find_decoder(st, dec_id);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_DECODER_PUSH, 0, "Decoder handle not found");
    }

    const uint8_t *data = payload + 20;
    int rc = 0;
    const char *err = NULL;
    if (!submit_decoder_bytes(&st->rt, slot->handle, data, data_len, pts, &rc, &err)) {
        return send_error(st->out_fd, req_id, RES_ERR_DECODE_FAILED,
                          STAGE_DECODER_PUSH, rc, err);
    }

    slot->has_pushed = true;
    slot->flush_delimiter_sent = false;
    return run_decode_and_drain(st, req_id, slot, 0);
}

static bool handle_dec_flush(worker_state_t *st, uint32_t req_id,
                             const uint8_t *payload, size_t len) {
    if (len != 4) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_DECODE, 0, "Invalid dec_flush payload");
    }
    uint32_t dec_id = read_be32(payload);
    decoder_slot_t *slot = find_decoder(st, dec_id);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_DECODER_DECODE, 0, "Decoder handle not found");
    }

    /*
     * Stream-mode CedarX Annex-B parsers (H.264/HEVC) hold the final VCL slice
     * open until another start-code-prefixed delimiter NAL arrives. Submit a
     * standard non-picture delimiter once on flush so undelimited streams
     * output their final frame reliably.
     */
    if (slot->has_pushed && !slot->flush_delimiter_sent) {
        static const uint8_t hevc_aud[] = {0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50};
        static const uint8_t h264_eos[] = {0x00, 0x00, 0x00, 0x01, 0x0A};
        int drc = 0;
        const char *derr = NULL;

        if (slot->wire_codec == WIRE_DEC_CODEC_HEVC) {
            (void)submit_decoder_bytes(&st->rt, slot->handle, hevc_aud,
                                       (uint32_t)sizeof(hevc_aud), -1, &drc, &derr);
        } else if (slot->wire_codec == WIRE_DEC_CODEC_H264) {
            (void)submit_decoder_bytes(&st->rt, slot->handle, h264_eos,
                                       (uint32_t)sizeof(h264_eos), -1, &drc, &derr);
        }
        slot->flush_delimiter_sent = true;
    }

    return run_decode_and_drain(st, req_id, slot, 1);
}

static bool handle_dec_close(worker_state_t *st, uint32_t req_id,
                             const uint8_t *payload, size_t len) {
    if (len != 4) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DECODER_OPEN, 0, "Invalid dec_close payload");
    }
    uint32_t dec_id = read_be32(payload);
    decoder_slot_t *slot = find_decoder(st, dec_id);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_DECODER_OPEN, 0, "Decoder handle not found");
    }
    destroy_decoder_slot(&st->rt, slot);

    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

/* ========================================================================= */
/* Encoder helpers & RPC handlers                                            */
/* ========================================================================= */

static bool handle_enc_open(worker_state_t *st, uint32_t req_id,
                            const uint8_t *payload, size_t len) {
    if (len != 46) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_OPEN, 0, "Invalid enc_open payload length");
    }

    uint8_t ready = ensure_cedar_loaded(st);
    if (ready != RES_OK) {
        return send_error(st->out_fd, req_id, ready, STAGE_DLOPEN, 0, st->rt.last_error);
    }
    if (!st->rt.encoder_ready) {
        return send_error(st->out_fd, req_id, RES_ERR_SYMBOL_MISSING,
                          STAGE_ENCODER_OPEN, 0, "CedarX encoder library not available");
    }

    uint8_t wire_codec = payload[0];
    uint8_t input_fmt = payload[1];
    uint32_t width = read_be32(payload + 2);
    uint32_t height = read_be32(payload + 6);
    uint32_t fps = read_be32(payload + 10);
    uint32_t bitrate = read_be32(payload + 14);
    uint32_t gop = read_be32(payload + 18);
    uint32_t quality = read_be32(payload + 22);
    uint32_t qp_min = read_be32(payload + 26);
    uint32_t qp_max = read_be32(payload + 30);
    uint32_t qp_init = read_be32(payload + 34);
    uint32_t profile = read_be32(payload + 38);
    uint32_t level = read_be32(payload + 42);

    int cedar_codec = -1;
    switch (wire_codec) {
        case WIRE_ENC_CODEC_H264: cedar_codec = CEDAR_VENC_CODEC_H264; break;
        case WIRE_ENC_CODEC_HEVC: cedar_codec = CEDAR_VENC_CODEC_H265; break;
        case WIRE_ENC_CODEC_JPEG: cedar_codec = CEDAR_VENC_CODEC_JPEG; break;
        default:
            return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                              STAGE_ENCODER_OPEN, 0, "Unsupported encoder codec");
    }

    if (input_fmt > CEDAR_VENC_PIX_YVU420P) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_OPEN, 0, "Unsupported encoder input pixel format");
    }

    if (width < CEDAR_MIN_ENC_DIM || width > CEDAR_MAX_ENC_DIM ||
        height < CEDAR_MIN_ENC_DIM || height > CEDAR_MAX_ENC_DIM ||
        (width & 1u) != 0 || (height & 1u) != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_OPEN, 0,
                          "Encoder width and height must be even and in 16..4096");
    }

    if (fps < 1u || fps > 240u ||
        bitrate < 10000u || bitrate > 200000000u ||
        gop < 1u || gop > 10000u ||
        quality < 1u || quality > 100u ||
        qp_min < 1u || qp_min > 51u ||
        qp_max < 1u || qp_max > 51u ||
        qp_init < 1u || qp_init > 51u ||
        qp_min > qp_init || qp_init > qp_max ||
        profile > 0xFFFFu || level > 0xFFFFu) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_OPEN, 0, "Encoder parameters out of range");
    }

    encoder_slot_t *slot = alloc_encoder_slot(st);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_LIMIT,
                          STAGE_ENCODER_OPEN, 0, "Maximum concurrent encoders reached");
    }

    void *enc = st->rt.VideoEncCreate(cedar_codec);
    if (!enc) {
        return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                          STAGE_ENCODER_OPEN, 0, "VideoEncCreate returned NULL");
    }

    int rc = 0;
    if (wire_codec == WIRE_ENC_CODEC_H264) {
        VencH264Param p;
        memset(&p, 0, sizeof(p));
        p.sProfileLevel.nProfile = (int)(profile ? profile : 100u); /* High */
        p.sProfileLevel.nLevel = (int)(level ? level : ((width > 1920u || height > 1088u) ? 51u : 41u));
        p.bEntropyCodingCABAC = (p.sProfileLevel.nProfile == 66) ? 0 : 1;
        p.sQPRange.nMinqp = (int)qp_min;
        p.sQPRange.nMaxqp = (int)qp_max;
        p.sQPRange.nMinPqp = p.sQPRange.nMinqp;
        p.sQPRange.nMaxPqp = p.sQPRange.nMaxqp;
        p.sQPRange.nQpInit = (int)qp_init;
        p.sQPRange.bEnMbQpLimit = 0;
        p.nFramerate = (int)fps;
        p.nSrcFramerate = p.nFramerate;
        p.nBitrate = (int)bitrate;
        p.nMaxKeyInterval = (int)gop;
        p.nCodingMode = 0;

        rc = st->rt.VideoEncSetParameter(enc, CEDAR_VENC_IDX_H264Param, &p);
        if (rc != 0) {
            st->rt.VideoEncDestroy(enc);
            return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                              STAGE_ENCODER_CONFIG, rc,
                              "VideoEncSetParameter(H264Param) failed");
        }
    } else if (wire_codec == WIRE_ENC_CODEC_HEVC) {
        VencH265Param p;
        memset(&p, 0, sizeof(p));
        p.idr_period = (int)gop;
        p.sProfileLevel.nProfile = (int)(profile ? profile : 1u); /* Main */
        p.sProfileLevel.nLevel = (int)(level ? level : ((width > 1920u || height > 1088u) ? 153u : 123u));
        p.sQPRange.nMinqp = (int)qp_min;
        p.sQPRange.nMaxqp = (int)qp_max;
        p.sQPRange.nMinPqp = p.sQPRange.nMinqp;
        p.sQPRange.nMaxPqp = p.sQPRange.nMaxqp;
        p.sQPRange.nQpInit = (int)qp_init;
        p.sQPRange.bEnMbQpLimit = 0;
        p.nFramerate = (int)fps;
        p.nSrcFramerate = p.nFramerate;
        p.nBitrate = (int)bitrate;
        p.nIntraPeriod = p.idr_period;
        p.nGopSize = 1;
        p.nQPInit = p.sQPRange.nQpInit;

        rc = st->rt.VideoEncSetParameter(enc, CEDAR_VENC_IDX_H265Param, &p);
        if (rc != 0) {
            st->rt.VideoEncDestroy(enc);
            return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                              STAGE_ENCODER_CONFIG, rc,
                              "VideoEncSetParameter(H265Param) failed");
        }
    } else {
        int q = (int)quality;
        int enc_mode = 0; /* JPEG */
        rc = st->rt.VideoEncSetParameter(enc, CEDAR_VENC_IDX_JpegQuality, &q);
        if (rc != 0) {
            st->rt.VideoEncDestroy(enc);
            return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                              STAGE_ENCODER_CONFIG, rc,
                              "VideoEncSetParameter(JpegQuality) failed");
        }
        (void)st->rt.VideoEncSetParameter(enc, CEDAR_VENC_IDX_JpegEncMode, &enc_mode);
    }

    int vbv = (int)CEDAR_DEFAULT_VBV_SIZE;
    (void)st->rt.VideoEncSetParameter(enc, CEDAR_VENC_IDX_SetVbvSize, &vbv);

    uint32_t stride = (width + 15u) & ~15u;
    uint32_t height16 = (height + 15u) & ~15u;
    uint32_t size_y = stride * height16;
    uint32_t size_c = size_y / 2u;

    VencBaseConfig bcfg;
    memset(&bcfg, 0, sizeof(bcfg));
    bcfg.nInputWidth = width;
    bcfg.nInputHeight = height;
    bcfg.nDstWidth = width;
    bcfg.nDstHeight = height;
    bcfg.nStride = stride;
    bcfg.eInputFormat = (int)input_fmt;
    bcfg.memops = st->rt.memops;

    rc = st->rt.VideoEncInit(enc, &bcfg);
    if (rc != 0) {
        st->rt.VideoEncDestroy(enc);
        return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                          STAGE_ENCODER_OPEN, rc, "VideoEncInit failed");
    }

    VencAllocateBufferParam abp;
    abp.nBufferNum = 2u;
    abp.nSizeY = size_y;
    abp.nSizeC = size_c;

    rc = st->rt.AllocInputBuffer(enc, &abp);
    if (rc != 0) {
        (void)st->rt.VideoEncUnInit(enc);
        st->rt.VideoEncDestroy(enc);
        return send_error(st->out_fd, req_id, RES_ERR_INIT_FAILED,
                          STAGE_ENCODER_OPEN, rc, "AllocInputBuffer failed");
    }

    VencHeaderData hdr;
    memset(&hdr, 0, sizeof(hdr));
    uint32_t hdr_len = 0u;
    if (wire_codec == WIRE_ENC_CODEC_H264) {
        if (st->rt.VideoEncGetParameter(enc, CEDAR_VENC_IDX_H264SPSPPS, &hdr) == 0 &&
            hdr.pBuffer && hdr.nLength <= 1024u * 1024u) {
            hdr_len = hdr.nLength;
        }
    } else if (wire_codec == WIRE_ENC_CODEC_HEVC) {
        if (st->rt.VideoEncGetParameter(enc, CEDAR_VENC_IDX_H265Header, &hdr) == 0 &&
            hdr.pBuffer && hdr.nLength <= 1024u * 1024u) {
            hdr_len = hdr.nLength;
        }
    }

    uint32_t new_id = next_slot_id(st);
    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_u32(&resp, new_id);
    bb_put_u32(&resp, hdr_len);
    if (hdr_len > 0) {
        bb_put_bytes(&resp, hdr.pBuffer, hdr_len);
    }
    if (resp.oom) {
        bb_free(&resp);
        (void)st->rt.ReleaseAllocInputBuffer(enc);
        (void)st->rt.VideoEncUnInit(enc);
        st->rt.VideoEncDestroy(enc);
        return send_error(st->out_fd, req_id, RES_ERR_OUT_OF_MEMORY,
                          STAGE_ENCODER_OPEN, 0, "Out of memory building enc_open response");
    }

    slot->in_use = true;
    slot->id = new_id;
    slot->handle = enc;
    slot->wire_codec = wire_codec;
    slot->input_fmt = input_fmt;
    slot->width = width;
    slot->height = height;
    slot->stride = stride;
    slot->height16 = height16;
    slot->frame_bytes = (width * height * 3u) / 2u;

    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

static void copy_frame_to_venc_buf(const encoder_slot_t *slot,
                                   const uint8_t *src,
                                   VencInputBuffer *in_buf) {
    uint32_t w = slot->width;
    uint32_t h = slot->height;
    uint32_t stride = slot->stride;
    uint32_t h16 = slot->height16;
    size_t size_y = (size_t)stride * (size_t)h16;
    size_t size_c = size_y / 2u;

    if (stride != w || h16 != h) {
        memset(in_buf->pAddrVirY, 0, size_y);
        memset(in_buf->pAddrVirC, 0x80, size_c);
    }

    for (uint32_t y = 0; y < h; y++) {
        memcpy(in_buf->pAddrVirY + (size_t)y * (size_t)stride,
               src + (size_t)y * (size_t)w,
               (size_t)w);
    }

    const uint8_t *src_c = src + (size_t)w * (size_t)h;
    uint32_t ch = h / 2u;

    if (slot->input_fmt == CEDAR_VENC_PIX_YUV420SP ||
        slot->input_fmt == CEDAR_VENC_PIX_YVU420SP) {
        for (uint32_t y = 0; y < ch; y++) {
            memcpy(in_buf->pAddrVirC + (size_t)y * (size_t)stride,
                   src_c + (size_t)y * (size_t)w,
                   (size_t)w);
        }
    } else {
        uint32_t cw = w / 2u;
        uint32_t c_stride = stride / 2u;
        size_t dst_plane_size = (size_t)c_stride * (size_t)(h16 / 2u);
        const uint8_t *src_p1 = src_c;
        const uint8_t *src_p2 = src_c + (size_t)cw * (size_t)ch;
        unsigned char *dst_p1 = in_buf->pAddrVirC;
        unsigned char *dst_p2 = in_buf->pAddrVirC + dst_plane_size;

        for (uint32_t y = 0; y < ch; y++) {
            memcpy(dst_p1 + (size_t)y * (size_t)c_stride,
                   src_p1 + (size_t)y * (size_t)cw,
                   (size_t)cw);
            memcpy(dst_p2 + (size_t)y * (size_t)c_stride,
                   src_p2 + (size_t)y * (size_t)cw,
                   (size_t)cw);
        }
    }
}

static bool encode_from_pixels(worker_state_t *st, uint32_t req_id,
                               encoder_slot_t *slot, int64_t pts,
                               uint32_t flags, const uint8_t *src_pixels) {
    cedar_runtime_t *rt = &st->rt;

    if ((flags & 1u) != 0 && slot->wire_codec != WIRE_ENC_CODEC_JPEG) {
        int fk = 1;
        (void)rt->VideoEncSetParameter(slot->handle, CEDAR_VENC_IDX_ForceKeyFrame, &fk);
    }

    VencInputBuffer in_buf;
    memset(&in_buf, 0, sizeof(in_buf));

    int rc = rt->GetOneAllocInputBuffer(slot->handle, &in_buf);
    if (rc != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, rc, "GetOneAllocInputBuffer failed");
    }
    if (!in_buf.pAddrVirY || !in_buf.pAddrVirC) {
        (void)rt->ReturnOneAllocInputBuffer(slot->handle, &in_buf);
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, 0, "GetOneAllocInputBuffer returned NULL planes");
    }

    copy_frame_to_venc_buf(slot, src_pixels, &in_buf);
    in_buf.nPts = pts;
    in_buf.nFlag = 0;
    in_buf.bEnableCorp = 0;

    rc = rt->FlushCacheAllocInputBuffer(slot->handle, &in_buf);
    if (rc != 0) {
        (void)rt->ReturnOneAllocInputBuffer(slot->handle, &in_buf);
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, rc, "FlushCacheAllocInputBuffer failed");
    }

    rc = rt->AddOneInputBuffer(slot->handle, &in_buf);
    if (rc != 0) {
        (void)rt->ReturnOneAllocInputBuffer(slot->handle, &in_buf);
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, rc, "AddOneInputBuffer failed");
    }

    int enc_rc = rt->VideoEncodeOneFrame(slot->handle);

    VencInputBuffer used_buf;
    memset(&used_buf, 0, sizeof(used_buf));
    if (rt->AlreadyUsedInputBuffer(slot->handle, &used_buf) == 0) {
        (void)rt->ReturnOneAllocInputBuffer(slot->handle, &used_buf);
    } else if (enc_rc != 0) {
        (void)rt->ReturnOneAllocInputBuffer(slot->handle, &in_buf);
    }

    if (enc_rc != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, enc_rc, "VideoEncodeOneFrame failed");
    }

    VencOutputBuffer out_buf;
    memset(&out_buf, 0, sizeof(out_buf));
    rc = rt->GetOneBitstreamFrame(slot->handle, &out_buf);
    if (rc != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_ENCODE_FAILED,
                          STAGE_ENCODER_ENCODE, rc, "GetOneBitstreamFrame failed");
    }

    uint64_t total_len = 0;
    if (out_buf.pData0 && out_buf.nSize0 > 0) total_len += out_buf.nSize0;
    if (out_buf.pData1 && out_buf.nSize1 > 0) total_len += out_buf.nSize1;
    if (out_buf.pData2 && out_buf.nSize2 > 0) total_len += out_buf.nSize2;

    if (total_len > CEDAR_MAX_FRAME_BYTES - 32u) {
        (void)rt->FreeOneBitStreamFrame(slot->handle, &out_buf);
        return send_error(st->out_fd, req_id, RES_ERR_OUT_OF_MEMORY,
                          STAGE_ENCODER_ENCODE, 0, "Encoded bitstream exceeds frame limit");
    }

    uint8_t is_key = ((out_buf.nFlag & CEDAR_VENC_FLAG_KEYFRAME) != 0 ||
                      slot->wire_codec == WIRE_ENC_CODEC_JPEG)
                         ? 1u
                         : 0u;

    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_i64(&resp, out_buf.nPts);
    bb_put_u8(&resp, is_key);
    bb_put_u32(&resp, (uint32_t)total_len);
    if (out_buf.pData0 && out_buf.nSize0 > 0) {
        bb_put_bytes(&resp, out_buf.pData0, out_buf.nSize0);
    }
    if (out_buf.pData1 && out_buf.nSize1 > 0) {
        bb_put_bytes(&resp, out_buf.pData1, out_buf.nSize1);
    }
    if (out_buf.pData2 && out_buf.nSize2 > 0) {
        bb_put_bytes(&resp, out_buf.pData2, out_buf.nSize2);
    }

    (void)rt->FreeOneBitStreamFrame(slot->handle, &out_buf);

    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

static bool handle_enc_encode(worker_state_t *st, uint32_t req_id,
                              const uint8_t *payload, size_t len) {
    if (len < 20) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_ENCODE, 0, "Truncated enc_encode request");
    }

    uint32_t enc_id = read_be32(payload);
    int64_t pts = read_be_i64(payload + 4);
    uint32_t flags = read_be32(payload + 12);
    uint32_t data_len = read_be32(payload + 16);

    if ((size_t)data_len != len - 20) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_ENCODE, 0, "Invalid enc_encode payload length");
    }

    encoder_slot_t *slot = find_encoder(st, enc_id);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_ENCODER_ENCODE, 0, "Encoder handle not found");
    }

    if (data_len != slot->frame_bytes) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "Input frame byte size mismatch: expected %u bytes, got %u",
                 slot->frame_bytes, data_len);
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_SIZE,
                          STAGE_ENCODER_ENCODE, 0, msg);
    }

    return encode_from_pixels(st, req_id, slot, pts, flags, payload + 20);
}

static bool handle_enc_encode_dmabuf(worker_state_t *st, uint32_t req_id,
                                     const uint8_t *payload, size_t len) {
    int rx_fd = -1;
    char err_msg[200] = {0};

    /*
     * Always drain SCM_RIGHTS first so the Unix socket stays strictly
     * synchronized with the port stream even if validation fails.
     */
    if (st->fd_sock < 0) {
        return send_error(st->out_fd, req_id, RES_ERR_NOT_SUPPORTED,
                          STAGE_DMABUF, 0, "DMA-BUF fd socket is not connected");
    }

    if (!recv_single_fd(st->fd_sock, st->fd_sock_is_stream, req_id, &rx_fd,
                        err_msg, sizeof(err_msg))) {
        return send_error(st->out_fd, req_id, RES_ERR_DMABUF_DESYNC,
                          STAGE_DMABUF, 0, err_msg);
    }

    if (len != 20) {
        close(rx_fd);
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_DMABUF, 0, "Invalid enc_encode_dmabuf payload length");
    }

    uint32_t enc_id = read_be32(payload);
    int64_t pts = read_be_i64(payload + 4);
    uint32_t flags = read_be32(payload + 12);
    uint32_t declared_size = read_be32(payload + 16);

    encoder_slot_t *slot = find_encoder(st, enc_id);
    if (!slot) {
        close(rx_fd);
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_DMABUF, 0, "Encoder handle not found");
    }

    if (declared_size < slot->frame_bytes) {
        close(rx_fd);
        snprintf(err_msg, sizeof(err_msg),
                 "Declared DMA-BUF size %u is smaller than required %u bytes",
                 declared_size, slot->frame_bytes);
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_SIZE,
                          STAGE_DMABUF, 0, err_msg);
    }

#ifdef __linux__
    const char *allow_env = getenv("SUNXI_CEDAR_ALLOW_REGULAR_FD");
    bool allow_regular = (allow_env != NULL && strcmp(allow_env, "1") == 0);
    struct statfs sfs;
    bool is_dmabuf = (fstatfs(rx_fd, &sfs) == 0 &&
                      (uint64_t)sfs.f_type == (uint64_t)DMA_BUF_FS_MAGIC);
    if (!is_dmabuf && !allow_regular) {
        close(rx_fd);
        return send_error(st->out_fd, req_id, RES_ERR_DMABUF_FAILED,
                          STAGE_DMABUF, 0, "Received file descriptor is not a Linux DMA-BUF");
    }
#endif

    uint64_t real_sz = 0;
    struct stat f_st;
    if (fstat(rx_fd, &f_st) != 0) {
        int e = errno;
        close(rx_fd);
        snprintf(err_msg, sizeof(err_msg), "fstat failed on received fd: %s", strerror(e));
        return send_error(st->out_fd, req_id, RES_ERR_DMABUF_FAILED,
                          STAGE_DMABUF, e, err_msg);
    }
    if (f_st.st_size > 0) {
        real_sz = (uint64_t)f_st.st_size;
    } else {
#ifdef __linux__
        if (!is_dmabuf) {
            close(rx_fd);
            return send_error(st->out_fd, req_id, RES_ERR_INVALID_SIZE,
                              STAGE_DMABUF, 0, "Received fd reports zero byte size");
        }
#endif
        off_t orig = lseek(rx_fd, 0, SEEK_CUR);
        off_t end = lseek(rx_fd, 0, SEEK_END);
        if (end <= 0) {
            int e = end < 0 ? errno : 0;
            close(rx_fd);
            snprintf(err_msg, sizeof(err_msg), "Failed to determine DMA-BUF size: %s",
                     e ? strerror(e) : "zero size");
            return send_error(st->out_fd, req_id,
                              e ? RES_ERR_DMABUF_FAILED : RES_ERR_INVALID_SIZE,
                              STAGE_DMABUF, e, err_msg);
        }
        if (orig >= 0) {
            (void)lseek(rx_fd, orig, SEEK_SET);
        } else {
            (void)lseek(rx_fd, 0, SEEK_SET);
        }
        real_sz = (uint64_t)end;
    }

    if (real_sz < (uint64_t)slot->frame_bytes ||
        (uint64_t)declared_size > real_sz) {
        close(rx_fd);
        snprintf(err_msg, sizeof(err_msg),
                 "DMA-BUF fd size %llu is insufficient for %u bytes",
                 (unsigned long long)real_sz, declared_size);
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_SIZE,
                          STAGE_DMABUF, 0, err_msg);
    }

#ifdef __linux__
    int sync_err = 0;
    if (!try_dmabuf_sync(rx_fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ, is_dmabuf, &sync_err)) {
        close(rx_fd);
        snprintf(err_msg, sizeof(err_msg), "DMA_BUF_IOCTL_SYNC start failed: %s",
                 strerror(sync_err));
        return send_error(st->out_fd, req_id, RES_ERR_DMABUF_FAILED,
                          STAGE_DMABUF, sync_err, err_msg);
    }
#endif

    void *mapped = mmap(NULL, (size_t)slot->frame_bytes, PROT_READ, MAP_SHARED, rx_fd, 0);
    if (mapped == MAP_FAILED) {
        int e = errno;
#ifdef __linux__
        (void)try_dmabuf_sync(rx_fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ, is_dmabuf, NULL);
#endif
        close(rx_fd);
        snprintf(err_msg, sizeof(err_msg), "mmap failed on received fd: %s", strerror(e));
        return send_error(st->out_fd, req_id, RES_ERR_DMABUF_FAILED,
                          STAGE_DMABUF, e, err_msg);
    }

    bool ok = encode_from_pixels(st, req_id, slot, pts, flags, (const uint8_t *)mapped);

    munmap(mapped, (size_t)slot->frame_bytes);
#ifdef __linux__
    (void)try_dmabuf_sync(rx_fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ, is_dmabuf, NULL);
#endif
    close(rx_fd);
    return ok;
}

static bool handle_enc_close(worker_state_t *st, uint32_t req_id,
                             const uint8_t *payload, size_t len) {
    if (len != 4) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_ENCODER_OPEN, 0, "Invalid enc_close payload");
    }
    uint32_t enc_id = read_be32(payload);
    encoder_slot_t *slot = find_encoder(st, enc_id);
    if (!slot) {
        return send_error(st->out_fd, req_id, RES_ERR_SLOT_NOT_FOUND,
                          STAGE_ENCODER_OPEN, 0, "Encoder handle not found");
    }
    destroy_encoder_slot(&st->rt, slot);

    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

/* ========================================================================= */
/* Ping & Info RPC handlers                                                  */
/* ========================================================================= */

static bool handle_ping(worker_state_t *st, uint32_t req_id, size_t payload_len) {
    if (payload_len != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_PROTOCOL, 0, "Unexpected payload in ping request");
    }
    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_u8(&resp, st->rt.loaded && st->rt.mem_opened ? 1u : 0u);
    bb_put_u32(&resp, CEDAR_PROTOCOL_VERSION);
    bb_put_u8(&resp, st->rt.decoder_ready && st->rt.mem_opened ? 1u : 0u);
    bb_put_u8(&resp, st->rt.encoder_ready && st->rt.mem_opened ? 1u : 0u);
    bb_put_u8(&resp, st->fd_sock >= 0 ? 1u : 0u);
    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

static bool handle_info(worker_state_t *st, uint32_t req_id, size_t payload_len) {
    if (payload_len != 0) {
        return send_error(st->out_fd, req_id, RES_ERR_INVALID_REQUEST,
                          STAGE_PROTOCOL, 0, "Unexpected payload in info request");
    }
    (void)ensure_cedar_loaded(st);

    byte_buf_t resp;
    bb_init(&resp);
    bb_put_u8(&resp, RES_OK);
    bb_put_u32(&resp, req_id);
    bb_put_u8(&resp, st->rt.loaded && st->rt.mem_opened ? 1u : 0u);
    bb_put_u8(&resp, st->rt.decoder_ready && st->rt.mem_opened ? 1u : 0u);
    bb_put_u8(&resp, st->rt.encoder_ready && st->rt.mem_opened ? 1u : 0u);
    bb_put_u8(&resp, st->fd_sock >= 0 ? 1u : 0u);
    bb_put_u32(&resp, CEDAR_PROTOCOL_VERSION);
    bb_put_str16(&resp, st->rt.loaded ? st->rt.library_path : "");
    bb_put_str16(&resp, st->rt.last_error);

    bool ok = send_response_buf(st->out_fd, req_id, &resp);
    bb_free(&resp);
    return ok;
}

/* ========================================================================= */
/* Entry point & main loop                                                   */
/* ========================================================================= */

int main(int argc, char **argv) {
    bool verbose = false;
    worker_state_t st;
    memset(&st, 0, sizeof(st));
    st.fd_sock = -1;

    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "--lib-dir") == 0 || strcmp(argv[i], "--library-path") == 0) &&
            i + 1 < argc) {
            int w = snprintf(st.configured_lib_dir, sizeof(st.configured_lib_dir), "%s", argv[++i]);
            if (w < 0 || (size_t)w >= sizeof(st.configured_lib_dir)) {
                return 2;
            }
        } else if (strcmp(argv[i], "--fd-socket") == 0 && i + 1 < argc) {
            int w = snprintf(st.fd_socket_path, sizeof(st.fd_socket_path), "%s", argv[++i]);
            if (w < 0 || (size_t)w >= sizeof(st.fd_socket_path)) {
                return 2;
            }
        } else if (strcmp(argv[i], "--fd-socket-type") == 0 && i + 1 < argc) {
            const char *t = argv[++i];
            st.fd_sock_is_stream = (strcmp(t, "stream") == 0);
        } else if (strcmp(argv[i], "--verbose") == 0) {
            verbose = true;
        }
    }

#ifndef __linux__
    st.fd_sock_is_stream = true;
#endif

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_terminate_signal;
    sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGTERM, &sa, NULL);
    (void)sigaction(SIGINT, &sa, NULL);

#ifdef __linux__
    (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
    if (getppid() == 1) {
        _exit(0);
    }
#endif

    /*
     * Duplicate the binary RPC channel off STDOUT_FILENO immediately so
     * printf() output from CedarX libraries never corrupts {:packet, 4} framing.
     */
    st.in_fd = STDIN_FILENO;
    st.out_fd = dup(STDOUT_FILENO);
    if (st.out_fd < 0) {
        return 1;
    }
    (void)fcntl(st.out_fd, F_SETFD, FD_CLOEXEC);

    bool stdout_redirected = false;
    if (verbose && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0) {
        stdout_redirected = true;
    }
    if (!stdout_redirected) {
        int devnull = open("/dev/null", O_WRONLY | O_CLOEXEC);
        if (devnull >= 0) {
            if (dup2(devnull, STDOUT_FILENO) >= 0) {
                stdout_redirected = true;
            }
            close(devnull);
        }
    }
    if (!stdout_redirected) {
        close(st.out_fd);
        return 1;
    }
    setvbuf(stdout, NULL, _IONBF, 0);

    if (st.fd_socket_path[0] != '\0') {
        st.fd_sock = connect_fd_socket(st.fd_socket_path, st.fd_sock_is_stream);
    }

    uint8_t *req_buf = NULL;
    size_t req_cap = 0;

    while (!g_terminate_requested) {
        uint8_t len_hdr[4];
        int r = read_exact(st.in_fd, len_hdr, sizeof(len_hdr));
        if (r <= 0) {
            break;
        }

        uint32_t frame_len = read_be32(len_hdr);
        if (frame_len < 5u || frame_len > CEDAR_MAX_FRAME_BYTES) {
            break;
        }

        if (frame_len > req_cap) {
            uint8_t *next = (uint8_t *)realloc(req_buf, frame_len);
            if (!next) {
                break;
            }
            req_buf = next;
            req_cap = frame_len;
        }

        r = read_exact(st.in_fd, req_buf, frame_len);
        if (r <= 0) {
            break;
        }

        uint8_t op = req_buf[0];
        uint32_t req_id = read_be32(req_buf + 1);
        const uint8_t *payload = req_buf + 5;
        size_t payload_len = (size_t)frame_len - 5u;

        bool cont = true;
        switch (op) {
            case OP_PING:
                cont = handle_ping(&st, req_id, payload_len);
                break;
            case OP_INFO:
                cont = handle_info(&st, req_id, payload_len);
                break;
            case OP_DEC_OPEN:
                cont = handle_dec_open(&st, req_id, payload, payload_len);
                break;
            case OP_DEC_PUSH:
                cont = handle_dec_push(&st, req_id, payload, payload_len);
                break;
            case OP_DEC_FLUSH:
                cont = handle_dec_flush(&st, req_id, payload, payload_len);
                break;
            case OP_DEC_CLOSE:
                cont = handle_dec_close(&st, req_id, payload, payload_len);
                break;
            case OP_ENC_OPEN:
                cont = handle_enc_open(&st, req_id, payload, payload_len);
                break;
            case OP_ENC_ENCODE:
                cont = handle_enc_encode(&st, req_id, payload, payload_len);
                break;
            case OP_ENC_ENCODE_DMABUF:
                cont = handle_enc_encode_dmabuf(&st, req_id, payload, payload_len);
                break;
            case OP_ENC_CLOSE:
                cont = handle_enc_close(&st, req_id, payload, payload_len);
                break;
            case OP_SHUTDOWN: {
                shutdown_runtime(&st);
                byte_buf_t b;
                bb_init(&b);
                bb_put_u8(&b, RES_OK);
                bb_put_u32(&b, req_id);
                if (!b.oom) {
                    (void)send_frame(st.out_fd, b.data, b.len);
                }
                bb_free(&b);
                cont = false;
                break;
            }
            default:
                cont = send_error(st.out_fd, req_id, RES_ERR_UNKNOWN_OP,
                                  STAGE_PROTOCOL, 0, "Unknown opcode");
                break;
        }

        if (req_cap > CEDAR_REQ_SHRINK_BYTES) {
            free(req_buf);
            req_buf = NULL;
            req_cap = 0;
        }

        if (!cont) {
            break;
        }
    }

    free(req_buf);
    shutdown_runtime(&st);
    if (st.fd_sock >= 0) {
        close(st.fd_sock);
    }
    close(st.out_fd);
    return 0;
}
