// Wave 45 Track W45-4 native ARM64 Darwin verification & benchmark suite:
//   1. Zero-NEON pure-GPR fast-gate leaf SVCs (0x0C, 0x10, 0x1E, 0x25, 0x27, 0x29):
//      - Poisoned q0..q31 (512 B), x2..x28, all 16 NZCV flag combinations, FPCR, FPSR, and 256 B guest red-zone
//      - Exact return registers, nsvc_any / nsvc / last_svc / last_lr parity, zero slow-path entries on fast path
//      - Slow-path fallback verification for pause_req, qos_pending, DM_YIELD_PARK (g_pk_reg > 0), g_flag.dbg = 1,
//        g_flag.thr = 1, dynamic GetInfo (I_UsedMem / I_RandomEntropy / invalid enum preserving x1),
//        frozen clock on 0x1E, and non-self handles on 0x0C / 0x25
//      - Concurrent worker pthread fast-gate lifecycle (TSan-clean)
//   2. Chunked 64 MiB + ARM64 NEON guest_file_dirty():
//      - Bit-exact count_mincore_modified() NEON vs scalar across edge lengths (0..20000, spanning >255*64 flush)
//      - Exact parity between want_vec=0 (stack svec, no memset) and want_vec=1 across clean, dirty, multi-slice,
//        and hole-punched guest-file mappings
//   3. Lock-free per-thread RomFS path memo + O(hw) save-txn FD scan (g_ftxn_hw):
//      - Positive hits, ENOENT/ENOTDIR negative memo + errno preservation, >112 B long paths, overlay bypass
//      - 4-thread concurrent RomFS GetEntryType + OpenFile stress under TSan
//      - Save transaction g_ftxn_hw high-water tracking and open-writer detection across OpenFile/CloseFile/Commit
//   4. Apple Silicon microbenchmarks (--bench): leaf SVCs vs classic gate, guest_file_dirty chunk latency & NEON
//      throughput, RomFS img_path memo ns/lookup, and commit_mount_locked O(hw) vs 65536 scan ns.

#define DM_TEST_MEM_HELD 1
#define DM_TEST_THREAD_ENTER 1

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W45_TSAN 1
#endif
#endif
#ifndef W45_TSAN
#if defined(__SANITIZE_THREAD__)
#define W45_TSAN 1
#else
#define W45_TSAN 0
#endif
#endif

#include "../hle.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// Host globals & stubs for linking with entry.S + hle.c + hle_os.c + thread.c + hle_bigstack.c + save_sync.c
struct dm_flags g_flag;
uint64_t g_t0_ns;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
static module_t g_test_mods[2];
module_t *g_mod = g_test_mods;
int g_nmod;

static _Atomic int g_test_ounce;
int dm_sdk_ounce(void) { return atomic_load_explicit(&g_test_ounce, memory_order_relaxed); }
int dm_sdk_modules(module_t **out, int max) { (void)out; (void)max; return 0; }
void *module_sym(module_t *m, const char *name) { (void)m; (void)name; return NULL; }
void *guest_sym(const char *name) { (void)name; return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void crash_watch_frame(void) {}
void crash_thread_init(void) {}
void dm_backtrace(uint64_t fp) { (void)fp; }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void dm_guest_write_prepare(void *addr, size_t size) { (void)addr; (void)size; }
void front_save_event(int ok) { (void)ok; }
int dm_game_imports(const char *prefix) { (void)prefix; return 0; }
int dm_mii_standin(const char *dir) { (void)dir; return 0; }

// Track every slow-path SVC entry into svc_dispatch() so we can prove 0 slow-path hits on fast-gate leaf SVCs!
static _Atomic uint64_t g_slow_svc_hits;
static _Atomic int g_slow_svc_last;
void hlecount_svc(int num) {
    atomic_store_explicit(&g_slow_svc_last, num, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_slow_svc_hits, 1, memory_order_relaxed);
}

// Include hle_thread.c first (provides thr_self, park_reg, svc_thread, thr_limit_used, dm_thread_service_request).
void svc_mem_held(uint64_t *heap, uint64_t *alias, uint64_t *pool);
#include "../hle_thread.c"
#undef G

// Suppress the detached guest_file_thread daemon during hle_svc.c init so tests control guest_file_dirty deterministically.
static int w45_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                              void *(*entry)(void *), void *arg);
#define pthread_create w45_pthread_create
#include "../hle_svc.c"
#undef pthread_create

static _Atomic int g_gf_noop_done;
static void *w45_noop_gf_thread(void *arg) {
    (void)arg;
    atomic_store_explicit(&g_gf_noop_done, 1, memory_order_release);
    return NULL;
}
static int w45_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                              void *(*entry)(void *), void *arg) {
    if (entry == guest_file_thread)
        return pthread_create(thread, attr, w45_noop_gf_thread, NULL);
    return pthread_create(thread, attr, entry, arg);
}

// Include hle_fs.c last (it #undefs HLE_FORCE -> HLE_FORCE_BIG).
// Isolate mount_t / mount (vs <sys/mount.h> from hle_svc.c) and g_lock (vs hle_thread.c's inline helper).
#define mount_t fs_mount_t
#define mount fs_mount
#define g_lock fs_g_lock
#include "../hle_fs.c"
#undef g_lock
#undef mount
#undef mount_t

// External symbols from entry.S / thread.c / hle.c / hle_os.c
extern const uint8_t dm_gate_stubs[];
extern const uint8_t dm_fast_gate_stubs[];
extern const uint8_t dm_fast_cntfrq[];
extern const uint8_t dm_fast_cntpct[];
extern uint64_t dm_gate_top[1024];
void gate_register(uint64_t ret_abs, const char *kind, int arg, uint64_t orig);

typedef struct {
    uint64_t tbc_hi;
    uint64_t tbc_lo;
    uint64_t tbc_lim;
    uint64_t lag;
    _Atomic uint32_t slow_flag;
    uint32_t is_ounce;
    uint32_t init_done;
    uint32_t pad0;
    int64_t  cntvct_off;
    uint64_t mat_min;
    uint64_t pad1[8];
} dm_clock_fast_view_t;
_Static_assert(sizeof(dm_clock_fast_view_t) == 128 &&
               offsetof(dm_clock_fast_view_t, slow_flag) == 32 &&
               offsetof(dm_clock_fast_view_t, cntvct_off) == 48 &&
               offsetof(dm_clock_fast_view_t, mat_min) == 56,
               "dm_clock_fast_view_t must match hle_os.c dm_clock_fast_t");
extern dm_clock_fast_view_t dm_clock_fast;

static _Atomic int g_checks;
static _Atomic int g_fails;
#define CHECK(cond, ...) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    int ok_ = (cond); \
    if (!ok_) { \
        atomic_fetch_add_explicit(&g_fails, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fprintf(stderr, "\n"); \
    } \
} while (0)

#if defined(__aarch64__)

typedef struct {
    uint64_t x[29];         // +0..+224
    uint64_t nzcv;          // +232
    uint64_t fpcr;          // +240
    uint64_t fpsr;          // +248
    __uint128_t q[32];      // +256..+767
    uint64_t redzone[32];   // +768..+1023
    uint64_t call_ret_addr; // +1024
} svc_torture_t;

_Static_assert(offsetof(svc_torture_t, nzcv) == 232 && offsetof(svc_torture_t, fpcr) == 240 &&
               offsetof(svc_torture_t, fpsr) == 248 && offsetof(svc_torture_t, q) == 256 &&
               offsetof(svc_torture_t, redzone) == 768 && offsetof(svc_torture_t, call_ret_addr) == 1024,
               "svc_torture_t offsets must match inline asm harness");

extern void w45_run_fast_gate(svc_torture_t *io, const void *fast_stub, uint64_t packed);
extern const uint8_t w45_fast_gate_ret_pc[];
extern uint64_t w45_bench_fast_svc(const void *fast_stub, uint64_t packed, uint64_t x0_in, uint64_t x1_in, uint64_t n);
extern uint64_t w45_bench_classic_svc(const void *classic_stub, uint64_t x0_in, uint64_t x1_in, uint64_t n);
extern const uint8_t w45_classic_svc_ret_pc[];

