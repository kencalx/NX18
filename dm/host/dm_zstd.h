// Thread-local reusable ZSTD_DCtx, compressed scratch buffer, and decompressed block-spare pool,
// plus shared read-only ZSTD_DDict helpers (Meta zstd v1.5.7, dm/third_party/zstd/).
// Included by romfs_image.h and msl_image.h when compiled with -DDM_ZSTD=1.
#pragma once
#ifdef DM_ZSTD
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include "zstd.h"

enum {
    DM_ZSTD_SCRATCH_MAX = 1024u * 1024u + 65536u,
    DM_ZSTD_SPARE_BLK_MAX = 1024u * 1024u,
    DM_ZSTD_SHRINK_THRESH = 512u * 1024u,
    DM_ZSTD_SHRINK_STREAK = 64u
};

// Cache-line isolated trim generation counter shared weakly across TUs (zero false sharing, zero symbol conflicts).
typedef union dm_zstd_trim_line {
    _Atomic uint32_t gen;
    char pad[128];
} dm_zstd_trim_line_t;
_Static_assert(sizeof(dm_zstd_trim_line_t) == 128, "dm_zstd_trim_line_t must fill a 128 B cache line");
_Alignas(128) dm_zstd_trim_line_t dm_zstd_trim_line_ __attribute__((weak, aligned(128), used)) = {0};

static inline uint32_t dm_zstd_trim_gen_load(void) {
    return atomic_load_explicit(&dm_zstd_trim_line_.gen, memory_order_acquire);
}
static inline uint32_t dm_zstd_bump_trim_gen(void) {
    return atomic_fetch_add_explicit(&dm_zstd_trim_line_.gen, 1u, memory_order_acq_rel) + 1u;
}

typedef struct dm_zstd_tls_s {
    ZSTD_DCtx *dctx;
    uint8_t *cbuf;
    size_t cbuf_cap;
    uint8_t *spare_blk;
    uint32_t spare_cap;
    uint32_t trim_gen;
    uint32_t small_streak;
    uint32_t blk_small_streak;
    pthread_mutex_t mu;
    _Atomic int in_use;
    _Atomic uint32_t dctx_busy;
    int registered;
    struct dm_zstd_tls_s *next;
    struct dm_zstd_tls_s *prev;
} dm_zstd_tls;
typedef dm_zstd_tls dm_zstd_tls_t;

// Cache-line isolated global registry of live per-thread dm_zstd_tls nodes so dm_fs_memory_pressure(1)
// immediately reclaims cbuf + spare_blk (~2.06 MiB/thread) from parked idle threads.
typedef union dm_zstd_reg_line {
    struct {
        pthread_mutex_t mu;
        dm_zstd_tls *head;
    } v;
    char pad[128];
} dm_zstd_reg_line_t;
_Static_assert(sizeof(dm_zstd_reg_line_t) == 128, "dm_zstd_reg_line_t must fill a 128 B cache line");
_Alignas(128) dm_zstd_reg_line_t dm_zstd_reg_line_ __attribute__((weak, aligned(128), used)) = {
    .v = { .mu = PTHREAD_MUTEX_INITIALIZER, .head = NULL }
};

static pthread_key_t g_dm_zstd_key;
static pthread_once_t g_dm_zstd_once = PTHREAD_ONCE_INIT;
static int g_dm_zstd_key_ok = 0;
static __thread dm_zstd_tls *t_zstd_fast;

