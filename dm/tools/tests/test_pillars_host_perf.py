"""Regression & microbenchmark tests for NX 18 3.0 host-perf optimizations."""
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
HOST = ROOT / "dm" / "host"
CC = "clang"
BASE_FLAGS = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(HOST)]
GAME_FLAGS = [
    "-include", str(HOST / "gen" / "040091C0232EE000" / "game_cfg.h"),
] if (HOST / "gen" / "040091C0232EE000" / "game_cfg.h").exists() else []


def run_cmd(cmd, env=None):
    return subprocess.run(cmd, cwd=str(ROOT), env=env, check=True, text=True, capture_output=True)


class TestHostPerfPillars(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="nx18_host_perf_", dir="/tmp"))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _compile_and_run(self, name, code, extra_flags=None, sanitize=False, print_out=False):
        src = self.tmp / f"{name}.c"
        exe = self.tmp / (f"{name}_san" if sanitize else name)
        src.write_text(code, encoding="utf-8")
        env = dict(os.environ)
        env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
        cmd = [CC, "-O2", *BASE_FLAGS, *(extra_flags or [])]
        if sanitize:
            cmd += ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"]
        cmd += [str(src), "-o", str(exe)]
        run_cmd(cmd, env=env)
        res = run_cmd([str(exe)], env=env)
        if print_out and res.stdout:
            print(res.stdout.strip())
        return res.stdout

    def test_source_contracts(self):
        frame_wg = (HOST / "frame_wg.c").read_text(encoding="utf-8")
        self.assertIn("os_unfair_lock g_wg_lock;", frame_wg)
        self.assertIn("g_wg_open", frame_wg)
        self.assertIn("wg_state_line_t", frame_wg)
        self.assertIn("unsigned __int128", frame_wg)
        self.assertIn("rearm_prealloc", frame_wg)

        hle_time = (HOST / "hle_time.c").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(pthread_mutex_t, g_sys_loc_mu", hle_time)
        self.assertIn("DM_LINE(pthread_mutex_t, g_steady_mu", hle_time)
        self.assertIn("DM_LINE(pthread_mutex_t, g_ctx_mu", hle_time)
        self.assertIn("static _Atomic int64_t v = -2;", hle_time)

        hle_svc = (HOST / "hle_svc.c").read_text(encoding="utf-8")
        self.assertIn("_Alignas(128) uint64_t dm_fast_info_val[32];", hle_svc)
        self.assertIn("dm_fast_info_mask_line_t", hle_svc)
        self.assertIn("if (!guest_clock_pinned()) dm_clock_fast_refresh();", hle_svc)

        hle_fctl = (HOST / "hle_fctl.c").read_text(encoding="utf-8")
        gate_body = hle_fctl.split("static void fctl_gate(", 1)[1]
        self.assertEqual(gate_body.count("now_ns()"), 1)

        hle_thr = (HOST / "hle_thread.c").read_text(encoding="utf-8")
        self.assertIn("yield_to_core_peers_timed", hle_thr)
        self.assertIn("atomic_fetch_add_explicit(&g_preempt_n, 1, memory_order_relaxed)", hle_thr)
        self.assertIn("atomic_fetch_add_explicit(&g_preempt_ns, dt, memory_order_relaxed)", hle_thr)
        self.assertIn("if (atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed) != 0) continue;", hle_thr)
        self.assertIn("if (park_mode() && (dm_thermal_fast() >= 2 || !yield_backoff_ns(el, 0)))", hle_thr)
        self.assertIn("g_cond_wait_rel(&t->cv, &rel)", hle_thr)
        self.assertIn("g_cond_wait_rel(&t->pcv, &rel)", hle_thr)
        # Ensure publish functions use acquire load on g_ep_nwait and relaxed loads on g_ep_slot[i] after seq_cst fence
        for fn in ("dm_evpoll_publish", "dm_syncpoll_publish", "dm_vihist_publish"):
            body = hle_thr.split(f"void {fn}(", 1)[1].split("}", 1)[0]
            self.assertIn("atomic_thread_fence(memory_order_seq_cst)", body)
            self.assertIn("atomic_load_explicit(&g_ep_nwait, memory_order_acquire)", body)
            self.assertIn("atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed)", body)

        hle_c = (HOST / "hle.c").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic int, g_zlib_shadow_cnt, 0);", hle_c)
        self.assertIn("DM_LINE(_Atomic int, g_zstd_dctx_cnt, 0);", hle_c)
        self.assertIn("DM_LINE(_Atomic int, g_zstd_ddict_cnt, 0);", hle_c)

        hle_ue = (HOST / "hle_uemalloc.c").read_text(encoding="utf-8")
        self.assertIn("int64_t d;   // Strictly single-writer", hle_ue)
        self.assertNotIn("atomic_exchange_explicit(&s->d", hle_ue)

        # Verify pure LF and zero new DM_* strings in our diff won't break line endings
        for name in (
            "frame_wg.c", "hle_time.c", "hle_svc.c", "hle_fctl.c",
            "hle_fpslock.c", "hle_uemalloc.c", "hle_os.c", "hle_thread.c", "hle.c",
        ):
            raw = (HOST / name).read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF found in {name}")

    def test_objmap_tombstone_compaction(self):
        code = r'''
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <pthread.h>

#define OM_SIZE (1u << 12)
static struct { _Atomic(const void *) k; _Atomic(void *) v; } g_om[OM_SIZE];
static _Atomic uint32_t g_seq;
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static unsigned om_h(const void *k) { (void)k; return 7; } // force single cluster collisions!

static void om_put(const void *k, void *v) {
    pthread_mutex_lock(&g_mu);
    intptr_t first_tomb = -1; unsigned dst = 0; int found = 0;
    for (unsigned step = 0, i = om_h(k); step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) { dst = i; found = 1; break; }
        if (ck == (const void *)1) { if (first_tomb < 0) first_tomb = (intptr_t)i; }
        else if (!ck) { dst = first_tomb >= 0 ? (unsigned)first_tomb : i; found = 1; break; }
    }
    if (!found && first_tomb >= 0) { dst = (unsigned)first_tomb; found = 1; }
    assert(found);
    uint32_t s = atomic_load_explicit(&g_seq, memory_order_relaxed);
    atomic_store_explicit(&g_seq, s + 1u, memory_order_relaxed);
    atomic_store_explicit(&g_om[dst].k, k, memory_order_relaxed);
    atomic_store_explicit(&g_om[dst].v, v, memory_order_relaxed);
    atomic_store_explicit(&g_seq, s + 2u, memory_order_release);
    pthread_mutex_unlock(&g_mu);
}
static void *om_get(const void *k) {
    for (unsigned step = 0, i = om_h(k); step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) return atomic_load_explicit(&g_om[i].v, memory_order_relaxed);
        if (!ck) return NULL;
    }
    return NULL;
}
static void *om_del(const void *k) {
    pthread_mutex_lock(&g_mu);
    void *r = NULL;
    for (unsigned step = 0, i = om_h(k); step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) {
            r = atomic_load_explicit(&g_om[i].v, memory_order_relaxed);
            uint32_t s = atomic_load_explicit(&g_seq, memory_order_relaxed);
            atomic_store_explicit(&g_seq, s + 1u, memory_order_relaxed);
            atomic_store_explicit(&g_om[i].k, (const void *)1, memory_order_relaxed);
            atomic_store_explicit(&g_om[i].v, NULL, memory_order_relaxed);
            unsigned nxt = (i + 1u) & (OM_SIZE - 1u);
            if (!atomic_load_explicit(&g_om[nxt].k, memory_order_relaxed)) {
                unsigned cur = i;
                for (unsigned back = 0; back < OM_SIZE; back++) {
                    if (atomic_load_explicit(&g_om[cur].k, memory_order_relaxed) != (const void *)1) break;
                    atomic_store_explicit(&g_om[cur].k, NULL, memory_order_relaxed);
                    cur = (cur - 1u) & (OM_SIZE - 1u);
                }
            }
            atomic_store_explicit(&g_seq, s + 2u, memory_order_release);
            break;
        }
        if (!ck) break;
    }
    pthread_mutex_unlock(&g_mu);
    return r;
}
int main(void) {
    static char keys[200];
    // Insert 64 colliding keys, delete middle 32, then delete tail 32 -> all 64 slots clear to NULL!
    for (int i = 0; i < 64; i++) om_put(&keys[i], &keys[i]);
    for (int i = 10; i < 42; i++) assert(om_del(&keys[i]) == &keys[i]);
    // Live keys after middle tombstones must still be found!
    for (int i = 42; i < 64; i++) assert(om_get(&keys[i]) == &keys[i]);
    for (int i = 0; i < 10; i++) assert(om_get(&keys[i]) == &keys[i]);
    for (int i = 42; i < 64; i++) assert(om_del(&keys[i]) == &keys[i]);
    // Tail delete cascaded backwards clearing middle tombstones too!
    for (unsigned s = 17; s < 7 + 64; s++) assert(atomic_load(&g_om[s].k) == NULL);
    for (int i = 0; i < 10; i++) assert(om_get(&keys[i]) == &keys[i]);
    for (int i = 0; i < 10; i++) assert(om_del(&keys[i]) == &keys[i]);
    for (unsigned s = 0; s < OM_SIZE; s++) assert(atomic_load(&g_om[s].k) == NULL);
    printf("objmap_tombstone_compaction: OK\n");
    return 0;
}
'''
        self._compile_and_run("t_objmap_comp", code, sanitize=False)
        self._compile_and_run("t_objmap_comp", code, sanitize=True)

    def test_wg_ns_to_ticks_overflow_and_fpslock_rd_mod_bench(self):
        code = r'''
#include <assert.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static mach_timebase_info_data_t g_tb;
static uint64_t wg_ns_to_ticks(uint64_t ns) {
    if (!g_tb.numer || g_tb.numer == g_tb.denom) return ns;
    return (uint64_t)(((unsigned __int128)ns * (unsigned __int128)g_tb.denom) / (unsigned __int128)g_tb.numer);
}
static int rd(uint64_t a, void *out, size_t n) {
    vm_size_t got = 0;
    return a >= 0x1000 && vm_read_overwrite(mach_task_self(), (vm_address_t)a, n, (vm_address_t)out, &got) == KERN_SUCCESS && got == n;
}
static int rd_mod(const uint8_t *mod_base, size_t mod_size, uint64_t off, void *out, size_t n) {
    if (mod_base && mod_size && off <= mod_size && n <= mod_size - off) {
        memcpy(out, mod_base + off, n);
        return 1;
    }
    return mod_base ? rd((uint64_t)(uintptr_t)(mod_base + off), out, n) : 0;
}
int main(void) {
    // 24 MHz iPhone timebase (125 / 3)
    g_tb.numer = 125; g_tb.denom = 3;
    assert(wg_ns_to_ticks(16666667ull) == 400000ull);
    // Overflow test: old 64-bit ns * 3 wraps at UINT64_MAX/3 (~6.15e18 ns); 128-bit is exact!
    uint64_t big = 10000000000000000000ull;
    assert(wg_ns_to_ticks(big) == 240000000000000000ull);
    // 1 GHz timebase (1 / 1)
    g_tb.numer = 1; g_tb.denom = 1;
    assert(wg_ns_to_ticks(big) == big);

    // rd_mod correctness + bounds fallback + microbenchmark
    static uint8_t buf[4096];
    uint32_t v = 0x12345678u, got = 0;
    memcpy(buf + 64, &v, 4);
    assert(rd_mod(buf, sizeof buf, 64, &got, 4) && got == v);
    assert(!rd_mod(NULL, 0, 0, &got, 4));

    const int N = 200000;
    uint64_t sink = 0;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 0; i < N; i++) { uint32_t x = 0; rd((uint64_t)(uintptr_t)(buf + 64), &x, 4); sink += x; }
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 0; i < N; i++) { uint32_t x = 0; rd_mod(buf, sizeof buf, 64, &x, 4); sink += x; }
    uint64_t t2 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    assert(sink == (uint64_t)N * 2ull * v);
    double vm_ns = (double)(t1 - t0) / N;
    double mod_ns = (double)(t2 - t1) / N;
    assert(mod_ns < vm_ns);
    printf("fpslock_rd_mod: vm_read_overwrite=%.1f ns/read vs rd_mod=%.2f ns/read (%.1fx faster)\n",
           vm_ns, mod_ns, vm_ns / (mod_ns > 0.01 ? mod_ns : 0.01));
    return 0;
}
'''
        self._compile_and_run("t_wg_rdmod", code, sanitize=False, print_out=True)
        self._compile_and_run("t_wg_rdmod", code, sanitize=True)

    def test_uemalloc_single_writer_and_concurrent_trim(self):
        code = r'''
#include <assert.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define USED_BATCH (1 << 20)
static _Atomic int64_t g_used, g_peak;
static void used(int64_t d) {
    int64_t prev = atomic_fetch_add_explicit(&g_used, d, memory_order_relaxed);
    int64_t after = (int64_t)((uint64_t)prev + (uint64_t)d), peak = atomic_load_explicit(&g_peak, memory_order_relaxed);
    if (__builtin_expect(after > peak, 0)) {
        while (after > peak && !atomic_compare_exchange_weak_explicit(&g_peak, &peak, after, memory_order_relaxed, memory_order_relaxed)) {}
    }
}
typedef struct ue_tls_s {
    int64_t d;
    os_unfair_lock lock;
    size_t held_large;
    struct ue_tls_s *next;
} ue_tls_t;
static os_unfair_lock g_reg_mu = OS_UNFAIR_LOCK_INIT;
static ue_tls_t *g_head;
static _Atomic int g_stop;

static void *worker(void *arg) {
    (void)arg;
    ue_tls_t *s = calloc(1, sizeof *s);
    s->lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&g_reg_mu);
    s->next = g_head; g_head = s;
    os_unfair_lock_unlock(&g_reg_mu);

    for (int i = 0; i < 100000; i++) {
        int64_t sz = (i & 7) == 0 ? 4096 : 64;
        int64_t cur = s->d + sz;
        if (cur >= USED_BATCH || cur <= -USED_BATCH) { used(cur); cur = 0; }
        s->d = cur;
        if (sz == 4096) {
            os_unfair_lock_lock(&s->lock);
            s->held_large += (size_t)sz;
            os_unfair_lock_unlock(&s->lock);
        } else {
            cur = s->d - sz;
            if (cur >= USED_BATCH || cur <= -USED_BATCH) { used(cur); cur = 0; }
            s->d = cur;
        }
    }
    os_unfair_lock_lock(&s->lock);
    int64_t rem = (int64_t)s->held_large;
    s->held_large = 0;
    os_unfair_lock_unlock(&s->lock);
    int64_t pending = s->d - rem;
    s->d = 0;
    if (pending) used(pending);
    return NULL;
}
static void *trimmer(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_stop, memory_order_acquire)) {
        os_unfair_lock_lock(&g_reg_mu);
        for (ue_tls_t *s = g_head; s; s = s->next) {
            os_unfair_lock_lock(&s->lock);
            int64_t freed = (int64_t)s->held_large;
            s->held_large = 0;
            os_unfair_lock_unlock(&s->lock);
            if (freed) used(-freed);
        }
        os_unfair_lock_unlock(&g_reg_mu);
        sched_yield();
    }
    return NULL;
}
int main(void) {
    pthread_t tw[8], tr;
    assert(pthread_create(&tr, NULL, trimmer, NULL) == 0);
    for (int i = 0; i < 8; i++) assert(pthread_create(&tw[i], NULL, worker, NULL) == 0);
    for (int i = 0; i < 8; i++) assert(pthread_join(tw[i], NULL) == 0);
    atomic_store_explicit(&g_stop, 1, memory_order_release);
    assert(pthread_join(tr, NULL) == 0);
    assert(atomic_load(&g_used) == 0);
    while (g_head) { ue_tls_t *n = g_head->next; free(g_head); g_head = n; }
    printf("uemalloc_single_writer: g_used=0 exact across 8 workers + trimmer\n");
    return 0;
}
'''
        self._compile_and_run("t_ue_sw", code, sanitize=False, print_out=True)
        self._compile_and_run("t_ue_sw", code, sanitize=True)


if __name__ == "__main__":
    unittest.main()
