// Import resolution (implemented ones go to the host, the rest go to named stubs) and host gate dispatch.
#include "hle.h"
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

// Weak fallbacks so standalone host tests that link hle.c without dm_copy.c, crash.c, or hle_bigstack.c still link cleanly.
#ifndef DM_COPY_BIG_WEAK_DEFINED
#define DM_COPY_BIG_WEAK_DEFINED 1
__attribute__((weak)) void dm_copy_big(void *dst, const void *src, size_t n, int site) { (void)site; memcpy(dst, src, n); }
#endif
__attribute__((weak)) void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; }
#if defined(__aarch64__) && defined(__APPLE__)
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
typedef int (*dm_zlib_inflateInit2_fn)(z_streamp, int, const char *, int);
typedef int (*dm_zlib_inflate_fn)(z_streamp, int);
typedef int (*dm_zlib_inflateEnd_fn)(z_streamp);
typedef int (*dm_zlib_uncompress_fn)(Bytef *, uLongf *, const Bytef *, uLong);
typedef int (*dm_zlib_uncompress2_fn)(Bytef *, uLongf *, const Bytef *, uLong *);
static struct {
    dm_zlib_inflateInit2_fn inflateInit2_;
    dm_zlib_inflate_fn inflate;
    dm_zlib_inflateEnd_fn inflateEnd;
    dm_zlib_uncompress_fn uncompress;
    dm_zlib_uncompress2_fn uncompress2;
    int ready;
} g_dm_zlib;
static pthread_once_t g_dm_zlib_once = PTHREAD_ONCE_INIT;

static void dm_zlib_load(void) {
    void *h = dlopen("/usr/lib/libz.1.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!h) return;
    g_dm_zlib.inflateInit2_ = (dm_zlib_inflateInit2_fn)dlsym(h, "inflateInit2_");
    g_dm_zlib.inflate = (dm_zlib_inflate_fn)dlsym(h, "inflate");
    g_dm_zlib.inflateEnd = (dm_zlib_inflateEnd_fn)dlsym(h, "inflateEnd");
    g_dm_zlib.uncompress = (dm_zlib_uncompress_fn)dlsym(h, "uncompress");
    g_dm_zlib.uncompress2 = (dm_zlib_uncompress2_fn)dlsym(h, "uncompress2");
    g_dm_zlib.ready = g_dm_zlib.inflateInit2_ && g_dm_zlib.inflate && g_dm_zlib.inflateEnd &&
                      g_dm_zlib.uncompress && g_dm_zlib.uncompress2;
}

static unsigned dm_zlib_decompress_oneshot(void *dst, size_t dstSz, const void *src, size_t srcSz, int wbits) {
    if ((!dst && dstSz) || (!src && srcSz)) return 0;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return 0;
    if (dst && dstSz) dm_guest_write_prepare(dst, dstSz);
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (g_dm_zlib.inflateInit2_(&zs, wbits, ZLIB_VERSION, (int)sizeof zs) != Z_OK) return 0;
    const uint8_t *in_p = (const uint8_t *)src;
    uint8_t *out_p = (uint8_t *)dst;
    size_t in_rem = srcSz, out_rem = dstSz;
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
        if (rc == Z_STREAM_END) break;
        if (rc == Z_BUF_ERROR && (in_rem > 0 || out_rem > 0)) continue;
        if (rc != Z_OK) break;
    }
    unsigned ok = (rc == Z_STREAM_END && (size_t)zs.total_out <= dstSz) ? 1u : 0u;
    g_dm_zlib.inflateEnd(&zs);
    return ok;
}

HLE_FORCE_BIG("_ZN2nn4util14DecompressZlibEPvmPKvmS1_m", "native host libz DecompressZlib (windowBits=15) on big host stack",
              unsigned, h_util_DecompressZlib, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    (void)work; (void)workSz;
    return dm_zlib_decompress_oneshot(dst, dstSz, src, srcSz, 15);
}

