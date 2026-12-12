// Wave 44 Track 4 (W44-4) verification & benchmark suite:
//   1. loader.c map_image: clean file-backed MAP_PRIVATE | MAP_FIXED mapping across !FAR
//      (aligned + <16 KB pread_full tail) and FAR (with/without back_len, aligned & unaligned
//      back_file_off, ALIAS_CUT restoration, PROT_NONE gap), live ARM64 execution of `ret`
//      from file-backed text/front-patch/back-patch/tail pages, plus 128 MB boot-map time
//      and TASK_VM_INFO dirty-page (internal vs external) comparison vs legacy slurp+memcpy.
//   2. loader.c register_gates: binary DMG1 <name>.gates.bin fast path vs <name>.gates.tsv
//      1:1 parity (including FAR negative two's-complement ret, all gate kinds, count==0),
//      newer .gates.tsv mtime override, corrupt .gates.bin zero-partial-registration fallback,
//      and 100,000-gate load time comparison (.gates.tsv vs .gates.bin).
//   3. romfs_image.h IMG_ENT_ZSTD_BLK 8-slot offset-table cache (unmapped !m->map) +
//      zero-copy romfs_image_mapped direct ends[] indexing (mapped m->map), 8-thread
//      concurrent eviction/read stress across 12 distinct IMG_ENT_ZSTD_BLK files (TSan-clean),
//      unmapped ZSTD_BLK streaming throughput & pread syscall reduction benchmark, and
//      hle_fs.c h_fs_OpenFile IMG_ENT_PLAIN_HEAD atomic promotion + fast-open benchmark.

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W44_TSAN 1
#endif
#endif
#ifndef W44_TSAN
#define W44_TSAN 0
#endif

// ---- Intercept gate_register() to record and verify every registered gate ----
typedef struct {
    uint64_t ret_addr;
    uint64_t orig;
    int arg;
    char kind[16];
} rec_gate_t;

static rec_gate_t *g_rec_gates = NULL;
static size_t g_rec_n = 0;
static size_t g_rec_cap = 0;
static int g_rec_count_only = 0;

static void rec_gates_reset(int count_only) {
    g_rec_n = 0;
    g_rec_count_only = count_only;
}

void gate_register(uint64_t ret_addr, const char *kind, int arg, uint64_t orig) {
    if (g_rec_count_only) {
        g_rec_n++;
        return;
    }
    if (g_rec_n == g_rec_cap) {
        size_t ncap = g_rec_cap ? g_rec_cap * 2 : 1024;
        rec_gate_t *p = (rec_gate_t *)realloc(g_rec_gates, ncap * sizeof *p);
        assert(p != NULL);
        g_rec_gates = p;
        g_rec_cap = ncap;
    }
    rec_gate_t *g = &g_rec_gates[g_rec_n++];
    g->ret_addr = ret_addr;
    g->orig = orig;
    g->arg = arg;
    strlcpy(g->kind, kind ? kind : "", sizeof g->kind);
}

// ---- Host stubs required by loader.c and hle_fs.c ----
struct dm_flags g_flag;
uint64_t g_t0_ns;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) snprintf(out, cap, "%s", e ? e : "");
    return e != NULL;
}
void hlecount_seal(void) {}
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
int hle_implements(const char *name) { (void)name; return 0; }
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
int dm_mii_standin(const char *dir) { (void)dir; return 0; }
void dm_thread_service_request(void) {}
void dm_guest_write_prepare(void *a, size_t n) { (void)a; (void)n; }

// Include loader.c first (unwrapped pread).
#include "../loader.c"

uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; return 0; }
int svc_nro_deactivate(module_t *m) { m->loaded = 0; return 1; }

// Intercept pread inside hle_fs.c / romfs_image.h to count syscalls.
static _Atomic uint64_t g_romfs_pread_calls = 0;
static _Atomic uint64_t g_romfs_pread_bytes = 0;

static ssize_t count_romfs_pread(int fd, void *buf, size_t n, off_t off) {
    atomic_fetch_add_explicit(&g_romfs_pread_calls, 1, memory_order_relaxed);
    ssize_t r = pread(fd, buf, n, off);
    if (r > 0) atomic_fetch_add_explicit(&g_romfs_pread_bytes, (uint64_t)r, memory_order_relaxed);
    return r;
}

#define pread count_romfs_pread
#include "../hle_fs.c"
#undef pread

// ---- Test harness bookkeeping ----
static _Atomic int g_checks = 0;
static _Atomic int g_failed = 0;

#define CHECK(cond, label) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_failed, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL[W44-4] line %d: %s\n", __LINE__, (label)); \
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

static int write_all(const char *path, const void *buf, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return 0;
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, p + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        off += (size_t)w;
    }
    return close(fd) == 0;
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

// ===========================================================================
// Part 1: loader.c map_image (clean file-backed MAP_PRIVATE | MAP_FIXED)
// ===========================================================================

static void emit_arm64_ret_fn(uint8_t *dst, uint16_t imm16) {
    // mov w0, #imm16; ret
    uint32_t ins[2] = { 0x52800000u | ((uint32_t)imm16 << 5), 0xD65F03C0u };
    memcpy(dst, ins, sizeof ins);
}

static void init_keys_once(void) {
    static int inited = 0;
    if (!inited) {
        create_keys();
        inited = 1;
    }
}

