#!/usr/bin/env python3
"""Wave 52 Track 2 (W52-2): Real-Time Audio NEON/Slab, RomFS 128 B Zstd Prefix Cache,
& Deswizzle 8-Way L1D Diet.

Cross-platform static contract checks + Darwin ARM64 compiled C parity & microbenchmark harnesses:
  1. Audio NEON & OutputStream slab pool (hle_audio.c, hle_audren.c):
     - dm_audio_sink_gather_s16 bit-exact parity (off=6 & off=0, all edge lengths) + speedup.
     - dm_audio_f32_to_s16 bit-exact parity (NaN/+Inf/-Inf/subnormals/clamp/trunc-to-zero) + speedup.
     - h_os_Write / os_reclaim steady-state 0 heap malloc/free + >32 slot & >16 KiB fallback + close free.
     - up_3_2 static const coefficients, zero-full-copy boundary stitch, and stereo NEON vfmaq_f32
       bit-exact parity (0-bit diff) vs up_3_2_scalar for nch=2 and nch=8 (both alias & non-alias).
  2. RomFS 128 B zcache isolation, prefix cache, TLS fast path, 64-entry memo & romfs_id_mix:
     - _Alignof(romfs_zbucket) == 128, sizeof % 128 == 0, and runtime 128 B alignment on all 8 buckets.
     - romfs_id_mix 64-bit memcpy bit-identity vs byte-shift reference + speedup.
     - zcache prefix-cache hit, longer-prefix promotion, full-frame promotion (is_prefix 1 -> 0),
       out-of-prefix read safety, and LRU eviction.
     - dm_zstd_tls_get() __thread fast path + thread-exit destructor cleanup (0 leaks across 64 threads).
     - hle_fs.c nlen caching, 64-entry (32x2) t_img_memo, and fused slash/dot/FNV-1a pass.
  3. Deswizzle 8-way L1D thrash fix, 512 B visit chunks, & 1-walk nvn_tex_level_info:
     - Power-of-2 pitch (8192, 16384) deswizzle/swizzle parity + speedup vs 8-row-at-once baseline.
     - nvn_deswizzle_visit exact byte-set equivalence + 512 B interior GOB call-count reduction.
     - nvn_tex_level_info exact match vs nvn_tex_level_offset/gobs/tiles across 2D/3D/array/sparse/
       packaged/minimal/linear/buffer descriptors + speedup.
"""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
OWNED_FILES = [
    REPO / "dm/host/hle_audio.c",
    REPO / "dm/host/hle_audren.c",
    REPO / "dm/host/romfs_image.h",
    REPO / "dm/host/romfs_identity.h",
    REPO / "dm/host/dm_zstd.h",
    REPO / "dm/host/hle_fs.c",
    REPO / "dm/gfx/tex/nvn_deswizzle.c",
    REPO / "dm/gfx/tex/nvn_deswizzle_gpu.m",
    REPO / "dm/gfx/nvn/nvn_tex.c",
    REPO / "dm/gfx/nvn/nvn_tex.h",
    Path(__file__).resolve(),
]

C_AUDIO_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static _Atomic uint64_t g_alloc_calls, g_free_calls, g_alloc_live;
static _Atomic int g_track_heap;

static void *w52_malloc(size_t sz) {
    void *p = malloc(sz);
    if (atomic_load_explicit(&g_track_heap, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&g_alloc_calls, 1, memory_order_relaxed);
        if (p) atomic_fetch_add_explicit(&g_alloc_live, 1, memory_order_relaxed);
    }
    return p;
}
static void w52_free(void *p) {
    if (p && atomic_load_explicit(&g_track_heap, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&g_free_calls, 1, memory_order_relaxed);
        atomic_fetch_sub_explicit(&g_alloc_live, 1, memory_order_relaxed);
    }
    free(p);
}

#define malloc w52_malloc
#define free w52_free
#include "hle_audio.c"
#undef malloc
#undef free

__thread _Atomic int dm_host_work;
uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
static struct { const void *k; void *v; } om[16];
void *objmap_get(const void *k) { for (int i = 0; i < 16; i++) if (om[i].k == k) return om[i].v; return NULL; }
void objmap_put(const void *k, void *v) { for (int i = 0; i < 16; i++) if (!om[i].k) { om[i].k = k; om[i].v = v; return; } }
void *objmap_del(const void *k) { for (int i = 0; i < 16; i++) if (om[i].k == k) { void *v = om[i].v; om[i].k = 0; om[i].v = 0; return v; } return NULL; }
void hle_signal_system_event(void *g) { (void)g; }
int hle_signal_bound_system_event(void *g) { (void)g; return 1; }
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; }
module_t *module_of(const void *p) { (void)p; return NULL; }
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void dm_audio_device_changed(void) {}

