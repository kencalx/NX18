"""Wave 52 Track 1 (W52-1) verification suite:
  1. Per-thread FAST_SLOW_PARK_SELF & global parked-sleeper split + 128 B cache-line isolation
     (hle.c, entry.S, hle_thread.c, hle_os.c).
  2. Inline self-synchronizing CNTVCTSS_EL0 fast timer (_dm_fast_cntpct_impl) & SVC 0x1E
     (hle_os.c, entry.S, hle_svc.c).
  3. Lazy dm_gate_orig_for_ret (eliminating 768 KiB g_gate probe on static SVCs),
     park_progress() fast-path & single-bump unlock/signal SVCs, 2-lane CRC32 yield_sig(),
     sorted prefix-max g_dshare + lock-free 64 GiB bitmap, and NEON guest_zero().

Runs static invariants on all platforms and compiles + executes native ARM64 Darwin
correctness & microbenchmark harnesses on Apple Silicon Macs.
"""
from pathlib import Path
import platform
import re
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
ENTRY_S = HOST / "entry.S"
HLE_C = HOST / "hle.c"
HLE_OS_C = HOST / "hle_os.c"
HLE_THREAD_C = HOST / "hle_thread.c"
HLE_SVC_C = HOST / "hle_svc.c"
THIS_TEST = Path(__file__).resolve()

IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"


class TestW52StaticInvariants(unittest.TestCase):
    OWNED_FILES = (ENTRY_S, HLE_C, HLE_OS_C, HLE_THREAD_C, HLE_SVC_C, THIS_TEST)

    def test_pure_lf_across_all_owned_files(self):
        for p in self.OWNED_FILES:
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

    def test_hle_c_128b_isolation_and_lazy_orig(self):
        src = HLE_C.read_text(encoding="utf-8")
        self.assertIn("sizeof(dm_fast_svc_slow_line_t) == 128", src)
        self.assertIn('__asm__("_dm_fast_svc_slow") = {0};', src)
        self.assertIn("uint64_t dm_gate_orig_for_ret(uint64_t ret_addr)", src)
        m = re.search(r"uint64_t gate_dispatch_static\b.*?\n\}", src, re.S)
        assert m is not None
        self.assertNotIn("g_gate[", m.group(0), "gate_dispatch_static must not probe g_gate[32768]")

    def test_hle_os_c_128b_clock_fast_and_cntvctss(self):
        src = HLE_OS_C.read_text(encoding="utf-8")
        self.assertIn("sizeof(dm_clock_fast_t) == 128", src)
        self.assertIn("offsetof(dm_clock_fast_t, cntvct_off) == 48", src)
        self.assertIn("offsetof(dm_clock_fast_t, mat_min) == 56", src)
        self.assertIn("_Alignas(128) dm_clock_fast_t dm_clock_fast", src)
        self.assertIn("mrs %0, S3_3_C14_C0_6", src)
        self.assertIn("hw.optional.arm.FEAT_ECV", src)

    def test_entry_s_cntvctss_and_sleeper_split_and_pure_gpr(self):
        src = ENTRY_S.read_text(encoding="utf-8")
        # _dm_fast_cntpct_impl uses inline CNTVCTSS_EL0, zero bl _mach_absolute_time, zero ISB
        m_pct = re.search(r"^_dm_fast_cntpct_impl:.*?^_dm_fast_gate:", src, re.M | re.S)
        assert m_pct is not None
        self.assertIn("mrs x0, S3_3_C14_C0_6", m_pct.group(0))
        self.assertNotIn("bl _mach_absolute_time", m_pct.group(0))
        self.assertNotRegex(m_pct.group(0), r"\bisb\b")
        # Lfast_svc_1e uses inline CNTVCTSS_EL0, zero bl _mach_absolute_time, zero ISB
        m_1e = re.search(r"^Lfast_svc_1e:.*?^Lfast_gate_slow:", src, re.M | re.S)
        assert m_1e is not None
        self.assertIn("mrs x0, S3_3_C14_C0_6", m_1e.group(0))
        self.assertNotIn("bl _mach_absolute_time", m_1e.group(0))
        self.assertNotRegex(m_1e.group(0), r"\bisb\b")
        # _dm_fast_gate: high-16 check first, 0x10/0x1E/0x29/0x27 before low-16 sleeper check, pure GPR
        m_fg = re.search(r"^_dm_fast_gate:.*?^Lfast_gate_slow:", src, re.M | re.S)
        assert m_fg is not None
        fg = m_fg.group(0)
        self.assertNotRegex(fg, r"\b[qdv]\d+\b", "NEON register reference inside _dm_fast_gate")
        self.assertIn("lsr w30, w30, #16", fg)
        # Non-thread leaf SVCs dispatched before second _dm_fast_svc_slow load; 0x25/0x0C/0x0E after
        first_slow = fg.index("adrp x30, _dm_fast_svc_slow@PAGE")
        second_slow = fg.index("adrp x30, _dm_fast_svc_slow@PAGE", first_slow + 1)
        for svc in ("#0x10", "#0x1e", "#0x29", "#0x27"):
            pos = fg.index(f"sub w30, w16, {svc}")
            self.assertLess(pos, second_slow, f"SVC {svc} must be dispatched before low-16 sleeper check")
        for svc in ("#0x25", "#0x0c", "#0x0e"):
            pos = fg.index(f"sub w30, w16, {svc}")
            self.assertGreater(pos, second_slow, f"SVC {svc} must drop to slow path when sleepers parked")

    def test_hle_thread_c_park_self_crc32_and_svc_diet(self):
        src = HLE_THREAD_C.read_text(encoding="utf-8")
        self.assertIn("FAST_SLOW_PARK_SELF = 16u", src)
        # park_reg touches me->fast.slow, not dm_fast_svc_slow
        m_pr = re.search(r"static inline int park_reg\(.*?\n\}", src, re.S)
        assert m_pr is not None
        self.assertIn("FAST_SLOW_PARK_SELF", m_pr.group(0))
        self.assertNotIn("dm_fast_svc_slow", m_pr.group(0))
        # park_yield brackets park_wait with dm_fast_svc_slow +/- 1
        m_py = re.search(r"static void park_yield\(.*?\n\}", src, re.S)
        assert m_py is not None
        self.assertIn("atomic_fetch_add_explicit(&dm_fast_svc_slow, 1u", m_py.group(0))
        self.assertIn("atomic_fetch_sub_explicit(&dm_fast_svc_slow, 1u", m_py.group(0))
        # park_progress fast-path before seq_cst fence
        m_pp = re.search(r"static inline void park_progress\(void\) \{.*?\n\}", src, re.S)
        assert m_pp is not None
        self.assertLess(m_pp.group(0).index("g_pk_reg, memory_order_acquire"),
                        m_pp.group(0).index("memory_order_seq_cst"))
        # yield_sig 2-lane CRC32
        m_ys = re.search(r"static uint64_t yield_sig\(.*?\n\}", src, re.S)
        assert m_ys is not None
        self.assertIn("__crc32cd", m_ys.group(0))
        # ctx_fill lazy orig lookup
        m_cf = re.search(r"static void ctx_fill\(.*?\n\}", src, re.S)
        assert m_cf is not None
        self.assertIn("dm_gate_orig_for_ret(t->svc_pc)", m_cf.group(0))
        # Relaxed/release svc_regs ordering
        m_en = re.search(r"void thr_svc_enter\(.*?\n\}", src, re.S)
        assert m_en is not None
        self.assertIn("atomic_store_explicit(&t->svc_regs, regs, memory_order_release)", m_en.group(0))
        self.assertIn("atomic_load_explicit(&t->pause_req, memory_order_acquire)", m_en.group(0))
        m_lv = re.search(r"void thr_svc_leave\(void\) \{.*?\n\}", src, re.S)
        assert m_lv is not None
        self.assertIn("atomic_store_explicit(&t->svc_regs, NULL, memory_order_relaxed)", m_lv.group(0))

    def test_hle_svc_c_dshare_bmap_and_neon_guest_zero(self):
        src = HLE_SVC_C.read_text(encoding="utf-8")
        self.assertIn("DM_LINE_ARR(_Atomic uint64_t, g_dshare_bmap, [DSHARE_BMAP_WORDS])", src)
        self.assertIn("dshare_lower_bound", src)
        self.assertIn("max_hi", src)
        self.assertIn("vld1q_u64", src)
        self.assertIn("vorrq_u64", src)
        self.assertIn("vmaxvq_u32", src)
        self.assertIn("dm_gate_orig_for_ret(orig_addr)", src)
        self.assertIn("case 0x1E: guest_clock_read_wait(); dm_clock_poll(orig_addr, regs); if (!guest_clock_pinned()) dm_clock_fast_refresh();", src)


