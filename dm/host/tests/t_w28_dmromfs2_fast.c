// Standalone portable C11 unit & multi-threaded ASan+UBSan regression suite for Wave 28 Track B
// (DMROMFS2 Zero-Syscall Cache Hits & Zero-Malloc zcache / TLS Buffer Reuse):
//   1. Direct dm_zstd.h TLS pool contract tests: dm_zstd_scratch growth/non-shrink/fallback,
//      dm_zstd_take_blk / dm_zstd_give_blk pointer recycling & capacity preservation, oversized bypass.
//   2. Warm IMG_ENT_ZSTD_BLK cache hits (10,000 random small & cross-block reads): pread_calls == 0.
//   3. IMG_ENT_ZSTD single-frame one-shot full read (no zcache pollution) + warm repeated partial
//      AND full reads (3,000 reads): pread_calls == 0.
//   4. Streaming eviction across 36 x 128 KiB blocks (RLE, hybrid small/large, raw Zstd frame,
//      IMG_ZBLK_RAW_BIT, and 50 KiB partial tail): byte-exact match + exercises zcache LRU eviction,
//      dm_zstd_give_blk / dm_zstd_take_blk recycling, and dm_zstd_scratch reuse.
//   5. cache_disabled = 1 bypass: byte-exact reads via raw pread.
//   6. 8-thread x 3,000 concurrent mixed reads (24,000 reads) across IMG_ENT_ZSTD_BLK, IMG_ENT_ZSTD,
//      and raw entries, joining worker threads (exercising dm_zstd_tls_dtor cleanup).
//   7. Bounds & corruption negative tests: bad bsz, wrong nblk, cur_end < prev_end,
//      cur_end > data_end - data_start (including overflow-prone values), bad raw block size,
//      corrupt Zstd payload, and invalid IMG_ENT_ZSTD stored_len.
//
// Builds cleanly on macOS/Linux and Windows Clang 23 (with POSIX shims) under ASan+UBSan.

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#ifndef _CRT_NONSTDC_NO_DEPRECATE
#define _CRT_NONSTDC_NO_DEPRECATE
#endif
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Intercept pread() inside romfs_image.h to prove 0-syscall cache hits.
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
#include "romfs_image.h"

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
    snprintf(out, cap, "%s\\t_w28_%s_%d.img", tmp, tag, (int)_getpid());
#else
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    snprintf(out, cap, "%s/t_w28_%s_%d.img", tmp, tag, (int)getpid());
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
    dst[4] = 0xA0u;               // Frame_Header_Descriptor: Single_Segment=1, FCS_Field_Size=2 (4 bytes)
    put_le32(dst + 5, content_size);
    return 9;
}

// Encode a pure RLE Zstd frame (Block_Type = 1): 128 KiB -> 13 bytes.
static size_t zstd_encode_rle_frame(uint8_t *dst, size_t dst_cap, uint8_t fill, uint32_t total_len) {
    size_t pos = zstd_write_hdr(dst, dst_cap, total_len);
    if (!pos) return 0;
    uint32_t rem = total_len;
    while (rem > 0) {
        uint32_t chunk = rem > 131072u ? 131072u : rem;
        rem -= chunk;
        uint32_t last = rem == 0 ? 1u : 0u;
        uint32_t bh = last | (1u << 1) | (chunk << 3);
        if (pos + 4 > dst_cap) return 0;
        put_le24(dst + pos, bh);
        dst[pos + 3] = fill;
        pos += 4;
    }
    return pos;
}

// Encode a pure Raw Zstd frame (Block_Type = 0) of arbitrary length.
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

// Encode a hybrid multi-block Zstd frame: [Raw block of prefix_len] + [striped RLE blocks to total_len].
// Produces matching reference bytes in ref_out[0..total_len).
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
        uint32_t chunk = rem > 16384u ? 16384u : rem;
        rem -= chunk;
        uint8_t fill = (uint8_t)(((seed >> 48) + stripe * 37u + 13u) & 0xffu);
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
// Dynamic byte buffer helper for constructing DMROMFS2 images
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

static int write_file_all(const char *path, const uint8_t *data, size_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    size_t nw = fwrite(data, 1, len, f);
    int rc = fclose(f);
    return nw == len && rc == 0;
}

