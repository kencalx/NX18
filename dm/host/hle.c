// Import resolution (implemented ones go to the host, the rest go to named stubs) and host gate dispatch.
#include "hle.h"
#include "dm_gov.h"
#include "dm_line.h"
#define DM_FS_QOS_WEAK 1
#include "fs_qos.h"
#ifndef DM_CLOCK_POLL_DEFINED
#define DM_CLOCK_POLL_DEFINED 1
__attribute__((weak)) void dm_clock_poll(uint64_t site, const uint64_t *regs) { (void)site; (void)regs; }
#endif
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <dlfcn.h>
#include <limits.h>
#include <stdatomic.h>
#include <time.h>
#include <zlib.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#ifdef DM_ZSTD
#ifndef ZSTD_STATIC_LINKING_ONLY
#define ZSTD_STATIC_LINKING_ONLY
#endif
#ifndef ZSTD_DISABLE_DEPRECATE_WARNINGS
#define ZSTD_DISABLE_DEPRECATE_WARNINGS
#endif
#include "dm_zstd.h"
#endif
#ifdef DM_LIBDEFLATE
#include "libdeflate.h"
#endif

// ---------- Unimplemented imports: named stubs (the statically assembled stub table in entry.S, the k-th = movz x9,#k; b unimpl_entry) ----------
#define MAX_STUB 4096                 // Matches the .rept count in entry.S
static unsigned g_nstub;
static const char *g_stub_name[MAX_STUB];
static uint8_t g_stub_seen[MAX_STUB], g_stub_gfx[MAX_STUB];
extern uint64_t unimpl_stubs[MAX_STUB];   // 8 bytes per stub

// The OpenGL (EGL) and Vulkan layers were removed in 0.5 (Metal 4 only; the code is in git at 93c34371). An NVN game may still import their functions without calling
// them (Absolum: SDL3's EGL and Vulkan support; Balatro's LÖVE links vkGetInstanceProcAddr), so those names keep a named stub, and only a call to one stops the game.
// Names as the APIs spell them: vk / egl / gl and then a capital letter (glslcCompile, NVN's own GLSL compiler in hle_glslc.c, is not one)
static int gfx_api_name(const char *n) {
    return (n[0] == 'v' && n[1] == 'k' && n[2] >= 'A' && n[2] <= 'Z') || (n[0] == 'e' && n[1] == 'g' && n[2] == 'l' && n[3] >= 'A' && n[3] <= 'Z') ||
           (n[0] == 'g' && n[1] == 'l' && n[2] >= 'A' && n[2] <= 'Z');
}

uint64_t unimpl_c(unsigned idx, uint64_t *regs) {
    if (g_stub_gfx[idx]) die("[RED] this game renders with OpenGL/Vulkan, which NX 18 does not support (Metal 4 only; the layer was removed in 0.5): it called %s", g_stub_name[idx]);
    if (!g_stub_seen[idx]) {   // once per stub (a counter in the byte wrapped every 256 calls: Ace Attorney Investigations Collection calls nnProfilerRecordHeartbeat every frame)
        g_stub_seen[idx] = 1;
        LOG("UNIMPL %s (x0=%#llx x1=%#llx x2=%#llx)", g_stub_name[idx], regs[0], regs[1], regs[2]);
    }
    return 0;
}

// Name hash over the swhle section, built at the first lookup. Startup resolution is single-threaded;
// runtime NRO relocation holds the loader's module write lock, so later lookups and stub insertions are serialized too.
// resolve_import used to strcmp its way through the whole section for every import no module defines, and
// hle_implements for every weak one: 270 entries (the HLE hooks and the libc passthrough table of hle_table.c, and then the
// Vulkan and GL tables of the layers removed in 0.5) per lookup. These were the last by-name linear scans of the loading phase
// whose module symbol tables module_sym's hash already fixed (loader.c build_symhash, whose comment measured
// that phase at 77-86 ms of the ① load before it)
static uint32_t name_h(const char *s) { uint32_t h = 2166136261u; while (*s) h = (h ^ (uint8_t)*s++) * 16777619u; return h; }
static unsigned *g_hle_idx, g_hle_mask; static const hle_ent *g_hle_sec;
static const hle_ent *hle_find(const char *name) {
    if (!g_hle_mask) {
        unsigned long secsz;
        g_hle_sec = (const hle_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swhle", &secsz);
        unsigned n = g_hle_sec ? (unsigned)(secsz / sizeof *g_hle_sec) : 0;
        unsigned cap = 16; while (cap < n * 2) cap <<= 1;
        g_hle_idx = calloc(cap, sizeof *g_hle_idx); g_hle_mask = cap - 1;
        for (unsigned i = 0; i < n; i++)   // the first entry of a duplicated name wins, as the linear scan did
            for (unsigned j = name_h(g_hle_sec[i].name) & g_hle_mask;; j = (j + 1) & g_hle_mask) {
                if (!g_hle_idx[j]) { g_hle_idx[j] = i + 1; break; }
                if (!strcmp(g_hle_sec[g_hle_idx[j] - 1].name, g_hle_sec[i].name)) break;
            }
    }
    if (!g_hle_sec) return NULL;
    for (unsigned j = name_h(name) & g_hle_mask; g_hle_idx[j]; j = (j + 1) & g_hle_mask)
        if (!strcmp(g_hle_sec[g_hle_idx[j] - 1].name, name)) return &g_hle_sec[g_hle_idx[j] - 1];
    return NULL;
}

// Forward declaration of 128-byte isolated fast-gate slow bitmask (defined below).
typedef union { _Atomic uint32_t val; char pad_[128]; } dm_fast_svc_slow_line_t;
extern dm_fast_svc_slow_line_t dm_fast_svc_slow_slot_ __asm__("_dm_fast_svc_slow");

uint64_t resolve_import(module_t *m, const char *name) {
    const hle_ent *e = hle_find(name);
    { static int hc_checked; if (!hc_checked) { hc_checked = 1; if (getenv("DM_HLECOUNT")) atomic_fetch_or_explicit(&dm_fast_svc_slow_slot_.val, 1u << 16, memory_order_release); } }
    if (e) {
        if (g_flag.imports) { Dl_info di; dladdr(e->fn, &di); LOG("import %s -> %s", name, di.dli_sname); }
        void *hlecount_wrap(const char *, const char *, void *); return (uint64_t)hlecount_wrap("HLE", name, e->fn);   // With DM_HLECOUNT it is a counting stub (including the libc passthrough table)
    }
    // Reuse the stub if one was already allocated for the same name (its own hash: the reuse scan over every stub was quadratic in the stub count)
    void *hlecount_wrap(const char *, const char *, void *);
    static unsigned *stub_idx, stub_mask;
    if (stub_idx)
        for (unsigned j = name_h(name) & stub_mask; stub_idx[j]; j = (j + 1) & stub_mask)
            if (!strcmp(g_stub_name[stub_idx[j] - 1], name)) return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[stub_idx[j] - 1]);
    if (g_nstub >= MAX_STUB) die("stub overflow");
    unsigned k = g_nstub++;
    g_stub_name[k] = name; g_stub_gfx[k] = gfx_api_name(name);
    if (!stub_idx || (unsigned)g_nstub * 2 > stub_mask + 1) {   // the first stub, or past half full: (re)build at twice the size
        unsigned cap = stub_idx ? (stub_mask + 1) * 2 : 512;
        free(stub_idx); stub_idx = calloc(cap, sizeof *stub_idx); stub_mask = cap - 1;
        for (unsigned i = 0; i < (unsigned)g_nstub; i++)
            for (unsigned j = name_h(g_stub_name[i]) & stub_mask;; j = (j + 1) & stub_mask) {
                if (!stub_idx[j]) { stub_idx[j] = i + 1; break; }
                if (!strcmp(g_stub_name[stub_idx[j] - 1], g_stub_name[i])) break;   // a duplicated name: keep the lower index
            }
    } else
        for (unsigned j = name_h(name) & stub_mask;; j = (j + 1) & stub_mask)
            if (!stub_idx[j]) { stub_idx[j] = k + 1; break; }
    (void)m;
    return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[k]);
}

// The host implements this import (the swhle table), without allocating a stub for it
int hle_implements(const char *name) { return hle_find(name) != NULL; }

void stubs_report(void) { LOG("stubs=%u", g_nstub); }

// ---------- Host gate dispatch ----------
// The rewriter replaces every svc #n / mrs cntpct / cntvct / cntfrq with a call to dm_gate; here we remember, by gate block return point (absolute address), what it originally was.
// Lookup: open-addressing hash, one hit (it used to do module_of + a linear compare over 110 entries on every gate call, keyed by in-module offset, which would collide across modules).
enum { G_SVC, G_CNTPCT, G_CNTVCT, G_OBS, G_SPIN, G_CNTFRQ };
_Static_assert(G_SVC == 0 && G_CNTPCT == 1 && G_CNTVCT == 2 && G_OBS == 3 && G_SPIN == 4 && G_CNTFRQ == 5,
               "gate kind IDs must match patch_nso.py packed fast-gate values");
// Observation gates (inserted offline from the rewriter's OBS table): number → read-only callback; with no callback attached the gate returns after one pass in and out
void (*dm_obs_fn[OBS_MAX])(uint64_t *regs, int param); static int g_obs_have[OBS_MAX];
#define g_obs_fn dm_obs_fn
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { if (id <= 0 || id >= OBS_MAX) die("observation gate number out of range %d", id); g_obs_fn[id] = fn; }
int gate_obs_present(int id) { return id > 0 && id < OBS_MAX && g_obs_have[id]; }
typedef struct { uint64_t ret; int kind, arg; uint64_t orig; } gate_t;
#define GATE_BITS 15                     // 32768 slots, gate count ≤ 8192, load factor ≤ 1/4 (spin wait gates: Tears of the Kingdom's main has 843)
static gate_t g_gate[1u << GATE_BITS];
static int g_ngate;
static inline unsigned gate_h(uint64_t a) { return (unsigned)(((a >> 2) * 0x9E3779B97F4A7C15ull) >> (64 - GATE_BITS)); }

void gate_register(uint64_t ret_abs, const char *kind, int arg, uint64_t orig) {
    int k = !strcmp(kind, "svc") ? G_SVC : !strcmp(kind, "cntpct") ? G_CNTPCT : !strcmp(kind, "cntvct") ? G_CNTVCT : !strcmp(kind, "obs") ? G_OBS : !strcmp(kind, "spin") ? G_SPIN : !strcmp(kind, "cntfrq") ? G_CNTFRQ : -1;
    if (k < 0) die("unknown gate kind %s", kind);
    if (k == G_OBS) { if ((arg & 0xff) <= 0 || (arg & 0xff) >= OBS_MAX) die("observation gate number out of range %d", arg & 0xff); g_obs_have[arg & 0xff] = 1; }
    if (++g_ngate > (1 << GATE_BITS) / 4) die("gate overflow");
    unsigned i = gate_h(ret_abs);
    while (g_gate[i].ret) { if (g_gate[i].ret == ret_abs) die("gate registered twice %#llx", ret_abs); i = (i + 1) & ((1u << GATE_BITS) - 1); }
    g_gate[i] = (gate_t){ret_abs, k, arg, orig};
}

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr);   // hle_svc.c

// mrs xN, cntfrq_el0 (patch_nso.py sends it to the gate): the frequency of the ticks the counter gates return, the guest's 19.2 MHz (31.25 MHz for the Switch 2). The host's own
// register describes the host's counter instead: 24 MHz on earlier Apple chips, 1 GHz measured on a development Mac (dm/gfx/nvn/nvn_entry.S), so a game converting ticks to time
// with it got times 20 % short, or 32 to 52 times short on that Mac. Before the rewriter's rule the read stayed in place and gave the host's register; DM_CNTFRQ=0 gives that value
// again (an A/B against builds without the rule; the rewritten code is the same either way). No game is known to read the register. The switch is read once, under pthread_once,
// and exactly "0" turns it on, as DM_AAC_FLUSH takes it, so a value such as "00" or "0x…" leaves the guest's frequency. Only an arm64 host has
// the register to give; elsewhere (a test build on another architecture) the switch is logged as having no effect and the guest's value stays.
#if defined(__aarch64__)
static int g_cntfrq_host;
#endif
static pthread_once_t g_cntfrq_once = PTHREAD_ONCE_INIT;
static void cntfrq_read_switch(void) {
    const char *e = getenv("DM_CNTFRQ");
    if (!(e && !strcmp(e, "0"))) return;
#if defined(__aarch64__)
    g_cntfrq_host = 1; LOG("[gate] DM_CNTFRQ=0: mrs cntfrq_el0 gives the host's counter frequency, not the guest's");
#else
    LOG("[gate] DM_CNTFRQ=0 has no effect on this architecture (no host cntfrq_el0 to read): mrs cntfrq_el0 gives the guest's frequency");
#endif
}
static uint64_t cntfrq_value(void) {
    pthread_once(&g_cntfrq_once, cntfrq_read_switch);
#if defined(__aarch64__)
    if (g_cntfrq_host) { uint64_t f; __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f)); return f; }