__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _w45_run_fast_gate\n"
    ".globl _w45_fast_gate_ret_pc\n"
    "_w45_run_fast_gate:\n"
    "    sub sp, sp, #192\n"
    "    stp x19, x20, [sp, #32]\n"
    "    stp x21, x22, [sp, #48]\n"
    "    stp x23, x24, [sp, #64]\n"
    "    stp x25, x26, [sp, #80]\n"
    "    stp x27, x28, [sp, #96]\n"
    "    stp x29, x30, [sp, #112]\n"
    "    stp d8, d9, [sp, #128]\n"
    "    stp d10, d11, [sp, #144]\n"
    "    stp d12, d13, [sp, #160]\n"
    "    stp d14, d15, [sp, #176]\n"
    "    stp x0, x1, [sp, #0]\n"
    "    str x2, [sp, #16]\n"
    "    add x9, x0, #768\n"
    "    sub x10, sp, #288\n"
    "    mov x11, #32\n"
    "1:  ldr x12, [x9], #8\n"
    "    str x12, [x10], #8\n"
    "    subs x11, x11, #1\n"
    "    b.ne 1b\n"
    "    ldp q0, q1, [x0, #256]\n"
    "    ldp q2, q3, [x0, #288]\n"
    "    ldp q4, q5, [x0, #320]\n"
    "    ldp q6, q7, [x0, #352]\n"
    "    ldp q8, q9, [x0, #384]\n"
    "    ldp q10, q11, [x0, #416]\n"
    "    ldp q12, q13, [x0, #448]\n"
    "    ldp q14, q15, [x0, #480]\n"
    "    ldp q16, q17, [x0, #512]\n"
    "    ldp q18, q19, [x0, #544]\n"
    "    ldp q20, q21, [x0, #576]\n"
    "    ldp q22, q23, [x0, #608]\n"
    "    ldp q24, q25, [x0, #640]\n"
    "    ldp q26, q27, [x0, #672]\n"
    "    ldp q28, q29, [x0, #704]\n"
    "    ldp q30, q31, [x0, #736]\n"
    "    ldr x9, [x0, #240]\n"
    "    msr fpcr, x9\n"
    "    ldr x9, [x0, #248]\n"
    "    msr fpsr, x9\n"
    "    ldr x9, [x0, #232]\n"
    "    msr nzcv, x9\n"
    "    ldp x2, x3, [x0, #16]\n"
    "    ldp x4, x5, [x0, #32]\n"
    "    ldp x6, x7, [x0, #48]\n"
    "    ldp x8, x9, [x0, #64]\n"
    "    ldp x10, x11, [x0, #80]\n"
    "    ldp x12, x13, [x0, #96]\n"
    "    ldp x14, x15, [x0, #112]\n"
    "    ldp x16, x17, [x0, #128]\n"
    "    ldr x19, [x0, #152]\n"
    "    ldp x20, x21, [x0, #160]\n"
    "    ldp x22, x23, [x0, #176]\n"
    "    ldp x24, x25, [x0, #192]\n"
    "    ldp x26, x27, [x0, #208]\n"
    "    ldr x28, [x0, #224]\n"
    "    ldp x0, x1, [x0, #0]\n"
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    ldr x30, [sp, #40]\n"
    "    ldr x16, [sp, #48]\n"
    "    blr x30\n"
    "_w45_fast_gate_ret_pc:\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    stp x0, x1, [sp, #-16]!\n"
    "    ldr x0, [sp, #16]\n"
    "    stp x2, x3, [x0, #16]\n"
    "    stp x4, x5, [x0, #32]\n"
    "    stp x6, x7, [x0, #48]\n"
    "    stp x8, x9, [x0, #64]\n"
    "    stp x10, x11, [x0, #80]\n"
    "    stp x12, x13, [x0, #96]\n"
    "    stp x14, x15, [x0, #112]\n"
    "    stp x16, x17, [x0, #128]\n"
    "    str x19, [x0, #152]\n"
    "    stp x20, x21, [x0, #160]\n"
    "    stp x22, x23, [x0, #176]\n"
    "    stp x24, x25, [x0, #192]\n"
    "    stp x26, x27, [x0, #208]\n"
    "    str x28, [x0, #224]\n"
    "    ldp x2, x3, [sp], #16\n"
    "    stp x2, x3, [x0, #0]\n"
    "    mrs x9, nzcv\n"
    "    str x9, [x0, #232]\n"
    "    mrs x9, fpcr\n"
    "    str x9, [x0, #240]\n"
    "    mrs x9, fpsr\n"
    "    str x9, [x0, #248]\n"
    "    stp q0, q1, [x0, #256]\n"
    "    stp q2, q3, [x0, #288]\n"
    "    stp q4, q5, [x0, #320]\n"
    "    stp q6, q7, [x0, #352]\n"
    "    stp q8, q9, [x0, #384]\n"
    "    stp q10, q11, [x0, #416]\n"
    "    stp q12, q13, [x0, #448]\n"
    "    stp q14, q15, [x0, #480]\n"
    "    stp q16, q17, [x0, #512]\n"
    "    stp q18, q19, [x0, #544]\n"
    "    stp q20, q21, [x0, #576]\n"
    "    stp q22, q23, [x0, #608]\n"
    "    stp q24, q25, [x0, #640]\n"
    "    stp q26, q27, [x0, #672]\n"
    "    stp q28, q29, [x0, #704]\n"
    "    stp q30, q31, [x0, #736]\n"
    "    adrp x9, _w45_fast_gate_ret_pc@PAGE\n"
    "    add x9, x9, _w45_fast_gate_ret_pc@PAGEOFF\n"
    "    str x9, [x0, #1024]\n"
    "    add x9, x0, #768\n"
    "    sub x10, sp, #288\n"
    "    mov x11, #32\n"
    "2:  ldr x12, [x10], #8\n"
    "    str x12, [x9], #8\n"
    "    subs x11, x11, #1\n"
    "    b.ne 2b\n"
    "    ldp d8, d9, [sp, #128]\n"
    "    ldp d10, d11, [sp, #144]\n"
    "    ldp d12, d13, [sp, #160]\n"
    "    ldp d14, d15, [sp, #176]\n"
    "    ldp x19, x20, [sp, #32]\n"
    "    ldp x21, x22, [sp, #48]\n"
    "    ldp x23, x24, [sp, #64]\n"
    "    ldp x25, x26, [sp, #80]\n"
    "    ldp x27, x28, [sp, #96]\n"
    "    ldp x29, x30, [sp, #112]\n"
    "    add sp, sp, #192\n"
    "    ret\n"

    ".p2align 2\n"
    ".globl _w45_bench_fast_svc\n"
    "_w45_bench_fast_svc:\n"
    "    stp x19, x20, [sp, #-64]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x23, x24, [sp, #32]\n"
    "    stp x29, x30, [sp, #48]\n"
    "    mov x19, x0\n"                   // fast_stub
    "    mov x20, x1\n"                   // packed
    "    mov x21, x2\n"                   // x0_in
    "    mov x22, x3\n"                   // x1_in
    "    mov x23, x4\n"                   // n
    "    mov x24, #0\n"                   // acc
    "1:  mov x0, x21\n"
    "    mov x1, x22\n"
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    mov x16, x20\n"
    "    blr x19\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    eor x24, x24, x0\n"
    "    eor x24, x24, x1\n"
    "    subs x23, x23, #1\n"
    "    b.ne 1b\n"
    "    mov x0, x24\n"
    "    ldp x29, x30, [sp, #48]\n"
    "    ldp x23, x24, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #64\n"
    "    ret\n"

    ".p2align 2\n"
    ".globl _w45_bench_classic_svc\n"
    ".globl _w45_classic_svc_ret_pc\n"
    "_w45_bench_classic_svc:\n"
    "    stp x19, x20, [sp, #-64]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x23, x24, [sp, #32]\n"
    "    stp x29, x30, [sp, #48]\n"
    "    mov x19, x0\n"                   // classic_stub
    "    mov x20, x1\n"                   // x0_in
    "    mov x21, x2\n"                   // x1_in
    "    mov x22, x3\n"                   // n
    "    mov x23, #0\n"                   // acc
    "1:  mov x0, x20\n"
    "    mov x1, x21\n"
    "    stp x29, x30, [sp, #-16]!\n"
    "    blr x19\n"
    "_w45_classic_svc_ret_pc:\n"
    "    ldp x29, x30, [sp], #16\n"
    "    eor x23, x23, x0\n"
    "    eor x23, x23, x1\n"
    "    subs x22, x22, #1\n"
    "    b.ne 1b\n"
    "    mov x0, x23\n"
    "    ldp x29, x30, [sp, #48]\n"
    "    ldp x23, x24, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #64\n"
    "    ret\n"
);

static void seed_torture(svc_torture_t *t, uint64_t nzcv_bits) {
    memset(t, 0, sizeof *t);
    for (int i = 0; i < 29; i++) t->x[i] = 0x1000200030004000ull + (uint64_t)i * 0x111111111111ull;
    t->nzcv = nzcv_bits;
    uint64_t cur_fpcr = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(cur_fpcr));
    t->fpcr = cur_fpcr;
    t->fpsr = 0x0000001Full;
    for (int i = 0; i < 32; i++) {
        uint64_t lo = 0xA5A5000000000000ull | ((uint64_t)i << 32) | 0x13572468ull;
        uint64_t hi = 0x5A5A000000000000ull | ((uint64_t)(31 - i) << 32) | 0x86427531ull;
        t->q[i] = ((__uint128_t)hi << 64) | lo;
    }
    for (int i = 0; i < 32; i++) t->redzone[i] = 0xDEADBEEFCAFE0000ull | (uint64_t)i;
}