HLE_FORCE_BIG("_ZN2nn4util14DecompressGzipEPvmPKvmS1_m", "native host libz DecompressGzip (windowBits=31) on big host stack",
              unsigned, h_util_DecompressGzip, void *dst, size_t dstSz, const void *src, size_t srcSz, void *work, size_t workSz) {
    (void)work; (void)workSz;
    return dm_zlib_decompress_oneshot(dst, dstSz, src, srcSz, 31);
}

HLE_FORCE_BIG("uncompress", "native host libz uncompress on big host stack",
              int, h_zlib_uncompress, Bytef *dest, uLongf *destLen, const Bytef *source, uLong sourceLen) {
    if (!destLen) return Z_STREAM_ERROR;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return Z_MEM_ERROR;
    if (dest && *destLen) dm_guest_write_prepare(dest, (size_t)*destLen);
    return g_dm_zlib.uncompress(dest, destLen, source, sourceLen);
}

HLE_FORCE_BIG("uncompress2", "native host libz uncompress2 on big host stack",
              int, h_zlib_uncompress2, Bytef *dest, uLongf *destLen, const Bytef *source, uLong *sourceLen) {
    if (!destLen || !sourceLen) return Z_STREAM_ERROR;
    pthread_once(&g_dm_zlib_once, dm_zlib_load);
    if (!g_dm_zlib.ready) return Z_MEM_ERROR;
    if (dest && *destLen) dm_guest_write_prepare(dest, (size_t)*destLen);
    return g_dm_zlib.uncompress2(dest, destLen, source, sourceLen);
}

// Bounds-checked NEON 16 B wild-copy + overlapping match-copy LZ4 block decoder.
static int dm_lz4_decode_block(const char *src, char *dst, int compressedSize, int targetOutputSize, int dstCapacity, int partial) {
    if (compressedSize <= 0 || dstCapacity < 0 || !src || (!dst && dstCapacity > 0)) return -1;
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
            return (int)(op - obase);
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
        if (ip == iend) return (int)(op - obase);
        if ((size_t)(iend - ip) < 2u) return -1;
        size_t off = (size_t)ip[0] | ((size_t)ip[1] << 8);
        ip += 2u;
        if (off == 0 || off > (size_t)(op - obase)) return -1;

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

        const uint8_t *match = op - off;
        if (off == 1u) {
            memset(op, match[0], copy_len);
            op += copy_len;
        } else if (off >= 16u) {
#if defined(__aarch64__)
            if ((size_t)(otarget - op) - copy_len >= 16u) {
                uint8_t *d = op;
                const uint8_t *s = match;
                uint8_t *const dend = op + copy_len;
                do {
                    vst1q_u8(d, vld1q_u8(s));
                    d += 16u;
                    s += 16u;
                } while (d < dend);
                op = dend;
            } else
#endif
            if (copy_len <= off) {
                memcpy(op, match, copy_len);
                op += copy_len;
            } else {
#if defined(__aarch64__)
                size_t rem = copy_len;
                while (rem >= 16u) {
                    vst1q_u8(op, vld1q_u8(match));
                    op += 16u;
                    match += 16u;
                    rem -= 16u;
                }
                while (rem--) *op++ = *match++;
#else
                for (size_t k = 0; k < copy_len; k++) op[k] = match[k];
                op += copy_len;
#endif
            }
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
        if (stop_after) return (int)(op - obase);
    }
}

HLE_FORCE_BIG("LZ4_decompress_safe", "native bounds-checked NEON LZ4 block decoder on big host stack",
              int, h_lz4_decompress_safe, const char *src, char *dst, int compressedSize, int dstCapacity) {
    return dm_lz4_decode_block(src, dst, compressedSize, dstCapacity, dstCapacity, 0);
}

HLE_FORCE_BIG("LZ4_decompress_safe_partial", "native bounds-checked NEON LZ4 partial block decoder on big host stack",
              int, h_lz4_decompress_safe_partial, const char *src, char *dst, int compressedSize, int targetOutputSize, int dstCapacity) {
    return dm_lz4_decode_block(src, dst, compressedSize, targetOutputSize, dstCapacity, 1);
}
