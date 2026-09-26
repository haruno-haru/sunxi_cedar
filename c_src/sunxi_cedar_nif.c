/*
 * sunxi_cedar_nif.c - Pure Linux Kernel UAPI NIF for DMA-BUF Heap and Allwinner G2D.
 *
 * Copyright (c) 2026 Haruno Haru
 * Licensed under the MIT License.
 *
 * Links only against libc (zero proprietary vendor libraries).
 * On non-Linux hosts (such as macOS), compiles as a stub NIF returning
 * {:error, :unsupported_platform} so pure-Elixir and worker test suites run everywhere.
 */

#if !defined(__linux__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif

#include <erl_nif.h>

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/ucred.h>
#include <sys/un.h>
#endif

#include "sunxi_g2d_uapi.h"

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_ERROR;
static ERL_NIF_TERM ATOM_TRUE;
static ERL_NIF_TERM ATOM_FALSE;
static ERL_NIF_TERM ATOM_CLOSED;
static ERL_NIF_TERM ATOM_UNSUPPORTED_PLATFORM;
static ERL_NIF_TERM ATOM_DMABUF;
static ERL_NIF_TERM ATOM_FD;

static ERL_NIF_TERM errno_to_atom(ErlNifEnv *env, int err) {
    switch (err) {
        case EACCES:     return enif_make_atom(env, "eacces");
        case EAGAIN:     return enif_make_atom(env, "eagain");
        case EBADF:      return enif_make_atom(env, "ebadf");
        case EBUSY:      return enif_make_atom(env, "ebusy");
        case EFAULT:     return enif_make_atom(env, "efault");
        case EINTR:      return enif_make_atom(env, "eintr");
        case EINVAL:     return enif_make_atom(env, "einval");
        case EIO:        return enif_make_atom(env, "eio");
        case ENODEV:     return enif_make_atom(env, "enodev");
        case ENOENT:     return enif_make_atom(env, "enoent");
        case ENOMEM:     return enif_make_atom(env, "enomem");
        case ENOSPC:     return enif_make_atom(env, "enospc");
        case ENOTTY:     return enif_make_atom(env, "enotty");
        case EOPNOTSUPP: return enif_make_atom(env, "eopnotsupp");
        case EPERM:      return enif_make_atom(env, "eperm");
        case ERANGE:     return enif_make_atom(env, "erange");
        case ETIMEDOUT:  return enif_make_atom(env, "etimedout");
        default:
            return enif_make_tuple2(env, enif_make_atom(env, "errno"), enif_make_int(env, err));
    }
}

static ERL_NIF_TERM make_error_errno(ErlNifEnv *env, int err) {
    return enif_make_tuple2(env, ATOM_ERROR, errno_to_atom(env, err));
}

static ERL_NIF_TERM make_error_atom(ErlNifEnv *env, const char *name) {
    return enif_make_tuple2(env, ATOM_ERROR, enif_make_atom(env, name));
}

static ERL_NIF_TERM nif_close_raw_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    int fd = -1;
    if (argc != 1 || !enif_get_int(env, argv[0], &fd)) {
        return enif_make_badarg(env);
    }
    if (fd <= 2) {
        return make_error_atom(env, "invalid_fd");
    }
    if (close(fd) != 0) {
        return make_error_errno(env, errno);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_unix_peer_cred(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    int fd = -1;
    if (argc != 1 || !enif_get_int(env, argv[0], &fd)) {
        return enif_make_badarg(env);
    }
    if (fd < 0) {
        return make_error_atom(env, "invalid_fd");
    }
#ifdef __linux__
    struct ucred cred;
    socklen_t len = sizeof(cred);
    memset(&cred, 0, sizeof(cred));
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) != 0) {
        return make_error_errno(env, errno);
    }
    ERL_NIF_TERM tup = enif_make_tuple2(
        env,
        enif_make_int(env, (int)cred.pid),
        enif_make_uint(env, (unsigned int)cred.uid)
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
#elif defined(__APPLE__)
    pid_t peer_pid = -1;
    socklen_t pid_len = sizeof(peer_pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &pid_len) != 0) {
        return make_error_errno(env, errno);
    }
    uid_t euid = 0;
    gid_t egid = 0;
    if (getpeereid(fd, &euid, &egid) != 0) {
        return make_error_errno(env, errno);
    }
    ERL_NIF_TERM tup = enif_make_tuple2(
        env,
        enif_make_int(env, (int)peer_pid),
        enif_make_uint(env, (unsigned int)euid)
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
#else
    return enif_make_tuple2(env, ATOM_ERROR, ATOM_UNSUPPORTED_PLATFORM);
#endif
}

static ERL_NIF_TERM nif_unix_euid(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    return enif_make_uint(env, (unsigned int)geteuid());
}

#ifdef __linux__

#include <limits.h>
#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <time.h>

#ifndef DMA_BUF_FS_MAGIC
#define DMA_BUF_FS_MAGIC 0x444d4142u
#endif

#if defined(__has_include)
#if __has_include(<linux/dma-heap.h>)
#include <linux/dma-heap.h>
#define SUNXI_CEDAR_HAS_LINUX_DMA_HEAP 1
#endif
#if __has_include(<linux/dma-buf.h>)
#include <linux/dma-buf.h>
#define SUNXI_CEDAR_HAS_LINUX_DMA_BUF 1
#endif
#endif

#ifndef SUNXI_CEDAR_HAS_LINUX_DMA_HEAP
struct dma_heap_allocation_data {
    uint64_t len;
    uint32_t fd;
    uint32_t fd_flags;
    uint64_t heap_flags;
};

#define DMA_HEAP_IOC_MAGIC   'H'
#define DMA_HEAP_IOCTL_ALLOC _IOWR(DMA_HEAP_IOC_MAGIC, 0x0, struct dma_heap_allocation_data)
#endif

#ifndef SUNXI_CEDAR_HAS_LINUX_DMA_BUF
struct dma_buf_sync {
    uint64_t flags;
};

#define DMA_BUF_SYNC_READ  (1u << 0)
#define DMA_BUF_SYNC_WRITE (2u << 0)
#define DMA_BUF_SYNC_RW    (DMA_BUF_SYNC_READ | DMA_BUF_SYNC_WRITE)
#define DMA_BUF_SYNC_START (0u << 2)
#define DMA_BUF_SYNC_END   (1u << 2)
#define DMA_BUF_BASE       'b'
#define DMA_BUF_IOCTL_SYNC _IOW(DMA_BUF_BASE, 0, struct dma_buf_sync)
#endif

#define SUNXI_CEDAR_MAX_ALLOC_BYTES   (256ULL * 1024ULL * 1024ULL)
#define SUNXI_CEDAR_G2D_MIN_DIM       2u
#define SUNXI_CEDAR_G2D_MAX_DIM       8192u
#define SUNXI_CEDAR_SYNC_MAX_EAGAIN   32
#define SUNXI_G2D_ROT_90_H            ((uint32_t)(G2D_ROT_90 | G2D_ROT_H))
#define SUNXI_G2D_ROT_90_V            ((uint32_t)(G2D_ROT_90 | G2D_ROT_V))

typedef struct {
    pthread_mutex_t lock;
    int             lock_inited;
    int             fd;
    int             closed;
    int             active_ops;
} sunxi_dma_heap_t;

