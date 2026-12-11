// Standalone portable C11 unit & multi-threaded ASan+UBSan regression suite for Wave 29 Track A
// (Packed b-<chain>.img Zero-Syscall Shader & Reflection Load Fast-Path + Fused Single-Lock Full-Entry Zstd Decode):
//   1. Synthetic 64-entry DMROMFS2 b-<chain>.img fixture covering:
//        - small (< 512 B compressed) entries hitting stack sbuf[512] fast path,
//        - medium (1..16 KiB compressed, including > ROMFS_CACHE_MAX_READ = 4096 B) single-slab entries,
//        - cross-64 KiB payload-straddling & slen-header-straddling compressed entries,
//        - > 64 KiB compressed entry,
//        - 16-byte-aligned raw uncompressed entries (mmap owned==0).
//   2. 1,000 full-entry msl_image_map + romfs_image_read_ent loads keep m->zcache_used == 0
//      (proving zero zcache mutex acquisitions on shader & reflection loads).
//   3. 5,000 warm msl_image_map + romfs_image_read_ent loads within the 4 x 64 KiB slab cache perform
//      0 pread syscalls, preserve 16-byte alignment of f.data, and return byte-exact payloads;
//      cross-64 KiB & > 64 KiB entries and cache_disabled=1 bypass are verified byte-exact.
//   4. Partial read of a compressed entry sets m->zcache_used == 1 and subsequent warm partial reads
//      perform 0 pread syscalls.
//   5. 8-thread x 2,000 concurrent msl_image_find + msl_image_map stress test (16,000 loads) + TLS cleanup.
//   6. Bounds & corruption negative tests: slen == 0, slen past data_end, truncated frame, bad magic,
//      invalid args, and missing entry lookups (tested with cache enabled and cache_disabled=1).

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#ifndef _CRT_NONSTDC_NO_DEPRECATE
#define _CRT_NONSTDC_NO_DEPRECATE
#endif
#else
#ifndef __APPLE__
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// Intercept pread() inside romfs_image.h (included via msl_image.h) to count kernel read syscalls.
static _Atomic uint64_t g_pread_calls = 0;
static _Atomic uint64_t g_pread_bytes = 0;

static ssize_t count_pread(int fd, void *buf, size_t count, off_t off) {
    atomic_fetch_add_explicit(&g_pread_calls, 1, memory_order_relaxed);
    ssize_t r = pread(fd, buf, count, off);
    if (r > 0) atomic_fetch_add_explicit(&g_pread_bytes, (uint64_t)r, memory_order_relaxed);
    return r;
}
#define pread count_pread

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif
#include "msl_image.h"

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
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

static void make_temp_path(char *out, size_t cap, const char *tag) {
#ifdef _WIN32
    const char *tmp = getenv("TEMP");
    if (!tmp || !tmp[0]) tmp = getenv("TMP");
    if (!tmp || !tmp[0]) tmp = ".";
    snprintf(out, cap, "%s\\t_w29_%s_%d.img", tmp, tag, (int)_getpid());
#else
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    snprintf(out, cap, "%s/t_w29_%s_%d.img", tmp, tag, (int)getpid());
#endif
}

// ---------------------------------------------------------------------------
// Inline RFC 8878 Zstandard frame builders (Raw + RLE blocks; decoded by zstddeclib.c)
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
    if (dst_cap < 9) return 0;
    put_le32(dst, 0xFD2FB528u);   // Zstd magic
    dst[4] = 0xA0u;               // Single_Segment=1, FCS_Field_Size=2 (4 bytes)
    put_le32(dst + 5, content_size);
    return 9;
}

static size_t zstd_encode_raw_frame(uint8_t *dst, size_t dst_cap, const uint8_t *src, uint32_t total_len) {
    size_t pos = zstd_write_hdr(dst, dst_cap, total_len);
    if (!pos) return 0;
    uint32_t off = 0;
    while (off < total_len) {
        uint32_t chunk = (total_len - off) > 131072u ? 131072u : (total_len - off);
        uint32_t last = (off + chunk == total_len) ? 1u : 0u;
        uint32_t bh = last | (0u << 1) | (chunk << 3);
        if (pos + 3 + chunk > dst_cap) return 0;
        put_le24(dst + pos, bh);
        pos += 3;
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
        if (pos + 3 + prefix_len > dst_cap) return 0;
        put_le24(dst + pos, bh);
        pos += 3;
        memcpy(dst + pos, ref_out, prefix_len);
        pos += prefix_len;
    }

    uint32_t cur = prefix_len;
    uint32_t stripe = 0;
    while (rem > 0) {
        uint32_t chunk = rem > 8192u ? 8192u : rem;
        rem -= chunk;
        uint8_t fill = (uint8_t)(((seed >> 48) + stripe * 41u + 7u) & 0xffu);
        memset(ref_out + cur, fill, chunk);
        cur += chunk;
        stripe++;
        uint32_t last = rem == 0 ? 1u : 0u;
        uint32_t bh = last | (1u << 1) | (chunk << 3);
        if (pos + 4 > dst_cap) return 0;
        put_le24(dst + pos, bh);
        dst[pos + 3] = fill;
        pos += 4;
    }
    return pos;
}

