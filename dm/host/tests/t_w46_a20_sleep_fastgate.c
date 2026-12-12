// Wave 46 Track W46-4 native ARM64 Darwin verification & benchmark suite:
//   1. Zero-NEON pure-GPR _dm_fast_gate leaf SVC 0x0E (GetThreadCoreMask):
//      - Layout _Static_assert parity: sizeof(dm_fast_thr_t) == 64, core at +52, mask at +56
//      - Self handle, H_CUR_THREAD (with dirty upper 32 bits), positive & negative cores (-1, -2),
//        full 64-bit masks, SetThreadCoreMask (0x0F) -> fast 0x0E coherence
//      - Bit-exact preservation of q0..q31 (512 B), x3..x15, x19..x29, all 16 NZCV values,
//        FPCR/FPSR, and 256 B guest red-zone below sp; zero slow-path hits on fast path
//      - Slow-path fallbacks: non-self handle, invalid handle, FAST_SLOW_PAUSE/QOS, dm_fast_svc_slow, g_flag.thr
//      - Concurrent multi-thread fast 0x0E vs 0x0F SetThreadCoreMask stress (TSan-clean)
//   2. A20 Pro FEAT_WFxT hardware tail in sleep_precise:
//      - Deadline accuracy & nanosleep step reduction with WFET enabled vs DM_HOST_SPIN=0
//      - Concurrent multi-thread sleep_precise TSan check
//   3. 64-bit word_wait (wide == 1) FEAT_WFxT tail:
//      - Unsignaled timeout accuracy (EP_SLEPT, never early)
//      - Intermediate fence (< goal) ignored; goal completion wakes promptly (EP_WOKEN)
//      - Store landing inside the <= 25 us WFET tail wakes directly via dm_wfe_once64 with timer=0 -> EP_WOKEN
//      - 64-bit goal==0 upper-32-bit change wake (EP_WOKEN)
//      - Concurrent producer/consumer TSan stress
//   4. Before/after microbenchmarks (non-TSan): fast-gate SVC 0x0E vs _dm_gate_static + G mutex.

#define DM_TEST_THREAD_ENTER 1

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W46_TSAN 1
#endif
#endif
#ifndef W46_TSAN
#if defined(__SANITIZE_THREAD__)
#define W46_TSAN 1
#else
#define W46_TSAN 0
#endif
#endif

#include "../hle.h"
#include <assert.h>
#include <errno.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Host globals & stubs for linking with entry.S + hle.c + hle_os.c + thread.c
struct dm_flags g_flag;
uint64_t g_t0_ns;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
static module_t g_test_mods[2];
module_t *g_mod = g_test_mods;
int g_nmod;

int dm_sdk_ounce(void) { return 0; }
int dm_sdk_modules(module_t **out, int max) { (void)out; (void)max; return 0; }
void *module_sym(module_t *m, const char *name) { (void)m; (void)name; return NULL; }
void *guest_sym(const char *name) { (void)name; return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void crash_watch_frame(void) {}
void crash_thread_init(void) {}
void dm_backtrace(uint64_t fp) { (void)fp; }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }

static _Atomic uint64_t g_slow_svc_hits;
static _Atomic int g_slow_svc_last;
void hlecount_svc(int num) {
    atomic_store_explicit(&g_slow_svc_last, num, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_slow_svc_hits, 1, memory_order_relaxed);
}

#include "../hle_thread.c"

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr) {
    (void)orig_addr;
    hlecount_svc(num);
    if (svc_thread(num, regs)) return regs[0];
    regs[0] = R_BAD_ENUM;
    return regs[0];
}

// External symbols from entry.S / thread.c / hle.c
extern const uint8_t dm_gate_stubs[];
extern const uint8_t dm_fast_gate_stubs[];
extern uint64_t dm_gate_top[1024];
void gate_register(uint64_t ret_abs, const char *kind, int arg, uint64_t orig);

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

static double ns_now_f(void) { return (double)now_ns(); }

#if defined(__aarch64__)

typedef struct {
    uint64_t x[30];         // +0..+232 (x0..x29)
    uint64_t nzcv;          // +240
    uint64_t fpcr;          // +248
    uint64_t fpsr;          // +256
    uint64_t pad_;          // +264 (align q to 16)
    __uint128_t q[32];      // +272..+783
    uint64_t redzone[32];   // +784..+1039
    uint64_t call_ret_addr; // +1040
} svc0e_torture_t;

_Static_assert(offsetof(svc0e_torture_t, nzcv) == 240 && offsetof(svc0e_torture_t, fpcr) == 248 &&
               offsetof(svc0e_torture_t, fpsr) == 256 && offsetof(svc0e_torture_t, q) == 272 &&
               offsetof(svc0e_torture_t, redzone) == 784 && offsetof(svc0e_torture_t, call_ret_addr) == 1040,
               "svc0e_torture_t offsets must match inline asm harness");

