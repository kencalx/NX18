// Wave 39 Track 3 (W39-3) verification suite:
//   1. Lock-free immutable RomFS image path resolution under held g_path_lock (4 worker threads
//      running concurrent OpenFile/ReadFile/GetEntryType/IsMounted/IsPathMounted/OpenDirectory/
//      ReadDirectory/DirCount while main thread holds g_path_lock -> zero deadlock, zero contention),
//      plus verification of all 14 HLE_FORCE_DIRECT promotions.
//   2. Cvar-only overlay conflict rules (cvar_norm_rel / cvar_rel_conflicts: exact file, root dir,
//      parent dirs, unrelated siblings, backslashes, "..") + AOC mount/unmount/remount safety.
//   3. Streaming Zstd prefix decode (> 1 MiB IMG_ENT_ZSTD and IMG_ENT_ZSTD_DICT frames):
//      - 4 MiB IMG_ENT_ZSTD .zs file (starting with Zstd magic 28 B5 2F FD) + 2 MiB IMG_ENT_ZSTD_DICT
//        file with a compressed block referencing a raw-content dictionary.
//      - Byte-exact 4 B (img_head_check), 64 B, 4 KiB, and 64 KiB prefix reads at off=0 and off=4096.
//      - Early-stop pread byte/call proof and timing check (prefix << full decode).
//      - TLS ZSTD_DCtx pristine reset proof across prefix -> full 4 MiB -> full 2 MiB dict -> error -> full.
//      - Multi-threaded concurrent prefix + full decode stress (TSan-clean on macOS, ASan+UBSan on PC).

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#ifndef _CRT_NONSTDC_NO_DEPRECATE
#define _CRT_NONSTDC_NO_DEPRECATE
#endif
#elif !defined(__APPLE__)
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
#ifdef _WIN32
#include <process.h>
#include <windows.h>
#else
#include <time.h>
#endif

// Intercept pread() inside romfs_image.h / hle_fs.c to verify streaming prefix early-stop I/O.
static _Atomic uint64_t g_pread_calls = 0;
static _Atomic uint64_t g_pread_bytes = 0;

static ssize_t count_pread(int fd, void *buf, size_t n, off_t off) {
    atomic_fetch_add_explicit(&g_pread_calls, 1, memory_order_relaxed);
    ssize_t r = pread(fd, buf, n, off);
    if (r > 0) atomic_fetch_add_explicit(&g_pread_bytes, (uint64_t)r, memory_order_relaxed);
    return r;
}

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif

#define pread count_pread
#ifdef __APPLE__
#include "../hle_fs.c"
#else
#include "../romfs_image.h"
#endif
#undef pread

#ifdef __APPLE__
struct dm_flags g_flag;
uint64_t g_t0_ns;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
void dm_guest_write_prepare(void *a, size_t n) { (void)a; (void)n; }
#endif

static uint64_t test_now_ns(void) {
#ifdef __APPLE__
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
#elif defined(_WIN32)
    static LARGE_INTEGER freq;
    LARGE_INTEGER cnt;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&cnt);
    return (uint64_t)((cnt.QuadPart * 1000000000ULL) / (uint64_t)freq.QuadPart);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

static _Atomic int g_checks = 0;
static _Atomic int g_failed = 0;

#define CHECK(cond, label) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_failed, 1, memory_order_relaxed); \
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

// ---------------------------------------------------------------------------
// Dynamic byte buffer + RFC 8878 Zstd frame builders (decoded by zstddeclib.c)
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

static int bb_append_u32(bytebuf *b, uint32_t v) {
    uint8_t tmp[4];
    put_le32(tmp, v);
    return bb_append(b, tmp, 4);
}

static int write_file_all(const char *path, const uint8_t *data, size_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    size_t nw = fwrite(data, 1, len, f);
    int rc = fclose(f);
    return nw == len && rc == 0;
}

static int zstd_append_hdr(bytebuf *b, uint32_t content_size) {
    uint8_t hdr[9];
    put_le32(hdr, 0xFD2FB528u);   // Zstd frame magic
    hdr[4] = 0xA0u;               // Single_Segment=1, FCS_Field_Size=2 (4 bytes), Dict_ID_Flag=0
    put_le32(hdr + 5, content_size);
    return bb_append(b, hdr, sizeof hdr);
}

static int zstd_append_raw_block(bytebuf *b, const uint8_t *src, uint32_t len, int last) {
    uint8_t bh[3];
    put_le24(bh, (uint32_t)(last ? 1u : 0u) | (0u << 1) | (len << 3));
    return bb_append(b, bh, 3) && bb_append(b, src, len);
}

static int zstd_append_rle_block(bytebuf *b, uint8_t fill, uint32_t len, int last) {
    uint8_t blk[4];
    put_le24(blk, (uint32_t)(last ? 1u : 0u) | (1u << 1) | (len << 3));
    blk[3] = fill;
    return bb_append(b, blk, 4);
}

// Build a 4 MiB multi-block Zstd frame (Block 0..2 cover [0..64 KiB] in small raw blocks
// starting with Zstd magic 28 B5 2F FD for img_head_check, followed by 31 x 128 KiB blocks
// totaling 4 MiB with > 2 MiB stored payload so streaming prefix decode clearly stops early).
static int build_big4m_zs_frame(bytebuf *frame_out, uint8_t **ref_out, uint32_t *len_out) {
    const uint32_t total = 4u * 1024u * 1024u;
    uint8_t *ref = (uint8_t *)malloc(total);
    if (!ref) return 0;
    uint64_t seed = UINT64_C(0x39A1B2C3D4E5F607);
    for (uint32_t i = 0; i < 65536u; i++) {
        ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
    }
    // Start with Zstd magic bytes so hle_fs.c img_head_check recognizes a valid .zs payload.
    ref[0] = 0x28u; ref[1] = 0xB5u; ref[2] = 0x2Fu; ref[3] = 0xFDu;

    if (!zstd_append_hdr(frame_out, total)) { free(ref); return 0; }
    // Small initial blocks so 4 B, 64 B, 4 KiB, and 64 KiB prefix reads decode only the prefix.
    if (!zstd_append_raw_block(frame_out, ref, 4096u, 0) ||
        !zstd_append_raw_block(frame_out, ref + 4096u, 12288u, 0) ||
        !zstd_append_raw_block(frame_out, ref + 16384u, 49152u, 0)) {
        free(ref);
        return 0;
    }

    uint32_t pos = 65536u;
    uint32_t blk_idx = 0;
    while (pos < total) {
        uint32_t chunk = (total - pos) > 131072u ? 131072u : (total - pos);
        int last = (pos + chunk == total);
        if ((blk_idx & 1u) == 0u) {
            // Raw 128 KiB block with deterministic pattern (keeps stored_len > 2 MiB).
            for (uint32_t j = 0; j < chunk; j++) {
                ref[pos + j] = (uint8_t)((blk_idx * 41u + j * 13u + 7u) & 0xffu);
            }
            if (!zstd_append_raw_block(frame_out, ref + pos, chunk, last)) { free(ref); return 0; }
        } else {
            // RLE 128 KiB block.
            uint8_t fill = (uint8_t)(0x50u + (blk_idx & 0x3fu));
            memset(ref + pos, fill, chunk);
            if (!zstd_append_rle_block(frame_out, fill, chunk, last)) { free(ref); return 0; }
        }
        pos += chunk;
        blk_idx++;
    }
    *ref_out = ref;
    *len_out = total;
    return 1;
}