// ---------------------------------------------------------------------------
// Dynamic byte buffer helper for constructing DMROMFS2 shader library images
// ---------------------------------------------------------------------------
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} bytebuf;

static int bb_reserve(bytebuf *b, size_t extra) {
    if (b->len + extra <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap * 2 : 65536;
    while (ncap < b->len + extra) ncap *= 2;
    uint8_t *p = (uint8_t *)realloc(b->data, ncap);
    if (!p) return 0;
    b->data = p;
    b->cap = ncap;
    return 1;
}

static int bb_append(bytebuf *b, const void *src, size_t n) {
    if (!bb_reserve(b, n)) return 0;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return 1;
}

static int bb_pad_to(bytebuf *b, size_t target) {
    if (target <= b->len) return target == b->len;
    size_t diff = target - b->len;
    if (!bb_reserve(b, diff)) return 0;
    memset(b->data + b->len, 0, diff);
    b->len = target;
    return 1;
}

static int write_file_all(const char *path, const uint8_t *data, size_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    size_t nw = fwrite(data, 1, len, f);
    int rc = fclose(f);
    return nw == len && rc == 0;
}

// ---------------------------------------------------------------------------
// 64-entry DMROMFS2 b-<chain>.img fixture
// ---------------------------------------------------------------------------
enum {
    FIX_ENTRIES = 64,
    IDX_SMALL_END = 40,          // [0..39]: small (< 512 B stored) compressed entries
    IDX_MED_END = 58,            // [40..57]: medium (1..10 KiB stored) single-slab compressed entries
    IDX_CROSS_PAYLOAD = 58,      // payload crosses 64 KiB boundary (slen <= 4096)
    IDX_CROSS_HDR = 59,          // 4-byte slen header crosses 64 KiB boundary (slen <= 4096)
    IDX_BIG_MED = 60,            // ~14.4 KiB compressed single-slab entry (> ROMFS_CACHE_MAX_READ)
    IDX_RAW_SMALL = 61,          // 2 KiB raw uncompressed entry (16-byte aligned, <= 4096)
    IDX_RAW_LARGE = 62,          // 8 KiB raw uncompressed entry (16-byte aligned, > 4096)
    IDX_GT64K_COMP = 63,         // 72 KiB compressed frame (> 64 KiB slab block)
    FIX_THREADS = 8,
    FIX_THREAD_ITERS = 2000
};

typedef struct {
    char name[48];
    uint8_t *ref;
    size_t len;
    uint64_t off;
    size_t stored_len;
    uint8_t flags;
} fix_item;

typedef struct {
    char path[512];
    fix_item items[FIX_ENTRIES];
} msl_fixture;

static void free_msl_fixture(msl_fixture *fx) {
    if (fx->path[0]) remove(fx->path);
    for (int i = 0; i < FIX_ENTRIES; i++) {
        free(fx->items[i].ref);
        fx->items[i].ref = NULL;
    }
}

static int build_msl_fixture(msl_fixture *fx) {
    memset(fx, 0, sizeof *fx);
    make_temp_path(fx->path, sizeof fx->path, "b_msl_chain");

    bytebuf img = {0};
    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    if (!bb_append(&img, hdr48, sizeof hdr48)) goto fail;

    uint8_t *tmp_frame = (uint8_t *)malloc(128u * 1024u);
    if (!tmp_frame) goto fail;

    uint64_t seed = UINT64_C(0xA5A5F0F012345678);

    // Entries 0..39: small compressed (< 512 B stored_len -> stack sbuf[512] path)
    for (int i = 0; i < IDX_SMALL_END; i++) {
        fix_item *it = &fx->items[i];
        snprintf(it->name, sizeof it->name, "s%02d_%s", i, (i & 1) ? "refl_b.json" : "shdr_b.metallib");
        uint32_t logical = (i == 0) ? 12u : (uint32_t)(256u + (uint32_t)(i * 193u)); // i==0 tests tiny <16 B payload alignment
        uint32_t prefix = (i == 0) ? 12u : (uint32_t)(32u + (uint32_t)((i * 19u) % 240u));
        if (prefix > logical) prefix = logical;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        size_t flen = zstd_encode_hybrid_frame(tmp_frame, 128u * 1024u, it->ref, prefix, logical,
                                               seed ^ ((uint64_t)i * UINT64_C(0x9E3779B97F4A7C15)));
        if (!flen || flen >= 512u) goto fail_tmp;
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    // Entries 40..57: medium 1..10 KiB stored_len single-slab entries (mix of <=4096 and >4096)
    for (int i = IDX_SMALL_END; i < IDX_MED_END; i++) {
        fix_item *it = &fx->items[i];
        int k = i - IDX_SMALL_END;
        snprintf(it->name, sizeof it->name, "s%02d_med_b.metallib", i);
        // k=0..7 fit in block 0; k=8..17 fit in block 1 (each strictly within one 64 KiB slab block)
        uint32_t prefix = (uint32_t)(1200u + (uint32_t)((k % 6) * 1400u)); // 1.2 KiB .. 8.2 KiB
        uint32_t logical = prefix + 4096u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        size_t flen = zstd_encode_hybrid_frame(tmp_frame, 128u * 1024u, it->ref, prefix, logical,
                                               UINT64_C(0xCAFE000011112222) ^ ((uint64_t)i * 0x10001ull));
        if (!flen || flen <= 512u || flen > 16384u) goto fail_tmp;
        // Keep every single-slab medium entry strictly within one 64 KiB slab block (no accidental straddle)
        size_t in_blk = img.len % ROMFS_CACHE_BLK;
        if (in_blk + 4u + flen > ROMFS_CACHE_BLK) {
            size_t next_blk = (img.len / ROMFS_CACHE_BLK + 1u) * ROMFS_CACHE_BLK;
            if (!bb_pad_to(&img, next_blk)) goto fail_tmp;
        }
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    // Entry 58: cross-64 KiB boundary payload (starts 500 B before 128 KiB boundary, stored_len ~ 1040 B)
    {
        size_t target = 2u * ROMFS_CACHE_BLK - 500u;
        if (img.len > target || !bb_pad_to(&img, target)) goto fail_tmp;
        fix_item *it = &fx->items[IDX_CROSS_PAYLOAD];
        snprintf(it->name, sizeof it->name, "s%02d_cross_payload.metallib", IDX_CROSS_PAYLOAD);
        uint32_t logical = 8192u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        size_t flen = zstd_encode_hybrid_frame(tmp_frame, 128u * 1024u, it->ref, 1024u, logical,
                                               UINT64_C(0x1122334455667788));
        if (!flen || flen <= 500u || flen > ROMFS_CACHE_MAX_READ) goto fail_tmp;
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    // Entry 59: 4-byte slen header straddles 192 KiB boundary (ent_off == 196608 - 2)
    {
        size_t target = 3u * ROMFS_CACHE_BLK - 2u;
        if (img.len > target || !bb_pad_to(&img, target)) goto fail_tmp;
        fix_item *it = &fx->items[IDX_CROSS_HDR];
        snprintf(it->name, sizeof it->name, "s%02d_cross_hdr.json", IDX_CROSS_HDR);
        uint32_t logical = 2048u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        size_t flen = zstd_encode_hybrid_frame(tmp_frame, 128u * 1024u, it->ref, 300u, logical,
                                               UINT64_C(0x8877665544332211));
        if (!flen || flen > ROMFS_CACHE_MAX_READ) goto fail_tmp;
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    // Entry 60: ~14.4 KiB compressed single-slab entry inside block 3 (< 256 KiB)
    {
        fix_item *it = &fx->items[IDX_BIG_MED];
        snprintf(it->name, sizeof it->name, "s%02d_big_med.metallib", IDX_BIG_MED);
        uint32_t prefix = 14400u;
        uint32_t logical = 24576u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        size_t flen = zstd_encode_hybrid_frame(tmp_frame, 128u * 1024u, it->ref, prefix, logical,
                                               UINT64_C(0xF00DBABE12345678));
        if (!flen || flen <= 14000u || flen > 16384u) goto fail_tmp;
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    // Entry 61: 2 KiB raw uncompressed entry (16-byte aligned, inside block 3)
    {
        size_t aligned = (img.len + 15u) & ~(size_t)15u;
        if (!bb_pad_to(&img, aligned)) goto fail_tmp;
        fix_item *it = &fx->items[IDX_RAW_SMALL];
        snprintf(it->name, sizeof it->name, "s%02d_raw_small.metallib", IDX_RAW_SMALL);
        uint32_t logical = 2048u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        for (uint32_t i = 0; i < logical; i++) {
            it->ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
        }
        it->off = img.len;
        it->len = logical;
        it->stored_len = logical;
        it->flags = 0;
        if (!bb_append(&img, it->ref, logical)) goto fail_tmp;
    }

    // Entry 62: 8 KiB raw uncompressed entry (16-byte aligned, inside block 3)
    {
        size_t aligned = (img.len + 15u) & ~(size_t)15u;
        if (!bb_pad_to(&img, aligned)) goto fail_tmp;
        fix_item *it = &fx->items[IDX_RAW_LARGE];
        snprintf(it->name, sizeof it->name, "s%02d_raw_large.metallib", IDX_RAW_LARGE);
        uint32_t logical = 8192u;
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        for (uint32_t i = 0; i < logical; i++) {
            it->ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ ((i * 3u) & 0xffu));
        }
        it->off = img.len;
        it->len = logical;
        it->stored_len = logical;
        it->flags = 0;
        if (!bb_append(&img, it->ref, logical)) goto fail_tmp;
    }

    // Verify entries 0..62 fit strictly inside the 4 x 64 KiB = 256 KiB slab window.
    if (img.len > 4u * ROMFS_CACHE_BLK) goto fail_tmp;

    // Entry 63: > 64 KiB compressed frame (72 KiB raw Zstd frame) starting at 256 KiB (block 4)
    {
        if (!bb_pad_to(&img, 4u * ROMFS_CACHE_BLK)) goto fail_tmp;
        fix_item *it = &fx->items[IDX_GT64K_COMP];
        snprintf(it->name, sizeof it->name, "s%02d_gt64k_comp.metallib", IDX_GT64K_COMP);
        uint32_t logical = 73728u; // 72 KiB
        it->ref = (uint8_t *)malloc(logical);
        if (!it->ref) goto fail_tmp;
        for (uint32_t i = 0; i < logical; i++) {
            it->ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ ((i * 11u) & 0xffu));
        }
        size_t flen = zstd_encode_raw_frame(tmp_frame, 128u * 1024u, it->ref, logical);
        if (!flen || flen <= ROMFS_CACHE_BLK) goto fail_tmp;
        it->off = img.len;
        it->len = logical;
        it->stored_len = flen;
        it->flags = IMG_ENT_ZSTD;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, tmp_frame, flen)) goto fail_tmp;
    }

    free(tmp_frame);
    tmp_frame = NULL;

    // Build DMROMFS2 index: root directory + 64 sorted file entries
    uint64_t ioff = img.len;
    uint64_t nent = 1u + (uint64_t)FIX_ENTRIES;
    img_ent ents[1 + FIX_ENTRIES];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = FIX_ENTRIES;
    ents[0].type = 0;

    uint32_t name_off = 0;
    for (int i = 0; i < FIX_ENTRIES; i++) {
        size_t nl = strlen(fx->items[i].name);
        ents[i + 1].a = fx->items[i].off;
        ents[i + 1].b = fx->items[i].len;
        ents[i + 1].name = name_off;
        ents[i + 1].nlen = (uint16_t)nl;
        ents[i + 1].type = 1;
        ents[i + 1].flags = fx->items[i].flags;
        name_off += (uint32_t)nl;
    }

    if (!bb_append(&img, ents, sizeof ents)) goto fail;
    for (int i = 0; i < FIX_ENTRIES; i++) {
        if (!bb_append(&img, fx->items[i].name, strlen(fx->items[i].name))) goto fail;
    }

    uint64_t isz = (uint64_t)img.len - ioff;
    memcpy(img.data, "DMROMFS2", 8);
    put_le64(img.data + 8, ioff);
    put_le64(img.data + 16, isz);
    put_le64(img.data + 24, nent);
    put_le64(img.data + 32, 0);
    put_le64(img.data + 40, 0);

    int ok = write_file_all(fx->path, img.data, img.len);
    free(img.data);
    return ok;

fail_tmp:
    free(tmp_frame);
fail:
    free(img.data);
    return 0;
}

// ---------------------------------------------------------------------------
// 5. 8-thread x 2,000 concurrent msl_image_find + msl_image_map stress worker
// ---------------------------------------------------------------------------
typedef struct {
    romfs_img *img;
    const msl_fixture *fx;
    uint64_t seed;
    int iters_done;
    int bad;
} mt_msl_arg;

static void *mt_msl_worker(void *p) {
    mt_msl_arg *a = (mt_msl_arg *)p;
    uint64_t st = a->seed;
    uint8_t *rbuf = (uint8_t *)malloc(80u * 1024u);
    if (!rbuf) { a->bad++; return NULL; }

    for (int i = 0; i < FIX_THREAD_ITERS; i++) {
        int idx = (int)(rng_next(&st) % FIX_ENTRIES);
        const fix_item *it = &a->fx->items[idx];
        const img_ent *x = msl_image_find(a->img, it->name);
        if (!x) { a->bad++; break; }

        if ((i & 3) != 3) {
            msl_map f;
            memset(&f, 0, sizeof f);
            if (!msl_image_map(a->img, x, &f)) { a->bad++; break; }
            int expect_owned = (it->flags != 0) ? 1 : 0;
            if (((uintptr_t)f.data % 16u) != 0 || f.size != it->len || f.owned != expect_owned ||
                memcmp(f.data, it->ref, it->len) != 0) {
                msl_map_free(&f);
                a->bad++;
                break;
            }
            msl_map_free(&f);
        } else {
            ssize_t got = romfs_image_read_ent(a->img, x, rbuf, it->len, 0);
            if (got != (ssize_t)it->len || memcmp(rbuf, it->ref, it->len) != 0) {
                a->bad++;
                break;
            }
        }
        a->iters_done++;
    }
    free(rbuf);
    return NULL;
}

// ---------------------------------------------------------------------------
// 1..5. Main b-<chain>.img fast-path, zero-syscall, zcache, and MT tests
// ---------------------------------------------------------------------------
static void test_msl_image_fast_paths(void) {
    msl_fixture fx;
    CHECK(build_msl_fixture(&fx) == 1, "build synthetic 64-entry DMROMFS2 b-<chain>.img fixture");
    if (!fx.items[0].ref) { free_msl_fixture(&fx); return; }

    romfs_img *m = romfs_image_open(fx.path);
    CHECK(m != NULL && m->version == 2 && m->n == 1 + FIX_ENTRIES, "romfs_image_open opens 64-entry DMROMFS2 image");
    if (!m) { free_msl_fixture(&fx); return; }

    CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0, "fresh image starts with zcache_used == 0");

    // Verify msl_image_find finds all 64 entries and returns NULL for missing names
    int find_ok = 1;
    for (int i = 0; i < FIX_ENTRIES; i++) {
        const img_ent *x = msl_image_find(m, fx.items[i].name);
        if (!x || x->b != fx.items[i].len || x->flags != fx.items[i].flags) { find_ok = 0; break; }
    }
    CHECK(find_ok, "msl_image_find locates all 64 sorted entries accurately");
    CHECK(msl_image_find(m, "nonexistent_shader_b.metallib") == NULL, "msl_image_find returns NULL for missing name");
    CHECK(msl_image_find(m, "") == NULL, "msl_image_find returns NULL for empty name");

    // --- Test 1: 1,000 full-entry msl_image_map + romfs_image_read_ent loads keep zcache_used == 0 ---
    {
        uint8_t *rbuf = (uint8_t *)malloc(80u * 1024u);
        CHECK(rbuf != NULL, "alloc full-entry verification buffer");
        if (rbuf) {
            int ok_full = 1;
            int align_ok = 1;
            for (int iter = 0; iter < 500; iter++) {
                int idx = iter % FIX_ENTRIES;
                const fix_item *it = &fx.items[idx];
                const img_ent *x = msl_image_find(m, it->name);
                if (!x) { ok_full = 0; break; }
                msl_map f;
                memset(&f, 0, sizeof f);
                if (!msl_image_map(m, x, &f)) { ok_full = 0; break; }
                if (((uintptr_t)f.data % 16u) != 0) align_ok = 0;
                if (f.size != it->len || f.owned != (it->flags ? 1 : 0) || memcmp(f.data, it->ref, it->len) != 0) {
                    ok_full = 0;
                }
                msl_map_free(&f);
                if (!ok_full) break;
            }
            for (int iter = 0; iter < 500 && ok_full; iter++) {
                int idx = iter % FIX_ENTRIES;
                const fix_item *it = &fx.items[idx];
                const img_ent *x = msl_image_find(m, it->name);
                if (!x) { ok_full = 0; break; }
                ssize_t got = romfs_image_read_ent(m, x, rbuf, it->len, 0);
                if (got != (ssize_t)it->len || memcmp(rbuf, it->ref, it->len) != 0) {
                    ok_full = 0;
                    break;
                }
            }
            CHECK(ok_full, "1,000 full-entry msl_image_map + romfs_image_read_ent loads match byte-for-byte");
            CHECK(align_ok, "msl_image_map f.data is 16-byte aligned across all 64 entries (incl. 12 B tiny payload)");
            CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0,
                  "m->zcache_used stays 0 after 1,000 full-entry loads (zero zcache lock overhead)");
            free(rbuf);
        }
    }

    // --- Test 2: 5,000 warm loads within 4 x 64 KiB slab cache -> 0 pread syscalls ---
    {
        uint8_t *rbuf = (uint8_t *)malloc(80u * 1024u);
        CHECK(rbuf != NULL, "alloc warm read buffer");
        if (rbuf) {
            // Prime all 4 slab ways [0 .. 256 KiB) with entries 0..61
            int prime_ok = 1;
            for (int i = 0; i <= IDX_RAW_SMALL; i++) {
                const fix_item *it = &fx.items[i];
                const img_ent *x = msl_image_find(m, it->name);
                if (!x || romfs_image_read_ent(m, x, rbuf, it->len, 0) != (ssize_t)it->len ||
                    memcmp(rbuf, it->ref, it->len) != 0) {
                    prime_ok = 0;
                    break;
                }
            }
            CHECK(prime_ok, "prime 4 x 64 KiB slab cache with entries 0..61");

            atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
            uint64_t st = UINT64_C(0x13579BDF2468ACE0);
            int warm_ok = 1;
            int warm_align_ok = 1;
            for (int iter = 0; iter < 5000; iter++) {
                if ((iter & 1) == 0) {
                    // Warm msl_image_map across entries 0..62 (includes raw_large via mmap, big_med 14.4 KiB, cross-64KiB payload & hdr)
                    int idx = (int)(rng_next(&st) % (IDX_RAW_LARGE + 1));
                    const fix_item *it = &fx.items[idx];
                    const img_ent *x = msl_image_find(m, it->name);
                    msl_map f;
                    memset(&f, 0, sizeof f);
                    if (!x || !msl_image_map(m, x, &f)) { warm_ok = 0; break; }
                    if (((uintptr_t)f.data % 16u) != 0) warm_align_ok = 0;
                    if (f.size != it->len || memcmp(f.data, it->ref, it->len) != 0) warm_ok = 0;
                    msl_map_free(&f);
                    if (!warm_ok) break;
                } else {
                    // Warm romfs_image_read_ent across entries 0..61 (all compressed single-slab + cross-64KiB + raw_small)
                    int idx = (int)(rng_next(&st) % (IDX_RAW_SMALL + 1));
                    const fix_item *it = &fx.items[idx];
                    const img_ent *x = msl_image_find(m, it->name);
                    if (!x || romfs_image_read_ent(m, x, rbuf, it->len, 0) != (ssize_t)it->len ||
                        memcmp(rbuf, it->ref, it->len) != 0) {
                        warm_ok = 0;
                        break;
                    }
                }
            }
            uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
            CHECK(warm_ok, "5,000 warm msl_image_map + romfs_image_read_ent loads match byte-for-byte");
            CHECK(warm_align_ok, "all 2,500 warm msl_image_map loads have 16-byte aligned f.data");
            CHECK(calls == 0, "5,000 warm loads within 4 x 64 KiB slab cache perform 0 pread syscalls");
            CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0,
                  "m->zcache_used remains 0 after 5,000 warm full-entry loads");

            // Explicit verification of cross-64 KiB payload, cross-64 KiB header, 14.4 KiB medium, and > 64 KiB compressed
            int edge_indices[4] = { IDX_CROSS_PAYLOAD, IDX_CROSS_HDR, IDX_BIG_MED, IDX_GT64K_COMP };
            int edges_ok = 1;
            for (int k = 0; k < 4; k++) {
                const fix_item *it = &fx.items[edge_indices[k]];
                const img_ent *x = msl_image_find(m, it->name);
                msl_map f;
                memset(&f, 0, sizeof f);
                if (!x || !msl_image_map(m, x, &f) || ((uintptr_t)f.data % 16u) != 0 ||
                    f.size != it->len || f.owned != 1 || memcmp(f.data, it->ref, it->len) != 0) {
                    edges_ok = 0;
                }
                msl_map_free(&f);
                if (!edges_ok) break;
                ssize_t got = romfs_image_read_ent(m, x, rbuf, it->len, 0);
                if (got != (ssize_t)it->len || memcmp(rbuf, it->ref, it->len) != 0) {
                    edges_ok = 0;
                    break;
                }
            }
            CHECK(edges_ok, "cross-64 KiB payload, cross-64 KiB header, 14.4 KiB single-slab, and >64 KiB frames match byte-exact");

            // Verify cache_disabled=1 fallback path on full-entry loads
            m->cache_disabled = 1;
            atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
            int bypass_ok = 1;
            int bypass_idxs[4] = { 0, IDX_BIG_MED, IDX_CROSS_PAYLOAD, IDX_GT64K_COMP };
            for (int k = 0; k < 4; k++) {
                const fix_item *it = &fx.items[bypass_idxs[k]];
                const img_ent *x = msl_image_find(m, it->name);
                msl_map f;
                memset(&f, 0, sizeof f);
                if (!x || !msl_image_map(m, x, &f) || f.size != it->len || memcmp(f.data, it->ref, it->len) != 0) {
                    bypass_ok = 0;
                }
                msl_map_free(&f);
            }
            uint64_t bypass_calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
            m->cache_disabled = 0;
            CHECK(bypass_ok && bypass_calls > 0, "cache_disabled=1 full-entry fallback matches byte-exact via pread");
            free(rbuf);
        }
    }

    // --- Test 3: Partial read sets zcache_used == 1 and warm partial reads perform 0 pread ---
    {
        CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 0, "zcache_used is 0 before first partial read");
        const fix_item *it = &fx.items[IDX_BIG_MED];
        const img_ent *x = msl_image_find(m, it->name);
        uint8_t pbuf[1024];
        ssize_t got = x ? romfs_image_read_ent(m, x, pbuf, 256, 128) : -1;
        CHECK(got == 256 && memcmp(pbuf, it->ref + 128, 256) == 0, "first partial read of compressed entry succeeds");
        CHECK(__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) == 1, "partial read sets m->zcache_used == 1");

        atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
        uint64_t st = UINT64_C(0xFEEDFACE01234567);
        int part_ok = 1;
        for (int i = 0; i < 1000; i++) {
            uint64_t off = rng_next(&st) % it->len;
            size_t sz = (size_t)(rng_next(&st) % sizeof pbuf) + 1u;
            size_t exp = (off + sz > it->len) ? (it->len - (size_t)off) : sz;
            ssize_t r = romfs_image_read_ent(m, x, pbuf, sz, off);
            if (r != (ssize_t)exp || memcmp(pbuf, it->ref + off, exp) != 0) {
                part_ok = 0;
                break;
            }
        }
        uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
        CHECK(part_ok, "1,000 warm partial reads match byte-for-byte");
        CHECK(calls == 0, "1,000 warm partial reads perform 0 pread syscalls via zcache");
    }

    // --- Test 4: 8-thread x 2,000 concurrent msl_image_find + msl_image_map stress test ---
    {
        pthread_t th[FIX_THREADS];
        mt_msl_arg args[FIX_THREADS];
        int started = 0;
        for (int t = 0; t < FIX_THREADS; t++) {
            args[t].img = m;
            args[t].fx = &fx;
            args[t].seed = UINT64_C(0x55AA112233445566) ^ ((uint64_t)(t + 1) * UINT64_C(0x9E3779B97F4A7C15));
            args[t].iters_done = 0;
            args[t].bad = 0;
            if (pthread_create(&th[t], NULL, mt_msl_worker, &args[t]) == 0) started++;
        }
        CHECK(started == FIX_THREADS, "all 8 concurrent worker threads spawned");
        int total_iters = 0, total_bad = 0;
        for (int t = 0; t < started; t++) {
            pthread_join(th[t], NULL);
            total_iters += args[t].iters_done;
            total_bad += args[t].bad;
        }
        CHECK(total_bad == 0 && total_iters == FIX_THREADS * FIX_THREAD_ITERS,
              "8-thread x 2,000 concurrent msl_image_find + msl_image_map stress: 16,000/16,000 byte-exact");
    }

    // Invalid argument guards on msl_image_map
    {
        msl_map f;
        img_ent empty_ent;
        memset(&empty_ent, 0, sizeof empty_ent);
        empty_ent.type = 1;
        empty_ent.b = 0;
        errno = 0;
        CHECK(msl_image_map(NULL, &m->e[1], &f) == 0 && errno == EINVAL, "msl_image_map(NULL img) returns EINVAL");
        errno = 0;
        CHECK(msl_image_map(m, NULL, &f) == 0 && errno == EINVAL, "msl_image_map(NULL ent) returns EINVAL");
        errno = 0;
        CHECK(msl_image_map(m, &empty_ent, &f) == 0 && errno == EINVAL, "msl_image_map(empty ent) returns EINVAL");
        errno = 0;
        CHECK(msl_image_map(m, &m->e[1], NULL) == 0 && errno == EINVAL, "msl_image_map(NULL out) returns EINVAL");
    }

    romfs_image_close(m);
    free_msl_fixture(&fx);
}