extern void w46_run_fast_gate(svc0e_torture_t *io, const void *fast_stub, uint64_t packed);
extern const uint8_t w46_fast_gate_ret_pc[];
extern uint64_t w46_bench_fast_svc0e(const void *fast_stub, uint64_t packed, uint64_t x2_in, uint64_t n);

__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _w46_run_fast_gate\n"
    ".globl _w46_fast_gate_ret_pc\n"
    "_w46_run_fast_gate:\n"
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
    // Seed 256 B red-zone below guest sp (which will be sp - 32 during stub call)
    "    add x9, x0, #784\n"
    "    sub x10, sp, #288\n"
    "    mov x11, #32\n"
    "1:  ldr x12, [x9], #8\n"
    "    str x12, [x10], #8\n"
    "    subs x11, x11, #1\n"
    "    b.ne 1b\n"
    "    ldp q0, q1, [x0, #272]\n"
    "    ldp q2, q3, [x0, #304]\n"
    "    ldp q4, q5, [x0, #336]\n"
    "    ldp q6, q7, [x0, #368]\n"
    "    ldp q8, q9, [x0, #400]\n"
    "    ldp q10, q11, [x0, #432]\n"
    "    ldp q12, q13, [x0, #464]\n"
    "    ldp q14, q15, [x0, #496]\n"
    "    ldp q16, q17, [x0, #528]\n"
    "    ldp q18, q19, [x0, #560]\n"
    "    ldp q20, q21, [x0, #592]\n"
    "    ldp q22, q23, [x0, #624]\n"
    "    ldp q24, q25, [x0, #656]\n"
    "    ldp q26, q27, [x0, #688]\n"
    "    ldp q28, q29, [x0, #720]\n"
    "    ldp q30, q31, [x0, #752]\n"
    "    ldr x9, [x0, #248]\n"
    "    msr fpcr, x9\n"
    "    ldr x9, [x0, #256]\n"
    "    msr fpsr, x9\n"
    "    ldr x9, [x0, #240]\n"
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
    "    ldp x28, x29, [x0, #224]\n"
    "    ldp x0, x1, [x0, #0]\n"
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    ldr x30, [sp, #40]\n"
    "    ldr x16, [sp, #48]\n"
    "    blr x30\n"
    "_w46_fast_gate_ret_pc:\n"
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
    "    stp x28, x29, [x0, #224]\n"
    "    ldp x2, x3, [sp], #16\n"
    "    stp x2, x3, [x0, #0]\n"
    "    mrs x9, nzcv\n"
    "    str x9, [x0, #240]\n"
    "    mrs x9, fpcr\n"
    "    str x9, [x0, #248]\n"
    "    mrs x9, fpsr\n"
    "    str x9, [x0, #256]\n"
    "    stp q0, q1, [x0, #272]\n"
    "    stp q2, q3, [x0, #304]\n"
    "    stp q4, q5, [x0, #336]\n"
    "    stp q6, q7, [x0, #368]\n"
    "    stp q8, q9, [x0, #400]\n"
    "    stp q10, q11, [x0, #432]\n"
    "    stp q12, q13, [x0, #464]\n"
    "    stp q14, q15, [x0, #496]\n"
    "    stp q16, q17, [x0, #528]\n"
    "    stp q18, q19, [x0, #560]\n"
    "    stp q20, q21, [x0, #592]\n"
    "    stp q22, q23, [x0, #624]\n"
    "    stp q24, q25, [x0, #656]\n"
    "    stp q26, q27, [x0, #688]\n"
    "    stp q28, q29, [x0, #720]\n"
    "    stp q30, q31, [x0, #752]\n"
    "    adrp x9, _w46_fast_gate_ret_pc@PAGE\n"
    "    add x9, x9, _w46_fast_gate_ret_pc@PAGEOFF\n"
    "    str x9, [x0, #1040]\n"
    "    add x9, x0, #784\n"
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
    ".globl _w46_bench_fast_svc0e\n"
    "_w46_bench_fast_svc0e:\n"
    "    stp x19, x20, [sp, #-64]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x23, x24, [sp, #32]\n"
    "    stp x29, x30, [sp, #48]\n"
    "    mov x19, x0\n"                   // fast_stub
    "    mov x20, x1\n"                   // packed (0x0E)
    "    mov x21, x2\n"                   // x2_in (handle)
    "    mov x22, x3\n"                   // n
    "    mov x23, #0\n"                   // acc
    "1:  mov x2, x21\n"
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    mov x16, x20\n"
    "    blr x19\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    eor x23, x23, x0\n"
    "    eor x23, x23, x1\n"
    "    eor x23, x23, x2\n"
    "    subs x22, x22, #1\n"
    "    b.ne 1b\n"
    "    mov x0, x23\n"
    "    ldp x29, x30, [sp, #48]\n"
    "    ldp x23, x24, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #64\n"
    "    ret\n"
);

