// Wave 38 Track 1 (W38-1): Unlinked Sparse File-Backed MSL Slab Arena Footprint Diet
// Verifies msl_image_map_file() + romfs_img slab arena lifecycle, fd cap, lock-free warm
// reads (0 pread syscalls, zcache_used == 0), 8-thread concurrent cold/warm stress,
// graceful owned==1 fallbacks, and live Metal 4 MTLLibrary + TASK_VM_INFO phys_footprint
// diet across 300 distinct-HASH .metallib blobs (~42 MB total) with live GPU compute parity.
//
// Build & run (macOS 26+/27+):
//   make -C dm/gfx/tex/tests t_w38_msl_file_slab && ./dm/gfx/tex/tests/t_w38_msl_file_slab
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

// Intercept pread() inside romfs_image.h / msl_image.h to prove 0-syscall warm slab hits.
static _Atomic uint64_t g_pread_calls = 0;

static ssize_t count_pread(int fd, void *buf, size_t count, off_t off) {
    atomic_fetch_add_explicit(&g_pread_calls, 1, memory_order_relaxed);
    return pread(fd, buf, count, off);
}
#define pread count_pread

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif
#include "msl_image.h"
#undef pread

static int g_checks = 0;
static int g_fails = 0;

#define CHECK(cond, ...) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}

static int count_open_fds(void) {
    struct rlimit rl;
    int lim = 4096;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 4096u) {
        lim = (int)rl.rlim_cur;
    }
    int n = 0;
    for (int fd = 0; fd < lim; fd++) {
        if (fcntl(fd, F_GETFD) != -1) n++;
    }
    return n;
}

static uint64_t current_phys_footprint(void) {
    task_vm_info_data_t vi;
    memset(&vi, 0, sizeof vi);
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &count) != KERN_SUCCESS) return 0;
    return (uint64_t)vi.phys_footprint;
}

// ---------------------------------------------------------------------------
// Inline RFC 8878 Zstandard frame builders (Raw + RLE blocks; zero external CLI)
// ---------------------------------------------------------------------------
static void put_le24(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static void put_le64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)((v >> (i * 8)) & 0xffu);
}

static size_t zstd_write_hdr(uint8_t *dst, size_t dst_cap, uint32_t content_size) {
    if (dst_cap < 9u) return 0;
    put_le32(dst, 0xFD2FB528u);   // Zstd magic
    dst[4] = 0xA0u;               // Single_Segment=1, FCS_Field_Size=2 (4 bytes)
    put_le32(dst + 5, content_size);
    return 9u;
}

static size_t zstd_encode_raw_frame(uint8_t *dst, size_t dst_cap, const uint8_t *src, uint32_t total_len) {
    size_t pos = zstd_write_hdr(dst, dst_cap, total_len);
    if (!pos) return 0;
    uint32_t off = 0;
    while (off < total_len) {
        uint32_t chunk = (total_len - off) > 131072u ? 131072u : (total_len - off);
        uint32_t last = (off + chunk == total_len) ? 1u : 0u;
        uint32_t bh = last | (0u << 1) | (chunk << 3);
        if (pos + 3u + chunk > dst_cap) return 0;
        put_le24(dst + pos, bh);
        pos += 3u;
        memcpy(dst + pos, src + off, chunk);
        pos += chunk;
        off += chunk;
    }
    return pos;
}