static void verify_torture(const char *what, const svc_torture_t *before, const svc_torture_t *after, uint32_t allowed_x_mask) {
    for (int i = 0; i < 29; i++) {
        if (i == 18 || (allowed_x_mask & (1u << i))) continue;
        CHECK(after->x[i] == before->x[i], "%s clobbered x%d: %#llx != %#llx", what, i,
              (unsigned long long)after->x[i], (unsigned long long)before->x[i]);
    }
    CHECK(after->nzcv == before->nzcv, "%s clobbered nzcv: %#llx != %#llx", what,
          (unsigned long long)after->nzcv, (unsigned long long)before->nzcv);
    CHECK(after->fpcr == before->fpcr, "%s clobbered fpcr: %#llx != %#llx", what,
          (unsigned long long)after->fpcr, (unsigned long long)before->fpcr);
    CHECK(after->fpsr == before->fpsr, "%s clobbered fpsr: %#llx != %#llx", what,
          (unsigned long long)after->fpsr, (unsigned long long)before->fpsr);
    for (int i = 0; i < 32; i++) {
        CHECK(after->q[i] == before->q[i], "%s clobbered q%d", what, i);
    }
    for (int i = 0; i < 32; i++) {
        CHECK(after->redzone[i] == before->redzone[i], "%s overwrote guest red-zone word %d", what, i);
    }
}

// ---- Section 1: Pure-GPR Zero-NEON Fast-Gate Leaf SVCs ----
typedef struct {
    thr_t *thr;
    uint32_t handle;
    uint64_t id;
    int prio;
    uint32_t core;
    _Atomic int ready;
    _Atomic int stop;
    int ok;
} fast_worker_ctx_t;

static void *fast_worker_fn(void *arg) {
    fast_worker_ctx_t *w = (fast_worker_ctx_t *)arg;
    thr_t *t = thr_alloc();
    assert(t != NULL);
    pthread_cond_init(&t->cv, NULL);
    pthread_cond_init(&t->pcv, NULL);
    t->started = t->entered = 1;
    t->prio = w->prio;
    t->core = (int)w->core;
    t->fast_core = w->core;
    t->mask = 1ull << w->core;
    t->pt = pthread_self();
    t->mport = pthread_mach_thread_np(t->pt);
    t->host_work = &dm_host_work;
    g_lock();
    t->handle = h_new(O_THREAD, t);
    t->id = g_next_id++;
    t->all = g_all;
    g_all = t;
    g_unlock();

    thr_tls_set(t);
    guest_thread_init();
    guest_thread_set_handle(t->handle);
    guest_gate_stack(0);   // separate mapped gate stack since test worker runs directly on its pthread stack
    dm_gate_set_fast_thr(&t->fast);

    w->thr = t;
    w->handle = t->handle;
    w->id = t->id;
    atomic_store_explicit(&w->ready, 1, memory_order_release);

    uint64_t kgate = (uint64_t)(uintptr_t)pthread_getspecific(g_keygate);
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);

    int ok = 1;
    for (int i = 0; i < 200; i++) {
        svc_torture_t b, a;
        seed_torture(&b, ((uint64_t)(i & 15)) << 28);
        b.x[1] = H_CUR_THREAD;
        a = b;
        w45_run_fast_gate(&a, fast_stub, 0x25u);
        if (a.x[0] != 0 || a.x[1] != t->id || a.nzcv != b.nzcv || a.q[0] != b.q[0]) ok = 0;

        a = b;
        w45_run_fast_gate(&a, fast_stub, 0x0Cu);
        if (a.x[0] != 0 || a.x[1] != (uint64_t)t->prio || a.nzcv != b.nzcv) ok = 0;

        a = b;
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        if (a.x[0] != (uint64_t)w->core || a.nzcv != b.nzcv) ok = 0;
    }

    while (!atomic_load_explicit(&w->stop, memory_order_acquire)) sched_yield();
    w->ok = ok;

    dm_gate_set_fast_thr(NULL);
    thr_tls_set(NULL);
    g_lock();
    t->exited = 1;
    t->closed = 1;
    unsigned idx = t->handle - 0x1000u;
    if (idx > 0 && idx < MAX_H) { g_h[idx].type = O_FREE; g_h[idx].obj = NULL; }
    if (!t->refs) thr_free(t);
    g_unlock();
    return NULL;
}

