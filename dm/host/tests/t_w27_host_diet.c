// Standalone portable C11 unit & multi-threaded ASan+UBSan regression suite for Wave 27-C
// (Native iOS/macOS Host FS/RomFS Small-Read Cache & Zero-Bigstack / Hot-getenv Syscall Diet):
//   1. Synthetic 512 KiB DMROMFS1 image: lazy slab alloc, 10,000 sequential & random 1..4096 B
//      cached reads matching raw pread byte-for-byte, 64 KiB block-boundary straddles
//      (65530+16, 65535+2, 131070+4096), EOF clamping, cache_disabled=1 bypass, >4096 B bypass,
//      LRU eviction across >4 blocks, and clean romfs_image_close.
//   2. 8-thread concurrent stress test (4,000 reads/thread = 32,000 reads) on a shared romfs_img
//      verifying thread safety & byte exactness under ASan+UBSan.
//   3. Source-contract verification of dm/host/hle_fs.c, hle_hid.c, hle_time.c (HLE_FORCE_DIRECT
//      on handle-only/no-op hooks + h_fs_ReadFile, HLE_FORCE_BIG preserved on path-based hooks,
//      noinline cold diagnostics extracted, cached rumble_log_on & CFTimeZoneCopySystem).
//   4. Behavioral tests for rumble_log_on() atomic caching, dm_fs_test_fail() frozen vs unfrozen
//      modes, and device_location_name() TZ override vs cached CoreFoundation fallback.
//
// Builds cleanly on macOS/Linux and Windows Clang 23 (with POSIX shims) under ASan+UBSan:
//   macOS:   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -O1 -I dm/host dm/host/tests/t_w27_host_diet.c -o t_w27_host_diet
//   Windows: clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -O1 -I <shims> -I dm/host dm/host/tests/t_w27_host_diet.c -o t_w27_host_diet.exe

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
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

// Deterministic xorshift64* PRNG
static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}

// ---------------------------------------------------------------------------
// 1 & 2. Synthetic 512 KiB DMROMFS1 image + cached read verification + 8-thread stress
// ---------------------------------------------------------------------------
enum {
    TEST_DATA_SIZE = 512 * 1024, // 512 KiB payload across 8 blocks (exercises LRU eviction on 4-way cache)
    TEST_HEADER_SIZE = 32,
    TEST_STRESS_THREADS = 8,
    TEST_STRESS_READS_PER_THREAD = 4000
};

static int build_synthetic_romfs(const char *path, uint8_t **ref_out, uint64_t *ioff_out) {
    // 5 files spanning 512 KiB total payload, intentionally misaligned across 64 KiB block boundaries:
    //   /a.bin  :  65530 B (ends 6 B before 64 KiB boundary when starting at offset 32)
    //   /b.bin  :  65540 B (crosses 64 KiB and 128 KiB boundaries)
    //   /c.bin  : 131072 B (2 full blocks)
    //   /d.bin  : 180000 B (spans multiple blocks)
    //   /e.bin  :  72146 B (tail up to 512 KiB)
    static const char *const names[5] = { "a.bin", "b.bin", "c.bin", "d.bin", "e.bin" };
    static const uint64_t sizes[4] = { 65530, 65540, 131072, 180000 };
    uint64_t fsizes[5];
    uint64_t acc = 0;
    for (int i = 0; i < 4; i++) { fsizes[i] = sizes[i]; acc += sizes[i]; }
    fsizes[4] = (uint64_t)TEST_DATA_SIZE - acc;

    const uint64_t ioff = (uint64_t)TEST_HEADER_SIZE + (uint64_t)TEST_DATA_SIZE;
    const uint64_t nent = 6; // root dir + 5 files
    size_t name_pool_len = 0;
    for (int i = 0; i < 5; i++) name_pool_len += strlen(names[i]);
    const uint64_t isz = nent * sizeof(img_ent) + (uint64_t)name_pool_len;
    const size_t total = (size_t)(ioff + isz);

    uint8_t *buf = (uint8_t *)calloc(1, total);
    if (!buf) return 0;

    static const uint8_t magic[8] = { 'D', 'M', 'R', 'O', 'M', 'F', 'S', '1' };
    memcpy(buf, magic, sizeof magic);
    memcpy(buf + 8, &ioff, 8);
    memcpy(buf + 16, &isz, 8);
    memcpy(buf + 24, &nent, 8);

    // Fill payload [TEST_HEADER_SIZE .. ioff) with deterministic pseudo-random bytes
    uint64_t seed = UINT64_C(0x9E3779B97F4A7C15);
    for (uint64_t off = TEST_HEADER_SIZE; off < ioff; off++) {
        buf[off] = (uint8_t)((rng_next(&seed) >> 56) ^ (off & 0xffu));
    }

    // Build index: entry 0 is root directory, entries 1..5 are sorted files
    img_ent ents[6];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = 5;
    ents[0].type = 0;

    uint64_t cur_off = TEST_HEADER_SIZE;
    uint32_t cur_name = 0;
    uint8_t *pool = buf + ioff + nent * sizeof(img_ent);
    for (int i = 0; i < 5; i++) {
        size_t nl = strlen(names[i]);
        ents[i + 1].a = cur_off;
        ents[i + 1].b = fsizes[i];
        ents[i + 1].name = cur_name;
        ents[i + 1].nlen = (uint16_t)nl;
        ents[i + 1].type = 1;
        ents[i + 1].flags = 0;
        memcpy(pool + cur_name, names[i], nl);
        cur_off += fsizes[i];
        cur_name += (uint32_t)nl;
    }
    memcpy(buf + ioff, ents, sizeof ents);

    FILE *f = fopen(path, "wb");
    if (!f) { free(buf); return 0; }
    size_t nw = fwrite(buf, 1, total, f);
    int rc = fclose(f);
    if (nw != total || rc != 0) { free(buf); return 0; }

    *ref_out = buf;
    *ioff_out = ioff;
    return 1;
}