// Build a 2 MiB IMG_ENT_ZSTD_DICT frame whose Block 0 is a Compressed Block (Block_Type = 2)
// referencing a raw-content dictionary: 4 raw literals + 1 RLE-coded sequence copying 32 bytes
// from dict[dict_len - 124 .. dict_len - 92). Decoding without the dictionary MUST fail!
static int build_big2m_dict_frame(bytebuf *frame_out, uint8_t **ref_out, uint32_t *len_out,
                                  const uint8_t *dict, size_t dict_len) {
    const uint32_t total = 2u * 1024u * 1024u;
    if (!dict || dict_len < 256u) return 0;
    uint8_t *ref = (uint8_t *)malloc(total);
    if (!ref) return 0;

    // Block 0 output (36 bytes): 4 literal bytes + 32 bytes copied from dictionary at offset 128.
    ref[0] = 0xD1u; ref[1] = 0xC7u; ref[2] = 0x5Au; ref[3] = 0xA5u;
    memcpy(ref + 4, dict + (dict_len - 124u), 32u);

    uint64_t seed = UINT64_C(0xD1C70039CAFEBABE);
    for (uint32_t i = 36u; i < 65536u; i++) {
        ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
    }

    if (!zstd_append_hdr(frame_out, total)) { free(ref); return 0; }

    // Block 0: Compressed Block (11 bytes payload):
    //   Literals_Section: Raw_Literals (type=0, size_fmt=0, regen=4 -> 0x20) + 4 literal bytes.
    //   Sequences_Section: num_seq=1, modes=0x54 (LL/OF/ML all RLE),
    //     LL_code=4 (litlen=4), OF_code=7 (base=128, 7 extra bits), ML_code=29 (matchlen=32),
    //     bitstream=0x83 (sentinel bit 7 + 7-bit extra=3 => offset_value=131 => offset=128).
    uint8_t cblk[3 + 11];
    put_le24(cblk, (0u) | (2u << 1) | (11u << 3));
    cblk[3] = (uint8_t)(4u << 3);
    cblk[4] = ref[0]; cblk[5] = ref[1]; cblk[6] = ref[2]; cblk[7] = ref[3];
    cblk[8] = 1u;
    cblk[9] = 0x54u;
    cblk[10] = 4u;
    cblk[11] = 7u;
    cblk[12] = 29u;
    cblk[13] = 0x83u;
    if (!bb_append(frame_out, cblk, sizeof cblk)) { free(ref); return 0; }

    // Follow with small raw blocks covering up to 64 KiB, then 128 KiB raw/RLE blocks to 2 MiB.
    if (!zstd_append_raw_block(frame_out, ref + 36u, 4096u - 36u, 0) ||
        !zstd_append_raw_block(frame_out, ref + 4096u, 12288u, 0) ||
        !zstd_append_raw_block(frame_out, ref + 16384u, 49152u, 0)) {
        free(ref);
        return 0;
    }

    uint32_t pos = 65536u;
    uint32_t blk_idx = 0;
    while (pos < total) {
        uint32_t chunk = (total - pos) > 131072u ? 131072u : (total - pos);
        int last = (pos + chunk == total);
        if ((blk_idx & 1u) == 0u) {
            for (uint32_t j = 0; j < chunk; j++) {
                ref[pos + j] = (uint8_t)((blk_idx * 29u + j * 17u + 3u) & 0xffu);
            }
            if (!zstd_append_raw_block(frame_out, ref + pos, chunk, last)) { free(ref); return 0; }
        } else {
            uint8_t fill = (uint8_t)(0xA0u + (blk_idx & 0x1fu));
            memset(ref + pos, fill, chunk);
            if (!zstd_append_rle_block(frame_out, fill, chunk, last)) { free(ref); return 0; }
        }
        pos += chunk;
        blk_idx++;
    }
    *ref_out = ref;
    *len_out = total;
    return 1;
}

static int build_small_zstd_frame(bytebuf *frame_out, uint8_t **ref_out, uint32_t len) {
    uint8_t *ref = (uint8_t *)malloc(len);
    if (!ref) return 0;
    uint64_t seed = UINT64_C(0x1122334455667788);
    for (uint32_t i = 0; i < len; i++) ref[i] = (uint8_t)(rng_next(&seed) >> 56);
    if (!zstd_append_hdr(frame_out, len) || !zstd_append_raw_block(frame_out, ref, len, 1)) {
        free(ref);
        return 0;
    }
    *ref_out = ref;
    return 1;
}

// ---------------------------------------------------------------------------
// Synthetic DMROMFS2 fixture builder:
//   /               (dir: children cfg, data)
//   /cfg            (dir: child test.cvar)
//   /data           (dir: children big2m_dict.bin, big4m.zs, corrupt_big.bin, raw.bin, small.bin)
//   /cfg/test.cvar  (raw file: "{\"img\": true}")
//   /data/big2m_dict.bin (2 MiB IMG_ENT_ZSTD_DICT)
//   /data/big4m.zs       (4 MiB IMG_ENT_ZSTD, starts with Zstd magic)
//   /data/corrupt_big.bin (2 MiB IMG_ENT_ZSTD with truncated/invalid frame)
//   /data/raw.bin        (4096 B raw)
//   /data/small.bin      (32 KiB IMG_ENT_ZSTD)
// ---------------------------------------------------------------------------
typedef struct {
    char img_path[1024];
    uint8_t *dict;
    size_t dict_len;
    uint8_t *big4m_ref;
    uint32_t big4m_len;
    uint32_t big4m_stored;
    uint8_t *big2m_ref;
    uint32_t big2m_len;
    uint32_t big2m_stored;
    uint8_t *small_ref;
    uint32_t small_len;
    uint8_t raw_ref[4096];
} w39_fixture;

static void fixture_free(w39_fixture *fx) {
    if (!fx) return;
    if (fx->img_path[0]) unlink(fx->img_path);
    free(fx->dict);
    free(fx->big4m_ref);
    free(fx->big2m_ref);
    free(fx->small_ref);
    memset(fx, 0, sizeof *fx);
}