static void test_fast_gate_leaf_svcs(uint64_t kgate) {
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);
    thr_t *me = thr_self();
    assert(me != NULL);

    // 1a. Verify stub table geometry offsets byte-for-byte
    uintptr_t base = (uintptr_t)dm_gate_stubs;
    CHECK((base & 0x3fffu) == 0, "dm_gate_stubs 16 KiB aligned");
    CHECK((uintptr_t)dm_fast_gate_stubs - base == 0x4000u, "_dm_fast_gate_stubs at +0x4000");
    CHECK((uintptr_t)dm_fast_cntfrq - base == 0x8000u, "_dm_fast_cntfrq at +0x8000");
    CHECK((uintptr_t)dm_fast_cntpct - base == 0x8004u, "_dm_fast_cntpct at +0x8004");

    // Trigger mem_init() once via slow GetInfo(I_PageSize) so dm_fast_info_mask & dm_clock_fast are populated.
    {
        uint64_t regs[31] = {0, I_PageSize};
        svc_dispatch(0x29, regs, 0);
        CHECK(regs[0] == 0 && regs[1] == 0x1000ull, "mem_init via GetInfo(I_PageSize)");
    }
    CHECK(atomic_load(&dm_fast_info_mask) != 0, "dm_fast_info_mask populated");
    CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0, "dm_clock_fast.slow_flag == 0");
    CHECK(atomic_load(&dm_fast_svc_slow) == 0, "dm_fast_svc_slow == 0");
    CHECK(atomic_load(&me->fast.slow) == 0, "me->fast.slow == 0");

    // 1b. Test ALL 6 leaf SVCs across ALL 16 NZCV flag combinations with poisoned q0..q31, x2..x28, FPCR, FPSR, red-zone.
    for (unsigned nz = 0; nz < 16; nz++) {
        uint64_t nzcv = (uint64_t)nz << 28;
        svc_torture_t b, a;
        uint64_t slow0, any0, nsvc0, clk0;

        // SVC 0x10: GetCurrentProcessorNumber
        seed_torture(&b, nzcv); a = b;
        slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc;
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x10 must stay on pure-GPR fast path (nz=%u)", nz);
        CHECK(a.x[0] == (uint64_t)me->fast_core, "0x10 core mismatch: %llu != %u", (unsigned long long)a.x[0], me->fast_core);
        CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x10 && me->last_lr == a.call_ret_addr,
              "0x10 accounting parity");
        verify_torture("svc_0x10", &b, &a, 1u << 0);

        // SVC 0x25: GetThreadId (H_CUR_THREAD with dirty upper 32 bits, AND explicit self->handle)
        for (int mode = 0; mode < 2; mode++) {
            seed_torture(&b, nzcv);
            b.x[1] = (0xBEEF000000000000ull) | (mode == 0 ? (uint64_t)H_CUR_THREAD : (uint64_t)me->handle);
            a = b;
            slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc;
            w45_run_fast_gate(&a, fast_stub, 0x25u);
            CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x25 must stay on fast path (mode=%d, nz=%u)", mode, nz);
            CHECK(a.x[0] == 0 && a.x[1] == me->id, "0x25 result mismatch");
            CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x25 && me->last_lr == a.call_ret_addr,
                  "0x25 accounting parity");
            verify_torture("svc_0x25", &b, &a, (1u << 0) | (1u << 1));
        }

        // SVC 0x0C: GetThreadPriority (H_CUR_THREAD and explicit self->handle)
        for (int mode = 0; mode < 2; mode++) {
            seed_torture(&b, nzcv);
            b.x[1] = (0xCAFE000000000000ull) | (mode == 0 ? (uint64_t)H_CUR_THREAD : (uint64_t)me->handle);
            a = b;
            slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc;
            w45_run_fast_gate(&a, fast_stub, 0x0Cu);
            CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x0C must stay on fast path (mode=%d, nz=%u)", mode, nz);
            CHECK(a.x[0] == 0 && a.x[1] == (uint64_t)me->prio, "0x0C result mismatch");
            CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x0C && me->last_lr == a.call_ret_addr,
                  "0x0C accounting parity");
            verify_torture("svc_0x0C", &b, &a, (1u << 0) | (1u << 1));
        }

        // SVC 0x27: OutputDebugString (g_flag.dbg == 0 -> pure-GPR fast no-op, x1 preserved)
        seed_torture(&b, nzcv); a = b;
        slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc;
        w45_run_fast_gate(&a, fast_stub, 0x27u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x27 must stay on fast path (nz=%u)", nz);
        CHECK(a.x[0] == 0, "0x27 x0 == 0");
        CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x27 && me->last_lr == a.call_ret_addr,
              "0x27 accounting parity");
        verify_torture("svc_0x27", &b, &a, 1u << 0);

        // SVC 0x29: GetInfo (constant id < 32 with dirty upper 32 bits in x1)
        seed_torture(&b, nzcv);
        b.x[1] = 0xDEAD000000000000ull | (uint64_t)I_AliasAddr;
        a = b;
        slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc;
        w45_run_fast_gate(&a, fast_stub, 0x29u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x29 I_AliasAddr must stay on fast path (nz=%u)", nz);
        CHECK(a.x[0] == 0 && a.x[1] == (uint64_t)(uintptr_t)g_alias, "0x29 I_AliasAddr value mismatch");
        CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x29 && me->last_lr == a.call_ret_addr,
              "0x29 accounting parity");
        verify_torture("svc_0x29", &b, &a, (1u << 0) | (1u << 1));

        // SVC 0x1E: GetSystemTick (zero-NEON fast path, x0=0, x1=ticks, dm_clock_reads++)
        uint64_t cntfrq_hz = 0;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(cntfrq_hz));
        const uint64_t qslop = (cntfrq_hz == 1000000000ull) ? 2ull : 0ull;
        seed_torture(&b, nzcv); a = b;
        slow0 = atomic_load(&g_slow_svc_hits); any0 = me->nsvc_any; nsvc0 = me->nsvc; clk0 = dm_clock_reads;
        uint64_t t_lo = guest_ticks();
        w45_run_fast_gate(&a, fast_stub, 0x1Eu);
        uint64_t t_hi = guest_ticks();
        uint64_t t_lo_ok = t_lo > qslop ? t_lo - qslop : 0;
        CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x1E must stay on fast path (nz=%u)", nz);
        CHECK(a.x[0] == 0 && a.x[1] >= t_lo_ok && a.x[1] <= t_hi + qslop, "0x1E ticks bracket mismatch");
        CHECK(dm_clock_reads == clk0 + 1, "0x1E dm_clock_reads incremented by 1");
        CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 && me->last_svc == 0x1E && me->last_lr == a.call_ret_addr,
              "0x1E accounting parity");
        verify_torture("svc_0x1E", &b, &a, (1u << 0) | (1u << 1));
    }

    // 1c. Verify ALL 32 GetInfo IDs < 32 match svc_dispatch() bit-for-bit!
    uint32_t mask = atomic_load(&dm_fast_info_mask);
    for (uint32_t id = 0; id < 32; id++) {
        if (!(mask & (1u << id))) continue;
        uint64_t slow_regs[31] = {0, id};
        svc_dispatch(0x29, slow_regs, 0);
        svc_torture_t b, a;
        seed_torture(&b, 0x50000000ull);
        b.x[1] = id;
        a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x29u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0, "0x29 id=%u took fast path", id);
        CHECK(a.x[0] == slow_regs[0] && a.x[1] == slow_regs[1], "0x29 id=%u parity: %#llx != %#llx",
              id, (unsigned long long)a.x[1], (unsigned long long)slow_regs[1]);
    }

    // 1d. Dynamic updates via SetThreadPriority (0x0D) and SetThreadCoreMask (0x0F) immediately reflect in fast 0x0C / 0x10!
    {
        uint64_t r[31] = {H_CUR_THREAD, 28};
        svc_dispatch(0x0D, r, 0);
        CHECK(r[0] == 0, "SetThreadPriority -> 28");
        svc_torture_t b, a;
        seed_torture(&b, 0xA0000000ull); b.x[1] = H_CUR_THREAD; a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x0Cu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 0 && a.x[1] == 28, "0x0C reflects SetThreadPriority(28)");

        memset(r, 0, sizeof r);
        r[0] = H_CUR_THREAD; r[1] = (uint64_t)(int64_t)-3; r[2] = 0x6ull;   // ideal core not in mask -> lowest bit = core 1
        svc_dispatch(0x0F, r, 0);
        CHECK(r[0] == 0, "SetThreadCoreMask(-3, 0x6)");
        seed_torture(&b, 0xC0000000ull); a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 1, "0x10 reflects SetThreadCoreMask -> core 1");

        // Restore prio=44, core=0, mask=1
        r[0] = H_CUR_THREAD; r[1] = 44; svc_dispatch(0x0D, r, 0);
        r[0] = H_CUR_THREAD; r[1] = 0; r[2] = 1; svc_dispatch(0x0F, r, 0);
    }

    // 1e. Switch 2 (31.25 MHz) 0x1E fast path + clock freeze/thaw slow fallback
    {
        atomic_store(&g_test_ounce, 1);
        dm_clock_fast_refresh();
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0 && dm_clock_fast.is_ounce == 1, "Switch 2 clock refresh");
        svc_torture_t b, a;
        seed_torture(&b, 0x30000000ull); a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        uint64_t cntfrq_hz2 = 0;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(cntfrq_hz2));
        const uint64_t qslop2 = (cntfrq_hz2 == 1000000000ull) ? 2ull : 0ull;
        uint64_t lo = guest_ticks();
        w45_run_fast_gate(&a, fast_stub, 0x1Eu);
        uint64_t hi = guest_ticks();
        uint64_t lo_ok = lo > qslop2 ? lo - qslop2 : 0;
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 0 && a.x[1] >= lo_ok && a.x[1] <= hi + qslop2, "0x1E Switch 2 fast path");

        // Freeze -> slow_flag=1 -> 0x1E MUST fall back to slow path and return frozen tick
        guest_clock_freeze(1);
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 1, "freeze sets slow_flag=1");
        slow0 = atomic_load(&g_slow_svc_hits);
        a = b;
        w45_run_fast_gate(&a, fast_stub, 0x1Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "0x1E frozen falls back to slow path");
        uint64_t fz_tick = a.x[1];
        usleep(2000);
        a = b;
        w45_run_fast_gate(&a, fast_stub, 0x1Eu);
        CHECK(a.x[1] == fz_tick, "0x1E frozen stays constant");
        guest_clock_freeze(0);
        atomic_store(&g_test_ounce, 0);
        dm_clock_fast_refresh();
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0, "thaw restores slow_flag=0");
    }

    // 1f. Exhaustive slow-path fallback tests!
    {
        svc_torture_t b, a;
        uint64_t slow0;

        // Dynamic GetInfo: I_UsedMem (7), I_RandomEntropy (11), I_UsedNonSys (22), I_FreeThreadCount (24), I_PageSize (33)
        const uint32_t dyn_ids[] = {I_UsedMem, I_RandomEntropy, I_UsedNonSys, I_FreeThreadCount, I_PageSize};
        for (size_t i = 0; i < sizeof dyn_ids / sizeof dyn_ids[0]; i++) {
            seed_torture(&b, 0x70000000ull); b.x[1] = dyn_ids[i]; a = b;
            slow0 = atomic_load(&g_slow_svc_hits);
            w45_run_fast_gate(&a, fast_stub, 0x29u);
            CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0, "0x29 dyn id=%u fell back", dyn_ids[i]);
            verify_torture("svc_0x29_dyn", &b, &a, (1u << 0) | (1u << 1));
        }

        // Invalid GetInfo enum (0x999): MUST fall back, return 0xf001, and PRESERVE x1!
        seed_torture(&b, 0x90000000ull); b.x[1] = 0x1234567800000999ull; a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x29u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "0x29 invalid enum fell back");
        CHECK(a.x[0] == 0xf001ull && a.x[1] == b.x[1], "0x29 invalid enum returns 0xf001 and preserves x1");
        verify_torture("svc_0x29_invalid", &b, &a, 1u << 0);

        // g_flag.dbg = 1 on 0x27 -> falls back
        g_flag.dbg = 1;
        seed_torture(&b, 0x40000000ull); b.x[0] = 0; b.x[1] = 0; a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x27u);
        g_flag.dbg = 0;
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0, "0x27 with g_flag.dbg=1 fell back");

        // g_flag.thr = 1 on 0x10 -> falls back
        g_flag.thr = 1;
        seed_torture(&b, 0x40000000ull); a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        g_flag.thr = 0;
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == (uint64_t)me->fast_core, "0x10 with g_flag.thr=1 fell back");

        // qos_pending fallback: set qos_pending=1 + FAST_SLOW_QOS, invoke 0x10 -> slow path runs qos_apply & clears FAST_SLOW_QOS!
        atomic_store(&me->qos_pending, 1);
        atomic_fetch_or_explicit(&me->fast.slow, FAST_SLOW_QOS, memory_order_release);
        seed_torture(&b, 0xB0000000ull); a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "qos_pending forced slow path");
        CHECK(atomic_load(&me->qos_pending) == 0 && (atomic_load(&me->fast.slow) & FAST_SLOW_QOS) == 0,
              "qos_pending + FAST_SLOW_QOS cleared after slow path");

        // pause_req fallback (FAST_SLOW_PAUSE bit forces slow path without blocking since we test with pause_req=0 after or via slow bit check)
        // Verify FAST_SLOW_PAUSE alone redirects to slow path cleanly, then clear.
        atomic_fetch_or_explicit(&me->fast.slow, FAST_SLOW_PAUSE, memory_order_release);
        seed_torture(&b, 0xE0000000ull); a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        atomic_fetch_and_explicit(&me->fast.slow, ~FAST_SLOW_PAUSE, memory_order_release);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "FAST_SLOW_PAUSE forced slow path");

        // DM_YIELD_PARK (g_pk_reg > 0 via park_reg): sets per-thread FAST_SLOW_PARK_SELF -> slow path runs park_progress() and unregisters!
        park_reg(me, 1);
        CHECK(atomic_load(&g_pk_reg) > 0 && (atomic_load(&me->fast.slow) & FAST_SLOW_PARK_SELF) != 0,
              "park_reg raised g_pk_reg & FAST_SLOW_PARK_SELF");
        seed_torture(&b, 0x60000000ull); a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x10u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "park_reg forced 0x10 onto slow path for park_progress()");
        CHECK(me->pk_reg == 0 && atomic_load(&g_pk_reg) == 0 && (atomic_load(&me->fast.slow) & FAST_SLOW_PARK_SELF) == 0,
              "slow path unregistered park_reg & cleared FAST_SLOW_PARK_SELF");

        // Invalid handle on 0x0C and 0x25 -> falls back, returns R_BAD_HANDLE (0xE401), x1 = 0
        seed_torture(&b, 0x80000000ull); b.x[1] = 0x1999u; a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x0Cu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == R_BAD_HANDLE && a.x[1] == 0, "0x0C bad handle fell back");

        seed_torture(&b, 0x80000000ull); b.x[1] = 0x1999u; a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x25u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == R_BAD_HANDLE && a.x[1] == 0, "0x25 bad handle fell back");
    }

    // 1g. Spawn a real worker pthread: verify concurrent fast-gate leaf SVCs on worker + non-self handle lookup from main!
    {
        fast_worker_ctx_t w = {.prio = 31, .core = 2};
        pthread_t th;
        assert(pthread_create(&th, NULL, fast_worker_fn, &w) == 0);
        while (!atomic_load_explicit(&w.ready, memory_order_acquire)) sched_yield();

        // Main thread queries worker's priority (0x0C) and thread ID (0x25) -> non-self handle -> MUST fall back and return worker's values!
        svc_torture_t b, a;
        seed_torture(&b, 0x20000000ull); b.x[1] = w.handle; a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x0Cu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0 && a.x[1] == 31, "0x0C other-thread handle fallback");

        seed_torture(&b, 0x20000000ull); b.x[1] = w.handle; a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w45_run_fast_gate(&a, fast_stub, 0x25u);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0 && a.x[1] == w.id, "0x25 other-thread handle fallback");

        atomic_store_explicit(&w.stop, 1, memory_order_release);
        assert(pthread_join(th, NULL) == 0);
        CHECK(w.ok == 1, "worker thread concurrent fast-gate leaf SVCs passed");
    }
}

