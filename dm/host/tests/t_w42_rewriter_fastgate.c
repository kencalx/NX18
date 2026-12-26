// Wave 42 Track W42-2 native ARM64 Darwin verification + microbenchmark:
//   - Page-aligned stub geometry (_dm_gate_stubs 16 KiB aligned, _dm_fast_gate_stubs +0x4000, _dm_fast_cntfrq +0x8000, _dm_fast_cntpct +0x8004)
//   - _dm_fast_cntfrq cold init + cached fast path (Switch 1 19.2 MHz, Switch 2 31.25 MHz, dm_clock_reads untouched)
//   - _dm_fast_cntpct fast path + slow path (Switch 1 & Switch 2 bit-exact vs guest_ticks(), exact umulh /625 check,
//     dm_clock_reads single-count, guest_clock_freeze / thaw lag continuity, DM_DETCLOCK fallback)
//   - _dm_fast_gate zero-NEON OBS no-op leaf + _dm_gate_static fallback (active OBS modifying regs[2]/regs[16] & trashing NEON,
//     SVC 0x10 GetCurrentProcessorNumber without g_gate probe)
//   - Full-state register torture: x0..x28, q0..q31 (all 512 bytes), nzcv, fpcr, fpsr, and 256-byte guest red-zone preservation
//   - Microbenchmarks: classic _dm_gate vs fast timers/fast-gate ns/call, and 4-thread contended LL/SC vs CASAL throughput.
#include "../hle.h"
#include <assert.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Host globals / stubs for standalone link with entry.S + hle.c + hle_os.c + thread.c
struct dm_flags g_flag;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
static _Atomic int g_test_ounce;
int dm_sdk_ounce(void) { return atomic_load_explicit(&g_test_ounce, memory_order_relaxed); }
int dm_sdk_modules(module_t **out, int max) { (void)out; (void)max; return 0; }
void *module_sym(module_t *m, const char *name) { (void)m; (void)name; return NULL; }
void *guest_sym(const char *name) { (void)name; return NULL; }
void crash_watch_frame(void) {}
void dm_thread_returned(void) { abort(); }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
void dm_spin_wait(uint64_t r, uint64_t a) { (void)r; (void)a; }

static _Atomic uint64_t g_svc_enter_cnt, g_svc_leave_cnt, g_svc10_cnt;
static _Atomic uint32_t g_test_core_id = 3;
void thr_svc_enter(uint64_t *r, uint64_t pc) { (void)r; (void)pc; atomic_fetch_add(&g_svc_enter_cnt, 1); }
void thr_svc_leave(void) { atomic_fetch_add(&g_svc_leave_cnt, 1); }

#if defined(__aarch64__)
static void trash_all_neon(void) {
    __asm__ volatile(
        "movi v0.16b, #0xaa\n movi v1.16b, #0xbb\n movi v2.16b, #0xcc\n movi v3.16b, #0xdd\n"
        "movi v4.16b, #0x11\n movi v5.16b, #0x22\n movi v6.16b, #0x33\n movi v7.16b, #0x44\n"
        "movi v16.16b, #0x55\n movi v17.16b, #0x66\n movi v18.16b, #0x77\n movi v19.16b, #0x88\n"
        "movi v20.16b, #0x99\n movi v21.16b, #0xaa\n movi v22.16b, #0xbb\n movi v23.16b, #0xcc\n"
        "movi v24.16b, #0xdd\n movi v25.16b, #0xee\n movi v26.16b, #0x12\n movi v27.16b, #0x34\n"
        "movi v28.16b, #0x56\n movi v29.16b, #0x78\n movi v30.16b, #0x9a\n movi v31.16b, #0xbc\n"
        ::: "v0","v1","v2","v3","v4","v5","v6","v7",
            "v16","v17","v18","v19","v20","v21","v22","v23",
            "v24","v25","v26","v27","v28","v29","v30","v31");
}
#else
static void trash_all_neon(void) {}
#endif

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr) {
    (void)orig_addr;
    trash_all_neon();
    if (num == 0x10) {
        atomic_fetch_add(&g_svc10_cnt, 1);
        regs[0] = (uint64_t)atomic_load(&g_test_core_id);
        return regs[0];
    }
    regs[0] = 0x5E;
    return 0x5E;
}