static size_t zstd_encode_hybrid_frame(uint8_t *dst, size_t dst_cap, uint8_t *ref_out,
                                       uint32_t prefix_len, uint32_t total_len, uint64_t seed) {
    if (prefix_len > total_len || prefix_len > 131072u) return 0;
    for (uint32_t i = 0; i < prefix_len; i++) {
        ref_out[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
    }
    size_t pos = zstd_write_hdr(dst, dst_cap, total_len);
    if (!pos) return 0;

    uint32_t rem = total_len - prefix_len;
    if (prefix_len > 0) {
        uint32_t last = rem == 0 ? 1u : 0u;
        uint32_t bh = last | (0u << 1) | (prefix_len << 3);
        if (pos + 3u + prefix_len > dst_cap) return 0;
        put_le24(dst + pos, bh);
        pos += 3u;
        memcpy(dst + pos, ref_out, prefix_len);
        pos += prefix_len;
    }

    uint32_t cur = prefix_len;
    uint32_t stripe = 0;
    while (rem > 0) {
        uint32_t chunk = rem > 16384u ? 16384u : rem;
        rem -= chunk;
        uint8_t fill = (uint8_t)(((seed >> 48) + stripe * 37u + 13u) & 0xffu);
        memset(ref_out + cur, fill, chunk);
        cur += chunk;
        stripe++;
        uint32_t last = rem == 0 ? 1u : 0u;
        uint32_t bh = last | (1u << 1) | (chunk << 3);
        if (pos + 4u > dst_cap) return 0;
        put_le24(dst + pos, bh);
        dst[pos + 3] = fill;
        pos += 4u;
    }
    return pos;
}

// ---------------------------------------------------------------------------
// 48-entry synthetic DMROMFS2 fixture (tiny 12 B, medium 16-48 KiB, oversized 320 KiB, raw)
// ---------------------------------------------------------------------------
enum {
    FIX_N = 48,
    FIX_IDX_TINY = 0,          // 12 B compressed
    FIX_IDX_MED_START = 1,     // 1..43: 16..48 KiB compressed
    FIX_IDX_OVERSIZED = 44,    // 320 KiB compressed (> 256 KiB test slab unit)
    FIX_IDX_POST_OVER = 45,    // 32 KiB compressed after oversized rollover
    FIX_IDX_RAW_0 = 46,        // 4 KiB raw uncompressed (16-byte aligned)
    FIX_IDX_RAW_1 = 47,        // 24 KiB raw uncompressed (16-byte aligned)
    FIX_COMP_N = 46,           // [0..45] are Zstd compressed; [46..47] are raw
    MT_THREADS = 8,
    MT_ITERS = 2000
};

typedef struct {
    char name[48];
    uint8_t *ref;
    size_t len;
    uint64_t off;
    uint8_t flags;
} slab_fix_item;

typedef struct {
    char path[512];
    slab_fix_item items[FIX_N];
} slab_fixture;

static void free_slab_fixture(slab_fixture *fx) {
    if (fx->path[0]) unlink(fx->path);
    for (int i = 0; i < FIX_N; i++) {
        free(fx->items[i].ref);
        fx->items[i].ref = NULL;
    }
}

static int build_slab_fixture(slab_fixture *fx, const char *tmp_dir) {
    memset(fx, 0, sizeof *fx);
    int nw = snprintf(fx->path, sizeof fx->path, "%s/w38_fix48.img", tmp_dir);
    if (nw <= 0 || (size_t)nw >= sizeof fx->path) return 0;

    FILE *f = fopen(fx->path, "wb");
    if (!f) return 0;

    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    if (fwrite(hdr48, 1, sizeof hdr48, f) != sizeof hdr48) { fclose(f); return 0; }
    uint64_t pos = 48;

    size_t zcap = 400u * 1024u;
    uint8_t *zbuf = (uint8_t *)malloc(zcap);
    if (!zbuf) { fclose(f); return 0; }

    uint64_t seed = UINT64_C(0x38A1B2C3D4E5F607);
    for (int i = 0; i < FIX_N; i++) {
        slab_fix_item *it = &fx->items[i];
        uint32_t logical = 0;
        uint8_t flags = IMG_ENT_ZSTD;

        if (i == FIX_IDX_TINY) {
            snprintf(it->name, sizeof it->name, "e%02d_tiny.metallib", i);
            logical = 12u;
        } else if (i < FIX_IDX_OVERSIZED) {
            snprintf(it->name, sizeof it->name, "e%02d_med.metallib", i);
            // 16 KiB .. 48 KiB (mixed non-16-byte-aligned sizes too, e.g. +7/+13)
            logical = (uint32_t)(16384u + ((uint32_t)((i * 7331u) % 32768u)) + (uint32_t)(i & 15));
        } else if (i == FIX_IDX_OVERSIZED) {
            snprintf(it->name, sizeof it->name, "e%02d_oversized.metallib", i);
            logical = 320u * 1024u;
        } else if (i == FIX_IDX_POST_OVER) {
            snprintf(it->name, sizeof it->name, "e%02d_post_over.metallib", i);
            logical = 32u * 1024u + 5u;
        } else {
            snprintf(it->name, sizeof it->name, "e%02d_raw.metallib", i);
            logical = (i == FIX_IDX_RAW_0) ? 4096u : 24576u;
            flags = 0;
        }

        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail;
        it->len = logical;
        it->flags = flags;

        if (flags == 0) {
            // 16-byte align raw entries in the image
            size_t pad = (size_t)((16u - (pos & 15u)) & 15u);
            if (pad) {
                uint8_t zeros[16] = {0};
                if (fwrite(zeros, 1, pad, f) != pad) goto fail;
                pos += pad;
            }
            for (uint32_t k = 0; k < logical; k++) {
                it->ref[k] = (uint8_t)((rng_next(&seed) >> 56) ^ (k & 0xffu));
            }
            it->off = pos;
            if (fwrite(it->ref, 1, logical, f) != logical) goto fail;
            pos += logical;
        } else {
            size_t flen = 0;
            if (i == FIX_IDX_TINY) {
                for (uint32_t k = 0; k < logical; k++) it->ref[k] = (uint8_t)(0xA0u + k);
                flen = zstd_encode_raw_frame(zbuf, zcap, it->ref, logical);
            } else if (i == FIX_IDX_OVERSIZED) {
                flen = zstd_encode_hybrid_frame(zbuf, zcap, it->ref, 2048u, logical,
                                                seed ^ UINT64_C(0x1122334455667788));
            } else {
                uint32_t prefix = (uint32_t)(256u + ((uint32_t)(i * 113u) % 1024u));
                flen = zstd_encode_hybrid_frame(zbuf, zcap, it->ref, prefix, logical,
                                                seed ^ ((uint64_t)i * UINT64_C(0x9E3779B97F4A7C15)));
            }
            if (!flen) goto fail;
            it->off = pos;
            uint8_t slen_le[4];
            put_le32(slen_le, (uint32_t)flen);
            if (fwrite(slen_le, 1, 4, f) != 4 || fwrite(zbuf, 1, flen, f) != flen) goto fail;
            pos += 4u + flen;
        }
    }

    uint64_t ioff = pos;
    img_ent ents[1 + FIX_N];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = FIX_N;
    ents[0].type = 0;

    uint32_t name_off = 0;
    for (int i = 0; i < FIX_N; i++) {
        size_t nl = strlen(fx->items[i].name);
        ents[i + 1].a = fx->items[i].off;
        ents[i + 1].b = fx->items[i].len;
        ents[i + 1].name = name_off;
        ents[i + 1].nlen = (uint16_t)nl;
        ents[i + 1].type = 1;
        ents[i + 1].flags = fx->items[i].flags;
        name_off += (uint32_t)nl;
    }
    if (fwrite(ents, 1, sizeof ents, f) != sizeof ents) goto fail;
    pos += sizeof ents;
    for (int i = 0; i < FIX_N; i++) {
        size_t nl = strlen(fx->items[i].name);
        if (fwrite(fx->items[i].name, 1, nl, f) != nl) goto fail;
        pos += nl;
    }

    uint64_t isz = pos - ioff;
    memcpy(hdr48, "DMROMFS2", 8);
    put_le64(hdr48 + 8, ioff);
    put_le64(hdr48 + 16, isz);
    put_le64(hdr48 + 24, 1u + (uint64_t)FIX_N);
    put_le64(hdr48 + 32, 0);
    put_le64(hdr48 + 40, 0);
    if (fseek(f, 0, SEEK_SET) != 0 || fwrite(hdr48, 1, sizeof hdr48, f) != sizeof hdr48) goto fail;

    free(zbuf);
    return fclose(f) == 0;

fail:
    free(zbuf);
    fclose(f);
    return 0;
}

// ---------------------------------------------------------------------------
// Test 1: 48-entry rollover, 16-byte alignment, oversized slab, <= 1 open fd
// ---------------------------------------------------------------------------
static void test1_rollover_alignment_and_fds(const slab_fixture *fx) {
    int fds_before_open = count_open_fds();
    romfs_img *m = romfs_image_open(fx->path);
    CHECK(m != NULL && m->version == 2 && m->n == 1u + (uint64_t)FIX_N,
          "Test 1: romfs_image_open opened 48-entry DMROMFS2 image");
    if (!m) return;

    int fds_after_open = count_open_fds();
    CHECK(m->msl_slab_fd == -1 && m->msl_slab_n == 0 &&
          atomic_load_explicit(&m->msl_slots_ptr, memory_order_relaxed) == NULL,
          "Test 1: fresh romfs_img starts with msl_slab_fd=-1, msl_slab_n=0, msl_slots_ptr=NULL");
    CHECK(fds_after_open - fds_before_open == 1,
          "Test 1: romfs_image_open opened exactly 1 fd (delta=%d)", fds_after_open - fds_before_open);

    m->msl_slab_unit = 256u * 1024u;   // force multi-slab rollover across ~1.5 MiB

    int all_ok = 1, align_ok = 1, comp_slab_ok = 1, raw_mmap_ok = 1, over_ok = 0;
    const void *first_ptr0 = NULL;
    for (int i = 0; i < FIX_N; i++) {
        const slab_fix_item *it = &fx->items[i];
        const img_ent *x = msl_image_find(m, it->name);
        msl_map f;
        memset(&f, 0, sizeof f);
        if (!x || !msl_image_map_file(m, x, &f)) { all_ok = 0; break; }
        if (((uintptr_t)f.data % 16u) != 0) align_ok = 0;
        if (f.size != it->len || memcmp(f.data, it->ref, it->len) != 0) all_ok = 0;
        if (it->flags & IMG_ENT_COMP_MASK) {
            if (f.owned != 0 || f.base_len != 0) comp_slab_ok = 0;
            if (i == FIX_IDX_TINY) first_ptr0 = f.data;
            if (i == FIX_IDX_OVERSIZED && f.size == 320u * 1024u && memcmp(f.data, it->ref, it->len) == 0) over_ok = 1;
        } else {
            if (f.owned != 0 || f.base_len < f.size) raw_mmap_ok = 0;
        }
        msl_map_free(&f);
    }

    int fds_after_loads = count_open_fds();
    int found_over_slab = 0;
    for (uint32_t s = 0; s < m->msl_slab_n; s++) {
        if (m->msl_slab_lens[s] >= 320u * 1024u) found_over_slab = 1;
    }

    CHECK(all_ok, "Test 1: all 48 entries loaded via msl_image_map_file match byte-for-byte");
    CHECK(align_ok, "Test 1: every mapped f.data is 16-byte aligned (incl. 12 B tiny + odd sizes)");
    CHECK(comp_slab_ok, "Test 1: all 46 compressed entries returned persistent slab slices (owned==0, base_len==0)");
    CHECK(raw_mmap_ok, "Test 1: raw uncompressed entries delegated to mmap (owned==0, base_len>=size)");
    CHECK(over_ok && found_over_slab, "Test 1: oversized 320 KiB entry (> 256 KiB unit) allocated dedicated slab and matched byte-exact");
    CHECK(m->msl_slab_n >= 4u, "Test 1: rolled over across multiple slabs (msl_slab_n=%u >= 4)", m->msl_slab_n);
    CHECK(fds_after_loads - fds_after_open <= 1,
          "Test 1: open fd delta across %u slabs is <= 1 (delta=%d)",
          m->msl_slab_n, fds_after_loads - fds_after_open);

    // Verify msl_map_free on slab slice was a true no-op (persistent mapping still valid and identical)
    const img_ent *x0 = msl_image_find(m, fx->items[FIX_IDX_TINY].name);
    msl_map f0;
    memset(&f0, 0, sizeof f0);
    CHECK(x0 && msl_image_map_file(m, x0, &f0) && f0.data == first_ptr0 &&
          memcmp(f0.data, fx->items[FIX_IDX_TINY].ref, fx->items[FIX_IDX_TINY].len) == 0,
          "Test 1: msl_map_free on slab slice left slab mapped and warm hit returned identical pointer");
    msl_map_free(&f0);

    romfs_image_close(m);
    int fds_after_close = count_open_fds();
    CHECK(fds_after_close == fds_before_open,
          "Test 1: open fd count returned to +0 after romfs_image_close (before=%d after=%d)",
          fds_before_open, fds_after_close);
}

// ---------------------------------------------------------------------------
// Test 2: Warm lock-free cache (4,000 random reads -> 0 pread syscalls, zcache_used == 0)
// ---------------------------------------------------------------------------
static void test2_warm_lockfree_zero_pread(const slab_fixture *fx) {
    romfs_img *m = romfs_image_open(fx->path);
    CHECK(m != NULL, "Test 2: opened fixture for warm cache verification");
    if (!m) return;
    m->msl_slab_unit = 256u * 1024u;

    const void *cached_ptrs[FIX_COMP_N];
    memset(cached_ptrs, 0, sizeof cached_ptrs);
    int cold_ok = 1;
    for (int i = 0; i < FIX_COMP_N; i++) {
        const img_ent *x = msl_image_find(m, fx->items[i].name);
        msl_map f;
        memset(&f, 0, sizeof f);
        if (!x || !msl_image_map_file(m, x, &f) || f.owned != 0 || f.base_len != 0 ||
            f.size != fx->items[i].len || memcmp(f.data, fx->items[i].ref, fx->items[i].len) != 0) {
            cold_ok = 0;
            break;
        }
        cached_ptrs[i] = f.data;
        msl_map_free(&f);
    }
    CHECK(cold_ok, "Test 2: cold-loaded all 46 compressed entries into unlinked slabs");
    CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0,
          "Test 2: m->zcache_used == 0 after cold slab loads");

    atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
    uint64_t st = UINT64_C(0x13579BDF2468ACE0);
    int warm_ok = 1, ptr_stable = 1;
    for (int iter = 0; iter < 4000; iter++) {
        int idx = (int)(rng_next(&st) % FIX_COMP_N);
        const slab_fix_item *it = &fx->items[idx];
        const img_ent *x = msl_image_find(m, it->name);
        msl_map f;
        memset(&f, 0, sizeof f);
        if (!x || !msl_image_map_file(m, x, &f) || f.owned != 0 || f.base_len != 0 ||
            ((uintptr_t)f.data % 16u) != 0 || f.size != it->len ||
            memcmp(f.data, it->ref, it->len) != 0) {
            warm_ok = 0;
            break;
        }
        if (f.data != cached_ptrs[idx]) ptr_stable = 0;
        msl_map_free(&f);
    }
    uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
    CHECK(warm_ok && ptr_stable, "Test 2: 4,000 random warm msl_image_map_file reads matched byte-exact with stable pointers");
    CHECK(calls == 0, "Test 2: 4,000 warm msl_image_map_file reads executed 0 pread syscalls (got %llu)",
          (unsigned long long)calls);
    CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0,
          "Test 2: m->zcache_used stayed 0 after 4,000 warm reads");

    romfs_image_close(m);
}