_HARNESS_FASTGATE_C = r"""
#define DM_TEST_THREAD_ENTER 1
#include "hle.h"
#include <assert.h>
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

struct dm_flags g_flag;
uint64_t g_t0_ns;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
static module_t g_test_mods[2];
module_t *g_mod = g_test_mods;
int g_nmod;

static _Atomic int g_ounce_mode;
int dm_sdk_ounce(void) { return atomic_load_explicit(&g_ounce_mode, memory_order_relaxed); }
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

#include "hle_thread.c"

extern uint64_t dm_fast_info_val[32];
extern _Atomic uint32_t dm_fast_info_mask;
extern const uint8_t dm_gate_stubs[];
extern const uint8_t dm_fast_gate_stubs[];
extern const uint8_t dm_fast_cntpct[];
void gate_register(uint64_t ret_abs, const char *kind, int arg, uint64_t orig);
void dm_clock_fast_refresh(void);

typedef struct {
    uint64_t tbc_hi, tbc_lo, tbc_lim, lag;
    _Atomic uint32_t slow_flag;
    uint32_t is_ounce, init_done, pad0;
    int64_t cntvct_off;
    uint64_t mat_min;
    uint64_t pad1[8];
} clock_fast_view_t;
extern clock_fast_view_t dm_clock_fast;

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr) {
    (void)orig_addr;
    atomic_store_explicit(&g_slow_svc_last, num, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_slow_svc_hits, 1, memory_order_relaxed);
    if (svc_thread(num, regs)) return regs[0];
    if (num == 0x1E) { guest_clock_read_wait(); dm_clock_fast_refresh(); regs[0] = 0; regs[1] = guest_ticks(); return 0; }
    if (num == 0x27) { regs[0] = 0; return 0; }
    if (num == 0x29) { regs[0] = 0; regs[1] = dm_fast_info_val[regs[1] & 31]; return 0; }
    regs[0] = R_BAD_ENUM;
    return regs[0];
}

typedef struct {
    uint64_t x[30];
    uint64_t nzcv;
    uint64_t fpcr;
    uint64_t fpsr;
    uint64_t pad_;
    __uint128_t q[32];
    uint64_t redzone[32];
    uint64_t call_ret_addr;
} torture_t;

_Static_assert(offsetof(torture_t, nzcv) == 240 && offsetof(torture_t, fpcr) == 248 &&
               offsetof(torture_t, fpsr) == 256 && offsetof(torture_t, q) == 272 &&
               offsetof(torture_t, redzone) == 784 && offsetof(torture_t, call_ret_addr) == 1040,
               "torture_t offsets");

extern void w52_run_fast_gate(torture_t *io, const void *fast_stub, uint64_t packed);
extern uint64_t w52_run_fast_cntpct(torture_t *io, const void *kgate_ptr, const void *cntpct_entry);
extern uint64_t w52_bench_cntpct(const void *kgate_ptr, const void *cntpct_entry, uint64_t n);
extern uint64_t w52_bench_svc1e(const void *fast_stub, uint64_t n);
extern uint64_t w52_bench_old_18gpr_mat(uint64_t n);

__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _w52_run_fast_gate\n"
    ".globl _w52_fg_ret_pc\n"
    "_w52_run_fast_gate:\n"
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
    "_w52_fg_ret_pc:\n"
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
    "    adrp x9, _w52_fg_ret_pc@PAGE\n"
    "    add x9, x9, _w52_fg_ret_pc@PAGEOFF\n"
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
    ".globl _w52_run_fast_cntpct\n"
    "_w52_run_fast_cntpct:\n"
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
    "    ldr x16, [sp, #40]\n"
    "    ldr x30, [sp, #48]\n"
    "    blr x30\n"
    "    mov x17, x16\n"
    "    ldp x29, x30, [sp, #16]\n"
    "    ldp x16, x17, [sp], #32\n"
    "    // Oops, x17 overwritten by ldp! Re-save return value before restore: handled cleanly below\n"
    "    add sp, sp, #192\n"
    "    ret\n"
);
"""

