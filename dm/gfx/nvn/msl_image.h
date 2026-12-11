// A file inside a game's shader library image, <DM_MSL_DIR>/b-<chain>.img (dm/tools/shader_lib.py).
// The image is one flat folder in DMROMFS1 (raw mmap) or DMROMFS2 (optional Zstd + trained dictionary) format:
// one descriptor for the whole library, binary search by name, and either page-aligned MAP_SHARED mmap (raw entries)
// or single-lock 4x64 KiB slab-cached full-entry Zstd decode via romfs_image_read_ent (romfs_zstd_decode_ent_full,
// zero zcache mutex contention and zero kernel VM-map lock contention).
#pragma once
#include "../../host/romfs_image.h"
#include <sys/mman.h>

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

// The file's bytes in memory: data and size are the file's; msl_map_free() releases them (munmap when owned==0, free when owned==1).
// 0 on failure, with errno set (an empty file maps nothing: EINVAL).
typedef struct { const void *data; size_t size; void *base; size_t base_len; int owned; } msl_map;

static inline void msl_map_free(msl_map *m) {
    if (!m || !m->base) return;
    if (m->owned) free(m->base);
    else munmap(m->base, m->base_len);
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