// External symbols from entry.S / thread.c / hle.c / hle_os.c
extern const uint8_t dm_gate_stubs[];
extern const uint8_t dm_fast_gate_stubs[];
extern const uint8_t dm_fast_cntfrq[];
extern const uint8_t dm_fast_cntpct[];
extern uint64_t dm_gate_top[1024];
extern uint64_t *dm_gate_clk_ptr[1024];
extern _Atomic uint64_t dm_cntfrq_cached;
void dm_clock_fast_refresh(void);
void guest_gate_stack(int own_stack);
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

static int g_checks, g_fails;
#define CHECK(cond, ...) do { \
    g_checks++; \
    int ok_ = (cond); \
    if (!ok_) { g_fails++; fprintf(stderr, "FAIL: "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } \
} while (0)

#if defined(__aarch64__)

typedef struct {
    uint64_t x[29];         // +0..+224
    uint64_t nzcv;          // +232
    uint64_t fpcr;          // +240
    uint64_t fpsr;          // +248
    __uint128_t q[32];      // +256..+767
    uint64_t redzone[32];   // +768..+1023
    uint64_t ret_val;       // +1024
} gate_torture_t;

_Static_assert(offsetof(gate_torture_t, nzcv) == 232 && offsetof(gate_torture_t, fpcr) == 240 &&
               offsetof(gate_torture_t, fpsr) == 248 && offsetof(gate_torture_t, q) == 256 &&
               offsetof(gate_torture_t, redzone) == 768 && offsetof(gate_torture_t, ret_val) == 1024,
               "gate_torture_t offsets must match inline asm harness");

extern void run_fast_timer_torture(gate_torture_t *io, const void *entry, uint64_t kgate);
extern void run_fast_gate_torture(gate_torture_t *io, const void *fast_stub, uint64_t packed);
extern uint64_t bench_fast_timer_loop(const void *entry, uint64_t kgate, uint64_t n);
extern uint64_t bench_fast_gate_loop(const void *fast_stub, uint64_t packed, uint64_t n);
extern uint64_t bench_classic_gate_loop(const void *classic_stub, uint64_t n);
extern const uint8_t bench_classic_gate_ret[];
extern void cas_llsc_inc64(uint64_t *p, uint64_t n);
extern void cas_lse_inc64(uint64_t *p, uint64_t n);