// ---------------------------------------------------------------------------
// Test 3: 8-thread x 2,000 concurrent msl_image_map_file stress on cold image
// ---------------------------------------------------------------------------
typedef struct {
    romfs_img *img;
    const slab_fixture *fx;
    uint64_t seed;
    int iters_done;
    int bad;
} mt_slab_arg;

static void *mt_slab_worker(void *p) {
    mt_slab_arg *a = (mt_slab_arg *)p;
    uint64_t st = a->seed;
    for (int i = 0; i < MT_ITERS; i++) {
        int idx = (int)(rng_next(&st) % FIX_N);
        const slab_fix_item *it = &a->fx->items[idx];
        const img_ent *x = msl_image_find(a->img, it->name);
        if (!x) { a->bad++; break; }
        msl_map f;
        memset(&f, 0, sizeof f);
        if (!msl_image_map_file(a->img, x, &f)) { a->bad++; break; }
        if (((uintptr_t)f.data % 16u) != 0 || f.size != it->len || f.owned != 0 ||
            memcmp(f.data, it->ref, it->len) != 0) {
            msl_map_free(&f);
            a->bad++;
            break;
        }
        if ((it->flags & IMG_ENT_COMP_MASK) && f.base_len != 0) {
            msl_map_free(&f);
            a->bad++;
            break;
        }
        msl_map_free(&f);
        a->iters_done++;
    }
    return NULL;
}