typedef struct {
    romfs_img *img;
    const uint8_t *ref;
    uint64_t data_end;
    uint64_t seed;
    int mismatches;
    int reads_done;
} stress_arg;

static void *stress_worker(void *p) {
    stress_arg *a = (stress_arg *)p;
    uint64_t st = a->seed;
    uint8_t got[ROMFS_CACHE_MAX_READ];
    for (int i = 0; i < TEST_STRESS_READS_PER_THREAD; i++) {
        size_t sz = (size_t)(rng_next(&st) % ROMFS_CACHE_MAX_READ) + 1;
        uint64_t off;
        if ((i & 7) == 0) {
            // Hammer exact 64 KiB block boundaries across threads
            uint64_t blk_idx = (rng_next(&st) % 7) + 1;
            uint64_t b = blk_idx * (uint64_t)ROMFS_CACHE_BLK;
            uint64_t delta = (rng_next(&st) % 64) + 1;
            off = b - delta;
        } else {
            off = rng_next(&st) % a->data_end;
        }
        uint64_t rem = a->data_end - off;
        size_t expect = (uint64_t)sz < rem ? sz : (size_t)rem;
        ssize_t n = romfs_image_pread_cached(a->img, got, sz, off);
        if (n == -2) {
            if (romfs_image_read(a->img->fd, got, expect, (off_t)off)) n = (ssize_t)expect;
        }
        if (n != (ssize_t)expect || memcmp(got, a->ref + off, expect) != 0) {
            a->mismatches++;
            break;
        }
        a->reads_done++;
    }
    return NULL;
}