__asm__(
    ".text\n"
    ".p2align 2\n"
    // void run_fast_timer_torture(gate_torture_t *io, const void *entry, uint64_t kgate)
    ".globl _run_fast_timer_torture\n"
    "_run_fast_timer_torture:\n"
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
    "    stp x0, x1, [sp, #0]\n"          // [sp+0]=io, [sp+8]=entry
    "    str x2, [sp, #16]\n"             // [sp+16]=kgate
    // Copy 256-byte redzone canary from io->redzone (+768) into [sp-288 .. sp-33] (strictly below patch stub's 32 B frame!)
    "    add x9, x0, #768\n"
    "    sub x10, sp, #288\n"
    "    mov x11, #32\n"
    "1:  ldr x12, [x9], #8\n"
    "    str x12, [x10], #8\n"
    "    subs x11, x11, #1\n"
    "    b.ne 1b\n"
    // Load q0..q31, fpcr, fpsr, nzcv, and x0..x17, x19..x28 from io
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
    // Exact fast timer patch-stub protocol:
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    ldr x16, [sp, #48]\n"            // kgate ([old_sp+16])
    "    ldr x17, [sp, #40]\n"            // entry ([old_sp+8])
    "    blr x17\n"                       // returns ticks/freq in x16
    "    str x16, [sp, #56]\n"            // stash ret_val at [old_sp+24]
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    // Capture post-call state into io without touching redzone [sp-288..sp-33]
    "    stp x0, x1, [sp, #-16]!\n"       // writes [sp-16..sp-1], inside patch stub 32B area
    "    ldr x0, [sp, #16]\n"             // io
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
    "    ldp x2, x3, [sp], #16\n"         // original post-call x0, x1; sp back to C frame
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
    "    ldr x9, [sp, #24]\n"
    "    str x9, [x0, #1024]\n"           // io->ret_val
    // Copy back 256-byte redzone [sp-288..sp-33] into io->redzone
    "    add x9, x0, #768\n"
    "    sub x10, sp, #288\n"
    "    mov x11, #32\n"
    "2:  ldr x12, [x10], #8\n"
    "    str x12, [x9], #8\n"
    "    subs x11, x11, #1\n"
    "    b.ne 2b\n"
    // Restore C callee-saved state and return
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
    // void run_fast_gate_torture(gate_torture_t *io, const void *fast_stub, uint64_t packed)
    ".globl _run_fast_gate_torture\n"
    "_run_fast_gate_torture:\n"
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
    "    stp x0, x1, [sp, #0]\n"          // [sp+0]=io, [sp+8]=fast_stub
    "    str x2, [sp, #16]\n"             // [sp+16]=packed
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
    // Exact fast-gate patch-stub protocol:
    "    stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    ldr x30, [sp, #40]\n"            // fast_stub ([old_sp+8])
    "    ldr x16, [sp, #48]\n"            // packed ([old_sp+16])
    "    blr x30\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    // Capture post-call state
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
    ".globl _bench_fast_timer_loop\n"
    "_bench_fast_timer_loop:\n"
    "    stp x19, x20, [sp, #-48]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x29, x30, [sp, #32]\n"
    "    mov x19, x0\n"                   // entry
    "    mov x20, x1\n"                   // kgate
    "    mov x21, x2\n"                   // n
    "    mov x22, #0\n"                   // acc
    "1:  stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    mov x16, x20\n"
    "    blr x19\n"
    "    eor x22, x22, x16\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    subs x21, x21, #1\n"
    "    b.ne 1b\n"
    "    mov x0, x22\n"
    "    ldp x29, x30, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #48\n"
    "    ret\n"

    ".p2align 2\n"
    ".globl _bench_fast_gate_loop\n"
    "_bench_fast_gate_loop:\n"
    "    stp x19, x20, [sp, #-48]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x29, x30, [sp, #32]\n"
    "    mov x19, x0\n"                   // fast_stub
    "    mov x20, x1\n"                   // packed
    "    mov x21, x2\n"                   // n
    "1:  stp x16, x17, [sp, #-32]!\n"
    "    stp x29, x30, [sp, #16]\n"
    "    mov x16, x20\n"
    "    blr x19\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    subs x21, x21, #1\n"
    "    b.ne 1b\n"
    "    mov x0, #0\n"
    "    ldp x29, x30, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #48\n"
    "    ret\n"

    ".p2align 2\n"
    ".globl _bench_classic_gate_loop\n"
    ".globl _bench_classic_gate_ret\n"
    "_bench_classic_gate_loop:\n"
    "    stp x19, x20, [sp, #-48]!\n"
    "    stp x21, x22, [sp, #16]\n"
    "    stp x29, x30, [sp, #32]\n"
    "    mov x19, x0\n"                   // classic_stub
    "    mov x20, x1\n"                   // n
    "    mov x21, #0\n"                   // acc
    "1:  stp x29, x30, [sp, #-16]!\n"
    "    blr x19\n"
    "_bench_classic_gate_ret:\n"
    "    ldp x29, x30, [sp], #16\n"
    "    eor x21, x21, x0\n"
    "    subs x20, x20, #1\n"
    "    b.ne 1b\n"
    "    mov x0, x21\n"
    "    ldp x29, x30, [sp, #32]\n"
    "    ldp x21, x22, [sp, #16]\n"
    "    ldp x19, x20, [sp], #48\n"
    "    ret\n"

    ".p2align 2\n"
    // Exact 5-word ARMv8.0 LL/SC CAS loop benchmark: increments *x0 x1 times
    ".globl _cas_llsc_inc64\n"
    "_cas_llsc_inc64:\n"
    "    cbz x1, 2f\n"
    "1:  ldr x2, [x0]\n"
    "    add x3, x2, #1\n"
    "3:  ldaxr x4, [x0]\n"
    "    cmp x4, x2\n"
    "    b.ne 4f\n"
    "    stlxr w5, x3, [x0]\n"
    "    cbnz w5, 3b\n"
    "    subs x1, x1, #1\n"
    "    b.ne 1b\n"
    "2:  ret\n"
    "4:  mov x2, x4\n"
    "    add x3, x2, #1\n"
    "    b 3b\n"

    ".p2align 2\n"
    // Exact 5-word ARMv8.1 CASAL replacement emitted by patch_nso.py lse_atomic_sites
    ".globl _cas_lse_inc64\n"
    "_cas_lse_inc64:\n"
    "    cbz x1, 2f\n"
    "1:  ldr x2, [x0]\n"
    "    add x3, x2, #1\n"
    "3:  mov x4, x2\n"
    "    .inst 0xc8e4fc03\n"              // casal x4, x3, [x0]
    "    cmp x4, x2\n"
    "    b.ne 4f\n"
    "    mov w5, wzr\n"
    "    subs x1, x1, #1\n"
    "    b.ne 1b\n"
    "2:  ret\n"
    "4:  mov x2, x4\n"
    "    add x3, x2, #1\n"
    "    b 3b\n"
);

static void seed_torture(gate_torture_t *t) {
    memset(t, 0, sizeof *t);
    for (int i = 0; i < 29; i++) t->x[i] = 0x1000200030004000ull + (uint64_t)i * 0x111111111111ull;
    t->nzcv = 0xA0000000ull;   // N=1, Z=0, C=1, V=0
    uint64_t cur_fpcr = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(cur_fpcr));
    t->fpcr = cur_fpcr;
    t->fpsr = 0x0000001Full;   // sticky FP exception flags
    for (int i = 0; i < 32; i++) {
        uint64_t lo = 0xA5A5000000000000ull | ((uint64_t)i << 32) | 0x13572468ull;
        uint64_t hi = 0x5A5A000000000000ull | ((uint64_t)(31 - i) << 32) | 0x86427531ull;
        t->q[i] = ((__uint128_t)hi << 64) | lo;
    }
    for (int i = 0; i < 32; i++) t->redzone[i] = 0xDEADBEEFCAFE0000ull | (uint64_t)i;
}