static void test3_concurrent_stress(const slab_fixture *fx) {
    romfs_img *m = romfs_image_open(fx->path);
    CHECK(m != NULL, "Test 3: opened fresh cold image for 8-thread stress test");
    if (!m) return;
    m->msl_slab_unit = 256u * 1024u;

    pthread_t th[MT_THREADS];
    mt_slab_arg args[MT_THREADS];
    int started = 0;
    for (int t = 0; t < MT_THREADS; t++) {
        args[t].img = m;
        args[t].fx = fx;
        args[t].seed = UINT64_C(0x55AA112233445566) ^ ((uint64_t)(t + 1) * UINT64_C(0x9E3779B97F4A7C15));
        args[t].iters_done = 0;
        args[t].bad = 0;
        if (pthread_create(&th[t], NULL, mt_slab_worker, &args[t]) == 0) started++;
    }
    CHECK(started == MT_THREADS, "Test 3: spawned all %d concurrent worker threads", MT_THREADS);

    int total_iters = 0, total_bad = 0;
    for (int t = 0; t < started; t++) {
        pthread_join(th[t], NULL);
        total_iters += args[t].iters_done;
        total_bad += args[t].bad;
    }
    CHECK(total_bad == 0 && total_iters == MT_THREADS * MT_ITERS,
          "Test 3: 8-thread x 2,000 concurrent msl_image_map_file stress: %d/%d byte-exact (bad=%d)",
          total_iters, MT_THREADS * MT_ITERS, total_bad);
    CHECK(m->msl_slab_n >= 4u, "Test 3: concurrent cold loads rolled over >= 4 slabs (msl_slab_n=%u)", m->msl_slab_n);
    CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0,
          "Test 3: m->zcache_used == 0 after 16,000 concurrent slab loads");

    romfs_image_close(m);
}

// ---------------------------------------------------------------------------
// Test 5: Graceful fallbacks (cache_disabled, bad TMPDIR, out-of-table ent) + EINVAL guards
// ---------------------------------------------------------------------------
static void test5_fallbacks_and_guards(const slab_fixture *fx) {
    romfs_img *m = romfs_image_open(fx->path);
    CHECK(m != NULL, "Test 5: opened fixture for fallback and EINVAL checks");
    if (!m) return;

    // Invalid argument EINVAL guards
    msl_map f;
    img_ent empty_ent;
    memset(&empty_ent, 0, sizeof empty_ent);
    empty_ent.type = 1;
    empty_ent.b = 0;

    errno = 0;
    CHECK(msl_image_map_file(NULL, &m->e[1], &f) == 0 && errno == EINVAL,
          "Test 5: msl_image_map_file(NULL img) returns 0 with EINVAL");
    errno = 0;
    CHECK(msl_image_map_file(m, NULL, &f) == 0 && errno == EINVAL,
          "Test 5: msl_image_map_file(NULL ent) returns 0 with EINVAL");
    errno = 0;
    CHECK(msl_image_map_file(m, &empty_ent, &f) == 0 && errno == EINVAL,
          "Test 5: msl_image_map_file(empty ent) returns 0 with EINVAL");
    errno = 0;
    CHECK(msl_image_map_file(m, &m->e[1], NULL) == 0 && errno == EINVAL,
          "Test 5: msl_image_map_file(NULL out) returns 0 with EINVAL");

    // m->cache_disabled = 1 -> graceful owned == 1 fallback via msl_image_map
    const slab_fix_item *it1 = &fx->items[1];
    const img_ent *x1 = msl_image_find(m, it1->name);
    m->cache_disabled = 1;
    memset(&f, 0, sizeof f);
    CHECK(x1 && msl_image_map_file(m, x1, &f) == 1 && f.owned == 1 && f.base_len == it1->len &&
          ((uintptr_t)f.data % 16u) == 0 && memcmp(f.data, it1->ref, it1->len) == 0 && m->msl_slab_n == 0,
          "Test 5: m->cache_disabled=1 falls back gracefully to owned==1 malloc");
    msl_map_free(&f);
    m->cache_disabled = 0;

    // Synthetic stack-allocated img_ent outside m->e -> falls back cleanly to owned == 1
    if (x1) {
        img_ent copy_ent = *x1;
        memset(&f, 0, sizeof f);
        CHECK(msl_image_map_file(m, &copy_ent, &f) == 1 && f.owned == 1 &&
              f.size == it1->len && memcmp(f.data, it1->ref, it1->len) == 0 && m->msl_slab_n == 0,
              "Test 5: out-of-table img_ent falls back cleanly to owned==1 malloc");
        msl_map_free(&f);
    }
    romfs_image_close(m);

    // Non-existent TMPDIR -> statfs fails -> graceful owned == 1 fallback with zero data loss
    const char *orig_tmp = getenv("TMPDIR");
    char *saved_tmp = orig_tmp ? strdup(orig_tmp) : NULL;
    setenv("TMPDIR", "/nonexistent_w38_slab_tmpdir_does_not_exist", 1);

    romfs_img *m2 = romfs_image_open(fx->path);
    CHECK(m2 != NULL, "Test 5: opened fresh image under nonexistent TMPDIR");
    if (m2) {
        const img_ent *x2 = msl_image_find(m2, it1->name);
        memset(&f, 0, sizeof f);
        CHECK(x2 && msl_image_map_file(m2, x2, &f) == 1 && f.owned == 1 && f.base_len == it1->len &&
              ((uintptr_t)f.data % 16u) == 0 && memcmp(f.data, it1->ref, it1->len) == 0 &&
              m2->msl_slab_n == 0 && m2->msl_slab_fd == -1,
              "Test 5: nonexistent TMPDIR falls back gracefully to owned==1 malloc without slab leak");
        msl_map_free(&f);
        romfs_image_close(m2);
    }

    if (saved_tmp) {
        setenv("TMPDIR", saved_tmp, 1);
        free(saved_tmp);
    } else {
        unsetenv("TMPDIR");
    }
}

