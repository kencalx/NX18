// A file inside a game's shader library image, <DM_MSL_DIR>/b-<chain>.img (dm/tools/shader_lib.py).
// The image is one flat folder in DMROMFS1 (raw mmap) or DMROMFS2 (optional Zstd + trained dictionary) format:
// one descriptor for the whole library, binary search by name, and either page-aligned MAP_SHARED mmap (raw entries)
// or single-lock 4x64 KiB slab-cached full-entry Zstd decode via romfs_image_read_ent (romfs_zstd_decode_ent_full,
// zero zcache mutex contention and zero kernel VM-map lock contention).
#pragma once
#include "../../host/romfs_image.h"
#include <sys/mman.h>
#ifdef __APPLE__
#include <TargetConditionals.h>
#include <stdio.h>
#include <sys/mount.h>
#endif

#define MSL_IMAGE_FILE_SLAB 1

// A file by name in the image's root, NULL when it has none. Read only: any thread
static const img_ent *msl_image_find(const romfs_img *m, const char *name) {
    size_t len = strlen(name);
    uint64_t lo = m->e[0].a, hi = lo + m->e[0].b;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2; const img_ent *x = &m->e[mid];
        int c = memcmp(m->names + x->name, name, x->nlen < len ? x->nlen : len);
        if (!c) c = x->nlen < len ? -1 : x->nlen > len;
        if (!c) return x->type ? x : NULL;
        if (c < 0) lo = mid + 1; else hi = mid;
    }
    return NULL;
}

// The file's bytes in memory: data and size are the file's; msl_map_free() releases them
// (free when owned==1, munmap when owned==0 && base_len!=0, persistent slab no-op when owned==0 && base_len==0).
// 0 on failure, with errno set (an empty file maps nothing: EINVAL).
typedef struct { const void *data; size_t size; void *base; size_t base_len; int owned; } msl_map;

static inline void msl_map_free(msl_map *m) {
    if (!m || !m->base) return;
    if (m->owned) free(m->base);
    else if (m->base_len) munmap(m->base, m->base_len);
    m->base = NULL; m->data = NULL; m->size = 0; m->base_len = 0; m->owned = 0;
}

static int msl_image_map(romfs_img *m, const img_ent *x, msl_map *out) {
    if (!m || !x || !x->b || !out) { errno = EINVAL; return 0; }
    if (x->flags & IMG_ENT_COMP_MASK) {
        if (x->b > (uint64_t)SIZE_MAX) { errno = ENOMEM; return 0; }
        size_t alloc_sz = (size_t)x->b < 16 ? 16 : (size_t)x->b;   // keep >= 16-byte malloc alignment even for tiny payloads
        void *p = malloc(alloc_sz);
        if (!p) { errno = ENOMEM; return 0; }
        ssize_t got = romfs_image_read_ent(m, x, p, (size_t)x->b, 0);
        if (got != (ssize_t)x->b) { int e = errno ? errno : EIO; free(p); errno = e; return 0; }
        out->base = p; out->base_len = (size_t)x->b; out->data = p; out->size = (size_t)x->b; out->owned = 1;
        return 1;
    }
#ifdef _WIN32
    uint64_t pg = (uint64_t)getpagesize();
#else
    long pg_s = sysconf(_SC_PAGESIZE);
    uint64_t pg = pg_s > 0 ? (uint64_t)pg_s : 4096u;
#endif
    uint64_t delta = pg ? (x->a % pg) : 0;
    if (x->b > (uint64_t)SIZE_MAX - delta) { errno = ENOMEM; return 0; }
    void *p = mmap(NULL, (size_t)(x->b + delta), PROT_READ, MAP_SHARED, m->fd, (off_t)(x->a - delta));
    if (p == MAP_FAILED) return 0;
    out->base = p; out->base_len = (size_t)(x->b + delta); out->data = (const char *)p + delta; out->size = (size_t)x->b; out->owned = 0;
    return 1;
}