#endif
    return dm_sdk_ounce() ? 31250000 : 19200000;
}

// Cached cntfrq_el0 value read by entry.S _dm_fast_cntfrq_impl (0 until initialized on first guest read, after modules load).
_Atomic uint64_t dm_cntfrq_cached;
uint64_t dm_cntfrq_init_fast(void) {
    uint64_t f = cntfrq_value();
    atomic_store_explicit(&dm_cntfrq_cached, f, memory_order_release);
    return f;
}

// Global fast-gate leaf SVC slow-path gate (read by entry.S _dm_fast_gate):
//   bits  0..15: active parked sleepers in os_sync_wait_on_address (park_yield, hle_thread.c)
//   bit  16:     DM_HLECOUNT enabled
//   bit  17:     g_core_preempt != 0 (hle_thread.c)
// Padded to a full 128-byte Apple Silicon cache line with linker symbol _dm_fast_svc_slow at offset 0.
_Static_assert(sizeof(dm_fast_svc_slow_line_t) == 128 && offsetof(dm_fast_svc_slow_line_t, val) == 0,
               "dm_fast_svc_slow must occupy a full 128-byte cache line");
__attribute__((aligned(128), used)) dm_fast_svc_slow_line_t dm_fast_svc_slow_slot_ __asm__("_dm_fast_svc_slow") = {0};
// Weak fallbacks for constant GetInfo (0x29) fast table (strong definitions live in hle_svc.c; keeps standalone entry.S+hle.c tests linking cleanly).
__attribute__((weak)) _Alignas(64) uint64_t dm_fast_info_val[32];
__attribute__((weak)) _Atomic uint32_t dm_fast_info_mask;
_Static_assert(offsetof(struct dm_flags, thr) == 0 && offsetof(struct dm_flags, dbg) == 12,
               "g_flag.thr / g_flag.dbg offsets must match entry.S _dm_fast_gate");
__attribute__((constructor)) static void dm_fast_svc_init(void) {
    if (getenv("DM_HLECOUNT")) atomic_fetch_or_explicit(&dm_fast_svc_slow_slot_.val, 1u << 16, memory_order_release);
}

// Lazy reverse lookup from gate return address to original SVC offset (called only by ctx_fill() and svcBreak, never on the hot SVC path).
uint64_t dm_gate_orig_for_ret(uint64_t ret_addr) {
    for (unsigned i = gate_h(ret_addr); g_gate[i].ret; i = (i + 1) & ((1u << GATE_BITS) - 1))
        if (g_gate[i].ret == ret_addr) return g_gate[i].orig;
    return ret_addr;
}

// Direct static-packed gate dispatch called by entry.S _dm_gate_static: bypasses the 768 KB g_gate hash table lookup while preserving full 800 B context.
uint64_t gate_dispatch_static(uint64_t ret_addr, uint64_t *regs, uint64_t packed) {
    int kind = (int)(packed >> 24);
    int arg = (int)(packed & 0xffffffu);
    switch (kind) {
        case G_OBS:
            if ((arg & 0xff) > 0 && (arg & 0xff) < OBS_MAX && g_obs_fn[arg & 0xff])
                g_obs_fn[arg & 0xff](regs, arg >> 8);
            return 0;
        case G_SVC: {
            void thr_svc_enter(uint64_t *, uint64_t), thr_svc_leave(void);
            thr_svc_enter(regs, ret_addr);
            uint64_t r = svc_dispatch(arg, regs, ret_addr);
            thr_svc_leave();
            return r;
        }
        case G_CNTPCT: case G_CNTVCT: {
            guest_clock_read_wait();
            dm_clock_poll(ret_addr, regs);
            uint64_t t = guest_ticks();
            if (arg == 18) pthread_setspecific(g_key18, (void *)(uintptr_t)t); else regs[arg] = t;
            return t;
        }
        case G_CNTFRQ: {
            uint64_t f = cntfrq_value();
            if (arg == 18) pthread_setspecific(g_key18, (void *)(uintptr_t)f); else regs[arg] = f;
            return f;
        }
        default:
            return gate_dispatch(ret_addr, regs);
    }
}

uint64_t gate_dispatch(uint64_t ret_addr, uint64_t *regs) {
    for (unsigned i = gate_h(ret_addr);; i = (i + 1) & ((1u << GATE_BITS) - 1)) {
        const gate_t *g = &g_gate[i];
        if (g->ret == ret_addr) switch (g->kind) {
            case G_CNTPCT: case G_CNTVCT: {
                guest_clock_read_wait();
                dm_clock_poll(g->orig, regs);
                uint64_t t = guest_ticks();    // the system counter (19.2 / 31.25 MHz); original instruction mrs xN, cntpct_el0, arg = N
                // dm_gate does not restore x18 (the Apple platform register): the guest's x18 is the thread slot K18, which every rewritten x18 site reads
                if (g->arg == 18) pthread_setspecific(g_key18, (void *)(uintptr_t)t); else regs[g->arg] = t;
                return t;
            }
            case G_CNTFRQ: {   // mrs xN, cntfrq_el0, arg = N: the frequency of the ticks above (cntfrq_value); into x18 through thread slot K18, as for the counter
                uint64_t f = cntfrq_value();
                if (g->arg == 18) pthread_setspecific(g_key18, (void *)(uintptr_t)f); else regs[g->arg] = f;
                return f;
            }
            case G_OBS: if (g_obs_fn[g->arg & 0xff]) g_obs_fn[g->arg & 0xff](regs, g->arg >> 8); return 0;   // dm_gate writes x0–x29 back: the original values, unless the callback changed one (OBS_STDALLOC_INIT)
            case G_SPIN: {   // a pass of a spin wait loop (patch_nso.py "Spin waits"), where the thread may sleep (hle_thread.c dm_spin_wait): inside an SVC frame, so that a thread paused there has its context
                void thr_svc_enter(uint64_t *, uint64_t), thr_svc_leave(void), dm_spin_wait(uint64_t, uint64_t);
                thr_svc_enter(regs, g->orig); dm_spin_wait(ret_addr, g->orig); thr_svc_leave(); return 0; }
            default: {   // register the gate frame on SVC entry / exit: it is the context of a paused thread (hle_thread.c)
                void thr_svc_enter(uint64_t *, uint64_t), thr_svc_leave(void);
                thr_svc_enter(regs, g->orig); uint64_t r = svc_dispatch(g->arg, regs, g->orig); thr_svc_leave(); return r; }
        }
        if (!g->ret) die("unknown gate at %#llx", ret_addr);
    }
}

// ---------- Native HLE_FORCE memory & stateless decompression hijacks (Wave 53) ----------
#ifndef HLE_FORCE_DIRECT
#define HLE_FORCE_DIRECT(mangled, why, ret, cname, ...) HLE_FORCE(mangled, why, ret, cname, __VA_ARGS__)
#endif

// Weak fallbacks so standalone host tests that link hle.c without dm_copy.c, crash.c, loader.c, or hle_bigstack.c still link cleanly.
#ifndef DM_COPY_BIG_WEAK_DEFINED
#define DM_COPY_BIG_WEAK_DEFINED 1
__attribute__((weak)) void dm_copy_big(void *dst, const void *src, size_t n, int site) { (void)site; memcpy(dst, src, n); }
#endif
__attribute__((weak)) void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; }
#if !defined(getsectiondata) && !defined(DM_NO_WEAK_GUEST_SYM)
__attribute__((weak)) void *guest_sym(const char *name) { (void)name; return NULL; }
#endif
#if defined(__aarch64__) && defined(__APPLE__) && !defined(NX18_HAS_BIGSTACK)
__asm__(
    ".text\n"
    ".p2align 2\n"
    ".weak_definition _dm_bigstack_enter\n"
    ".globl _dm_bigstack_enter\n"
    ".private_extern _dm_bigstack_enter\n"
    "_dm_bigstack_enter:\n"
    "    br x16\n"
);
#endif

static inline int dm_ranges_overlap(const void *a, const void *b, size_t n) {
    uintptr_t ua = (uintptr_t)a, ub = (uintptr_t)b;
    return ua >= ub ? (ua - ub < n) : (ub - ua < n);
}

HLE_FORCE_DIRECT("memcpy", "native Darwin memcpy / dm_copy_big for large non-overlapping guest copies",
                 void *, h_force_memcpy, void *dst, const void *src, size_t n) {
    if (n >= 65536u) {
        dm_guest_write_prepare(dst, n);
        if (!dm_ranges_overlap(dst, src, n)) {
            if (dm_copy_big) { dm_copy_big(dst, src, n, 5); return dst; }
            return memcpy(dst, src, n);
        }
        return memmove(dst, src, n);
    }
    return memcpy(dst, src, n);
}

HLE_FORCE_DIRECT("memmove", "native Darwin memmove / dm_copy_big for large non-overlapping guest moves",
                 void *, h_force_memmove, void *dst, const void *src, size_t n) {
    if (n >= 65536u) {
        dm_guest_write_prepare(dst, n);
        if (!dm_ranges_overlap(dst, src, n) && dm_copy_big) {
            dm_copy_big(dst, src, n, 5);
            return dst;
        }
    }
    return memmove(dst, src, n);
}

HLE_FORCE_DIRECT("memset", "native Darwin memset with write-protect dirty prepare for large guest fills",
                 void *, h_force_memset, void *dst, int c, size_t n) {
    if (n >= 65536u) dm_guest_write_prepare(dst, n);
    return memset(dst, c, n);
}

// Host Darwin libz.1.dylib loader (resolved once via dlopen so dm/host/Makefile and standalone tests need no -lz link flag).
typedef int (*dm_zlib_inflateInit_fn)(z_streamp, const char *, int);
typedef int (*dm_zlib_inflateInit2_fn)(z_streamp, int, const char *, int);
typedef int (*dm_zlib_inflate_fn)(z_streamp, int);
typedef int (*dm_zlib_inflateReset_fn)(z_streamp);
typedef int (*dm_zlib_inflateReset2_fn)(z_streamp, int);
typedef int (*dm_zlib_inflateEnd_fn)(z_streamp);
typedef int (*dm_zlib_uncompress_fn)(Bytef *, uLongf *, const Bytef *, uLong);
typedef int (*dm_zlib_uncompress2_fn)(Bytef *, uLongf *, const Bytef *, uLong *);
static struct {
    dm_zlib_inflateInit_fn inflateInit_;
    dm_zlib_inflateInit2_fn inflateInit2_;
    dm_zlib_inflate_fn inflate;
    dm_zlib_inflateReset_fn inflateReset;
    dm_zlib_inflateReset2_fn inflateReset2;
    dm_zlib_inflateEnd_fn inflateEnd;
    dm_zlib_uncompress_fn uncompress;
    dm_zlib_uncompress2_fn uncompress2;
    int (*inflateSetDictionary)(z_streamp, const Bytef *, uInt);
    int (*inflateGetHeader)(z_streamp, gz_headerp);
    int (*inflateCopy)(z_streamp, z_streamp);
    int (*inflateSync)(z_streamp);
    int (*inflatePrime)(z_streamp, int, int);
    int ready;
} g_dm_zlib;
static pthread_once_t g_dm_zlib_once = PTHREAD_ONCE_INIT;