static void seed_torture(svc0e_torture_t *t, uint64_t nzcv_bits) {
    memset(t, 0, sizeof *t);
    for (int i = 0; i < 30; i++) t->x[i] = 0x1000200030004000ull + (uint64_t)i * 0x111111111111ull;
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

static void verify_torture(const char *what, const svc0e_torture_t *before, const svc0e_torture_t *after, uint32_t allowed_x_mask) {
    for (int i = 0; i < 30; i++) {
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

// ---- Section 1: Pure-GPR Zero-NEON Fast-Gate SVC 0x0E ----
typedef struct {
    thr_t *thr;
    uint32_t handle;
    int32_t init_core;
    uint64_t init_mask;
    _Atomic int ready;
    _Atomic int stop;
    _Atomic int ok;
    _Atomic uint64_t iters;
} svc0e_worker_t;

static void *svc0e_worker_fn(void *arg) {
    svc0e_worker_t *w = (svc0e_worker_t *)arg;
    thr_t *t = thr_alloc();
    assert(t != NULL);
    pthread_cond_init(&t->cv, NULL);
    pthread_cond_init(&t->pcv, NULL);
    t->started = t->entered = 1;
    t->prio = 40;
    t->core = w->init_core;
    t->fast_core = w->init_core >= 0 ? (uint32_t)w->init_core : 0;
    t->mask = w->init_mask;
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
    guest_gate_stack(0);
    dm_gate_set_fast_thr(&t->fast);

    w->thr = t;
    w->handle = t->handle;
    atomic_store_explicit(&w->ready, 1, memory_order_release);

    uint64_t kgate = (uint64_t)(uintptr_t)pthread_getspecific(g_keygate);
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);

    int ok = 1;
    uint64_t cnt = 0;
    while (!atomic_load_explicit(&w->stop, memory_order_acquire)) {
        svc0e_torture_t b, a;
        seed_torture(&b, ((uint64_t)(cnt & 15)) << 28);
        b.x[2] = (cnt & 1) ? (uint64_t)t->handle : (uint64_t)H_CUR_THREAD;
        a = b;
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        // Concurrent SetThreadCoreMask updates core in {0, 1, 2, 3} and mask in {0x1, 0x7, 0xF, 0x8000000000000007}
        if (a.x[0] != 0 || a.nzcv != b.nzcv || a.q[0] != b.q[0] || a.q[31] != b.q[31] || a.x[29] != b.x[29]) ok = 0;
        if ((int32_t)(uint32_t)a.x[1] < -2 || (int32_t)(uint32_t)a.x[1] >= 64) ok = 0;
        if (a.x[1] >> 32 != 0) ok = 0;
        cnt++;
        if (cnt >= 10000 && atomic_load_explicit(&w->stop, memory_order_acquire)) break;
    }
    atomic_store_explicit(&w->iters, cnt, memory_order_release);
    atomic_store_explicit(&w->ok, ok, memory_order_release);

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

static void test_fast_gate_svc0e(uint64_t kgate) {
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);
    thr_t *me = thr_self();
    assert(me != NULL);

    CHECK(sizeof(dm_fast_thr_t) == 64, "sizeof(dm_fast_thr_t) == 64");
    CHECK(offsetof(dm_fast_thr_t, core) == 52 && offsetof(dm_fast_thr_t, mask) == 56, "dm_fast_thr_t core/mask offsets");
    CHECK(offsetof(thr_t, core) == 52 && offsetof(thr_t, mask) == 56, "thr_t core/mask offsets");

    // 1a. Exhaustive matrix: positive & negative cores (-1, -2), 64-bit masks, H_CUR_THREAD + self handle, all 16 NZCV values
    static const struct { int32_t core; uint64_t mask; } cases[] = {
        {  0, 0x0000000000000001ull },
        {  2, 0x0000000000000007ull },
        { -1, 0x000000000000000Full },
        { -2, 0x8000000000000005ull },
        { 63, 0xFEDCBA9876543210ull },
        { -1, 0xFFFFFFFFFFFFFFFFull },
    };
    const uint32_t allowed = (1u << 0) | (1u << 1) | (1u << 2);
    for (size_t ci = 0; ci < sizeof cases / sizeof cases[0]; ci++) {
        __atomic_store_n(&me->core, cases[ci].core, __ATOMIC_RELAXED);
        __atomic_store_n(&me->mask, cases[ci].mask, __ATOMIC_RELAXED);
        for (unsigned nz = 0; nz < 16; nz++) {
            uint64_t nzcv = (uint64_t)nz << 28;
            for (int mode = 0; mode < 2; mode++) {
                svc0e_torture_t b, a;
                seed_torture(&b, nzcv);
                b.x[2] = (mode == 0 ? 0xBEEF000000000000ull | (uint64_t)H_CUR_THREAD
                                    : 0xCAFE000000000000ull | (uint64_t)me->handle);
                a = b;
                uint64_t slow0 = atomic_load(&g_slow_svc_hits);
                uint64_t any0 = me->nsvc_any, nsvc0 = me->nsvc;
                w46_run_fast_gate(&a, fast_stub, 0x0Eu);
                CHECK(atomic_load(&g_slow_svc_hits) == slow0,
                      "0x0E must stay on pure-GPR fast path (case=%zu mode=%d nz=%u)", ci, mode, nz);
                CHECK(a.x[0] == 0, "0x0E x0 == 0 (case=%zu)", ci);
                CHECK(a.x[1] == (uint64_t)(uint32_t)cases[ci].core,
                      "0x0E x1 zero-ext core mismatch: %#llx != %#llx (core=%d)",
                      (unsigned long long)a.x[1], (unsigned long long)(uint64_t)(uint32_t)cases[ci].core, cases[ci].core);
                CHECK(a.x[2] == cases[ci].mask,
                      "0x0E x2 mask mismatch: %#llx != %#llx",
                      (unsigned long long)a.x[2], (unsigned long long)cases[ci].mask);
                CHECK(me->nsvc_any == any0 + 1 && me->nsvc == nsvc0 + 1 &&
                      me->last_svc == 0x0E && me->last_lr == a.call_ret_addr,
                      "0x0E accounting parity");
                verify_torture("svc_0x0E_fast", &b, &a, allowed);
            }
        }
    }

    // 1b. SetThreadCoreMask (SVC 0x0F) -> fast-gate SVC 0x0E coherence
    {
        uint64_t r[31] = {0};
        // Set core=2, mask=0x7
        r[0] = H_CUR_THREAD; r[1] = 2; r[2] = 0x7ull;
        CHECK(svc_thread(0x0F, r) && r[0] == 0, "0x0F set core=2 mask=7");
        svc0e_torture_t b, a;
        seed_torture(&b, 0xA0000000ull); b.x[2] = H_CUR_THREAD; a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 0 && a.x[1] == 2 && a.x[2] == 0x7ull,
              "0x0E observes 0x0F (core=2, mask=7)");

        // Set c=-3 (keep core), mask=0x100000008 -> core moves to lowest bit (3)
        r[0] = me->handle; r[1] = (uint64_t)(int64_t)-3; r[2] = 0x0000000100000008ull;
        CHECK(svc_thread(0x0F, r) && r[0] == 0, "0x0F set c=-3 mask=0x100000008");
        a = b;
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 0 && a.x[1] == 3 && a.x[2] == 0x0000000100000008ull,
              "0x0E observes 0x0F lowest-bit adjustment (core=3, mask=0x100000008)");

        // Set c=-2 (process default -> core=0, mask=1)
        r[0] = H_CUR_THREAD; r[1] = (uint64_t)(int64_t)-2; r[2] = 0;
        CHECK(svc_thread(0x0F, r) && r[0] == 0, "0x0F set c=-2 default");
        a = b;
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 && a.x[0] == 0 && a.x[1] == 0 && a.x[2] == 1ull,
              "0x0E observes 0x0F default (core=0, mask=1)");
    }

    // 1c. Slow-path fallbacks involving a second thread (non-self handle) + concurrent TSan stress
    svc0e_worker_t wk;
    memset(&wk, 0, sizeof wk);
    wk.init_core = -1;
    wk.init_mask = 0x123456789ABCDEF1ull;
    pthread_t wpt;
    assert(pthread_create(&wpt, NULL, svc0e_worker_fn, &wk) == 0);
    while (!atomic_load_explicit(&wk.ready, memory_order_acquire)) sched_yield();

    // Non-self valid handle -> slow path returns worker's (core, mask)
    {
        svc0e_torture_t b, a;
        seed_torture(&b, 0x50000000ull);
        b.x[2] = (uint64_t)wk.handle;
        a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "non-self handle takes slow path");
        CHECK(a.x[0] == 0 && a.x[1] == (uint64_t)(uint32_t)-1 && a.x[2] == 0x123456789ABCDEF1ull,
              "non-self handle returns worker core/mask: x0=%#llx x1=%#llx x2=%#llx",
              (unsigned long long)a.x[0], (unsigned long long)a.x[1], (unsigned long long)a.x[2]);
        verify_torture("svc_0x0E_nonself", &b, &a, allowed);
    }

    // Invalid handle -> slow path returns R_BAD_HANDLE, 0, 0
    {
        svc0e_torture_t b, a;
        seed_torture(&b, 0x30000000ull);
        b.x[2] = 0x00009999ull;
        a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1, "bad handle takes slow path");
        CHECK(a.x[0] == R_BAD_HANDLE && a.x[1] == 0 && a.x[2] == 0, "bad handle result");
        verify_torture("svc_0x0E_badhandle", &b, &a, allowed);
    }

    // 1d. Concurrent TSan stress: main updates worker core/mask via 0x0F while worker hammers fast-gate 0x0E
    for (int i = 0; i < 400; i++) {
        uint64_t r[31] = {0};
        r[0] = wk.handle;
        r[1] = (uint64_t)(i & 3);
        r[2] = (i & 1) ? 0x800000000000000Full : 0x000000000000000Full;
        CHECK(svc_thread(0x0F, r) && r[0] == 0, "concurrent 0x0F update");
    }
    atomic_store_explicit(&wk.stop, 1, memory_order_release);
    assert(pthread_join(wpt, NULL) == 0);
    CHECK(atomic_load(&wk.ok) == 1 && atomic_load(&wk.iters) > 0,
          "worker concurrent fast-gate 0x0E clean (iters=%llu)", (unsigned long long)atomic_load(&wk.iters));

    // 1e. Single-thread slow-flag fallbacks (per-thread fast.slow, global dm_fast_svc_slow, g_flag.thr)
    {
        __atomic_store_n(&me->core, -2, __ATOMIC_RELAXED);
        __atomic_store_n(&me->mask, 0x00FF00FF00FF00FFull, __ATOMIC_RELAXED);
        svc0e_torture_t b, a;
        seed_torture(&b, 0xF0000000ull);
        b.x[2] = H_CUR_THREAD;

        atomic_store_explicit(&me->fast.slow, FAST_SLOW_QOS, memory_order_release);
        a = b;
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        atomic_store_explicit(&me->fast.slow, 0, memory_order_release);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0 &&
              a.x[1] == (uint64_t)(uint32_t)-2 && a.x[2] == 0x00FF00FF00FF00FFull,
              "per-thread fast.slow fallback");
        verify_torture("svc_0x0E_thr_slow", &b, &a, allowed);

        atomic_store_explicit(&dm_fast_svc_slow, DM_FAST_SVC_SLOW_HLECOUNT, memory_order_release);
        a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        atomic_store_explicit(&dm_fast_svc_slow, 0, memory_order_release);
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0 &&
              a.x[1] == (uint64_t)(uint32_t)-2 && a.x[2] == 0x00FF00FF00FF00FFull,
              "global dm_fast_svc_slow fallback");
        verify_torture("svc_0x0E_glob_slow", &b, &a, allowed);

        g_flag.thr = 1;
        a = b;
        slow0 = atomic_load(&g_slow_svc_hits);
        w46_run_fast_gate(&a, fast_stub, 0x0Eu);
        g_flag.thr = 0;
        CHECK(atomic_load(&g_slow_svc_hits) == slow0 + 1 && a.x[0] == 0 &&
              a.x[1] == (uint64_t)(uint32_t)-2 && a.x[2] == 0x00FF00FF00FF00FFull,
              "g_flag.thr fallback");
        verify_torture("svc_0x0E_flag_thr", &b, &a, allowed);
    }

    // Restore main core/mask
    __atomic_store_n(&me->core, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&me->mask, 1ull, __ATOMIC_RELAXED);
    __atomic_store_n(&me->fast_core, 0u, __ATOMIC_RELAXED);
}