typedef struct {
    pthread_mutex_t  lock;
    int              lock_inited;
    pthread_rwlock_t io_lock;
    int              io_lock_inited;
    int              fd;
    uint64_t         size;
    void            *map;
    int              closed;
    int              active_ops;
} sunxi_dmabuf_t;

typedef struct {
    pthread_mutex_t lock;
    int             lock_inited;
    int             fd;
    int             closed;
    int             active_ops;
} sunxi_g2d_t;

static ErlNifResourceType *DMA_HEAP_RES_TYPE = NULL;
static ErlNifResourceType *DMABUF_RES_TYPE   = NULL;
static ErlNifResourceType *G2D_RES_TYPE      = NULL;

/* ========================================================================= */
/* Error and ioctl helpers                                                   */
/* ========================================================================= */

static int retry_ioctl(int fd, unsigned long req, void *arg) {
    int ret;
    do {
        ret = ioctl(fd, req, arg);
    } while (ret == -1 && errno == EINTR);
    return ret;
}

static int dmabuf_sync(int fd, uint64_t flags) {
    struct dma_buf_sync sync;
    sync.flags = flags;
    int eagain_retries = 0;
    for (;;) {
        int ret = ioctl(fd, DMA_BUF_IOCTL_SYNC, &sync);
        if (ret == 0) {
            return 0;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN) {
            if (++eagain_retries > SUNXI_CEDAR_SYNC_MAX_EAGAIN) {
                errno = EAGAIN;
                return -1;
            }
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L };
            (void)nanosleep(&ts, NULL);
            continue;
        }
        return -1;
    }
}

static int get_path_arg(ErlNifEnv *env, ERL_NIF_TERM term, char *out, size_t out_size) {
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, term, &bin)) {
        return 0;
    }
    if (bin.size == 0 || bin.size >= out_size) {
        return 0;
    }
    if (memchr(bin.data, '\0', bin.size) != NULL) {
        return 0;
    }
    memcpy(out, bin.data, bin.size);
    out[bin.size] = '\0';
    return 1;
}

static int validate_device_path(const char *path, const char *prefix, int require_suffix) {
    size_t plen = strlen(prefix);
    if (strncmp(path, prefix, plen) != 0) {
        return 0;
    }
    const char *suffix = path + plen;
    if (require_suffix && suffix[0] == '\0') {
        return 0;
    }
    if (strchr(suffix, '/') != NULL) {
        return 0;
    }
    if (strcmp(suffix, ".") == 0 || strcmp(suffix, "..") == 0 || strstr(suffix, "..") != NULL) {
        return 0;
    }
    return 1;
}

static int open_char_device(const char *path, int *fd_out, int *err_out, int *not_chr_out) {
    *fd_out = -1;
    *err_out = 0;
    *not_chr_out = 0;

    int fd = -1;
    do {
        fd = open(path, O_RDWR | O_CLOEXEC | O_NOCTTY | O_NONBLOCK | O_NOFOLLOW);
    } while (fd < 0 && errno == EINTR);

    if (fd < 0) {
        *err_out = errno;
        return 0;
    }

    struct stat st;
    if (fstat(fd, &st) != 0) {
        *err_out = errno;
        close(fd);
        return 0;
    }
    if (!S_ISCHR(st.st_mode)) {
        close(fd);
        *not_chr_out = 1;
        return 0;
    }

    int fl = fcntl(fd, F_GETFL);
    if (fl >= 0 && (fl & O_NONBLOCK) != 0) {
        (void)fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
    }

    *fd_out = fd;
    return 1;
}

/* ========================================================================= */
/* Resource refcounting & destructors                                        */
/* ========================================================================= */

static int acquire_heap(sunxi_dma_heap_t *h, int *fd_out) {
    pthread_mutex_lock(&h->lock);
    if (h->closed || h->fd < 0) {
        pthread_mutex_unlock(&h->lock);
        return 0;
    }
    h->active_ops++;
    *fd_out = h->fd;
    pthread_mutex_unlock(&h->lock);
    return 1;
}

static void release_heap(sunxi_dma_heap_t *h) {
    int fd_to_close = -1;
    pthread_mutex_lock(&h->lock);
    if (h->active_ops > 0) {
        h->active_ops--;
    }
    if (h->closed && h->active_ops == 0 && h->fd >= 0) {
        fd_to_close = h->fd;
        h->fd = -1;
    }
    pthread_mutex_unlock(&h->lock);
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void heap_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    sunxi_dma_heap_t *h = (sunxi_dma_heap_t *)obj;
    if (h->lock_inited) {
        pthread_mutex_lock(&h->lock);
        int fd = h->fd;
        h->fd = -1;
        h->closed = 1;
        pthread_mutex_unlock(&h->lock);
        if (fd >= 0) {
            close(fd);
        }
        pthread_mutex_destroy(&h->lock);
        h->lock_inited = 0;
    }
}

static int acquire_dmabuf(sunxi_dmabuf_t *b, int *fd_out, void **map_out, uint64_t *size_out) {
    pthread_mutex_lock(&b->lock);
    if (b->closed || b->fd < 0 || b->map == NULL) {
        pthread_mutex_unlock(&b->lock);
        return 0;
    }
    b->active_ops++;
    if (fd_out)   *fd_out = b->fd;
    if (map_out)  *map_out = b->map;
    if (size_out) *size_out = b->size;
    pthread_mutex_unlock(&b->lock);
    return 1;
}

static void release_dmabuf(sunxi_dmabuf_t *b) {
    int fd_to_close = -1;
    void *map_to_unmap = NULL;
    uint64_t map_size = 0;

    pthread_mutex_lock(&b->lock);
    if (b->active_ops > 0) {
        b->active_ops--;
    }
    if (b->closed && b->active_ops == 0) {
        fd_to_close = b->fd;
        map_to_unmap = b->map;
        map_size = b->size;
        b->fd = -1;
        b->map = NULL;
    }
    pthread_mutex_unlock(&b->lock);

    if (map_to_unmap != NULL && map_size > 0) {
        munmap(map_to_unmap, (size_t)map_size);
    }
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void dmabuf_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    sunxi_dmabuf_t *b = (sunxi_dmabuf_t *)obj;
    if (b->lock_inited) {
        pthread_mutex_lock(&b->lock);
        int fd = b->fd;
        void *map = b->map;
        uint64_t sz = b->size;
        b->fd = -1;
        b->map = NULL;
        b->closed = 1;
        pthread_mutex_unlock(&b->lock);

        if (map != NULL && sz > 0) {
            munmap(map, (size_t)sz);
        }
        if (fd >= 0) {
            close(fd);
        }
        pthread_mutex_destroy(&b->lock);
        b->lock_inited = 0;
    }
    if (b->io_lock_inited) {
        pthread_rwlock_destroy(&b->io_lock);
        b->io_lock_inited = 0;
    }
}