// 128-byte cache-line isolated locks for stateful Zstd and streaming Zlib shadow tables.
DM_LINE(pthread_mutex_t, g_zstd_shadow_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_zstd_shadow_mu (g_zstd_shadow_mu_line_.g_zstd_shadow_mu)
DM_LINE(pthread_mutex_t, g_zlib_shadow_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_zlib_shadow_mu (g_zlib_shadow_mu_line_.g_zlib_shadow_mu)

static void dm_zlib_load(void) {
    void *h = dlopen("/usr/lib/libz.1.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!h) return;
    g_dm_zlib.inflateInit_ = (dm_zlib_inflateInit_fn)dlsym(h, "inflateInit_");
    g_dm_zlib.inflateInit2_ = (dm_zlib_inflateInit2_fn)dlsym(h, "inflateInit2_");
    g_dm_zlib.inflate = (dm_zlib_inflate_fn)dlsym(h, "inflate");
    g_dm_zlib.inflateReset = (dm_zlib_inflateReset_fn)dlsym(h, "inflateReset");
    g_dm_zlib.inflateReset2 = (dm_zlib_inflateReset2_fn)dlsym(h, "inflateReset2");
    g_dm_zlib.inflateEnd = (dm_zlib_inflateEnd_fn)dlsym(h, "inflateEnd");
    g_dm_zlib.uncompress = (dm_zlib_uncompress_fn)dlsym(h, "uncompress");
    g_dm_zlib.uncompress2 = (dm_zlib_uncompress2_fn)dlsym(h, "uncompress2");
    g_dm_zlib.inflateSetDictionary = (int (*)(z_streamp, const Bytef *, uInt))dlsym(h, "inflateSetDictionary");
    g_dm_zlib.inflateGetHeader = (int (*)(z_streamp, gz_headerp))dlsym(h, "inflateGetHeader");
    g_dm_zlib.inflateCopy = (int (*)(z_streamp, z_streamp))dlsym(h, "inflateCopy");
    g_dm_zlib.inflateSync = (int (*)(z_streamp))dlsym(h, "inflateSync");
    g_dm_zlib.inflatePrime = (int (*)(z_streamp, int, int))dlsym(h, "inflatePrime");
    g_dm_zlib.ready = g_dm_zlib.inflateInit_ && g_dm_zlib.inflateInit2_ && g_dm_zlib.inflate &&
                      g_dm_zlib.inflateReset && g_dm_zlib.inflateReset2 && g_dm_zlib.inflateEnd &&
                      g_dm_zlib.uncompress && g_dm_zlib.uncompress2;
}

// Accumulate < 4 KiB streaming decompression outputs in TLS before flushing whole >= 4 KiB chunks to
// dm_gov_note_zstd_read so small-buffer inflate/ZSTD_decompressStream loops do not 4x-8x over-count zstd_kb.
static _Thread_local uint32_t t_zstd_byte_acc;
static inline void hle_note_decomp_bytes(uint64_t bytes) {
    if (!bytes) return;
    if (bytes >= 4096ull) {
        uint64_t total = bytes + (uint64_t)t_zstd_byte_acc;
        t_zstd_byte_acc = 0u;
        dm_gov_note_zstd_read(total);
        return;
    }
    uint32_t acc = t_zstd_byte_acc + (uint32_t)bytes;
    if (acc >= 4096u) {
        uint32_t flush = acc & ~4095u;
        t_zstd_byte_acc = acc & 4095u;
        dm_gov_note_zstd_read((uint64_t)flush);
    } else {
        t_zstd_byte_acc = acc;
    }
}

#ifdef DM_LIBDEFLATE
static pthread_once_t g_dm_libdeflate_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_dm_libdeflate_key;
static int g_dm_libdeflate_key_ok;

static void dm_libdeflate_tls_destroy(void *p) {
    if (p) libdeflate_free_decompressor((struct libdeflate_decompressor *)p);
}

static void dm_libdeflate_key_init(void) {
    if (pthread_key_create(&g_dm_libdeflate_key, dm_libdeflate_tls_destroy) == 0) {
        g_dm_libdeflate_key_ok = 1;
    }
}

static struct libdeflate_decompressor *dm_libdeflate_tls_get(void) {
    pthread_once(&g_dm_libdeflate_once, dm_libdeflate_key_init);
    if (!g_dm_libdeflate_key_ok) return NULL;
    struct libdeflate_decompressor *d =
        (struct libdeflate_decompressor *)pthread_getspecific(g_dm_libdeflate_key);
    if (!d) {
        d = libdeflate_alloc_decompressor();
        if (!d) return NULL;
        if (pthread_setspecific(g_dm_libdeflate_key, d) != 0) {
            libdeflate_free_decompressor(d);
            return NULL;
        }
    }
    return d;
}
#endif

static unsigned dm_zlib_decompress_oneshot(void *dst, size_t dstSz, const void *src, size_t srcSz, int wbits) {
    if ((!dst && dstSz) || (!src && srcSz)) return 0;
#ifdef DM_LIBDEFLATE
    if (dst && dstSz > 0 && src && srcSz > 0 && (wbits == 15 || wbits == 31 || wbits == -15)) {
        struct libdeflate_decompressor *d = dm_libdeflate_tls_get();
        if (d) {
            dm_guest_write_prepare(dst, dstSz);
            size_t actual_in = 0, actual_out = 0;
            enum libdeflate_result res;
            if (wbits == 15) {
                res = libdeflate_zlib_decompress_ex(d, src, srcSz, dst, dstSz, &actual_in, &actual_out);
            } else if (wbits == 31) {
                res = libdeflate_gzip_decompress_ex(d, src, srcSz, dst, dstSz, &actual_in, &actual_out);
            } else {
                res = libdeflate_deflate_decompress_ex(d, src, srcSz, dst, dstSz, &actual_in, &actual_out);
            }
            if (res == LIBDEFLATE_SUCCESS && actual_out <= dstSz) {
                int multi_gzip = 0;
                if (wbits == 31 && actual_in < srcSz && srcSz - actual_in >= 2) {
                    const uint8_t *rem = (const uint8_t *)src + actual_in;
                    if (rem[0] == 0x1f && rem[1] == 0x8b) multi_gzip = 1;
                }
                if (!multi_gzip) {
                    if (actual_out > 0) hle_note_decomp_bytes((uint64_t)actual_out);
                    return 1u;
                }
            }
            // Fall through to Darwin libz for concatenated multi-member gzip or any edge case.
        }
    }
#endif
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return 0;
    if (dst && dstSz) dm_guest_write_prepare(dst, dstSz);
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (g_dm_zlib.inflateInit2_(&zs, wbits, ZLIB_VERSION, (int)sizeof zs) != Z_OK) return 0;
    const uint8_t *in_p = (const uint8_t *)src;
    uint8_t *out_p = (uint8_t *)dst;
    size_t in_rem = srcSz, out_rem = dstSz, total_produced = 0;
    int rc = Z_OK;
    for (;;) {
        if (zs.avail_in == 0 && in_rem > 0) {
            uInt chunk = in_rem > (size_t)UINT_MAX ? UINT_MAX : (uInt)in_rem;
            zs.next_in = (Bytef *)(uintptr_t)in_p;
            zs.avail_in = chunk;
            in_p += chunk;
            in_rem -= chunk;
        }
        if (zs.avail_out == 0 && out_rem > 0) {
            uInt chunk = out_rem > (size_t)UINT_MAX ? UINT_MAX : (uInt)out_rem;
            zs.next_out = (Bytef *)out_p;
            zs.avail_out = chunk;
            out_p += chunk;
            out_rem -= chunk;
        }
        rc = g_dm_zlib.inflate(&zs, (in_rem == 0 && out_rem == 0) ? Z_FINISH : Z_NO_FLUSH);
        if (rc == Z_STREAM_END) {
            if (wbits == 31) {
                size_t rem_total = (size_t)zs.avail_in + in_rem;
                if (rem_total >= 2) {
                    uint8_t b0 = zs.avail_in >= 1 ? zs.next_in[0] : in_p[0];
                    uint8_t b1 = zs.avail_in >= 2 ? zs.next_in[1] : (zs.avail_in == 1 ? in_p[0] : in_p[1]);
                    if (b0 == 0x1f && b1 == 0x8b && g_dm_zlib.inflateReset(&zs) == Z_OK) {
                        total_produced += (size_t)zs.total_out;
                        continue;
                    }
                }
            }
            break;
        }
        if (rc == Z_BUF_ERROR && (in_rem > 0 || out_rem > 0)) continue;
        if (rc != Z_OK) break;
    }
    size_t produced = total_produced + (size_t)zs.total_out;
    unsigned ok = (rc == Z_STREAM_END && produced <= dstSz) ? 1u : 0u;
    g_dm_zlib.inflateEnd(&zs);
    if (ok && produced > 0) hle_note_decomp_bytes((uint64_t)produced);
    return ok;
}

HLE_FORCE_BIG("_ZN2nn4util14DecompressZlibEPvmPKvmS1_m", "native host libdeflate/libz DecompressZlib (windowBits=15) on big host stack",
              unsigned, h_util_DecompressZlib, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    (void)work; (void)workSz;
    return dm_zlib_decompress_oneshot(dst, dstSz, src, srcSz, 15);
}

HLE_FORCE_BIG("_ZN2nn4util14DecompressGzipEPvmPKvmS1_m", "native host libdeflate/libz DecompressGzip (windowBits=31) on big host stack",
              unsigned, h_util_DecompressGzip, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    (void)work; (void)workSz;
    return dm_zlib_decompress_oneshot(dst, dstSz, src, srcSz, 31);
}

HLE_FORCE_BIG("_ZN2nn4util17DecompressDeflateEPvmPKvmS1_m", "native host libdeflate/libz DecompressDeflate (windowBits=-15) on big host stack",
              unsigned, h_util_DecompressDeflate, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    (void)work; (void)workSz;
    return dm_zlib_decompress_oneshot(dst, dstSz, src, srcSz, -15);
}

HLE_FORCE_BIG("uncompress", "native host libdeflate/libz uncompress on big host stack",
              int, h_zlib_uncompress, Bytef *dest, uLongf *destLen, const Bytef *source, uLong sourceLen) {
    if (!destLen) return Z_STREAM_ERROR;
#ifdef DM_LIBDEFLATE
    if (dest && *destLen > 0 && source && sourceLen > 0) {
        struct libdeflate_decompressor *d = dm_libdeflate_tls_get();
        if (d) {
            dm_guest_write_prepare(dest, (size_t)*destLen);
            size_t actual_in = 0, actual_out = 0;
            enum libdeflate_result res = libdeflate_zlib_decompress_ex(
                d, source, (size_t)sourceLen, dest, (size_t)*destLen, &actual_in, &actual_out);
            if (res == LIBDEFLATE_SUCCESS) {
                *destLen = (uLongf)actual_out;
                if (actual_out > 0) hle_note_decomp_bytes((uint64_t)actual_out);
                return Z_OK;
            }
            // Fall through to Darwin libz to preserve exact zlib error codes and partial output behavior.
        }
    }
#endif
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return Z_MEM_ERROR;
    if (dest && *destLen) dm_guest_write_prepare(dest, (size_t)*destLen);
    int rc = g_dm_zlib.uncompress(dest, destLen, source, sourceLen);
    if (rc == Z_OK && *destLen > 0) hle_note_decomp_bytes((uint64_t)*destLen);
    return rc;
}

HLE_FORCE_BIG("uncompress2", "native host libdeflate/libz uncompress2 on big host stack",
              int, h_zlib_uncompress2, Bytef *dest, uLongf *destLen, const Bytef *source, uLong *sourceLen) {
    if (!destLen || !sourceLen) return Z_STREAM_ERROR;
#ifdef DM_LIBDEFLATE
    if (dest && *destLen > 0 && source && *sourceLen > 0) {
        struct libdeflate_decompressor *d = dm_libdeflate_tls_get();
        if (d) {
            dm_guest_write_prepare(dest, (size_t)*destLen);
            size_t actual_in = 0, actual_out = 0;
            enum libdeflate_result res = libdeflate_zlib_decompress_ex(
                d, source, (size_t)*sourceLen, dest, (size_t)*destLen, &actual_in, &actual_out);
            if (res == LIBDEFLATE_SUCCESS) {
                *destLen = (uLongf)actual_out;
                *sourceLen = (uLong)actual_in;
                if (actual_out > 0) hle_note_decomp_bytes((uint64_t)actual_out);
                return Z_OK;
            }
            // Fall through to Darwin libz to preserve exact zlib error codes and consumed-input count.
        }
    }
#endif
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return Z_MEM_ERROR;
    if (dest && *destLen) dm_guest_write_prepare(dest, (size_t)*destLen);
    int rc = g_dm_zlib.uncompress2(dest, destLen, source, sourceLen);
    if (rc == Z_OK && *destLen > 0) hle_note_decomp_bytes((uint64_t)*destLen);
    return rc;
}

// ---------- Shadow-mapped streaming Zlib inflate HLE (Wave 59) ----------
enum { DM_ZLIB_SHADOW_MAX = 128 };
typedef struct {
    const z_stream *guest;
    z_stream hz;
    int tainted;
    int ever_produced;
    int in_use;
    int pending_free;
} dm_zlib_shadow_t;
static dm_zlib_shadow_t g_zlib_shadows[DM_ZLIB_SHADOW_MAX];
DM_LINE(_Atomic int, g_zlib_shadow_cnt, 0);
#define g_zlib_shadow_cnt (g_zlib_shadow_cnt_line_.g_zlib_shadow_cnt)
static int g_zlib_shadow_hw;

static int dm_zlib_shadow_attach(z_streamp strm, int wbits, int use_init2) {
    if (!strm || !g_dm_zlib.ready) return Z_STREAM_ERROR;

    pthread_mutex_lock(&g_zlib_shadow_mu);
    dm_zlib_shadow_t *slot = NULL;
    int had_live = 0;
    for (int i = 0; i < g_zlib_shadow_hw; i++) {
        if (g_zlib_shadows[i].guest == strm) {
            if (g_zlib_shadows[i].in_use == 0) {
                slot = &g_zlib_shadows[i];
                slot->guest = NULL;
                slot->in_use = 1;
                had_live = 1;
                atomic_fetch_sub_explicit(&g_zlib_shadow_cnt, 1, memory_order_release);
            } else {
                g_zlib_shadows[i].guest = NULL;
                g_zlib_shadows[i].pending_free = 1;
                atomic_fetch_sub_explicit(&g_zlib_shadow_cnt, 1, memory_order_release);
            }
            break;
        }
    }
    if (!slot) {
        for (int i = 0; i < DM_ZLIB_SHADOW_MAX; i++) {
            if (!g_zlib_shadows[i].guest && g_zlib_shadows[i].in_use == 0 && !g_zlib_shadows[i].pending_free) {
                slot = &g_zlib_shadows[i];
                slot->in_use = 1;
                if (i + 1 > g_zlib_shadow_hw) g_zlib_shadow_hw = i + 1;
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_zlib_shadow_mu);

    if (!slot) return Z_OK; // Shadow table full: guest stream still works via orig fallback
    if (had_live) g_dm_zlib.inflateEnd(&slot->hz);
    memset(&slot->hz, 0, sizeof slot->hz); // NEVER copy guest zalloc/zfree/opaque into host z_stream (PAC/bigstack safety)
    // Initialize z_stream strictly in-place on &slot->hz so libz internal state->strm == &slot->hz stays valid.
    int rc = use_init2 ? g_dm_zlib.inflateInit2_(&slot->hz, wbits, ZLIB_VERSION, (int)sizeof slot->hz)
                       : g_dm_zlib.inflateInit_(&slot->hz, ZLIB_VERSION, (int)sizeof slot->hz);

    pthread_mutex_lock(&g_zlib_shadow_mu);
    if (rc == Z_OK) {
        slot->guest = strm;
        slot->tainted = 0;
        slot->ever_produced = 0;
        slot->pending_free = 0;
        slot->in_use = 0;
        atomic_fetch_add_explicit(&g_zlib_shadow_cnt, 1, memory_order_release);
    } else {
        memset(slot, 0, sizeof *slot);
    }
    pthread_mutex_unlock(&g_zlib_shadow_mu);
    return rc;
}

static dm_zlib_shadow_t *dm_zlib_shadow_acquire(const z_stream *strm) {
    if (!strm || __builtin_expect(atomic_load_explicit(&g_zlib_shadow_cnt, memory_order_acquire) <= 0, 1)) return NULL;
    pthread_mutex_lock(&g_zlib_shadow_mu);
    dm_zlib_shadow_t *found = NULL;
    for (int i = 0; i < g_zlib_shadow_hw; i++) {
        if (g_zlib_shadows[i].guest == strm) {
            g_zlib_shadows[i].in_use++;
            found = &g_zlib_shadows[i];
            break;
        }
    }
    pthread_mutex_unlock(&g_zlib_shadow_mu);
    return found;
}

static void dm_zlib_shadow_release(dm_zlib_shadow_t *s) {
    if (!s) return;
    int do_free = 0;
    pthread_mutex_lock(&g_zlib_shadow_mu);
    if (s->pending_free && s->in_use == 1) {
        // Keep in_use == 1 while calling inflateEnd in-place on &s->hz outside the lock.
        do_free = 1;
    } else if (s->in_use > 0) {
        s->in_use--;
    }
    pthread_mutex_unlock(&g_zlib_shadow_mu);
    if (do_free) {
        if (g_dm_zlib.ready) g_dm_zlib.inflateEnd(&s->hz);
        pthread_mutex_lock(&g_zlib_shadow_mu);
        memset(s, 0, sizeof *s);
        pthread_mutex_unlock(&g_zlib_shadow_mu);
    }
}

static int dm_zlib_shadow_detach(const z_stream *strm) {
    if (!strm || __builtin_expect(atomic_load_explicit(&g_zlib_shadow_cnt, memory_order_acquire) <= 0, 0)) return Z_STREAM_ERROR;
    dm_zlib_shadow_t *slot = NULL;
    int do_free = 0;
    int found = 0;
    pthread_mutex_lock(&g_zlib_shadow_mu);
    for (int i = 0; i < g_zlib_shadow_hw; i++) {
        if (g_zlib_shadows[i].guest == strm) {
            found = 1;
            g_zlib_shadows[i].guest = NULL;
            g_zlib_shadows[i].pending_free = 1;
            atomic_fetch_sub_explicit(&g_zlib_shadow_cnt, 1, memory_order_release);
            if (g_zlib_shadows[i].in_use == 0) {
                g_zlib_shadows[i].in_use = 1;
                slot = &g_zlib_shadows[i];
                do_free = 1;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_zlib_shadow_mu);
    if (do_free && slot) {
        int rc = g_dm_zlib.ready ? g_dm_zlib.inflateEnd(&slot->hz) : Z_OK;
        pthread_mutex_lock(&g_zlib_shadow_mu);
        memset(slot, 0, sizeof *slot);
        pthread_mutex_unlock(&g_zlib_shadow_mu);
        return rc;
    }
    return found ? Z_OK : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflateInit_", "shadow-mapped native host libz inflateInit_ on big host stack",
              int, h_zlib_inflateInit_, z_streamp strm, const char *version, int stream_size) {
    typedef int (*orig_fn)(z_streamp, const char *, int);
    orig_fn orig = (orig_fn)guest_sym("inflateInit_");
    int rc = orig ? orig(strm, version, stream_size) : Z_OK;
    if (orig && rc != Z_OK) return rc;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (g_dm_zlib.ready && strm && stream_size == (int)sizeof(z_stream)) {
        int hrc = dm_zlib_shadow_attach(strm, 15, 0);
        if (!orig) return hrc;
    } else if (!orig) {
        return Z_VERSION_ERROR;
    }
    return rc;
}

HLE_FORCE_BIG("inflateInit2_", "shadow-mapped native host libz inflateInit2_ on big host stack",
              int, h_zlib_inflateInit2_, z_streamp strm, int windowBits, const char *version, int stream_size) {
    typedef int (*orig_fn)(z_streamp, int, const char *, int);
    orig_fn orig = (orig_fn)guest_sym("inflateInit2_");
    int rc = orig ? orig(strm, windowBits, version, stream_size) : Z_OK;
    if (orig && rc != Z_OK) return rc;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (g_dm_zlib.ready && strm && stream_size == (int)sizeof(z_stream)) {
        int hrc = dm_zlib_shadow_attach(strm, windowBits, 1);
        if (!orig) return hrc;
    } else if (!orig) {
        return Z_VERSION_ERROR;
    }
    return rc;
}

HLE_FORCE_BIG("inflate", "shadow-mapped native host libz inflate on big host stack",
              int, h_zlib_inflate, z_streamp strm, int flush) {
    typedef int (*orig_fn)(z_streamp, int);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s && !s->tainted && g_dm_zlib.ready) {
        uInt orig_ao = strm->avail_out;
        s->hz.next_in = strm->next_in;
        s->hz.avail_in = strm->avail_in;
        s->hz.next_out = strm->next_out;
        s->hz.avail_out = strm->avail_out;
        if (s->hz.next_out && s->hz.avail_out) dm_guest_write_prepare(s->hz.next_out, (size_t)s->hz.avail_out);
        int rc = g_dm_zlib.inflate(&s->hz, flush);
        if (rc == Z_NEED_DICT && !s->ever_produced) {
            orig_fn orig = (orig_fn)guest_sym("inflate");
            if (orig) {
                s->tainted = 1;
                dm_zlib_shadow_release(s);
                return orig(strm, flush);
            }
        }
        strm->next_in = s->hz.next_in;
        strm->avail_in = s->hz.avail_in;
        strm->total_in = s->hz.total_in;
        strm->next_out = s->hz.next_out;
        strm->avail_out = s->hz.avail_out;
        strm->total_out = s->hz.total_out;
        strm->adler = s->hz.adler;
        strm->data_type = s->hz.data_type;
        strm->msg = s->hz.msg;
        uInt produced = orig_ao >= s->hz.avail_out ? (orig_ao - s->hz.avail_out) : 0u;
        if (produced > 0u) {
            s->ever_produced = 1;
            hle_note_decomp_bytes((uint64_t)produced);
        }
        dm_zlib_shadow_release(s);
        return rc;
    }
    if (s) dm_zlib_shadow_release(s);
    orig_fn orig = (orig_fn)guest_sym("inflate");
    return orig ? orig(strm, flush) : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflateReset", "shadow-mapped native host libz inflateReset on big host stack",
              int, h_zlib_inflateReset, z_streamp strm) {
    typedef int (*orig_fn)(z_streamp);
    orig_fn orig = (orig_fn)guest_sym("inflateReset");
    int rc = orig ? orig(strm) : Z_OK;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s) {
        int hrc = g_dm_zlib.ready ? g_dm_zlib.inflateReset(&s->hz) : Z_MEM_ERROR;
        if (hrc == Z_OK && (!orig || rc == Z_OK)) {
            s->tainted = 0;
            s->ever_produced = 0;
            if (!orig && strm) {
                strm->total_in = 0;
                strm->total_out = 0;
                strm->msg = NULL;
                strm->adler = s->hz.adler;
            }
        } else {
            s->tainted = 1;
        }
        dm_zlib_shadow_release(s);
        if (!orig) return hrc;
    } else if (!orig) {
        return Z_STREAM_ERROR;
    }
    return rc;
}

HLE_FORCE_BIG("inflateReset2", "shadow-mapped native host libz inflateReset2 on big host stack",
              int, h_zlib_inflateReset2, z_streamp strm, int windowBits) {
    typedef int (*orig_fn)(z_streamp, int);
    orig_fn orig = (orig_fn)guest_sym("inflateReset2");
    int rc = orig ? orig(strm, windowBits) : Z_OK;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s) {
        int hrc = g_dm_zlib.ready ? g_dm_zlib.inflateReset2(&s->hz, windowBits) : Z_MEM_ERROR;
        if (hrc == Z_OK && (!orig || rc == Z_OK)) {
            s->tainted = 0;
            s->ever_produced = 0;
            if (!orig && strm) {
                strm->total_in = 0;
                strm->total_out = 0;
                strm->msg = NULL;
                strm->adler = s->hz.adler;
            }
        } else {
            s->tainted = 1;
        }
        dm_zlib_shadow_release(s);
        if (!orig) return hrc;
    } else if (!orig) {
        return Z_STREAM_ERROR;
    }
    return rc;
}

HLE_FORCE_BIG("inflateEnd", "shadow-mapped native host libz inflateEnd on big host stack",
              int, h_zlib_inflateEnd, z_streamp strm) {
    typedef int (*orig_fn)(z_streamp);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    int hrc = dm_zlib_shadow_detach(strm);
    orig_fn orig = (orig_fn)guest_sym("inflateEnd");
    return orig ? orig(strm) : hrc;
}

HLE_FORCE_BIG("inflateSetDictionary", "shadow-mapped native host libz inflateSetDictionary on big host stack",
              int, h_zlib_inflateSetDictionary, z_streamp strm, const Bytef *dictionary, uInt dictLength) {
    typedef int (*orig_fn)(z_streamp, const Bytef *, uInt);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s && !s->tainted && g_dm_zlib.ready && g_dm_zlib.inflateSetDictionary) {
        int rc = g_dm_zlib.inflateSetDictionary(&s->hz, dictionary, dictLength);
        if (strm) strm->adler = s->hz.adler;
        dm_zlib_shadow_release(s);
        return rc;
    }
    if (s) dm_zlib_shadow_release(s);
    orig_fn orig = (orig_fn)guest_sym("inflateSetDictionary");
    return orig ? orig(strm, dictionary, dictLength) : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflateGetHeader", "keep shadow-mapped zlib in sync when guest registers gz_header",
              int, h_zlib_inflateGetHeader, z_streamp strm, gz_headerp head) {
    typedef int (*orig_fn)(z_streamp, gz_headerp);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    orig_fn orig = (orig_fn)guest_sym("inflateGetHeader");
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s) {
        if (orig && !s->ever_produced) {
            s->tainted = 1;
            dm_zlib_shadow_release(s);
            return orig(strm, head);
        }
        if (!s->tainted && g_dm_zlib.ready && g_dm_zlib.inflateGetHeader) {
            int rc = g_dm_zlib.inflateGetHeader(&s->hz, head);
            dm_zlib_shadow_release(s);
            return rc;
        }
        dm_zlib_shadow_release(s);
    }
    return orig ? orig(strm, head) : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflateCopy", "shadow-mapped native host libz inflateCopy on big host stack",
              int, h_zlib_inflateCopy, z_streamp dest, z_streamp source) {
    typedef int (*orig_fn)(z_streamp, z_streamp);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    orig_fn orig = (orig_fn)guest_sym("inflateCopy");
    dm_zlib_shadow_t *src = dm_zlib_shadow_acquire(source);
    if (src && !src->tainted && g_dm_zlib.ready && g_dm_zlib.inflateCopy && dest) {
        (void)dm_zlib_shadow_detach(dest);
        int rc = Z_MEM_ERROR;
        pthread_mutex_lock(&g_zlib_shadow_mu);
        dm_zlib_shadow_t *slot = NULL;
        for (int i = 0; i < DM_ZLIB_SHADOW_MAX; i++) {
            if (!g_zlib_shadows[i].guest && g_zlib_shadows[i].in_use == 0 && !g_zlib_shadows[i].pending_free) {
                slot = &g_zlib_shadows[i];
                slot->in_use = 1;
                if (i + 1 > g_zlib_shadow_hw) g_zlib_shadow_hw = i + 1;
                break;
            }
        }
        pthread_mutex_unlock(&g_zlib_shadow_mu);
        if (slot) {
            src->hz.next_in = source->next_in;
            src->hz.avail_in = source->avail_in;
            src->hz.next_out = source->next_out;
            src->hz.avail_out = source->avail_out;
            memset(&slot->hz, 0, sizeof slot->hz);
            rc = g_dm_zlib.inflateCopy(&slot->hz, &src->hz);
            if (rc == Z_OK) {
                dest->next_in = slot->hz.next_in;
                dest->avail_in = slot->hz.avail_in;
                dest->total_in = slot->hz.total_in;
                dest->next_out = slot->hz.next_out;
                dest->avail_out = slot->hz.avail_out;
                dest->total_out = slot->hz.total_out;
                dest->adler = slot->hz.adler;
                dest->data_type = slot->hz.data_type;
                dest->msg = slot->hz.msg;
            }
            pthread_mutex_lock(&g_zlib_shadow_mu);
            if (rc == Z_OK) {
                slot->guest = dest;
                slot->tainted = 0;
                slot->ever_produced = src->ever_produced;
                slot->pending_free = 0;
                slot->in_use = 0;
                atomic_fetch_add_explicit(&g_zlib_shadow_cnt, 1, memory_order_release);
            } else {
                memset(slot, 0, sizeof *slot);
            }
            pthread_mutex_unlock(&g_zlib_shadow_mu);
            dm_zlib_shadow_release(src);
            return rc;
        }
        int src_produced = src->ever_produced;
        dm_zlib_shadow_release(src);
        if (src_produced) return Z_MEM_ERROR;
        return orig ? orig(dest, source) : Z_MEM_ERROR;
    }
    if (src) dm_zlib_shadow_release(src);
    if (dest) (void)dm_zlib_shadow_detach(dest);
    return orig ? orig(dest, source) : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflateSync", "shadow-mapped native host libz inflateSync on big host stack",
              int, h_zlib_inflateSync, z_streamp strm) {
    typedef int (*orig_fn)(z_streamp);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s && !s->tainted && g_dm_zlib.ready && g_dm_zlib.inflateSync) {
        s->hz.next_in = strm->next_in;
        s->hz.avail_in = strm->avail_in;
        int rc = g_dm_zlib.inflateSync(&s->hz);
        strm->next_in = s->hz.next_in;
        strm->avail_in = s->hz.avail_in;
        strm->total_in = s->hz.total_in;
        strm->data_type = s->hz.data_type;
        strm->msg = s->hz.msg;
        dm_zlib_shadow_release(s);
        return rc;
    }
    if (s) dm_zlib_shadow_release(s);
    orig_fn orig = (orig_fn)guest_sym("inflateSync");
    return orig ? orig(strm) : Z_STREAM_ERROR;
}

HLE_FORCE_BIG("inflatePrime", "shadow-mapped native host libz inflatePrime on big host stack",
              int, h_zlib_inflatePrime, z_streamp strm, int bits, int value) {
    typedef int (*orig_fn)(z_streamp, int, int);
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    dm_zlib_shadow_t *s = dm_zlib_shadow_acquire(strm);
    if (s && !s->tainted && g_dm_zlib.ready && g_dm_zlib.inflatePrime) {
        int rc = g_dm_zlib.inflatePrime(&s->hz, bits, value);
        dm_zlib_shadow_release(s);
        return rc;
    }
    if (s) dm_zlib_shadow_release(s);
    orig_fn orig = (orig_fn)guest_sym("inflatePrime");
    return orig ? orig(strm, bits, value) : Z_STREAM_ERROR;
}

// Bounds-checked NEON 16 B wild-copy + overlapping match-copy LZ4 block decoder (with optional prefix/external dictionary).
int dm_lz4_decode_block(const char *src, char *dst, int compressedSize, int targetOutputSize, int dstCapacity, int partial,
                               const char *dictStart, int dictSize) {
    if (compressedSize <= 0 || dstCapacity < 0 || !src || (!dst && dstCapacity > 0)) return -1;
    if (dictSize < 0 || (dictSize > 0 && !dictStart)) return -1;
    if (partial) {
        if (targetOutputSize < 0) return -1;
        if (targetOutputSize == 0) return 0;
        if (targetOutputSize > dstCapacity) targetOutputSize = dstCapacity;
    } else {
        targetOutputSize = dstCapacity;
    }
    if (dst && dstCapacity > 0) dm_guest_write_prepare(dst, (size_t)dstCapacity);

    const uint8_t *ip = (const uint8_t *)src;
    const uint8_t *const iend = ip + (size_t)compressedSize;
    uint8_t *op = (uint8_t *)dst;
    uint8_t *const obase = op;
    uint8_t *const oend = op + (size_t)dstCapacity;
    uint8_t *const otarget = op + (size_t)targetOutputSize;
    const size_t dict_sz = (size_t)dictSize;
    const uint8_t *const dict_end = dict_sz ? ((const uint8_t *)dictStart + dict_sz) : NULL;
    const int dict_contig = (dict_sz > 0 && dict_end == obase);

    for (;;) {
        if (ip >= iend) return -1;
        unsigned token = *ip++;
        size_t lit = token >> 4;
        if (lit == 15u) {
            for (;;) {
                if (ip >= iend) return -1;
                unsigned s = *ip++;
                lit += s;
                if (lit > (size_t)(iend - ip)) return -1;
                if (s != 255u) break;
            }
        }
        if (lit > (size_t)(iend - ip)) return -1;
        if (partial && lit >= (size_t)(otarget - op)) {
            size_t copy = (size_t)(otarget - op);
            if (copy) memcpy(op, ip, copy);
            op += copy;
            int produced = (int)(op - obase);
            if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
            return produced;
        }
        if (lit > (size_t)(oend - op)) return -1;
        if (lit) {
#if defined(__aarch64__)
            if ((size_t)(otarget - op) - lit >= 16u && (size_t)(iend - ip) - lit >= 16u) {
                uint8_t *d = op;
                const uint8_t *s = ip;
                uint8_t *const dend = op + lit;
                do {
                    vst1q_u8(d, vld1q_u8(s));
                    d += 16u;
                    s += 16u;
                } while (d < dend);
            } else
#endif
            {
                memcpy(op, ip, lit);
            }
            ip += lit;
            op += lit;
        }
        if (ip == iend) {
            int produced = (int)(op - obase);
            if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
            return produced;
        }
        if ((size_t)(iend - ip) < 2u) return -1;
        size_t off = (size_t)ip[0] | ((size_t)ip[1] << 8);
        ip += 2u;
        size_t out_so_far = (size_t)(op - obase);
        if (off == 0 || off > out_so_far + dict_sz) return -1;

        size_t mlen = (token & 0x0Fu) + 4u;
        if ((token & 0x0Fu) == 15u) {
            for (;;) {
                if (ip >= iend) return -1;
                unsigned s = *ip++;
                mlen += s;
                if (!partial && mlen > (size_t)(oend - op)) return -1;
                if (mlen > (size_t)INT_MAX) return -1;
                if (s != 255u) break;
            }
        }
        size_t copy_len = mlen;
        int stop_after = 0;
        if (partial && copy_len >= (size_t)(otarget - op)) {
            copy_len = (size_t)(otarget - op);
            stop_after = 1;
        } else if (copy_len > (size_t)(oend - op)) {
            return -1;
        }

        if (off > out_so_far && !dict_contig) {
            // Non-contiguous external dictionary match reaching before dst into [dictStart, dictStart + dictSize).
            size_t dict_back = off - out_so_far;
            const uint8_t *dmatch = dict_end - dict_back;
            if (copy_len <= dict_back) {
                memcpy(op, dmatch, copy_len);
                op += copy_len;
            } else {
                memcpy(op, dmatch, dict_back);
                op += dict_back;
                size_t rem = copy_len - dict_back;
                const uint8_t *wrap = obase;
                for (size_t k = 0; k < rem; k++) op[k] = wrap[k];
                op += rem;
            }
            if (stop_after) {
                int produced = (int)(op - obase);
                if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
                return produced;
            }
            continue;
        }

        const uint8_t *match = op - off;
        if (off == 1u) {
            memset(op, match[0], copy_len);
            op += copy_len;
        } else if (off >= 16u) {
#if defined(__aarch64__)
            size_t rem = copy_len;
            if (off >= 64u) {
                while (rem >= 64u) {
                    uint8x16_t v0 = vld1q_u8(match + 0u);
                    uint8x16_t v1 = vld1q_u8(match + 16u);
                    uint8x16_t v2 = vld1q_u8(match + 32u);
                    uint8x16_t v3 = vld1q_u8(match + 48u);
                    vst1q_u8(op + 0u, v0);
                    vst1q_u8(op + 16u, v1);
                    vst1q_u8(op + 32u, v2);
                    vst1q_u8(op + 48u, v3);
                    op += 64u;
                    match += 64u;
                    rem -= 64u;
                }
            } else {
                // 16 <= off < 64: each 16 B store completes before the next 16 B load 16 B ahead.
                while (rem >= 64u) {
                    vst1q_u8(op + 0u,  vld1q_u8(match + 0u));
                    vst1q_u8(op + 16u, vld1q_u8(match + 16u));
                    vst1q_u8(op + 32u, vld1q_u8(match + 32u));
                    vst1q_u8(op + 48u, vld1q_u8(match + 48u));
                    op += 64u;
                    match += 64u;
                    rem -= 64u;
                }
            }
            if (rem) {
                if ((size_t)(otarget - op) - rem >= 16u) {
                    uint8_t *d = op;
                    const uint8_t *s = match;
                    uint8_t *const dend = op + rem;
                    do {
                        vst1q_u8(d, vld1q_u8(s));
                        d += 16u;
                        s += 16u;
                    } while (d < dend);
                    op = dend;
                } else {
                    while (rem >= 16u) {
                        vst1q_u8(op, vld1q_u8(match));
                        op += 16u;
                        match += 16u;
                        rem -= 16u;
                    }
                    while (rem--) *op++ = *match++;
                }
            }
#else
            if (copy_len <= off) {
                memcpy(op, match, copy_len);
                op += copy_len;
            } else {
                for (size_t k = 0; k < copy_len; k++) op[k] = match[k];
                op += copy_len;
            }
#endif
        } else {
            // Overlapping match with 2 <= off < 16: prime a full multiple of `off` >= 16 B, then NEON copy from distance `step`.
            size_t step = off * ((16u + off - 1u) / off);
#if defined(__aarch64__)
            if (copy_len > step && (size_t)(otarget - op) - copy_len >= 16u) {
                for (size_t k = 0; k < step; k++) op[k] = match[k];
                uint8_t *d = op + step;
                const uint8_t *s = op;
                uint8_t *const dend = op + copy_len;
                do {
                    vst1q_u8(d, vld1q_u8(s));
                    d += 16u;
                    s += 16u;
                } while (d < dend);
                op = dend;
            } else
#endif
            {
                for (size_t k = 0; k < copy_len; k++) op[k] = match[k];
                op += copy_len;
            }
        }
        if (stop_after) {
            int produced = (int)(op - obase);
            if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
            return produced;
        }
    }
}

HLE_FORCE_BIG("LZ4_decompress_safe", "native bounds-checked NEON LZ4 block decoder on big host stack",
              int, h_lz4_decompress_safe, const char *src, char *dst, int compressedSize, int dstCapacity) {
    return dm_lz4_decode_block(src, dst, compressedSize, dstCapacity, dstCapacity, 0, NULL, 0);
}

HLE_FORCE_BIG("LZ4_decompress_safe_partial", "native bounds-checked NEON LZ4 partial block decoder on big host stack",
              int, h_lz4_decompress_safe_partial, const char *src, char *dst, int compressedSize, int targetOutputSize, int dstCapacity) {
    return dm_lz4_decode_block(src, dst, compressedSize, targetOutputSize, dstCapacity, 1, NULL, 0);
}

HLE_FORCE_BIG("LZ4_decompress_safe_usingDict", "native bounds-checked NEON LZ4 dictionary block decoder on big host stack",
              int, h_lz4_decompress_safe_usingDict, const char *src, char *dst, int compressedSize, int dstCapacity, const char *dictStart, int dictSize) {
    return dm_lz4_decode_block(src, dst, compressedSize, dstCapacity, dstCapacity, 0, dictStart, dictSize);
}

#ifdef DM_ZSTD
// ---------- Stateless & shadow-mapped stateful Zstd HLE (Wave 59) ----------
enum { DM_ZSTD_DYN_MAX = 256, DM_ZSTD_STATIC_MAX = 32, DM_ZSTD_DDICT_MAX = 128 };

typedef struct {
    const void *guest;
    ZSTD_DCtx *hdctx;
    uint64_t lru_tick;
    int tainted;
    int in_stream;
    int in_use;
    int pending_free;
    int is_static;
} dm_zstd_dctx_shadow_t;

typedef struct {
    const void *guest;
    ZSTD_DDict *hdd;
    int refcnt;
    int pending_free;
} dm_zstd_ddict_shadow_t;

static dm_zstd_dctx_shadow_t g_zstd_dyn[DM_ZSTD_DYN_MAX];
static dm_zstd_dctx_shadow_t g_zstd_static[DM_ZSTD_STATIC_MAX];
static dm_zstd_ddict_shadow_t g_zstd_ddicts[DM_ZSTD_DDICT_MAX];
static uint64_t g_zstd_lru_seq;
static int g_zstd_dyn_hw, g_zstd_static_hw, g_zstd_ddict_hw;
DM_LINE(_Atomic int, g_zstd_dctx_cnt, 0);
#define g_zstd_dctx_cnt (g_zstd_dctx_cnt_line_.g_zstd_dctx_cnt)
DM_LINE(_Atomic int, g_zstd_ddict_cnt, 0);
#define g_zstd_ddict_cnt (g_zstd_ddict_cnt_line_.g_zstd_ddict_cnt)

static void dm_zstd_dyn_attach(const void *gd) {
    if (!gd) return;
    ZSTD_DCtx *hd = ZSTD_createDCtx();
    if (!hd) return;
    ZSTD_DCtx *old_hd = NULL;
    ZSTD_DCtx *old_static_hd = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    // Clear any stale static entry with the same address
    for (int i = 0; i < g_zstd_static_hw; i++) {
        if (g_zstd_static[i].guest == gd) {
            atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
            if (g_zstd_static[i].in_use == 0) {
                old_static_hd = g_zstd_static[i].hdctx;
                memset(&g_zstd_static[i], 0, sizeof g_zstd_static[i]);
            } else {
                g_zstd_static[i].guest = NULL;
                g_zstd_static[i].pending_free = 1;
            }
            break;
        }
    }
    dm_zstd_dctx_shadow_t *slot = NULL;
    for (int i = 0; i < g_zstd_dyn_hw; i++) {
        if (g_zstd_dyn[i].guest == gd) {
            atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
            if (g_zstd_dyn[i].in_use == 0) {
                old_hd = g_zstd_dyn[i].hdctx;
                slot = &g_zstd_dyn[i];
            } else {
                g_zstd_dyn[i].guest = NULL;
                g_zstd_dyn[i].pending_free = 1;
            }
            break;
        }
    }
    if (!slot) {
        for (int i = 0; i < DM_ZSTD_DYN_MAX; i++) {
            if (!g_zstd_dyn[i].guest && g_zstd_dyn[i].in_use == 0 && !g_zstd_dyn[i].pending_free) {
                slot = &g_zstd_dyn[i];
                if (i + 1 > g_zstd_dyn_hw) g_zstd_dyn_hw = i + 1;
                break;
            }
        }
    }
    if (slot) {
        slot->guest = gd;
        slot->hdctx = hd;
        slot->lru_tick = 0;
        slot->tainted = 0;
        slot->in_stream = 0;
        slot->in_use = 0;
        slot->pending_free = 0;
        slot->is_static = 0;
        atomic_fetch_add_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
        hd = NULL;
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (old_static_hd) ZSTD_freeDCtx(old_static_hd);
    if (old_hd) ZSTD_freeDCtx(old_hd);
    if (hd) ZSTD_freeDCtx(hd);
}

static void dm_zstd_static_attach(const void *gd) {
    if (!gd) return;
    ZSTD_DCtx *to_free_dyn = NULL;
    ZSTD_DCtx *to_free_victim = NULL;
    ZSTD_DCtx *fresh = ZSTD_createDCtx();
    if (!fresh) return;

    pthread_mutex_lock(&g_zstd_shadow_mu);
    // Clear any stale dynamic entry at the same address
    for (int i = 0; i < g_zstd_dyn_hw; i++) {
        if (g_zstd_dyn[i].guest == gd) {
            atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
            if (g_zstd_dyn[i].in_use == 0) {
                to_free_dyn = g_zstd_dyn[i].hdctx;
                memset(&g_zstd_dyn[i], 0, sizeof g_zstd_dyn[i]);
            } else {
                g_zstd_dyn[i].guest = NULL;
                g_zstd_dyn[i].pending_free = 1;
            }
            break;
        }
    }
    // Check if this static workspace is already tracked
    dm_zstd_dctx_shadow_t *slot = NULL;
    int replaced_live = 0;
    for (int i = 0; i < g_zstd_static_hw; i++) {
        if (g_zstd_static[i].guest == gd) {
            replaced_live = 1;
            if (g_zstd_static[i].in_use == 0) {
                slot = &g_zstd_static[i];
                to_free_victim = slot->hdctx;
            } else {
                g_zstd_static[i].guest = NULL;
                g_zstd_static[i].pending_free = 1;
                atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
                replaced_live = 0;
            }
            break;
        }
    }
    // Otherwise find an empty slot or evict the least-recently-used idle slot (bounded 32-slot LRU ring)
    if (!slot) {
        dm_zstd_dctx_shadow_t *victim = NULL;
        for (int i = 0; i < DM_ZSTD_STATIC_MAX; i++) {
            if (!g_zstd_static[i].guest && g_zstd_static[i].in_use == 0 && !g_zstd_static[i].pending_free) {
                slot = &g_zstd_static[i];
                to_free_victim = slot->hdctx;
                if (i + 1 > g_zstd_static_hw) g_zstd_static_hw = i + 1;
                break;
            }
            if (g_zstd_static[i].in_use == 0 && !g_zstd_static[i].pending_free && g_zstd_static[i].in_stream == 0) {
                if (!victim || g_zstd_static[i].lru_tick < victim->lru_tick) victim = &g_zstd_static[i];
            }
        }
        if (!slot && victim) {
            slot = victim;
            to_free_victim = slot->hdctx;
            replaced_live = 1;
        }
    }
    if (slot) {
        slot->guest = gd;
        slot->hdctx = fresh;
        slot->lru_tick = ++g_zstd_lru_seq;
        slot->tainted = 0;
        slot->in_stream = 0;
        slot->in_use = 0;
        slot->pending_free = 0;
        slot->is_static = 1;
        if (!replaced_live) atomic_fetch_add_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
        fresh = NULL;
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (to_free_dyn) ZSTD_freeDCtx(to_free_dyn);
    if (to_free_victim) ZSTD_freeDCtx(to_free_victim);
    if (fresh) ZSTD_freeDCtx(fresh);
}

static dm_zstd_dctx_shadow_t *dm_zstd_dctx_acquire(const void *gd) {
    if (!gd || __builtin_expect(atomic_load_explicit(&g_zstd_dctx_cnt, memory_order_acquire) <= 0, 1)) return NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    dm_zstd_dctx_shadow_t *found = NULL;
    for (int i = 0; i < g_zstd_dyn_hw; i++) {
        if (g_zstd_dyn[i].guest == gd) {
            g_zstd_dyn[i].in_use++;
            found = &g_zstd_dyn[i];
            break;
        }
    }
    if (!found) {
        for (int i = 0; i < g_zstd_static_hw; i++) {
            if (g_zstd_static[i].guest == gd) {
                g_zstd_static[i].in_use++;
                g_zstd_static[i].lru_tick = ++g_zstd_lru_seq;
                found = &g_zstd_static[i];
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    return found;
}

static void dm_zstd_dctx_release_stream(dm_zstd_dctx_shadow_t *s, int in_stream) {
    if (!s) return;
    ZSTD_DCtx *dead = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    if (in_stream >= 0) s->in_stream = in_stream;
    if (s->in_use > 0) s->in_use--;
    if (s->pending_free && s->in_use == 0) {
        dead = s->hdctx;
        memset(s, 0, sizeof *s);
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (dead) ZSTD_freeDCtx(dead);
}

static void dm_zstd_dctx_release(dm_zstd_dctx_shadow_t *s) {
    dm_zstd_dctx_release_stream(s, -1);
}

static void dm_zstd_dctx_detach(const void *gd) {
    if (!gd || __builtin_expect(atomic_load_explicit(&g_zstd_dctx_cnt, memory_order_acquire) <= 0, 0)) return;
    ZSTD_DCtx *dead = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    for (int i = 0; i < g_zstd_dyn_hw; i++) {
        if (g_zstd_dyn[i].guest == gd) {
            atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
            if (g_zstd_dyn[i].in_use == 0) {
                dead = g_zstd_dyn[i].hdctx;
                memset(&g_zstd_dyn[i], 0, sizeof g_zstd_dyn[i]);
            } else {
                g_zstd_dyn[i].guest = NULL;
                g_zstd_dyn[i].pending_free = 1;
            }
            break;
        }
    }
    if (!dead) {
        for (int i = 0; i < g_zstd_static_hw; i++) {
            if (g_zstd_static[i].guest == gd) {
                atomic_fetch_sub_explicit(&g_zstd_dctx_cnt, 1, memory_order_release);
                if (g_zstd_static[i].in_use == 0) {
                    dead = g_zstd_static[i].hdctx;
                    memset(&g_zstd_static[i], 0, sizeof g_zstd_static[i]);
                } else {
                    g_zstd_static[i].guest = NULL;
                    g_zstd_static[i].pending_free = 1;
                }
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (dead) ZSTD_freeDCtx(dead);
}

static void dm_zstd_ddict_attach(const void *gdd, ZSTD_DDict *hdd) {
    if (!gdd || !hdd) {
        if (hdd) ZSTD_freeDDict(hdd);
        return;
    }
    ZSTD_DDict *old_hdd = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    dm_zstd_ddict_shadow_t *slot = NULL;
    int replaced_live = 0;
    for (int i = 0; i < g_zstd_ddict_hw; i++) {
        if (g_zstd_ddicts[i].guest == gdd) {
            if (g_zstd_ddicts[i].refcnt == 0) {
                old_hdd = g_zstd_ddicts[i].hdd;
                slot = &g_zstd_ddicts[i];
                replaced_live = 1;
            } else {
                g_zstd_ddicts[i].guest = NULL;
                g_zstd_ddicts[i].pending_free = 1;
                atomic_fetch_sub_explicit(&g_zstd_ddict_cnt, 1, memory_order_release);
            }
            break;
        }
    }
    if (!slot) {
        for (int i = 0; i < DM_ZSTD_DDICT_MAX; i++) {
            if (!g_zstd_ddicts[i].guest && g_zstd_ddicts[i].refcnt == 0 && !g_zstd_ddicts[i].pending_free) {
                slot = &g_zstd_ddicts[i];
                if (i + 1 > g_zstd_ddict_hw) g_zstd_ddict_hw = i + 1;
                break;
            }
        }
    }
    if (slot) {
        slot->guest = gdd;
        slot->hdd = hdd;
        slot->refcnt = 0;
        slot->pending_free = 0;
        if (!replaced_live) atomic_fetch_add_explicit(&g_zstd_ddict_cnt, 1, memory_order_release);
        hdd = NULL;
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (old_hdd) ZSTD_freeDDict(old_hdd);
    if (hdd) ZSTD_freeDDict(hdd);
}

static dm_zstd_ddict_shadow_t *dm_zstd_ddict_acquire(const void *gdd) {
    if (!gdd || __builtin_expect(atomic_load_explicit(&g_zstd_ddict_cnt, memory_order_acquire) <= 0, 1)) return NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    dm_zstd_ddict_shadow_t *found = NULL;
    for (int i = 0; i < g_zstd_ddict_hw; i++) {
        if (g_zstd_ddicts[i].guest == gdd) {
            g_zstd_ddicts[i].refcnt++;
            found = &g_zstd_ddicts[i];
            break;
        }
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    return found;
}

static void dm_zstd_ddict_release(dm_zstd_ddict_shadow_t *d) {
    if (!d) return;
    ZSTD_DDict *dead = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    if (d->refcnt > 0) d->refcnt--;
    if (d->pending_free && d->refcnt == 0) {
        dead = d->hdd;
        memset(d, 0, sizeof *d);
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (dead) ZSTD_freeDDict(dead);
}

static void dm_zstd_ddict_detach(const void *gdd) {
    if (!gdd || __builtin_expect(atomic_load_explicit(&g_zstd_ddict_cnt, memory_order_acquire) <= 0, 0)) return;
    ZSTD_DDict *dead = NULL;
    pthread_mutex_lock(&g_zstd_shadow_mu);
    for (int i = 0; i < g_zstd_ddict_hw; i++) {
        if (g_zstd_ddicts[i].guest == gdd) {
            atomic_fetch_sub_explicit(&g_zstd_ddict_cnt, 1, memory_order_release);
            if (g_zstd_ddicts[i].refcnt == 0) {
                dead = g_zstd_ddicts[i].hdd;
                memset(&g_zstd_ddicts[i], 0, sizeof g_zstd_ddicts[i]);
            } else {
                g_zstd_ddicts[i].guest = NULL;
                g_zstd_ddicts[i].pending_free = 1;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_zstd_shadow_mu);
    if (dead) ZSTD_freeDDict(dead);
}

// Stateless nn::util::DecompressZstd(void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz)
HLE_FORCE_BIG("_ZN2nn4util14DecompressZstdEPvmPKvmS1_m", "native host libzstd DecompressZstd on big host stack",
              unsigned, h_util_DecompressZstd, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    if (!dst || !src) return 0u;
    if (dstSz) dm_guest_write_prepare(dst, dstSz);
    dm_fs_zstd_qos_guard_t qg = dm_fs_zstd_qos_scope_enter(dstSz);
    ZSTD_DCtx *ctx = dm_zstd_dctx();
    size_t r;
    if (ctx) {
        (void)ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters);
        r = ZSTD_decompressDCtx(ctx, dst, dstSz, src, srcSz);
        dm_zstd_tls_dctx_release();
    } else {
        r = ZSTD_decompress(dst, dstSz, src, srcSz);
    }
    dm_fs_zstd_qos_scope_leave(qg);
    if (!ZSTD_isError(r) && r <= dstSz) {
        if (r > 0) hle_note_decomp_bytes((uint64_t)r);
        return 1u;
    }
    typedef unsigned (*orig_fn)(void *, size_t, const void *, size_t, void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("_ZN2nn4util14DecompressZstdEPvmPKvmS1_m");
    if (orig) return orig(dst, dstSz, src, srcSz, work, workSz);
    return 0u;
}

// Stateless ZSTD_decompress_usingDict
HLE_FORCE_BIG("ZSTD_decompress_usingDict", "native host libzstd ZSTD_decompress_usingDict on big host stack",
              size_t, h_zstd_decompress_usingDict, ZSTD_DCtx *dctx, void *dst, size_t dstCapacity,
              const void *src, size_t srcSize, const void *dict, size_t dictSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, void *, size_t, const void *, size_t, const void *, size_t);
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (dctx && (!s || !s->tainted)) {
        if (dst && dstCapacity) dm_guest_write_prepare(dst, dstCapacity);
        dm_fs_zstd_qos_guard_t qg = dm_fs_zstd_qos_scope_enter(dstCapacity);
        ZSTD_DCtx *hctx = s ? s->hdctx : dm_zstd_dctx();
        size_t r = (size_t)-ZSTD_error_memory_allocation;
        if (hctx) {
            if (!s) (void)ZSTD_DCtx_reset(hctx, ZSTD_reset_session_and_parameters);
            r = ZSTD_decompress_usingDict(hctx, dst, dstCapacity, src, srcSize, dict, dictSize);
            if (!s) dm_zstd_tls_dctx_release();
        }
        dm_fs_zstd_qos_scope_leave(qg);
        if (s) {
            dm_zstd_dctx_release_stream(s, 0);
        }
        if (!ZSTD_isError(r)) {
            if (r > 0) hle_note_decomp_bytes((uint64_t)r);
            return r;
        }
        orig_fn orig = (orig_fn)guest_sym("ZSTD_decompress_usingDict");
        return orig ? orig(dctx, dst, dstCapacity, src, srcSize, dict, dictSize) : r;
    }
    if (s) dm_zstd_dctx_release(s);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_decompress_usingDict");
    return orig ? orig(dctx, dst, dstCapacity, src, srcSize, dict, dictSize) : (size_t)-ZSTD_error_GENERIC;
}

// Shadow-mapped ZSTD_DCtx / ZSTD_DStream / ZSTD_DDict creators & destructors
HLE_FORCE_BIG("ZSTD_createDCtx", "shadow-mapped native host libzstd ZSTD_createDCtx on big host stack",
              ZSTD_DCtx *, h_zstd_createDCtx, void) {
    typedef ZSTD_DCtx *(*orig_fn)(void);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDCtx");
    ZSTD_DCtx *gd = orig ? orig() : NULL;
    if (gd) dm_zstd_dyn_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_createDStream", "shadow-mapped native host libzstd ZSTD_createDStream on big host stack",
              ZSTD_DStream *, h_zstd_createDStream, void) {
    typedef ZSTD_DStream *(*orig_fn)(void);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDStream");
    ZSTD_DStream *gd = orig ? orig() : NULL;
    if (gd) dm_zstd_dyn_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_createDCtx_advanced", "shadow-mapped native host libzstd ZSTD_createDCtx_advanced on big host stack",
              ZSTD_DCtx *, h_zstd_createDCtx_advanced, ZSTD_customMem customMem) {
    typedef ZSTD_DCtx *(*orig_fn)(ZSTD_customMem);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDCtx_advanced");
    ZSTD_DCtx *gd = orig ? orig(customMem) : NULL; // guest runs customMem; host shadow uses default allocator
    if (gd) dm_zstd_dyn_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_createDStream_advanced", "shadow-mapped native host libzstd ZSTD_createDStream_advanced on big host stack",
              ZSTD_DStream *, h_zstd_createDStream_advanced, ZSTD_customMem customMem) {
    typedef ZSTD_DStream *(*orig_fn)(ZSTD_customMem);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDStream_advanced");
    ZSTD_DStream *gd = orig ? orig(customMem) : NULL;
    if (gd) dm_zstd_dyn_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_initStaticDCtx", "shadow-mapped 32-slot LRU ZSTD_initStaticDCtx on big host stack",
              ZSTD_DCtx *, h_zstd_initStaticDCtx, void *workspace, size_t workspaceSize) {
    typedef ZSTD_DCtx *(*orig_fn)(void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_initStaticDCtx");
    ZSTD_DCtx *gd = orig ? orig(workspace, workspaceSize) : NULL;
    if (gd) dm_zstd_static_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_initStaticDStream", "shadow-mapped 32-slot LRU ZSTD_initStaticDStream on big host stack",
              ZSTD_DStream *, h_zstd_initStaticDStream, void *workspace, size_t workspaceSize) {
    typedef ZSTD_DStream *(*orig_fn)(void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_initStaticDStream");
    ZSTD_DStream *gd = orig ? orig(workspace, workspaceSize) : NULL;
    if (gd) dm_zstd_static_attach(gd);
    return gd;
}

HLE_FORCE_BIG("ZSTD_createDDict", "shadow-mapped native host libzstd ZSTD_createDDict on big host stack",
              ZSTD_DDict *, h_zstd_createDDict, const void *dictBuffer, size_t dictSize) {
    typedef ZSTD_DDict *(*orig_fn)(const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDDict");
    ZSTD_DDict *gdd = orig ? orig(dictBuffer, dictSize) : NULL;
    if (gdd) dm_zstd_ddict_attach(gdd, ZSTD_createDDict(dictBuffer, dictSize));
    return gdd;
}

HLE_FORCE_BIG("ZSTD_createDDict_byReference", "shadow-mapped native host libzstd ZSTD_createDDict_byReference on big host stack",
              ZSTD_DDict *, h_zstd_createDDict_byReference, const void *dictBuffer, size_t dictSize) {
    typedef ZSTD_DDict *(*orig_fn)(const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDDict_byReference");
    ZSTD_DDict *gdd = orig ? orig(dictBuffer, dictSize) : NULL;
    if (gdd) dm_zstd_ddict_attach(gdd, ZSTD_createDDict_byReference(dictBuffer, dictSize));
    return gdd;
}

HLE_FORCE_BIG("ZSTD_createDDict_advanced", "shadow-mapped native host libzstd ZSTD_createDDict_advanced on big host stack",
              ZSTD_DDict *, h_zstd_createDDict_advanced, const void *dict, size_t dictSize,
              ZSTD_dictLoadMethod_e dictLoadMethod, ZSTD_dictContentType_e dictContentType, ZSTD_customMem customMem) {
    typedef ZSTD_DDict *(*orig_fn)(const void *, size_t, ZSTD_dictLoadMethod_e, ZSTD_dictContentType_e, ZSTD_customMem);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_createDDict_advanced");
    ZSTD_DDict *gdd = orig ? orig(dict, dictSize, dictLoadMethod, dictContentType, customMem) : NULL;
    if (gdd) dm_zstd_ddict_attach(gdd, ZSTD_createDDict_advanced(dict, dictSize, dictLoadMethod, dictContentType, ZSTD_defaultCMem));
    return gdd;
}

HLE_FORCE_BIG("ZSTD_freeDCtx", "shadow-mapped native host libzstd ZSTD_freeDCtx on big host stack",
              size_t, h_zstd_freeDCtx, ZSTD_DCtx *dctx) {
    dm_zstd_dctx_detach(dctx);
    typedef size_t (*orig_fn)(ZSTD_DCtx *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_freeDCtx");
    return orig ? orig(dctx) : 0;
}

HLE_FORCE_BIG("ZSTD_freeDStream", "shadow-mapped native host libzstd ZSTD_freeDStream on big host stack",
              size_t, h_zstd_freeDStream, ZSTD_DStream *zds) {
    dm_zstd_dctx_detach(zds);
    typedef size_t (*orig_fn)(ZSTD_DStream *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_freeDStream");
    return orig ? orig(zds) : 0;
}

HLE_FORCE_BIG("ZSTD_freeDDict", "shadow-mapped native host libzstd ZSTD_freeDDict on big host stack",
              size_t, h_zstd_freeDDict, ZSTD_DDict *ddict) {
    dm_zstd_ddict_detach(ddict);
    typedef size_t (*orig_fn)(ZSTD_DDict *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_freeDDict");
    return orig ? orig(ddict) : 0;
}

// Shadow-mapped ZSTD_DCtx / ZSTD_DStream mutators (mirror onto both orig and host shadow)
HLE_FORCE_BIG("ZSTD_DCtx_reset", "shadow-mapped native host libzstd ZSTD_DCtx_reset on big host stack",
              size_t, h_zstd_DCtx_reset, ZSTD_DCtx *dctx, ZSTD_ResetDirective reset) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, ZSTD_ResetDirective);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_reset");
    size_t r = orig ? orig(dctx, reset) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        int next_stream = -1;
        size_t hr = ZSTD_DCtx_reset(s->hdctx, reset);
        if (ZSTD_isError(hr)) {
            s->tainted = 1;
        } else {
            if (reset == ZSTD_reset_session_only || reset == ZSTD_reset_session_and_parameters) next_stream = 0;
            if (reset == ZSTD_reset_session_and_parameters && (!orig || !ZSTD_isError(r))) s->tainted = 0;
        }
        dm_zstd_dctx_release_stream(s, next_stream);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_initDStream", "shadow-mapped native host libzstd ZSTD_initDStream on big host stack",
              size_t, h_zstd_initDStream, ZSTD_DStream *zds) {
    typedef size_t (*orig_fn)(ZSTD_DStream *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_initDStream");
    size_t r = orig ? orig(zds) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(zds);
    if (s) {
        int next_stream = -1;
        size_t hr = ZSTD_initDStream(s->hdctx);
        if (ZSTD_isError(hr)) s->tainted = 1;
        else next_stream = 0;
        dm_zstd_dctx_release_stream(s, next_stream);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_initDStream_usingDict", "shadow-mapped native host libzstd ZSTD_initDStream_usingDict on big host stack",
              size_t, h_zstd_initDStream_usingDict, ZSTD_DStream *zds, const void *dict, size_t dictSize) {
    typedef size_t (*orig_fn)(ZSTD_DStream *, const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_initDStream_usingDict");
    size_t r = orig ? orig(zds, dict, dictSize) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(zds);
    if (s) {
        int next_stream = -1;
        size_t hr = ZSTD_initDStream_usingDict(s->hdctx, dict, dictSize);
        if (ZSTD_isError(hr)) s->tainted = 1;
        else next_stream = 0;
        dm_zstd_dctx_release_stream(s, next_stream);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_initDStream_usingDDict", "shadow-mapped native host libzstd ZSTD_initDStream_usingDDict on big host stack",
              size_t, h_zstd_initDStream_usingDDict, ZSTD_DStream *zds, const ZSTD_DDict *ddict) {
    typedef size_t (*orig_fn)(ZSTD_DStream *, const ZSTD_DDict *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_initDStream_usingDDict");
    size_t r = orig ? orig(zds, ddict) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(zds);
    if (s) {
        int next_stream = -1;
        dm_zstd_ddict_shadow_t *ds = ddict ? dm_zstd_ddict_acquire(ddict) : NULL;
        size_t hr = (size_t)-ZSTD_error_GENERIC;
        if (!ddict || ds) {
            hr = ZSTD_initDStream_usingDDict(s->hdctx, ds ? ds->hdd : NULL);
            if (ZSTD_isError(hr)) s->tainted = 1;
            else next_stream = 0;
        } else {
            s->tainted = 1;
        }
        if (ds) dm_zstd_ddict_release(ds);
        dm_zstd_dctx_release_stream(s, next_stream);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_loadDictionary", "shadow-mapped native host libzstd ZSTD_DCtx_loadDictionary on big host stack",
              size_t, h_zstd_DCtx_loadDictionary, ZSTD_DCtx *dctx, const void *dict, size_t dictSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_loadDictionary");
    size_t r = orig ? orig(dctx, dict, dictSize) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_loadDictionary(s->hdctx, dict, dictSize);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_loadDictionary_byReference", "shadow-mapped native host libzstd ZSTD_DCtx_loadDictionary_byReference on big host stack",
              size_t, h_zstd_DCtx_loadDictionary_byReference, ZSTD_DCtx *dctx, const void *dict, size_t dictSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_loadDictionary_byReference");
    size_t r = orig ? orig(dctx, dict, dictSize) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_loadDictionary_byReference(s->hdctx, dict, dictSize);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_loadDictionary_advanced", "shadow-mapped native host libzstd ZSTD_DCtx_loadDictionary_advanced on big host stack",
              size_t, h_zstd_DCtx_loadDictionary_advanced, ZSTD_DCtx *dctx, const void *dict, size_t dictSize,
              ZSTD_dictLoadMethod_e dictLoadMethod, ZSTD_dictContentType_e dictContentType) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const void *, size_t, ZSTD_dictLoadMethod_e, ZSTD_dictContentType_e);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_loadDictionary_advanced");
    size_t r = orig ? orig(dctx, dict, dictSize, dictLoadMethod, dictContentType) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_loadDictionary_advanced(s->hdctx, dict, dictSize, dictLoadMethod, dictContentType);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_refDDict", "shadow-mapped native host libzstd ZSTD_DCtx_refDDict on big host stack",
              size_t, h_zstd_DCtx_refDDict, ZSTD_DCtx *dctx, const ZSTD_DDict *ddict) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const ZSTD_DDict *);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_refDDict");
    size_t r = orig ? orig(dctx, ddict) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        dm_zstd_ddict_shadow_t *ds = ddict ? dm_zstd_ddict_acquire(ddict) : NULL;
        size_t hr = (size_t)-ZSTD_error_GENERIC;
        if (!ddict || ds) {
            hr = ZSTD_DCtx_refDDict(s->hdctx, ds ? ds->hdd : NULL);
            if (ZSTD_isError(hr)) s->tainted = 1;
        } else {
            s->tainted = 1;
        }
        if (ds) dm_zstd_ddict_release(ds);
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_refPrefix", "shadow-mapped native host libzstd ZSTD_DCtx_refPrefix on big host stack",
              size_t, h_zstd_DCtx_refPrefix, ZSTD_DCtx *dctx, const void *prefix, size_t prefixSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const void *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_refPrefix");
    size_t r = orig ? orig(dctx, prefix, prefixSize) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_refPrefix(s->hdctx, prefix, prefixSize);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_refPrefix_advanced", "shadow-mapped native host libzstd ZSTD_DCtx_refPrefix_advanced on big host stack",
              size_t, h_zstd_DCtx_refPrefix_advanced, ZSTD_DCtx *dctx, const void *prefix, size_t prefixSize,
              ZSTD_dictContentType_e dictContentType) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, const void *, size_t, ZSTD_dictContentType_e);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_refPrefix_advanced");
    size_t r = orig ? orig(dctx, prefix, prefixSize, dictContentType) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_refPrefix_advanced(s->hdctx, prefix, prefixSize, dictContentType);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_setParameter", "shadow-mapped native host libzstd ZSTD_DCtx_setParameter on big host stack",
              size_t, h_zstd_DCtx_setParameter, ZSTD_DCtx *dctx, ZSTD_dParameter param, int value) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, ZSTD_dParameter, int);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_setParameter");
    size_t r = orig ? orig(dctx, param, value) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_setParameter(s->hdctx, param, value);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_setFormat", "shadow-mapped native host libzstd ZSTD_DCtx_setFormat on big host stack",
              size_t, h_zstd_DCtx_setFormat, ZSTD_DCtx *dctx, ZSTD_format_e format) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, ZSTD_format_e);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_setFormat");
    size_t r = orig ? orig(dctx, format) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_setFormat(s->hdctx, format);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

HLE_FORCE_BIG("ZSTD_DCtx_setMaxWindowSize", "shadow-mapped native host libzstd ZSTD_DCtx_setMaxWindowSize on big host stack",
              size_t, h_zstd_DCtx_setMaxWindowSize, ZSTD_DCtx *dctx, size_t maxWindowSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, size_t);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_DCtx_setMaxWindowSize");
    size_t r = orig ? orig(dctx, maxWindowSize) : 0;
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s) {
        size_t hr = ZSTD_DCtx_setMaxWindowSize(s->hdctx, maxWindowSize);
        if (ZSTD_isError(hr)) s->tainted = 1;
        dm_zstd_dctx_release(s);
        if (!orig) return hr;
    }
    return r;
}

// Shadow-mapped ZSTD_decompressDCtx / ZSTD_decompress_usingDDict / ZSTD_decompressStream / ZSTD_decompressStream_simpleArgs
HLE_FORCE_BIG("ZSTD_decompressDCtx", "shadow-mapped native host libzstd ZSTD_decompressDCtx on big host stack",
              size_t, h_zstd_decompressDCtx, ZSTD_DCtx *dctx, void *dst, size_t dstCapacity,
              const void *src, size_t srcSize) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, void *, size_t, const void *, size_t);
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s && !s->tainted) {
        if (dst && dstCapacity) dm_guest_write_prepare(dst, dstCapacity);
        dm_fs_zstd_qos_guard_t qg = dm_fs_zstd_qos_scope_enter(dstCapacity);
        size_t r = ZSTD_decompressDCtx(s->hdctx, dst, dstCapacity, src, srcSize);
        dm_fs_zstd_qos_scope_leave(qg);
        dm_zstd_dctx_release_stream(s, 0);
        if (!ZSTD_isError(r)) {
            if (r > 0) hle_note_decomp_bytes((uint64_t)r);
            return r;
        }
        orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressDCtx");
        return orig ? orig(dctx, dst, dstCapacity, src, srcSize) : r;
    }
    if (s) dm_zstd_dctx_release(s);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressDCtx");
    return orig ? orig(dctx, dst, dstCapacity, src, srcSize) : (size_t)-ZSTD_error_GENERIC;
}

HLE_FORCE_BIG("ZSTD_decompress_usingDDict", "shadow-mapped native host libzstd ZSTD_decompress_usingDDict on big host stack",
              size_t, h_zstd_decompress_usingDDict, ZSTD_DCtx *dctx, void *dst, size_t dstCapacity,
              const void *src, size_t srcSize, const ZSTD_DDict *ddict) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, void *, size_t, const void *, size_t, const ZSTD_DDict *);
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    dm_zstd_ddict_shadow_t *ds = ddict ? dm_zstd_ddict_acquire(ddict) : NULL;
    if (s && !s->tainted && (!ddict || ds)) {
        if (dst && dstCapacity) dm_guest_write_prepare(dst, dstCapacity);
        dm_fs_zstd_qos_guard_t qg = dm_fs_zstd_qos_scope_enter(dstCapacity);
        size_t r = ZSTD_decompress_usingDDict(s->hdctx, dst, dstCapacity, src, srcSize, ds ? ds->hdd : NULL);
        dm_fs_zstd_qos_scope_leave(qg);
        if (ds) dm_zstd_ddict_release(ds);
        dm_zstd_dctx_release_stream(s, 0);
        if (!ZSTD_isError(r)) {
            if (r > 0) hle_note_decomp_bytes((uint64_t)r);
            return r;
        }
        orig_fn orig = (orig_fn)guest_sym("ZSTD_decompress_usingDDict");
        return orig ? orig(dctx, dst, dstCapacity, src, srcSize, ddict) : r;
    }
    if (ds) dm_zstd_ddict_release(ds);
    if (s) dm_zstd_dctx_release(s);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_decompress_usingDDict");
    return orig ? orig(dctx, dst, dstCapacity, src, srcSize, ddict) : (size_t)-ZSTD_error_GENERIC;
}

HLE_FORCE_BIG("ZSTD_decompressStream", "shadow-mapped native host libzstd ZSTD_decompressStream on big host stack",
              size_t, h_zstd_decompressStream, ZSTD_DStream *zds, ZSTD_outBuffer *output, ZSTD_inBuffer *input) {
    typedef size_t (*orig_fn)(ZSTD_DStream *, ZSTD_outBuffer *, ZSTD_inBuffer *);
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(zds);
    if (s && !s->tainted && output && input) {
        size_t out_pos0 = output->pos;
        size_t in_pos0 = input->pos;
        if (output->dst && output->pos < output->size) {
            dm_guest_write_prepare((uint8_t *)output->dst + output->pos, output->size - output->pos);
        }
        size_t r = ZSTD_decompressStream(s->hdctx, output, input);
        if (!ZSTD_isError(r)) {
            size_t produced = output->pos >= out_pos0 ? (output->pos - out_pos0) : 0;
            if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
            dm_zstd_dctx_release_stream(s, (r > 0) ? 1 : 0);
            return r;
        }
        orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressStream");
        if (orig) {
            output->pos = out_pos0;
            input->pos = in_pos0;
            s->tainted = 1;
            dm_zstd_dctx_release_stream(s, 0);
            return orig(zds, output, input);
        }
        dm_zstd_dctx_release_stream(s, 0);
        return r;
    }
    if (s) dm_zstd_dctx_release(s);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressStream");
    return orig ? orig(zds, output, input) : (size_t)-ZSTD_error_GENERIC;
}

HLE_FORCE_BIG("ZSTD_decompressStream_simpleArgs", "shadow-mapped native host libzstd ZSTD_decompressStream_simpleArgs on big host stack",
              size_t, h_zstd_decompressStream_simpleArgs, ZSTD_DCtx *dctx,
              void *dst, size_t dstCapacity, size_t *dstPos,
              const void *src, size_t srcSize, size_t *srcPos) {
    typedef size_t (*orig_fn)(ZSTD_DCtx *, void *, size_t, size_t *, const void *, size_t, size_t *);
    dm_zstd_dctx_shadow_t *s = dm_zstd_dctx_acquire(dctx);
    if (s && !s->tainted && dstPos && srcPos) {
        size_t out_pos0 = *dstPos;
        size_t in_pos0 = *srcPos;
        ZSTD_outBuffer out = { dst, dstCapacity, out_pos0 };
        ZSTD_inBuffer in = { src, srcSize, in_pos0 };
        if (out.dst && out.pos < out.size) {
            dm_guest_write_prepare((uint8_t *)out.dst + out.pos, out.size - out.pos);
        }
        size_t r = ZSTD_decompressStream(s->hdctx, &out, &in);
        if (!ZSTD_isError(r)) {
            *dstPos = out.pos;
            *srcPos = in.pos;
            size_t produced = out.pos >= out_pos0 ? (out.pos - out_pos0) : 0;
            if (produced > 0) hle_note_decomp_bytes((uint64_t)produced);
            dm_zstd_dctx_release_stream(s, (r > 0) ? 1 : 0);
            return r;
        }
        orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressStream_simpleArgs");
        if (orig) {
            *dstPos = out_pos0;
            *srcPos = in_pos0;
            s->tainted = 1;
            dm_zstd_dctx_release_stream(s, 0);
            return orig(dctx, dst, dstCapacity, dstPos, src, srcSize, srcPos);
        }
        dm_zstd_dctx_release_stream(s, 0);
        return r;
    }
    if (s) dm_zstd_dctx_release(s);
    orig_fn orig = (orig_fn)guest_sym("ZSTD_decompressStream_simpleArgs");
    return orig ? orig(dctx, dst, dstCapacity, dstPos, src, srcSize, srcPos) : (size_t)-ZSTD_error_GENERIC;
}
#endif