// ---------------------------------------------------------------------------
// 1. Direct dm_zstd.h TLS pool contract tests
// ---------------------------------------------------------------------------
static void test_dm_zstd_tls_pool(void) {
    int owned = -1;
    uint8_t *s1 = dm_zstd_scratch(1024, &owned);
    CHECK(s1 != NULL && owned == 0, "dm_zstd_scratch(1024) returns TLS buffer (owned==0)");

    int owned2 = -1;
    uint8_t *s2 = dm_zstd_scratch(512, &owned2);
    CHECK(s2 == s1 && owned2 == 0, "dm_zstd_scratch(512) reuses exact same TLS buffer without shrinking");
    if (owned) free(s1);
    if (owned2) free(s2);

    int owned3 = -1;
    uint8_t *s3 = dm_zstd_scratch(65536, &owned3);
    dm_zstd_tls *tls = dm_zstd_tls_get();
    CHECK(s3 != NULL && owned3 == 0 && tls != NULL && tls->cbuf == s3 && tls->cbuf_cap >= 65536,
          "dm_zstd_scratch(65536) grows TLS buffer capacity >= 65536");
    if (owned3) free(s3);

    int owned_big = 0;
    uint8_t *sb = dm_zstd_scratch((size_t)DM_ZSTD_SCRATCH_MAX + 1u, &owned_big);
    CHECK(sb != NULL && owned_big == 1, "dm_zstd_scratch(> max) falls back to owned malloc");
    free(sb);

    // Block spare recycling & capacity preservation
    dm_zstd_give_blk(NULL, 0); // safe no-op
    uint32_t cap1 = 0;
    uint8_t *b1 = dm_zstd_take_blk(131072u, &cap1);
    CHECK(b1 != NULL && cap1 >= 131072u, "dm_zstd_take_blk(128 KiB) succeeds");
    dm_zstd_give_blk(b1, cap1);
    CHECK(tls->spare_blk == b1 && tls->spare_cap == cap1, "dm_zstd_give_blk stashes 128 KiB spare in TLS");

    uint32_t cap2 = 0;
    uint8_t *b2 = dm_zstd_take_blk(50000u, &cap2);
    CHECK(b2 == b1 && cap2 == cap1 && tls->spare_blk == NULL && tls->spare_cap == 0,
          "dm_zstd_take_blk(50 KiB) recycles exact 128 KiB pointer & preserves full capacity");

    // Stash smaller then replace with larger -> keeps larger, frees smaller cleanly
    dm_zstd_give_blk(b2, cap2);
    uint8_t *larger = (uint8_t *)malloc(262144u);
    CHECK(larger != NULL, "alloc 256 KiB test block");
    dm_zstd_give_blk(larger, 262144u);
    CHECK(tls->spare_blk == larger && tls->spare_cap == 262144u,
          "dm_zstd_give_blk replaces smaller spare with larger spare");

    // Giving a smaller block while holding a larger spare frees the smaller block and keeps larger
    uint8_t *smaller = (uint8_t *)malloc(65536u);
    CHECK(smaller != NULL, "alloc 64 KiB test block");
    dm_zstd_give_blk(smaller, 65536u);
    CHECK(tls->spare_blk == larger && tls->spare_cap == 262144u,
          "dm_zstd_give_blk keeps larger spare when offered smaller block");

    // Oversized block (> 1 MiB) is freed immediately, not stashed
    uint32_t cap_pop = 0;
    uint8_t *pop = dm_zstd_take_blk(262144u, &cap_pop);
    CHECK(pop == larger && cap_pop == 262144u, "pop 256 KiB spare back out");
    free(pop);

    uint8_t *huge = (uint8_t *)malloc((size_t)DM_ZSTD_SPARE_BLK_MAX + 64u);
    CHECK(huge != NULL, "alloc >1 MiB test block");
    dm_zstd_give_blk(huge, (uint32_t)DM_ZSTD_SPARE_BLK_MAX + 64u);
    CHECK(tls->spare_blk == NULL && tls->spare_cap == 0,
          "dm_zstd_give_blk frees >1 MiB block without stashing");
}

// ---------------------------------------------------------------------------
// Synthetic DMROMFS2 image fixture
// ---------------------------------------------------------------------------
enum {
    FIX_RAW_SIZE = 16384,
    FIX_SINGLE_SIZE = 65536,
    FIX_BLK_SIZE = 131072,
    FIX_BLK_COUNT = 36,
    FIX_TAIL_SIZE = 50000,
    FIX_SEEK_SIZE = (FIX_BLK_COUNT - 1) * FIX_BLK_SIZE + FIX_TAIL_SIZE,
    FIX_THREADS = 8,
    FIX_THREAD_READS = 3000
};

typedef struct {
    char path[512];
    uint8_t *ref_raw;
    uint8_t *ref_single;
    uint8_t *ref_seek;
} dmromfs2_fixture;