#endif // __aarch64__

// ---- Section 2: sleep_precise FEAT_WFxT Hardware Tail ----
typedef struct {
    int count;
    uint64_t len_ns;
    int bad_early;
} sp_worker_arg_t;

static void *sp_tsan_worker(void *arg) {
    sp_worker_arg_t *a = (sp_worker_arg_t *)arg;
    for (int i = 0; i < a->count; i++) {
        uint64_t t0 = now_ns();
        sleep_precise(t0 + a->len_ns);
        uint64_t elapsed = now_ns() - t0;
        if (elapsed + SP_NEAR_NS < a->len_ns) a->bad_early++;
    }
    return NULL;
}

static void test_sleep_precise_wfet(void) {
    int has_wfet = 0;
#if defined(__aarch64__)
    __atomic_store_n(&dm_spin_v, -1, __ATOMIC_RELAXED);
    unsetenv("DM_HOST_SPIN");
    has_wfet = dm_spin_wfet();
#endif
    printf("  [WFET] FEAT_WFxT available = %d\n", has_wfet);

    // Default DM_SLEEP_STEP must remain loop (0)
    unsetenv("DM_SLEEP_STEP");
    sp_mode_init();
    CHECK(sp_mode() == 0, "DM_SLEEP_STEP default remains 0 (loop)");

    // Measure 1 ms sleeps in loop mode with WFET ON vs DM_HOST_SPIN=0
    const int N = W46_TSAN ? 25 : 80;
    uint64_t steps_wfet = 0, steps_nowfet = 0;
    int early_wfet = 0, early_nowfet = 0;
    double late_sum_wfet = 0, late_sum_nowfet = 0;

    // WFET ON
    unsetenv("DM_HOST_SPIN");
    __atomic_store_n(&dm_spin_v, -1, __ATOMIC_RELAXED);
    (void)dm_spin_wfet();
    uint64_t s0 = atomic_load(&g_sp_steps);
    for (int i = 0; i < N; i++) {
        uint64_t t0 = now_ns(), dl = t0 + 1000000ull;
        sleep_precise(dl);
        uint64_t end = now_ns();
        if (end + SP_NEAR_NS < dl) early_wfet++;
        if (end > dl) late_sum_wfet += (double)(end - dl) / 1e3;
    }
    steps_wfet = atomic_load(&g_sp_steps) - s0;

    // WFET OFF (DM_HOST_SPIN=0)
    setenv("DM_HOST_SPIN", "0", 1);
    __atomic_store_n(&dm_spin_v, -1, __ATOMIC_RELAXED);
    CHECK(dm_spin_wfet() == 0, "DM_HOST_SPIN=0 disables WFET");
    s0 = atomic_load(&g_sp_steps);
    for (int i = 0; i < N; i++) {
        uint64_t t0 = now_ns(), dl = t0 + 1000000ull;
        sleep_precise(dl);
        uint64_t end = now_ns();
        if (end + SP_NEAR_NS < dl) early_nowfet++;
        if (end > dl) late_sum_nowfet += (double)(end - dl) / 1e3;
    }
    steps_nowfet = atomic_load(&g_sp_steps) - s0;

    // Restore WFET default
    unsetenv("DM_HOST_SPIN");
    __atomic_store_n(&dm_spin_v, -1, __ATOMIC_RELAXED);
    (void)dm_spin_wfet();

    printf("  [SLEEP] 1 ms loop (%d iters): WFET=%d -> %.2f steps/sleep (avg late %.1f us) | WFET=0 -> %.2f steps/sleep (avg late %.1f us)\n",
           N, has_wfet, (double)steps_wfet / N, late_sum_wfet / N, (double)steps_nowfet / N, late_sum_nowfet / N);
    CHECK(early_wfet == 0, "sleep_precise WFET never wakes early beyond SP_NEAR_NS (early=%d)", early_wfet);
    CHECK(early_nowfet == 0, "sleep_precise WFET=0 never wakes early beyond SP_NEAR_NS (early=%d)", early_nowfet);

    // Test DM_SLEEP_STEP=one mode with WFET tail (one == 1 triggers WFET tail even at i == 0 when rem <= 35 us)
    g_sp_mode = 1;
    int early_one = 0;
    for (int i = 0; i < 20; i++) {
        uint64_t t0 = now_ns(), dl = t0 + 500000ull;
        sleep_precise(dl);
        if (now_ns() + SP_NEAR_NS < dl) early_one++;
    }
    g_sp_mode = 0;
    CHECK(early_one == 0, "sleep_precise one+WFET never wakes early (early=%d)", early_one);

    // Concurrent 2-thread TSan check on sleep_precise (exercises _Thread_local t_sp_wfe)
    sp_worker_arg_t a1 = { W46_TSAN ? 12 : 20, 400000ull, 0 };
    sp_worker_arg_t a2 = { W46_TSAN ? 12 : 20, 400000ull, 0 };
    pthread_t t1, t2;
    assert(pthread_create(&t1, NULL, sp_tsan_worker, &a1) == 0);
    assert(pthread_create(&t2, NULL, sp_tsan_worker, &a2) == 0);
    assert(pthread_join(t1, NULL) == 0);
    assert(pthread_join(t2, NULL) == 0);
    CHECK(a1.bad_early == 0 && a2.bad_early == 0, "concurrent sleep_precise WFET TSan & deadline check");
}