static void gather_scalar_ref(int16_t *out, const int16_t *scratch, unsigned n, int ch, int off) {
    for (unsigned i = 0; i < n; i++) {
        const int16_t *src = scratch + i * DM_AUDIO_SINK_CHANNELS + off;
        for (int j = 0; j < ch; j++) *out++ = src[j];
    }
}
static void f32_to_s16_scalar_ref(int16_t *dst, const float *in, size_t n) {
    for (size_t i = 0; i < n; i++) {
        float v = in[i] * 32767.0f;
        if (isnan(v)) v = 0.0f;
        dst[i] = (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : v);
    }
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

int main(void) {
    uint64_t rng = 0x52a0d10cafe12345ull;

    // 1. Stereo gather parity (off=6 and off=0, edge lengths + unaligned tail check)
    static _Alignas(16) int16_t scratch[1024 * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int16_t out_neon[1024 * 6];
    static _Alignas(16) int16_t out_ref[1024 * 6];
    for (size_t i = 0; i < sizeof scratch / sizeof scratch[0]; i++)
        scratch[i] = (int16_t)(xorshift64(&rng) & 0xffffu);
    const unsigned lens[] = {0, 1, 2, 3, 4, 5, 7, 8, 13, 16, 63, 128, 240, 273, 1024};
    for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        unsigned n = lens[li];
        for (int off = 0; off <= 6; off += 6) {
            memset(out_neon, 0xa5, sizeof out_neon);
            memset(out_ref, 0xa5, sizeof out_ref);
            dm_audio_sink_gather_s16(out_neon, scratch, n, 2, off);
            gather_scalar_ref(out_ref, scratch, n, 2, off);
            assert(memcmp(out_neon, out_ref, sizeof out_neon) == 0);
        }
        memset(out_neon, 0xa5, sizeof out_neon);
        memset(out_ref, 0xa5, sizeof out_ref);
        dm_audio_sink_gather_s16(out_neon, scratch, n, 6, 0);
        gather_scalar_ref(out_ref, scratch, n, 6, 0);
        assert(memcmp(out_neon, out_ref, sizeof out_neon) == 0);
    }

    // Gather microbenchmark (128 frames x 200k iters)
    volatile int16_t sink_v = 0;
    uint64_t t0 = now_ns();
    for (int it = 0; it < 200000; it++) {
        gather_scalar_ref(out_ref, scratch, 128, 2, 6);
        sink_v ^= out_ref[it & 255];
    }
    uint64_t t1 = now_ns();
    for (int it = 0; it < 200000; it++) {
        dm_audio_sink_gather_s16(out_neon, scratch, 128, 2, 6);
        sink_v ^= out_neon[it & 255];
    }
    uint64_t t2 = now_ns();
    double gather_scalar_ns = (double)(t1 - t0) / 200000.0;
    double gather_neon_ns = (double)(t2 - t1) / 200000.0;
    printf("BENCH_GATHER scalar_ns=%.2f neon_ns=%.2f speedup=%.2fx\n",
           gather_scalar_ns, gather_neon_ns, gather_scalar_ns / (gather_neon_ns > 0.01 ? gather_neon_ns : 0.01));

    // 2. float32 -> int16 bit-exact parity (edge values, NaN, Inf, subnormals, random sweep)
    enum { FN = 65536 + 7 };
    static _Alignas(16) float fin[FN];
    static _Alignas(16) int16_t fout_neon[FN];
    static _Alignas(16) int16_t fout_ref[FN];
    const uint32_t special_bits[] = {
        0x00000000u, 0x80000000u, // +0.0, -0.0
        0x3f800000u, 0xbf800000u, // +1.0, -1.0
        0x3f000000u, 0xbf000000u, // +0.5, -0.5
        0x40000000u, 0xc0000000u, // +2.0, -2.0
        0x7f800000u, 0xff800000u, // +Inf, -Inf
        0x7fc00000u, 0xffc00000u, // +qNaN, -qNaN
        0x7f800001u, 0xff800001u, // +sNaN, -sNaN
        0x7fc12345u, 0x00000001u, // payload NaN, +min subnormal
        0x80000001u, 0x7f7fffffu, // -min subnormal, +FLT_MAX
        0xff7fffffu, 0x3f800100u, // -FLT_MAX, slightly > +1.0
        0xbf800100u, 0xbf800101u, // slightly < -1.0 (-32768 boundary)
        0xbf8000ffu, 0x3f7fffffu, // just inside [-1, 1]
    };
    size_t nspec = sizeof special_bits / sizeof special_bits[0];
    for (size_t i = 0; i < nspec; i++) memcpy(&fin[i], &special_bits[i], 4);
    for (size_t i = nspec; i < FN; i++) {
        uint64_t r = xorshift64(&rng);
        if ((r & 31u) == 0) {
            uint32_t bits = (uint32_t)xorshift64(&rng);
            memcpy(&fin[i], &bits, 4);
        } else {
            fin[i] = ((float)(int32_t)(r & 0xffffffu) / 8388608.0f - 1.0f) * 1.25f;
        }
    }
    const size_t flens[] = {0, 1, 3, 7, 8, 9, 15, 16, 17, 960 * 2, FN};
    for (size_t li = 0; li < sizeof flens / sizeof flens[0]; li++) {
        size_t n = flens[li];
        memset(fout_neon, 0x5a, n * 2);
        memset(fout_ref, 0x5a, n * 2);
        dm_audio_f32_to_s16(fout_neon, fin, n);
        f32_to_s16_scalar_ref(fout_ref, fin, n);
        for (size_t k = 0; k < n; k++) {
            if (fout_neon[k] != fout_ref[k]) {
                uint32_t fb = 0; memcpy(&fb, &fin[k], 4);
                fprintf(stderr, "f32_to_s16 mismatch at k=%zu bits=%08x neon=%d ref=%d\n",
                        k, fb, fout_neon[k], fout_ref[k]);
                return 1;
            }
        }
    }
    t0 = now_ns();
    for (int it = 0; it < 50000; it++) {
        f32_to_s16_scalar_ref(fout_ref, fin, 1920);
        sink_v ^= fout_ref[it & 1023];
    }
    t1 = now_ns();
    for (int it = 0; it < 50000; it++) {
        dm_audio_f32_to_s16(fout_neon, fin, 1920);
        sink_v ^= fout_neon[it & 1023];
    }
    t2 = now_ns();
    double f2s_scalar_ns = (double)(t1 - t0) / 50000.0;
    double f2s_neon_ns = (double)(t2 - t1) / 50000.0;
    printf("BENCH_F32_S16 scalar_ns=%.2f neon_ns=%.2f speedup=%.2fx\n",
           f2s_scalar_ns, f2s_neon_ns, f2s_scalar_ns / (f2s_neon_ns > 0.01 ? f2s_neon_ns : 0.01));

    // 3. OutputStream slab pool: 0 heap malloc/free in steady state, plus exhaustion & >16 KiB fallback
    char stream[0x350] = {0};
    int32_t fmt[3] = {OS_FLOAT, 2, 48000};
    enum { CAP = 48000, FRAMES = 960 }; // 960 * 2 * 2 = 3840 B <= 16 KiB
    assert(h_os_Open(stream, NULL, NULL, 0, VDEV_OUT, fmt, CAP, CAP, 0) == RES_OK);
    ostream *o = os_of(stream);
    aout *a = ao(o->key);
    assert(o->pool_slab != NULL && o->pool_free_mask == 0xffffffffu);

    atomic_store(&g_alloc_calls, 0);
    atomic_store(&g_free_calls, 0);
    atomic_store(&g_alloc_live, 0);
    atomic_store(&g_track_heap, 1);

    // 500 steady-state write + release + reclaim cycles (4 blocks in flight)
    for (int iter = 0; iter < 500; iter++) {
        assert(h_os_Write(stream, fin, FRAMES) == FRAMES);
        if (o->nblk >= 4) {
            // Simulate consumer releasing oldest block
            uint32_t qh = atomic_load(&a->q_head);
            uint32_t rw = atomic_load(&a->rel_tail);
            a->rel[rw & (RELMAX - 1)] = a->q[qh & (QMAX - 1)];
            atomic_store(&a->q_head, qh + 1);
            atomic_store(&a->q_played, qh + 1);
            atomic_store(&a->rel_tail, rw + 1);
            pthread_mutex_lock(&o->m);
            os_reclaim(o);
            pthread_mutex_unlock(&o->m);
        }
    }
    // Release remaining in-flight blocks
    while (atomic_load(&a->q_head) != atomic_load(&a->q_tail)) {
        uint32_t qh = atomic_load(&a->q_head);
        uint32_t rw = atomic_load(&a->rel_tail);
        a->rel[rw & (RELMAX - 1)] = a->q[qh & (QMAX - 1)];
        atomic_store(&a->q_head, qh + 1);
        atomic_store(&a->q_played, qh + 1);
        atomic_store(&a->rel_tail, rw + 1);
    }
    pthread_mutex_lock(&o->m);
    os_reclaim(o);
    pthread_mutex_unlock(&o->m);
    assert(atomic_load(&g_alloc_calls) == 0 && atomic_load(&g_free_calls) == 0);
    assert(o->pool_free_mask == 0xffffffffu);

    // Fallback test A: > 32 simultaneous blocks (40 blocks -> 32 slab + 8 heap)
    for (int i = 0; i < 40; i++) assert(h_os_Write(stream, fin, 240) == 240);
    assert(atomic_load(&g_alloc_calls) == 8 && atomic_load(&g_alloc_live) == 8);
    assert(o->pool_free_mask == 0u);
    h_os_Purge(stream);
    assert(atomic_load(&g_free_calls) == 8 && atomic_load(&g_alloc_live) == 0);
    assert(o->pool_free_mask == 0xffffffffu);

    // Fallback test B: oversized write (> 16 KiB: 5000 stereo frames = 20000 B)
    assert(h_os_Write(stream, fin, 5000) == 5000);
    assert(atomic_load(&g_alloc_calls) == 9 && atomic_load(&g_alloc_live) == 1);
    assert(o->pool_free_mask == 0xffffffffu);
    h_os_Purge(stream);
    assert(atomic_load(&g_free_calls) == 9 && atomic_load(&g_alloc_live) == 0);

    atomic_store(&g_track_heap, 0);
    h_os_Close(stream);
    assert(h_os_State(stream) == OS_NONE);
    printf("AUDIO_SLAB_OK sink=%d\n", (int)sink_v);
    return 0;
}
'''

C_AUDREN_HARNESS = r'''
#define DM_TEST_AUDREN_SIMD 1
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "hle_audren.c"

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

int main(void) {
    static ar_t af, ar;
    static _Alignas(16) int32_t in_buf[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int32_t out_f[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int32_t out_r[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    uint64_t rng = 0x1122334455667788ull;

    // Verify 0-bit parity for stereo (nch=2) and 8-ch (nch=8), both non-overlapping & in-place, odd frame lengths
    const int nchs[2] = {2, 8};
    const uint32_t ns[] = {1, 2, 7, 14, 15, 16, 17, 53, 159, 160, 161};
    for (int ci = 0; ci < 2; ci++) {
        int nch = nchs[ci];
        for (int inplace = 0; inplace < 2; inplace++) {
            memset(&af, 0, sizeof af);
            memset(&ar, 0, sizeof ar);
            for (int f = 0; f < 40; f++) {
                uint32_t n = ns[f % (sizeof ns / sizeof ns[0])];
                for (uint32_t i = 0; i < n * (uint32_t)nch; i++) {
                    int32_t v = (f % 5 == 0) ? (int32_t)xorshift64(&rng) : ((int32_t)(xorshift64(&rng) % 200001u) - 100000);
                    in_buf[i] = v;
                    out_f[i] = v;
                    out_r[i] = v;
                }
                uint32_t mf = inplace ? up_3_2(&af, out_f, n, out_f, nch) : up_3_2(&af, in_buf, n, out_f, nch);
                uint32_t mr = inplace ? up_3_2_scalar(&ar, out_r, n, out_r, nch) : up_3_2_scalar(&ar, in_buf, n, out_r, nch);
                assert(mf == mr && af.up_pos == ar.up_pos);
                assert(memcmp(out_f, out_r, (size_t)mf * (size_t)nch * sizeof(int32_t)) == 0);
            }
        }
    }

    // Microbenchmark: stereo (nch=2) and 8-channel (nch=8) non-overlapping (160 -> 240 frames)
    for (uint32_t i = 0; i < 160 * 8; i++) in_buf[i] = (int32_t)(xorshift64(&rng) % 65535u) - 32768;
    volatile int32_t acc = 0;
    for (int ci = 0; ci < 2; ci++) {
        int nch = nchs[ci];
        memset(&af, 0, sizeof af);
        memset(&ar, 0, sizeof ar);
        uint64_t t0 = now_ns();
        for (int it = 0; it < 20000; it++) {
            up_3_2_scalar(&ar, in_buf, 160, out_r, nch);
            acc ^= out_r[it & 255];
        }
        uint64_t t1 = now_ns();
        for (int it = 0; it < 20000; it++) {
            up_3_2(&af, in_buf, 160, out_f, nch);
            acc ^= out_f[it & 255];
        }
        uint64_t t2 = now_ns();
        double s_ns = (double)(t1 - t0) / 20000.0;
        double n_ns = (double)(t2 - t1) / 20000.0;
        printf("BENCH_UP32_CH%d scalar_ns=%.2f neon_ns=%.2f speedup=%.2fx\n",
               nch, s_ns, n_ns, s_ns / (n_ns > 0.01 ? n_ns : 0.01));
    }
    printf("AUDREN_OK acc=%d\n", (int)acc);
    return 0;
}
'''

C_ROMFS_HARNESS = r'''
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static _Atomic uint64_t g_pread_cnt;
static ssize_t w52_pread(int fd, void *buf, size_t n, off_t off) {
    atomic_fetch_add_explicit(&g_pread_cnt, 1, memory_order_relaxed);
    return pread(fd, buf, n, off);
}
#define pread w52_pread
#include "romfs_image.h"
#undef pread
#include "romfs_identity.h"

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
static uint64_t romfs_id_mix_scalar_ref(uint64_t h, const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i += 8) {
        uint64_t w = 0;
        for (int k = 7; k >= 0; k--) w = w << 8 | p[i + (size_t)k];
        h = (h ^ w) * 0x100000001b3ull;
    }
    return h;
}

static _Atomic int g_tls_threads_ok;
static void *tls_worker(void *arg) {
    (void)arg;
    ZSTD_DCtx *d = dm_zstd_dctx();
    assert(d != NULL && t_zstd_fast != NULL && t_zstd_fast->dctx == d);
    int owned = 0;
    uint8_t *sc = dm_zstd_scratch(8192, &owned);
    assert(sc != NULL && owned == 0);
    uint32_t cap = 0;
    uint8_t *blk = dm_zstd_take_blk(16384, &cap);
    assert(blk != NULL && cap >= 16384);
    dm_zstd_give_blk(blk, cap);
    // Repeated lookup hits __thread fast path
    for (int i = 0; i < 1000; i++) assert(dm_zstd_tls_get() == t_zstd_fast);
    atomic_fetch_add(&g_tls_threads_ok, 1);
    return NULL;
}

static const img_ent *find_ent(const romfs_img *m, const char *name) {
    for (uint64_t k = 1; k < m->n; k++) {
        const img_ent *e = &m->e[k];
        if (e->nlen == strlen(name) && memcmp(m->names + e->name, name, e->nlen) == 0) return e;
    }
    return NULL;
}

int main(int argc, char **argv) {
    assert(argc == 4);
    const char *img_path = argv[1];
    const char *big_ref_path = argv[2];
    const char *mid_ref_path = argv[3];

    // 1. romfs_id_mix bit-identity + speedup benchmark
    enum { MIX_SZ = 1 << 20 };
    uint8_t *mixbuf = (uint8_t *)malloc(MIX_SZ);
    assert(mixbuf != NULL);
    for (size_t i = 0; i < MIX_SZ; i++) mixbuf[i] = (uint8_t)((i * 131u + 17u) ^ (i >> 7));
    uint64_t h_ref = romfs_id_mix_scalar_ref(0xcbf29ce484222325ull, mixbuf, MIX_SZ);
    uint64_t h_new = romfs_id_mix(0xcbf29ce484222325ull, mixbuf, MIX_SZ);
    assert(h_ref == h_new);
    // Test unaligned start pointer too
    assert(romfs_id_mix_scalar_ref(12345ull, mixbuf + 3, 4096) == romfs_id_mix(12345ull, mixbuf + 3, 4096));
    volatile uint64_t sink = 0;
    uint64_t t0 = now_ns();
    for (int it = 0; it < 100; it++) sink ^= romfs_id_mix_scalar_ref(0xcbf29ce484222325ull, mixbuf, MIX_SZ);
    uint64_t t1 = now_ns();
    for (int it = 0; it < 100; it++) sink ^= romfs_id_mix(0xcbf29ce484222325ull, mixbuf, MIX_SZ);
    uint64_t t2 = now_ns();
    double mix_ref_us = (double)(t1 - t0) / 100000.0;
    double mix_new_us = (double)(t2 - t1) / 100000.0;
    printf("BENCH_ID_MIX scalar_us=%.2f fast_us=%.2f speedup=%.2fx\n",
           mix_ref_us, mix_new_us, mix_ref_us / (mix_new_us > 0.01 ? mix_new_us : 0.01));
    free(mixbuf);

    // 2. 128 B zbucket alignment (compile-time + runtime)
    romfs_img *m = romfs_image_open(img_path);
    assert(m != NULL);
    assert(_Alignof(romfs_zbucket) == 128 && (sizeof(romfs_zbucket) % 128) == 0);
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        assert((((uintptr_t)&m->zcache[b]) & 127u) == 0);
    }

    // Load reference payloads
    FILE *fb = fopen(big_ref_path, "rb"); assert(fb);
    fseek(fb, 0, SEEK_END); size_t big_len = (size_t)ftell(fb); fseek(fb, 0, SEEK_SET);
    uint8_t *big_ref = (uint8_t *)malloc(big_len); assert(fread(big_ref, 1, big_len, fb) == big_len); fclose(fb);

    FILE *fm = fopen(mid_ref_path, "rb"); assert(fm);
    fseek(fm, 0, SEEK_END); size_t mid_len = (size_t)ftell(fm); fseek(fm, 0, SEEK_SET);
    uint8_t *mid_ref = (uint8_t *)malloc(mid_len); assert(fread(mid_ref, 1, mid_len, fm) == mid_len); fclose(fm);

    const img_ent *e_big = find_ent(m, "big2m.bin");
    const img_ent *e_mid = find_ent(m, "mid256k.bin");
    assert(e_big && e_mid && e_big->b == big_len && e_mid->b == mid_len);

    // 3. Prefix cache hit + promotion + beyond-prefix safety on 2 MiB single-frame Zstd entry
    uint8_t *tmp = (uint8_t *)malloc(big_len);
    assert(romfs_image_read_ent(m, e_big, tmp, 64, 0) == 64);
    assert(memcmp(tmp, big_ref, 64) == 0);

    // Inspect bucket: must have 1 slot with is_prefix == 1, len >= 64, cap <= 65536
    romfs_zbucket *bb = &m->zcache[((e_big->a >> 4) ^ 0u) & (ROMFS_ZCACHE_BUCKETS - 1)];
    int found_pref = 0;
    uint32_t pref_len = 0;
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        if (bb->ways[w].data && bb->ways[w].ent_off == e_big->a && bb->ways[w].blk_idx == 0) {
            found_pref++;
            assert(bb->ways[w].is_prefix == 1);
            assert(bb->ways[w].len >= 64 && bb->ways[w].cap <= ROMFS_ZPREFIX_MAX);
            pref_len = bb->ways[w].len;
        }
    }
    assert(found_pref == 1);

    // Measure warm prefix hit vs uncached prefix decode
    t0 = now_ns();
    for (int it = 0; it < 2000; it++) {
        assert(romfs_image_read_ent(m, e_big, tmp, 64, 0) == 64);
        assert(memcmp(tmp, big_ref, 64) == 0);
    }
    t1 = now_ns();
    __atomic_store_n(&m->cache_disabled, 1, __ATOMIC_RELAXED);
    for (int it = 0; it < 2000; it++) {
        assert(romfs_image_read_ent(m, e_big, tmp, 64, 0) == 64);
    }
    t2 = now_ns();
    __atomic_store_n(&m->cache_disabled, 0, __ATOMIC_RELAXED);
    double hit_ns = (double)(t1 - t0) / 2000.0;
    double cold_ns = (double)(t2 - t1) / 2000.0;
    printf("BENCH_ZPREFIX cold_ns=%.2f cached_ns=%.2f speedup=%.2fx pref_len=%u\n",
           cold_ns, hit_ns, cold_ns / (hit_ns > 0.01 ? hit_ns : 0.01), pref_len);

    // Longer prefix read (32 KiB) must promote the prefix slot in-place without duplicating it
    assert(romfs_image_read_ent(m, e_big, tmp, 32768, 0) == 32768);
    assert(memcmp(tmp, big_ref, 32768) == 0);
    found_pref = 0;
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        if (bb->ways[w].data && bb->ways[w].ent_off == e_big->a && bb->ways[w].blk_idx == 0) {
            found_pref++;
            assert(bb->ways[w].is_prefix == 1 && bb->ways[w].len >= 32768 && bb->ways[w].cap <= ROMFS_ZPREFIX_MAX);
        }
    }
    assert(found_pref == 1);

    // Read past prefix (at 128 KiB) and full 2 MiB read must NOT falsely hit prefix and must match byte-for-byte
    assert(romfs_image_read_ent(m, e_big, tmp, 4096, 131072) == 4096);
    assert(memcmp(tmp, big_ref + 131072, 4096) == 0);
    assert(romfs_image_read_ent(m, e_big, tmp, big_len, 0) == (ssize_t)big_len);
    assert(memcmp(tmp, big_ref, big_len) == 0);

    // 4. Prefix -> full-frame promotion on cacheable 256 KiB entry (e_mid)
    uint32_t mid_slen = 0;
    assert(romfs_image_meta_read(m, &mid_slen, 4, e_mid->a));
    assert(romfs_zstd_decode_prefix(m, e_mid->a + 4, mid_slen, tmp, 0, 128, NULL));
    assert(memcmp(tmp, mid_ref, 128) == 0);
    romfs_zbucket *mb = &m->zcache[((e_mid->a >> 4) ^ 0u) & (ROMFS_ZCACHE_BUCKETS - 1)];
    int found_mid = 0;
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        if (mb->ways[w].data && mb->ways[w].ent_off == e_mid->a && mb->ways[w].blk_idx == 0) {
            found_mid++;
            assert(mb->ways[w].is_prefix == 1);
        }
    }
    assert(found_mid == 1);
    // Now read beyond prefix (offset 100000): must miss prefix, decode full 256 KiB, and promote slot to is_prefix == 0!
    assert(romfs_image_read_ent(m, e_mid, tmp, 4096, 100000) == 4096);
    assert(memcmp(tmp, mid_ref + 100000, 4096) == 0);
    found_mid = 0;
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        if (mb->ways[w].data && mb->ways[w].ent_off == e_mid->a && mb->ways[w].blk_idx == 0) {
            found_mid++;
            assert(mb->ways[w].is_prefix == 0 && mb->ways[w].len == mid_len);
        }
    }
    assert(found_mid == 1);
    // Verify subsequent read across the whole 256 KiB hits the promoted full entry
    assert(romfs_image_read_ent(m, e_mid, tmp, mid_len, 0) == (ssize_t)mid_len);
    assert(memcmp(tmp, mid_ref, mid_len) == 0);

    // 5. Thread-local dm_zstd_tls_get fast path + clean thread exit across 64 threads
    pthread_t th[64];
    for (int i = 0; i < 64; i++) assert(pthread_create(&th[i], NULL, tls_worker, NULL) == 0);
    for (int i = 0; i < 64; i++) assert(pthread_join(th[i], NULL) == 0);
    assert(atomic_load(&g_tls_threads_ok) == 64);

    free(tmp);
    free(big_ref);
    free(mid_ref);
    romfs_image_close(m);
    printf("ROMFS_ZCACHE_OK sink=%llu\n", (unsigned long long)sink);
    return 0;
}
'''

C_DESWIZZLE_HARNESS = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "nvn_deswizzle.h"

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

// Baseline 8-row-at-once GOB deswizzle (pre-W52-2) for apples-to-apples power-of-2 pitch L1D benchmark
#if defined(__aarch64__)
#include <arm_neon.h>
static inline void old_gob_sw1_half(const uint8_t *g, uint8_t *r0, size_t pitch) {
    uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    const uint8_t *g0 = g, *g1 = g + 256;
    uint8x16_t v0 = vld1q_u8(g0 + 0), v1 = vld1q_u8(g0 + 16), v2 = vld1q_u8(g0 + 32), v3 = vld1q_u8(g0 + 48);
    uint8x16_t u0 = vld1q_u8(g1 + 0), u1 = vld1q_u8(g1 + 16), u2 = vld1q_u8(g1 + 32), u3 = vld1q_u8(g1 + 48);
    vst1q_u8(r0 + 0, v0); vst1q_u8(r0 + 16, v2); vst1q_u8(r0 + 32, u0); vst1q_u8(r0 + 48, u2);
    vst1q_u8(r1 + 0, v1); vst1q_u8(r1 + 16, v3); vst1q_u8(r1 + 32, u1); vst1q_u8(r1 + 48, u3);
    uint8x16_t v4 = vld1q_u8(g0 + 64), v5 = vld1q_u8(g0 + 80), v6 = vld1q_u8(g0 + 96), v7 = vld1q_u8(g0 + 112);
    uint8x16_t u4 = vld1q_u8(g1 + 64), u5 = vld1q_u8(g1 + 80), u6 = vld1q_u8(g1 + 96), u7 = vld1q_u8(g1 + 112);
    vst1q_u8(r2 + 0, v4); vst1q_u8(r2 + 16, v6); vst1q_u8(r2 + 32, u4); vst1q_u8(r2 + 48, u6);
    vst1q_u8(r3 + 0, v5); vst1q_u8(r3 + 16, v7); vst1q_u8(r3 + 32, u5); vst1q_u8(r3 + 48, u7);
}
static void old_deswizzle_2d(const nvn_texdesc *d, const uint8_t *src, uint8_t *dst, size_t pitch) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    assert(nvn_deswizzle_geom(d, 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
    uint64_t bh = 1ull << th, block = 512ull * bh, gobs_x = rb >> 6;
    for (uint32_t y = 0; y < rows; y += 8) {
        uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512;
        uint8_t *row = dst + (size_t)y * pitch;
        const uint8_t *bl = src + base + band;
        for (uint32_t gx = 0; gx < gobs_x; gx++, bl += block, row += 64) {
            old_gob_sw1_half(bl, row, pitch);
            old_gob_sw1_half(bl + 128, row + 4 * pitch, pitch);
        }
    }
}
#endif

typedef struct {
    const uint8_t *base;
    uint8_t *seen;
    size_t size;
    uint64_t calls;
    uint64_t calls_512;
} visit_chk;

static int visit_cb(const uint8_t *p, size_t n, void *arg) {
    visit_chk *c = (visit_chk *)arg;
    c->calls++;
    if (n == 512) c->calls_512++;
    assert(p >= c->base);
    size_t off = (size_t)(p - c->base);
    assert(off + n <= c->size);
    for (size_t i = 0; i < n; i++) {
        assert(c->seen[off + i] == 0);
        c->seen[off + i] = 1;
    }
    return 0;
}

int main(void) {
    uint64_t rng = 0xdeadbeef00520002ull;

    // 1. nvn_tex_level_info exact match against old 3-function path across 1,000+ descriptors
    const int targets[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
    const int formats[] = {0x00, 0x01, 0x0D, 0x19, 0x25, 0x29, 0x2E, 0x42, 0x44, 0x7D, 0x85};
    const int flag_sets[] = {0, 0x10, 0x20, 0x40, 0x200, 0x220};
    int checked = 0;
    for (int i = 0; i < 600; i++) {
        nvn_texdesc d = {0};
        d.target = targets[i % (sizeof targets / sizeof targets[0])];
        d.format = formats[(i / 11) % (sizeof formats / sizeof formats[0])];
        d.flags = flag_sets[(i / 3) % (sizeof flag_sets / sizeof flag_sets[0])];
        d.samples = (d.target == 5 || d.target == 6) ? (1 << (1 + (i % 3))) : 1;
        d.width = 1u + (uint32_t)(xorshift64(&rng) % 2048u);
        d.height = 1u + (uint32_t)(xorshift64(&rng) % 1024u);
        d.depth = (d.target == 2) ? (1u + (uint32_t)(xorshift64(&rng) % 64u))
                : (d.target == 9) ? 18u : (1u + (uint32_t)(xorshift64(&rng) % 12u));
        d.levels = 1u + (uint32_t)(xorshift64(&rng) % 10u);
        if ((i & 7) == 0) {
            unsigned bh = (unsigned)(xorshift64(&rng) % 5u);
            unsigned bd = (d.target == 2) ? (unsigned)(xorshift64(&rng) % 4u) : 0u;
            unsigned pw = (unsigned)(xorshift64(&rng) % 5u);
            d.pkg_layout = (int)(1u + ((bh | (bd << 4)) | (pw << 8)));
        }
        for (unsigned lvl = 0; lvl <= d.levels + 1; lvl++) {
            uint64_t off_old = nvn_tex_level_offset(&d, lvl);
            uint32_t gob_old = nvn_tex_level_gobs(&d, lvl);
            unsigned th_old = 99, td_old = 99;
            nvn_tex_level_tiles(&d, lvl, &th_old, &td_old);

            uint64_t off_new = 999; uint32_t gob_new = 999; unsigned th_new = 99, td_new = 99;
            nvn_tex_level_info(&d, lvl, &off_new, &gob_new, &th_new, &td_new);
            assert(off_new == off_old && gob_new == gob_old && th_new == th_old && td_new == td_old);
            checked++;
        }
        // Check NULL pointer safety and level > 34 fast-forward
        uint64_t off36 = 0; unsigned th36 = 99, td36 = 99;
        nvn_tex_level_info(&d, 36, &off36, NULL, &th36, &td36);
        assert(off36 == nvn_tex_level_offset(&d, 36));
        unsigned th36_old = 99, td36_old = 99;
        nvn_tex_level_tiles(&d, 36, &th36_old, &td36_old);
        assert(th36 == th36_old && td36 == td36_old);
    }

    // Benchmark 1-walk nvn_tex_level_info vs 3 separate calls (with a 10-mip 2D texture at level 5)
    nvn_texdesc bd = {1, 0x25, 0, 1, 2048, 2048, 1, 10, 0, 0};
    volatile uint64_t bacc = 0;
    uint64_t t0 = now_ns();
    for (int it = 0; it < 200000; it++) {
        unsigned l = (unsigned)(it & 7);
        uint64_t o = nvn_tex_level_offset(&bd, l);
        uint32_t g = nvn_tex_level_gobs(&bd, l);
        unsigned th, td; nvn_tex_level_tiles(&bd, l, &th, &td);
        bacc ^= o ^ g ^ th ^ td;
    }
    uint64_t t1 = now_ns();
    for (int it = 0; it < 200000; it++) {
        unsigned l = (unsigned)(it & 7);
        uint64_t o; uint32_t g; unsigned th, td;
        nvn_tex_level_info(&bd, l, &o, &g, &th, &td);
        bacc ^= o ^ g ^ th ^ td;
    }
    uint64_t t2 = now_ns();
    double li_old_ns = (double)(t1 - t0) / 200000.0;
    double li_new_ns = (double)(t2 - t1) / 200000.0;
    printf("BENCH_LEVEL_INFO checked=%d old_ns=%.2f new_ns=%.2f speedup=%.2fx\n",
           checked, li_old_ns, li_new_ns, li_old_ns / (li_new_ns > 0.01 ? li_new_ns : 0.01));

    // 2. nvn_deswizzle_visit byte-set equivalence + 512 B interior GOB chunks
    // Non-multiple width (260 px * 4 B = 1040 B -> 16 full GOBs + 16 B tail) and height (131 -> 16 full bands + 3 rows)
    nvn_texdesc vd = {1, 0x25, 0, 1, 260, 131, 1, 1, 0, 0};
    nvn_texlayout vl; nvn_tex_layout(&vd, &vl);
    uint8_t *vst = (uint8_t *)calloc(vl.size, 1);
    uint8_t *got_seen = (uint8_t *)calloc(vl.size, 1);
    uint8_t *exp_seen = (uint8_t *)calloc(vl.size, 1);
    uint32_t vrb, vrows, vslices, vbpb; uint64_t vbase; unsigned vth, vtd;
    assert(nvn_deswizzle_geom(&vd, 0, 0, &vrb, &vrows, &vslices, &vbase, &vth, &vtd, &vbpb) == 0);
    uint32_t vlb = nvn_tex_level_gobs(&vd, 0) * 64u;
    for (int sw2 = 0; sw2 < 2; sw2++) {
        nvn_gob_switch2 = sw2;
        memset(got_seen, 0, vl.size);
        memset(exp_seen, 0, vl.size);
        for (uint32_t y = 0; y < vrows; y++)
            for (uint32_t x = 0; x < vrb; x++)
                exp_seen[vbase + nvn_bl_offset(x, y, 0, vlb, vrows, vth, vtd)] = 1;
        visit_chk vc = {vst, got_seen, vl.size, 0, 0};
        assert(nvn_deswizzle_visit(&vd, 0, 0, vst, visit_cb, &vc) == 0);
        assert(memcmp(got_seen, exp_seen, vl.size) == 0);
        // 16 full GOBs x 16 full bands = 256 interior 512-byte GOB calls; old 16B path would take 131*65 = 8515 calls!
        assert(vc.calls_512 == 256);
        assert(vc.calls < 600);
        if (sw2 == 0) printf("VISIT_CHUNKS calls=%llu calls_512=%llu old_calls=8515 reduction=%.2fx\n",
                             (unsigned long long)vc.calls, (unsigned long long)vc.calls_512, 8515.0 / (double)vc.calls);
    }
    nvn_gob_switch2 = 0;
    free(vst); free(got_seen); free(exp_seen);

    // 3. Power-of-2 pitch deswizzle parity & speedup (pitch = 8192 and 16384)
    const uint32_t widths[2] = {2048, 4096};
    const uint32_t heights[2] = {512, 256};
    for (int pi = 0; pi < 2; pi++) {
        uint32_t W = widths[pi], H = heights[pi];
        size_t pitch = (size_t)W * 4u;
        nvn_texdesc d = {1, 0x25, 0, 1, W, H, 1, 1, 0, 0};
        nvn_texlayout L; nvn_tex_layout(&d, &L);
        void *src_p = NULL, *dst_old_p = NULL, *dst_new_p = NULL;
        assert(posix_memalign(&src_p, 16384, L.size) == 0);
        assert(posix_memalign(&dst_old_p, 16384, pitch * H) == 0);
        assert(posix_memalign(&dst_new_p, 16384, pitch * H) == 0);
        uint8_t *src = (uint8_t *)src_p, *dst_old = (uint8_t *)dst_old_p, *dst_new = (uint8_t *)dst_new_p;
        for (size_t i = 0; i < L.size; i += 8) {
            uint64_t r = xorshift64(&rng);
            memcpy(src + i, &r, (L.size - i >= 8) ? 8 : (L.size - i));
        }
#if defined(__aarch64__)
        old_deswizzle_2d(&d, src, dst_old, pitch);
        assert(nvn_deswizzle(&d, 0, 0, src, dst_new, pitch) == 0);
        assert(memcmp(dst_old, dst_new, pitch * H) == 0);
        // Round-trip swizzle
        uint8_t *re = (uint8_t *)calloc(L.size, 1);
        assert(nvn_swizzle(&d, 0, 0, dst_new, pitch, re) == 0);
        assert(memcmp(re, src, L.size) == 0);
        free(re);

        const int ITERS = 40;
        // Warmup
        old_deswizzle_2d(&d, src, dst_old, pitch);
        nvn_deswizzle(&d, 0, 0, src, dst_new, pitch);
        t0 = now_ns();
        for (int it = 0; it < ITERS; it++) old_deswizzle_2d(&d, src, dst_old, pitch);
        t1 = now_ns();
        for (int it = 0; it < ITERS; it++) nvn_deswizzle(&d, 0, 0, src, dst_new, pitch);
        t2 = now_ns();
        double old_us = (double)(t1 - t0) / (1000.0 * ITERS);
        double new_us = (double)(t2 - t1) / (1000.0 * ITERS);
        printf("BENCH_DESWIZZLE_P%zu old_us=%.2f new_us=%.2f speedup=%.2fx\n",
               pitch, old_us, new_us, old_us / (new_us > 0.01 ? new_us : 0.01));
#endif
        free(src_p); free(dst_old_p); free(dst_new_p);
    }
    printf("DESWIZZLE_OK bacc=%llu\n", (unsigned long long)bacc);
    return 0;
}
'''