static int fixture_build(w39_fixture *fx, const char *path) {
    memset(fx, 0, sizeof *fx);
    snprintf(fx->img_path, sizeof fx->img_path, "%s", path);

    fx->dict_len = 65536u;
    fx->dict = (uint8_t *)malloc(fx->dict_len);
    if (!fx->dict) return 0;
    uint64_t dseed = UINT64_C(0x0F1E2D3C4B5A6978);
    for (size_t i = 0; i < fx->dict_len; i++) fx->dict[i] = (uint8_t)(rng_next(&dseed) >> 56);
    // Guarantee non-magic first 4 bytes so ZSTD_createDDict loads it as raw-content dictionary.
    fx->dict[0] = 0x11u; fx->dict[1] = 0x22u; fx->dict[2] = 0x33u; fx->dict[3] = 0x44u;

    for (size_t i = 0; i < sizeof fx->raw_ref; i++) fx->raw_ref[i] = (uint8_t)((i * 7u + 19u) & 0xffu);

    bytebuf big4m = {0}, big2m = {0}, sm_buf = {0};
    fx->small_len = 32768u;
    if (!build_big4m_zs_frame(&big4m, &fx->big4m_ref, &fx->big4m_len) ||
        !build_big2m_dict_frame(&big2m, &fx->big2m_ref, &fx->big2m_len, fx->dict, fx->dict_len) ||
        !build_small_zstd_frame(&sm_buf, &fx->small_ref, fx->small_len)) {
        free(big4m.data); free(big2m.data); free(sm_buf.data);
        return 0;
    }
    fx->big4m_stored = (uint32_t)big4m.len;
    fx->big2m_stored = (uint32_t)big2m.len;

    bytebuf img = {0};
    uint8_t hdr[48];
    memset(hdr, 0, sizeof hdr);
    memcpy(hdr, "DMROMFS2", 8);
    if (!bb_append(&img, hdr, sizeof hdr)) goto fail;

    uint64_t dict_off = img.len;
    if (!bb_append(&img, fx->dict, fx->dict_len)) goto fail;

    const char *cvar_json = "{\"img\": true}\n";
    uint64_t cvar_off = img.len;
    uint64_t cvar_len = strlen(cvar_json);
    if (!bb_append(&img, cvar_json, (size_t)cvar_len)) goto fail;

    uint64_t big2m_off = img.len;
    if (!bb_append_u32(&img, fx->big2m_stored) || !bb_append(&img, big2m.data, big2m.len)) goto fail;

    uint64_t big4m_off = img.len;
    if (!bb_append_u32(&img, fx->big4m_stored) || !bb_append(&img, big4m.data, big4m.len)) goto fail;

    // Truncated/corrupt > 1 MiB Zstd entry: valid frame header claiming 2 MiB, but only 20 bytes total.
    uint8_t bad_frame[20];
    put_le32(bad_frame, 0xFD2FB528u);
    bad_frame[4] = 0xA0u;
    put_le32(bad_frame + 5, 2u * 1024u * 1024u);
    memset(bad_frame + 9, 0xFF, sizeof bad_frame - 9);
    uint64_t bad_off = img.len;
    if (!bb_append_u32(&img, (uint32_t)sizeof bad_frame) || !bb_append(&img, bad_frame, sizeof bad_frame)) goto fail;

    uint64_t raw_off = img.len;
    if (!bb_append(&img, fx->raw_ref, sizeof fx->raw_ref)) goto fail;

    uint64_t small_off = img.len;
    if (!bb_append_u32(&img, (uint32_t)sm_buf.len) || !bb_append(&img, sm_buf.data, sm_buf.len)) goto fail;

    // Build sorted breadth-first directory tree (9 entries):
    // 0: /          -> children [1, 3) (cfg, data)
    // 1: cfg        -> children [3, 4) (test.cvar)
    // 2: data       -> children [4, 9) (big2m_dict.bin, big4m.zs, corrupt_big.bin, raw.bin, small.bin)
    // 3: test.cvar
    // 4: big2m_dict.bin
    // 5: big4m.zs
    // 6: corrupt_big.bin
    // 7: raw.bin
    // 8: small.bin
    const char *names[9] = {
        "",
        "cfg",
        "data",
        "test.cvar",
        "big2m_dict.bin",
        "big4m.zs",
        "corrupt_big.bin",
        "raw.bin",
        "small.bin"
    };
    bytebuf npool = {0};
    img_ent ents[9];
    memset(ents, 0, sizeof ents);
    for (int i = 0; i < 9; i++) {
        ents[i].name = (uint32_t)npool.len;
        ents[i].nlen = (uint16_t)strlen(names[i]);
        if (ents[i].nlen && !bb_append(&npool, names[i], ents[i].nlen)) { free(npool.data); goto fail; }
    }
    ents[0].a = 1; ents[0].b = 2; ents[0].type = 0;
    ents[1].a = 3; ents[1].b = 1; ents[1].type = 0;
    ents[2].a = 4; ents[2].b = 5; ents[2].type = 0;

    ents[3].a = cvar_off;  ents[3].b = cvar_len;           ents[3].type = 1; ents[3].flags = 0;
    ents[4].a = big2m_off; ents[4].b = fx->big2m_len;      ents[4].type = 1; ents[4].flags = IMG_ENT_ZSTD_DICT;
    ents[5].a = big4m_off; ents[5].b = fx->big4m_len;      ents[5].type = 1; ents[5].flags = IMG_ENT_ZSTD;
    ents[6].a = bad_off;   ents[6].b = 2u * 1024u * 1024u; ents[6].type = 1; ents[6].flags = IMG_ENT_ZSTD;
    ents[7].a = raw_off;   ents[7].b = sizeof fx->raw_ref; ents[7].type = 1; ents[7].flags = 0;
    ents[8].a = small_off; ents[8].b = fx->small_len;      ents[8].type = 1; ents[8].flags = IMG_ENT_ZSTD;

    uint64_t ioff = img.len;
    if (!bb_append(&img, ents, sizeof ents) || !bb_append(&img, npool.data, npool.len)) {
        free(npool.data);
        goto fail;
    }
    free(npool.data);
    uint64_t isz = img.len - ioff;

    put_le64(img.data + 8, ioff);
    put_le64(img.data + 16, isz);
    put_le64(img.data + 24, 9u);
    put_le64(img.data + 32, dict_off);
    put_le64(img.data + 40, fx->dict_len);

    int ok = write_file_all(fx->img_path, img.data, img.len);
    free(img.data);
    free(big4m.data);
    free(big2m.data);
    free(sm_buf.data);
    return ok;

fail:
    free(img.data);
    free(big4m.data);
    free(big2m.data);
    free(sm_buf.data);
    return 0;
}