// ---------------------------------------------------------------------------
// Test 4: Live Metal 4 MTLLibrary + TASK_VM_INFO phys_footprint proof + GPU parity
// ---------------------------------------------------------------------------
static int commit_and_wait(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb) {
    [cb endCommandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (fb.error) {
            fprintf(stderr, "FAIL: GPU commit error: %s\n", fb.error.description.UTF8String);
            ok = 0;
        }
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q4 commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return ok;
}

static int compile_template_metallib(NSString *tmpDir, NSString *outPath) {
    NSString *msPath = [tmpDir stringByAppendingPathComponent:@"w38_tpl.metal"];
    NSString *airPath = [tmpDir stringByAppendingPathComponent:@"w38_tpl.air"];

    NSMutableString *src = [NSMutableString stringWithCapacity:320 * 1024];
    [src appendString:@"#include <metal_stdlib>\nusing namespace metal;\n"];
    [src appendString:
        @"kernel void w38_k00(const device uint *in_buf [[buffer(0)]],\n"
         "                    device uint *out_buf [[buffer(1)]],\n"
         "                    uint gid [[thread_position_in_grid]]) {\n"
         "    if (gid >= 64u) return;\n"
         "    uint v = in_buf[gid];\n"
         "    out_buf[gid] = (v * 2654435761u) ^ (gid * 0x9e3779b9u) ^ (v >> 7) ^ 0x13572468u;\n"
         "}\n"];

    // 39 additional kernels with unique 512-entry constant tables -> ~140 KB template .metallib
    for (int k = 1; k < 40; k++) {
        uint64_t s = UINT64_C(0x517CC1B727220A95) ^ ((uint64_t)k * UINT64_C(0x9E3779B97F4A7C15));
        [src appendFormat:@"constant uint w38_tbl_%02d[512] = {\n", k];
        for (int j = 0; j < 512; j++) {
            uint32_t v = (uint32_t)(rng_next(&s) >> 32) | 1u;
            [src appendFormat:@"0x%08xu%s", v, (j == 511) ? "\n" : ((j & 7) == 7 ? ",\n" : ",")];
        }
        [src appendFormat:
            @"};\n"
             "kernel void w38_k%02d(const device uint *in_buf [[buffer(0)]],\n"
             "                    device uint *out_buf [[buffer(1)]],\n"
             "                    uint gid [[thread_position_in_grid]]) {\n"
             "    uint idx = (in_buf[gid] ^ gid) & 511u;\n"
             "    out_buf[gid] = w38_tbl_%02d[idx] ^ (in_buf[gid] * 0x9e3779b9u + %uu);\n"
             "}\n", k, k, (unsigned)k];
    }

    NSError *err = nil;
    if (![src writeToFile:msPath atomically:NO encoding:NSUTF8StringEncoding error:&err]) {
        fprintf(stderr, "Test 4: write tpl.metal failed: %s\n", err.localizedDescription.UTF8String);
        return 0;
    }

    NSArray<NSArray<NSString *> *> *cmds = @[
        @[@"-sdk", @"macosx", @"metal", @"-c", msPath, @"-o", airPath],
        @[@"-sdk", @"macosx", @"metallib", airPath, @"-o", outPath]
    ];
    for (NSArray<NSString *> *args in cmds) {
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
        t.arguments = args;
        if (![t launchAndReturnError:&err]) {
            fprintf(stderr, "Test 4: xcrun launch failed: %s\n", err.localizedDescription.UTF8String);
            return 0;
        }
        [t waitUntilExit];
        if (t.terminationStatus != 0) {
            fprintf(stderr, "Test 4: xcrun exited %d\n", t.terminationStatus);
            return 0;
        }
    }
    return 1;
}

static size_t find_metallib_hash_tags(const uint8_t *buf, size_t len, size_t *offs, size_t max_offs) {
    size_t scan_start = 0, scan_end = len;
    if (len >= 88u && !memcmp(buf, "MTLB", 4)) {
        uint64_t hdr[11];
        memcpy(hdr, buf, sizeof hdr);
        if (hdr[3] < len && hdr[4] > 0 && hdr[4] <= len - hdr[3]) {
            scan_start = (size_t)hdr[3];
            scan_end = scan_start + (size_t)hdr[4];
        }
    }
    static const uint8_t kHashTag[6] = { 'H', 'A', 'S', 'H', 0x20, 0x00 };
    size_t n = 0;
    for (int pass = 0; pass < 2 && n == 0; pass++) {
        size_t s0 = (pass == 0) ? scan_start : 0;
        size_t s1 = (pass == 0) ? scan_end : len;
        if (s1 < s0 + 38u) continue;
        for (size_t i = s0; i + 38u <= s1; i++) {
            if (memcmp(buf + i, kHashTag, 6) == 0) {
                if (n < max_offs) offs[n] = i + 6u;
                n++;
                i += 37u;
            }
        }
    }
    return n;
}

enum { METALLIB_COUNT = 300, MAX_HASH_TAGS = 128 };

static int build_300_metallib_img(const char *img_path, const uint8_t *tpl, size_t tpl_len,
                                  const size_t *hash_offs, size_t hash_n) {
    FILE *f = fopen(img_path, "wb");
    if (!f) return 0;

    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    if (fwrite(hdr48, 1, sizeof hdr48, f) != sizeof hdr48) { fclose(f); return 0; }
    uint64_t pos = 48;

    uint8_t *mut = (uint8_t *)malloc(tpl_len);
    size_t zcap = tpl_len + 128u;
    uint8_t *zbuf = (uint8_t *)malloc(zcap);
    img_ent *ents = (img_ent *)calloc(1u + METALLIB_COUNT, sizeof(img_ent));
    char (*names)[24] = (char (*)[24])calloc(METALLIB_COUNT, sizeof(*names));
    if (!mut || !zbuf || !ents || !names) goto fail;

    ents[0].a = 1;
    ents[0].b = METALLIB_COUNT;
    ents[0].type = 0;

    uint32_t name_off = 0;
    size_t nmut = hash_n < MAX_HASH_TAGS ? hash_n : MAX_HASH_TAGS;
    for (int i = 0; i < METALLIB_COUNT; i++) {
        memcpy(mut, tpl, tpl_len);
        uint64_t mix = ((uint64_t)(i + 1) * UINT64_C(0x9E3779B97F4A7C15)) ^ UINT64_C(0xD1B54A32D192ED03);
        for (size_t h = 0; h < nmut; h++) {
            uint64_t v = mix ^ ((uint64_t)h * UINT64_C(0xBF58476D1CE4E5B9));
            uint8_t *hp = mut + hash_offs[h];
            for (int k = 0; k < 8; k++) hp[k] ^= (uint8_t)((v >> (k * 8)) & 0xffu);
            hp[8] ^= (uint8_t)(i & 0xffu);
            hp[9] ^= (uint8_t)((i >> 8) & 0xffu);
        }

        size_t flen = zstd_encode_raw_frame(zbuf, zcap, mut, (uint32_t)tpl_len);
        if (!flen) goto fail;

        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (fwrite(slen_le, 1, 4, f) != 4 || fwrite(zbuf, 1, flen, f) != flen) goto fail;

        int nl = snprintf(names[i], sizeof names[i], "lib_%03d.metallib", i);
        ents[i + 1].a = pos;
        ents[i + 1].b = tpl_len;
        ents[i + 1].name = name_off;
        ents[i + 1].nlen = (uint16_t)nl;
        ents[i + 1].type = 1;
        ents[i + 1].flags = IMG_ENT_ZSTD;
        name_off += (uint32_t)nl;
        pos += 4u + flen;
    }

    uint64_t ioff = pos;
    if (fwrite(ents, sizeof(img_ent), 1u + METALLIB_COUNT, f) != 1u + METALLIB_COUNT) goto fail;
    pos += (uint64_t)(1u + METALLIB_COUNT) * sizeof(img_ent);
    for (int i = 0; i < METALLIB_COUNT; i++) {
        size_t nl = strlen(names[i]);
        if (fwrite(names[i], 1, nl, f) != nl) goto fail;
        pos += nl;
    }

    uint64_t isz = pos - ioff;
    memcpy(hdr48, "DMROMFS2", 8);
    put_le64(hdr48 + 8, ioff);
    put_le64(hdr48 + 16, isz);
    put_le64(hdr48 + 24, 1u + (uint64_t)METALLIB_COUNT);
    put_le64(hdr48 + 32, 0);
    put_le64(hdr48 + 40, 0);
    if (fseek(f, 0, SEEK_SET) != 0 || fwrite(hdr48, 1, sizeof hdr48, f) != sizeof hdr48) goto fail;

    free(mut); free(zbuf); free(ents); free(names);
    return fclose(f) == 0;

fail:
    free(mut); free(zbuf); free(ents); free(names);
    fclose(f);
    return 0;
}

static void test4_live_metal4_footprint_and_gpu(id<MTLDevice> dev, NSString *tmpDir) {
    NSString *tplPath = [tmpDir stringByAppendingPathComponent:@"w38_tpl.metallib"];
    int compiled = compile_template_metallib(tmpDir, tplPath);
    CHECK(compiled == 1, "Test 4: compiled 40-kernel template .metallib via xcrun metal + metallib");
    if (!compiled) return;

    NSData *tplData = [NSData dataWithContentsOfFile:tplPath];
    size_t tpl_len = tplData.length;
    const uint8_t *tpl = (const uint8_t *)tplData.bytes;
    CHECK(tpl != NULL && tpl_len >= 48u * 1024u && tpl_len <= 1024u * 1024u && !memcmp(tpl, "MTLB", 4),
          "Test 4: template .metallib is valid MTLB (%zu bytes)", tpl_len);
    if (!tpl || tpl_len < 88u) return;

    size_t hash_offs[MAX_HASH_TAGS];
    size_t hash_n = find_metallib_hash_tags(tpl, tpl_len, hash_offs, MAX_HASH_TAGS);
    CHECK(hash_n >= 40u, "Test 4: located %zu HASH\\x20\\x00 tags across 40 kernels", hash_n);
    if (hash_n == 0) return;

    NSString *img300Path = [tmpDir stringByAppendingPathComponent:@"w38_300_metallibs.img"];
    int built = build_300_metallib_img(img300Path.fileSystemRepresentation, tpl, tpl_len, hash_offs, hash_n);
    CHECK(built == 1, "Test 4: built 300-entry distinct-HASH DMROMFS2 image (%.1f MiB logical)",
          (double)((uint64_t)METALLIB_COUNT * tpl_len) / (1024.0 * 1024.0));
    if (!built) return;

    // Warm up Metal library & function machinery once before footprint snapshots
    @autoreleasepool {
        NSError *werr = nil;
        dispatch_data_t wd = dispatch_data_create(tpl, tpl_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> wlib = [dev newLibraryWithData:wd error:&werr];
        id<MTLFunction> wfn = [wlib newFunctionWithName:@"w38_k00"];
        CHECK(wlib != nil && wfn != nil, "Test 4: warmup template MTLLibrary + w38_k00 succeeded");
    }
    tplData = nil;
    malloc_zone_pressure_relief(NULL, 0);

    // Phase B (run first so malloc heap high-water cannot skew slab measurement):
    // Load all 300 distinct-HASH .metallib blobs via msl_image_map_file() (unlinked slab + ^{} destructor)
    int64_t delta_slab = 0;
    romfs_img *mSlab = romfs_image_open(img300Path.fileSystemRepresentation);
    CHECK(mSlab != NULL, "Test 4: opened 300-metallib DMROMFS2 image for slab phase");
    if (mSlab) {
        uint64_t fp0 = current_phys_footprint();
        @autoreleasepool {
            NSMutableArray<id<MTLFunction>> *fns = [NSMutableArray arrayWithCapacity:METALLIB_COUNT];
            id<MTLLibrary> lib0 = nil, lib299 = nil;
            int slab_ok = 0;
            for (int i = 0; i < METALLIB_COUNT; i++) {
                char nm[24];
                snprintf(nm, sizeof nm, "lib_%03d.metallib", i);
                const img_ent *x = msl_image_find(mSlab, nm);
                msl_map fm;
                memset(&fm, 0, sizeof fm);
                if (!x || !msl_image_map_file(mSlab, x, &fm)) break;
                if (fm.owned != 0 || fm.base_len != 0) {
                    msl_map_free(&fm);
                    break;
                }
                dispatch_data_t d = dispatch_data_create(fm.data, fm.size, nil, ^{});
                NSError *err = nil;
                id<MTLLibrary> lib = [dev newLibraryWithData:d error:&err];
                id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"w38_k00"] : nil;
                if (!fn) break;
                [fns addObject:fn];
                if (i == 0) lib0 = lib;
                if (i == METALLIB_COUNT - 1) lib299 = lib;
                slab_ok++;
            }
            uint64_t fp1 = current_phys_footprint();
            delta_slab = (int64_t)fp1 - (int64_t)fp0;

            CHECK(slab_ok == METALLIB_COUNT && fns.count == METALLIB_COUNT,
                  "Test 4: loaded all %d distinct-HASH MTLLibraries + MTLFunctions via unlinked slab (ok=%d)",
                  METALLIB_COUNT, slab_ok);
            CHECK(mSlab->msl_slab_n >= 1u && mSlab->msl_slab_n <= 4u,
                  "Test 4: 300 metallibs packed into %u unlinked slab(s)", mSlab->msl_slab_n);

            // Live Metal 4 compute pipeline compile & GPU dispatch from slab-backed fns[0] and fns[299]
            if (lib0 && lib299 && fns.count == METALLIB_COUNT) {
                NSError *err = nil;
                id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
                MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
                qd.label = @"w38-slab-q4";
                id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
                MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
                rd.initialCapacity = 16;
                rd.label = @"w38-slab-res";
                id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
                id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
                id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
                MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
                atd.maxBufferBindCount = 2;
                atd.initializeBindings = YES;
                id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];

                MTL4LibraryFunctionDescriptor *fd0 = [MTL4LibraryFunctionDescriptor new];
                fd0.library = lib0;
                fd0.name = fns[0].name;
                MTL4ComputePipelineDescriptor *cpd0 = [MTL4ComputePipelineDescriptor new];
                cpd0.computeFunctionDescriptor = fd0;
                id<MTLComputePipelineState> pso0 = comp ? [comp newComputePipelineStateWithDescriptor:cpd0 compilerTaskOptions:nil error:&err] : nil;

                MTL4LibraryFunctionDescriptor *fd299 = [MTL4LibraryFunctionDescriptor new];
                fd299.library = lib299;
                fd299.name = fns[METALLIB_COUNT - 1].name;
                MTL4ComputePipelineDescriptor *cpd299 = [MTL4ComputePipelineDescriptor new];
                cpd299.computeFunctionDescriptor = fd299;
                id<MTLComputePipelineState> pso299 = comp ? [comp newComputePipelineStateWithDescriptor:cpd299 compilerTaskOptions:nil error:&err] : nil;

                CHECK(pso0 != nil && pso299 != nil && q4 && res && alloc && cb && at,
                      "Test 4: compiled Metal 4 compute pipelines from slab-backed fns[0] and fns[299]");

                if (pso0 && pso299 && q4 && res && alloc && cb && at) {
                    [res requestResidency];
                    [q4 addResidencySet:res];

                    enum { LANES = 64 };
                    id<MTLBuffer> inBuf = [dev newBufferWithLength:LANES * sizeof(uint32_t) options:MTLResourceStorageModeShared];
                    id<MTLBuffer> out0 = [dev newBufferWithLength:LANES * sizeof(uint32_t) options:MTLResourceStorageModeShared];
                    id<MTLBuffer> out299 = [dev newBufferWithLength:LANES * sizeof(uint32_t) options:MTLResourceStorageModeShared];
                    uint32_t *ip = (uint32_t *)inBuf.contents;
                    for (uint32_t i = 0; i < LANES; i++) ip[i] = 0x20406080u + i * 29u;
                    memset(out0.contents, 0, LANES * sizeof(uint32_t));
                    memset(out299.contents, 0, LANES * sizeof(uint32_t));

                    [res addAllocation:inBuf];
                    [res addAllocation:out0];
                    [res addAllocation:out299];
                    [res commit];

                    id<MTLComputePipelineState> psos[2] = { pso0, pso299 };
                    id<MTLBuffer> outs[2] = { out0, out299 };
                    int gpu_ok = 1;
                    for (int k = 0; k < 2; k++) {
                        [alloc reset];
                        [cb beginCommandBufferWithAllocator:alloc];
                        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                        [ce setArgumentTable:at];
                        [at setAddress:inBuf.gpuAddress atIndex:0];
                        [at setAddress:outs[k].gpuAddress atIndex:1];
                        [ce setComputePipelineState:psos[k]];
                        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(LANES, 1, 1)];
                        [ce endEncoding];
                        if (!commit_and_wait(q4, cb)) gpu_ok = 0;
                    }
                    CHECK(gpu_ok == 1, "Test 4: Metal 4 GPU compute dispatches for fns[0] and fns[299] succeeded");

                    const uint32_t *r0 = (const uint32_t *)out0.contents;
                    const uint32_t *r299 = (const uint32_t *)out299.contents;
                    int diff = 0;
                    for (uint32_t i = 0; i < LANES; i++) {
                        uint32_t v = ip[i];
                        uint32_t expect = (v * 2654435761u) ^ (i * 0x9e3779b9u) ^ (v >> 7) ^ 0x13572468u;
                        if (r0[i] != expect || r299[i] != expect) diff++;
                    }
                    CHECK(diff == 0,
                          "Test 4: slab-backed fns[0] and fns[299] matched CPU golden across %d GPU lanes (diff=%d)",
                          LANES, diff);
                }
            }
        }
        romfs_image_close(mSlab);
    }

    malloc_zone_pressure_relief(NULL, 0);

    // Phase A (baseline): Load all 300 distinct-HASH .metallib blobs via msl_image_map()
    // (malloc + DISPATCH_DATA_DESTRUCTOR_FREE)
    int64_t delta_malloc = 0;
    romfs_img *mMalloc = romfs_image_open(img300Path.fileSystemRepresentation);
    CHECK(mMalloc != NULL, "Test 4: opened 300-metallib DMROMFS2 image for malloc baseline phase");
    if (mMalloc) {
        uint64_t fp0 = current_phys_footprint();
        @autoreleasepool {
            NSMutableArray<id<MTLFunction>> *fns = [NSMutableArray arrayWithCapacity:METALLIB_COUNT];
            int malloc_ok = 0;
            for (int i = 0; i < METALLIB_COUNT; i++) {
                char nm[24];
                snprintf(nm, sizeof nm, "lib_%03d.metallib", i);
                const img_ent *x = msl_image_find(mMalloc, nm);
                msl_map fm;
                memset(&fm, 0, sizeof fm);
                if (!x || !msl_image_map(mMalloc, x, &fm)) break;
                if (fm.owned != 1) {
                    msl_map_free(&fm);
                    break;
                }
                dispatch_data_t d = dispatch_data_create(fm.data, fm.size, nil, DISPATCH_DATA_DESTRUCTOR_FREE);
                NSError *err = nil;
                id<MTLLibrary> lib = [dev newLibraryWithData:d error:&err];
                id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"w38_k00"] : nil;
                if (!fn) break;
                [fns addObject:fn];
                malloc_ok++;
            }
            uint64_t fp1 = current_phys_footprint();
            delta_malloc = (int64_t)fp1 - (int64_t)fp0;

            CHECK(malloc_ok == METALLIB_COUNT && fns.count == METALLIB_COUNT,
                  "Test 4: loaded all %d distinct-HASH MTLLibraries + MTLFunctions via malloc baseline (ok=%d)",
                  METALLIB_COUNT, malloc_ok);
        }
        romfs_image_close(mMalloc);
    }

    uint64_t total_bytes = (uint64_t)METALLIB_COUNT * (uint64_t)tpl_len;
    double pct = (delta_malloc > 0) ? (100.0 * (double)delta_slab / (double)delta_malloc) : 100.0;
    printf("Test 4 phys_footprint (%d x %zu B = %.2f MiB): malloc=+%.2f MiB, slab=%+.2f MiB (%.1f%% of malloc)\n",
           METALLIB_COUNT, tpl_len, (double)total_bytes / (1024.0 * 1024.0),
           (double)delta_malloc / (1024.0 * 1024.0), (double)delta_slab / (1024.0 * 1024.0), pct);

    CHECK(delta_malloc >= (int64_t)(total_bytes / 2u),
          "Test 4: malloc baseline phys_footprint delta (%lld B) reflects retained metallibs (>= %llu B)",
          (long long)delta_malloc, (unsigned long long)(total_bytes / 2u));
    CHECK(delta_malloc > 0 && delta_slab * 5 < delta_malloc,
          "Test 4: slab phys_footprint delta (%lld B) < 20%% of malloc delta (%lld B, actual %.1f%%)",
          (long long)delta_slab, (long long)delta_malloc, pct);
}

