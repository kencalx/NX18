// Thread-local reusable ZSTD_DCtx pool and shared read-only ZSTD_DDict helpers (Meta zstd v1.5.7, dm/third_party/zstd/).
// Included by romfs_image.h and msl_image.h when compiled with -DDM_ZSTD=1.
#pragma once
#ifdef DM_ZSTD
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include "zstd.h"

static pthread_key_t g_dm_zstd_key;
static pthread_once_t g_dm_zstd_once = PTHREAD_ONCE_INIT;

static void dm_zstd_dctx_dtor(void *p) {
    if (p) ZSTD_freeDCtx((ZSTD_DCtx *)p);
}
static void dm_zstd_key_init(void) {
    pthread_key_create(&g_dm_zstd_key, dm_zstd_dctx_dtor);
}
static inline ZSTD_DCtx *dm_zstd_dctx(void) {
    pthread_once(&g_dm_zstd_once, dm_zstd_key_init);
    ZSTD_DCtx *ctx = (ZSTD_DCtx *)pthread_getspecific(g_dm_zstd_key);
    if (!ctx) {
        ctx = ZSTD_createDCtx();
        if (ctx) pthread_setspecific(g_dm_zstd_key, ctx);
    }
    return ctx;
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
static inline ZSTD_DDict *dm_zstd_ddict_create(const void *buf, size_t sz) {
    return (buf && sz) ? ZSTD_createDDict(buf, sz) : NULL;
}
static inline void dm_zstd_ddict_free(ZSTD_DDict *d) {
    if (d) ZSTD_freeDDict(d);
}
#endif