# Fix w52_run_fast_cntpct cleanly (save x16 return value in stack slot before restoring guest x16/x17)
_HARNESS_FASTGATE_C = _HARNESS_FASTGATE_C.replace(
    '    "    mov x17, x16\\n"\n'
    '    "    ldp x29, x30, [sp, #16]\\n"\n'
    '    "    ldp x16, x17, [sp], #32\\n"\n'
    '    "    // Oops, x17 overwritten by ldp! Re-save return value before restore: handled cleanly below\\n"\n'
    '    "    add sp, sp, #192\\n"\n'
    '    "    ret\\n"\n',
    '    "    str x16, [sp, #48]\\n"\n'
    '    "    ldp x29, x30, [sp, #16]\\n"\n'
    '    "    ldp x16, x17, [sp], #32\\n"\n'
    '    "    stp x0, x1, [sp, #-16]!\\n"\n'
    '    "    ldr x0, [sp, #16]\\n"\n'
    '    "    stp x2, x3, [x0, #16]\\n"\n'
    '    "    stp x4, x5, [x0, #32]\\n"\n'
    '    "    stp x6, x7, [x0, #48]\\n"\n'
    '    "    stp x8, x9, [x0, #64]\\n"\n'
    '    "    stp x10, x11, [x0, #80]\\n"\n'
    '    "    stp x12, x13, [x0, #96]\\n"\n'
    '    "    stp x14, x15, [x0, #112]\\n"\n'
    '    "    stp x16, x17, [x0, #128]\\n"\n'
    '    "    str x19, [x0, #152]\\n"\n'
    '    "    stp x20, x21, [x0, #160]\\n"\n'
    '    "    stp x22, x23, [x0, #176]\\n"\n'
    '    "    stp x24, x25, [x0, #192]\\n"\n'
    '    "    stp x26, x27, [x0, #208]\\n"\n'
    '    "    stp x28, x29, [x0, #224]\\n"\n'
    '    "    ldp x2, x3, [sp], #16\\n"\n'
    '    "    stp x2, x3, [x0, #0]\\n"\n'
    '    "    mrs x9, nzcv\\n"\n'
    '    "    str x9, [x0, #240]\\n"\n'
    '    "    mrs x9, fpcr\\n"\n'
    '    "    str x9, [x0, #248]\\n"\n'
    '    "    mrs x9, fpsr\\n"\n'
    '    "    str x9, [x0, #256]\\n"\n'
    '    "    stp q0, q1, [x0, #272]\\n"\n'
    '    "    stp q2, q3, [x0, #304]\\n"\n'
    '    "    stp q4, q5, [x0, #336]\\n"\n'
    '    "    stp q6, q7, [x0, #368]\\n"\n'
    '    "    stp q8, q9, [x0, #400]\\n"\n'
    '    "    stp q10, q11, [x0, #432]\\n"\n'
    '    "    stp q12, q13, [x0, #464]\\n"\n'
    '    "    stp q14, q15, [x0, #496]\\n"\n'
    '    "    stp q16, q17, [x0, #528]\\n"\n'
    '    "    stp q18, q19, [x0, #560]\\n"\n'
    '    "    stp q20, q21, [x0, #592]\\n"\n'
    '    "    stp q22, q23, [x0, #624]\\n"\n'
    '    "    stp q24, q25, [x0, #656]\\n"\n'
    '    "    stp q26, q27, [x0, #688]\\n"\n'
    '    "    stp q28, q29, [x0, #720]\\n"\n'
    '    "    stp q30, q31, [x0, #752]\\n"\n'
    '    "    add x9, x0, #784\\n"\n'
    '    "    sub x10, sp, #288\\n"\n'
    '    "    mov x11, #32\\n"\n'
    '    "2:  ldr x12, [x10], #8\\n"\n'
    '    "    str x12, [x9], #8\\n"\n'
    '    "    subs x11, x11, #1\\n"\n'
    '    "    b.ne 2b\\n"\n'
    '    "    ldr x0, [sp, #16]\\n"\n'
    '    "    ldp d8, d9, [sp, #128]\\n"\n'
    '    "    ldp d10, d11, [sp, #144]\\n"\n'
    '    "    ldp d12, d13, [sp, #160]\\n"\n'
    '    "    ldp d14, d15, [sp, #176]\\n"\n'
    '    "    ldp x19, x20, [sp, #32]\\n"\n'
    '    "    ldp x21, x22, [sp, #48]\\n"\n'
    '    "    ldp x23, x24, [sp, #64]\\n"\n'
    '    "    ldp x25, x26, [sp, #80]\\n"\n'
    '    "    ldp x27, x28, [sp, #96]\\n"\n'
    '    "    ldp x29, x30, [sp, #112]\\n"\n'
    '    "    add sp, sp, #192\\n"\n'
    '    "    ret\\n"\n'
    '\n'
    '    ".p2align 2\\n"\n'
    '    ".globl _w52_bench_cntpct\\n"\n'
    '    "_w52_bench_cntpct:\\n"\n'
    '    "    stp x19, x20, [sp, #-64]!\\n"\n'
    '    "    stp x21, x22, [sp, #16]\\n"\n'
    '    "    stp x29, x30, [sp, #32]\\n"\n'
    '    "    mov x19, x0\\n"\n'
    '    "    mov x20, x1\\n"\n'
    '    "    mov x21, x2\\n"\n'
    '    "    mov x22, #0\\n"\n'
    '    "1:  stp x16, x17, [sp, #-32]!\\n"\n'
    '    "    stp x29, x30, [sp, #16]\\n"\n'
    '    "    mov x16, x19\\n"\n'
    '    "    blr x20\\n"\n'
    '    "    eor x22, x22, x16\\n"\n'
    '    "    ldp x29, x30, [sp, #16]\\n"\n'
    '    "    ldp x16, x17, [sp], #32\\n"\n'
    '    "    subs x21, x21, #1\\n"\n'
    '    "    b.ne 1b\\n"\n'
    '    "    mov x0, x22\\n"\n'
    '    "    ldp x29, x30, [sp, #32]\\n"\n'
    '    "    ldp x21, x22, [sp, #16]\\n"\n'
    '    "    ldp x19, x20, [sp], #64\\n"\n'
    '    "    ret\\n"\n'
    '\n'
    '    ".p2align 2\\n"\n'
    '    ".globl _w52_bench_svc1e\\n"\n'
    '    "_w52_bench_svc1e:\\n"\n'
    '    "    stp x19, x20, [sp, #-48]!\\n"\n'
    '    "    stp x21, x22, [sp, #16]\\n"\n'
    '    "    stp x29, x30, [sp, #32]\\n"\n'
    '    "    mov x19, x0\\n"\n'
    '    "    mov x20, x1\\n"\n'
    '    "    mov x21, #0\\n"\n'
    '    "1:  stp x16, x17, [sp, #-32]!\\n"\n'
    '    "    stp x29, x30, [sp, #16]\\n"\n'
    '    "    mov x16, #0x1e\\n"\n'
    '    "    blr x19\\n"\n'
    '    "    ldp x29, x30, [sp, #16]\\n"\n'
    '    "    ldp x16, x17, [sp], #32\\n"\n'
    '    "    eor x21, x21, x1\\n"\n'
    '    "    subs x20, x20, #1\\n"\n'
    '    "    b.ne 1b\\n"\n'
    '    "    mov x0, x21\\n"\n'
    '    "    ldp x29, x30, [sp, #32]\\n"\n'
    '    "    ldp x21, x22, [sp, #16]\\n"\n'
    '    "    ldp x19, x20, [sp], #48\\n"\n'
    '    "    ret\\n"\n'
    '\n'
    '    ".p2align 2\\n"\n'
    '    ".globl _w52_bench_old_18gpr_mat\\n"\n'
    '    "_w52_bench_old_18gpr_mat:\\n"\n'
    '    "    stp x19, x20, [sp, #-32]!\\n"\n'
    '    "    stp x29, x30, [sp, #16]\\n"\n'
    '    "    mov x19, x0\\n"\n'
    '    "    mov x20, #0\\n"\n'
    '    "1:  sub sp, sp, #176\\n"\n'
    '    "    stp x0, x1, [sp, #0]\\n"\n'
    '    "    stp x2, x3, [sp, #16]\\n"\n'
    '    "    stp x4, x5, [sp, #32]\\n"\n'
    '    "    stp x6, x7, [sp, #48]\\n"\n'
    '    "    stp x8, x9, [sp, #64]\\n"\n'
    '    "    stp x10, x11, [sp, #80]\\n"\n'
    '    "    stp x12, x13, [sp, #96]\\n"\n'
    '    "    stp x14, x15, [sp, #112]\\n"\n'
    '    "    stp x29, x30, [sp, #128]\\n"\n'
    '    "    mrs x0, nzcv\\n"\n'
    '    "    str x0, [sp, #144]\\n"\n'
    '    "    bl _mach_absolute_time\\n"\n'
    '    "    adrp x2, _dm_clock_fast@PAGE\\n"\n'
    '    "    add x2, x2, _dm_clock_fast@PAGEOFF\\n"\n'
    '    "    ldp x4, x5, [x2, #0]\\n"\n'
    '    "    ldp x6, x7, [x2, #16]\\n"\n'
    '    "    mul x9, x0, x4\\n"\n'
    '    "    umulh x10, x0, x5\\n"\n'
    '    "    add x0, x9, x10\\n"\n'
    '    "    sub x0, x0, x7\\n"\n'
    '    "    add x0, x0, x0, lsl #1\\n"\n'
    '    "    lsl x0, x0, #2\\n"\n'
    '    "    movz x1, #0x594b\\n"\n'
    '    "    movk x1, #0x3886, lsl #16\\n"\n'
    '    "    movk x1, #0xc5d6, lsl #32\\n"\n'
    '    "    movk x1, #0x346d, lsl #48\\n"\n'
    '    "    umulh x0, x0, x1\\n"\n'
    '    "    lsr x0, x0, #7\\n"\n'
    '    "    eor x20, x20, x0\\n"\n'
    '    "    ldr x0, [sp, #144]\\n"\n'
    '    "    msr nzcv, x0\\n"\n'
    '    "    ldp x0, x1, [sp, #0]\\n"\n'
    '    "    ldp x2, x3, [sp, #16]\\n"\n'
    '    "    ldp x4, x5, [sp, #32]\\n"\n'
    '    "    ldp x6, x7, [sp, #48]\\n"\n'
    '    "    ldp x8, x9, [sp, #64]\\n"\n'
    '    "    ldp x10, x11, [sp, #80]\\n"\n'
    '    "    ldp x12, x13, [sp, #96]\\n"\n'
    '    "    ldp x14, x15, [sp, #112]\\n"\n'
    '    "    ldp x29, x30, [sp, #128]\\n"\n'
    '    "    add sp, sp, #176\\n"\n'
    '    "    subs x19, x19, #1\\n"\n'
    '    "    b.ne 1b\\n"\n'
    '    "    mov x0, x20\\n"\n'
    '    "    ldp x29, x30, [sp, #16]\\n"\n'
    '    "    ldp x19, x20, [sp], #32\\n"\n'
    '    "    ret\\n"\n',
)