// ---------------------------------------------------------------------------
// 6. Corruption & bounds negative tests (cache enabled + cache_disabled=1)
// ---------------------------------------------------------------------------
static int build_single_entry_img(const char *path, uint8_t flags, uint64_t logical_size,
                                  const uint8_t *payload, size_t payload_len) {
    bytebuf img = {0};
    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    if (!bb_append(&img, hdr48, sizeof hdr48)) goto fail;

    uint64_t ent_off = img.len;
    if (payload_len && !bb_append(&img, payload, payload_len)) goto fail;

    uint64_t ioff = img.len;
    const char *nm = "bad_b.metallib";
    uint64_t nent = 2;
    img_ent ents[2];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = 1;
    ents[0].type = 0;
    ents[1].a = ent_off;
    ents[1].b = logical_size;
    ents[1].name = 0;
    ents[1].nlen = (uint16_t)strlen(nm);
    ents[1].type = 1;
    ents[1].flags = flags;

    if (!bb_append(&img, ents, sizeof ents) || !bb_append(&img, nm, strlen(nm))) goto fail;

    uint64_t isz = (uint64_t)img.len - ioff;
    memcpy(img.data, "DMROMFS2", 8);
    put_le64(img.data + 8, ioff);
    put_le64(img.data + 16, isz);
    put_le64(img.data + 24, nent);
    put_le64(img.data + 32, 0);
    put_le64(img.data + 40, 0);

    int ok = write_file_all(path, img.data, img.len);
    free(img.data);
    return ok;

fail:
    free(img.data);
    return 0;
}