static void cleanup_tmp_dir(NSString *tmpDir) {
    if (tmpDir.length) {
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
    }
}

int main(void) {
    @autoreleasepool {
        CHECK(MSL_IMAGE_FILE_SLAB == 1, "MSL_IMAGE_FILE_SLAB macro is defined and == 1");

        char tmpl[] = "/tmp/w38_slab_XXXXXX";
        char *dir_c = mkdtemp(tmpl);
        CHECK(dir_c != NULL, "created temporary directory in /tmp");
        if (!dir_c) {
            printf("t_w38_msl_file_slab: %d checks, %d failed\n", g_checks, g_fails);
            return 1;
        }
        NSString *tmpDir = [NSString stringWithUTF8String:dir_c];

        slab_fixture fx;
        int built = build_slab_fixture(&fx, dir_c);
        CHECK(built == 1, "built 48-entry synthetic DMROMFS2 fixture (tiny, medium, oversized 320 KiB, raw)");
        if (built) {
            test1_rollover_alignment_and_fds(&fx);
            test2_warm_lockfree_zero_pread(&fx);
            test3_concurrent_stress(&fx);
            test5_fallbacks_and_guards(&fx);
            free_slab_fixture(&fx);
        }

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w38_msl_file_slab: no Metal device, skipping Test 4\n");
        } else if (![dev supportsFamily:MTLGPUFamilyMetal4]) {
            printf("t_w38_msl_file_slab: no Metal 4 support on %s, skipping Test 4\n", dev.name.UTF8String);
        } else {
            printf("device %s (Metal4=1)\n", dev.name.UTF8String);
            test4_live_metal4_footprint_and_gpu(dev, tmpDir);
        }

        cleanup_tmp_dir(tmpDir);
        printf("t_w38_msl_file_slab: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