#endif // __aarch64__

// ---- Section 2: Chunked 64 MiB + ARM64 NEON guest_file_dirty ----
static size_t scalar_count_mincore_modified(const char *buf, size_t n) {
    size_t c = 0;
    for (size_t i = 0; i < n; i++) c += (buf[i] & MINCORE_MODIFIED) != 0;
    return c;
}

static void test_guest_file_dirty_neon_and_chunked(size_t pg) {
    // 2a. Exact NEON vs scalar parity across edge lengths including > 255*64 (16320) accumulator flush
    {
        const size_t lens[] = {0, 1, 2, 7, 15, 16, 17, 31, 63, 64, 65, 127, 128, 129, 4095, 4096, 16319, 16320, 16321, 20000};
        char *buf = malloc(20000);
        assert(buf != NULL);
        uint64_t rng = 0x123456789abcdef0ull;
        for (size_t i = 0; i < 20000; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            buf[i] = (char)(rng & 0xffu);
        }
        for (size_t t = 0; t < sizeof lens / sizeof lens[0]; t++) {
            size_t got = count_mincore_modified(buf, lens[t]);
            size_t ref = scalar_count_mincore_modified(buf, lens[t]);
            CHECK(got == ref, "count_mincore_modified len=%zu: got %zu != ref %zu", lens[t], got, ref);
        }
        // All-0xFF saturation check (tests max 255 accumulation without uint8 overflow)
        memset(buf, 0xFF, 20000);
        CHECK(count_mincore_modified(buf, 20000) == 20000, "count_mincore_modified all-0xFF (20000)");
        memset(buf, 0xFF & ~MINCORE_MODIFIED, 20000);
        CHECK(count_mincore_modified(buf, 20000) == 0, "count_mincore_modified no-MINCORE_MODIFIED (0)");
        free(buf);
    }

    // 2b. Live guest-file parity: want_vec=0 (reuses 4 KiB stack svec, does NOT touch vec) vs want_vec=1
    CHECK(g_gf_n > 0, "DM_GUEST_FILE active for guest_file_dirty test");
    if (g_gf_n <= 0) return;

    size_t np = g_reserve / pg;
    char *vec0 = malloc(np + 1);
    char *vec1 = malloc(np + 1);
    assert(vec0 && vec1);

    // Clean baseline
    memset(vec0, 0x5A, np);
    double d_clean0 = guest_file_dirty(vec0, pg, 0);
    double d_clean1 = guest_file_dirty(vec1, pg, 1);
    CHECK(d_clean0 >= 0 && d_clean0 == d_clean1, "clean guest_file_dirty parity: %.0f vs %.0f", d_clean0, d_clean1);
    CHECK(vec0[0] == 0x5A && vec0[np - 1] == 0x5A, "want_vec=0 left caller vec untouched");

    // Map and dirty 3 disjoint alias regions spanning multiple 64 MiB slices:
    //   slice 0 (+0): 4 MiB, slice 1 (+64 MiB): 8 MiB, slice 2 (+128 MiB): 64 MiB + 2 MiB (crosses 64 MiB chunk boundary!)
    uintptr_t a0 = (uintptr_t)g_alias;
    uintptr_t a1 = (uintptr_t)g_alias + ((size_t)64 << 20);
    uintptr_t a2 = (uintptr_t)g_alias + ((size_t)128 << 20);
    size_t sz0 = (size_t)4 << 20;
    size_t sz1 = (size_t)8 << 20;
    size_t sz2 = (size_t)66 << 20;
    uint64_t r[31] = {a0, sz0}; svc_dispatch(0x2C, r, 0); CHECK(r[0] == 0, "map a0");
    r[0] = a1; r[1] = sz1;      svc_dispatch(0x2C, r, 0); CHECK(r[0] == 0, "map a1");
    r[0] = a2; r[1] = sz2;      svc_dispatch(0x2C, r, 0); CHECK(r[0] == 0, "map a2");

    memset((void *)a0, 0x11, sz0);
    memset((void *)a1, 0x22, sz1);
    memset((void *)a2, 0x33, sz2);

    memset(vec0, 0x7E, np);
    double d_dirty0 = 0, d_dirty1 = 0;
    for (int attempt = 0; attempt < 6; attempt++) {
        d_dirty0 = guest_file_dirty(vec0, pg, 0);
        d_dirty1 = guest_file_dirty(vec1, pg, 1);
        double d_dirty0_after = guest_file_dirty(vec0, pg, 0);
        if (d_dirty0 == d_dirty0_after) break;
        memset((void *)a0, 0x11, sz0);
        memset((void *)a1, 0x22, sz1);
        memset((void *)a2, 0x33, sz2);
    }
    size_t vec1_cnt = scalar_count_mincore_modified(vec1, np);
    CHECK(d_dirty0 == d_dirty1, "multi-slice dirty parity: want_vec=0 (%.0f) vs want_vec=1 (%.0f)", d_dirty0, d_dirty1);
    CHECK(d_dirty1 == (double)vec1_cnt * (double)pg, "want_vec=1 vec bit count matches returned bytes");
    CHECK(d_dirty0 >= (double)(sz0 + sz1 + sz2) * 0.5, "dirty bytes reflect written multi-slice mappings");
    CHECK(vec0[0] == 0x7E && vec0[np - 1] == 0x7E, "want_vec=0 still did not touch caller vec");

    // Hole-punch a1 (8 MiB): unmap + 2x guest_file_sweep -> dirty count drops and want_vec=0 == want_vec=1!
    r[0] = a1; r[1] = sz1; svc_dispatch(0x2D, r, 0); CHECK(r[0] == 0, "unmap a1");
    guest_file_sweep();
    guest_file_sweep();

    double d_punch0 = 0, d_punch1 = 0;
    for (int attempt = 0; attempt < 6; attempt++) {
        d_punch0 = guest_file_dirty(NULL, pg, 0);
        d_punch1 = guest_file_dirty(vec1, pg, 1);
        double d_punch0_after = guest_file_dirty(NULL, pg, 0);
        if (d_punch0 == d_punch0_after) break;
    }
    CHECK(d_punch0 == d_punch1, "post-punch parity: %.0f vs %.0f", d_punch0, d_punch1);
    CHECK(d_punch0 < d_dirty0, "dirty bytes decreased after punching a1");

    // Cleanup unmaps
    r[0] = a0; r[1] = sz0; svc_dispatch(0x2D, r, 0);
    r[0] = a2; r[1] = sz2; svc_dispatch(0x2D, r, 0);
    guest_file_sweep();
    guest_file_sweep();
    free(vec0);
    free(vec1);
}