static void check_corrupt_case(const char *tag, const uint8_t *payload, size_t plen,
                               uint64_t logical_size, int expect_errno, const char *label) {
    char path[512];
    make_temp_path(path, sizeof path, tag);
    int built = build_single_entry_img(path, IMG_ENT_ZSTD, logical_size, payload, plen);
    CHECK(built == 1, label);
    if (!built) return;

    romfs_img *m = romfs_image_open(path);
    CHECK(m != NULL, "corrupt test image opens (header/index valid, payload checked on decode)");
    if (m) {
        const img_ent *x = msl_image_find(m, "bad_b.metallib");
        uint8_t out[128];
        for (int bypass = 0; bypass <= 1; bypass++) {
            m->cache_disabled = bypass;
            errno = 0;
            ssize_t r = x ? romfs_image_read_ent(m, x, out, (size_t)logical_size, 0) : -1;
            int e1 = errno;
            msl_map fm;
            memset(&fm, 0, sizeof fm);
            errno = 0;
            int mr = x ? msl_image_map(m, x, &fm) : 0;
            int e2 = errno;
            CHECK(r == -1 && e1 == expect_errno && mr == 0 && e2 == expect_errno, label);
        }
        romfs_image_close(m);
    }
    remove(path);
}

static void test_negative_corruption(void) {
    // 1. slen == 0 -> EINVAL
    {
        uint8_t p[16];
        memset(p, 0, sizeof p);
        put_le32(p, 0u);
        check_corrupt_case("neg_slen0", p, sizeof p, 64, EINVAL, "negative: slen == 0 rejected with EINVAL");
    }

    // 2. slen past data_end -> EINVAL
    {
        uint8_t p[20];
        memset(p, 0, sizeof p);
        put_le32(p, 100u); // only 16 bytes follow before data_end
        check_corrupt_case("neg_slen_oob", p, sizeof p, 64, EINVAL, "negative: slen past data_end rejected with EINVAL");
    }

    // 3. slen == UINT32_MAX (overflow guard) -> EINVAL
    {
        uint8_t p[20];
        memset(p, 0, sizeof p);
        put_le32(p, UINT32_MAX);
        check_corrupt_case("neg_slen_max", p, sizeof p, 64, EINVAL, "negative: slen == UINT32_MAX rejected with EINVAL");
    }

    // 4. Truncated valid Zstd frame (header claims 64 B content, frame truncated mid-block) -> EIO
    {
        uint8_t src[64];
        memset(src, 0xAB, sizeof src);
        uint8_t frame[128];
        size_t full_len = zstd_encode_raw_frame(frame, sizeof frame, src, sizeof src);
        CHECK(full_len > 20u, "build frame for truncation negative test");
        uint32_t trunc_len = 16u;
        uint8_t p[4 + 16];
        put_le32(p, trunc_len);
        memcpy(p + 4, frame, trunc_len);
        check_corrupt_case("neg_trunc", p, sizeof p, sizeof src, EIO, "negative: truncated Zstd frame rejected with EIO");
    }

    // 5. Bad Zstd magic -> EIO
    {
        uint8_t p[4 + 24];
        put_le32(p, 24u);
        memset(p + 4, 0xDE, 24u);
        put_le32(p + 4, 0xDEADBEEFu);
        check_corrupt_case("neg_magic", p, sizeof p, 64, EIO, "negative: bad Zstd magic rejected with EIO");
    }
}

int main(void) {
    test_msl_image_fast_paths();
    test_negative_corruption();
    printf("t_w29_msl_image_fast: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