static void lock_two_dmabufs(sunxi_dmabuf_t *src_buf, sunxi_dmabuf_t *dst_buf) {
    if (src_buf && dst_buf) {
        if (src_buf == dst_buf) {
            pthread_rwlock_wrlock(&dst_buf->io_lock);
        } else if ((uintptr_t)src_buf < (uintptr_t)dst_buf) {
            pthread_rwlock_rdlock(&src_buf->io_lock);
            pthread_rwlock_wrlock(&dst_buf->io_lock);
        } else {
            pthread_rwlock_wrlock(&dst_buf->io_lock);
            pthread_rwlock_rdlock(&src_buf->io_lock);
        }
    } else if (src_buf) {
        pthread_rwlock_rdlock(&src_buf->io_lock);
    } else if (dst_buf) {
        pthread_rwlock_wrlock(&dst_buf->io_lock);
    }
}

static void unlock_two_dmabufs(sunxi_dmabuf_t *src_buf, sunxi_dmabuf_t *dst_buf) {
    if (src_buf && dst_buf && src_buf == dst_buf) {
        pthread_rwlock_unlock(&dst_buf->io_lock);
        return;
    }
    if (dst_buf) {
        pthread_rwlock_unlock(&dst_buf->io_lock);
    }
    if (src_buf) {
        pthread_rwlock_unlock(&src_buf->io_lock);
    }
}

static int acquire_g2d(sunxi_g2d_t *g, int *fd_out) {
    pthread_mutex_lock(&g->lock);
    if (g->closed || g->fd < 0) {
        pthread_mutex_unlock(&g->lock);
        return 0;
    }
    g->active_ops++;
    *fd_out = g->fd;
    pthread_mutex_unlock(&g->lock);
    return 1;
}

static void release_g2d(sunxi_g2d_t *g) {
    int fd_to_close = -1;
    pthread_mutex_lock(&g->lock);
    if (g->active_ops > 0) {
        g->active_ops--;
    }
    if (g->closed && g->active_ops == 0 && g->fd >= 0) {
        fd_to_close = g->fd;
        g->fd = -1;
    }
    pthread_mutex_unlock(&g->lock);
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void g2d_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    sunxi_g2d_t *g = (sunxi_g2d_t *)obj;
    if (g->lock_inited) {
        pthread_mutex_lock(&g->lock);
        int fd = g->fd;
        g->fd = -1;
        g->closed = 1;
        pthread_mutex_unlock(&g->lock);
        if (fd >= 0) {
            close(fd);
        }
        pthread_mutex_destroy(&g->lock);
        g->lock_inited = 0;
    }
}

/* ========================================================================= */
/* DMA-BUF Heap NIFs                                                         */
/* ========================================================================= */

static ERL_NIF_TERM nif_platform_supported(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)env;
    (void)argc;
    (void)argv;
    return ATOM_TRUE;
}

static ERL_NIF_TERM nif_char_device_available(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) {
        return enif_make_badarg(env);
    }
    char path[PATH_MAX];
    if (!get_path_arg(env, argv[0], path, sizeof(path))) {
        return ATOM_FALSE;
    }
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISCHR(st.st_mode)) {
        return ATOM_FALSE;
    }
    if (faccessat(AT_FDCWD, path, R_OK | W_OK, AT_EACCESS) != 0) {
        return ATOM_FALSE;
    }
    return ATOM_TRUE;
}

static ERL_NIF_TERM nif_dma_heap_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) {
        return enif_make_badarg(env);
    }
    char path[PATH_MAX];
    if (!get_path_arg(env, argv[0], path, sizeof(path)) ||
        !validate_device_path(path, "/dev/dma_heap/", 1)) {
        return make_error_atom(env, "invalid_path");
    }

    int fd = -1, err = 0, not_chr = 0;
    if (!open_char_device(path, &fd, &err, &not_chr)) {
        if (not_chr) {
            return make_error_atom(env, "not_char_device");
        }
        return make_error_errno(env, err);
    }

    sunxi_dma_heap_t *h = enif_alloc_resource(DMA_HEAP_RES_TYPE, sizeof(sunxi_dma_heap_t));
    if (!h) {
        close(fd);
        return make_error_atom(env, "enomem");
    }
    memset(h, 0, sizeof(*h));
    h->fd = -1;
    if (pthread_mutex_init(&h->lock, NULL) != 0) {
        close(fd);
        enif_release_resource(h);
        return make_error_atom(env, "enomem");
    }
    h->lock_inited = 1;
    h->fd = fd;
    h->closed = 0;
    h->active_ops = 0;

    ERL_NIF_TERM term = enif_make_resource(env, h);
    enif_release_resource(h);
    return enif_make_tuple2(env, ATOM_OK, term);
}

static ERL_NIF_TERM nif_dma_heap_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dma_heap_t *h = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMA_HEAP_RES_TYPE, (void **)&h)) {
        return enif_make_badarg(env);
    }

    int fd_to_close = -1;
    pthread_mutex_lock(&h->lock);
    h->closed = 1;
    if (h->active_ops == 0 && h->fd >= 0) {
        fd_to_close = h->fd;
        h->fd = -1;
    }
    pthread_mutex_unlock(&h->lock);

    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_dma_heap_alloc(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dma_heap_t *h = NULL;
    ErlNifUInt64 req_size = 0;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DMA_HEAP_RES_TYPE, (void **)&h) ||
        !enif_get_uint64(env, argv[1], &req_size)) {
        return enif_make_badarg(env);
    }
    if (req_size == 0 || req_size > SUNXI_CEDAR_MAX_ALLOC_BYTES) {
        return make_error_atom(env, "invalid_size");
    }

    int heap_fd = -1;
    if (!acquire_heap(h, &heap_fd)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    struct dma_heap_allocation_data alloc;
    memset(&alloc, 0, sizeof(alloc));
    alloc.len = (uint64_t)req_size;
    alloc.fd_flags = (uint32_t)(O_RDWR | O_CLOEXEC);
    alloc.heap_flags = 0;

    int rc = retry_ioctl(heap_fd, DMA_HEAP_IOCTL_ALLOC, &alloc);
    int ioctl_err = errno;
    release_heap(h);

    if (rc != 0) {
        return make_error_errno(env, ioctl_err);
    }

    int buf_fd = (int)alloc.fd;
    if (buf_fd <= 2 || buf_fd == heap_fd) {
        return make_error_atom(env, "eio");
    }

    struct statfs sfs;
    if (fstatfs(buf_fd, &sfs) != 0 || (uint64_t)sfs.f_type != (uint64_t)DMA_BUF_FS_MAGIC) {
        return make_error_atom(env, "eio");
    }

    void *ptr = mmap(NULL, (size_t)req_size, PROT_READ | PROT_WRITE, MAP_SHARED, buf_fd, 0);
    if (ptr == MAP_FAILED) {
        int map_err = errno;
        close(buf_fd);
        return make_error_errno(env, map_err);
    }

    sunxi_dmabuf_t *b = enif_alloc_resource(DMABUF_RES_TYPE, sizeof(sunxi_dmabuf_t));
    if (!b) {
        munmap(ptr, (size_t)req_size);
        close(buf_fd);
        return make_error_atom(env, "enomem");
    }
    memset(b, 0, sizeof(*b));
    b->fd = -1;
    if (pthread_mutex_init(&b->lock, NULL) != 0) {
        munmap(ptr, (size_t)req_size);
        close(buf_fd);
        enif_release_resource(b);
        return make_error_atom(env, "enomem");
    }
    b->lock_inited = 1;
    if (pthread_rwlock_init(&b->io_lock, NULL) != 0) {
        munmap(ptr, (size_t)req_size);
        close(buf_fd);
        enif_release_resource(b);
        return make_error_atom(env, "enomem");
    }
    b->io_lock_inited = 1;
    b->fd = buf_fd;
    b->size = (uint64_t)req_size;
    b->map = ptr;
    b->closed = 0;
    b->active_ops = 0;

    ERL_NIF_TERM res_term = enif_make_resource(env, b);
    enif_release_resource(b);

    ERL_NIF_TERM tup = enif_make_tuple2(
        env,
        res_term,
        enif_make_uint64(env, req_size)
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
}

/* ========================================================================= */
/* DMA-BUF NIFs                                                              */
/* ========================================================================= */

static ERL_NIF_TERM nif_dmabuf_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b)) {
        return enif_make_badarg(env);
    }

    pthread_mutex_lock(&b->lock);
    int fd = b->closed ? -1 : b->fd;
    pthread_mutex_unlock(&b->lock);

    if (fd < 0) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_int(env, fd));
}