static void test_map_image_non_far(const char *dir) {
    // Test both 16 KB-aligned file and unaligned (<16 KB tail via pread_full) !FAR images.
    for (int unaligned = 0; unaligned < 2; unaligned++) {
        const size_t text_end = 0x8000;      // 32 KB text
        const size_t key_off = 0xC000;       // 16 KB key page
        const size_t patch_off = 0x10000;    // patch starts at 64 KB
        const size_t patch_sz = unaligned ? (0x4000 + 256) : 0x8000;
        const size_t file_sz = patch_off + patch_sz;
        const size_t mapped_sz = (file_sz + 0x3FFFull) & ~0x3FFFull;

        uint8_t *raw = (uint8_t *)calloc(1, file_sz);
        assert(raw != NULL);
        for (size_t i = 0; i < file_sz; i++) raw[i] = (uint8_t)((i * 131u + 17u) & 0xffu);
        memset(raw + key_off, 0, 0x4000);

        // Text function at +0x0 (returns 42) and ALIAS_CUT site at +0x4000 (cut=77, orig=99)
        emit_arm64_ret_fn(raw + 0x0, 42);
        emit_arm64_ret_fn(raw + 0x4000, 77);
        uint8_t orig_cut[8], cut_bytes[8];
        emit_arm64_ret_fn(orig_cut, 99);
        memcpy(cut_bytes, raw + 0x4000, 8);

        // Patch function on full mmap'd page (+patch_off) and tail page (+patch_off+0x4000)
        emit_arm64_ret_fn(raw + patch_off, 123);
        emit_arm64_ret_fn(raw + patch_off + 0x4000, 234);

        char mod_name[32];
        snprintf(mod_name, sizeof mod_name, "nf_%d", unaligned);
        char ppath[1024];
        snprintf(ppath, sizeof ppath, "%s/%s.patched.bin", dir, mod_name);
        CHECK(write_all(ppath, raw, file_sz), "!FAR write patched.bin");

        module_t m;
        memset(&m, 0, sizeof m);
        strlcpy(m.name, mod_name, sizeof m.name);
        m.patch_off = (int64_t)patch_off;
        m.text_end = text_end;
        m.ro_off = text_end;
        m.data_off = text_end;
        m.key_page_off = key_off;
        m.key_page_size = 0x4000;
        m.key_idx[0] = 508; m.key_idx[1] = 509; m.key_idx[2] = 510; m.key_idx[3] = 511;
        m.n_alias_cut = 1;
        m.alias_cut[0].off = 0x4000;
        m.alias_cut[0].len = 8;
        memcpy(m.alias_cut[0].orig, orig_cut, 8);
        memcpy(m.alias_cut[0].cut, cut_bytes, 8);

        map_image(&m, dir);

        CHECK(m.size == mapped_sz, "!FAR mapped size rounded to 16 KB");
        // Verify bit-identical text (with ALIAS_CUT restored), ro/data, patch, and zeroed tail.
        uint8_t *expected = (uint8_t *)calloc(1, mapped_sz);
        assert(expected != NULL);
        memcpy(expected, raw, file_sz);
        memcpy(expected + 0x4000, orig_cut, 8);
        CHECK(memcmp(m.base, expected, key_off) == 0, "!FAR [0..key_off) bytes bit-identical (including ALIAS_CUT)");
        CHECK(memcmp(m.base + patch_off, expected + patch_off, mapped_sz - patch_off) == 0,
              "!FAR [patch_off..m->size) bytes + zero tail bit-identical");

        // Verify key page populated properly
        const uint64_t *kp = (const uint64_t *)(m.base + key_off);
        CHECK(kp[508] == (uint64_t)g_key18 * 8 && kp[511] == (uint64_t)g_keygate * 8, "!FAR key page values match");

        // Execute ARM64 functions directly from file-backed text, COW ALIAS_CUT text, mmap patch, and tail patch!
        int (*fn_text)(void) = (int (*)(void))(m.base + 0x0);
        int (*fn_cut)(void) = (int (*)(void))(m.base + 0x4000);
        int (*fn_p0)(void) = (int (*)(void))(m.base + patch_off);
        int (*fn_p1)(void) = (int (*)(void))(m.base + patch_off + 0x4000);
        CHECK(fn_text() == 42, "!FAR execute file-backed text ret -> 42");
        CHECK(fn_cut() == 99, "!FAR execute COW ALIAS_CUT restored text ret -> 99");
        CHECK(fn_p0() == 123, "!FAR execute file-backed patch page 0 ret -> 123");
        CHECK(fn_p1() == 234, "!FAR execute patch tail page ret -> 234");

        munmap(m.base, m.size);
        unlink(ppath);
        free(expected);
        free(raw);
    }
}

static void test_map_image_far(const char *dir) {
    // Mode 0: FAR without back_len, unaligned front patch tail (< 16 KB), gap PROT_NONE
    // Mode 1: FAR with back_len, 16 KB-aligned back_file_off (file-backed mmap back patch)
    // Mode 2: FAR with back_len, unaligned back_file_off (pread_full back patch)
    for (int mode = 0; mode < 3; mode++) {
        const uint64_t pre = 0x20000;              // 128 KB before base
        const uint64_t fl = 0x8000;                // 32 KB text + ro/data
        const uint64_t bss_len = 0x4000;           // 16 KB BSS
        const uint64_t key_off = fl + bss_len;     // 0xC000
        const uint64_t back_off = 0x10000;         // 0x10000
        const uint64_t bl = (mode == 0) ? 0 : 0x4000;
        const uint64_t image_size = bl ? (back_off + bl) : (key_off + 0x4000);
        const uint64_t plen_raw = (mode == 1) ? 0x8000 : (0x4000 + 384); // mode 1 => back_file_off 16K-aligned; mode 2 => unaligned
        const size_t file_sz = (size_t)(fl + plen_raw + bl);

        uint8_t *raw = (uint8_t *)calloc(1, file_sz);
        assert(raw != NULL);
        for (size_t i = 0; i < file_sz; i++) raw[i] = (uint8_t)((i * 73u + 5u + (unsigned)mode) & 0xffu);

        // Text at +0x0 (returns 51), ALIAS_CUT at +0x4000 (cut=11, orig=61)
        emit_arm64_ret_fn(raw + 0x0, 51);
        emit_arm64_ret_fn(raw + 0x4000, 11);
        uint8_t orig_cut[8], cut_bytes[8];
        emit_arm64_ret_fn(orig_cut, 61);
        memcpy(cut_bytes, raw + 0x4000, 8);

        // Front patch: page 0 at file_off=fl (returns 71), page 1 tail at fl+0x4000 (returns 72)
        emit_arm64_ret_fn(raw + fl, 71);
        emit_arm64_ret_fn(raw + fl + 0x4000, 72);

        // Back patch at file_off = file_sz - bl (returns 81)
        if (bl) emit_arm64_ret_fn(raw + file_sz - bl, 81);

        char mod_name[32];
        snprintf(mod_name, sizeof mod_name, "far_%d", mode);
        char ppath[1024];
        snprintf(ppath, sizeof ppath, "%s/%s.patched.bin", dir, mod_name);
        CHECK(write_all(ppath, raw, file_sz), "FAR write patched.bin");

        module_t m;
        memset(&m, 0, sizeof m);
        strlcpy(m.name, mod_name, sizeof m.name);
        m.patch_off = -(int64_t)pre;
        m.image_size = image_size;
        m.file_image_len = fl;
        m.back_off = bl ? back_off : 0;
        m.back_len = bl;
        m.text_end = 0x8000;
        m.ro_off = 0x8000;
        m.data_off = 0x8000;
        m.key_page_off = key_off;
        m.key_page_size = 0x4000;
        m.key_idx[0] = 508; m.key_idx[1] = 509; m.key_idx[2] = 510; m.key_idx[3] = 511;
        m.n_alias_cut = 1;
        m.alias_cut[0].off = 0x4000;
        m.alias_cut[0].len = 8;
        memcpy(m.alias_cut[0].orig, orig_cut, 8);
        memcpy(m.alias_cut[0].cut, cut_bytes, 8);

        map_image(&m, dir);

        uint8_t *a = m.base - pre;
        uint64_t expect_plen = (plen_raw + 0x3FFFull) & ~0x3FFFull;
        CHECK(m.size == image_size && m.patch_len == expect_plen, "FAR m->size and m->patch_len exact");

        // Verify [0, fl) bit-identical with ALIAS_CUT restored
        uint8_t *exp_img = (uint8_t *)malloc(fl);
        assert(exp_img != NULL);
        memcpy(exp_img, raw, fl);
        memcpy(exp_img + 0x4000, orig_cut, 8);
        CHECK(memcmp(m.base, exp_img, fl) == 0, "FAR [0..fl) bit-identical including ALIAS_CUT");

        // Verify BSS [fl..key_off) is all zeros
        int bss_zero = 1;
        for (size_t i = 0; i < bss_len; i++) if (m.base[fl + i] != 0) { bss_zero = 0; break; }
        CHECK(bss_zero, "FAR BSS pages zero-filled");

        // Verify front patch + zero tail
        CHECK(memcmp(a, raw + fl, plen_raw) == 0, "FAR front patch bytes bit-identical");
        int tail_zero = 1;
        for (size_t i = plen_raw; i < m.patch_len; i++) if (a[i] != 0) { tail_zero = 0; break; }
        CHECK(tail_zero, "FAR front patch tail zero-filled");

        // Verify back patch bytes if present
        if (bl) CHECK(memcmp(m.base + back_off, raw + file_sz - bl, bl) == 0, "FAR back patch bytes bit-identical");

        // Execute ARM64 functions from text, COW ALIAS_CUT, front patch page 0 & tail, and back patch!
        CHECK(((int (*)(void))(m.base + 0x0))() == 51, "FAR execute file-backed text ret -> 51");
        CHECK(((int (*)(void))(m.base + 0x4000))() == 61, "FAR execute COW ALIAS_CUT text ret -> 61");
        CHECK(((int (*)(void))(a + 0x0))() == 71, "FAR execute file-backed front patch page 0 ret -> 71");
        CHECK(((int (*)(void))(a + 0x4000))() == 72, "FAR execute front patch page 1 ret -> 72");
        if (bl) CHECK(((int (*)(void))(m.base + back_off))() == 81, "FAR execute back patch ret -> 81");

        munmap(a, pre + m.size);
        unlink(ppath);
        free(exp_img);
        free(raw);
    }
}