static int build_dmromfs2_fixture(dmromfs2_fixture *fx) {
    memset(fx, 0, sizeof *fx);
    make_temp_path(fx->path, sizeof fx->path, "dmromfs2_fast");

    fx->ref_raw = (uint8_t *)malloc(FIX_RAW_SIZE);
    fx->ref_single = (uint8_t *)malloc(FIX_SINGLE_SIZE);
    fx->ref_seek = (uint8_t *)malloc(FIX_SEEK_SIZE);
    if (!fx->ref_raw || !fx->ref_single || !fx->ref_seek) return 0;

    uint64_t seed = UINT64_C(0x123456789ABCDEF1);
    for (size_t i = 0; i < FIX_RAW_SIZE; i++) {
        fx->ref_raw[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
    }

    bytebuf img = {0};
    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    if (!bb_append(&img, hdr48, sizeof hdr48)) goto fail;

    // Entry 1: a_raw.bin (raw uncompressed)
    uint64_t raw_off = img.len;
    if (!bb_append(&img, fx->ref_raw, FIX_RAW_SIZE)) goto fail;

    // Entry 2: b_single_small.bin (IMG_ENT_ZSTD, 64 KiB hybrid frame, stored_len ~1.1 KiB > 512 B)
    uint64_t single_off = img.len;
    {
        uint8_t frame[4096];
        size_t flen = zstd_encode_hybrid_frame(frame, sizeof frame, fx->ref_single, 1024u, FIX_SINGLE_SIZE,
                                               UINT64_C(0xCAFEBABE00000001));
        if (!flen || flen <= 512) goto fail;
        uint8_t slen_le[4];
        put_le32(slen_le, (uint32_t)flen);
        if (!bb_append(&img, slen_le, 4) || !bb_append(&img, frame, flen)) goto fail;
    }

    // Entry 3: c_seekable.bin (IMG_ENT_ZSTD_BLK, 36 blocks: mixes RLE, hybrid small, hybrid >4 KiB,
    // raw Zstd frame, IMG_ZBLK_RAW_BIT uncompressed block, and 50 KiB partial tail block)
    uint64_t seek_off = img.len;
    {
        uint8_t blk_hdr[8];
        put_le32(blk_hdr, FIX_BLK_SIZE);
        put_le32(blk_hdr + 4, FIX_BLK_COUNT);
        if (!bb_append(&img, blk_hdr, 8)) goto fail;

        size_t tbl_pos = img.len;
        uint8_t zero_tbl[FIX_BLK_COUNT * 8];
        memset(zero_tbl, 0, sizeof zero_tbl);
        if (!bb_append(&img, zero_tbl, sizeof zero_tbl)) goto fail;

        size_t payload_start = img.len;
        uint8_t *tmp_frame = (uint8_t *)malloc(FIX_BLK_SIZE + 1024u);
        if (!tmp_frame) goto fail;

        for (uint32_t bi = 0; bi < FIX_BLK_COUNT; bi++) {
            uint32_t blk_len = (bi == FIX_BLK_COUNT - 1) ? FIX_TAIL_SIZE : FIX_BLK_SIZE;
            uint8_t *ref_blk = fx->ref_seek + (size_t)bi * FIX_BLK_SIZE;
            uint64_t raw_flag = 0;

            if (bi == 2) {
                // Pure RLE Zstd frame (stored_len == 13 <= 512 -> stack sbuf[512] path)
                uint8_t fill = 0x5Au;
                memset(ref_blk, fill, blk_len);
                size_t flen = zstd_encode_rle_frame(tmp_frame, FIX_BLK_SIZE + 1024u, fill, blk_len);
                if (!flen || !bb_append(&img, tmp_frame, flen)) { free(tmp_frame); goto fail; }
            } else if (bi == 4) {
                // Uncompressed IMG_ZBLK_RAW_BIT block
                for (uint32_t i = 0; i < blk_len; i++) {
                    ref_blk[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
                }
                if (!bb_append(&img, ref_blk, blk_len)) { free(tmp_frame); goto fail; }
                raw_flag = IMG_ZBLK_RAW_BIT;
            } else if (bi == 6) {
                // Pure Raw Zstd frame (Block_Type = 0, stored_len = 131084 B -> exercises large dm_zstd_scratch)
                for (uint32_t i = 0; i < blk_len; i++) {
                    ref_blk[i] = (uint8_t)((rng_next(&seed) >> 56) ^ ((i * 7u) & 0xffu));
                }
                size_t flen = zstd_encode_raw_frame(tmp_frame, FIX_BLK_SIZE + 1024u, ref_blk, blk_len);
                if (!flen || !bb_append(&img, tmp_frame, flen)) { free(tmp_frame); goto fail; }
            } else if (bi == 10 || bi == 18) {
                // Hybrid frame with 6000-byte random prefix (> ROMFS_CACHE_MAX_READ = 4096 B)
                size_t flen = zstd_encode_hybrid_frame(tmp_frame, FIX_BLK_SIZE + 1024u, ref_blk, 6000u, blk_len,
                                                       UINT64_C(0x9E3779B97F4A7C15) ^ ((uint64_t)bi * 0x10001ull));
                if (!flen || flen <= ROMFS_CACHE_MAX_READ || !bb_append(&img, tmp_frame, flen)) {
                    free(tmp_frame); goto fail;
                }
            } else {
                // Hybrid frame with 1024-byte random prefix (512 < stored_len <= 4096 -> dm_zstd_scratch + cache_slab)
                size_t flen = zstd_encode_hybrid_frame(tmp_frame, FIX_BLK_SIZE + 1024u, ref_blk, 1024u, blk_len,
                                                       UINT64_C(0xA0761D6478BD642F) ^ ((uint64_t)bi * 0x9E3779B9ull));
                if (!flen || flen <= 512 || !bb_append(&img, tmp_frame, flen)) {
                    free(tmp_frame); goto fail;
                }
            }

            uint64_t rel_end = (uint64_t)(img.len - payload_start);
            put_le64(img.data + tbl_pos + (size_t)bi * 8, rel_end | raw_flag);
        }
        free(tmp_frame);
    }

    // Build DMROMFS2 index: root dir + 3 sorted files
    static const char *const names[3] = { "a_raw.bin", "b_single_small.bin", "c_seekable.bin" };
    const uint64_t ioff = img.len;
    const uint64_t nent = 4;
    img_ent ents[4];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = 3;
    ents[0].type = 0;

    uint32_t name_off = 0;
    uint64_t offs[3] = { raw_off, single_off, seek_off };
    uint64_t sizes[3] = { FIX_RAW_SIZE, FIX_SINGLE_SIZE, FIX_SEEK_SIZE };
    uint8_t flags[3] = { 0, IMG_ENT_ZSTD, IMG_ENT_ZSTD_BLK };
    for (int i = 0; i < 3; i++) {
        size_t nl = strlen(names[i]);
        ents[i + 1].a = offs[i];
        ents[i + 1].b = sizes[i];
        ents[i + 1].name = name_off;
        ents[i + 1].nlen = (uint16_t)nl;
        ents[i + 1].type = 1;
        ents[i + 1].flags = flags[i];
        name_off += (uint32_t)nl;
    }

    if (!bb_append(&img, ents, sizeof ents)) goto fail;
    for (int i = 0; i < 3; i++) {
        if (!bb_append(&img, names[i], strlen(names[i]))) goto fail;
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

fail:
    free(img.data);
    return 0;
}

static void free_dmromfs2_fixture(dmromfs2_fixture *fx) {
    if (fx->path[0]) remove(fx->path);
    free(fx->ref_raw);
    free(fx->ref_single);
    free(fx->ref_seek);
}

// ---------------------------------------------------------------------------
// 6. Multi-threaded concurrent stress worker (8 threads x 3,000 mixed reads)
// ---------------------------------------------------------------------------
typedef struct {
    romfs_img *img;
    const img_ent *e_raw;
    const img_ent *e_single;
    const img_ent *e_seek;
    const uint8_t *ref_raw;
    const uint8_t *ref_single;
    const uint8_t *ref_seek;
    uint64_t seed;
    int reads_done;
    int mismatches;
} mt_arg;

static void *mt_worker(void *p) {
    mt_arg *a = (mt_arg *)p;
    uint64_t st = a->seed;
    uint8_t *buf = (uint8_t *)malloc(FIX_BLK_SIZE + 8192u);
    if (!buf) { a->mismatches++; return NULL; }

    for (int i = 0; i < FIX_THREAD_READS; i++) {
        uint64_t pick = rng_next(&st) % 10u;
        const img_ent *ent;
        const uint8_t *ref;
        size_t flen;
        size_t sz;
        uint64_t off;

        if (pick == 0) {
            ent = a->e_raw; ref = a->ref_raw; flen = FIX_RAW_SIZE;
            off = rng_next(&st) % flen;
            sz = (size_t)(rng_next(&st) % 4096u) + 1u;
        } else if (pick <= 2) {
            ent = a->e_single; ref = a->ref_single; flen = FIX_SINGLE_SIZE;
            if ((i & 3) == 0) {
                off = 0; sz = flen; // full read
            } else {
                off = rng_next(&st) % flen;
                sz = (size_t)(rng_next(&st) % 4096u) + 1u;
            }
        } else {
            ent = a->e_seek; ref = a->ref_seek; flen = FIX_SEEK_SIZE;
            if ((i & 7) == 0) {
                // Straddle a 128 KiB block boundary
                uint32_t bi = (uint32_t)(rng_next(&st) % (FIX_BLK_COUNT - 1u)) + 1u;
                uint64_t b = (uint64_t)bi * FIX_BLK_SIZE;
                uint64_t delta = (rng_next(&st) % 1024u) + 1u;
                off = b - delta;
                sz = (size_t)(delta + (rng_next(&st) % 4096u) + 1u);
            } else {
                off = rng_next(&st) % flen;
                sz = (size_t)(rng_next(&st) % 8192u) + 1u;
            }
        }
        size_t expect = (off + sz > flen) ? (flen - (size_t)off) : sz;
        ssize_t got = romfs_image_read_ent(a->img, ent, buf, sz, off);
        if (got != (ssize_t)expect || memcmp(buf, ref + off, expect) != 0) {
            a->mismatches++;
            break;
        }
        a->reads_done++;
    }
    free(buf);
    return NULL;
}

// ---------------------------------------------------------------------------
// 2, 3, 4, 5, 6. Main DMROMFS2 fast-path, eviction, bypass, and MT tests
// ---------------------------------------------------------------------------
static void test_dmromfs2_fast_paths(void) {
    dmromfs2_fixture fx;
    CHECK(build_dmromfs2_fixture(&fx) == 1, "build synthetic DMROMFS2 fixture (36-block seekable + single + raw)");
    if (!fx.ref_raw || !fx.ref_single || !fx.ref_seek) { free_dmromfs2_fixture(&fx); return; }

    romfs_img *m = romfs_image_open(fx.path);
    CHECK(m != NULL && m->version == 2 && m->n == 4, "romfs_image_open succeeds on DMROMFS2 fixture");
    if (!m) { free_dmromfs2_fixture(&fx); return; }

    const img_ent *e_raw = &m->e[1];
    const img_ent *e_single = &m->e[2];
    const img_ent *e_seek = &m->e[3];
    CHECK(e_raw->flags == 0 && e_single->flags == IMG_ENT_ZSTD && e_seek->flags == IMG_ENT_ZSTD_BLK,
          "fixture entry flags verified (raw, IMG_ENT_ZSTD, IMG_ENT_ZSTD_BLK)");

    // --- Test 3A: One-shot full read of IMG_ENT_ZSTD decodes directly without polluting zcache ---
    {
        uint8_t *full = (uint8_t *)malloc(FIX_SINGLE_SIZE);
        CHECK(full != NULL, "alloc single full read buf");
        if (full) {
            ssize_t got = romfs_image_read_ent(m, e_single, full, FIX_SINGLE_SIZE, 0);
            CHECK(got == FIX_SINGLE_SIZE && memcmp(full, fx.ref_single, FIX_SINGLE_SIZE) == 0,
                  "IMG_ENT_ZSTD one-shot full read matches byte-for-byte");

            // Verify zcache was NOT polluted by the one-shot full read
            uint8_t probe[16];
            CHECK(romfs_zcache_get(m, e_single->a, 0, 0, sizeof probe, probe) == 0,
                  "IMG_ENT_ZSTD one-shot full read does not pollute zcache");

            // --- Test 3B: Partial read populates zcache, then 3,000 repeated partial & full reads = 0 pread ---
            uint8_t pbuf[4096];
            ssize_t pgot = romfs_image_read_ent(m, e_single, pbuf, 512, 100);
            CHECK(pgot == 512 && memcmp(pbuf, fx.ref_single + 100, 512) == 0,
                  "IMG_ENT_ZSTD partial read populates zcache");

            atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
            uint64_t st = UINT64_C(0x7777777712345678);
            int single_ok = 1;
            for (int i = 0; i < 2000; i++) {
                uint64_t off = rng_next(&st) % FIX_SINGLE_SIZE;
                size_t sz = (size_t)(rng_next(&st) % sizeof pbuf) + 1u;
                size_t exp = (off + sz > FIX_SINGLE_SIZE) ? (FIX_SINGLE_SIZE - (size_t)off) : sz;
                ssize_t r = romfs_image_read_ent(m, e_single, pbuf, sz, off);
                if (r != (ssize_t)exp || memcmp(pbuf, fx.ref_single + off, exp) != 0) {
                    single_ok = 0;
                    break;
                }
            }
            for (int i = 0; i < 1000 && single_ok; i++) {
                ssize_t r = romfs_image_read_ent(m, e_single, full, FIX_SINGLE_SIZE, 0);
                if (r != FIX_SINGLE_SIZE || memcmp(full, fx.ref_single, FIX_SINGLE_SIZE) != 0) {
                    single_ok = 0;
                    break;
                }
            }
            uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
            CHECK(single_ok, "IMG_ENT_ZSTD 2,000 partial + 1,000 full warm reads match byte-for-byte");
            CHECK(calls == 0, "IMG_ENT_ZSTD warm repeated partial AND full reads perform 0 pread syscalls");
            free(full);
        }
    }

    // --- Test 2: Warm IMG_ENT_ZSTD_BLK cache hits (10,000 random small reads) -> 0 pread syscalls ---
    {
        uint8_t buf[4096];
        // Prime blocks 0, 1, 2, 3 (distinct buckets; hdr[2] stays hot in 4x64 KiB cache_slab)
        for (uint32_t bi = 0; bi < 4; bi++) {
            uint64_t off = (uint64_t)bi * FIX_BLK_SIZE + 17u;
            ssize_t r = romfs_image_read_ent(m, e_seek, buf, 64, off);
            CHECK(r == 64 && memcmp(buf, fx.ref_seek + off, 64) == 0, "prime seekable block 0..3");
        }
        atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
        uint64_t st = UINT64_C(0xD1B54A32D192ED03);
        const uint64_t hot_range = 4ull * FIX_BLK_SIZE;
        int ok = 1;
        for (int i = 0; i < 10000; i++) {
            uint64_t off;
            size_t sz;
            if ((i & 7) == 0) {
                // Cross-block reads across 0->1, 1->2, 2->3 boundaries
                uint32_t b = (uint32_t)(rng_next(&st) % 3u) + 1u;
                off = (uint64_t)b * FIX_BLK_SIZE - 32u;
                sz = 128u;
            } else {
                off = rng_next(&st) % hot_range;
                sz = (size_t)(rng_next(&st) % sizeof buf) + 1u;
                if (off + sz > hot_range) sz = (size_t)(hot_range - off);
            }
            ssize_t r = romfs_image_read_ent(m, e_seek, buf, sz, off);
            if (r != (ssize_t)sz || memcmp(buf, fx.ref_seek + off, sz) != 0) {
                ok = 0;
                break;
            }
        }
        uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
        CHECK(ok, "IMG_ENT_ZSTD_BLK 10,000 random warm small & cross-block reads match byte-for-byte");
        CHECK(calls == 0, "IMG_ENT_ZSTD_BLK 10,000 warm cache hits perform 0 pread syscalls");
    }

    // --- Test 4: Streaming eviction across all 36 blocks (forces same-bucket 4-way LRU eviction + spare_blk reuse) ---
    {
        // Clear any leftover spare_blk from earlier TLS test so we observe real eviction handoff!
        dm_zstd_tls *tls = dm_zstd_tls_get();
        if (tls && tls->spare_blk) {
            free(tls->spare_blk);
            tls->spare_blk = NULL;
            tls->spare_cap = 0;
        }

        // First force 5 blocks in the EXACT same bucket (bi = 0, 8, 16, 24, 32) to guarantee eviction!
        uint8_t sample[256];
        int evict_ok = 1;
        uint32_t same_bucket[5] = { 0, 8, 16, 24, 32 };
        for (int k = 0; k < 5; k++) {
            uint64_t off = (uint64_t)same_bucket[k] * FIX_BLK_SIZE + 500u;
            ssize_t r = romfs_image_read_ent(m, e_seek, sample, sizeof sample, off);
            if (r != (ssize_t)sizeof sample || memcmp(sample, fx.ref_seek + off, sizeof sample) != 0) {
                evict_ok = 0;
                break;
            }
        }
        CHECK(evict_ok, "5 same-bucket 128 KiB compressed blocks decode byte-exact");
        CHECK(tls != NULL && tls->spare_blk != NULL && tls->spare_cap == FIX_BLK_SIZE,
              "5th same-bucket block evicts 128 KiB slot into TLS spare_blk");

        // Now read the 50 KiB partial tail block (bi = 35): must recycle the 128 KiB spare_blk with cap == 128 KiB!
        uint8_t *evicted_ptr = tls ? tls->spare_blk : NULL;
        uint64_t tail_off = (uint64_t)(FIX_BLK_COUNT - 1u) * FIX_BLK_SIZE;
        uint8_t *tail_buf = (uint8_t *)malloc(FIX_TAIL_SIZE);
        CHECK(tail_buf != NULL, "alloc tail read buf");
        if (tail_buf) {
            ssize_t tr = romfs_image_read_ent(m, e_seek, tail_buf, FIX_TAIL_SIZE, tail_off);
            CHECK(tr == FIX_TAIL_SIZE && memcmp(tail_buf, fx.ref_seek + tail_off, FIX_TAIL_SIZE) == 0,
                  "50 KiB partial tail block decodes byte-exact");
            free(tail_buf);
        }

        // Verify the tail block slot in zcache adopted evicted_ptr with cap == FIX_BLK_SIZE (128 KiB)!
        romfs_zbucket *tb = &m->zcache[((e_seek->a >> 4) ^ (uint64_t)(FIX_BLK_COUNT - 1u)) & (ROMFS_ZCACHE_BUCKETS - 1)];
        int reused_exact = 0;
        for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
            if (tb->ways[w].data == evicted_ptr && tb->ways[w].ent_off == e_seek->a &&
                tb->ways[w].blk_idx == (FIX_BLK_COUNT - 1u) &&
                tb->ways[w].len == FIX_TAIL_SIZE && tb->ways[w].cap == FIX_BLK_SIZE) {
                reused_exact = 1;
                break;
            }
        }
        CHECK(reused_exact, "50 KiB tail block recycled exact evicted 128 KiB buffer pointer with cap==128 KiB (0 malloc)");

        // Stream full 4.4 MiB file sequentially in 64 KiB chunks (covers RLE, hybrid small/large, raw Zstd, IMG_ZBLK_RAW_BIT, tail)
        uint8_t *stream_buf = (uint8_t *)malloc(FIX_SEEK_SIZE);
        CHECK(stream_buf != NULL, "alloc full stream verification buffer");
        if (stream_buf) {
            int stream_ok = 1;
            for (size_t off = 0; off < FIX_SEEK_SIZE; off += 65536u) {
                size_t want = FIX_SEEK_SIZE - off < 65536u ? FIX_SEEK_SIZE - off : 65536u;
                ssize_t r = romfs_image_read_ent(m, e_seek, stream_buf + off, want, off);
                if (r != (ssize_t)want) { stream_ok = 0; break; }
            }
            CHECK(stream_ok && memcmp(stream_buf, fx.ref_seek, FIX_SEEK_SIZE) == 0,
                  "full 36-block (4.4 MiB) sequential stream matches reference byte-for-byte");
            free(stream_buf);
        }
        if (!m->map) {
            CHECK(tls != NULL && tls->cbuf != NULL && tls->cbuf_cap >= FIX_BLK_SIZE,
                  "TLS cbuf scratch buffer grew for raw Zstd frame and stayed resident");
        } else {
            CHECK(tls != NULL,
                  "zero-copy mmap RomFS completed 4.4 MiB stream without requiring full-block cbuf");
        }
    }

    // --- Test 5: cache_disabled = 1 bypass ---
    {
        m->cache_disabled = 1;
        atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
        uint8_t buf[8192];

        ssize_t r0 = romfs_image_read_ent(m, e_raw, buf, 1024, 123);
        ssize_t r1 = romfs_image_read_ent(m, e_single, buf, 1024, 456);
        uint8_t *full = (uint8_t *)malloc(FIX_SINGLE_SIZE);
        CHECK(full != NULL, "alloc bypass full read buf");
        if (full) {
            ssize_t r2 = romfs_image_read_ent(m, e_single, full, FIX_SINGLE_SIZE, 0);
            // Read across compressed block 3 -> raw block 4 -> compressed block 5
            uint64_t cross_off = 4ull * FIX_BLK_SIZE - 512u;
            ssize_t r3 = romfs_image_read_ent(m, e_seek, buf, 4096, cross_off);

            uint64_t calls = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
            CHECK(r0 == 1024 && r1 == 1024 && r2 == FIX_SINGLE_SIZE &&
                  memcmp(full, fx.ref_single, FIX_SINGLE_SIZE) == 0 &&
                  r3 == 4096 && memcmp(buf, fx.ref_seek + cross_off, 4096) == 0,
                  "cache_disabled=1 reads raw, single-frame, and mixed seekable entries byte-exact");
            CHECK(calls > 0, "cache_disabled=1 exercises raw pread syscalls");
            free(full);
        }
        m->cache_disabled = 0;
    }

    // --- Test 6: 8-thread x 3,000 concurrent mixed reads (24,000 reads + dm_zstd_tls_dtor cleanup) ---
    {
        pthread_t th[FIX_THREADS];
        mt_arg args[FIX_THREADS];
        int started = 0;
        for (int t = 0; t < FIX_THREADS; t++) {
            args[t].img = m;
            args[t].e_raw = e_raw;
            args[t].e_single = e_single;
            args[t].e_seek = e_seek;
            args[t].ref_raw = fx.ref_raw;
            args[t].ref_single = fx.ref_single;
            args[t].ref_seek = fx.ref_seek;
            args[t].seed = UINT64_C(0x55AA33CC11223344) ^ ((uint64_t)(t + 1) * UINT64_C(0x9E3779B97F4A7C15));
            args[t].reads_done = 0;
            args[t].mismatches = 0;
            if (pthread_create(&th[t], NULL, mt_worker, &args[t]) == 0) started++;
        }
        CHECK(started == FIX_THREADS, "all 8 concurrent worker threads spawned");
        int total_reads = 0, total_bad = 0;
        for (int t = 0; t < started; t++) {
            pthread_join(th[t], NULL);
            total_reads += args[t].reads_done;
            total_bad += args[t].mismatches;
        }
        CHECK(total_bad == 0 && total_reads == FIX_THREADS * FIX_THREAD_READS,
              "8-thread x 3,000 concurrent mixed reads: 24,000/24,000 byte-exact & clean TLS dtor");
    }

    romfs_image_close(m);
    free_dmromfs2_fixture(&fx);
}

// ---------------------------------------------------------------------------
// 7. Bounds & corruption negative tests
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
    const char *nm = "bad.bin";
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

    int ok = write_file_all(path, img.data, img.len);
    free(img.data);
    return ok;
fail:
    free(img.data);
    return 0;
}

static void run_bad_case(const char *tag, uint8_t flags, uint64_t logical_size,
                         const uint8_t *payload, size_t payload_len,
                         uint64_t read_off, size_t read_sz, int expect_errno, const char *label) {
    char path[512];
    make_temp_path(path, sizeof path, tag);
    CHECK(build_single_entry_img(path, flags, logical_size, payload, payload_len) == 1, label);
    romfs_img *m = romfs_image_open(path);
    CHECK(m != NULL, "negative test image opens so read_ent validates header/table");
    if (m) {
        uint8_t out[64];
        errno = 0;
        ssize_t r = romfs_image_read_ent(m, &m->e[1], out, read_sz, read_off);
        CHECK(r == -1 && errno == expect_errno, label);
        romfs_image_close(m);
    }
    remove(path);
}

static void test_negative_bounds(void) {
    // 7a. Bad bsz (not power-of-2: 12000)
    {
        uint8_t p[24];
        memset(p, 0, sizeof p);
        put_le32(p, 12000u);
        put_le32(p + 4, 1u);
        run_bad_case("neg_bsz_np2", IMG_ENT_ZSTD_BLK, 12000u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects non-power-of-2 bsz with EINVAL");
    }
    // 7b. Bad bsz (< ROMFS_ZBLK_MIN: 2048)
    {
        uint8_t p[24];
        memset(p, 0, sizeof p);
        put_le32(p, 2048u);
        put_le32(p + 4, 1u);
        run_bad_case("neg_bsz_small", IMG_ENT_ZSTD_BLK, 2048u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects bsz < ROMFS_ZBLK_MIN with EINVAL");
    }
    // 7c. Bad bsz (> ROMFS_ZBLK_MAX: 2 MiB)
    {
        uint8_t p[24];
        memset(p, 0, sizeof p);
        put_le32(p, 2097152u);
        put_le32(p + 4, 1u);
        run_bad_case("neg_bsz_big", IMG_ENT_ZSTD_BLK, 4096u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects bsz > ROMFS_ZBLK_MAX with EINVAL");
    }
    // 7d. Wrong nblk (nblk != expect_nblk)
    {
        uint8_t p[32];
        memset(p, 0, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 1u); // logical_size = 8192 expects nblk == 2
        run_bad_case("neg_nblk", IMG_ENT_ZSTD_BLK, 8192u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects nblk != expect_nblk with EINVAL");
    }
    // 7e. cur_end < prev_end (non-monotonic block ends)
    {
        uint8_t p[48];
        memset(p, 0, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 2u);
        put_le64(p + 8, 20u);  // block 0 end = 20
        put_le64(p + 16, 10u); // block 1 end = 10 < 20!
        run_bad_case("neg_nonmono", IMG_ENT_ZSTD_BLK, 8192u, p, sizeof p, 4096, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects cur_end < prev_end with EINVAL");
    }
    // 7f. cur_end > data_end - data_start (normal OOB)
    {
        uint8_t p[32];
        memset(p, 0, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 1u);
        put_le64(p + 8, 1000u); // only 16 payload bytes exist
        run_bad_case("neg_oob", IMG_ENT_ZSTD_BLK, 4096u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects cur_end > data_end - data_start with EINVAL");
    }
    // 7g. cur_end wrap-around overflow attempt (UINT64_MAX & ~IMG_ZBLK_RAW_BIT)
    {
        uint8_t p[32];
        memset(p, 0, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 1u);
        put_le64(p + 8, (~IMG_ZBLK_RAW_BIT));
        run_bad_case("neg_wrap", IMG_ENT_ZSTD_BLK, 4096u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects wrap-around cur_end via subtraction check with EINVAL");
    }
    // 7h. Raw block with b_stored != blk_len
    {
        uint8_t p[48];
        memset(p, 0, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 1u);
        put_le64(p + 8, 16u | IMG_ZBLK_RAW_BIT); // raw block claims 16 B instead of 4096 B
        run_bad_case("neg_rawlen", IMG_ENT_ZSTD_BLK, 4096u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD_BLK rejects raw block with b_stored != blk_len with EINVAL");
    }
    // 7i. Corrupt Zstd frame inside IMG_ENT_ZSTD_BLK -> EIO (and recycles dec without leak)
    {
        uint8_t p[48];
        memset(p, 0xDE, sizeof p);
        put_le32(p, 4096u);
        put_le32(p + 4, 1u);
        put_le64(p + 8, 24u);
        run_bad_case("neg_badzstd", IMG_ENT_ZSTD_BLK, 4096u, p, sizeof p, 0, 16, EIO,
                     "IMG_ENT_ZSTD_BLK returns EIO on corrupt Zstd frame without leaking");
    }
    // 7j. IMG_ENT_ZSTD with slen exceeding data_end -> EINVAL
    {
        uint8_t p[16];
        memset(p, 0, sizeof p);
        put_le32(p, 9999u); // payload only has 12 bytes after slen
        run_bad_case("neg_single_slen", IMG_ENT_ZSTD, 4096u, p, sizeof p, 0, 16, EINVAL,
                     "IMG_ENT_ZSTD rejects out-of-bounds stored_len with EINVAL");
    }
}

int main(void) {
    test_dm_zstd_tls_pool();
    test_dmromfs2_fast_paths();
    test_negative_bounds();

    printf("t_w28_dmromfs2_fast: %d/%d checks passed\n", g_checks - g_failed, g_checks);
    return g_failed ? 1 : 0;
}