static ERL_NIF_TERM nif_dmabuf_dup_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b)) {
        return enif_make_badarg(env);
    }

    pthread_mutex_lock(&b->lock);
    if (b->closed || b->fd < 0) {
        pthread_mutex_unlock(&b->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    int dup_fd = fcntl(b->fd, F_DUPFD_CLOEXEC, 3);
    int err = errno;
    pthread_mutex_unlock(&b->lock);

    if (dup_fd < 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_int(env, dup_fd));
}

static ERL_NIF_TERM nif_dmabuf_size(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b)) {
        return enif_make_badarg(env);
    }
    pthread_mutex_lock(&b->lock);
    uint64_t sz = b->size;
    pthread_mutex_unlock(&b->lock);
    return enif_make_uint64(env, (ErlNifUInt64)sz);
}

static ERL_NIF_TERM nif_dmabuf_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    ErlNifUInt64 offset = 0;
    ErlNifUInt64 len = 0;
    if (argc != 3 ||
        !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b) ||
        !enif_get_uint64(env, argv[1], &offset) ||
        !enif_get_uint64(env, argv[2], &len)) {
        return enif_make_badarg(env);
    }

    int fd = -1;
    void *map = NULL;
    uint64_t size = 0;
    if (!acquire_dmabuf(b, &fd, &map, &size)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    if (offset > size || len > size - offset) {
        release_dmabuf(b);
        return make_error_atom(env, "out_of_bounds");
    }

    if (len == 0) {
        release_dmabuf(b);
        ERL_NIF_TERM empty;
        (void)enif_make_new_binary(env, 0, &empty);
        return enif_make_tuple2(env, ATOM_OK, empty);
    }

    pthread_rwlock_rdlock(&b->io_lock);

    if (dmabuf_sync(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ) != 0) {
        int err = errno;
        pthread_rwlock_unlock(&b->io_lock);
        release_dmabuf(b);
        return make_error_errno(env, err);
    }

    ERL_NIF_TERM out_bin;
    unsigned char *dst = enif_make_new_binary(env, (size_t)len, &out_bin);
    if (!dst) {
        (void)dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
        pthread_rwlock_unlock(&b->io_lock);
        release_dmabuf(b);
        return make_error_atom(env, "enomem");
    }

    memcpy(dst, (const uint8_t *)map + offset, (size_t)len);

    int end_rc = dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
    int end_err = errno;
    pthread_rwlock_unlock(&b->io_lock);
    release_dmabuf(b);

    if (end_rc != 0) {
        return make_error_errno(env, end_err);
    }
    return enif_make_tuple2(env, ATOM_OK, out_bin);
}