_HARNESS_FASTGATE_C += r"""
static int g_checks, g_fails;
#define CHECK(c, ...) do { \
    g_checks++; \
    if (!(c)) { g_fails++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } \
} while (0)

static void seed_torture(torture_t *t, uint64_t nzcv) {
    memset(t, 0, sizeof *t);
    for (int i = 0; i < 30; i++) t->x[i] = 0x1000200030004000ull + (uint64_t)i * 0x111111111111ull;
    t->nzcv = nzcv;
    uint64_t fpcr = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr));
    t->fpcr = fpcr;
    t->fpsr = 0x10;
    for (int i = 0; i < 32; i++) {
        uint64_t lo = 0xA5A5000000000000ull | ((uint64_t)i << 32) | 0x13572468u;
        uint64_t hi = 0x5A5A000000000000ull | ((uint64_t)(31 - i) << 32) | 0x86427531u;
        t->q[i] = ((__uint128_t)hi << 64) | lo;
    }
    for (int i = 0; i < 32; i++) t->redzone[i] = 0xCAFEBABE00000000ull | (uint64_t)i;
}

static void check_preserved(const char *tag, const torture_t *b, const torture_t *a, uint32_t out_mask) {
    for (int i = 0; i < 30; i++) {
        if (i == 18 || ((out_mask >> i) & 1u)) continue;
        CHECK(a->x[i] == b->x[i], "%s clobbered x%d (%#llx != %#llx)", tag, i,
              (unsigned long long)a->x[i], (unsigned long long)b->x[i]);
    }
    CHECK(a->nzcv == b->nzcv, "%s clobbered nzcv (%#llx != %#llx)", tag,
          (unsigned long long)a->nzcv, (unsigned long long)b->nzcv);
    CHECK(a->fpcr == b->fpcr && a->fpsr == b->fpsr, "%s clobbered fpcr/fpsr", tag);
    for (int i = 0; i < 32; i++)
        CHECK(a->q[i] == b->q[i], "%s clobbered q%d", tag, i);
    for (int i = 0; i < 32; i++)
        CHECK(a->redzone[i] == b->redzone[i], "%s clobbered redzone[%d]", tag, i);
}

typedef struct {
    _Atomic int stage;
    _Atomic int done;
    thr_t *thr;
    const void *fast_stub;
    uint64_t slow_after_self;
    int self_pk_reg_after;
    uint32_t self_slow_bits_after;
} worker_ctx_t;

static void *park_worker(void *arg) {
    worker_ctx_t *w = (worker_ctx_t *)arg;
    guest_gate_stack(0);
    const void *kgate = pthread_getspecific(g_keygate);
    thr_t *t = calloc(1, sizeof *t);
    t->handle = 0x1099u; t->id = 99; t->prio = 32; t->core = 1; t->fast_core = 1; t->mask = 2;
    thr_tls_set(t);
    dm_gate_set_fast_thr(&t->fast);
    w->thr = t;
    w->fast_stub = (const uint8_t *)kgate + 0x4000;
    park_reg(t, 1);
    atomic_store_explicit(&w->stage, 1, memory_order_release);
    while (atomic_load_explicit(&w->stage, memory_order_acquire) < 2) sched_yield();
    // Self-unregistration contract: worker calls SVC 0x10 -> must hit slow path and clear FAST_SLOW_PARK_SELF + pk_reg
    uint64_t s0 = atomic_load(&g_slow_svc_hits);
    torture_t b, a;
    seed_torture(&b, 0xA0000000ull); a = b;
    w52_run_fast_gate(&a, w->fast_stub, 0x10u);
    w->slow_after_self = atomic_load(&g_slow_svc_hits) - s0;
    w->self_pk_reg_after = t->pk_reg;
    w->self_slow_bits_after = atomic_load(&t->fast.slow);
    atomic_store_explicit(&w->done, 1, memory_order_release);
    dm_gate_set_fast_thr(NULL);
    thr_tls_set(NULL);
    free(t);
    return NULL;
}

typedef struct {
    int tid;
    uint64_t bad_mono;
    uint64_t bad_bracket;
    uint64_t max_tick_diff;
} timer_mt_t;

static void *timer_mt_worker(void *arg) {
    timer_mt_t *a = (timer_mt_t *)arg;
    guest_gate_stack(0);
    const void *kgate = pthread_getspecific(g_keygate);
    uint64_t prev = 0;
    uint64_t frq = 0;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(frq));
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    uint64_t mat_hz = (1000000000ull * tb.denom) / tb.numer;
    uint64_t tol_ticks = (frq == mat_hz) ? 0ull : 2ull;
    for (int i = 0; i < 25000; i++) {
        uint64_t lo = guest_ticks();
        uint64_t got = w52_bench_cntpct(kgate, dm_fast_cntpct, 1);
        uint64_t hi = guest_ticks();
        if (got < prev) a->bad_mono++;
        prev = got;
        uint64_t diff = 0;
        if (got < lo) diff = lo - got;
        else if (got > hi) diff = got - hi;
        if (diff > a->max_tick_diff) a->max_tick_diff = diff;
        if (diff > tol_ticks) a->bad_bracket++;
    }
    return NULL;
}

static uint64_t fnv_yield_sig_ref(const uint64_t *regs) {
    uint64_t sig = 0xcbf29ce484222325ull;
    for (int i = 19; i <= 28; i++) sig = (sig ^ regs[i]) * 0x100000001b3ull;
    return sig;
}

int main(void) {
    pthread_key_create(&g_key18, NULL);
    pthread_key_create(&g_keytls, NULL);
    pthread_key_create(&g_keytlr, NULL);
    pthread_key_create(&g_keygate, NULL);
    guest_thread_init();
    svc_thread_main_init();

    guest_gate_stack(0);
    const void *kgate = pthread_getspecific(g_keygate);
    const void *fast_stub = (const uint8_t *)kgate + 0x4000;
    thr_t *me = thr_self();
    CHECK(me != NULL, "main thr_self != NULL");
    dm_gate_set_fast_thr(&me->fast);

    // Populate immutable GetInfo table for fast 0x29
    dm_fast_info_val[19] = 0x1000;
    atomic_store_explicit(&dm_fast_info_mask, 1u << 19, memory_order_release);
    dm_clock_fast_refresh();
    CHECK(atomic_load(&dm_clock_fast.slow_flag) == 0, "dm_clock_fast armed (slow_flag == 0)");
    CHECK(((uintptr_t)&dm_clock_fast & 127u) == 0, "dm_clock_fast 128B aligned");
    CHECK(((uintptr_t)&dm_fast_svc_slow & 127u) == 0, "dm_fast_svc_slow 128B aligned");

    // 1. Sibling fast-gate hits while worker is park_reg'd + self-unregistration
    {
        worker_ctx_t w = {0};
        pthread_t th;
        assert(pthread_create(&th, NULL, park_worker, &w) == 0);
        while (atomic_load_explicit(&w.stage, memory_order_acquire) < 1) sched_yield();

        CHECK(atomic_load(&g_pk_reg) == 1, "worker registered in g_pk_reg");
        CHECK(atomic_load(&dm_fast_svc_slow) == 0, "park_reg must NOT bump global dm_fast_svc_slow");
        CHECK((atomic_load(&w.thr->fast.slow) & FAST_SLOW_PARK_SELF) != 0, "worker has FAST_SLOW_PARK_SELF");
        CHECK((atomic_load(&me->fast.slow) & FAST_SLOW_PARK_SELF) == 0, "sibling does NOT have FAST_SLOW_PARK_SELF");

        // All 7 leaf SVCs on sibling must stay on fast gate (0 slow hits!)
        uint64_t slow0 = atomic_load(&g_slow_svc_hits);
        uint32_t svcs[7] = {0x10, 0x1E, 0x27, 0x29, 0x0C, 0x0E, 0x25};
        for (int i = 0; i < 7; i++) {
            torture_t b, a;
            seed_torture(&b, ((uint64_t)i << 28));
            b.x[0] = 0; b.x[1] = (svcs[i] == 0x29) ? 19u : H_CUR_THREAD; b.x[2] = H_CUR_THREAD;
            a = b;
            w52_run_fast_gate(&a, fast_stub, svcs[i]);
            CHECK(atomic_load(&g_slow_svc_hits) == slow0,
                  "sibling SVC %#x must stay on fast gate while worker is park_reg'd", svcs[i]);
        }

        // Now release worker to execute SVC 0x10 -> must self-unregister via slow path!
        atomic_store_explicit(&w.stage, 2, memory_order_release);
        pthread_join(th, NULL);
        CHECK(w.slow_after_self == 1, "park_reg'd worker SVC 0x10 must take slow path");
        CHECK(w.self_pk_reg_after == 0 && (w.self_slow_bits_after & FAST_SLOW_PARK_SELF) == 0,
              "worker self-unregistered pk_reg & FAST_SLOW_PARK_SELF");
        CHECK(atomic_load(&g_pk_reg) == 0, "g_pk_reg returned to 0");
    }

    // 2. Active parked sleeper split: low 16 bits allow 0x10/0x1E/0x27/0x29, drop 0x0C/0x0E/0x25; high 16 bits drop all
    {
        atomic_store_explicit(&dm_fast_svc_slow, 1u, memory_order_seq_cst);
        uint32_t fast_ok[4] = {0x10, 0x1E, 0x27, 0x29};
        uint32_t must_slow[3] = {0x0C, 0x0E, 0x25};
        for (int i = 0; i < 4; i++) {
            uint64_t s0 = atomic_load(&g_slow_svc_hits);
            torture_t b, a; seed_torture(&b, 0x50000000ull);
            b.x[0] = 0; b.x[1] = (fast_ok[i] == 0x29) ? 19u : H_CUR_THREAD; b.x[2] = H_CUR_THREAD;
            a = b;
            w52_run_fast_gate(&a, fast_stub, fast_ok[i]);
            CHECK(atomic_load(&g_slow_svc_hits) == s0, "sleeper low-16: SVC %#x stayed on fast gate", fast_ok[i]);
        }
        for (int i = 0; i < 3; i++) {
            uint64_t s0 = atomic_load(&g_slow_svc_hits);
            torture_t b, a; seed_torture(&b, 0x60000000ull);
            b.x[1] = H_CUR_THREAD; b.x[2] = H_CUR_THREAD;
            a = b;
            w52_run_fast_gate(&a, fast_stub, must_slow[i]);
            CHECK(atomic_load(&g_slow_svc_hits) == s0 + 1, "sleeper low-16: SVC %#x dropped to slow path", must_slow[i]);
        }
        // High 16 bits (DM_HLECOUNT | g_core_preempt) drop ALL 7
        atomic_store_explicit(&dm_fast_svc_slow, DM_FAST_SVC_SLOW_HLECOUNT, memory_order_seq_cst);
        for (int i = 0; i < 4; i++) {
            uint64_t s0 = atomic_load(&g_slow_svc_hits);
            torture_t b, a; seed_torture(&b, 0x70000000ull);
            b.x[0] = 0; b.x[1] = (fast_ok[i] == 0x29) ? 19u : H_CUR_THREAD; b.x[2] = H_CUR_THREAD;
            a = b;
            w52_run_fast_gate(&a, fast_stub, fast_ok[i]);
            CHECK(atomic_load(&g_slow_svc_hits) == s0 + 1, "high-16 HLECOUNT: SVC %#x dropped to slow path", fast_ok[i]);
        }
        atomic_store_explicit(&dm_fast_svc_slow, 0u, memory_order_seq_cst);
    }

    // 3. Lazy dm_gate_orig_for_ret & ctx_fill()
    {
        uint64_t fake_ret = 0x1000801234ull, fake_orig = 0x45678ull;
        gate_register(fake_ret, "svc", 0x10, fake_orig);
        CHECK(dm_gate_orig_for_ret(fake_ret) == fake_orig, "dm_gate_orig_for_ret hit");
        CHECK(dm_gate_orig_for_ret(0x99990ull) == 0x99990ull, "dm_gate_orig_for_ret miss passthrough");
        uint64_t fake_regs[100]; memset(fake_regs, 0, sizeof fake_regs);
        fake_regs[29] = 0x2222; fake_regs[30] = fake_ret; fake_regs[99] = 0x3333;
        me->svc_pc = fake_ret;
        atomic_store_explicit(&me->svc_regs, fake_regs, memory_order_release);
        hz_ctx_t ctx;
        ctx_fill(me, &ctx);
        atomic_store_explicit(&me->svc_regs, NULL, memory_order_relaxed);
        CHECK(ctx.pc == fake_orig && ctx.fp == 0x2222 && ctx.lr == fake_ret && ctx.sp == 0x3333,
              "ctx_fill resolved lazy orig=%#llx", (unsigned long long)ctx.pc);
    }

    // 4. Inline CNTVCTSS_EL0 _dm_fast_cntpct & SVC 0x1E: 100k single-thread + 4x25k multi-thread + full register torture + slow bounds fallback
    {
        uint64_t frq = 0; __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(frq));
        mach_timebase_info_data_t tb; mach_timebase_info(&tb);
        uint64_t mat_hz = (1000000000ull * tb.denom) / tb.numer;
        uint64_t tol_ticks = (frq == mat_hz) ? 0ull : 2ull;

        for (int ounce = 0; ounce <= 1; ounce++) {
            atomic_store_explicit(&g_ounce_mode, ounce, memory_order_relaxed);
            dm_clock_fast_refresh();
            CHECK(dm_clock_fast.is_ounce == (uint32_t)ounce && atomic_load(&dm_clock_fast.slow_flag) == 0,
                  "ounce=%d clock_fast_refresh", ounce);

            // Full register torture across all 16 NZCV values for BOTH _dm_fast_cntpct and SVC 0x1E
            for (uint32_t nz = 0; nz < 16; nz++) {
                torture_t b, a;
                seed_torture(&b, (uint64_t)nz << 28); a = b;
                uint64_t c0 = dm_clock_reads, lo = guest_ticks();
                uint64_t ticks = w52_run_fast_cntpct(&a, kgate, dm_fast_cntpct);
                uint64_t hi = guest_ticks();
                CHECK(dm_clock_reads == c0 + 1, "cntpct incremented dm_clock_reads");
                CHECK(ticks + tol_ticks >= lo && ticks <= hi + tol_ticks,
                      "cntpct bracket (ounce=%d lo=%llu got=%llu hi=%llu)", ounce,
                      (unsigned long long)lo, (unsigned long long)ticks, (unsigned long long)hi);
                check_preserved("cntpct_fast", &b, &a, 0u);

                seed_torture(&b, (uint64_t)nz << 28); a = b;
                uint64_t s0 = atomic_load(&g_slow_svc_hits); c0 = dm_clock_reads; lo = guest_ticks();
                w52_run_fast_gate(&a, fast_stub, 0x1Eu);
                hi = guest_ticks();
                CHECK(atomic_load(&g_slow_svc_hits) == s0, "SVC 0x1E stayed on fast path");
                CHECK(a.x[0] == 0 && a.x[1] + tol_ticks >= lo && a.x[1] <= hi + tol_ticks,
                      "SVC 0x1E bracket (ounce=%d lo=%llu got=%llu hi=%llu)", ounce,
                      (unsigned long long)lo, (unsigned long long)a.x[1], (unsigned long long)hi);
                CHECK(dm_clock_reads == c0 + 1, "SVC 0x1E incremented dm_clock_reads");
                check_preserved("svc1e_fast", &b, &a, (1u << 0) | (1u << 1));
            }
        }
        atomic_store_explicit(&g_ounce_mode, 0, memory_order_relaxed);
        dm_clock_fast_refresh();

        // Bounds fallback tests: force tbc_lim expired and mat_min too high -> both paths must fall back cleanly & preserve all regs!
        {
            dm_clock_fast.tbc_lim = 0;
            torture_t b, a; seed_torture(&b, 0x90000000ull); a = b;
            uint64_t ticks = w52_run_fast_cntpct(&a, kgate, dm_fast_cntpct);
            CHECK(ticks > 0 && dm_clock_fast.tbc_lim > 0, "cntpct tbc_lim expiry refreshed via slow path");
            check_preserved("cntpct_slow_lim", &b, &a, 0u);

            dm_clock_fast.mat_min = UINT64_MAX;
            seed_torture(&b, 0xC0000000ull); a = b;
            ticks = w52_run_fast_cntpct(&a, kgate, dm_fast_cntpct);
            CHECK(ticks > 0 && dm_clock_fast.mat_min < UINT64_MAX, "cntpct mat_min underflow refreshed via slow path");
            check_preserved("cntpct_slow_min", &b, &a, 0u);

            dm_clock_fast.tbc_lim = 0;
            uint64_t s0 = atomic_load(&g_slow_svc_hits);
            seed_torture(&b, 0x30000000ull); a = b;
            w52_run_fast_gate(&a, fast_stub, 0x1Eu);
            CHECK(atomic_load(&g_slow_svc_hits) == s0 + 1 && a.x[0] == 0 && dm_clock_fast.tbc_lim > 0,
                  "SVC 0x1E tbc_lim expiry refreshed via slow path");
            check_preserved("svc1e_slow_lim", &b, &a, (1u << 0) | (1u << 1));

            dm_clock_fast.mat_min = UINT64_MAX;
            s0 = atomic_load(&g_slow_svc_hits);
            seed_torture(&b, 0xE0000000ull); a = b;
            w52_run_fast_gate(&a, fast_stub, 0x1Eu);
            CHECK(atomic_load(&g_slow_svc_hits) == s0 + 1 && a.x[0] == 0 && dm_clock_fast.mat_min < UINT64_MAX,
                  "SVC 0x1E mat_min underflow refreshed via slow path");
            check_preserved("svc1e_slow_min", &b, &a, (1u << 0) | (1u << 1));
        }

        // 100k single-thread + 4x25k multi-thread monotonicity & bracket check
        uint64_t prev = 0, bad_mono = 0, bad_br = 0, max_td = 0;
        for (int i = 0; i < 100000; i++) {
            uint64_t lo = guest_ticks();
            uint64_t got = w52_bench_cntpct(kgate, dm_fast_cntpct, 1);
            uint64_t hi = guest_ticks();
            if (got < prev) bad_mono++;
            prev = got;
            uint64_t d = got < lo ? lo - got : (got > hi ? got - hi : 0);
            if (d > max_td) max_td = d;
            if (d > tol_ticks) bad_br++;
        }
        CHECK(bad_mono == 0 && bad_br == 0,
              "100k single-thread CNTVCTSS_EL0 bad_mono=%llu bad_br=%llu max_td=%llu",
              (unsigned long long)bad_mono, (unsigned long long)bad_br, (unsigned long long)max_td);

        pthread_t tth[4]; timer_mt_t ta[4];
        for (int i = 0; i < 4; i++) { memset(&ta[i], 0, sizeof ta[i]); ta[i].tid = i; pthread_create(&tth[i], NULL, timer_mt_worker, &ta[i]); }
        uint64_t mt_mono = 0, mt_br = 0, mt_max = 0;
        for (int i = 0; i < 4; i++) { pthread_join(tth[i], NULL); mt_mono += ta[i].bad_mono; mt_br += ta[i].bad_bracket; if (ta[i].max_tick_diff > mt_max) mt_max = ta[i].max_tick_diff; }
        CHECK(mt_mono == 0 && mt_br == 0, "4x25k MT CNTVCTSS_EL0 bad_mono=%llu bad_br=%llu max_td=%llu",
              (unsigned long long)mt_mono, (unsigned long long)mt_br, (unsigned long long)mt_max);

        // Microbenchmark: inline CNTVCTSS_EL0 vs old 18-GPR+bl _mach_absolute_time+tbc+/625 AND full _dm_gate_static slow path
        const uint64_t N = 5000000ull;
        volatile uint64_t sink = 0;
        dm_clock_fast_refresh();
        uint64_t t0 = now_ns();
        sink ^= w52_bench_old_18gpr_mat(N);
        double old_ns = (double)(now_ns() - t0) / (double)N;

        dm_clock_fast_refresh();
        t0 = now_ns();
        sink ^= w52_bench_cntpct(kgate, dm_fast_cntpct, N);
        double pct_ns = (double)(now_ns() - t0) / (double)N;

        dm_clock_fast_refresh();
        t0 = now_ns();
        sink ^= w52_bench_svc1e(fast_stub, N);
        double s1e_ns = (double)(now_ns() - t0) / (double)N;

        const uint64_t NS = 200000ull;
        atomic_store_explicit(&dm_fast_svc_slow, DM_FAST_SVC_SLOW_HLECOUNT, memory_order_seq_cst);
        t0 = now_ns();
        sink ^= w52_bench_svc1e(fast_stub, NS);
        double static_1e_ns = (double)(now_ns() - t0) / (double)NS;
        atomic_store_explicit(&dm_fast_svc_slow, 0u, memory_order_seq_cst);
        (void)sink;
        printf("BENCH_TIMER cntfrq=%llu mat_hz=%llu static_800b=%.2f ns old_18gpr_mat=%.2f ns cntpct_cntvctss=%.2f ns (%.2fx vs old, %.2fx vs static) svc1e_cntvctss=%.2f ns (%.2fx vs old, %.2fx vs static) mt_max_tick_diff=%llu\n",
               (unsigned long long)frq, (unsigned long long)mat_hz,
               static_1e_ns, old_ns, pct_ns, old_ns / pct_ns, static_1e_ns / pct_ns,
               s1e_ns, old_ns / s1e_ns, static_1e_ns / s1e_ns, (unsigned long long)mt_max);
    }

    // 5. yield_sig() 2-lane CRC32 avalanche + latency speedup vs scalar FNV-1a
    {
        uint64_t regs[31];
        for (int i = 0; i < 31; i++) regs[i] = 0x0123456789abcdefull ^ ((uint64_t)i * 0x9e3779b97f4a7c15ull);
        uint64_t base_sig = yield_sig(regs);
        int collisions = 0;
        for (int r = 19; r <= 28; r++) {
            for (int b = 0; b < 64; b++) {
                regs[r] ^= (1ull << b);
                if (yield_sig(regs) == base_sig) collisions++;
                regs[r] ^= (1ull << b);
            }
        }
        CHECK(collisions == 0, "yield_sig CRC32 single-bit flip collisions=%d", collisions);

        const int NY = 2000000;
        uint64_t acc = 0;
        uint64_t t0 = now_ns();
        for (int i = 0; i < NY; i++) { regs[19] ^= acc; regs[20] += (uint64_t)i; acc = fnv_yield_sig_ref(regs); }
        double fnv_ns = (double)(now_ns() - t0) / (double)NY;
        t0 = now_ns();
        for (int i = 0; i < NY; i++) { regs[19] ^= acc; regs[20] += (uint64_t)i; acc = yield_sig(regs); }
        double crc_ns = (double)(now_ns() - t0) / (double)NY;
        volatile uint64_t sink_y = acc; (void)sink_y;
        printf("BENCH_YIELD_SIG fnv=%.2f ns crc32_2lane=%.2f ns (%.2fx)\n", fnv_ns, crc_ns, fnv_ns / crc_ns);
    }

    printf("W52_FASTGATE_HARNESS checks=%d fails=%d\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
"""