// ---- Section 3: TLS RomFS Path Memo + O(hw) Save-Txn FD High-Water Scan ----
// Build a valid DMROMFS1 image on disk with nested directories, 256 files, and a >120 B long path.
typedef struct {
    char name[144];
    int type;       // 0=dir, 1=file
    uint64_t a, b;  // dir: first_child, child_count; file: data_off, data_len
    const char *payload;
} build_ent_t;

static void write_test_romfs_img(const char *path) {
    // Breadth-first child order (required by romfs_image_open):
    //   0: root "" (dir, children 1..3: "alpha", "beta", "longdir_...")
    //   1: "alpha" (dir, children 4..131: "f000.bin".."f127.bin")
    //   2: "beta"  (dir, children 132..259: "g000.bin".."g127.bin")
    //   3: "longdir_..." (dir, child 260: "sublong_...")
    //   4..131: alpha files
    //   132..259: beta files
    //   260: "sublong_..." (dir, child 261: "deep_payload_file.bin")
    //   261: "deep_payload_file.bin"
    const int N_ALPHA = 128, N_BETA = 128;
    const int SUBLONG_IDX = 4 + N_ALPHA + N_BETA;
    const int DEEP_IDX = SUBLONG_IDX + 1;
    const int TOTAL = DEEP_IDX + 1;
    build_ent_t *ents = calloc((size_t)TOTAL, sizeof *ents);
    assert(ents != NULL);

    ents[0] = (build_ent_t){"", 0, 1, 3, NULL};
    strcpy(ents[1].name, "alpha");
    ents[1].type = 0; ents[1].a = 4; ents[1].b = N_ALPHA;
    strcpy(ents[2].name, "beta");
    ents[2].type = 0; ents[2].a = 4 + N_ALPHA; ents[2].b = N_BETA;
    strcpy(ents[3].name, "longdir_0123456789_0123456789_0123456789_0123456789_aaaaaaaa");
    ents[3].type = 0; ents[3].a = (uint64_t)SUBLONG_IDX; ents[3].b = 1;

    static char payload_buf[256][32];
    for (int i = 0; i < N_ALPHA; i++) {
        snprintf(ents[4 + i].name, sizeof ents[4 + i].name, "f%03d.bin", i);
        snprintf(payload_buf[i], sizeof payload_buf[i], "ALPHA_%03d", i);
        ents[4 + i].type = 1;
        ents[4 + i].payload = payload_buf[i];
    }
    for (int i = 0; i < N_BETA; i++) {
        snprintf(ents[4 + N_ALPHA + i].name, sizeof ents[4 + N_ALPHA + i].name, "g%03d.bin", i);
        snprintf(payload_buf[128 + i], sizeof payload_buf[128 + i], "BETA_%03d", i);
        ents[4 + N_ALPHA + i].type = 1;
        ents[4 + N_ALPHA + i].payload = payload_buf[128 + i];
    }
    strcpy(ents[SUBLONG_IDX].name, "sublong_0123456789_0123456789_0123456789_0123456789_bbbbbbbb");
    ents[SUBLONG_IDX].type = 0; ents[SUBLONG_IDX].a = (uint64_t)DEEP_IDX; ents[SUBLONG_IDX].b = 1;
    strcpy(ents[DEEP_IDX].name, "deep_payload_file.bin");
    ents[DEEP_IDX].type = 1; ents[DEEP_IDX].payload = "DEEP_LONG_PATH_OK";

    // Layout of DMROMFS1: [32 B header][file data ... ioff][n * 24 B img_ent][names blob]
    size_t names_sz = 0;
    for (int i = 0; i < TOTAL; i++) names_sz += strlen(ents[i].name);
    size_t hdr_sz = 32;
    size_t data_cur = hdr_sz;
    for (int i = 0; i < TOTAL; i++) {
        if (ents[i].type == 1) {
            size_t len = strlen(ents[i].payload);
            ents[i].a = data_cur;
            ents[i].b = len;
            data_cur += len;
        }
    }
    uint64_t ioff = (uint64_t)((data_cur + 15u) & ~(size_t)15u);
    uint64_t isz = (uint64_t)TOTAL * sizeof(img_ent) + (uint64_t)names_sz;
    size_t total_sz = (size_t)(ioff + isz);

    uint8_t *img = calloc(1, total_sz);
    assert(img != NULL);
    memcpy(img, "DMROMFS1", 8);
    uint64_t n_u64 = (uint64_t)TOTAL;
    memcpy(img + 8, &ioff, 8);
    memcpy(img + 16, &isz, 8);
    memcpy(img + 24, &n_u64, 8);

    size_t name_off = 0;
    size_t idx_base = (size_t)ioff;
    size_t names_base = idx_base + (size_t)TOTAL * sizeof(img_ent);
    for (int i = 0; i < TOTAL; i++) {
        img_ent e = {
            .a = ents[i].a,
            .b = ents[i].b,
            .name = (uint32_t)name_off,
            .nlen = (uint16_t)strlen(ents[i].name),
            .type = (uint8_t)ents[i].type,
            .flags = 0,
        };
        memcpy(img + idx_base + (size_t)i * sizeof(img_ent), &e, sizeof e);
        if (e.nlen) memcpy(img + names_base + name_off, ents[i].name, e.nlen);
        name_off += e.nlen;
        if (ents[i].type == 1) memcpy(img + ents[i].a, ents[i].payload, (size_t)ents[i].b);
    }

    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    assert(fd >= 0);
    assert(write(fd, img, total_sz) == (ssize_t)total_sz);
    close(fd);
    free(img);
    free(ents);
}

typedef struct {
    int tid;
    const char *long_path;
    _Atomic uint64_t *errors;
} romfs_worker_t;

static void *romfs_worker_fn(void *arg) {
    romfs_worker_t *w = (romfs_worker_t *)arg;
    char pbuf[128];
    for (int iter = 0; iter < 400; iter++) {
        // Positive hit (hot repeated paths -> TLS memo hits)
        int idx = (iter + w->tid * 7) & 31;
        snprintf(pbuf, sizeof pbuf, "rom:/alpha/f%03d.bin", idx);
        int et = -1;
        if (h_fs_GetEntryType(&et, pbuf) != RES_OK || et != ENT_FILE) {
            atomic_fetch_add(w->errors, 1);
            break;
        }
        uint64_t fh = 0;
        if (h_fs_OpenFile(&fh, pbuf, MODE_READ) != RES_OK || !fh) {
            atomic_fetch_add(w->errors, 1);
            break;
        }
        h_fs_CloseFile(fh);

        // Negative ENOENT hit (cached in TLS memo!)
        snprintf(pbuf, sizeof pbuf, "rom:/alpha/missing_%d.bin", w->tid);
        et = 99;
        if (h_fs_GetEntryType(&et, pbuf) != RES_PATH_NOT_FOUND) {
            atomic_fetch_add(w->errors, 1);
            break;
        }

        // > 112 B long path (bypasses TLS memo, hits img_find cleanly)
        if ((iter & 7) == 0) {
            et = -1;
            if (h_fs_GetEntryType(&et, w->long_path) != RES_OK || et != ENT_FILE) {
                atomic_fetch_add(w->errors, 1);
                break;
            }
        }
    }
    return NULL;
}