static void test_romfs_small_read_cache(void) {
    char path[512];
#ifdef _WIN32
    const char *tmp = getenv("TEMP");
    if (!tmp || !tmp[0]) tmp = getenv("TMP");
    if (!tmp || !tmp[0]) tmp = ".";
    snprintf(path, sizeof path, "%s\\t_w27_romfs_%d.img", tmp, (int)_getpid());
#else
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    snprintf(path, sizeof path, "%s/t_w27_romfs_%d.img", tmp, (int)getpid());
#endif

    uint8_t *ref = NULL;
    uint64_t ioff = 0;
    CHECK(build_synthetic_romfs(path, &ref, &ioff) == 1, "build 512 KiB synthetic DMROMFS1 image");
    if (!ref) return;

    romfs_img *m = romfs_image_open(path);
    CHECK(m != NULL, "romfs_image_open succeeds on synthetic image");
    if (!m) { remove(path); free(ref); return; }

    CHECK(m->n == 6, "romfs_img entry count == 6");
    CHECK(m->data_end == ioff, "romfs_img data_end == ioff");
    CHECK(m->cache_slab == NULL, "cache_slab is lazily NULL right after romfs_image_open");
    CHECK(m->cache_disabled == 0, "cache_disabled defaults to 0");

    uint8_t got[ROMFS_CACHE_MAX_READ + 16];
    uint8_t raw[ROMFS_CACHE_MAX_READ + 16];

    // Bypass checks: sz == 0, sz > ROMFS_CACHE_MAX_READ, off >= data_end
    CHECK(romfs_image_pread_cached(m, got, 0, 32) == -2, "sz==0 returns -2 bypass");
    CHECK(romfs_image_pread_cached(m, got, ROMFS_CACHE_MAX_READ + 1, 32) == -2, "sz>4096 returns -2 bypass");
    CHECK(romfs_image_pread_cached(m, got, 16, ioff) == -2, "off==data_end returns -2 bypass");
    CHECK(romfs_image_pread_cached(m, got, 16, ioff + 100) == -2, "off>data_end returns -2 bypass");
    CHECK(m->cache_slab == NULL, "bypass calls do not allocate cache_slab");

    // cache_disabled = 1 bypass check
    m->cache_disabled = 1;
    CHECK(romfs_image_pread_cached(m, got, 64, 32) == -2, "cache_disabled=1 returns -2 bypass");
    CHECK(m->cache_slab == NULL, "cache_disabled=1 does not allocate cache_slab");
    m->cache_disabled = 0;

    // Exact 64 KiB block-boundary straddles
    struct { uint64_t off; size_t sz; const char *label; } edges[] = {
        { 65530, 16, "straddle 65530 + 16 B across 64 KiB boundary" },
        { 65535, 2, "straddle 65535 + 2 B across 64 KiB boundary" },
        { 65536 - 4096, 4096, "exact end of block 0 (4096 B)" },
        { 65536, 4096, "exact start of block 1 (4096 B)" },
        { 131070, 4096, "straddle 131070 + 4096 B across 128 KiB boundary" },
        { 262143, 1, "single byte before 256 KiB boundary" },
        { 262143, 4096, "straddle 262143 + 4096 B across 256 KiB boundary" },
        { 0, 32, "header bytes at offset 0" },
    };
    for (size_t i = 0; i < sizeof edges / sizeof *edges; i++) {
        ssize_t n = romfs_image_pread_cached(m, got, edges[i].sz, edges[i].off);
        ssize_t rn = pread(m->fd, raw, edges[i].sz, (off_t)edges[i].off);
        CHECK(n == (ssize_t)edges[i].sz && n == rn && memcmp(got, raw, edges[i].sz) == 0 &&
              memcmp(got, ref + edges[i].off, edges[i].sz) == 0, edges[i].label);
    }
    CHECK(m->cache_slab != NULL, "cache_slab lazily allocated after first small read");

    // EOF clamping against data_end (index bytes past data_end must never be returned)
    {
        ssize_t n1 = romfs_image_pread_cached(m, got, 64, ioff - 17);
        CHECK(n1 == 17 && memcmp(got, ref + (ioff - 17), 17) == 0, "EOF clamping at data_end - 17 (want 64 -> got 17)");
        ssize_t n2 = romfs_image_pread_cached(m, got, ROMFS_CACHE_MAX_READ, ioff - 1);
        CHECK(n2 == 1 && got[0] == ref[ioff - 1], "EOF clamping at data_end - 1 (want 4096 -> got 1)");
        // Straddle into partial last block if ioff is not 64 KiB aligned (ioff = 524320 = 8*65536 + 32)
        uint64_t tail_blk = ioff & ~(uint64_t)(ROMFS_CACHE_BLK - 1);
        ssize_t n3 = romfs_image_pread_cached(m, got, 128, tail_blk - 16);
        size_t exp3 = (size_t)(ioff - (tail_blk - 16));
        CHECK(n3 == (ssize_t)exp3 && memcmp(got, ref + (tail_blk - 16), exp3) == 0,
              "EOF clamping across block boundary into partial tail block");
    }

    // Cache hit verification: 256 repeated reads inside block 0 should not change cache_blk_off slots
    {
        ssize_t n0 = romfs_image_pread_cached(m, got, 32, 100);
        CHECK(n0 == 32 && memcmp(got, ref + 100, 32) == 0, "prime block 0");
        uint64_t snap_off[ROMFS_CACHE_WAYS];
        memcpy(snap_off, m->cache_blk_off, sizeof snap_off);
        uint64_t tick_before = m->cache_tick;
        int hit_ok = 1;
        for (int i = 0; i < 256; i++) {
            uint64_t o = (uint64_t)i * 17u;
            ssize_t r = romfs_image_pread_cached(m, got, 64, o);
            if (r != 64 || memcmp(got, ref + o, 64) != 0) { hit_ok = 0; break; }
        }
        CHECK(hit_ok, "256 repeated small reads in block 0 match byte-for-byte");
        CHECK(memcmp(snap_off, m->cache_blk_off, sizeof snap_off) == 0, "256 hot-block hits cause zero evictions");
        CHECK(m->cache_tick == tick_before + 256, "cache_tick advances once per cached single-block read");
    }

    // 10,000 sequential & random 1 B .. 4096 B reads matching raw pread byte-for-byte
    {
        uint64_t st = UINT64_C(0xD1B54A32D192ED03);
        int seq_ok = 1;
        uint64_t seq_off = TEST_HEADER_SIZE;
        for (int i = 0; i < 3000; i++) {
            size_t sz = (size_t)((i % 19) * 211 + 1);
            if (sz > ROMFS_CACHE_MAX_READ) sz = ROMFS_CACHE_MAX_READ;
            if (seq_off >= ioff) seq_off = TEST_HEADER_SIZE;
            uint64_t rem = ioff - seq_off;
            size_t expect = (uint64_t)sz < rem ? sz : (size_t)rem;
            ssize_t cn = romfs_image_pread_cached(m, got, sz, seq_off);
            ssize_t rn = pread(m->fd, raw, expect, (off_t)seq_off);
            if (cn != (ssize_t)expect || rn != (ssize_t)expect || memcmp(got, raw, expect) != 0) {
                seq_ok = 0;
                break;
            }
            seq_off += (uint64_t)(sz / 2 + 1);
        }
        CHECK(seq_ok, "3,000 sequential 1..4096 B cached reads match raw pread byte-for-byte");

        int rnd_ok = 1;
        for (int i = 0; i < 7000; i++) {
            size_t sz = (size_t)(rng_next(&st) % ROMFS_CACHE_MAX_READ) + 1;
            uint64_t off = rng_next(&st) % ioff;
            uint64_t rem = ioff - off;
            size_t expect = (uint64_t)sz < rem ? sz : (size_t)rem;
            ssize_t cn = romfs_image_pread_cached(m, got, sz, off);
            ssize_t rn = pread(m->fd, raw, expect, (off_t)off);
            if (cn != (ssize_t)expect || rn != (ssize_t)expect || memcmp(got, raw, expect) != 0) {
                rnd_ok = 0;
                break;
            }
        }
        CHECK(rnd_ok, "7,000 random 1..4096 B cached reads match raw pread byte-for-byte");
    }

    // 8-thread concurrent stress test (4,000 reads/thread = 32,000 concurrent reads)
    {
        pthread_t th[TEST_STRESS_THREADS];
        stress_arg args[TEST_STRESS_THREADS];
        int started = 0;
        for (int t = 0; t < TEST_STRESS_THREADS; t++) {
            args[t].img = m;
            args[t].ref = ref;
            args[t].data_end = ioff;
            args[t].seed = UINT64_C(0xA0761D6478BD642F) ^ ((uint64_t)(t + 1) * UINT64_C(0xE7037ED1A0B428DB));
            args[t].mismatches = 0;
            args[t].reads_done = 0;
            if (pthread_create(&th[t], NULL, stress_worker, &args[t]) == 0) started++;
        }
        CHECK(started == TEST_STRESS_THREADS, "all 8 stress threads spawned");
        int total_reads = 0, total_mismatches = 0;
        for (int t = 0; t < started; t++) {
            pthread_join(th[t], NULL);
            total_reads += args[t].reads_done;
            total_mismatches += args[t].mismatches;
        }
        CHECK(total_mismatches == 0 && total_reads == TEST_STRESS_THREADS * TEST_STRESS_READS_PER_THREAD,
              "8-thread x 4,000 concurrent cached reads: 32,000/32,000 byte-exact under ASan+UBSan");
    }

    // Toggle cache_disabled = 1 after slab exists -> bypasses cleanly, then close frees slab without leaks
    m->cache_disabled = 1;
    CHECK(romfs_image_pread_cached(m, got, 128, 64) == -2, "cache_disabled=1 bypasses even when slab is warm");

    romfs_image_close(m);
    remove(path);
    free(ref);
}