_HARNESS_SVC_C = r"""
#include "dm.h"
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct dm_flags g_flag;
module_t *g_mod;
int g_nmod;
uint64_t g_t0_ns;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;

int dm_sdk_ounce(void) { return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }
module_t *module_of(const void *p) { (void)p; return NULL; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void dm_guest_write_prepare(void *p, size_t n) { (void)p; (void)n; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
int thr_limit_used(void) { return 1; }
uint64_t dm_entropy64(void) { return 0; }
void guest_clock_read_wait(void) {}
uint64_t guest_ticks(void) { return 0; }
uint64_t now_ns(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}
void hle_sf_close_handle(uint32_t h) { (void)h; }
int hle_sf_dispatch(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
void dm_nvn_memory_unmapped(uint64_t a, size_t n) { (void)a; (void)n; }
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
void hlecount_svc(int num) { (void)num; }

#include "hle_svc.c"

static int g_checks, g_fails;
#define CHECK(c, ...) do { \
    g_checks++; \
    if (!(c)) { g_fails++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } \
} while (0)

typedef struct { uint64_t lo, hi; uint32_t n; } ref_pool_t;
static ref_pool_t g_ref[5000];
static int g_nref;

static void ref_share(uint64_t lo, uint64_t sz, int share) {
    uint64_t hi = lo + sz;
    int i = 0; while (i < g_nref && (g_ref[i].lo != lo || g_ref[i].hi != hi)) i++;
    if (share) {
        if (i == g_nref) g_ref[g_nref++] = (ref_pool_t){lo, hi, 0};
        g_ref[i].n++;
    } else if (i < g_nref) {
        if (!--g_ref[i].n) g_ref[i] = g_ref[--g_nref];
    }
}
static int ref_overlap(uint64_t addr, uint64_t sz) {
    uint64_t end = addr + sz;
    for (int i = 0; i < g_nref; i++)
        if (addr < g_ref[i].hi && g_ref[i].lo < end) return 1;
    return 0;
}

static void scalar_guest_zero_ref(uint8_t *a, uint64_t n) {
    for (uint8_t *e = a + n; a < e; a += 4096) {
        uint64_t w[8], any = 0;
        for (size_t i = 0; !any && i < 4096; i += sizeof w) {
            memcpy(w, a + i, sizeof w);
            any = w[0] | w[1] | w[2] | w[3] | w[4] | w[5] | w[6] | w[7];
        }
        if (any) memset(a, 0, 4096);
    }
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return (*s = x);
}

int main(void) {
    // 1. 4,350-pool overlap exactness: disjoint, nested (huge pool enveloping tiny pools), duplicate refcounts, >64 GiB ranges
    uint64_t rng = 0x52525252deadbeefull;
    // Register a huge 256 MiB pool that envelops many small pools inside [2 GiB, 2.25 GiB)
    uint64_t huge_lo = 0x80000000ull, huge_sz = 0x10000000ull;
    dm_device_share((const void *)(uintptr_t)huge_lo, huge_sz, 1);
    ref_share(huge_lo, huge_sz, 1);
    // Duplicate registration (refcount=2)
    dm_device_share((const void *)(uintptr_t)huge_lo, huge_sz, 1);
    ref_share(huge_lo, huge_sz, 1);

    // Register 4,300 small pools scattered across [1 GiB, 32 GiB) leaving [32 GiB, 48 GiB) unshared
    for (int i = 0; i < 4300; i++) {
        uint64_t lo = (0x40000000ull + ((xorshift64(&rng) % 0x7c0000ull) << 12));
        uint64_t sz = ((xorshift64(&rng) % 64u) + 1u) << 12;
        dm_device_share((const void *)(uintptr_t)lo, sz, 1);
        ref_share(lo, sz, 1);
    }
    // Register 50 pools above 64 GiB (tests >64 GiB fallback to O(log N) sorted prefix-max search)
    for (int i = 0; i < 50; i++) {
        uint64_t lo = (UINT64_C(1) << 36) + 0x1000000ull * (uint64_t)(i * 3 + 1);
        uint64_t sz = 0x20000ull;
        dm_device_share((const void *)(uintptr_t)lo, sz, 1);
        ref_share(lo, sz, 1);
    }

    // Verify 10,000 queries (random, boundary, nested, unshared region, >64 GiB) against brute-force oracle
    int mismatch = 0;
    for (int q = 0; q < 10000; q++) {
        uint64_t addr, sz;
        if (q < 2000) {
            // Exact boundaries around existing pools
            int idx = q % g_nref;
            int mode = q % 4;
            sz = 0x1000ull;
            if (mode == 0) addr = g_ref[idx].lo - 0x1000ull;
            else if (mode == 1) addr = g_ref[idx].lo;
            else if (mode == 2) addr = g_ref[idx].hi - 0x1000ull;
            else addr = g_ref[idx].hi;
        } else if (q < 4000) {
            // Inside huge enveloping pool (tests prefix max_hi!)
            addr = huge_lo + ((xorshift64(&rng) % (huge_sz >> 12)) << 12);
            sz = 0x4000ull;
        } else if (q < 6000) {
            // Unshared [32 GiB, 48 GiB) region -> O(1) lock-free bitmap reject
            addr = 0x800000000ull + ((xorshift64(&rng) % 0x400000ull) << 12);
            sz = 0x10000ull;
        } else if (q < 8000) {
            // >64 GiB region
            addr = (UINT64_C(1) << 36) + ((xorshift64(&rng) % 0x60000ull) << 12);
            sz = 0x10000ull;
        } else {
            // Random across [1 GiB, 32 GiB)
            addr = 0x40000000ull + ((xorshift64(&rng) % 0x7c0000ull) << 12);
            sz = ((xorshift64(&rng) % 128u) + 1u) << 12;
        }
        int got = device_shared(addr, sz, "test");
        int want = ref_overlap(addr, sz);
        if (got != want) mismatch++;
    }
    CHECK(mismatch == 0, "4350-pool 10k overlap exactness mismatches=%d", mismatch);

    // Remove 1 copy of huge_lo (refcount 2 -> 1): must still overlap!
    dm_device_share((const void *)(uintptr_t)huge_lo, huge_sz, 0);
    ref_share(huge_lo, huge_sz, 0);
    CHECK(device_shared(huge_lo + 0x5000000ull, 0x1000ull, "test") == 1, "refcount=1 still shared");

    // Remove second copy of huge_lo + 1,000 random pools and re-verify 2,000 queries
    dm_device_share((const void *)(uintptr_t)huge_lo, huge_sz, 0);
    ref_share(huge_lo, huge_sz, 0);
    for (int i = 0; i < 1000 && g_nref > 100; i++) {
        uint64_t lo = g_ref[0].lo, sz = g_ref[0].hi - g_ref[0].lo;
        dm_device_share((const void *)(uintptr_t)lo, sz, 0);
        ref_share(lo, sz, 0);
    }
    mismatch = 0;
    for (int q = 0; q < 2000; q++) {
        uint64_t addr = 0x40000000ull + ((xorshift64(&rng) % 0x7c0000ull) << 12);
        uint64_t sz = 0x10000ull;
        if (device_shared(addr, sz, "test") != ref_overlap(addr, sz)) mismatch++;
    }
    CHECK(mismatch == 0, "post-removal 2k overlap exactness mismatches=%d", mismatch);

    // Re-add pools back to 4,350 for clean microbenchmark
    while (g_nref < 4350) {
        uint64_t lo = 0x40000000ull + ((xorshift64(&rng) % 0x7c0000ull) << 12);
        uint64_t sz = 0x10000ull;
        dm_device_share((const void *)(uintptr_t)lo, sz, 1);
        ref_share(lo, sz, 1);
    }

    const int NQ = 100000;
    volatile int sink = 0;
    uint64_t t0 = now_ns();
    for (int i = 0; i < NQ; i++) sink ^= ref_overlap(0x900000000ull + ((uint64_t)(i & 1023) << 12), 0x10000ull);
    double lin_ns = (double)(now_ns() - t0) / (double)NQ;

    t0 = now_ns();
    for (int i = 0; i < NQ; i++) sink ^= device_shared(0x900000000ull + ((uint64_t)(i & 1023) << 12), 0x10000ull, "bench");
    double bmap_ns = (double)(now_ns() - t0) / (double)NQ;

    t0 = now_ns();
    for (int i = 0; i < NQ; i++) sink ^= device_shared((UINT64_C(1) << 36) + 0x50000000ull + ((uint64_t)(i & 1023) << 12), 0x10000ull, "bench");
    double bsearch_ns = (double)(now_ns() - t0) / (double)NQ;
    (void)sink;
    printf("BENCH_DSHARE pools=%d linear=%.2f ns bmap_o1=%.2f ns (%.1fx) bsearch_ologn=%.2f ns (%.1fx)\n",
           g_nref, lin_ns, bmap_ns, lin_ns / bmap_ns, bsearch_ns, lin_ns / bsearch_ns);

    // 2. NEON guest_zero parity & throughput
    const size_t NPAGES = 1024;
    const size_t BUFSZ = NPAGES * 4096;
    uint8_t *buf_neon = aligned_alloc(4096, BUFSZ);
    uint8_t *buf_ref  = aligned_alloc(4096, BUFSZ);
    memset(buf_neon, 0, BUFSZ);
    memset(buf_ref, 0, BUFSZ);
    // Dirty single bytes at tricky offsets across 64 distinct pages
    const size_t offsets[] = {0, 1, 7, 8, 15, 16, 31, 32, 47, 48, 63, 64, 127, 128, 2047, 4094, 4095};
    for (size_t k = 0; k < sizeof(offsets) / sizeof(offsets[0]); k++) {
        size_t pos = k * 4096 + offsets[k];
        buf_neon[pos] = 0x80u;
        buf_ref[pos]  = 0x80u;
    }
    guest_zero(buf_neon, BUFSZ);
    scalar_guest_zero_ref(buf_ref, BUFSZ);
    CHECK(memcmp(buf_neon, buf_ref, BUFSZ) == 0, "NEON guest_zero matches scalar bit-for-bit");
    int nonzero = 0;
    for (size_t i = 0; i < BUFSZ; i++) if (buf_neon[i]) nonzero++;
    CHECK(nonzero == 0, "NEON guest_zero zeroed every dirty page (nonzero=%d)", nonzero);

    // Throughput on clean 4 MiB buffer (hole-preserving scan hot path!)
    const int ITERS = 200;
    t0 = now_ns();
    for (int i = 0; i < ITERS; i++) scalar_guest_zero_ref(buf_ref, BUFSZ);
    double sc_s = (double)(now_ns() - t0) / 1e9;
    t0 = now_ns();
    for (int i = 0; i < ITERS; i++) guest_zero(buf_neon, BUFSZ);
    double ne_s = (double)(now_ns() - t0) / 1e9;
    double gb = (double)(BUFSZ * (size_t)ITERS) / 1e9;
    printf("BENCH_GUEST_ZERO scalar=%.2f GB/s neon=%.2f GB/s (%.2fx)\n", gb / sc_s, gb / ne_s, sc_s / ne_s);

    free(buf_neon);
    free(buf_ref);
    printf("W52_SVC_HARNESS checks=%d fails=%d\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
"""