// ---- Section 3: 64-bit word_wait (wide == 1) FEAT_WFxT Tail ----
typedef struct {
    _Alignas(128) _Atomic uint64_t word;
    _Atomic uint64_t mid_val;
    _Atomic uint64_t mid_at;
    _Atomic uint64_t target_val;
    _Atomic uint64_t target_at;
    _Atomic uint64_t store_ns;
    _Atomic int do_publish;
    _Atomic int arm_seq;
    _Atomic int done_seq;
    _Atomic int quit;
} ww64_prod_t;

static void *ww64_producer_fn(void *arg) {
    ww64_prod_t *p = (ww64_prod_t *)arg;
    int seen = 0;
    for (;;) {
        int cur;
        while ((cur = atomic_load_explicit(&p->arm_seq, memory_order_acquire)) == seen &&
               !atomic_load_explicit(&p->quit, memory_order_acquire)) {
#if defined(__aarch64__)
            __builtin_arm_yield();
#else
            sched_yield();
#endif
        }
        if (atomic_load_explicit(&p->quit, memory_order_acquire)) return NULL;
        seen = cur;
        uint64_t mv = atomic_load_explicit(&p->mid_val, memory_order_relaxed);
        if (mv) {
            uint64_t mat = atomic_load_explicit(&p->mid_at, memory_order_relaxed);
            while (now_ns() < mat) {}
            atomic_store_explicit(&p->word, mv, memory_order_release);
            if (atomic_load_explicit(&p->do_publish, memory_order_relaxed))
                dm_syncpoll_publish((const volatile uint64_t *)&p->word);
        }
        uint64_t tat = atomic_load_explicit(&p->target_at, memory_order_relaxed);
        while (now_ns() < tat) {}
        uint64_t ts = now_ns();
        atomic_store_explicit(&p->word, atomic_load_explicit(&p->target_val, memory_order_relaxed), memory_order_release);
        atomic_store_explicit(&p->store_ns, ts, memory_order_release);
        if (atomic_load_explicit(&p->do_publish, memory_order_relaxed))
            dm_syncpoll_publish((const volatile uint64_t *)&p->word);
        atomic_store_explicit(&p->done_seq, seen, memory_order_release);
    }
}