// ---------------------------------------------------------------------------
// Test 3: Streaming Zstd prefix decode (portable: runs on both macOS and PC)
// ---------------------------------------------------------------------------
typedef struct {
    romfs_img *img;
    const w39_fixture *fx;
    int tid;
    int iters;
} zstd_mt_arg;

static void *zstd_mt_worker(void *arg) {
    zstd_mt_arg *a = (zstd_mt_arg *)arg;
    const img_ent *e_big4m = &a->img->e[5];
    const img_ent *e_big2m = &a->img->e[4];
    const img_ent *e_small = &a->img->e[8];
    uint8_t *pbuf = (uint8_t *)malloc(65536u);
    uint8_t *sbuf = (uint8_t *)malloc(a->fx->small_len);
    if (!pbuf || !sbuf) { free(pbuf); free(sbuf); CHECK(0, "mt worker alloc"); return NULL; }

    static const uint64_t offs[6] = { 0, 0, 0, 0, 4096, 4096 };
    static const size_t lens[6]   = { 4, 64, 4096, 65536, 4096, 61440 };

    for (int i = 0; i < a->iters; i++) {
        int k = (i + a->tid) % 6;
        uint64_t off = offs[k];
        size_t len = lens[k];
        ssize_t r4 = romfs_image_read_ent(a->img, e_big4m, pbuf, len, off);
        CHECK(r4 == (ssize_t)len && memcmp(pbuf, a->fx->big4m_ref + off, len) == 0,
              "mt prefix read big4m.zs matches byte-for-byte");

        ssize_t r2 = romfs_image_read_ent(a->img, e_big2m, pbuf, len, off);
        CHECK(r2 == (ssize_t)len && memcmp(pbuf, a->fx->big2m_ref + off, len) == 0,
              "mt prefix read big2m_dict.bin matches byte-for-byte");

        if ((i & 3) == 0) {
            ssize_t rs = romfs_image_read_ent(a->img, e_small, sbuf, a->fx->small_len, 0);
            CHECK(rs == (ssize_t)a->fx->small_len && memcmp(sbuf, a->fx->small_ref, a->fx->small_len) == 0,
                  "mt one-shot read small.bin after prefix decode matches byte-for-byte");
        }
    }
    free(pbuf);
    free(sbuf);
    return NULL;
}