@unittest.skipUnless(IS_DARWIN_ARM64, "native ARM64 Darwin harness runs on Apple Silicon macOS")
class TestW52NativeArm64HostHarness(unittest.TestCase):
    @staticmethod
    def _ensure_game_profile():
        prof = HOST / "gen" / "0400486024DEC000" / "game_profile.h"
        if not prof.exists():
            subprocess.run(
                ["make", "-C", str(HOST), "game_profile", "GAME=0400486024DEC000"],
                check=True, capture_output=True, text=True,
            )
        return prof.parent

    def test_fastgate_cntvctss_and_park_split_native(self):
        gen_dir = self._ensure_game_profile()
        game_dir = REPO / "dm" / "games" / "0400486024DEC000"
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "t_w52_fg.c"
            exe = Path(tmp) / "t_w52_fg"
            src.write_text(_HARNESS_FASTGATE_C, encoding="utf-8")
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Werror", "-Wno-unused-function",
                f"-I{HOST}", f"-I{gen_dir}", f"-I{game_dir}",
                "-o", str(exe), str(src),
                str(ENTRY_S), str(HLE_C), str(HLE_OS_C), str(HOST / "thread.c"),
                "-lpthread",
            ]
            c = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(c.returncode, 0, c.stdout + c.stderr)
            r = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("fails=0", r.stdout)
            print("\n" + r.stdout.strip())

    def test_dshare_and_neon_guest_zero_native(self):
        gen_dir = self._ensure_game_profile()
        game_dir = REPO / "dm" / "games" / "0400486024DEC000"
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "t_w52_svc.c"
            exe = Path(tmp) / "t_w52_svc"
            src.write_text(_HARNESS_SVC_C, encoding="utf-8")
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Werror", "-Wno-unused-function",
                f"-I{HOST}", f"-I{gen_dir}", f"-I{game_dir}",
                "-o", str(exe), str(src),
                "-framework", "CoreFoundation", "-lpthread",
            ]
            c = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(c.returncode, 0, c.stdout + c.stderr)
            r = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("fails=0", r.stdout)
            print("\n" + r.stdout.strip())


if __name__ == "__main__":
    unittest.main()