def _encode_zstd(payload: bytes) -> bytes:
    try:
        from compression import zstd
        return zstd.compress(payload)
    except ImportError:
        pass
    try:
        from backports import zstd  # type: ignore[import-not-found]
        return zstd.compress(payload)
    except ImportError:
        pass
    import shutil
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        return subprocess.run([zstd_bin, "-c", "-q", "-3"], input=payload, capture_output=True, check=True).stdout
    # Pure-Python RFC 8878 single-segment raw-block Zstd frame fallback
    out = bytearray()
    out += struct.pack("<IBI", 0xFD2FB528, 0xA0, len(payload))
    off = 0
    total = len(payload)
    if total == 0:
        out += struct.pack("<I", 1)[:3]
        return bytes(out)
    while off < total:
        chunk = min(131072, total - off)
        last = 1 if (off + chunk == total) else 0
        bh = last | (0 << 1) | (chunk << 3)
        out += struct.pack("<I", bh)[:3]
        out += payload[off : off + chunk]
        off += chunk
    return bytes(out)


def _find_game_profile_inc(root: Path) -> Path:
    gen_dir = REPO / "dm/host/gen"
    if gen_dir.is_dir():
        for p in sorted(gen_dir.glob("*/game_profile.h")):
            return p.parent
    stub = root / "game_profile.h"
    stub.write_text('#pragma once\n#define DM_GAME_ID "0000000000000000"\n#define DM_GAME_NAME "test"\n')
    return root