static void test_zstd_prefix_stream(const w39_fixture *fx) {
    romfs_img *m = romfs_image_open(fx->img_path);
    CHECK(m != NULL, "romfs_image_open DMROMFS2 fixture succeeds");
    if (!m) return;

    const img_ent *e_big2m = &m->e[4];
    const img_ent *e_big4m = &m->e[5];
    const img_ent *e_bad   = &m->e[6];
    const img_ent *e_small = &m->e[8];

    // Verify dictionary is genuinely required for big2m_dict.bin (decoding without DDict must fail).
    {
        uint8_t tmp[64];
        uint32_t slen = 0;
        CHECK(romfs_image_meta_read(m, &slen, 4, e_big2m->a) && slen == fx->big2m_stored,
              "big2m_dict.bin stored_len header matches");
        CHECK(!romfs_zstd_decode_prefix(m, e_big2m->a + 4, slen, tmp, 0, 64, NULL),
              "big2m_dict.bin prefix decode without DDict fails as expected");
    }

    // 1. Prefix reads on 4 MiB IMG_ENT_ZSTD (big4m.zs): 4 B, 64 B, 4 KiB, 64 KiB at off=0 and off=4096.
    uint8_t *pbuf = (uint8_t *)malloc(65536u);
    CHECK(pbuf != NULL, "alloc prefix buffer");
    if (pbuf) {
        static const struct { uint64_t off; size_t len; const char *desc; } cases[] = {
            { 0,     4,     "4 B prefix at off=0" },
            { 0,     64,    "64 B prefix at off=0" },
            { 0,     4096,  "4 KiB prefix at off=0" },
            { 0,     65536, "64 KiB prefix at off=0" },
            { 4096,  64,    "64 B prefix at off=4096" },
            { 4096,  4096,  "4 KiB prefix at off=4096" },
            { 4096,  61440, "60 KiB prefix at off=4096 (end == 64 KiB)" },
        };
        for (size_t c = 0; c < sizeof cases / sizeof cases[0]; c++) {
            memset(pbuf, 0xCC, cases[c].len);
            ssize_t got = romfs_image_read_ent(m, e_big4m, pbuf, cases[c].len, cases[c].off);
            CHECK(got == (ssize_t)cases[c].len &&
                  memcmp(pbuf, fx->big4m_ref + cases[c].off, cases[c].len) == 0,
                  cases[c].desc);

            memset(pbuf, 0xCC, cases[c].len);
            got = romfs_image_read_ent(m, e_big2m, pbuf, cases[c].len, cases[c].off);
            CHECK(got == (ssize_t)cases[c].len &&
                  memcmp(pbuf, fx->big2m_ref + cases[c].off, cases[c].len) == 0,
                  "dict entry prefix matches byte-for-byte");
        }
    }

    // 2. Prove early-stop I/O and speedup (prefix reads << full 4 MiB decode).
    // Disable cache_slab briefly so raw pread bytes reflect exact input bytes consumed.
    __atomic_store_n(&m->cache_disabled, 1, __ATOMIC_RELAXED);
    atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
    atomic_store_explicit(&g_pread_bytes, 0, memory_order_relaxed);
    uint64_t t0 = test_now_ns();
    uint8_t head4[4] = {0};
    ssize_t r_head = romfs_image_read_ent(m, e_big4m, head4, 4, 0);
    uint64_t t1 = test_now_ns();
    uint64_t prefix_bytes = atomic_load_explicit(&g_pread_bytes, memory_order_relaxed);
    uint64_t prefix_ns = t1 - t0;
    CHECK(r_head == 4 && head4[0] == 0x28u && head4[1] == 0xB5u && head4[2] == 0x2Fu && head4[3] == 0xFDu,
          "4 B prefix read returns Zstd magic");
    CHECK(prefix_bytes <= 20484u && prefix_bytes * 64u < fx->big4m_stored,
          "4 B prefix decode reads only initial chunk (<< full stored frame)");

    // Full 4 MiB one-shot decode immediately after prefix decode (also proves TLS DCtx reset!).
    uint8_t *full4 = (uint8_t *)malloc(fx->big4m_len);
    CHECK(full4 != NULL, "alloc 4 MiB full buffer");
    if (full4) {
        atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
        atomic_store_explicit(&g_pread_bytes, 0, memory_order_relaxed);
        uint64_t f0 = test_now_ns();
        ssize_t r_full = romfs_image_read_ent(m, e_big4m, full4, fx->big4m_len, 0);
        uint64_t f1 = test_now_ns();
        uint64_t full_bytes = atomic_load_explicit(&g_pread_bytes, memory_order_relaxed);
        uint64_t full_ns = f1 - f0;
        CHECK(r_full == (ssize_t)fx->big4m_len && memcmp(full4, fx->big4m_ref, fx->big4m_len) == 0,
              "full 4 MiB decode after prefix decode matches byte-for-byte");
        CHECK(full_bytes >= fx->big4m_stored, "full 4 MiB decode reads entire stored frame");
        printf("  [zstd-prefix] 4 B prefix: %llu B (%llu us) vs full 4 MiB: %llu B (%llu us)\n",
               (unsigned long long)prefix_bytes, (unsigned long long)(prefix_ns / 1000u),
               (unsigned long long)full_bytes, (unsigned long long)(full_ns / 1000u));
        free(full4);
    }
    __atomic_store_n(&m->cache_disabled, 0, __ATOMIC_RELAXED);

    // 3. Prove warm cache_slab yields 0 pread syscalls on repeated 4 B prefix reads.
    if (pbuf) {
        CHECK(romfs_image_read_ent(m, e_big4m, pbuf, 4, 0) == 4, "warm cache_slab for big4m.zs header");
        atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
        for (int i = 0; i < 16; i++) {
            CHECK(romfs_image_read_ent(m, e_big4m, pbuf, 4, 0) == 4 &&
                  memcmp(pbuf, fx->big4m_ref, 4) == 0,
                  "warm 4 B prefix read matches");
        }
        uint64_t warm_preads = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
        CHECK(warm_preads == 0, "warm 4 B prefix reads perform 0 pread syscalls via cache_slab");
    }

    // 4. Prove TLS ZSTD_DCtx stays pristine after:
    //    (a) IMG_ENT_ZSTD_DICT prefix decode -> full non-dict decode -> full dict decode
    //    (b) corrupt/truncated prefix decode error -> valid non-dict & dict decodes
    if (pbuf) {
        CHECK(romfs_image_read_ent(m, e_big2m, pbuf, 64, 0) == 64 &&
              memcmp(pbuf, fx->big2m_ref, 64) == 0,
              "dict prefix decode succeeds");
        uint8_t *sbuf = (uint8_t *)malloc(fx->small_len);
        uint8_t *full2 = (uint8_t *)malloc(fx->big2m_len);
        CHECK(sbuf != NULL && full2 != NULL, "alloc small and 2 MiB buffers");
        if (sbuf && full2) {
            CHECK(romfs_image_read_ent(m, e_small, sbuf, fx->small_len, 0) == (ssize_t)fx->small_len &&
                  memcmp(sbuf, fx->small_ref, fx->small_len) == 0,
                  "non-dict one-shot decode right after dict prefix decode succeeds");
            CHECK(romfs_image_read_ent(m, e_big2m, full2, fx->big2m_len, 0) == (ssize_t)fx->big2m_len &&
                  memcmp(full2, fx->big2m_ref, fx->big2m_len) == 0,
                  "full 2 MiB dict one-shot decode right after dict prefix decode succeeds");

            // Corrupt/truncated frame prefix decode must fail cleanly AND still reset TLS DCtx!
            CHECK(romfs_image_read_ent(m, e_bad, pbuf, 64, 0) < 0,
                  "corrupt >1 MiB frame prefix decode returns error");
            CHECK(romfs_image_read_ent(m, e_small, sbuf, fx->small_len, 0) == (ssize_t)fx->small_len &&
                  memcmp(sbuf, fx->small_ref, fx->small_len) == 0,
                  "non-dict decode after corrupt prefix error succeeds (DCtx cleanly reset)");
            CHECK(romfs_image_read_ent(m, e_big2m, pbuf, 4096, 0) == 4096 &&
                  memcmp(pbuf, fx->big2m_ref, 4096) == 0,
                  "dict prefix decode after corrupt prefix error succeeds");

            // Mid-file read past ROMFS_ZPREFIX_MAX falls back cleanly to full decode.
            CHECK(romfs_image_read_ent(m, e_big4m, pbuf, 4096, 131072u) == 4096 &&
                  memcmp(pbuf, fx->big4m_ref + 131072u, 4096) == 0,
                  "read past 64 KiB on >1 MiB entry falls back cleanly and matches");
        }
        free(sbuf);
        free(full2);
    }

    // 5. Validation boundary checks on romfs_zstd_decode_prefix.
    if (pbuf) {
        CHECK(!romfs_zstd_decode_prefix(m, e_big4m->a + 4, fx->big4m_stored, pbuf, 0, 0, NULL),
              "prefix decode rejects want==0");
        CHECK(!romfs_zstd_decode_prefix(m, e_big4m->a + 4, fx->big4m_stored, pbuf, ROMFS_ZPREFIX_MAX, 1, NULL),
              "prefix decode rejects off+want > ROMFS_ZPREFIX_MAX");
        CHECK(!romfs_zstd_decode_prefix(m, e_big4m->a + 4, 0, pbuf, 0, 4, NULL),
              "prefix decode rejects stored_len==0");
        CHECK(!romfs_zstd_decode_prefix(m, m->data_end + 1, 16, pbuf, 0, 4, NULL),
              "prefix decode rejects file_off > data_end");
    }

    // 6. Multi-threaded concurrent prefix + full decode stress (exercises TLS DCtx/scratch/blk pool).
    {
        pthread_t th[4];
        zstd_mt_arg args[4];
        int started = 0;
        for (int t = 0; t < 4; t++) {
            args[t].img = m;
            args[t].fx = fx;
            args[t].tid = t;
            args[t].iters = 40;
            if (pthread_create(&th[t], NULL, zstd_mt_worker, &args[t]) == 0) started++;
        }
        CHECK(started == 4, "started 4 concurrent Zstd prefix worker threads");
        for (int t = 0; t < started; t++) pthread_join(th[t], NULL);
    }

    free(pbuf);
    romfs_image_close(m);
}

#ifdef __APPLE__
// ---------------------------------------------------------------------------
// Test 1 & 2 (macOS full hle_fs.c integration):
//   - Lock-free rom: proof under held g_path_lock (4 worker threads)
//   - HLE_FORCE_DIRECT promoted hook verification
//   - Cvar overlay conflict rules + AOC mount/unmount/remount safety
// ---------------------------------------------------------------------------
typedef struct {
    const w39_fixture *fx;
    int tid;
    int iters;
} lf_worker_arg;