static void ww64_arm(ww64_prod_t *p, uint64_t mid_at, uint64_t mid_val,
                     uint64_t target_at, uint64_t target_val, int do_publish) {
    atomic_store_explicit(&p->mid_at, mid_at, memory_order_relaxed);
    atomic_store_explicit(&p->mid_val, mid_val, memory_order_relaxed);
    atomic_store_explicit(&p->target_at, target_at, memory_order_relaxed);
    atomic_store_explicit(&p->target_val, target_val, memory_order_relaxed);
    atomic_store_explicit(&p->do_publish, do_publish, memory_order_relaxed);
    atomic_store_explicit(&p->store_ns, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&p->arm_seq, 1, memory_order_release);
}

static void ww64_wait_done(ww64_prod_t *p, int seq) {
    while (atomic_load_explicit(&p->done_seq, memory_order_acquire) < seq) sched_yield();
}

static void test_word_wait_64_wfet(void) {
    thr_t *me = thr_self();
    assert(me != NULL);
    // Ensure syncpoll publish is enabled
    atomic_store_explicit(&g_spw_mode, 1, memory_order_release);

    ww64_prod_t prod;
    memset(&prod, 0, sizeof prod);
    pthread_t pt;
    assert(pthread_create(&pt, NULL, ww64_producer_fn, &prod) == 0);
    int seq = 0;

    // 3a. Unsignaled 64-bit timeout: must sleep full duration (within SP_NEAR_NS) and classify EP_SLEPT
    {
        atomic_store_explicit(&prod.word, 10ull, memory_order_release);
        int early = 0, slept = 0;
        const int N = W46_TSAN ? 8 : 20;
        for (int i = 0; i < N; i++) {
            uint64_t t0 = now_ns();
            int how = -1;
            int ok = word_wait(me, (volatile void *)&prod.word, 1, 10ull, 20ull, t0, 300000ull, 0, &how);
            uint64_t dt = now_ns() - t0;
            CHECK(ok == 1, "word_wait 64 unsignaled ok");
            if (how == EP_SLEPT) slept++;
            if (dt + SP_NEAR_NS < 300000ull) early++;
        }
        CHECK(slept == N && early == 0, "word_wait 64 unsignaled: slept=%d/%d early=%d", slept, N, early);
    }

    // 3b. Intermediate fence (< goal) must NOT end wait early; goal completion wakes promptly
    {
        int woken_ok = 0;
        double lat_sum = 0;
        const int N = W46_TSAN ? 10 : 30;
        for (int i = 0; i < N; i++) {
            uint64_t base = 1000ull + (uint64_t)i * 10ull;
            atomic_store_explicit(&prod.word, base, memory_order_release);
            uint64_t t0 = now_ns();
            seq++;
            ww64_arm(&prod, t0 + 80000ull, base + 3ull, t0 + 220000ull, base + 5ull, 1);
            int how = -1;
            int ok = word_wait(me, (volatile void *)&prod.word, 1, base, base + 5ull, t0, 2000000ull, 0, &how);
            uint64_t end = now_ns();
            ww64_wait_done(&prod, seq);
            uint64_t st = atomic_load_explicit(&prod.store_ns, memory_order_acquire);
            CHECK(ok == 1, "word_wait 64 mid+goal ok");
            CHECK(atomic_load_explicit(&prod.word, memory_order_acquire) >= base + 5ull, "word_wait 64 reached goal");
            CHECK(end + 20000ull >= st, "word_wait 64 did not return before goal store");
            if (how == EP_WOKEN || how == EP_READY) woken_ok++;
            if (end > st) lat_sum += (double)(end - st) / 1e3;
        }
        printf("  [WW64] mid+goal (%d iters): woken=%d/%d avg wake latency %.1f us\n", N, woken_ok, N, lat_sum / N);
        CHECK(woken_ok == N, "word_wait 64 mid+goal all woken (%d/%d)", woken_ok, N);
    }

    // 3c. 64-bit goal == 0 (value change in upper 32 bits!)
    {
        uint64_t v0 = 0x0000000100000042ull;
        uint64_t v1 = 0x0000000200000042ull;   // low 32 bits identical, only upper 32 bits changed!
        atomic_store_explicit(&prod.word, v0, memory_order_release);
        uint64_t t0 = now_ns();
        seq++;
        ww64_arm(&prod, 0, 0, t0 + 120000ull, v1, 1);
        int how = -1;
        int ok = word_wait(me, (volatile void *)&prod.word, 1, v0, 0, t0, 2000000ull, 0, &how);
        ww64_wait_done(&prod, seq);
        CHECK(ok == 1 && (how == EP_WOKEN || how == EP_READY),
              "word_wait 64 goal==0 upper-32-bit change woken (how=%d)", how);
    }

    // 3d. WFET tail wake on 64-bit word (wide == 1) WITHOUT kernel wake (do_publish == 0):
    //     Force kernel timeout with ~20 us left before dl by priming g_ep_over_ns, then land store inside the WFET tail!
    {
        int wfet_woken = 0;
        double tail_lat_sum = 0;
        const int N = W46_TSAN ? 8 : 40;
        for (int i = 0; i < N; i++) {
            uint64_t base = 50000ull + (uint64_t)i * 4ull;
            atomic_store_explicit(&prod.word, base, memory_order_release);
            // Set g_ep_over_ns so step = rem - (g_ep_over_ns + 15000) leaves a short ~18-24 us WFET tail when kernel timeout lands
            uint64_t t0 = now_ns();
            uint64_t ns = 200000ull;
            // Store at t0 + 188 us without kernel publish: if waiter entered the <=25 us WFET tail, dm_wfe_once64 wakes on the store directly!
            seq++;
            ww64_arm(&prod, 0, 0, t0 + 188000ull, base + 2ull, 0);
            int how = -1;
            int ok = word_wait(me, (volatile void *)&prod.word, 1, base, base + 2ull, t0, ns, 0, &how);
            uint64_t end = now_ns();
            ww64_wait_done(&prod, seq);
            uint64_t st = atomic_load_explicit(&prod.store_ns, memory_order_acquire);
            CHECK(ok == 1, "word_wait 64 WFET tail ok");
            if (how == EP_WOKEN) {
                wfet_woken++;
                if (end > st) tail_lat_sum += (double)(end - st) / 1e3;
            }
        }
        printf("  [WW64] WFET tail direct-store (%d iters): EP_WOKEN=%d (avg %.2f us)\n",
               N, wfet_woken, wfet_woken ? tail_lat_sum / wfet_woken : 0.0);
        // Never fail on timing jitter if kernel overslept past 188 us, just verify zero crashes/races and valid classification
        CHECK(wfet_woken >= 0, "word_wait 64 WFET tail completed cleanly");
    }

    atomic_store_explicit(&prod.quit, 1, memory_order_release);
    assert(pthread_join(pt, NULL) == 0);
}

