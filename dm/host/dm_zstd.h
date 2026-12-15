// Thread-local reusable ZSTD_DCtx, compressed scratch buffer, and decompressed block-spare pool,
// plus shared read-only ZSTD_DDict helpers (Meta zstd v1.5.7, dm/third_party/zstd/).
// Included by romfs_image.h and msl_image.h when compiled with -DDM_ZSTD=1.
#pragma once
#ifdef DM_ZSTD
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include "zstd.h"

enum {
    DM_ZSTD_SCRATCH_MAX = 1024u * 1024u + 65536u,
    DM_ZSTD_SPARE_BLK_MAX = 1024u * 1024u
};

typedef struct {
    ZSTD_DCtx *dctx;
    uint8_t *cbuf;
    size_t cbuf_cap;
    uint8_t *spare_blk;
    uint32_t spare_cap;
} dm_zstd_tls;

static pthread_key_t g_dm_zstd_key;
static pthread_once_t g_dm_zstd_once = PTHREAD_ONCE_INIT;
static int g_dm_zstd_key_ok = 0;
static __thread dm_zstd_tls *t_zstd_fast;

static void dm_zstd_tls_dtor(void *p) {
    dm_zstd_tls *t = (dm_zstd_tls *)p;
    if (t_zstd_fast == t) t_zstd_fast = NULL;
    if (!t) return;
    if (t->dctx) ZSTD_freeDCtx(t->dctx);
    free(t->cbuf);
    free(t->spare_blk);
    free(t);
}
static void dm_zstd_key_init(void) {
    g_dm_zstd_key_ok = (pthread_key_create(&g_dm_zstd_key, dm_zstd_tls_dtor) == 0);
}
static inline dm_zstd_tls *dm_zstd_tls_get(void) {
    dm_zstd_tls *t = t_zstd_fast;
    if (__builtin_expect(t != NULL, 1)) return t;
    pthread_once(&g_dm_zstd_once, dm_zstd_key_init);
    if (!g_dm_zstd_key_ok) return NULL;
    t = (dm_zstd_tls *)pthread_getspecific(g_dm_zstd_key);
    if (!t) {
        t = (dm_zstd_tls *)calloc(1, sizeof *t);
        if (t && pthread_setspecific(g_dm_zstd_key, t) != 0) {
            free(t);
            return NULL;
        }
    }
    t_zstd_fast = t;
    return t;
}
static inline ZSTD_DCtx *dm_zstd_dctx(void) {
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (!t) return NULL;
    if (!t->dctx) t->dctx = ZSTD_createDCtx();
    return t->dctx;
}
static inline uint8_t *dm_zstd_scratch(size_t need, int *owned_out) {
    size_t req = need ? need : 1;
    if (req <= (size_t)DM_ZSTD_SCRATCH_MAX) {
        dm_zstd_tls *t = dm_zstd_tls_get();
        if (t) {
            if (t->cbuf_cap < req) {
                uint8_t *nb = (uint8_t *)realloc(t->cbuf, req);
                if (!nb) {
                    if (owned_out) *owned_out = 1;
                    return (uint8_t *)malloc(req);
                }
                t->cbuf = nb;
                t->cbuf_cap = req;
            }
            if (owned_out) *owned_out = 0;
            return t->cbuf;
        }
    }
    if (owned_out) *owned_out = 1;
    return (uint8_t *)malloc(req);
}
static inline uint8_t *dm_zstd_take_blk(uint32_t need, uint32_t *cap_out) {
    uint32_t req = need ? need : 1;
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (t && t->spare_blk && t->spare_cap >= req) {
        uint8_t *p = t->spare_blk;
        if (cap_out) *cap_out = t->spare_cap;
        t->spare_blk = NULL;
        t->spare_cap = 0;
        return p;
    }
    uint8_t *p = (uint8_t *)malloc(req);
    if (cap_out) *cap_out = p ? req : 0;
    return p;
}
static inline void dm_zstd_give_blk(uint8_t *p, uint32_t cap) {
    if (!p) return;
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (t && cap > 0 && cap <= (uint32_t)DM_ZSTD_SPARE_BLK_MAX && (!t->spare_blk || cap > t->spare_cap)) {
        free(t->spare_blk);
        t->spare_blk = p;
        t->spare_cap = cap;
        return;
    }
    free(p);
}
static inline size_t dm_zstd_decompress(void *dst, size_t dst_cap, const void *src, size_t src_sz, const ZSTD_DDict *ddict) {
    ZSTD_DCtx *ctx = dm_zstd_dctx();
    size_t r;
    if (ctx) {
        r = ddict ? ZSTD_decompress_usingDDict(ctx, dst, dst_cap, src, src_sz, ddict)
                  : ZSTD_decompressDCtx(ctx, dst, dst_cap, src, src_sz);
    } else {
        if (ddict) return (size_t)-1;
        r = ZSTD_decompress(dst, dst_cap, src, src_sz);
    }
    return ZSTD_isError(r) ? (size_t)-1 : r;
}
static inline void dm_zstd_dctx_reset(ZSTD_DCtx *ctx) {
    if (ctx) (void)ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters);
}
static inline int dm_zstd_stream_begin(ZSTD_DCtx *ctx, const ZSTD_DDict *ddict) {
    if (!ctx) return 0;
    if (ZSTD_isError(ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters))) return 0;
    if (ddict && ZSTD_isError(ZSTD_DCtx_refDDict(ctx, ddict))) {
        (void)ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters);
        return 0;
    }
    return 1;
}
static inline ZSTD_DDict *dm_zstd_ddict_create(const void *buf, size_t sz) {
    return (buf && sz) ? ZSTD_createDDict(buf, sz) : NULL;
}
static inline void dm_zstd_ddict_free(ZSTD_DDict *d) {
    if (d) ZSTD_freeDDict(d);
}
#endif