static void verify_torture(const char *what, const gate_torture_t *before, const gate_torture_t *after, uint32_t allowed_x_mask) {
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

static _Atomic int g_obs_cb_hits;
static int g_obs_cb_param;
static void test_obs_cb(uint64_t *regs, int param) {
    trash_all_neon();
    atomic_fetch_add(&g_obs_cb_hits, 1);
    g_obs_cb_param = param;
    regs[2] = 0x4242424242424242ull;
    regs[16] = 0x1616161616161616ull;
}

typedef struct {
    uint64_t *counter;
    uint64_t iters;
    int use_lse;
    _Atomic int *go;
} cas_worker_t;

static void *cas_worker(void *arg) {
    cas_worker_t *w = arg;
    while (!atomic_load_explicit(w->go, memory_order_acquire)) {}
    if (w->use_lse) cas_lse_inc64(w->counter, w->iters);
    else cas_llsc_inc64(w->counter, w->iters);
    return NULL;
}

static double run_cas_bench(int use_lse, int nthreads, uint64_t iters_per_thread) {
    _Alignas(128) uint64_t counter = 0;
    _Atomic int go = 0;
    pthread_t th[8];
    cas_worker_t args[8];
    for (int i = 0; i < nthreads; i++) {
        args[i] = (cas_worker_t){ &counter, iters_per_thread, use_lse, &go };
        assert(pthread_create(&th[i], NULL, cas_worker, &args[i]) == 0);
    }
    uint64_t t0 = now_ns();
    atomic_store_explicit(&go, 1, memory_order_release);
    for (int i = 0; i < nthreads; i++) assert(pthread_join(th[i], NULL) == 0);
    uint64_t dt = now_ns() - t0;
    CHECK(counter == (uint64_t)nthreads * iters_per_thread, "CAS %s lost updates: %llu != %llu",
          use_lse ? "CASAL" : "LL/SC", (unsigned long long)counter, (unsigned long long)nthreads * iters_per_thread);
    return (double)dt / (double)((uint64_t)nthreads * iters_per_thread);
}

static void test_detclock_child(uint64_t kgate) {
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        setenv("DM_DETCLOCK", "16666667", 1);
        dm_guest_frame_tick();   // activates deterministic clock and sets dm_clock_fast.slow_flag = 1
        assert(atomic_load(&dm_clock_fast.slow_flag) == 1);
        gate_torture_t before, after;
        seed_torture(&before);
        after = before;
        uint64_t reads0 = dm_clock_reads;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        uint64_t want0 = guest_ticks();
        assert(after.ret_val == want0);
        assert(dm_clock_reads == reads0 + 1);
        dm_guest_frame_tick();   // advances by 16666667 ns
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        uint64_t want1 = guest_ticks();
        assert(after.ret_val == want1 && want1 > want0);
        assert(dm_clock_reads == reads0 + 2);
        _exit(0);
    }
    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "DM_DETCLOCK child failed (status=%d)", status);
}