static ERL_NIF_TERM nif_dmabuf_write(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    ErlNifUInt64 offset = 0;
    ErlNifBinary data;
    if (argc != 3 ||
        !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b) ||
        !enif_get_uint64(env, argv[1], &offset) ||
        !enif_inspect_iolist_as_binary(env, argv[2], &data)) {
        return enif_make_badarg(env);
    }

    int fd = -1;
    void *map = NULL;
    uint64_t size = 0;
    if (!acquire_dmabuf(b, &fd, &map, &size)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    if (offset > size || (uint64_t)data.size > size - offset) {
        release_dmabuf(b);
        return make_error_atom(env, "out_of_bounds");
    }

    if (data.size == 0) {
        release_dmabuf(b);
        return ATOM_OK;
    }

    pthread_rwlock_wrlock(&b->io_lock);

    if (dmabuf_sync(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE) != 0) {
        int err = errno;
        pthread_rwlock_unlock(&b->io_lock);
        release_dmabuf(b);
        return make_error_errno(env, err);
    }

    memcpy((uint8_t *)map + offset, data.data, data.size);

    int end_rc = dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE);
    int end_err = errno;
    pthread_rwlock_unlock(&b->io_lock);
    release_dmabuf(b);

    if (end_rc != 0) {
        return make_error_errno(env, end_err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_dmabuf_fill_byte(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    unsigned int byte_val = 0;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b) ||
        !enif_get_uint(env, argv[1], &byte_val) ||
        byte_val > 255u) {
        return enif_make_badarg(env);
    }

    int fd = -1;
    void *map = NULL;
    uint64_t size = 0;
    if (!acquire_dmabuf(b, &fd, &map, &size)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    pthread_rwlock_wrlock(&b->io_lock);

    if (dmabuf_sync(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE) != 0) {
        int err = errno;
        pthread_rwlock_unlock(&b->io_lock);
        release_dmabuf(b);
        return make_error_errno(env, err);
    }

    memset(map, (int)byte_val, (size_t)size);

    int end_rc = dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE);
    int end_err = errno;
    pthread_rwlock_unlock(&b->io_lock);
    release_dmabuf(b);

    if (end_rc != 0) {
        return make_error_errno(env, end_err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_dmabuf_fill_u32(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    unsigned int pattern = 0;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b) ||
        !enif_get_uint(env, argv[1], &pattern)) {
        return enif_make_badarg(env);
    }

    int fd = -1;
    void *map = NULL;
    uint64_t size = 0;
    if (!acquire_dmabuf(b, &fd, &map, &size)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    pthread_rwlock_wrlock(&b->io_lock);

    if (dmabuf_sync(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE) != 0) {
        int err = errno;
        pthread_rwlock_unlock(&b->io_lock);
        release_dmabuf(b);
        return make_error_errno(env, err);
    }

    uint32_t word = (uint32_t)pattern;
    uint8_t *dst = (uint8_t *)map;
    size_t words = (size_t)(size / 4ULL);
    size_t rem = (size_t)(size % 4ULL);
    for (size_t i = 0; i < words; i++) {
        memcpy(dst + i * 4u, &word, 4u);
    }
    if (rem > 0) {
        memcpy(dst + words * 4u, &word, rem);
    }

    int end_rc = dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE);
    int end_err = errno;
    pthread_rwlock_unlock(&b->io_lock);
    release_dmabuf(b);

    if (end_rc != 0) {
        return make_error_errno(env, end_err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_dmabuf_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_dmabuf_t *b = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&b)) {
        return enif_make_badarg(env);
    }

    int fd_to_close = -1;
    void *map_to_unmap = NULL;
    uint64_t map_size = 0;

    pthread_mutex_lock(&b->lock);
    b->closed = 1;
    if (b->active_ops == 0) {
        fd_to_close = b->fd;
        map_to_unmap = b->map;
        map_size = b->size;
        b->fd = -1;
        b->map = NULL;
    }
    pthread_mutex_unlock(&b->lock);

    if (map_to_unmap != NULL && map_size > 0) {
        munmap(map_to_unmap, (size_t)map_size);
    }
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
    return ATOM_OK;
}

/* ========================================================================= */
/* Allwinner G2D validation & NIFs                                           */
/* ========================================================================= */

static int g2d_format_is_rgb(uint32_t fmt) {
    return fmt <= G2D_FORMAT_BGRA1010102;
}

static int valid_align_val(uint32_t a) {
    return a == 0u || (a <= 4096u && (a & (a - 1u)) == 0u);
}

static int align_up_u64(uint64_t v, uint32_t a, uint64_t *out) {
    if (a == 0u) {
        *out = v;
        return 1;
    }
    uint64_t add = (uint64_t)a - 1ULL;
    if (v > UINT64_MAX - add) {
        return 0;
    }
    *out = ((v + add) / (uint64_t)a) * (uint64_t)a;
    return 1;
}

static int g2d_format_min_bytes(uint32_t fmt, uint32_t width, uint32_t height,
                                const uint32_t align[3], uint64_t *bytes_out) {
    if (width < SUNXI_CEDAR_G2D_MIN_DIM || width > SUNXI_CEDAR_G2D_MAX_DIM ||
        height < SUNXI_CEDAR_G2D_MIN_DIM || height > SUNXI_CEDAR_G2D_MAX_DIM) {
        return 0;
    }

    uint64_t s0 = 0, s1 = 0, s2 = 0;

    if (fmt <= G2D_FORMAT_BGRX8888 ||
        (fmt >= G2D_FORMAT_ARGB2101010 && fmt <= G2D_FORMAT_BGRA1010102)) {
        if (!align_up_u64((uint64_t)width * 4ULL, align[0], &s0)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = s0 * (uint64_t)height;
        return 1;
    }

    if (fmt == G2D_FORMAT_RGB888 || fmt == G2D_FORMAT_BGR888) {
        if (!align_up_u64((uint64_t)width * 3ULL, align[0], &s0)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = s0 * (uint64_t)height;
        return 1;
    }

    if (fmt >= G2D_FORMAT_RGB565 && fmt <= G2D_FORMAT_BGRA5551) {
        if (!align_up_u64((uint64_t)width * 2ULL, align[0], &s0)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = s0 * (uint64_t)height;
        return 1;
    }

    if (fmt >= G2D_FORMAT_IYUV422_V0Y1U0Y0 && fmt <= G2D_FORMAT_IYUV422_Y1U0Y0V0) {
        if ((width & 1u) != 0) return 0;
        if (!align_up_u64((uint64_t)width * 2ULL, align[0], &s0)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = s0 * (uint64_t)height;
        return 1;
    }

    if (fmt == G2D_FORMAT_YUV422UVC_V1U1V0U0 || fmt == G2D_FORMAT_YUV422UVC_U1V1U0V0) {
        if ((width & 1u) != 0) return 0;
        if (!align_up_u64((uint64_t)width, align[0], &s0)) return 0;
        if (!align_up_u64((uint64_t)width, align[1], &s1)) return 0;
        if (s0 > UINT64_MAX - s1) return 0;
        uint64_t row = s0 + s1;
        if (row > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = row * (uint64_t)height;
        return 1;
    }

    if (fmt == G2D_FORMAT_YUV422_PLANAR) {
        if ((width & 1u) != 0) return 0;
        if (!align_up_u64((uint64_t)width, align[0], &s0)) return 0;
        if (!align_up_u64((uint64_t)(width / 2u), align[1], &s1)) return 0;
        if (!align_up_u64((uint64_t)(width / 2u), align[2], &s2)) return 0;
        if (s0 > UINT64_MAX - s1 || s0 + s1 > UINT64_MAX - s2) return 0;
        uint64_t row = s0 + s1 + s2;
        if (row > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = row * (uint64_t)height;
        return 1;
    }

    if (fmt == G2D_FORMAT_YUV420UVC_V1U1V0U0 || fmt == G2D_FORMAT_YUV420UVC_U1V1U0V0) {
        if ((width & 1u) != 0 || (height & 1u) != 0) return 0;
        if (!align_up_u64((uint64_t)width, align[0], &s0)) return 0;
        if (!align_up_u64((uint64_t)width, align[1], &s1)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        uint64_t y_bytes = s0 * (uint64_t)height;
        uint64_t uv_bytes = s1 * (uint64_t)(height / 2u);
        if (y_bytes > UINT64_MAX - uv_bytes) return 0;
        *bytes_out = y_bytes + uv_bytes;
        return 1;
    }

    if (fmt == G2D_FORMAT_YUV420_PLANAR) {
        if ((width & 1u) != 0 || (height & 1u) != 0) return 0;
        if (!align_up_u64((uint64_t)width, align[0], &s0)) return 0;
        if (!align_up_u64((uint64_t)(width / 2u), align[1], &s1)) return 0;
        if (!align_up_u64((uint64_t)(width / 2u), align[2], &s2)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        uint64_t y_bytes = s0 * (uint64_t)height;
        uint64_t u_bytes = s1 * (uint64_t)(height / 2u);
        uint64_t v_bytes = s2 * (uint64_t)(height / 2u);
        if (y_bytes > UINT64_MAX - u_bytes || y_bytes + u_bytes > UINT64_MAX - v_bytes) return 0;
        *bytes_out = y_bytes + u_bytes + v_bytes;
        return 1;
    }

    if (fmt == G2D_FORMAT_Y8) {
        if (!align_up_u64((uint64_t)width, align[0], &s0)) return 0;
        if (s0 > UINT64_MAX / (uint64_t)height) return 0;
        *bytes_out = s0 * (uint64_t)height;
        return 1;
    }

    return 0;
}

static int validate_clip_rect(const g2d_rect *r, uint32_t fmt, uint32_t width, uint32_t height) {
    if (r->x < 0 || r->y < 0 || r->w < SUNXI_CEDAR_G2D_MIN_DIM || r->h < SUNXI_CEDAR_G2D_MIN_DIM) {
        return 0;
    }
    if ((uint64_t)(uint32_t)r->x + (uint64_t)r->w > (uint64_t)width) {
        return 0;
    }
    if ((uint64_t)(uint32_t)r->y + (uint64_t)r->h > (uint64_t)height) {
        return 0;
    }
    if (fmt >= G2D_FORMAT_IYUV422_V0Y1U0Y0 && fmt <= G2D_FORMAT_YUV422_PLANAR) {
        if (((uint32_t)r->x & 1u) != 0 || (r->w & 1u) != 0) {
            return 0;
        }
    } else if (fmt >= G2D_FORMAT_YUV420UVC_V1U1V0U0 && fmt <= G2D_FORMAT_YUV420_PLANAR) {
        if (((uint32_t)r->x & 1u) != 0 || ((uint32_t)r->y & 1u) != 0 ||
            (r->w & 1u) != 0 || (r->h & 1u) != 0) {
            return 0;
        }
    }
    return 1;
}

static int parse_rect_term(ErlNifEnv *env, ERL_NIF_TERM term, g2d_rect *out) {
    int arity = 0;
    const ERL_NIF_TERM *elems = NULL;
    int x = 0, y = 0;
    unsigned int w = 0, h = 0;
    if (!enif_get_tuple(env, term, &arity, &elems) || arity != 4 ||
        !enif_get_int(env, elems[0], &x) ||
        !enif_get_int(env, elems[1], &y) ||
        !enif_get_uint(env, elems[2], &w) ||
        !enif_get_uint(env, elems[3], &h)) {
        return 0;
    }
    out->x = x;
    out->y = y;
    out->w = w;
    out->h = h;
    return 1;
}

typedef struct {
    sunxi_dmabuf_t *pinned_buf;
    int             owned_dup_fd;
    int             fd;
    g2d_image_enh   img;
} g2d_bound_surface_t;

static void release_bound_surface(g2d_bound_surface_t *s) {
    if (s->pinned_buf) {
        release_dmabuf(s->pinned_buf);
        s->pinned_buf = NULL;
    }
    if (s->owned_dup_fd >= 0) {
        close(s->owned_dup_fd);
        s->owned_dup_fd = -1;
    }
    s->fd = -1;
}

/*
 * Surface tuple layout:
 *   {{:dmabuf, ref} | {:fd, int_fd}, format_u32, width_u32, height_u32,
 *    gamut_u32, color_range_u32, alpha_u8, alpha_mode_u32,
 *    {align0_u32, align1_u32, align2_u32}, bpremul_u32}
 */
static int bind_g2d_surface(ErlNifEnv *env,
                            ERL_NIF_TERM surf_term,
                            const g2d_rect *clip_rect,
                            g2d_bound_surface_t *out,
                            const char **err_atom) {
    memset(out, 0, sizeof(*out));
    out->owned_dup_fd = -1;
    out->fd = -1;
    *err_atom = "invalid_surface";

    int arity = 0;
    const ERL_NIF_TERM *e = NULL;
    unsigned int fmt = 0, width = 0, height = 0, gamut = 0, range = 0;
    unsigned int alpha = 0, alpha_mode = 0, bpremul = 0;
    int align_arity = 0;
    const ERL_NIF_TERM *ae = NULL;
    unsigned int a0 = 0, a1 = 0, a2 = 0;

    if (!enif_get_tuple(env, surf_term, &arity, &e) || arity != 10 ||
        !enif_get_uint(env, e[1], &fmt) ||
        !enif_get_uint(env, e[2], &width) ||
        !enif_get_uint(env, e[3], &height) ||
        !enif_get_uint(env, e[4], &gamut) ||
        !enif_get_uint(env, e[5], &range) ||
        !enif_get_uint(env, e[6], &alpha) ||
        !enif_get_uint(env, e[7], &alpha_mode) ||
        !enif_get_tuple(env, e[8], &align_arity, &ae) || align_arity != 3 ||
        !enif_get_uint(env, ae[0], &a0) ||
        !enif_get_uint(env, ae[1], &a1) ||
        !enif_get_uint(env, ae[2], &a2) ||
        !enif_get_uint(env, e[9], &bpremul)) {
        return 0;
    }

    if (gamut > G2D_BT2020 || range > COLOR_RANGE_16_235 || alpha > 255u ||
        alpha_mode > G2D_MIXER_ALPHA || bpremul > 1u ||
        !valid_align_val(a0) || !valid_align_val(a1) || !valid_align_val(a2)) {
        *err_atom = "invalid_options";
        return 0;
    }

    uint32_t align[3] = { (uint32_t)a0, (uint32_t)a1, (uint32_t)a2 };
    uint64_t req_bytes = 0;
    if (!g2d_format_min_bytes(fmt, width, height, align, &req_bytes)) {
        *err_atom = "invalid_dimensions";
        return 0;
    }

    if (!validate_clip_rect(clip_rect, fmt, width, height)) {
        *err_atom = "invalid_rect";
        return 0;
    }

    int b_arity = 0;
    const ERL_NIF_TERM *be = NULL;
    if (!enif_get_tuple(env, e[0], &b_arity, &be) || b_arity != 2) {
        *err_atom = "invalid_dmabuf";
        return 0;
    }

    int fd = -1;
    uint64_t actual_size = 0;

    if (enif_is_identical(be[0], ATOM_DMABUF)) {
        sunxi_dmabuf_t *buf = NULL;
        if (!enif_get_resource(env, be[1], DMABUF_RES_TYPE, (void **)&buf)) {
            *err_atom = "invalid_dmabuf";
            return 0;
        }
        if (!acquire_dmabuf(buf, &fd, NULL, &actual_size)) {
            *err_atom = "closed";
            return 0;
        }
        if (actual_size < req_bytes) {
            release_dmabuf(buf);
            *err_atom = "buffer_too_small";
            return 0;
        }
        out->pinned_buf = buf;
    } else if (enif_is_identical(be[0], ATOM_FD)) {
        int ext_fd = -1;
        if (!enif_get_int(env, be[1], &ext_fd) || ext_fd <= 2) {
            *err_atom = "invalid_dmabuf";
            return 0;
        }
        int dup_fd = fcntl(ext_fd, F_DUPFD_CLOEXEC, 3);
        if (dup_fd < 0) {
            *err_atom = "invalid_dmabuf";
            return 0;
        }
        struct statfs sfs;
        if (fstatfs(dup_fd, &sfs) != 0 || (uint64_t)sfs.f_type != (uint64_t)DMA_BUF_FS_MAGIC) {
            close(dup_fd);
            *err_atom = "invalid_dmabuf";
            return 0;
        }
        struct stat st;
        if (fstat(dup_fd, &st) == 0 && st.st_size > 0) {
            actual_size = (uint64_t)st.st_size;
        } else {
            off_t orig = lseek(dup_fd, 0, SEEK_CUR);
            off_t end = lseek(dup_fd, 0, SEEK_END);
            if (end <= 0) {
                close(dup_fd);
                *err_atom = "invalid_dmabuf";
                return 0;
            }
            if (orig >= 0) {
                (void)lseek(dup_fd, orig, SEEK_SET);
            } else {
                (void)lseek(dup_fd, 0, SEEK_SET);
            }
            actual_size = (uint64_t)end;
        }
        if (actual_size < req_bytes) {
            close(dup_fd);
            *err_atom = "buffer_too_small";
            return 0;
        }
        out->owned_dup_fd = dup_fd;
        fd = dup_fd;
    } else {
        *err_atom = "invalid_dmabuf";
        return 0;
    }

    out->fd = fd;
    out->img.bbuff = 1;
    out->img.color = 0;
    out->img.format = (g2d_fmt_enh)fmt;
    out->img.width = width;
    out->img.height = height;
    out->img.align[0] = align[0];
    out->img.align[1] = align[1];
    out->img.align[2] = align[2];
    out->img.clip_rect = *clip_rect;
    out->img.gamut = (g2d_color_gmt)gamut;
    out->img.bpremul = (int)bpremul;
    out->img.alpha = (uint8_t)alpha;
    out->img.mode = (g2d_alpha_mode_enh)alpha_mode;
    out->img.fd = fd;
    out->img.use_phy_addr = 0;
    out->img.color_range = (enum color_range)range;
    return 1;
}

static ERL_NIF_TERM nif_g2d_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) {
        return enif_make_badarg(env);
    }
    char path[PATH_MAX];
    if (!get_path_arg(env, argv[0], path, sizeof(path)) ||
        !validate_device_path(path, "/dev/g2d", 0)) {
        return make_error_atom(env, "invalid_path");
    }

    int fd = -1, err = 0, not_chr = 0;
    if (!open_char_device(path, &fd, &err, &not_chr)) {
        if (not_chr) {
            return make_error_atom(env, "not_char_device");
        }
        return make_error_errno(env, err);
    }

    sunxi_g2d_t *g = enif_alloc_resource(G2D_RES_TYPE, sizeof(sunxi_g2d_t));
    if (!g) {
        close(fd);
        return make_error_atom(env, "enomem");
    }
    memset(g, 0, sizeof(*g));
    g->fd = -1;
    if (pthread_mutex_init(&g->lock, NULL) != 0) {
        close(fd);
        enif_release_resource(g);
        return make_error_atom(env, "enomem");
    }
    g->lock_inited = 1;
    g->fd = fd;
    g->closed = 0;
    g->active_ops = 0;

    ERL_NIF_TERM term = enif_make_resource(env, g);
    enif_release_resource(g);
    return enif_make_tuple2(env, ATOM_OK, term);
}

static ERL_NIF_TERM nif_g2d_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_g2d_t *g = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], G2D_RES_TYPE, (void **)&g)) {
        return enif_make_badarg(env);
    }

    int fd_to_close = -1;
    pthread_mutex_lock(&g->lock);
    g->closed = 1;
    if (g->active_ops == 0 && g->fd >= 0) {
        fd_to_close = g->fd;
        g->fd = -1;
    }
    pthread_mutex_unlock(&g->lock);

    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_g2d_version(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_g2d_t *g = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], G2D_RES_TYPE, (void **)&g)) {
        return enif_make_badarg(env);
    }

    int fd = -1;
    if (!acquire_g2d(g, &fd)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    struct g2d_hardware_version ver;
    memset(&ver, 0, sizeof(ver));
    int rc = retry_ioctl(fd, G2D_CMD_QUERY_VERSION, &ver);
    int err = errno;
    release_g2d(g);

    if (rc != 0) {
        return make_error_errno(env, err);
    }

    ERL_NIF_TERM tup = enif_make_tuple2(
        env,
        enif_make_uint(env, ver.g2d_version),
        enif_make_uint(env, ver.chip_version)
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
}

static ERL_NIF_TERM nif_g2d_fill_rect(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_g2d_t *g = NULL;
    g2d_rect rect;
    unsigned int color = 0;
    if (argc != 4 ||
        !enif_get_resource(env, argv[0], G2D_RES_TYPE, (void **)&g) ||
        !parse_rect_term(env, argv[2], &rect) ||
        !enif_get_uint(env, argv[3], &color)) {
        return enif_make_badarg(env);
    }

    g2d_bound_surface_t dst;
    const char *err_atom = NULL;
    if (!bind_g2d_surface(env, argv[1], &rect, &dst, &err_atom)) {
        return make_error_atom(env, err_atom);
    }

    int g2d_fd = -1;
    if (!acquire_g2d(g, &g2d_fd)) {
        release_bound_surface(&dst);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    g2d_fillrect_h fill;
    memset(&fill, 0, sizeof(fill));
    fill.dst_image_h = dst.img;
    fill.dst_image_h.color = (uint32_t)color;
    fill.dst_image_h.bbuff = 1;
    fill.dst_image_h.use_phy_addr = 0;

    if (dst.pinned_buf) {
        pthread_rwlock_wrlock(&dst.pinned_buf->io_lock);
    }
    int rc = retry_ioctl(g2d_fd, G2D_CMD_FILLRECT_H, &fill);
    int err = errno;
    if (dst.pinned_buf) {
        pthread_rwlock_unlock(&dst.pinned_buf->io_lock);
    }
    release_g2d(g);
    release_bound_surface(&dst);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static int valid_blt_flag_h(uint32_t flag_h) {
    switch (flag_h) {
        case 0u:
        case G2D_ROT_0:
        case G2D_ROT_90:
        case G2D_ROT_180:
        case G2D_ROT_270:
        case G2D_ROT_H:
        case G2D_ROT_V:
        case SUNXI_G2D_ROT_90_H:
        case SUNXI_G2D_ROT_90_V:
            return 1;
        default:
            return 0;
    }
}

static ERL_NIF_TERM nif_g2d_blit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_g2d_t *g = NULL;
    g2d_rect src_rect, dst_rect;
    unsigned int flag_h = 0;
    if (argc != 6 ||
        !enif_get_resource(env, argv[0], G2D_RES_TYPE, (void **)&g) ||
        !parse_rect_term(env, argv[3], &src_rect) ||
        !parse_rect_term(env, argv[4], &dst_rect) ||
        !enif_get_uint(env, argv[5], &flag_h)) {
        return enif_make_badarg(env);
    }

    if (!valid_blt_flag_h(flag_h)) {
        return make_error_atom(env, "invalid_options");
    }

    g2d_bound_surface_t src, dst;
    const char *err_atom = NULL;
    if (!bind_g2d_surface(env, argv[1], &src_rect, &src, &err_atom)) {
        return make_error_atom(env, err_atom);
    }
    if (!bind_g2d_surface(env, argv[2], &dst_rect, &dst, &err_atom)) {
        release_bound_surface(&src);
        return make_error_atom(env, err_atom);
    }

    if (flag_h != 0u) {
        if (src.img.format != dst.img.format) {
            release_bound_surface(&dst);
            release_bound_surface(&src);
            return make_error_atom(env, "invalid_options");
        }
        int swaps_axes = (flag_h == G2D_ROT_90 || flag_h == G2D_ROT_270 ||
                          flag_h == SUNXI_G2D_ROT_90_H || flag_h == SUNXI_G2D_ROT_90_V);
        if (swaps_axes) {
            if (dst_rect.w != src_rect.h || dst_rect.h != src_rect.w) {
                release_bound_surface(&dst);
                release_bound_surface(&src);
                return make_error_atom(env, "invalid_dimensions");
            }
        } else {
            if (dst_rect.w != src_rect.w || dst_rect.h != src_rect.h) {
                release_bound_surface(&dst);
                release_bound_surface(&src);
                return make_error_atom(env, "invalid_dimensions");
            }
        }
    }

    int g2d_fd = -1;
    if (!acquire_g2d(g, &g2d_fd)) {
        release_bound_surface(&dst);
        release_bound_surface(&src);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    g2d_blt_h blt;
    memset(&blt, 0, sizeof(blt));
    blt.flag_h = (g2d_blt_flags_h)flag_h;
    blt.src_image_h = src.img;
    blt.dst_image_h = dst.img;
    blt.src_image_h.bbuff = 1;
    blt.src_image_h.use_phy_addr = 0;
    blt.dst_image_h.bbuff = 1;
    blt.dst_image_h.use_phy_addr = 0;

    lock_two_dmabufs(src.pinned_buf, dst.pinned_buf);
    int rc = retry_ioctl(g2d_fd, G2D_CMD_BITBLT_H, &blt);
    int err = errno;
    unlock_two_dmabufs(src.pinned_buf, dst.pinned_buf);
    release_g2d(g);
    release_bound_surface(&dst);
    release_bound_surface(&src);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_g2d_blend(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    sunxi_g2d_t *g = NULL;
    g2d_rect src_rect, dst_rect;
    unsigned int bld_cmd = 0;
    if (argc != 6 ||
        !enif_get_resource(env, argv[0], G2D_RES_TYPE, (void **)&g) ||
        !parse_rect_term(env, argv[3], &src_rect) ||
        !parse_rect_term(env, argv[4], &dst_rect) ||
        !enif_get_uint(env, argv[5], &bld_cmd)) {
        return enif_make_badarg(env);
    }

    if (bld_cmd < G2D_BLD_CLEAR || bld_cmd > G2D_BLD_XOR) {
        return make_error_atom(env, "invalid_options");
    }

    if (src_rect.w != dst_rect.w || src_rect.h != dst_rect.h) {
        return make_error_atom(env, "invalid_rect");
    }

    g2d_bound_surface_t src, dst;
    const char *err_atom = NULL;
    if (!bind_g2d_surface(env, argv[1], &src_rect, &src, &err_atom)) {
        return make_error_atom(env, err_atom);
    }
    if (!g2d_format_is_rgb((uint32_t)src.img.format)) {
        release_bound_surface(&src);
        return make_error_atom(env, "invalid_options");
    }
    if (!bind_g2d_surface(env, argv[2], &dst_rect, &dst, &err_atom)) {
        release_bound_surface(&src);
        return make_error_atom(env, err_atom);
    }

    int g2d_fd = -1;
    if (!acquire_g2d(g, &g2d_fd)) {
        release_bound_surface(&dst);
        release_bound_surface(&src);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    g2d_bld bld;
    memset(&bld, 0, sizeof(bld));
    bld.bld_cmd = (g2d_bld_cmd_flag)bld_cmd;
    /* Allwinner G2D BLD: src_image[0] = background (dst), src_image[1] = foreground (src) */
    bld.dst_image = dst.img;
    bld.src_image[0] = dst.img;
    bld.src_image[1] = src.img;
    bld.dst_image.bbuff = 1;
    bld.dst_image.use_phy_addr = 0;
    bld.src_image[0].bbuff = 1;
    bld.src_image[0].use_phy_addr = 0;
    bld.src_image[1].bbuff = 1;
    bld.src_image[1].use_phy_addr = 0;

    lock_two_dmabufs(src.pinned_buf, dst.pinned_buf);
    int rc = retry_ioctl(g2d_fd, G2D_CMD_BLD_H, &bld);
    int err = errno;
    unlock_two_dmabufs(src.pinned_buf, dst.pinned_buf);
    release_g2d(g);
    release_bound_surface(&dst);
    release_bound_surface(&src);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static int init_platform_resources(ErlNifEnv *env, ErlNifResourceFlags flags) {
    DMA_HEAP_RES_TYPE = enif_open_resource_type(
        env, NULL, "sunxi_cedar_dma_heap", heap_res_dtor, flags, NULL);
    DMABUF_RES_TYPE = enif_open_resource_type(
        env, NULL, "sunxi_cedar_dmabuf", dmabuf_res_dtor, flags, NULL);
    G2D_RES_TYPE = enif_open_resource_type(
        env, NULL, "sunxi_cedar_g2d", g2d_res_dtor, flags, NULL);
    if (!DMA_HEAP_RES_TYPE || !DMABUF_RES_TYPE || !G2D_RES_TYPE) {
        return -1;
    }
    return 0;
}

#else /* Non-Linux stub NIF (macOS / BSD) */

static ERL_NIF_TERM make_unsupported(ErlNifEnv *env) {
    return enif_make_tuple2(env, ATOM_ERROR, ATOM_UNSUPPORTED_PLATFORM);
}

static ERL_NIF_TERM nif_platform_supported(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)env; (void)argc; (void)argv;
    return ATOM_FALSE;
}

static ERL_NIF_TERM nif_char_device_available(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)env; (void)argc; (void)argv;
    return ATOM_FALSE;
}

static ERL_NIF_TERM nif_dma_heap_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dma_heap_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dma_heap_alloc(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_dup_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_size(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_write(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_fill_byte(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_fill_u32(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_dmabuf_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_version(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_fill_rect(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_blit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static ERL_NIF_TERM nif_g2d_blend(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    return make_unsupported(env);
}

static int init_platform_resources(ErlNifEnv *env, ErlNifResourceFlags flags) {
    (void)env;
    (void)flags;
    return 0;
}

#endif /* __linux__ */

/* ========================================================================= */
/* NIF lifecycle & registration                                              */
/* ========================================================================= */

static int init_nif_state(ErlNifEnv *env, ErlNifResourceFlags flags) {
    ATOM_OK = enif_make_atom(env, "ok");
    ATOM_ERROR = enif_make_atom(env, "error");
    ATOM_TRUE = enif_make_atom(env, "true");
    ATOM_FALSE = enif_make_atom(env, "false");
    ATOM_CLOSED = enif_make_atom(env, "closed");
    ATOM_UNSUPPORTED_PLATFORM = enif_make_atom(env, "unsupported_platform");
    ATOM_DMABUF = enif_make_atom(env, "dmabuf");
    ATOM_FD = enif_make_atom(env, "fd");
    return init_platform_resources(env, flags);
}

static int nif_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    return init_nif_state(env, ERL_NIF_RT_CREATE);
}

static int nif_upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data,
                       ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)old_priv_data;
    (void)load_info;
    return init_nif_state(env, ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER);
}

static ErlNifFunc nif_funcs[] = {
    {"platform_supported", 0, nif_platform_supported, 0},
    {"char_device_available", 1, nif_char_device_available, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dma_heap_open", 1, nif_dma_heap_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dma_heap_close", 1, nif_dma_heap_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dma_heap_alloc", 2, nif_dma_heap_alloc, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_fd", 1, nif_dmabuf_fd, 0},
    {"dmabuf_dup_fd", 1, nif_dmabuf_dup_fd, 0},
    {"dmabuf_size", 1, nif_dmabuf_size, 0},
    {"dmabuf_read", 3, nif_dmabuf_read, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_write", 3, nif_dmabuf_write, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_fill_byte", 2, nif_dmabuf_fill_byte, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_fill_u32", 2, nif_dmabuf_fill_u32, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_close", 1, nif_dmabuf_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"close_raw_fd", 1, nif_close_raw_fd, 0},
    {"unix_peer_cred", 1, nif_unix_peer_cred, 0},
    {"unix_euid", 0, nif_unix_euid, 0},
    {"g2d_open", 1, nif_g2d_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"g2d_close", 1, nif_g2d_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"g2d_version", 1, nif_g2d_version, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"g2d_fill_rect", 4, nif_g2d_fill_rect, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"g2d_blit", 6, nif_g2d_blit, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"g2d_blend", 6, nif_g2d_blend, ERL_NIF_DIRTY_JOB_IO_BOUND}
};

ERL_NIF_INIT(Elixir.SunxiCedar.NIF, nif_funcs, nif_load, NULL, nif_upgrade, NULL)