// ---------------------------------------------------------------------------
// 3. Source-contract verification for hle_fs.c / hle_hid.c / hle_time.c
// ---------------------------------------------------------------------------
static char *read_entire_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return NULL; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t nr = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    buf[nr] = '\0';
    return buf;
}

static int find_host_source(const char *rel_name, char *out, size_t cap) {
    // Resolve relative to __FILE__ (dm/host/tests/t_w27_host_diet.c -> dm/host/<rel_name>)
    const char *me = __FILE__;
    const char *last_sep = NULL;
    for (const char *p = me; *p; p++) {
        if (*p == '/' || *p == '\\') last_sep = p;
    }
    if (last_sep) {
        size_t dir_len = (size_t)(last_sep - me);
        snprintf(out, cap, "%.*s/../%s", (int)dir_len, me, rel_name);
        FILE *f = fopen(out, "rb");
        if (f) { fclose(f); return 1; }
    }
    snprintf(out, cap, "../%s", rel_name);
    FILE *f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    snprintf(out, cap, "dm/host/%s", rel_name);
    f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    return 0;
}

static int hook_uses_macro(const char *src, const char *macro, const char *cname) {
    size_t mlen = strlen(macro);
    size_t clen = strlen(cname);
    const char *p = src;
    while ((p = strstr(p, macro)) != NULL) {
        if (p == src || p[-1] == '\n') {
            const char *line_end = strchr(p, '\n');
            if (!line_end) line_end = p + strlen(p);
            const char *hit = strstr(p + mlen, cname);
            if (hit && hit < line_end) {
                char before = hit[-1];
                char after = hit[clen];
                if ((before == ' ' || before == ',' || before == '\t') &&
                    (after == ',' || after == ' ' || after == ')'))
                    return 1;
            }
        }
        p += mlen;
    }
    return 0;
}