static void *lockfree_rom_worker(void *arg) {
    lf_worker_arg *a = (lf_worker_arg *)arg;
    uint8_t buf[4096];
    DirectoryEntry ents[8];

    for (int i = 0; i < a->iters; i++) {
        // IsMounted & IsPathMounted must never touch g_path_lock for fast_img mounts.
        CHECK(h_fs_IsMounted("rom") == 1, "lock-free IsMounted(rom)");
        CHECK(h_fs_IsPathMounted("rom:/data/raw.bin") == 1, "lock-free IsPathMounted(rom:/data/raw.bin)");

        // GetEntryType on file and directory.
        int32_t et = -1;
        CHECK(h_fs_GetEntryType(&et, "rom:/data/raw.bin") == RES_OK && et == ENT_FILE,
              "lock-free GetEntryType file");
        CHECK(h_fs_GetEntryType(&et, "rom:/data") == RES_OK && et == ENT_DIR,
              "lock-free GetEntryType dir");
        CHECK(h_fs_GetEntryType(&et, "rom:/data/does_not_exist") == RES_PATH_NOT_FOUND,
              "lock-free GetEntryType missing");

        // OpenFile + ReadFile + GetFileSize + CloseFile on raw.bin and big4m.zs (triggers img_head_check + prefix decode!).
        uint64_t fh = 0;
        size_t got = 0;
        int64_t fsz = 0;
        CHECK(h_fs_OpenFile(&fh, "rom:/data/raw.bin", MODE_READ) == RES_OK && fh != 0,
              "lock-free OpenFile raw.bin");
        CHECK(h_fs_GetFileSize(&fsz, fh) == RES_OK && fsz == (int64_t)sizeof a->fx->raw_ref,
              "lock-free GetFileSize raw.bin");
        CHECK(h_fs_ReadFile(&got, fh, 0, buf, 256) == RES_OK && got == 256 &&
              memcmp(buf, a->fx->raw_ref, 256) == 0,
              "lock-free ReadFile raw.bin");
        h_fs_CloseFile(fh);

        if ((i & 7) == 0) {
            fh = 0; got = 0; fsz = 0;
            CHECK(h_fs_OpenFile(&fh, "rom:/data/big4m.zs", MODE_READ) == RES_OK && fh != 0,
                  "lock-free OpenFile big4m.zs (with img_head_check)");
            CHECK(h_fs_GetFileSize(&fsz, fh) == RES_OK && fsz == (int64_t)a->fx->big4m_len,
                  "lock-free GetFileSize big4m.zs");
            CHECK(h_fs_ReadFile(&got, fh, 0, buf, 64) == RES_OK && got == 64 &&
                  memcmp(buf, a->fx->big4m_ref, 64) == 0,
                  "lock-free ReadFile 64 B prefix big4m.zs");
            h_fs_CloseFile(fh);

            fh = 0; got = 0;
            CHECK(h_fs_OpenFile(&fh, "rom:/data/big2m_dict.bin", MODE_READ) == RES_OK && fh != 0,
                  "lock-free OpenFile big2m_dict.bin");
            CHECK(h_fs_ReadFile(&got, fh, 4096, buf, 64) == RES_OK && got == 64 &&
                  memcmp(buf, a->fx->big2m_ref + 4096, 64) == 0,
                  "lock-free ReadFile 64 B prefix big2m_dict.bin at off=4096");
            h_fs_CloseFile(fh);
        }

        // OpenDirectory + DirCount + ReadDirectory + CloseDirectory (all lock-free for image dirs!).
        uint64_t dh = 0;
        int64_t dcnt = -1, nread = -1;
        CHECK(h_fs_OpenDirectory(&dh, "rom:/data", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && dh != 0,
              "lock-free OpenDirectory rom:/data");
        CHECK(h_fs_DirCount(&dcnt, dh) == RES_OK && dcnt == 5,
              "lock-free DirCount rom:/data == 5");
        CHECK(h_fs_ReadDirectory(&nread, ents, dh, 8) == RES_OK && nread == 5,
              "lock-free ReadDirectory rom:/data == 5");
        h_fs_CloseDirectory(dh);
    }
    return NULL;
}

static void test_hle_fs_lockfree_cvar_aoc(const w39_fixture *fx, const char *root) {
    // Reset mount state for a clean test run.
    g_nmnt = 0;
    atomic_store(&g_cvar_once, 1);   // skip profile cvar auto-mount for Test 1
    g_cvar_root[0] = 0;
    unsetenv("DM_ROMFS_OVERLAY");
    setenv("DM_ROMFS", fx->img_path, 1);

    CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "h_fs_MountRom DMROMFS2 image succeeds");
    CHECK(atomic_load_explicit(&g_mnt[0].fast_img, memory_order_acquire) == 1,
          "rom: DMROMFS2 image mount publishes fast_img == 1");
    CHECK(g_mnt[0].cvar_rel[0] == 0, "rom: without overlay has empty cvar_rel");

    // Verify all 14 promoted HLE_FORCE_DIRECT hooks behave identically.
    {
        size_t rc = 0;
        uint64_t maxp = 0, maxe = 0, u16p = 0, u16e = 0;
        uint8_t lim1 = 1, lim2 = 1;
        int cl_n = -1;
        int64_t cs = 0, cj = 0, fs_free = 0;
        uint64_t cl_h = 0;
        CHECK(h_fs_QueryRomCache(&rc) == RES_OK && rc == 0x1000, "HLE_FORCE_DIRECT QueryRomCache");
        rc = 0;
        CHECK(h_fs_QueryRomCacheIdx(&rc, 0) == RES_OK && rc == 0x1000, "HLE_FORCE_DIRECT QueryRomCacheIdx");
        CHECK(h_fs_IsMounted("rom") == 1 && h_fs_IsMounted("nope") == 0, "HLE_FORCE_DIRECT IsMounted");
        CHECK(h_fs_IsPathMounted("rom:/data/raw.bin") == 1 && h_fs_IsPathMounted("nope:/a") == 0 && h_fs_IsPathMounted(NULL) == 0,
              "HLE_FORCE_DIRECT IsPathMounted");
        CHECK(h_fs_GetPathLengthMax(&maxp, "rom:/a") == RES_OK && maxp == 0x300, "HLE_FORCE_DIRECT GetPathLengthMax");
        CHECK(h_fs_GetEntryNameLengthMax(&maxe, "rom:/a") == RES_OK && maxe == 0x300, "HLE_FORCE_DIRECT GetEntryNameLengthMax");
        CHECK(h_fs_GetUtf16PathLengthMax(&lim1, &u16p, "rom:/a") == RES_OK && lim1 == 0 && u16p == 0x300,
              "HLE_FORCE_DIRECT GetUtf16PathLengthMax");
        CHECK(h_fs_GetUtf16EntryNameLengthMax(&lim2, &u16e, "rom:/a") == RES_OK && lim2 == 0 && u16e == 0x300,
              "HLE_FORCE_DIRECT GetUtf16EntryNameLengthMax");
        CHECK(h_fs_OpenCacheList(&cl_h) == RES_OK, "HLE_FORCE_DIRECT OpenCacheList");
        CHECK(h_fs_ReadCacheList(&cl_n, NULL, cl_h, 4) == RES_OK && cl_n == 0, "HLE_FORCE_DIRECT ReadCacheList");
        h_fs_CloseCacheList(cl_h);
        CHECK(h_fs_CacheSize(&cs, &cj, 0) == RES_OK && cs == (256 << 20) && cj == (256 << 20), "HLE_FORCE_DIRECT CacheSize");
        CHECK(h_fs_FreeSpace(&fs_free, "rom:/") == RES_OK && fs_free == (256 << 20), "HLE_FORCE_DIRECT FreeSpace");
        CHECK(h_fs_EnsureSave(NULL) == RES_OK, "HLE_FORCE_DIRECT EnsureSave");
    }

    // TEST 1: Hold g_path_lock on the main thread while 4 worker threads hammer rom: lock-free!
    // If ANY fast-path call touched g_path_lock, this would deadlock immediately.
    pthread_mutex_lock(&g_path_lock);
    {
        pthread_t th[4];
        lf_worker_arg args[4];
        int started = 0;
        for (int t = 0; t < 4; t++) {
            args[t].fx = fx;
            args[t].tid = t;
            args[t].iters = 250;
            if (pthread_create(&th[t], NULL, lockfree_rom_worker, &args[t]) == 0) started++;
        }
        CHECK(started == 4, "started 4 lock-free rom: worker threads while holding g_path_lock");
        for (int t = 0; t < started; t++) pthread_join(th[t], NULL);
    }
    pthread_mutex_unlock(&g_path_lock);

    // Verify img_head_check marked big4m.zs as HEAD_READ and NOT BAD_HEAD.
    uint8_t fl = __atomic_load_n(&g_mnt[0].img->e[5].flags, __ATOMIC_RELAXED);
    CHECK((fl & IMG_ENT_HEAD_READ) != 0 && (fl & IMG_ENT_BAD_HEAD) == 0,
          "big4m.zs img_head_check set HEAD_READ without BAD_HEAD via prefix decode");

    // TEST 2a: Direct unit tests of cvar_norm_rel & cvar_rel_conflicts.
    {
        char out[256];
        CHECK(cvar_norm_rel("", out, sizeof out) && strcmp(out, "/") == 0, "cvar_norm_rel empty -> /");
        CHECK(cvar_norm_rel("/", out, sizeof out) && strcmp(out, "/") == 0, "cvar_norm_rel / -> /");
        CHECK(cvar_norm_rel("///", out, sizeof out) && strcmp(out, "/") == 0, "cvar_norm_rel /// -> /");
        CHECK(cvar_norm_rel("/cfg/sub/test.cvar", out, sizeof out) && strcmp(out, "/cfg/sub/test.cvar") == 0,
              "cvar_norm_rel canonical path");
        CHECK(cvar_norm_rel("cfg\\sub\\test.cvar", out, sizeof out) && strcmp(out, "/cfg/sub/test.cvar") == 0,
              "cvar_norm_rel backslashes + no leading slash");
        CHECK(cvar_norm_rel("/cfg/x/../sub/./test.cvar", out, sizeof out) && strcmp(out, "/cfg/sub/test.cvar") == 0,
              "cvar_norm_rel resolves . and ..");
        CHECK(!cvar_norm_rel("/..", out, sizeof out), "cvar_norm_rel rejects escaping root");

        const char *cv = "/cfg/sub/test.cvar";
        CHECK(cvar_rel_conflicts(cv, "/cfg/sub/test.cvar") == 1, "cvar conflict: exact file");
        CHECK(cvar_rel_conflicts(cv, "/") == 1, "cvar conflict: root dir");
        CHECK(cvar_rel_conflicts(cv, "/cfg") == 1, "cvar conflict: ancestor dir /cfg");
        CHECK(cvar_rel_conflicts(cv, "/cfg/sub") == 1, "cvar conflict: parent dir /cfg/sub");
        CHECK(cvar_rel_conflicts(cv, "/cfg/sub2") == 0, "cvar no-conflict: sibling dir /cfg/sub2");
        CHECK(cvar_rel_conflicts(cv, "/cfg/sub/other.cvar") == 0, "cvar no-conflict: sibling file");
        CHECK(cvar_rel_conflicts(cv, "/cfg/sub/test.cvar.bak") == 0, "cvar no-conflict: prefix-matching filename");
        CHECK(cvar_rel_conflicts(cv, "/data/raw.bin") == 0, "cvar no-conflict: unrelated path");
        CHECK(cvar_rel_conflicts("", "/cfg/sub/test.cvar") == 0, "cvar no-conflict: empty cvar_rel");
    }

    // TEST 2b: Cvar-only overlay on fast_img mount: unrelated paths stay lock-free, cvar file & parent dirs fall through!
    {
        char ov_root[1200], ov_cfg[1300], ov_file[1400];
        snprintf(ov_root, sizeof ov_root, "%s/cvar_ov", root);
        snprintf(ov_cfg, sizeof ov_cfg, "%s/cfg", ov_root);
        snprintf(ov_file, sizeof ov_file, "%s/test.cvar", ov_cfg);
        mkdir(ov_root, 0755);
        mkdir(ov_cfg, 0755);
        const char *ov_payload = "{\"overlay\": 42}\n";
        CHECK(write_file_all(ov_file, (const uint8_t *)ov_payload, strlen(ov_payload)),
              "write synthetic cvar overlay file");

        // Configure mount 0 as a cvar-only fast_img mount (as h_fs_MountRom does after game_cvar_mount).
        pthread_mutex_lock(&g_path_lock);
        atomic_store_explicit(&g_mnt[0].fast_img, 0, memory_order_release);
        strlcpy(g_cvar_root, ov_root, sizeof g_cvar_root);
        strlcpy(g_mnt[0].overlay, ov_root, sizeof g_mnt[0].overlay);
        CHECK(cvar_norm_rel("/cfg/test.cvar", g_mnt[0].cvar_rel, sizeof g_mnt[0].cvar_rel) == 1,
              "normalize cvar_rel for mount 0");
        atomic_store_explicit(&g_mnt[0].fast_img, 1, memory_order_release);

        // While STILL holding g_path_lock, unrelated path rom:/data/raw.bin must resolve lock-free!
        int mi = -1; int64_t k = -1;
        CHECK(img_path("rom:/data/raw.bin", &mi, &k) == 1 && mi == 0 && k == 7,
              "cvar-overlay fast_img resolves unrelated path lock-free while g_path_lock held");
        pthread_mutex_unlock(&g_path_lock);

        // Cvar file itself MUST fall through to PATH_LOCK() overlay and serve ov_payload (NOT image's {"img": true}).
        uint64_t fh = 0; size_t got = 0; char cbuf[64] = {0};
        CHECK(h_fs_OpenFile(&fh, "rom:/cfg/test.cvar", MODE_READ) == RES_OK && fh != 0 && !IMG_H(FH_IN(fh)),
              "cvar file falls through to host overlay fd");
        CHECK(h_fs_ReadFile(&got, fh, 0, cbuf, sizeof cbuf - 1) == RES_OK &&
              got == strlen(ov_payload) && memcmp(cbuf, ov_payload, got) == 0,
              "cvar file reads overlay contents");
        h_fs_CloseFile(fh);

        // Parent dir rom:/cfg and root rom:/ MUST fall through to overlay dir_snapshot.
        uint64_t dh = 0; int64_t nread = 0; DirectoryEntry ents[8];
        CHECK(h_fs_OpenDirectory(&dh, "rom:/cfg", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && dh != 0,
              "OpenDirectory on cvar parent dir succeeds via overlay snapshot");
        CHECK(h_fs_ReadDirectory(&nread, ents, dh, 8) == RES_OK && nread == 1 &&
              strcmp(ents[0].name, "test.cvar") == 0 && ents[0].size == (int64_t)strlen(ov_payload),
              "cvar parent dir listing reports overlay file size");
        h_fs_CloseDirectory(dh);

        // Clear synthetic cvar overlay from mount 0.
        pthread_mutex_lock(&g_path_lock);
        atomic_store_explicit(&g_mnt[0].fast_img, 0, memory_order_release);
        g_mnt[0].overlay[0] = 0;
        g_mnt[0].cvar_rel[0] = 0;
        g_cvar_root[0] = 0;
        atomic_store_explicit(&g_mnt[0].fast_img, 1, memory_order_release);
        pthread_mutex_unlock(&g_path_lock);
        unlink(ov_file);
        rmdir(ov_cfg);
        rmdir(ov_root);
    }

    // TEST 2c: AOC mount_aoc / aoc_release safety alongside fast_img rom:.
    {
        CHECK(mount_aoc("aoc0", fx->img_path) == RES_OK, "mount_aoc DMROMFS2 image succeeds");
        int aoc_idx = -1;
        for (int i = 0; i < g_nmnt; i++) if (mnt_named(&g_mnt[i], "aoc0")) { aoc_idx = i; break; }
        CHECK(aoc_idx > 0 && g_mnt[aoc_idx].aoc == 1 &&
              atomic_load_explicit(&g_mnt[aoc_idx].fast_img, memory_order_acquire) == 0,
              "AOC mount never sets fast_img");
        CHECK(h_fs_IsMounted("aoc0") == 1 && h_fs_IsPathMounted("aoc0:/data/raw.bin") == 1,
              "IsMounted/IsPathMounted see active AOC mount");

        uint64_t afh = 0; size_t got = 0; uint8_t abuf[64] = {0};
        CHECK(h_fs_OpenFile(&afh, "aoc0:/data/raw.bin", MODE_READ) == RES_OK && afh != 0,
              "OpenFile on AOC image mount succeeds");
        h_fs_Unmount("aoc0");
        CHECK(h_fs_IsMounted("aoc0") == 0 && h_fs_IsPathMounted("aoc0:/data/raw.bin") == 0,
              "Unmounted AOC is no longer matched by IsMounted/IsPathMounted");
        CHECK(h_fs_ReadFile(&got, afh, 0, abuf, 64) == RES_OK && got == 64 &&
              memcmp(abuf, fx->raw_ref, 64) == 0,
              "open AOC image handle keeps reading after Unmount");
        h_fs_CloseFile(afh);

        // Remount AOC reuses released slot with fast_img == 0 while rom: stays fast_img == 1.
        CHECK(mount_aoc("aoc0", fx->img_path) == RES_OK, "remount_aoc reuses released slot");
        CHECK(atomic_load_explicit(&g_mnt[aoc_idx].fast_img, memory_order_acquire) == 0 &&
              atomic_load_explicit(&g_mnt[0].fast_img, memory_order_acquire) == 1,
              "remounted AOC keeps fast_img==0 while rom: keeps fast_img==1");
        CHECK(h_fs_IsMounted("aoc0") == 1, "remounted AOC is mounted again");
    }

    // Clean up open image fds in g_mnt before unlinking temp image.
    for (int i = 0; i < g_nmnt; i++) {
        if (g_mnt[i].img) {
            romfs_image_close(g_mnt[i].img);
            g_mnt[i].img = NULL;
        }
        atomic_store_explicit(&g_mnt[i].fast_img, 0, memory_order_relaxed);
    }
    g_nmnt = 0;
}
#endif

int main(void) {
    char root[1024], img_path[1200];
#ifdef _WIN32
    const char *tmp = getenv("TEMP");
    if (!tmp || !tmp[0]) tmp = getenv("TMP");
    if (!tmp || !tmp[0]) tmp = ".";
    snprintf(root, sizeof root, "%s", tmp);
    snprintf(img_path, sizeof img_path, "%s\\t_w39_fs_%d.img", root, (int)_getpid());
#else
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    snprintf(root, sizeof root, "%s/t_w39_fs.XXXXXX", tmp);
    if (!mkdtemp(root)) { perror("mkdtemp"); return 1; }
    snprintf(img_path, sizeof img_path, "%s/rom.img", root);
#endif

    w39_fixture fx;
    if (!fixture_build(&fx, img_path)) {
        fprintf(stderr, "FAIL: fixture_build failed\n");
        return 1;
    }

    printf("W39-3: streaming Zstd prefix decode (> 1 MiB IMG_ENT_ZSTD & IMG_ENT_ZSTD_DICT)\n");
    test_zstd_prefix_stream(&fx);

#ifdef __APPLE__
    printf("W39-3: lock-free rom: under held g_path_lock + cvar overlay + AOC safety\n");
    test_hle_fs_lockfree_cvar_aoc(&fx, root);
#endif

    fixture_free(&fx);
#ifndef _WIN32
    rmdir(root);
#endif

    int checks = atomic_load_explicit(&g_checks, memory_order_relaxed);
    int failed = atomic_load_explicit(&g_failed, memory_order_relaxed);
    printf("t_w39_fs_lockfree_and_zstd_prefix: %d checks, %d failed\n", checks, failed);
    return failed ? 1 : 0;
}