// Map a compressed shader library entry into a read-only MAP_SHARED slice of an unlinked sparse file slab on Apple
// platforms (zero dirty anonymous phys_footprint retention across retained MTLLibrary/MTLFunction objects, <= 1 open
// slab fd at any time, lock-free warm hits, parallel Zstd decode outside msl_slab_mu, graceful owned==1 fallback).
__attribute__((unused)) static int msl_image_map_file(romfs_img *m, const img_ent *x, msl_map *out) {
    if (!m || !x || !x->b || !out) { errno = EINVAL; return 0; }
#ifndef __APPLE__
    return msl_image_map(m, x, out);
#else
    if (!(x->flags & IMG_ENT_COMP_MASK) ||
        __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) ||
        !m->e || x->b > (uint64_t)SIZE_MAX || x->b > (UINT64_C(1) << 47)) {
        return msl_image_map(m, x, out);
    }
    uintptr_t base_addr = (uintptr_t)m->e;
    uintptr_t x_addr = (uintptr_t)x;
    if (x_addr < base_addr ||
        (x_addr - base_addr) % sizeof(img_ent) != 0 ||
        (uint64_t)((x_addr - base_addr) / sizeof(img_ent)) >= m->n) {
        return msl_image_map(m, x, out);
    }
    size_t idx = (size_t)((x_addr - base_addr) / sizeof(img_ent));

    // Fast lock-free warm hit
    _Atomic uint64_t *slots = (_Atomic uint64_t *)atomic_load_explicit(&m->msl_slots_ptr, memory_order_acquire);
    if (slots) {
        uint64_t sv = atomic_load_explicit(&slots[idx], memory_order_acquire);
        if (sv & (UINT64_C(1) << 63)) {
            uint32_t sidx = (uint32_t)((sv >> 48) & 0x7fffu);
            size_t off = (size_t)(sv & ((UINT64_C(1) << 48) - 1u));
            uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
            out->data = p;
            out->size = (size_t)x->b;
            out->base = p;
            out->base_len = 0;
            out->owned = 0;
            return 1;
        }
    }

    // Parallel Zstd decode OUTSIDE msl_slab_mu
    size_t sz = (size_t)x->b;
    size_t alloc_sz = sz < 16u ? 16u : sz;
    void *tmp = malloc(alloc_sz);
    if (!tmp) { errno = ENOMEM; return 0; }
    ssize_t got = romfs_image_read_ent(m, x, tmp, sz, 0);
    if (got != (ssize_t)sz) {
        int e = errno ? errno : EIO;
        free(tmp);
        errno = e;
        return 0;
    }

    pthread_mutex_lock(&m->msl_slab_mu);
    slots = (_Atomic uint64_t *)atomic_load_explicit(&m->msl_slots_ptr, memory_order_relaxed);
    if (!slots) {
        slots = (_Atomic uint64_t *)calloc((size_t)m->n, sizeof(_Atomic uint64_t));
        if (!slots) goto fallback_malloc;
        atomic_store_explicit(&m->msl_slots_ptr, (void *)slots, memory_order_release);
    }
    {
        uint64_t sv = atomic_load_explicit(&slots[idx], memory_order_relaxed);
        if (sv & (UINT64_C(1) << 63)) {
            uint32_t sidx = (uint32_t)((sv >> 48) & 0x7fffu);
            size_t off = (size_t)(sv & ((UINT64_C(1) << 48) - 1u));
            uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
            pthread_mutex_unlock(&m->msl_slab_mu);
            free(tmp);
            out->data = p;
            out->size = sz;
            out->base = p;
            out->base_len = 0;
            out->owned = 0;
            return 1;
        }
    }

    size_t need = (sz + 15u) & ~(size_t)15u;
    if (need < sz) goto fallback_malloc;

    if (m->msl_slab_fd < 0 ||
        m->msl_slab_n == 0 ||
        need > m->msl_slab_lens[m->msl_slab_n - 1u] - m->msl_slab_cur_off) {
        if (m->msl_slab_n >= (uint32_t)ROMFS_MSL_MAX_SLABS) goto fallback_malloc;
        const char *tmpdir = getenv("TMPDIR");
        if (!tmpdir || !tmpdir[0]) tmpdir = "/tmp";
        struct statfs sfs;
        if (statfs(tmpdir, &sfs) != 0) goto fallback_malloc;
        if ((uint64_t)sfs.f_bavail * (uint64_t)sfs.f_bsize < (UINT64_C(512) << 20)) goto fallback_malloc;
        long pg_s = sysconf(_SC_PAGESIZE);
        size_t pg = pg_s > 0 ? (size_t)pg_s : 16384u;
        size_t unit = m->msl_slab_unit ? m->msl_slab_unit : (64u << 20);
        size_t slab_len = need > unit ? need : unit;
        if (slab_len > SIZE_MAX - (pg - 1u)) goto fallback_malloc;
        slab_len = (slab_len + pg - 1u) & ~(pg - 1u);
        if ((uint64_t)slab_len > ((UINT64_C(1) << 48) - 1u)) goto fallback_malloc;

        size_t dlen = strlen(tmpdir);
        while (dlen > 1u && tmpdir[dlen - 1u] == '/') dlen--;
        char path[1024];
        if (dlen >= sizeof path - 64u) goto fallback_malloc;

        static _Atomic uint32_t g_msl_slab_seq = 0;
        const int fl = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
        int fd = -1;
        for (int attempt = 0; attempt < 32; attempt++) {
            uint32_t seq = atomic_fetch_add_explicit(&g_msl_slab_seq, 1u, memory_order_relaxed);
            int nw = snprintf(path, sizeof path, "%.*s/dm_msl_slab_%ld_%u.bin",
                              (int)dlen, tmpdir, (long)getpid(), seq);
            if (nw <= 0 || (size_t)nw >= sizeof path) goto fallback_malloc;
#if TARGET_OS_IPHONE
            fd = open_dprotected_np(path, fl, 3, 0, 0600);
            if (fd < 0 && errno != EEXIST) fd = open(path, fl, 0600);
#else
            fd = open(path, fl, 0600);
#endif
            if (fd >= 0) {
                (void)unlink(path);
                break;
            }
            if (errno != EEXIST) break;
        }
        if (fd < 0) goto fallback_malloc;
        if (ftruncate(fd, (off_t)slab_len) != 0) {
            close(fd);
            goto fallback_malloc;
        }
        void *map = mmap(NULL, slab_len, PROT_READ, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED) {
            close(fd);
            goto fallback_malloc;
        }
        if (m->msl_slab_fd >= 0) {
            close(m->msl_slab_fd);
            m->msl_slab_fd = -1;
        }
        m->msl_slab_fd = fd;
        m->msl_slab_maps[m->msl_slab_n] = map;
        m->msl_slab_lens[m->msl_slab_n] = slab_len;
        m->msl_slab_n++;
        m->msl_slab_cur_off = 0;
    }

    size_t off = m->msl_slab_cur_off;
    size_t written = 0;
    while (written < sz) {
        ssize_t w = pwrite(m->msl_slab_fd, (const uint8_t *)tmp + written,
                           sz - written, (off_t)(off + written));
        if (w < 0) {
            if (errno == EINTR) continue;
            goto fallback_malloc;
        }
        if (w == 0) goto fallback_malloc;
        written += (size_t)w;
    }
    m->msl_slab_cur_off = off + need;
    uint32_t sidx = m->msl_slab_n - 1u;
    uint64_t tag = (UINT64_C(1) << 63) | ((uint64_t)sidx << 48) | (uint64_t)off;
    atomic_store_explicit(&slots[idx], tag, memory_order_release);
    uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
    pthread_mutex_unlock(&m->msl_slab_mu);
    free(tmp);
    out->data = p;
    out->size = sz;
    out->base = p;
    out->base_len = 0;
    out->owned = 0;
    return 1;

fallback_malloc:
    pthread_mutex_unlock(&m->msl_slab_mu);
    out->base = tmp;
    out->base_len = sz;
    out->data = tmp;
    out->size = sz;
    out->owned = 1;
    return 1;
#endif
}