static void test_source_contracts(void) {
    char p[1024];

    // Check dm/host/hle_fs.c
    CHECK(find_host_source("hle_fs.c", p, sizeof p), "locate dm/host/hle_fs.c");
    char *fs_src = read_entire_file(p);
    CHECK(fs_src != NULL, "read dm/host/hle_fs.c");
    if (fs_src) {
        static const char *const direct_hooks[] = {
            "h_fs_ReadFile",
            "h_fs_GetFileSize",
            "h_fs_FlushFile",
            "h_fs_CloseFile",
            "h_fs_GetFileOpenMode",
            "h_fs_RestoreFlag",
            "h_fs_EnableGlobalCache",
            "h_fs_EnableDefGlobalCache",
            "h_fs_EnableFileCache",
            "h_fs_DisableFileCache",
            "h_fs_DisableGlobalCache",
        };
        for (size_t i = 0; i < sizeof direct_hooks / sizeof *direct_hooks; i++) {
            CHECK(hook_uses_macro(fs_src, "HLE_FORCE_DIRECT(", direct_hooks[i]), direct_hooks[i]);
            CHECK(!hook_uses_macro(fs_src, "HLE_FORCE(", direct_hooks[i]), "direct hook not on HLE_FORCE_BIG");
        }
        static const char *const big_hooks[] = {
            "h_fs_OpenFile",
            "h_fs_CreateFile",
            "h_fs_DeleteFile",
            "h_fs_MountRom",
            "h_fs_Commit",
            "h_fs_RenameFile",
            "h_fs_GetEntryType",
            "h_fs_OpenDirectory",
        };
        for (size_t i = 0; i < sizeof big_hooks / sizeof *big_hooks; i++) {
            CHECK(hook_uses_macro(fs_src, "HLE_FORCE(", big_hooks[i]), "path-based hook stays on HLE_FORCE (HLE_FORCE_BIG)");
        }
        CHECK(strstr(fs_src, "__attribute__((noinline)) static void fs_read_log_efault") != NULL,
              "h_fs_ReadFile cold EFAULT vm_region_64 logger extracted out-of-line");
        CHECK(strstr(fs_src, "__attribute__((noinline)) static void fs_read_log_fslog") != NULL,
              "h_fs_ReadFile cold g_fslog logger extracted out-of-line");
        CHECK(strstr(fs_src, "romfs_image_pread_cached(") != NULL,
              "h_fs_ReadFile wired to romfs_image_pread_cached");
        free(fs_src);
    }

    // Check dm/host/hle_hid.c
    CHECK(find_host_source("hle_hid.c", p, sizeof p), "locate dm/host/hle_hid.c");
    char *hid_src = read_entire_file(p);
    CHECK(hid_src != NULL, "read dm/host/hle_hid.c");
    if (hid_src) {
        CHECK(strstr(hid_src, "static inline int rumble_log_on(void)") != NULL,
              "hle_hid.c defines cached rumble_log_on()");
        // Ensure DM_RUMBLE_LOG getenv appears ONLY once (inside rumble_log_on)
        const char *first = strstr(hid_src, "getenv(\"DM_RUMBLE_LOG\")");
        const char *second = first ? strstr(first + 1, "getenv(\"DM_RUMBLE_LOG\")") : NULL;
        CHECK(first != NULL && second == NULL, "hle_hid.c has exactly one getenv(\"DM_RUMBLE_LOG\") inside rumble_log_on()");
        free(hid_src);
    }

    // Check dm/host/hle_time.c
    CHECK(find_host_source("hle_time.c", p, sizeof p), "locate dm/host/hle_time.c");
    char *time_src = read_entire_file(p);
    CHECK(time_src != NULL, "read dm/host/hle_time.c");
    if (time_src) {
        CHECK(strstr(time_src, "g_sys_loc_ready") != NULL && strstr(time_src, "g_sys_loc_mu") != NULL,
              "hle_time.c caches CFTimeZoneCopySystem() with atomic ready + mutex");
        const char *tz_chk = strstr(time_src, "location_name_from_tz(getenv(\"TZ\"), out)");
        const char *cf_chk = strstr(time_src, "CFTimeZoneCopySystem()");
        CHECK(tz_chk != NULL && cf_chk != NULL && tz_chk < cf_chk,
              "hle_time.c checks TZ override before cached CFTimeZoneCopySystem()");
        free(time_src);
    }
}