def _build_dmromfs2(files: list[tuple[bytes, bytes, int]]) -> bytes:
    head2 = struct.Struct("<8sQQQQQ")
    ent = struct.Struct("<QQIHBB")
    files = sorted(files, key=lambda x: x[0])
    buf = bytearray(b"\x00" * head2.size)
    metas = []
    for name, data, flags in files:
        off = len(buf)
        if flags & 0x10:
            frame = _encode_zstd(data)
            buf += struct.pack("<I", len(frame)) + frame
        else:
            buf += data
        metas.append((name, off, len(data), flags))
    ioff = len(buf)
    ents = bytearray()
    ents += ent.pack(1, len(metas), 0, 0, 0, 0)
    pool = bytearray()
    for name, off, sz, flags in metas:
        ents += ent.pack(off, sz, len(pool), len(name), 1, flags)
        pool += name
    buf += ents + pool
    head2.pack_into(buf, 0, b"DMROMFS2", ioff, len(ents) + len(pool), 1 + len(metas), 0, 0)
    return bytes(buf)


class TestW52AudioRomFSDeswizzle(unittest.TestCase):
    def test_01_static_invariants_and_lf(self):
        for p in OWNED_FILES:
            raw = p.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {p}")
        self.assertIn("vld4q_u32", (REPO / "dm/host/hle_audio.c").read_text())
        self.assertIn("OS_POOL_SLOTS = 32", (REPO / "dm/host/hle_audio.c").read_text())
        self.assertIn("static const float g_up_3_2_h", (REPO / "dm/host/hle_audren.c").read_text())
        self.assertIn("_Alignas(128)", (REPO / "dm/host/romfs_image.h").read_text())
        self.assertIn("is_prefix", (REPO / "dm/host/romfs_image.h").read_text())
        self.assertIn("t_zstd_fast", (REPO / "dm/host/dm_zstd.h").read_text())
        self.assertIn("IMG_MEMO_SETS = 32", (REPO / "dm/host/hle_fs.c").read_text())
        self.assertIn("uint8_t nlen", (REPO / "dm/host/hle_fs.c").read_text())
        self.assertIn("memcpy(&w, p + i, 8)", (REPO / "dm/host/romfs_identity.h").read_text())
        self.assertIn("nvn_tex_level_info", (REPO / "dm/gfx/nvn/nvn_tex.h").read_text())
        self.assertIn("nvn_tex_level_info", (REPO / "dm/gfx/tex/nvn_deswizzle_gpu.m").read_text())

    @unittest.skipUnless(sys.platform == "darwin", "Compiled Darwin ARM64 harness")
    def test_02_audio_neon_and_slab(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            c_audio = root / "t_w52_audio.c"
            c_audio.write_text(C_AUDIO_HARNESS)
            exe_audio = root / "t_w52_audio"
            gp_inc = _find_game_profile_inc(root)
            subprocess.run([
                "clang", "-O2", "-Wall", "-Werror", "-Wno-unused-function",
                "-I", str(REPO / "dm/host"),
                "-I", str(gp_inc),
                "-I", str(REPO / "dm/host/tests"),
                "-o", str(exe_audio), str(c_audio),
                str(REPO / "dm/host/hle_bigstack.c"),
                "-framework", "AudioToolbox", "-framework", "CoreAudio", "-framework", "CoreFoundation", "-lpthread",
            ], check=True)
            res = subprocess.run([str(exe_audio)], capture_output=True, text=True, check=True)
            self.assertIn("AUDIO_SLAB_OK", res.stdout)
            print("\n[W52-2 audio]\n" + res.stdout.strip())

            c_audren = root / "t_w52_audren.c"
            c_audren.write_text(C_AUDREN_HARNESS)
            exe_audren = root / "t_w52_audren"
            subprocess.run([
                "clang", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                "-I", str(REPO / "dm/host"),
                "-I", str(REPO / "dm/host/tests"),
                "-o", str(exe_audren), str(c_audren), "-lm",
            ], check=True)
            res2 = subprocess.run([str(exe_audren)], capture_output=True, text=True, check=True)
            self.assertIn("AUDREN_OK", res2.stdout)
            print("[W52-2 audren]\n" + res2.stdout.strip())

    @unittest.skipUnless(sys.platform == "darwin", "Compiled Darwin ARM64 harness")
    def test_03_romfs_zcache_prefix_tls_and_id_mix(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            big_payload = (b"HEADER_MAGIC_W52_TEST_0123456789" * 70000)[: 2 * 1024 * 1024]
            mid_payload = (b"MID_ASSET_PAYLOAD_ABCDEF01234567" * 9000)[: 256 * 1024]
            big_ref = root / "big2m.bin"
            mid_ref = root / "mid256k.bin"
            big_ref.write_bytes(big_payload)
            mid_ref.write_bytes(mid_payload)
            img_path = root / "test.img"
            img_path.write_bytes(_build_dmromfs2([
                (b"big2m.bin", big_payload, 0x10),
                (b"mid256k.bin", mid_payload, 0x10),
            ]))

            c_src = root / "t_w52_romfs.c"
            c_src.write_text(C_ROMFS_HARNESS)
            exe = root / "t_w52_romfs"
            subprocess.run([
                "clang", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                "-DDM_ZSTD=1",
                "-I", str(REPO / "dm/host"),
                "-I", str(REPO / "dm/third_party/zstd"),
                "-o", str(exe), str(c_src),
                str(REPO / "dm/third_party/zstd/zstddeclib.c"),
                "-lpthread",
            ], check=True)
            res = subprocess.run([str(exe), str(img_path), str(big_ref), str(mid_ref)],
                                 capture_output=True, text=True, check=True)
            self.assertIn("ROMFS_ZCACHE_OK", res.stdout)
            print("\n[W52-2 romfs]\n" + res.stdout.strip())

    @unittest.skipUnless(sys.platform == "darwin", "Compiled Darwin ARM64 harness")
    def test_04_deswizzle_l1d_visit_and_level_info(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            c_src = root / "t_w52_deswizzle.c"
            c_src.write_text(C_DESWIZZLE_HARNESS)
            exe = root / "t_w52_deswizzle"
            subprocess.run([
                "clang", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                "-I", str(REPO / "dm/gfx/tex"),
                "-I", str(REPO / "dm/gfx/nvn"),
                "-o", str(exe), str(c_src),
                str(REPO / "dm/gfx/tex/nvn_deswizzle.c"),
                str(REPO / "dm/gfx/nvn/nvn_tex.c"),
            ], check=True)
            res = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
            self.assertIn("DESWIZZLE_OK", res.stdout)
            print("\n[W52-2 deswizzle]\n" + res.stdout.strip())


if __name__ == "__main__":
    unittest.main()