static void test_romfs_memo_and_save_hw(void) {
    char tmpl[256];
    const char *td = getenv("TMPDIR");
    snprintf(tmpl, sizeof tmpl, "%s/w45_fs_XXXXXX", td && *td ? td : "/tmp");
    char *dir = mkdtemp(tmpl);
    assert(dir != NULL);

    char img_path_disk[320], ov_dir[320], ov_alpha[360], ov_file[400], save_dir[320];
    snprintf(img_path_disk, sizeof img_path_disk, "%s/test.romfs", dir);
    snprintf(ov_dir, sizeof ov_dir, "%s/overlay", dir);
    snprintf(ov_alpha, sizeof ov_alpha, "%s/alpha", ov_dir);
    snprintf(ov_file, sizeof ov_file, "%s/f000.bin", ov_alpha);
    snprintf(save_dir, sizeof save_dir, "%s/save", dir);
    write_test_romfs_img(img_path_disk);
    assert(mkdir(ov_dir, 0755) == 0);
    assert(mkdir(ov_alpha, 0755) == 0);
    assert(mkdir(save_dir, 0755) == 0);
    {
        int fd = open(ov_file, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        assert(fd >= 0);
        assert(write(fd, "OVERLAY_DATA", 12) == 12);
        close(fd);
    }

    // 3a. Mount immutable RomFS image as "rom" -> fast_img == 1
    setenv("DM_ROMFS", img_path_disk, 1);
    unsetenv("DM_ROMFS_OVERLAY");
    CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "MountRom rom");
    int rom_mi = -1;
    for (int i = 0; i < atomic_load(&g_nmnt); i++)
        if (!strcmp(g_mnt[i].name, "rom")) { rom_mi = i; break; }
    CHECK(rom_mi >= 0 && atomic_load(&g_mnt[rom_mi].fast_img) == 1, "rom mount published fast_img=1");

    // Positive hit + repeat hit
    int mi = -1; int64_t k1 = -1, k2 = -1;
    CHECK(img_path("rom:/alpha/f007.bin", &mi, &k1) == 1 && k1 >= 0, "rom positive lookup 1");
    CHECK(img_path("rom:/alpha/f007.bin", &mi, &k2) == 1 && k2 == k1, "rom positive lookup 2 (TLS memo)");

    // Negative ENOENT hit + repeat hit with errno verified after clobbering errno=0
    errno = 0;
    CHECK(img_path("rom:/alpha/does_not_exist.bin", &mi, &k1) == 1 && k1 == -1 && errno == ENOENT, "rom negative ENOENT 1");
    errno = 0;
    CHECK(img_path("rom:/alpha/does_not_exist.bin", &mi, &k2) == 1 && k2 == -1 && errno == ENOENT, "rom negative ENOENT 2 (TLS memo restores errno)");

    // Negative ENOTDIR hit + repeat hit (traversing through a file as a dir)
    errno = 0;
    CHECK(img_path("rom:/alpha/f007.bin/sub", &mi, &k1) == 1 && k1 == -1 && errno == ENOTDIR, "rom negative ENOTDIR 1");
    errno = 0;
    CHECK(img_path("rom:/alpha/f007.bin/sub", &mi, &k2) == 1 && k2 == -1 && errno == ENOTDIR, "rom negative ENOTDIR 2 (TLS memo restores ENOTDIR)");

    // Long path (> 112 B) bypasses TLS memo and resolves cleanly
    const char *long_path =
        "rom:/longdir_0123456789_0123456789_0123456789_0123456789_aaaaaaaa/"
        "sublong_0123456789_0123456789_0123456789_0123456789_bbbbbbbb/deep_payload_file.bin";
    CHECK(strlen(long_path + 4) > IMG_MEMO_MAX, "long_path exceeds IMG_MEMO_MAX");
    CHECK(img_path(long_path, &mi, &k1) == 1 && k1 == 261, "rom >112B long path resolves cleanly");

    // 3b. Overlay bypass: mount a second image mount "romov" with DM_ROMFS_OVERLAY -> fast_img == 0, overlay wins!
    setenv("DM_ROMFS_OVERLAY", ov_dir, 1);
    CHECK(h_fs_MountRom("romov", NULL, 0) == RES_OK, "MountRom romov with overlay");
    unsetenv("DM_ROMFS_OVERLAY");
    int ov_mi = -1;
    for (int i = 0; i < atomic_load(&g_nmnt); i++)
        if (!strcmp(g_mnt[i].name, "romov")) { ov_mi = i; break; }
    CHECK(ov_mi >= 0 && atomic_load(&g_mnt[ov_mi].fast_img) == 0, "overlay mount keeps fast_img=0");
    // f000.bin exists in overlay -> img_path returns 0 (served from host overlay, NOT image!)
    CHECK(img_path("romov:/alpha/f000.bin", &mi, &k1) == 0, "overlay file bypasses img_path & TLS memo");
    // f001.bin does NOT exist in overlay -> img_path returns 1 (served from image)
    CHECK(img_path("romov:/alpha/f001.bin", &mi, &k1) == 1 && k1 >= 0, "non-overlaid file resolves from image");

    // 3c. 4-thread concurrent RomFS GetEntryType + OpenFile stress under TSan
    {
        pthread_t th[4];
        romfs_worker_t w[4];
        _Atomic uint64_t errs = 0;
        for (int i = 0; i < 4; i++) {
            w[i] = (romfs_worker_t){.tid = i, .long_path = long_path, .errors = &errs};
            assert(pthread_create(&th[i], NULL, romfs_worker_fn, &w[i]) == 0);
        }
        for (int i = 0; i < 4; i++) assert(pthread_join(th[i], NULL) == 0);
        CHECK(atomic_load(&errs) == 0, "4-thread concurrent RomFS TLS memo stress zero errors");
    }

    // 3d. Save transaction g_ftxn_hw high-water scan + open-writer detection
    {
        CHECK(mount_impl("save", save_dir, 0, 1, 0) == RES_OK, "mount transactional save");
        CHECK(h_fs_CreateFile("save:/slot0.dat", 64) == RES_OK, "CreateFile save:/slot0.dat");
        uint64_t fh = 0;
        CHECK(h_fs_OpenFile(&fh, "save:/slot0.dat", MODE_READ | MODE_WRITE) == RES_OK && fh != 0, "OpenFile save:/slot0.dat RW");
        int fd = (int)FH_IN(fh);
        int hw = atomic_load_explicit(&g_ftxn_hw, memory_order_acquire);
        CHECK(hw >= fd && hw < 4096, "g_ftxn_hw (%d) >= open save fd (%d)", hw, fd);
        uint16_t tok = atomic_load(&g_ftxn[fd]);
        CHECK(tok > 0, "g_ftxn[fd] non-zero for open save file");

        // Verify bounded scan 0..hw finds exact open writer!
        int found_open = 0, found_write = 0;
        for (int k = 0; k <= hw; k++) {
            if (atomic_load(&g_ftxn[k]) == tok) {
                found_open++;
                found_write += (atomic_load_explicit(&g_fmode[k], memory_order_relaxed) & (MODE_WRITE | MODE_APPEND)) != 0;
            }
        }
        CHECK(found_open == 1 && found_write == 1, "O(hw) scan detects exact open writer (open=%d write=%d)", found_open, found_write);

        // Commit while open (logs warning, succeeds), then close and commit cleanly
        CHECK(h_fs_Commit("save") == RES_OK, "Commit with open writer succeeds");
        h_fs_CloseFile(fh);
        CHECK(atomic_load(&g_ftxn[fd]) == 0, "CloseFile clears g_ftxn[fd]");
        CHECK(h_fs_Commit("save") == RES_OK, "Commit after CloseFile succeeds");
    }

    rm_tree(dir);
}

// ---- Section 4: Apple Silicon Before/After Microbenchmarks ----
#if defined(__aarch64__)
static double ns_now_f(void) { return (double)now_ns(); }