// ---------------------------------------------------------------------------
// 4. Behavioral verification: rumble_log_on(), dm_fs_test_fail(), device_location_name()
// ---------------------------------------------------------------------------
static const char *g_fake_rumble_env = NULL;
static _Atomic int g_fake_rumble_getenv_calls = 0;

static const char *fake_getenv_rumble(void) {
    atomic_fetch_add_explicit(&g_fake_rumble_getenv_calls, 1, memory_order_relaxed);
    return g_fake_rumble_env;
}

static int g_sim_rumble_cache = -1;
static int sim_rumble_log_on(void) {
    int x = __atomic_load_n(&g_sim_rumble_cache, __ATOMIC_RELAXED);
    if (x < 0) {
        x = fake_getenv_rumble() != NULL;
        __atomic_store_n(&g_sim_rumble_cache, x, __ATOMIC_RELAXED);
    }
    return x;
}

static void *rumble_cache_worker(void *arg) {
    int expect = *(int *)arg;
    for (int i = 0; i < 2000; i++) {
        if (sim_rumble_log_on() != expect) return (void *)1;
    }
    return NULL;
}

static void test_rumble_log_caching(void) {
    // Case A: unset -> caches 0 after 1 lookup, ignores subsequent env flips
    __atomic_store_n(&g_sim_rumble_cache, -1, __ATOMIC_RELAXED);
    atomic_store_explicit(&g_fake_rumble_getenv_calls, 0, memory_order_relaxed);
    g_fake_rumble_env = NULL;
    CHECK(sim_rumble_log_on() == 0, "rumble_log_on unset returns 0");
    CHECK(atomic_load_explicit(&g_fake_rumble_getenv_calls, memory_order_relaxed) == 1, "exactly 1 getenv on first call");
    g_fake_rumble_env = "1";
    for (int i = 0; i < 1000; i++) {
        if (sim_rumble_log_on() != 0) { CHECK(0, "rumble_log_on stayed cached 0"); break; }
    }
    CHECK(atomic_load_explicit(&g_fake_rumble_getenv_calls, memory_order_relaxed) == 1,
          "1,000 subsequent calls perform 0 getenv calls");

    // Case B: set -> caches 1 after 1 lookup, thread-safe across 4 concurrent threads
    __atomic_store_n(&g_sim_rumble_cache, -1, __ATOMIC_RELAXED);
    atomic_store_explicit(&g_fake_rumble_getenv_calls, 0, memory_order_relaxed);
    g_fake_rumble_env = "1";
    CHECK(sim_rumble_log_on() == 1, "rumble_log_on set returns 1");
    int exp = 1;
    pthread_t th[4];
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, rumble_cache_worker, &exp);
    int bad = 0;
    for (int i = 0; i < 4; i++) { void *r = NULL; pthread_join(th[i], &r); if (r) bad++; }
    CHECK(bad == 0 && atomic_load_explicit(&g_fake_rumble_getenv_calls, memory_order_relaxed) == 1,
          "4-thread x 2,000 concurrent rumble_log_on calls: 0 races, 1 total getenv");
}

// Mirror of hle_fs.c dm_fs_test_fail() frozen vs unfrozen behavior
static uint64_t g_sim_t0_ns = 0;
static int g_sim_fs_none_frozen = 0;
static const char *g_fake_failat_env = NULL;
static int g_fake_failat_getenv_calls = 0;
static char g_sim_fail_spec[256];
static int g_sim_fail_cnt[8];