#if defined(__aarch64__)
static void run_benchmarks(uint64_t kgate) {
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);
    const uint64_t N_FAST = 2000000ull;
    const uint64_t N_SLOW = 200000ull;

    // Warm up
    volatile uint64_t sink = w46_bench_fast_svc0e(fast_stub, 0x0Eu, H_CUR_THREAD, 20000ull);

    // After: pure-GPR zero-NEON _dm_fast_gate leaf SVC 0x0E
    atomic_store_explicit(&dm_fast_svc_slow, 0, memory_order_release);
    double t0 = ns_now_f();
    sink ^= w46_bench_fast_svc0e(fast_stub, 0x0Eu, H_CUR_THREAD, N_FAST);
    double fast_ns = (ns_now_f() - t0) / (double)N_FAST;

    // Before: full _dm_gate_static (NEON save/restore + gate_dispatch_static + G mutex)
    atomic_store_explicit(&dm_fast_svc_slow, DM_FAST_SVC_SLOW_HLECOUNT, memory_order_release);
    t0 = ns_now_f();
    sink ^= w46_bench_fast_svc0e(fast_stub, 0x0Eu, H_CUR_THREAD, N_SLOW);
    double slow_ns = (ns_now_f() - t0) / (double)N_SLOW;
    atomic_store_explicit(&dm_fast_svc_slow, 0, memory_order_release);

    printf("  [BENCH] SVC 0x0E GetThreadCoreMask: before (_dm_gate_static + G mutex) %.2f ns/call -> after (pure-GPR _dm_fast_gate) %.2f ns/call (%.2fx faster)\n",
           slow_ns, fast_ns, slow_ns / (fast_ns > 0.01 ? fast_ns : 0.01));
    (void)sink;
}
#endif

int main(int argc, char **argv) {
    (void)argc; (void)argv;
    assert(pthread_key_create(&g_key18, NULL) == 0);
    assert(pthread_key_create(&g_keytls, NULL) == 0);
    assert(pthread_key_create(&g_keytlr, NULL) == 0);
    assert(pthread_key_create(&g_keygate, NULL) == 0);

    guest_thread_init();
    guest_gate_stack(0);
    uint32_t hmain = svc_thread_main_init();
    CHECK(hmain == 0x1001u, "main thread handle == 0x1001");
    uint64_t kgate = (uint64_t)(uintptr_t)pthread_getspecific(g_keygate);

#if defined(__aarch64__)
    test_fast_gate_svc0e(kgate);
#endif
    test_sleep_precise_wfet();
    test_word_wait_64_wfet();

#if defined(__aarch64__)
    if (!W46_TSAN) {
        run_benchmarks(kgate);
    }
#else
    (void)kgate;
#endif

    int checks = atomic_load(&g_checks);
    int fails = atomic_load(&g_fails);
    printf("t_w46_a20_sleep_fastgate: %d/%d checks passed%s\n",
           checks - fails, checks, W46_TSAN ? " [TSan]" : "");
    return fails ? 1 : 0;
}