static void run_benchmarks(uint64_t kgate, size_t pg) {
    const void *classic_stub = (const void *)(uintptr_t)kgate;
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);
    printf("\n=== Wave 45 W45-4 Apple Silicon Microbenchmarks ===\n");

    // Bench 1: Leaf SVCs (Classic _dm_gate vs Zero-NEON pure-GPR _dm_fast_gate)
    {
        const uint64_t N = 2000000ull;
        const struct { const char *name; int num; uint64_t x0, x1; } cases[] = {
            {"0x10 GetCurrentProcessorNumber", 0x10, 0, 0},
            {"0x25 GetThreadId (self)",        0x25, 0, H_CUR_THREAD},
            {"0x0C GetThreadPriority (self)",  0x0C, 0, H_CUR_THREAD},
            {"0x27 OutputDebugString (dbg=0)", 0x27, 0, 0},
            {"0x29 GetInfo (I_AliasAddr)",     0x29, 0, I_AliasAddr},
            {"0x1E GetSystemTick",             0x1E, 0, 0},
        };
        // Register bench classic site once per SVC via re-registering? gate_register forbids duplicate ret_abs,
        // so measure classic _dm_gate on 0x10 (representative of full 800 B frame + g_gate + C dispatch) once,
        // and measure all 6 SVCs on pure-GPR _dm_fast_gate!
        gate_register((uint64_t)(uintptr_t)w45_classic_svc_ret_pc, "svc", 0x10, 0x1000);
        volatile uint64_t sink = 0;
        sink ^= w45_bench_classic_svc(classic_stub, 0, 0, 10000);
        double t0 = ns_now_f();
        sink ^= w45_bench_classic_svc(classic_stub, 0, 0, N);
        double classic_ns = (ns_now_f() - t0) / (double)N;
        printf("  [SVC] Classic _dm_gate (0x10 baseline):       %6.2f ns/call\n", classic_ns);
        for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
            uint64_t packed = (uint64_t)cases[i].num;
            sink ^= w45_bench_fast_svc(fast_stub, packed, cases[i].x0, cases[i].x1, 10000);
            t0 = ns_now_f();
            sink ^= w45_bench_fast_svc(fast_stub, packed, cases[i].x0, cases[i].x1, N);
            double fast_ns = (ns_now_f() - t0) / (double)N;
            printf("  [SVC] Fast GPR %-31s %6.2f ns/call  (%.2fx vs classic)\n",
                   cases[i].name, fast_ns, classic_ns / fast_ns);
        }
        (void)sink;
    }

    // Bench 2: guest_file_dirty NEON vs scalar count + chunked 64 MiB mincore latency
    {
        const size_t NBYTES = 4096 * 64;   // 256 KB = 4 GB worth of 16 KB page mincore bytes
        char *buf = malloc(NBYTES);
        assert(buf != NULL);
        for (size_t i = 0; i < NBYTES; i++) buf[i] = (char)((i & 3) == 0 ? MINCORE_MODIFIED : 1);
        const int ITERS = 4000;
        volatile size_t acc = 0;
        double t0 = ns_now_f();
        for (int i = 0; i < ITERS; i++) acc += scalar_count_mincore_modified(buf, NBYTES);
        double scalar_s = (ns_now_f() - t0) / 1e9;
        t0 = ns_now_f();
        for (int i = 0; i < ITERS; i++) acc += count_mincore_modified(buf, NBYTES);
        double neon_s = (ns_now_f() - t0) / 1e9;
        double gb = ((double)NBYTES * (double)ITERS) / (1024.0 * 1024.0 * 1024.0);
        printf("  [DIRTY] count_mincore_modified (256 KB): scalar %.2f GB/s -> NEON %.2f GB/s (%.2fx)\n",
               gb / scalar_s, gb / neon_s, scalar_s / neon_s);
        free(buf);
        (void)acc;

        // Live 192 MiB mapped span: single giant mincore + memset(vec) vs chunked 64 MiB + want_vec=0
        if (g_gf_n > 0 && g_alias_cap >= ((size_t)256 << 20)) {
            size_t span = (size_t)192 << 20;
            uintptr_t base = (uintptr_t)g_alias;
            uint64_t r[31] = {base, span};
            svc_dispatch(0x2C, r, 0);
            memset((void *)base, 0x44, span);
            size_t np = g_reserve / pg;
            char *vec = malloc(np + 1);
            assert(vec != NULL);

            // Baseline: full memset(vec) + single 192 MiB mincore + scalar count
            double t_single0 = ns_now_f();
            memset(vec, 0, np);
            assert(mincore((void *)base, span, vec) == 0);
            volatile size_t sc = scalar_count_mincore_modified(vec, span / pg);
            double single_us = (ns_now_f() - t_single0) / 1e3;

            // Chunked 64 MiB mincore + NEON (measure max single chunk latency and total time)
            char svec[4096];
            size_t chunk_pg = 4096;
            size_t total_pg = span / pg;
            double max_chunk_us = 0, total_chunk_us = 0;
            volatile size_t nc = 0;
            double tc_all0 = ns_now_f();
            for (size_t pos = 0; pos < total_pg; ) {
                size_t step = total_pg - pos < chunk_pg ? total_pg - pos : chunk_pg;
                double c0 = ns_now_f();
                assert(mincore((void *)(base + pos * pg), step * pg, svec) == 0);
                nc += count_mincore_modified(svec, step);
                double cu = (ns_now_f() - c0) / 1e3;
                if (cu > max_chunk_us) max_chunk_us = cu;
                pos += step;
            }
            total_chunk_us = (ns_now_f() - tc_all0) / 1e3;
            printf("  [DIRTY] 192 MiB mincore: single-shot %.1f us (vm_map_lock held %.1f us) vs 64 MiB chunked total %.1f us (max lock hold %.1f us, %.2fx shorter lock hold)\n",
                   single_us, single_us, total_chunk_us, max_chunk_us, single_us / max_chunk_us);
            CHECK(sc == nc, "bench 192 MiB dirty count match");

            r[0] = base; r[1] = span; svc_dispatch(0x2D, r, 0);
            guest_file_sweep(); guest_file_sweep();
            free(vec);
        }
    }

    // Bench 3: RomFS img_find (uncached) vs img_find_memo (TLS memo) & full img_path
    {
        int rom_mi = -1;
        for (int i = 0; i < atomic_load(&g_nmnt); i++)
            if (!strcmp(g_mnt[i].name, "rom")) { rom_mi = i; break; }
        if (rom_mi >= 0) {
            const int N = 1000000;
            const char *paths[4] = {
                "rom:/alpha/f007.bin", "rom:/beta/g099.bin",
                "rom:/alpha/f120.bin", "rom:/alpha/missing_bench.bin"
            };
            const char *rests[4] = {
                "/alpha/f007.bin", "/beta/g099.bin",
                "/alpha/f120.bin", "/alpha/missing_bench.bin"
            };
            volatile int64_t acc = 0;
            int mi = 0; int64_t k = 0;
            const romfs_img *im = g_mnt[rom_mi].img;
            uint64_t igen = g_mnt[rom_mi].img_gen;
            // Warm TLS memo
            for (int i = 0; i < 4; i++) img_path(paths[i], &mi, &k);

            double t0 = ns_now_f();
            for (int i = 0; i < N; i++) acc += img_find(im, rests[i & 3]);
            double raw_ns = (ns_now_f() - t0) / (double)N;

            t0 = ns_now_f();
            for (int i = 0; i < N; i++) acc += img_find_memo(im, igen, rests[i & 3]);
            double memo_ns = (ns_now_f() - t0) / (double)N;

            t0 = ns_now_f();
            for (int i = 0; i < N; i++) { img_path(paths[i & 3], &mi, &k); acc += k; }
            double path_ns = (ns_now_f() - t0) / (double)N;
            printf("  [ROMFS] img_find uncached: %.2f ns -> img_find_memo: %.2f ns (%.2fx) | full img_path: %.2f ns\n",
                   raw_ns, memo_ns, raw_ns / memo_ns, path_ns);
            (void)acc;
        }
    }

    // Bench 4: commit_mount_locked FD scan (65536 full vs O(hw))
    {
        const int ITERS = 20000;
        int hw = atomic_load_explicit(&g_ftxn_hw, memory_order_acquire);
        if (hw < 0) hw = 16;
        uint16_t token = 1;
        volatile int acc = 0;

        double t0 = ns_now_f();
        for (int it = 0; it < ITERS; it++) {
            int nopen = 0;
            for (int k = 0; k < 65536; k++)
                if (atomic_load(&g_ftxn[k]) == token) nopen++;
            acc += nopen;
        }
        double full_ns = (ns_now_f() - t0) / (double)ITERS;

        t0 = ns_now_f();
        for (int it = 0; it < ITERS; it++) {
            int nopen = 0;
            int h = atomic_load_explicit(&g_ftxn_hw, memory_order_acquire);
            for (int k = 0; k <= h; k++)
                if (atomic_load(&g_ftxn[k]) == token) nopen++;
            acc += nopen;
        }
        double hw_ns = (ns_now_f() - t0) / (double)ITERS;
        printf("  [SAVE]  FD scan: 65536 full %.1f ns -> O(hw=%d) %.1f ns (%.1fx)\n",
               full_ns, hw, hw_ns, full_ns / (hw_ns > 0.1 ? hw_ns : 0.1));
        (void)acc;
    }
}
#endif

int main(int argc, char **argv) {
    int do_bench = (argc > 1 && !strcmp(argv[1], "--bench"));

    if (!getenv("DM_ALIAS_SIZE")) setenv("DM_ALIAS_SIZE", "0x10000000", 1);
    if (!getenv("DM_GUEST_FILE")) setenv("DM_GUEST_FILE", "1", 1);
    if (!getenv("DM_GUEST_FILE_MIN_FREE")) setenv("DM_GUEST_FILE_MIN_FREE", "0", 1);
    if (!getenv("DM_GUEST_FILE_DIR")) {
        const char *td = getenv("TMPDIR");
        if (td && *td) setenv("DM_GUEST_FILE_DIR", td, 1);
    }

    assert(pthread_key_create(&g_key18, NULL) == 0);
    assert(pthread_key_create(&g_keytls, NULL) == 0);
    assert(pthread_key_create(&g_keytlr, NULL) == 0);
    assert(pthread_key_create(&g_keygate, NULL) == 0);

    guest_thread_init();
    guest_gate_stack(0);
    uint32_t hmain = svc_thread_main_init();
    CHECK(hmain == 0x1001u, "main thread handle == 0x1001");
    uint64_t kgate = (uint64_t)(uintptr_t)pthread_getspecific(g_keygate);

    size_t pg = (size_t)getpagesize();

#if defined(__aarch64__)
    test_fast_gate_leaf_svcs(kgate);
#endif
    if (g_gf_n > 0) {
        while (!atomic_load_explicit(&g_gf_noop_done, memory_order_acquire)) sched_yield();
    }
    test_guest_file_dirty_neon_and_chunked(pg);
    test_romfs_memo_and_save_hw();

#if defined(__aarch64__)
    if (do_bench && !W45_TSAN) {
        run_benchmarks(kgate, pg);
    }
#else
    (void)do_bench;
    (void)kgate;
#endif

    int checks = atomic_load(&g_checks);
    int fails = atomic_load(&g_fails);
    printf("t_w45_a20_fastgate_guestfile_romfs: %d/%d checks passed%s\n",
           checks - fails, checks, W45_TSAN ? " [TSan]" : "");
    return fails ? 1 : 0;
}