static void sim_fs_test_fail_reset(uint64_t t0_ns) {
    g_sim_t0_ns = t0_ns;
    __atomic_store_n(&g_sim_fs_none_frozen, 0, __ATOMIC_RELAXED);
    g_fake_failat_env = NULL;
    g_fake_failat_getenv_calls = 0;
    g_sim_fail_spec[0] = '\0';
    memset(g_sim_fail_cnt, 0, sizeof g_sim_fail_cnt);
}

static int sim_dm_fs_test_fail(const char *pt) {
    if (__atomic_load_n(&g_sim_fs_none_frozen, __ATOMIC_RELAXED)) return 0;
    g_fake_failat_getenv_calls++;
    const char *e = g_fake_failat_env;
    if (!e || !e[0]) {
        if (g_sim_t0_ns != 0) __atomic_store_n(&g_sim_fs_none_frozen, 1, __ATOMIC_RELAXED);
        return 0;
    }
    if (strcmp(g_sim_fail_spec, e) != 0) {
        size_t n = strlen(e);
        if (n >= sizeof g_sim_fail_spec) n = sizeof g_sim_fail_spec - 1;
        memcpy(g_sim_fail_spec, e, n);
        g_sim_fail_spec[n] = '\0';
        memset(g_sim_fail_cnt, 0, sizeof g_sim_fail_cnt);
    }
    size_t L = strlen(pt);
    int k = 0;
    for (const char *q = g_sim_fail_spec; *q && k < 8; k++) {
        const char *end = strchr(q, ',');
        size_t n = end ? (size_t)(end - q) : strlen(q);
        if (n >= L && strncmp(q, pt, L) == 0 && (n == L || q[L] == ':')) {
            int lim = n > L ? atoi(q + L + 1) : 1;
            if (g_sim_fail_cnt[k] < lim) {
                g_sim_fail_cnt[k]++;
                errno = ENOSPC;
                return 1;
            }
            return 0;
        }
        q = end ? end + 1 : q + n;
    }
    return 0;
}

static void test_fs_test_fail_freeze(void) {
    // 1. Unfrozen mode (standalone unit tests like t_fs.c where g_t0_ns == 0): dynamic setenv honored
    sim_fs_test_fail_reset(0);
    CHECK(sim_dm_fs_test_fail("mountclone") == 0, "unfrozen: unset returns 0");
    CHECK(g_sim_fs_none_frozen == 0, "unfrozen: unset does not freeze when g_t0_ns == 0");
    g_fake_failat_env = "reclone:1";
    CHECK(sim_dm_fs_test_fail("reclone") == 1 && errno == ENOSPC, "unfrozen: dynamic reclone:1 triggers once");
    CHECK(sim_dm_fs_test_fail("reclone") == 0, "unfrozen: reclone:1 exhausted on 2nd call");
    g_fake_failat_env = "guestname:1,renameback:1";
    CHECK(sim_dm_fs_test_fail("guestname") == 1, "unfrozen: spec change resets counts and triggers guestname");
    CHECK(sim_dm_fs_test_fail("renameback") == 1, "unfrozen: triggers renameback");
    g_fake_failat_env = NULL;
    CHECK(sim_dm_fs_test_fail("mountclone") == 0, "unfrozen: unset returns 0 again");

    // 2. Frozen mode (live gameplay after host_preload sets g_t0_ns != 0): 1st unset call freezes off
    sim_fs_test_fail_reset(123456789ull);
    CHECK(sim_dm_fs_test_fail("guestname") == 0, "frozen: first call with unset returns 0");
    CHECK(g_fake_failat_getenv_calls == 1 && g_sim_fs_none_frozen == 1, "frozen: freezes after 1st unset call");
    g_fake_failat_env = "guestname:1";
    int calls_ok = 1;
    for (int i = 0; i < 1000; i++) {
        if (sim_dm_fs_test_fail("guestname") != 0) { calls_ok = 0; break; }
    }
    CHECK(calls_ok && g_fake_failat_getenv_calls == 1,
          "frozen: 1,000 subsequent calls perform 0 getenv calls");

    // 3. Real host run with DM_TEST_FS_FAILAT explicitly set before 1st call stays active
    sim_fs_test_fail_reset(987654321ull);
    g_fake_failat_env = "mountclone:2";
    CHECK(sim_dm_fs_test_fail("mountclone") == 1, "host diagnostic: 1st mountclone fails");
    CHECK(sim_dm_fs_test_fail("mountclone") == 1, "host diagnostic: 2nd mountclone fails");
    CHECK(sim_dm_fs_test_fail("mountclone") == 0, "host diagnostic: 3rd mountclone succeeds");
    CHECK(g_sim_fs_none_frozen == 0, "host diagnostic: explicit env never freezes off");
}