static inline void dm_zstd_reg_add_(dm_zstd_tls *t) {
    pthread_mutex_lock(&dm_zstd_reg_line_.v.mu);
    t->prev = NULL;
    t->next = dm_zstd_reg_line_.v.head;
    if (dm_zstd_reg_line_.v.head) dm_zstd_reg_line_.v.head->prev = t;
    dm_zstd_reg_line_.v.head = t;
    t->registered = 1;
    pthread_mutex_unlock(&dm_zstd_reg_line_.v.mu);
}
static inline void dm_zstd_reg_del_(dm_zstd_tls *t) {
    pthread_mutex_lock(&dm_zstd_reg_line_.v.mu);
    if (t->registered) {
        if (t->prev) t->prev->next = t->next;
        else dm_zstd_reg_line_.v.head = t->next;
        if (t->next) t->next->prev = t->prev;
        t->next = t->prev = NULL;
        t->registered = 0;
    }
    pthread_mutex_unlock(&dm_zstd_reg_line_.v.mu);
}
static void dm_zstd_tls_dtor(void *p) {
    dm_zstd_tls *t = (dm_zstd_tls *)p;
    if (t_zstd_fast == t) t_zstd_fast = NULL;
    if (!t) return;
    dm_zstd_reg_del_(t);
    pthread_mutex_lock(&t->mu);
    if (t->dctx) ZSTD_freeDCtx(t->dctx);
    free(t->cbuf);
    free(t->spare_blk);
    t->dctx = NULL;
    t->cbuf = NULL;
    t->spare_blk = NULL;
    pthread_mutex_unlock(&t->mu);
    pthread_mutex_destroy(&t->mu);
    free(t);
}
static void dm_zstd_key_init(void) {
    g_dm_zstd_key_ok = (pthread_key_create(&g_dm_zstd_key, dm_zstd_tls_dtor) == 0);
}
static inline void dm_zstd_tls_release_bufs_(dm_zstd_tls *t, uint32_t gen) {
    if (!t) return;
    pthread_mutex_lock(&t->mu);
    free(t->spare_blk); t->spare_blk = NULL; t->spare_cap = 0;
    t->blk_small_streak = 0;
    int cbuf_busy = atomic_load_explicit(&t->in_use, memory_order_acquire) != 0;
    if (!cbuf_busy) {
        free(t->cbuf); t->cbuf = NULL; t->cbuf_cap = 0;
        t->small_streak = 0;
    }
    int dctx_busy = atomic_load_explicit(&t->dctx_busy, memory_order_acquire) != 0u;
    if (!dctx_busy && t->dctx) {
        ZSTD_freeDCtx(t->dctx); t->dctx = NULL;
    }
    if (!cbuf_busy && !dctx_busy) {
        t->trim_gen = gen;
    }
    pthread_mutex_unlock(&t->mu);
}
static inline void dm_zstd_tls_trim_self(void) {
    dm_zstd_tls *t = t_zstd_fast;
    if (!t && g_dm_zstd_key_ok) t = (dm_zstd_tls *)pthread_getspecific(g_dm_zstd_key);
    if (t) dm_zstd_tls_release_bufs_(t, dm_zstd_trim_gen_load());
}
static inline size_t dm_zstd_tls_trim_all(void) {
    size_t freed = 0;
    pthread_mutex_lock(&dm_zstd_reg_line_.v.mu);
    for (dm_zstd_tls *t = dm_zstd_reg_line_.v.head; t; t = t->next) {
        if (pthread_mutex_trylock(&t->mu) != 0) continue;
        if (t->spare_blk) {
            freed += (size_t)t->spare_cap;
            free(t->spare_blk);
            t->spare_blk = NULL;
            t->spare_cap = 0;
            t->blk_small_streak = 0;
        }
        if (t->cbuf && atomic_load_explicit(&t->in_use, memory_order_acquire) == 0) {
            freed += t->cbuf_cap;
            free(t->cbuf);
            t->cbuf = NULL;
            t->cbuf_cap = 0;
            t->small_streak = 0;
        }
        if (t->dctx && atomic_load_explicit(&t->dctx_busy, memory_order_acquire) == 0u) {
            ZSTD_freeDCtx(t->dctx);
            t->dctx = NULL;
            freed += 128u * 1024u;
        }
        pthread_mutex_unlock(&t->mu);
    }
    pthread_mutex_unlock(&dm_zstd_reg_line_.v.mu);
    return freed;
}
static inline void dm_zstd_scratch_release(void) {
    dm_zstd_tls *t = t_zstd_fast;
    if (t) atomic_store_explicit(&t->in_use, 0, memory_order_release);
}
static inline dm_zstd_tls *dm_zstd_tls_get(void) {
    uint32_t gen = dm_zstd_trim_gen_load();
    dm_zstd_tls *t = t_zstd_fast;
    if (__builtin_expect(t != NULL, 1)) {
        if (__builtin_expect(t->trim_gen != gen, 0)) dm_zstd_tls_release_bufs_(t, gen);
        return t;
    }
    pthread_once(&g_dm_zstd_once, dm_zstd_key_init);
    if (!g_dm_zstd_key_ok) return NULL;
    t = (dm_zstd_tls *)pthread_getspecific(g_dm_zstd_key);
    if (!t) {
        t = (dm_zstd_tls *)calloc(1, sizeof *t);
        if (t) {
            t->trim_gen = gen;
            if (pthread_mutex_init(&t->mu, NULL) != 0) {
                free(t);
                return NULL;
            }
            if (pthread_setspecific(g_dm_zstd_key, t) != 0) {
                pthread_mutex_destroy(&t->mu);
                free(t);
                return NULL;
            }
            dm_zstd_reg_add_(t);
        }
    } else if (t->trim_gen != gen) {
        dm_zstd_tls_release_bufs_(t, gen);
    }
    t_zstd_fast = t;
    return t;
}
static inline ZSTD_DCtx *dm_zstd_tls_dctx_acquire(void) {
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (!t) return NULL;
    pthread_mutex_lock(&t->mu);
    if (!t->dctx) t->dctx = ZSTD_createDCtx();
    ZSTD_DCtx *ctx = t->dctx;
    if (ctx) atomic_store_explicit(&t->dctx_busy, 1u, memory_order_release);
    pthread_mutex_unlock(&t->mu);
    return ctx;
}
static inline void dm_zstd_tls_dctx_release(void) {
    dm_zstd_tls *t = t_zstd_fast;
    if (t) atomic_store_explicit(&t->dctx_busy, 0u, memory_order_release);
}
static inline ZSTD_DCtx *dm_zstd_dctx(void) {
    return dm_zstd_tls_dctx_acquire();
}
static inline uint8_t *dm_zstd_scratch(size_t need, int *owned_out) {
    size_t req = need ? need : 1;
    if (req <= (size_t)DM_ZSTD_SCRATCH_MAX) {
        dm_zstd_tls *t = dm_zstd_tls_get();
        if (t) {
            pthread_mutex_lock(&t->mu);
            if (t->cbuf && t->cbuf_cap > (size_t)DM_ZSTD_SHRINK_THRESH) {
                if (req <= (size_t)DM_ZSTD_SHRINK_THRESH) {
                    if (++t->small_streak >= (uint32_t)DM_ZSTD_SHRINK_STREAK) {
                        free(t->cbuf);
                        t->cbuf = NULL;
                        t->cbuf_cap = 0;
                        t->small_streak = 0;
                    }
                } else {
                    t->small_streak = 0;
                }
            } else {
                t->small_streak = 0;
            }
            if (t->cbuf_cap < req) {
                uint8_t *nb = (uint8_t *)realloc(t->cbuf, req);
                if (!nb) {
                    pthread_mutex_unlock(&t->mu);
                    if (owned_out) *owned_out = 1;
                    return (uint8_t *)malloc(req);
                }
                t->cbuf = nb;
                t->cbuf_cap = req;
                t->small_streak = 0;
            }
            atomic_store_explicit(&t->in_use, 1, memory_order_release);
            uint8_t *ret = t->cbuf;
            pthread_mutex_unlock(&t->mu);
            if (owned_out) *owned_out = 0;
            return ret;
        }
    }
    if (owned_out) *owned_out = 1;
    return (uint8_t *)malloc(req);
}
static inline uint8_t *dm_zstd_take_blk(uint32_t need, uint32_t *cap_out) {
    uint32_t req = need ? need : 1;
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (t) {
        pthread_mutex_lock(&t->mu);
        if (t->spare_blk) {
            if (t->spare_cap > (uint32_t)DM_ZSTD_SHRINK_THRESH) {
                if (req <= (uint32_t)DM_ZSTD_SHRINK_THRESH) {
                    if (++t->blk_small_streak >= (uint32_t)DM_ZSTD_SHRINK_STREAK) {
                        free(t->spare_blk);
                        t->spare_blk = NULL;
                        t->spare_cap = 0;
                        t->blk_small_streak = 0;
                    }
                } else {
                    t->blk_small_streak = 0;
                }
            } else {
                t->blk_small_streak = 0;
            }
            if (t->spare_blk && t->spare_cap >= req) {
                uint8_t *p = t->spare_blk;
                if (cap_out) *cap_out = t->spare_cap;
                t->spare_blk = NULL;
                t->spare_cap = 0;
                pthread_mutex_unlock(&t->mu);
                return p;
            }
        }
        pthread_mutex_unlock(&t->mu);
    }
    uint8_t *p = (uint8_t *)malloc(req);
    if (cap_out) *cap_out = p ? req : 0;
    return p;
}
static inline void dm_zstd_give_blk(uint8_t *p, uint32_t cap) {
    if (!p) return;
    dm_zstd_tls *t = dm_zstd_tls_get();
    if (t && cap > 0 && cap <= (uint32_t)DM_ZSTD_SPARE_BLK_MAX) {
        uint8_t *old = NULL;
        pthread_mutex_lock(&t->mu);
        if (!t->spare_blk || cap > t->spare_cap) {
            old = t->spare_blk;
            t->spare_blk = p;
            t->spare_cap = cap;
            if (cap > (uint32_t)DM_ZSTD_SHRINK_THRESH) t->blk_small_streak = 0;
            p = NULL;
        }
        pthread_mutex_unlock(&t->mu);
        free(old);
        if (!p) return;
    }
    free(p);
}
static inline size_t dm_zstd_decompress(void *dst, size_t dst_cap, const void *src, size_t src_sz, const ZSTD_DDict *ddict) {
    ZSTD_DCtx *ctx = dm_zstd_tls_dctx_acquire();
    size_t r;
    if (ctx) {
        r = ddict ? ZSTD_decompress_usingDDict(ctx, dst, dst_cap, src, src_sz, ddict)
                  : ZSTD_decompressDCtx(ctx, dst, dst_cap, src, src_sz);
        dm_zstd_tls_dctx_release();
    } else {
        if (ddict) return (size_t)-1;
        r = ZSTD_decompress(dst, dst_cap, src, src_sz);
    }
    dm_zstd_scratch_release();
    return ZSTD_isError(r) ? (size_t)-1 : r;
}
static inline void dm_zstd_dctx_reset(ZSTD_DCtx *ctx) {
    if (ctx) (void)ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters);
    dm_zstd_tls_dctx_release();
    dm_zstd_scratch_release();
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