#endif

int main(int argc, char **argv) {
    int do_bench = (argc > 1 && !strcmp(argv[1], "--bench"));
    assert(pthread_key_create(&g_key18, NULL) == 0);
    assert(pthread_key_create(&g_keytls, NULL) == 0);
    assert(pthread_key_create(&g_keytlr, NULL) == 0);
    assert(pthread_key_create(&g_keygate, NULL) == 0);

    // 1. Exact 64-bit umulh math check for (guest_ns * 12) / 625
    {
        const uint64_t magic = 0x346dc5d63886594bull;
        uint64_t rng = 0x9e3779b97f4a7c15ull;
        const uint64_t edges[] = {
            0, 1, 52, 53, 624, 625, 626, 1000000000ull, 100000000000000000ull,
            UINT64_MAX / 12 - 1, UINT64_MAX / 12, UINT64_MAX / 12 + 1, UINT64_MAX - 1, UINT64_MAX
        };
        for (size_t i = 0; i < sizeof edges / sizeof edges[0]; i++) {
            uint64_t ns = edges[i];
            uint64_t prod = ns * 12ull;
            uint64_t got = (uint64_t)((((unsigned __int128)prod * magic) >> 64) >> 7);
            CHECK(got == prod / 625ull, "umulh edge mismatch ns=%llu", (unsigned long long)ns);
        }
        for (int i = 0; i < 200000; i++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            uint64_t prod = rng * 12ull;
            uint64_t got = (uint64_t)((((unsigned __int128)prod * magic) >> 64) >> 7);
            if (got != prod / 625ull) { CHECK(0, "umulh random mismatch ns=%llu", (unsigned long long)rng); break; }
        }
    }

#if defined(__aarch64__)
    // 2. Stub geometry & page alignment
    uintptr_t base = (uintptr_t)dm_gate_stubs;
    CHECK((base & 0x3fffu) == 0, "dm_gate_stubs %#lx not 16 KiB aligned", (unsigned long)base);
    CHECK((uintptr_t)dm_fast_gate_stubs - base == 0x4000u, "dm_fast_gate_stubs offset %#lx != 0x4000",
          (unsigned long)((uintptr_t)dm_fast_gate_stubs - base));
    CHECK((uintptr_t)dm_fast_cntfrq - base == 0x8000u, "dm_fast_cntfrq offset %#lx != 0x8000",
          (unsigned long)((uintptr_t)dm_fast_cntfrq - base));
    CHECK((uintptr_t)dm_fast_cntpct - base == 0x8004u, "dm_fast_cntpct offset %#lx != 0x8004",
          (unsigned long)((uintptr_t)dm_fast_cntpct - base));

    guest_gate_stack(0);
    uint64_t kgate = (uint64_t)(uintptr_t)pthread_getspecific(g_keygate);
    uint64_t slot_k = (kgate >> 4) & 0x3ffu;
    CHECK((kgate & ~0x3fffull) == base, "KGATE mask mismatch");
    CHECK(dm_gate_clk_ptr[slot_k] == &dm_clock_reads, "dm_gate_clk_ptr[%llu] != &dm_clock_reads", (unsigned long long)slot_k);
    const void *fast_stub = (const void *)(uintptr_t)(kgate + 0x4000u);

    // 3. DM_DETCLOCK child test (before spawning any threads)
    test_detclock_child(kgate);

    // 4. _dm_fast_cntfrq: cold init + cached fast path + Switch 2 toggle + full-state torture
    {
        gate_torture_t before, after;
        uint64_t reads0 = dm_clock_reads;
        atomic_store(&g_test_ounce, 0);
        atomic_store(&dm_cntfrq_cached, 0);
        seed_torture(&before); after = before;
        run_fast_timer_torture(&after, dm_fast_cntfrq, kgate);   // cold slow path
        CHECK(after.ret_val == 19200000ull, "cntfrq cold Switch 1: %llu", (unsigned long long)after.ret_val);
        CHECK(atomic_load(&dm_cntfrq_cached) == 19200000ull, "dm_cntfrq_cached not populated");
        verify_torture("cntfrq_cold", &before, &after, 0);

        after = before;
        run_fast_timer_torture(&after, dm_fast_cntfrq, kgate);   // cached zero-NEON fast path
        CHECK(after.ret_val == 19200000ull, "cntfrq fast Switch 1: %llu", (unsigned long long)after.ret_val);
        verify_torture("cntfrq_fast", &before, &after, 0);

        atomic_store(&g_test_ounce, 1);
        atomic_store(&dm_cntfrq_cached, 0);
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntfrq, kgate);   // cold Switch 2
        CHECK(after.ret_val == 31250000ull, "cntfrq Switch 2: %llu", (unsigned long long)after.ret_val);
        verify_torture("cntfrq_sw2", &before, &after, 0);
        CHECK(dm_clock_reads == reads0, "cntfrq must not increment dm_clock_reads");
    }

    // 5. _dm_fast_cntpct: cold init -> fast path (Switch 1 & Switch 2), freeze/thaw, full-state torture
    {
        gate_torture_t before, after;
        seed_torture(&before);

        // Switch 1: cold call initializes dm_clock_fast and clears slow_flag
        atomic_store(&g_test_ounce, 0);
        uint64_t reads0 = dm_clock_reads;
        uint64_t t_lo = guest_ticks();
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        uint64_t t_hi = guest_ticks();
        CHECK(after.ret_val >= t_lo && after.ret_val <= t_hi, "cntpct cold out of bracket");
        CHECK(dm_clock_reads == reads0 + 1, "cntpct cold dm_clock_reads delta");
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0, "cntpct slow_flag should clear after cold init");
        verify_torture("cntpct_cold", &before, &after, 0);

        // Switch 1 fast path: 2000 monotonic reads bracketed by guest_ticks()
        // On Darwin 27 (CNTVCTSS_EL0 at 1 GHz vs mach_absolute_time at 24 MHz = 41.67 ns step),
        // cross-clock bracket checks allow up to 2 guest ticks of quantization slop while
        // preserving strict monotonicity across every fast read.
        uint64_t cntfrq_hz = 0;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(cntfrq_hz));
        const uint64_t qslop = (cntfrq_hz == 1000000000ull) ? 2ull : 0ull;
        uint64_t prev = after.ret_val;
        for (int i = 0; i < 2000; i++) {
            uint64_t lo = guest_ticks();
            after = before;
            run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
            uint64_t hi = guest_ticks();
            uint64_t lo_ok = lo > qslop ? lo - qslop : 0;
            if (after.ret_val < lo_ok || after.ret_val > hi + qslop || after.ret_val < prev) {
                CHECK(0, "cntpct sw1 fast bracket fail iter=%d: got=%llu [%llu..%llu] prev=%llu",
                      i, (unsigned long long)after.ret_val, (unsigned long long)lo, (unsigned long long)hi, (unsigned long long)prev);
                break;
            }
            prev = after.ret_val;
        }
        verify_torture("cntpct_fast_sw1", &before, &after, 0);
        CHECK(dm_clock_reads == reads0 + 2001, "cntpct sw1 dm_clock_reads exact: %llu != %llu",
              (unsigned long long)dm_clock_reads, (unsigned long long)(reads0 + 2001));

        // Switch 2 fast path (31.25 MHz = guest_ns >> 5)
        atomic_store(&g_test_ounce, 1);
        dm_clock_fast_refresh();
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0 && dm_clock_fast.is_ounce == 1, "sw2 refresh failed");
        prev = 0;
        for (int i = 0; i < 2000; i++) {
            uint64_t lo = guest_ticks();
            after = before;
            run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
            uint64_t hi = guest_ticks();
            uint64_t lo_ok = lo > qslop ? lo - qslop : 0;
            if (after.ret_val < lo_ok || after.ret_val > hi + qslop || after.ret_val < prev) {
                CHECK(0, "cntpct sw2 fast bracket fail iter=%d", i);
                break;
            }
            prev = after.ret_val;
        }
        verify_torture("cntpct_fast_sw2", &before, &after, 0);
        CHECK(dm_clock_reads == reads0 + 4001, "cntpct sw2 dm_clock_reads exact");

        // Freeze & thaw continuity
        atomic_store(&g_test_ounce, 0);
        dm_clock_fast_refresh();
        guest_clock_freeze(1);
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 1, "freeze must set slow_flag=1");
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        uint64_t fz_t1 = after.ret_val;
        usleep(5000);
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        CHECK(after.ret_val == fz_t1, "frozen clock must not advance: %llu != %llu",
              (unsigned long long)after.ret_val, (unsigned long long)fz_t1);
        verify_torture("cntpct_frozen", &before, &after, 0);
        guest_clock_freeze(0);
        CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0, "thaw must restore slow_flag=0");
        uint64_t thaw_lo = guest_ticks();
        after = before;
        run_fast_timer_torture(&after, dm_fast_cntpct, kgate);
        uint64_t thaw_hi = guest_ticks();
        uint64_t thaw_lo_ok = thaw_lo > qslop ? thaw_lo - qslop : 0;
        CHECK(after.ret_val >= thaw_lo_ok && after.ret_val <= thaw_hi + qslop, "thawed fast cntpct must match guest_ticks()");
        CHECK(after.ret_val >= fz_t1 && (after.ret_val - fz_t1) < 19200000ull, "thaw lag jump detected");
    }

    // 6. _dm_fast_gate: zero-NEON OBS no-op leaf + active OBS callback + SVC 0x10 (all zero g_gate probe)
    {
        gate_torture_t before, after;
        seed_torture(&before);

        // 6a. Inactive OBS (id=25, NULL callback): zero-NEON leaf
        uint64_t packed_obs_noop = (3ull << 24) | 25u;
        after = before;
        run_fast_gate_torture(&after, fast_stub, packed_obs_noop);
        verify_torture("fast_gate_obs_noop", &before, &after, 0);

        // 6b. Active OBS (id=23, param=16): falls back to _dm_gate_static, modifies x2 & x16, trashes NEON
        gate_obs_set(23, test_obs_cb);
        uint64_t packed_obs_active = (3ull << 24) | (23u | (16u << 8));
        after = before;
        run_fast_gate_torture(&after, fast_stub, packed_obs_active);
        CHECK(atomic_load(&g_obs_cb_hits) == 1 && g_obs_cb_param == 16, "active OBS callback did not fire");
        CHECK(after.x[2] == 0x4242424242424242ull, "active OBS edit to x2 lost");
        CHECK(after.x[16] == 0x1616161616161616ull, "active OBS edit to x16 lost");
        verify_torture("fast_gate_obs_active", &before, &after, (1u << 2) | (1u << 16));
        gate_obs_set(23, NULL);

        // 6c. SVC 0x10 (GetCurrentProcessorNumber): static dispatch without g_gate registration
        uint64_t svc_ent0 = atomic_load(&g_svc_enter_cnt);
        uint64_t svc_lv0 = atomic_load(&g_svc_leave_cnt);
        uint64_t packed_svc10 = (0ull << 24) | 0x10u;
        atomic_store(&g_test_core_id, 5);
        after = before;
        run_fast_gate_torture(&after, fast_stub, packed_svc10);
        CHECK(after.x[0] == 5ull, "svc 0x10 returned %llu != 5", (unsigned long long)after.x[0]);
        CHECK(atomic_load(&g_svc10_cnt) == 1, "svc 0x10 dispatch count");
        CHECK(atomic_load(&g_svc_enter_cnt) == svc_ent0 + 1 && atomic_load(&g_svc_leave_cnt) == svc_lv0 + 1, "thr_svc_enter/leave parity");
        verify_torture("fast_gate_svc10", &before, &after, 1u << 0);
    }

    // 7. Contended multi-threaded LL/SC vs CASAL correctness + microbenchmarks
    {
        uint64_t gate_n = do_bench ? 5000000ull : 200000ull;
        uint64_t cas_iters = do_bench ? 1000000ull : 100000ull;

        gate_register((uint64_t)(uintptr_t)bench_classic_gate_ret, "cntpct", 0, 0x1000);
        uint64_t t0 = now_ns();
        volatile uint64_t sink = bench_classic_gate_loop((const void *)(uintptr_t)kgate, gate_n);
        double ns_classic_cntpct = (double)(now_ns() - t0) / (double)gate_n;

        t0 = now_ns();
        sink ^= bench_fast_timer_loop(dm_fast_cntpct, kgate, gate_n);
        double ns_fast_cntpct = (double)(now_ns() - t0) / (double)gate_n;

        t0 = now_ns();
        sink ^= bench_fast_timer_loop(dm_fast_cntfrq, kgate, gate_n);
        double ns_fast_cntfrq = (double)(now_ns() - t0) / (double)gate_n;

        t0 = now_ns();
        sink ^= bench_fast_gate_loop(fast_stub, (3ull << 24) | 25u, gate_n);
        double ns_fast_obs = (double)(now_ns() - t0) / (double)gate_n;

        double ns_llsc_1t = run_cas_bench(0, 1, cas_iters);
        double ns_casal_1t = run_cas_bench(1, 1, cas_iters);
        double ns_llsc_4t = run_cas_bench(0, 4, cas_iters);
        double ns_casal_4t = run_cas_bench(1, 4, cas_iters);
        (void)sink;

        printf("t_w42_rewriter_fastgate: classic_cntpct=%.2f ns, fast_cntpct=%.2f ns (%.2fx), fast_cntfrq=%.2f ns, fast_obs_leaf=%.2f ns | 1T CAS: llsc=%.2f ns, casal=%.2f ns (%.2fx) | 4T CAS: llsc=%.2f ns, casal=%.2f ns (%.2fx)\n",
               ns_classic_cntpct, ns_fast_cntpct, ns_classic_cntpct / (ns_fast_cntpct > 0.01 ? ns_fast_cntpct : 0.01),
               ns_fast_cntfrq, ns_fast_obs,
               ns_llsc_1t, ns_casal_1t, ns_llsc_1t / (ns_casal_1t > 0.01 ? ns_casal_1t : 0.01),
               ns_llsc_4t, ns_casal_4t, ns_llsc_4t / (ns_casal_4t > 0.01 ? ns_casal_4t : 0.01));
    }
#endif

    printf("t_w42_rewriter_fastgate: %d checks, %d failed\n", g_checks, g_fails);
    return g_fails != 0;
}