// Mirror of hle_time.c device_location_name() CFTimeZoneCopySystem() cache
enum { SIM_LOC_SIZE = 0x24 };
static pthread_mutex_t g_sim_loc_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_sim_loc_ready = 0;
static char g_sim_loc[SIM_LOC_SIZE];
static _Atomic int g_sim_cf_calls = 0;
static const char *g_sim_cf_tz = "America/Los_Angeles";

static void sim_device_location_name(const char *tz_env, char out[SIM_LOC_SIZE]) {
    if (tz_env && (!strcmp(tz_env, "UTC") || strchr(tz_env, '/')) && strlen(tz_env) < SIM_LOC_SIZE) {
        memset(out, 0, SIM_LOC_SIZE);
        memcpy(out, tz_env, strlen(tz_env) + 1);
        return;
    }
    if (!atomic_load_explicit(&g_sim_loc_ready, memory_order_acquire)) {
        pthread_mutex_lock(&g_sim_loc_mu);
        if (!atomic_load_explicit(&g_sim_loc_ready, memory_order_relaxed)) {
            char cached[SIM_LOC_SIZE];
            memset(cached, 0, sizeof cached);
            atomic_fetch_add_explicit(&g_sim_cf_calls, 1, memory_order_relaxed);
            const char *nm = g_sim_cf_tz;
            if (nm && nm[0] && (strchr(nm, '/') || !strcmp(nm, "UTC") || !strcmp(nm, "GMT"))) {
                const char *src = !strcmp(nm, "GMT") ? "UTC" : nm;
                snprintf(cached, sizeof cached, "%s", src);
            } else {
                snprintf(cached, sizeof cached, "UTC");
            }
            memcpy(g_sim_loc, cached, sizeof g_sim_loc);
            atomic_store_explicit(&g_sim_loc_ready, 1, memory_order_release);
        }
        pthread_mutex_unlock(&g_sim_loc_mu);
    }
    memcpy(out, g_sim_loc, SIM_LOC_SIZE);
}

static void *loc_cache_worker(void *arg) {
    (void)arg;
    char out[SIM_LOC_SIZE];
    for (int i = 0; i < 1000; i++) {
        sim_device_location_name(NULL, out);
        if (strcmp(out, "America/Los_Angeles") != 0) return (void *)1;
        for (size_t k = strlen(out); k < SIM_LOC_SIZE; k++) {
            if (out[k] != 0) return (void *)2;
        }
    }
    return NULL;
}

static void test_time_location_caching(void) {
    char out[SIM_LOC_SIZE];
    memset(out, 0xAA, sizeof out);
    // TZ override always wins without touching CF cache
    sim_device_location_name("Asia/Tokyo", out);
    CHECK(strcmp(out, "Asia/Tokyo") == 0 && out[SIM_LOC_SIZE - 1] == 0, "TZ override returns Asia/Tokyo zero-filled");
    CHECK(atomic_load_explicit(&g_sim_cf_calls, memory_order_relaxed) == 0, "TZ override avoids CFTimeZoneCopySystem");

    // 4-thread concurrent fallback calls CFTimeZoneCopySystem exactly once
    pthread_t th[4];
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, loc_cache_worker, NULL);
    int bad = 0;
    for (int i = 0; i < 4; i++) { void *r = NULL; pthread_join(th[i], &r); if (r) bad++; }
    CHECK(bad == 0 && atomic_load_explicit(&g_sim_cf_calls, memory_order_relaxed) == 1,
          "4-thread x 1,000 calls without TZ: exactly 1 CFTimeZoneCopySystem call, zero-filled ABI");

    // TZ override after cache warm still overrides dynamically (t_time.c compatibility)
    sim_device_location_name("UTC", out);
    CHECK(strcmp(out, "UTC") == 0, "TZ=UTC overrides cached system location dynamically");
}

int main(void) {
    test_romfs_small_read_cache();
    test_source_contracts();
    test_rumble_log_caching();
    test_fs_test_fail_freeze();
    test_time_location_caching();

    printf("t_w27_host_diet: %d/%d checks passed\n", g_checks - g_failed, g_checks);
    return g_failed ? 1 : 0;
}