static void get_vm_mb(double *phys_mb, double *internal_mb, double *external_mb) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        *phys_mb = info.phys_footprint / 1048576.0;
        *internal_mb = info.internal / 1048576.0;
        *external_mb = info.external / 1048576.0;
    } else {
        *phys_mb = *internal_mb = *external_mb = -1.0;
    }
}

static void bench_map_image_128mb(const char *dir) {
#if W44_TSAN
    (void)dir;
    printf("BENCH[map_image 128 MB]: skipped under TSan\n");
    return;
#else
    const size_t sz = 128u * 1024u * 1024u;
    const size_t key_off = sz - 0x8000;
    const size_t patch_off = sz - 0x4000;
    char ppath[1024];
    snprintf(ppath, sizeof ppath, "%s/bench128.patched.bin", dir);

    // Create 128 MB image filled with valid ARM64 `mov w0, #1; ret` pairs
    int fd = open(ppath, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(fd >= 0);
    uint8_t *chunk = (uint8_t *)malloc(1024u * 1024u);
    assert(chunk != NULL);
    for (size_t i = 0; i < 1024u * 1024u; i += 8) emit_arm64_ret_fn(chunk + i, 1);
    for (size_t off = 0; off < sz; off += 1024u * 1024u) {
        size_t w = 0;
        while (w < 1024u * 1024u) {
            ssize_t r = write(fd, chunk + w, 1024u * 1024u - w);
            assert(r > 0);
            w += (size_t)r;
        }
    }
    free(chunk);
    close(fd);

    // Baseline: legacy slurp (malloc + read + MAP_ANON + memcpy + mprotect)
    double p0, i0, e0, p1, i1, e1;
    get_vm_mb(&p0, &i0, &e0);
    uint64_t t0 = now_ns();
    int bfd = open(ppath, O_RDONLY);
    assert(bfd >= 0);
    uint8_t *tmp = (uint8_t *)malloc(sz);
    assert(tmp != NULL);
    size_t got = 0;
    while (got < sz) {
        ssize_t r = read(bfd, tmp + got, sz - got);
        assert(r > 0);
        got += (size_t)r;
    }
    close(bfd);
    uint8_t *anon = (uint8_t *)mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(anon != MAP_FAILED);
    memcpy(anon, tmp, sz);
    free(tmp);
    assert(mprotect(anon, key_off, PROT_READ | PROT_EXEC) == 0);
    assert(mprotect(anon + patch_off, 0x4000, PROT_READ | PROT_EXEC) == 0);
    uint64_t legacy_ns = now_ns() - t0;
    get_vm_mb(&p1, &i1, &e1);
    double legacy_dirty_delta = i1 - i0;
    munmap(anon, sz);

    // New: file-backed MAP_PRIVATE map_image
    module_t m;
    memset(&m, 0, sizeof m);
    strlcpy(m.name, "bench128", sizeof m.name);
    m.patch_off = (int64_t)patch_off;
    m.text_end = key_off;
    m.ro_off = key_off;
    m.data_off = key_off;
    m.key_page_off = key_off;
    m.key_page_size = 0x4000;
    m.key_idx[0] = 508; m.key_idx[1] = 509; m.key_idx[2] = 510; m.key_idx[3] = 511;

    double p2, i2, e2, p3, i3, e3;
    get_vm_mb(&p2, &i2, &e2);
    uint64_t t1 = now_ns();
    map_image(&m, dir);
    uint64_t mmap_ns = now_ns() - t1;
    // Execute a sample of 64 pages across the 128 MB image to prove clean file-backed exec
    uint64_t sum = 0;
    for (size_t off = 0; off < key_off; off += 2u * 1024u * 1024u) {
        sum += (uint64_t)((int (*)(void))(m.base + off))();
    }
    CHECK(sum == 64u, "bench128 file-backed exec across 64 sampled pages == 64");
    get_vm_mb(&p3, &i3, &e3);
    double mmap_dirty_delta = i3 - i2;
    munmap(m.base, m.size);
    unlink(ppath);

    printf("BENCH[map_image 128 MB]: legacy=%.2f ms (dirty_delta=+%.1f MB) vs mmap=%.2f ms (dirty_delta=+%.2f MB), speedup=%.1fx\n",
           legacy_ns / 1e6, legacy_dirty_delta, mmap_ns / 1e6, mmap_dirty_delta,
           mmap_ns ? (double)legacy_ns / (double)mmap_ns : 0.0);
    CHECK(mmap_dirty_delta < 4.0, "128 MB file-backed map_image adds < 4 MB dirty internal pages");
#endif
}

// ===========================================================================
// Part 2: loader.c register_gates (.gates.bin DMG1 vs .gates.tsv)
// ===========================================================================

static void write_dmg1_file(const char *path, const dmg1_rec_t *recs, uint32_t count,
                            const char magic[4], uint32_t version, uint32_t reserved) {
    dmg1_hdr_t h;
    memcpy(h.magic, magic, 4);
    h.version = version;
    h.count = count;
    h.reserved = reserved;
    size_t total = sizeof h + (size_t)count * sizeof(dmg1_rec_t);
    uint8_t *buf = (uint8_t *)malloc(total);
    assert(buf != NULL);
    memcpy(buf, &h, sizeof h);
    if (count) memcpy(buf + sizeof h, recs, (size_t)count * sizeof(dmg1_rec_t));
    CHECK(write_all(path, buf, total), "write DMG1 file");
    free(buf);
}

static void test_register_gates(const char *dir) {
    module_t m;
    memset(&m, 0, sizeof m);
    strlcpy(m.name, "gmod", sizeof m.name);
    m.base = (uint8_t *)(uintptr_t)0x100000000ull;

    char tsv_path[1024], bin_path[1024];
    snprintf(tsv_path, sizeof tsv_path, "%s/gmod.gates.tsv", dir);
    snprintf(bin_path, sizeof bin_path, "%s/gmod.gates.bin", dir);

    // 1. Parity across all gate kinds + positive and negative (FAR) ret offsets
    const char *kinds[6] = { "svc", "cntpct", "cntvct", "cntfrq", "obs", "spin" };
    int64_t rets[6] = { 0x10004, -0x1ffff00, 0x20008, -0x10040, 0x3000c, -0x4000 };
    int32_t args[6] = { 0x21, 0, 18, 3, -5, 0 };
    uint32_t origs[6] = { 0x100, 0x204, 0x308, 0x40c, 0x510, 0x614 };

    FILE *ft = fopen(tsv_path, "w");
    assert(ft != NULL);
    dmg1_rec_t recs[6];
    memset(recs, 0, sizeof recs);
    for (int i = 0; i < 6; i++) {
        if (rets[i] < 0) fprintf(ft, "-0x%llx\t%s\t%d\t0x%x\n", (unsigned long long)(-rets[i]), kinds[i], args[i], origs[i]);
        else fprintf(ft, "0x%llx\t%s\t%d\t0x%x\n", (unsigned long long)rets[i], kinds[i], args[i], origs[i]);
        recs[i].ret = (uint64_t)rets[i];
        recs[i].orig = origs[i];
        recs[i].arg = args[i];
        strlcpy(recs[i].kind, kinds[i], sizeof recs[i].kind);
    }
    fclose(ft);

    // Parse TSV only (no .gates.bin)
    unlink(bin_path);
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6, "register_gates TSV fallback loads 6 gates");
    rec_gate_t tsv_copy[6];
    memcpy(tsv_copy, g_rec_gates, sizeof tsv_copy);

    // Now write matching .gates.bin (newer mtime) and parse via DMG1
    write_dmg1_file(bin_path, recs, 6, "DMG1", 1, 0);
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6, "register_gates DMG1 loads 6 gates");
    int parity_ok = (g_rec_n == 6);
    for (int i = 0; i < 6 && parity_ok; i++) {
        if (g_rec_gates[i].ret_addr != tsv_copy[i].ret_addr ||
            g_rec_gates[i].orig != tsv_copy[i].orig ||
            g_rec_gates[i].arg != tsv_copy[i].arg ||
            strcmp(g_rec_gates[i].kind, tsv_copy[i].kind) != 0) {
            parity_ok = 0;
        }
    }
    CHECK(parity_ok, "register_gates DMG1 and TSV produce 1:1 bit-identical gate registrations (including FAR negative ret)");

    // 2. Newer .gates.tsv mtime overrides stale .gates.bin
    dmg1_rec_t stale = recs[0];
    stale.arg = 9999;
    write_dmg1_file(bin_path, &stale, 1, "DMG1", 1, 0);
    struct timespec ts_old[2] = { { 1700000000, 0 }, { 1700000000, 0 } };
    struct timespec ts_new[2] = { { 1700000010, 0 }, { 1700000010, 0 } };
    CHECK(utimensat(AT_FDCWD, bin_path, ts_old, 0) == 0, "set older mtime on .gates.bin");
    CHECK(utimensat(AT_FDCWD, tsv_path, ts_new, 0) == 0, "set newer mtime on .gates.tsv");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6 && g_rec_gates[0].arg == args[0], "newer .gates.tsv mtime overrides stale .gates.bin");

    // 3. Corrupt .gates.bin cases -> zero partial registration, clean fallback to .gates.tsv
    // 3a: bad magic
    write_dmg1_file(bin_path, &stale, 1, "DMG0", 1, 0);
    CHECK(utimensat(AT_FDCWD, bin_path, ts_new, 0) == 0 && utimensat(AT_FDCWD, tsv_path, ts_old, 0) == 0, "set mtimes");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6 && g_rec_gates[0].arg == args[0], "bad magic falls back cleanly to .gates.tsv");

    // 3b: bad version
    write_dmg1_file(bin_path, &stale, 1, "DMG1", 2, 0);
    CHECK(utimensat(AT_FDCWD, bin_path, ts_new, 0) == 0, "set mtime");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6, "bad version falls back cleanly to .gates.tsv");

    // 3c: missing NUL on record 2 -> record 0 & 1 must NOT be registered before falling back!
    dmg1_rec_t bad_nul[3];
    memcpy(bad_nul, recs, sizeof bad_nul);
    bad_nul[0].arg = 777;
    memset(bad_nul[2].kind, 'X', 8); // non-NUL kind[7]
    write_dmg1_file(bin_path, bad_nul, 3, "DMG1", 1, 0);
    CHECK(utimensat(AT_FDCWD, bin_path, ts_new, 0) == 0, "set mtime");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6 && g_rec_gates[0].arg == args[0], "non-NUL kind[7] in later record causes zero partial registration and clean TSV fallback");

    // 3d: truncated file
    uint8_t trunc[20];
    memset(trunc, 0, sizeof trunc);
    memcpy(trunc, "DMG1", 4);
    put_le32(trunc + 4, 1);
    put_le32(trunc + 8, 1);
    CHECK(write_all(bin_path, trunc, sizeof trunc), "write truncated DMG1");
    CHECK(utimensat(AT_FDCWD, bin_path, ts_new, 0) == 0, "set mtime");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 6, "truncated .gates.bin falls back cleanly to .gates.tsv");

    // 4. Empty count == 0 .gates.bin (16 bytes) succeeds without touching TSV
    write_dmg1_file(bin_path, NULL, 0, "DMG1", 1, 0);
    CHECK(utimensat(AT_FDCWD, bin_path, ts_new, 0) == 0, "set mtime");
    rec_gates_reset(0);
    register_gates(&m, dir);
    CHECK(g_rec_n == 0, "empty count==0 .gates.bin succeeds with 0 gates");

    // 5. Benchmark: 100,000 gates load time (.gates.tsv vs .gates.bin)
    const uint32_t N = 100000u;
    dmg1_rec_t *big = (dmg1_rec_t *)calloc(N, sizeof *big);
    assert(big != NULL);
    FILE *fb = fopen(tsv_path, "w");
    assert(fb != NULL);
    for (uint32_t i = 0; i < N; i++) {
        uint64_t r = 0x100000ull + (uint64_t)i * 16ull;
        uint32_t o = 0x1000u + i * 4u;
        int32_t a = (int32_t)(i & 0x7fu);
        const char *k = kinds[i % 6u];
        fprintf(fb, "0x%llx\t%s\t%d\t0x%x\n", (unsigned long long)r, k, a, o);
        big[i].ret = r;
        big[i].orig = o;
        big[i].arg = a;
        strlcpy(big[i].kind, k, sizeof big[i].kind);
    }
    fclose(fb);
    unlink(bin_path);

    rec_gates_reset(1);
    uint64_t t_tsv0 = now_ns();
    register_gates(&m, dir);
    uint64_t tsv_ns = now_ns() - t_tsv0;
    CHECK(g_rec_n == N, "100k TSV benchmark registered all 100,000 gates");

    write_dmg1_file(bin_path, big, N, "DMG1", 1, 0);
    rec_gates_reset(1);
    uint64_t t_bin0 = now_ns();
    register_gates(&m, dir);
    uint64_t bin_ns = now_ns() - t_bin0;
    CHECK(g_rec_n == N, "100k DMG1 benchmark registered all 100,000 gates");

    printf("BENCH[register_gates 100k]: tsv=%.2f ms vs bin=%.2f ms, speedup=%.1fx\n",
           tsv_ns / 1e6, bin_ns / 1e6, bin_ns ? (double)tsv_ns / (double)bin_ns : 0.0);

    free(big);
    unlink(tsv_path);
    unlink(bin_path);
}

// ===========================================================================
// Part 3: RomFS IMG_ENT_ZSTD_BLK offset-table cache & IMG_ENT_PLAIN_HEAD open
// ===========================================================================

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} bytebuf;

static void bb_append(bytebuf *b, const void *src, size_t n) {
    if (b->len + n > b->cap) {
        size_t ncap = b->cap ? b->cap * 2 : 65536;
        while (ncap < b->len + n) ncap *= 2;
        b->data = (uint8_t *)realloc(b->data, ncap);
        assert(b->data != NULL);
        b->cap = ncap;
    }
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

static size_t zstd_encode_raw(uint8_t *dst, const uint8_t *src, uint32_t len) {
    put_le32(dst, 0xFD2FB528u);
    dst[4] = 0xA0u;
    put_le32(dst + 5, len);
    size_t pos = 9;
    uint32_t off = 0;
    while (off < len) {
        uint32_t chunk = (len - off) > 131072u ? 131072u : (len - off);
        uint32_t last = (off + chunk == len) ? 1u : 0u;
        put_le24(dst + pos, last | (0u << 1) | (chunk << 3));
        pos += 3;
        memcpy(dst + pos, src + off, chunk);
        pos += chunk;
        off += chunk;
    }
    return pos;
}

enum {
    ZBLK_NFILES = 12,      // > 8 cache slots so concurrent threads exercise LRU eviction!
    ZBLK_BSZ = 16384,      // 16 KB blocks
    ZBLK_NBLK = 24,        // 24 blocks per file (384 KB logical, mix of compressed + RAW)
    ZBLK_FILE_SZ = ZBLK_BSZ * ZBLK_NBLK - 137 // partial tail block too!
};

typedef struct {
    romfs_img *img;
    const img_ent *ents[ZBLK_NFILES];
    uint8_t *refs[ZBLK_NFILES];
    uint64_t seed;
    int iters;
    _Atomic int *err_cnt;
} zblk_mt_arg;

static void *zblk_mt_worker(void *varg) {
    zblk_mt_arg *a = (zblk_mt_arg *)varg;
    uint64_t st = a->seed;
    uint8_t buf[32768];
    for (int i = 0; i < a->iters; i++) {
        int fi = (int)(rng_next(&st) % ZBLK_NFILES);
        uint64_t off = rng_next(&st) % (uint64_t)ZBLK_FILE_SZ;
        size_t sz = (size_t)(rng_next(&st) % sizeof buf) + 1u;
        if (off + sz > (uint64_t)ZBLK_FILE_SZ) sz = (size_t)((uint64_t)ZBLK_FILE_SZ - off);
        ssize_t r = romfs_image_read_ent(a->img, a->ents[fi], buf, sz, off);
        if (r != (ssize_t)sz || memcmp(buf, a->refs[fi] + off, sz) != 0) {
            atomic_fetch_add_explicit(a->err_cnt, 1, memory_order_relaxed);
            break;
        }
    }
    return NULL;
}

typedef struct {
    int iters;
    _Atomic int *err_cnt;
} open_mt_arg;

static void *open_mt_worker(void *varg) {
    open_mt_arg *a = (open_mt_arg *)varg;
    static const char *const paths[4] = {
        "w44:/plain_a.bin",
        "w44:/plain_b.dat",
        "w44:/good.zs",
        "w44:/empty.bin",
    };
    for (int i = 0; i < a->iters; i++) {
        uint64_t h = 0;
        Result r = h_fs_OpenFile(&h, paths[i & 3], MODE_READ);
        if (r != RES_OK) {
            atomic_fetch_add_explicit(a->err_cnt, 1, memory_order_relaxed);
            break;
        }
    }
    return NULL;
}

static void test_romfs_zblk_and_plain_open(const char *dir) {
    char img_path[1024];
    snprintf(img_path, sizeof img_path, "%s/w44_romfs.img", dir);

    // Build a DMROMFS2 image with:
    //   - 12 IMG_ENT_ZSTD_BLK files (z00.blk .. z11.blk), each 24 blocks (mix of Zstd + IMG_ZBLK_RAW_BIT + partial tail)
    //   - 4 plain/zs files for h_fs_OpenFile tests: empty.bin, good.zs (valid Zstd magic), plain_a.bin, plain_b.dat
    bytebuf img = {0};
    uint8_t hdr48[48];
    memset(hdr48, 0, sizeof hdr48);
    bb_append(&img, hdr48, sizeof hdr48);

    typedef struct {
        char name[32];
        uint64_t off;
        uint64_t size;
        uint8_t flags;
    } fmeta;
    fmeta metas[ZBLK_NFILES + 4];
    int nm = 0;

    uint8_t *refs[ZBLK_NFILES];
    uint8_t *tmp_frame = (uint8_t *)malloc(ZBLK_BSZ + 64);
    assert(tmp_frame != NULL);

    // Alphabetically sorted order for DMROMFS2 directory children:
    // empty.bin, good.zs, plain_a.bin, plain_b.dat, z00.blk .. z11.blk
    {
        // empty.bin (0 bytes, flags=0)
        metas[nm++] = (fmeta){ "empty.bin", img.len, 0, 0 };
        // good.zs (64 bytes starting with Zstd magic 28 B5 2F FD, flags=0)
        uint8_t gzs[64];
        memset(gzs, 0x55, sizeof gzs);
        gzs[0] = 0x28; gzs[1] = 0xB5; gzs[2] = 0x2F; gzs[3] = 0xFD;
        metas[nm++] = (fmeta){ "good.zs", img.len, sizeof gzs, 0 };
        bb_append(&img, gzs, sizeof gzs);
        // plain_a.bin (128 bytes, flags=0 -> NOT pack-time flagged, must be promoted to IMG_ENT_PLAIN_HEAD at runtime!)
        uint8_t pa[128];
        memset(pa, 0xAA, sizeof pa);
        metas[nm++] = (fmeta){ "plain_a.bin", img.len, sizeof pa, 0 };
        bb_append(&img, pa, sizeof pa);
        // plain_b.dat (128 bytes, flags=0)
        uint8_t pb[128];
        memset(pb, 0xBB, sizeof pb);
        metas[nm++] = (fmeta){ "plain_b.dat", img.len, sizeof pb, 0 };
        bb_append(&img, pb, sizeof pb);
    }

    for (int fi = 0; fi < ZBLK_NFILES; fi++) {
        refs[fi] = (uint8_t *)malloc(ZBLK_FILE_SZ);
        assert(refs[fi] != NULL);
        uint64_t seed = UINT64_C(0x4400112233445566) ^ ((uint64_t)fi * UINT64_C(0x9E3779B97F4A7C15));
        for (size_t k = 0; k < ZBLK_FILE_SZ; k++) refs[fi][k] = (uint8_t)((rng_next(&seed) >> 56) ^ (k & 0xffu));

        uint64_t ent_off = img.len;
        uint8_t bhdr[8];
        put_le32(bhdr, ZBLK_BSZ);
        put_le32(bhdr + 4, ZBLK_NBLK);
        bb_append(&img, bhdr, 8);
        size_t tbl_pos = img.len;
        uint8_t zeros[ZBLK_NBLK * 8];
        memset(zeros, 0, sizeof zeros);
        bb_append(&img, zeros, sizeof zeros);
        size_t data_start = img.len;

        for (int bi = 0; bi < ZBLK_NBLK; bi++) {
            size_t lo = (size_t)bi * ZBLK_BSZ;
            uint32_t blen = (uint32_t)((ZBLK_FILE_SZ - lo) < ZBLK_BSZ ? (ZBLK_FILE_SZ - lo) : ZBLK_BSZ);
            uint64_t word = 0;
            if ((bi + fi) % 4 == 1) {
                bb_append(&img, refs[fi] + lo, blen);
                word = (uint64_t)(img.len - data_start) | IMG_ZBLK_RAW_BIT;
            } else {
                size_t flen = zstd_encode_raw(tmp_frame, refs[fi] + lo, blen);
                bb_append(&img, tmp_frame, flen);
                word = (uint64_t)(img.len - data_start);
            }
            put_le64(img.data + tbl_pos + (size_t)bi * 8, word);
        }

        snprintf(metas[nm].name, sizeof metas[nm].name, "z%02d.blk", fi);
        metas[nm].off = ent_off;
        metas[nm].size = ZBLK_FILE_SZ;
        metas[nm].flags = IMG_ENT_ZSTD_BLK;
        nm++;
    }
    free(tmp_frame);

    // Index table + string pool
    uint64_t ioff = img.len;
    bytebuf names = {0};
    img_ent root = { 1, (uint64_t)nm, 0, 0, 0, 0 };
    bb_append(&img, &root, sizeof root);
    for (int i = 0; i < nm; i++) {
        img_ent e;
        e.a = metas[i].off;
        e.b = metas[i].size;
        e.name = (uint32_t)names.len;
        e.nlen = (uint16_t)strlen(metas[i].name);
        e.type = 1;
        e.flags = metas[i].flags;
        bb_append(&img, &e, sizeof e);
        bb_append(&names, metas[i].name, e.nlen);
    }
    bb_append(&img, names.data, names.len);
    uint64_t isz = img.len - ioff;

    memcpy(img.data, "DMROMFS2", 8);
    put_le64(img.data + 8, ioff);
    put_le64(img.data + 16, isz);
    put_le64(img.data + 24, (uint64_t)(1 + nm));
    put_le64(img.data + 32, 0);
    put_le64(img.data + 40, 0);
    CHECK(write_all(img_path, img.data, img.len), "write DMROMFS2 test image");
    free(names.data);
    free(img.data);

    // 1. Open image and test MAPPED (m->map != NULL) 8-thread concurrent reads across all 12 ZSTD_BLK files
    romfs_img *m = romfs_image_open(img_path);
    CHECK(m != NULL && m->map != NULL, "romfs_image_open succeeded with mmap");
    const img_ent *zents[ZBLK_NFILES];
    for (int fi = 0; fi < ZBLK_NFILES; fi++) zents[fi] = &m->e[1 + 4 + fi];

    {
        atomic_store_explicit(&g_romfs_pread_calls, 0, memory_order_relaxed);
        pthread_t th[8];
        zblk_mt_arg args[8];
        _Atomic int errs = 0;
        for (int t = 0; t < 8; t++) {
            args[t] = (zblk_mt_arg){ m, {0}, {0}, UINT64_C(0x1111) + (uint64_t)t * 97u, W44_TSAN ? 400 : 1000, &errs };
            for (int fi = 0; fi < ZBLK_NFILES; fi++) { args[t].ents[fi] = zents[fi]; args[t].refs[fi] = refs[fi]; }
            assert(pthread_create(&th[t], NULL, zblk_mt_worker, &args[t]) == 0);
        }
        for (int t = 0; t < 8; t++) pthread_join(th[t], NULL);
        CHECK(atomic_load(&errs) == 0, "mapped 8-thread ZSTD_BLK random reads across 12 files bit-exact");
        CHECK(atomic_load(&g_romfs_pread_calls) == 0, "mapped ZSTD_BLK uses zero-copy romfs_image_mapped (0 pread calls)");
    }

    // 2. Unmap m->map to exercise UNMAPPED 8-slot zblk_cache (concurrent eviction + refill under TSan!)
    munmap((void *)m->map, m->map_len);
    m->map = NULL;
    m->map_len = 0;
    {
        pthread_t th[8];
        zblk_mt_arg args[8];
        _Atomic int errs = 0;
        for (int t = 0; t < 8; t++) {
            args[t] = (zblk_mt_arg){ m, {0}, {0}, UINT64_C(0x2222) + (uint64_t)t * 131u, W44_TSAN ? 400 : 1000, &errs };
            for (int fi = 0; fi < ZBLK_NFILES; fi++) { args[t].ents[fi] = zents[fi]; args[t].refs[fi] = refs[fi]; }
            assert(pthread_create(&th[t], NULL, zblk_mt_worker, &args[t]) == 0);
        }
        for (int t = 0; t < 8; t++) pthread_join(th[t], NULL);
        CHECK(atomic_load(&errs) == 0, "unmapped 8-thread ZSTD_BLK reads across 12 files (>8 cache slots) bit-exact & TSan-clean");
    }

    // 3. Measure unmapped ZSTD_BLK sequential streaming: cache_disabled=1 (before: preads hdr+ends every read) vs zblk_cache enabled (after)
    {
        // Re-open fresh unmapped image so zcache & zblk_cache start cold
        romfs_img *um = romfs_image_open(img_path);
        assert(um != NULL);
        munmap((void *)um->map, um->map_len);
        um->map = NULL; um->map_len = 0;
        const img_ent *ze = &um->e[1 + 4 + 0];
        uint8_t *out = (uint8_t *)malloc(ZBLK_FILE_SZ);
        assert(out != NULL);

        // Before: cache_disabled=1 (bypasses zblk_cache + cache_slab + zcache -> pread hdr + ends + payload every read)
        um->cache_disabled = 1;
        atomic_store_explicit(&g_romfs_pread_calls, 0, memory_order_relaxed);
        uint64_t t0 = now_ns();
        for (int pass = 0; pass < 4; pass++) {
            for (size_t off = 0; off < ZBLK_FILE_SZ; off += 4096) {
                size_t want = (ZBLK_FILE_SZ - off) < 4096 ? (ZBLK_FILE_SZ - off) : 4096;
                ssize_t r = romfs_image_read_ent(um, ze, out + off, want, off);
                assert(r == (ssize_t)want);
            }
        }
        uint64_t before_ns = now_ns() - t0;
        uint64_t before_preads = atomic_load(&g_romfs_pread_calls);
        CHECK(memcmp(out, refs[0], ZBLK_FILE_SZ) == 0, "unmapped bypass stream bit-exact");

        // After: zblk_cache + zcache enabled (even across 12 files > zcache capacity, zero repeated hdr/ends preads!)
        um->cache_disabled = 0;
        atomic_store_explicit(&g_romfs_pread_calls, 0, memory_order_relaxed);
        uint64_t t1 = now_ns();
        for (int pass = 0; pass < 4; pass++) {
            for (size_t off = 0; off < ZBLK_FILE_SZ; off += 4096) {
                size_t want = (ZBLK_FILE_SZ - off) < 4096 ? (ZBLK_FILE_SZ - off) : 4096;
                ssize_t r = romfs_image_read_ent(um, ze, out + off, want, off);
                assert(r == (ssize_t)want);
            }
        }
        uint64_t after_ns = now_ns() - t1;
        uint64_t after_preads = atomic_load(&g_romfs_pread_calls);
        CHECK(memcmp(out, refs[0], ZBLK_FILE_SZ) == 0, "unmapped cached stream bit-exact");
        CHECK(after_preads < before_preads / 4, "unmapped ZSTD_BLK cache eliminates >75% of pread syscalls");

        printf("BENCH[unmapped ZSTD_BLK 4x384KB]: before=%.2f ms (%llu preads) vs after=%.2f ms (%llu preads), speedup=%.1fx\n",
               before_ns / 1e6, (unsigned long long)before_preads,
               after_ns / 1e6, (unsigned long long)after_preads,
               after_ns ? (double)before_ns / (double)after_ns : 0.0);

        free(out);
        romfs_image_close(um);
    }

    // 4. Test hle_fs.c h_fs_OpenFile IMG_ENT_PLAIN_HEAD promotion + memo==1 -> IMG_ENT_HEAD_READ + concurrent TSan
    {
        romfs_img *fm = romfs_image_open(img_path);
        assert(fm != NULL);
        // Mount as "w44" in g_mnt
        int mi = atomic_load_explicit(&g_nmnt, memory_order_relaxed);
        memset(&g_mnt[mi], 0, sizeof g_mnt[mi]);
        strlcpy(g_mnt[mi].name, "w44", sizeof g_mnt[mi].name);
        g_mnt[mi].ro = 1;
        g_mnt[mi].immutable = 1;
        g_mnt[mi].img = fm;
        g_mnt[mi].txn_root = -1;
        atomic_store_explicit(&g_mnt[mi].fast_img, 1, memory_order_release);
        atomic_store_explicit(&g_nmnt, mi + 1, memory_order_release);

        img_ent *e_empty = &fm->e[1];
        img_ent *e_goodzs = &fm->e[2];
        img_ent *e_plaina = &fm->e[3];
        img_ent *e_plainb = &fm->e[4];
        CHECK((__atomic_load_n(&e_plaina->flags, __ATOMIC_RELAXED) & IMG_ENT_PLAIN_HEAD) == 0,
              "plain_a.bin starts without IMG_ENT_PLAIN_HEAD");

        // Pre-set head_memo=1 on plain_b.dat to verify memo==1 promotes IMG_ENT_PLAIN_HEAD!
        atomic_store_explicit(&fm->head_memo[4], 1, memory_order_relaxed);

        uint64_t h = 0;
        CHECK(h_fs_OpenFile(&h, "w44:/plain_a.bin", MODE_READ) == RES_OK, "OpenFile plain_a.bin (1st open)");
        CHECK(__atomic_load_n(&e_plaina->flags, __ATOMIC_RELAXED) == 0 &&
              atomic_load_explicit(&fm->head_memo[3], memory_order_relaxed) == 1,
              "plain_a.bin 1st open records head_memo=1 and preserves clean flags==0");
        CHECK(h_fs_OpenFile(&h, "w44:/plain_a.bin", MODE_READ) == RES_OK, "OpenFile plain_a.bin (2nd open)");
        CHECK((__atomic_load_n(&e_plaina->flags, __ATOMIC_RELAXED) & IMG_ENT_PLAIN_HEAD) != 0,
              "plain_a.bin 2nd open promotes IMG_ENT_PLAIN_HEAD for 1-load fast path");
        CHECK(h_fs_OpenFile(&h, "w44:/empty.bin", MODE_READ) == RES_OK &&
              h_fs_OpenFile(&h, "w44:/empty.bin", MODE_READ) == RES_OK, "OpenFile empty.bin x2");
        CHECK((__atomic_load_n(&e_empty->flags, __ATOMIC_RELAXED) & IMG_ENT_PLAIN_HEAD) != 0,
              "empty.bin promoted to IMG_ENT_PLAIN_HEAD on repeat open");
        CHECK(h_fs_OpenFile(&h, "w44:/plain_b.dat", MODE_READ) == RES_OK, "OpenFile plain_b.dat (memo==1)");
        CHECK((__atomic_load_n(&e_plainb->flags, __ATOMIC_RELAXED) & IMG_ENT_PLAIN_HEAD) != 0,
              "memo==1 promotes IMG_ENT_PLAIN_HEAD on open");
        CHECK(h_fs_OpenFile(&h, "w44:/good.zs", MODE_READ) == RES_OK, "OpenFile good.zs");
        CHECK((__atomic_load_n(&e_goodzs->flags, __ATOMIC_RELAXED) & (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD)) == IMG_ENT_HEAD_READ,
              "good.zs sets IMG_ENT_HEAD_READ and not IMG_ENT_BAD_HEAD");

        // Reset flags & memo and hammer concurrently from 8 threads under TSan!
        __atomic_store_n(&e_empty->flags, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&e_goodzs->flags, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&e_plaina->flags, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&e_plainb->flags, 0, __ATOMIC_RELAXED);
        for (int k = 1; k <= 4; k++) atomic_store_explicit(&fm->head_memo[k], 0, memory_order_relaxed);

        pthread_t th[8];
        open_mt_arg oarg = { W44_TSAN ? 1000 : 5000, NULL };
        _Atomic int oerrs = 0;
        oarg.err_cnt = &oerrs;
        for (int t = 0; t < 8; t++) assert(pthread_create(&th[t], NULL, open_mt_worker, &oarg) == 0);
        for (int t = 0; t < 8; t++) pthread_join(th[t], NULL);
        CHECK(atomic_load(&oerrs) == 0, "8-thread concurrent OpenFile TSan-clean");
        CHECK((__atomic_load_n(&e_plaina->flags, __ATOMIC_RELAXED) & IMG_ENT_PLAIN_HEAD) != 0,
              "concurrent OpenFile sets IMG_ENT_PLAIN_HEAD on plain_a.bin");

        // Microbenchmark: 200,000 repeated OpenFile calls (cold-flag path vs IMG_ENT_PLAIN_HEAD fast path)
        const int OPENS = W44_TSAN ? 20000 : 200000;
        uint64_t t_fast0 = now_ns();
        for (int i = 0; i < OPENS; i++) {
            uint64_t fh = 0;
            (void)h_fs_OpenFile(&fh, "w44:/plain_a.bin", MODE_READ);
        }
        uint64_t fast_ns = now_ns() - t_fast0;

        // Simulate old path where IMG_ENT_PLAIN_HEAD is NOT set (only head_memo=1)
        uint64_t t_slow0 = now_ns();
        for (int i = 0; i < OPENS; i++) {
            __atomic_store_n(&e_plaina->flags, 0, __ATOMIC_RELAXED);
            atomic_store_explicit(&fm->head_memo[3], 0, memory_order_relaxed);
            uint64_t fh = 0;
            (void)h_fs_OpenFile(&fh, "w44:/plain_a.bin", MODE_READ);
        }
        uint64_t slow_ns = now_ns() - t_slow0;
        printf("BENCH[OpenFile %dk plain]: unflagged=%.1f ns/op vs IMG_ENT_PLAIN_HEAD=%.1f ns/op\n",
               OPENS / 1000, (double)slow_ns / OPENS, (double)fast_ns / OPENS);

        atomic_store_explicit(&g_nmnt, mi, memory_order_release);
        atomic_store_explicit(&g_mnt[mi].fast_img, 0, memory_order_release);
        g_mnt[mi].img = NULL;
        romfs_image_close(fm);
    }

    romfs_image_close(m);
    for (int fi = 0; fi < ZBLK_NFILES; fi++) free(refs[fi]);
    unlink(img_path);
}

int main(void) {
    init_keys_once();
    char dir[] = "/tmp/w44-loader-romfs-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    test_map_image_non_far(dir);
    test_map_image_far(dir);
    bench_map_image_128mb(dir);
    test_register_gates(dir);
    test_romfs_zblk_and_plain_open(dir);

    rmdir(dir);
    free(g_rec_gates);

    int checks = atomic_load(&g_checks);
    int failed = atomic_load(&g_failed);
    printf("W44-4 C suite: %d/%d checks passed%s\n", checks - failed, checks, W44_TSAN ? " (TSan)" : "");
    return failed ? 1 : 0;
}
