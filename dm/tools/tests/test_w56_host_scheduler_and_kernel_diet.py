#!/usr/bin/env python3
"""Wave 56 Track 2 (W56-2) verification suite:
- Host scheduler 256-bucket wait table + 4x64-bit empty-bucket bitmap + pick_more fast paths
  + SignalToAddress(type=2) single-waiter direct wake + CRC32 fnv_mix + inline ystorm/park/backoff_cap (hle_thread.c)
- Inline dm_guest_as_base/size check in dm_bigstack_top with zero-size fallback (hle_svc.c, hle_bigstack.c)
- svc_dispatch fast path: iOS hlecount_svc elision, svc_thread before g_mem_ready acquire gate (hle_svc.c)
- Lock-free per-session 256-bit command bitmap + 4-slot high-cmd CAS cache + atomic domain in hle_sf.c
- _Thread_local ue_tls fast path + clean exit reset in hle_uemalloc.c
- 1-syscall mincore() for <= 1 MiB (<= 64 host pages) + mach_absolute_time() tick timing in dm_copy.c

Runs static/hygiene contracts on all platforms and compiles + executes native Darwin arm64
correctness & concurrency C harnesses on Apple Silicon.
"""

from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
from typing import Any
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
HOST_TESTS_DIR = HOST_DIR / "tests"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"

OWNED_FILES = (
    "dm/host/hle_thread.c",
    "dm/host/hle_svc.c",
    "dm/host/hle_bigstack.c",
    "dm/host/hle_sf.c",
    "dm/host/hle_uemalloc.c",
    "dm/gfx/nvn/dm_copy.c",
    "dm/tools/tests/test_w56_host_scheduler_and_kernel_diet.py",
)


def _read_text(rel_path: str) -> str:
    return (REPO / rel_path).read_text(encoding="utf-8")


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


def _compile_and_run_c(
    name: str,
    code: str,
    extra_srcs: tuple[Path, ...] = (),
    extra_flags: tuple[str, ...] = (),
    extra_env: dict[str, str] | None = None,
) -> str:
    with tempfile.TemporaryDirectory(prefix=f"w56_t2_{name}_") as td:
        tdir = Path(td)
        gdir = _make_game_profile_dir(tdir)
        src_path = tdir / f"{name}.c"
        bin_path = tdir / name
        src_path.write_text(code, encoding="utf-8", newline="\n")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror=implicit-function-declaration",
            "-Werror=int-conversion",
            "-Werror=incompatible-function-pointer-types",
            f"-I{HOST_DIR}",
            f"-I{NVN_DIR}",
            f"-I{gdir}",
            str(src_path),
            *(str(p) for p in extra_srcs),
            *extra_flags,
            "-o",
            str(bin_path),
            "-lpthread",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise AssertionError(
                f"clang failed for {name} (rc={res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        env = dict(os.environ)
        if extra_env:
            env.update(extra_env)
        run = subprocess.run([str(bin_path)], env=env, capture_output=True, text=True, check=False, timeout=60)
        if run.returncode != 0:
            raise AssertionError(
                f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
            )
        return run.stdout


C_THREAD_WBKT_HARNESS = r"""
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "hle_thread.c"

enum { NPOOL = 64 };
static thr_t g_pool[NPOOL];
static uint32_t g_ptag[NPOOL];
static _Atomic uint32_t g_addrs[NPOOL + 8];

static void init_pool(void) {
    if (g_ptag[0]) return;
    g_lock();
    for (int i = 0; i < NPOOL; i++) g_ptag[i] = h_new(O_THREAD, &g_pool[i]);
    g_unlock();
}

static void reset_pool(void) {
    init_pool();
    g_lock();
    g_wait = NULL;
    wbkt_clear_locked();
    for (int i = 0; i < NPOOL; i++) {
        memset(&g_pool[i], 0, sizeof g_pool[i]);
        g_pool[i].handle = g_ptag[i];
        g_pool[i].prio = 44;
        pthread_cond_init(&g_pool[i].cv, NULL);
        pthread_cond_init(&g_pool[i].pcv, NULL);
    }
    g_unlock();
}

static void link_waiter(thr_t *t, int kind) {
    g_lock();
    wbkt_sync_locked();
    t->wkind = kind;
    t->woke = 0;
    t->next = g_wait;
    if (g_wait) g_wait->wprev = &t->next;
    t->wprev = &g_wait;
    g_wait = t;
    t->wseq = ++g_wseq;
    wbkt_link_node_locked(t);
    g_unlock();
}

static int verify_bmap_locked(void) {
    wbkt_sync_locked();
    for (unsigned s = 0; s < WBKT_N; s++) {
        int bit = (g_wbkt_bmap[s >> 6] & (1ull << (s & 63u))) != 0;
        int nonempty = g_wbkt[s] != NULL;
        if (bit != nonempty) return 0;
    }
    return 1;
}

int main(void) {
    assert(WBKT_N == 256 && WBKT_MASK == 255);
    reset_pool();

    // 1. Empty-bucket bitmap fast reject & single-entry fast path
    g_lock();
    assert(verify_bmap_locked());
    for (int i = 0; i < NPOOL; i++) {
        int more = 99;
        assert(pick_more(3, (uint64_t)&g_addrs[i], &more) == NULL && more == 0);
    }
    g_unlock();

    // Link 64 waiters across distinct addresses and kinds 1..3
    for (int i = 0; i < NPOOL; i++) {
        int kind = 1 + (i % 3);
        g_pool[i].prio = 20 + (i % 25);
        if (kind == 2) g_pool[i].wkey = (uint64_t)&g_addrs[i];
        else g_pool[i].waddr = (uint64_t)&g_addrs[i];
        link_waiter(&g_pool[i], kind);
    }
    g_lock();
    assert(verify_bmap_locked());
    for (int i = 0; i < NPOOL; i++) {
        int kind = 1 + (i % 3);
        int more = -1;
        thr_t *got = pick_more(kind, (uint64_t)&g_addrs[i], &more);
        thr_t *ref = pick(kind, (uint64_t)&g_addrs[i]);
        assert(got == ref && got == &g_pool[i] && more == 0);
    }
    // Unlink all and verify every bitmap bit clears
    for (int i = 0; i < NPOOL; i++) {
        wait_unlink(&g_pool[i]);
        g_pool[i].wkind = 0;
        assert(verify_bmap_locked());
    }
    assert(g_wbkt_bmap[0] == 0 && g_wbkt_bmap[1] == 0 && g_wbkt_bmap[2] == 0 && g_wbkt_bmap[3] == 0);
    g_unlock();

    // 2. Unsynced g_wait prepend -> wbkt_rebuild_locked keeps bitmap exact
    reset_pool();
    g_lock();
    g_pool[0].wkind = 3;
    g_pool[0].waddr = (uint64_t)&g_addrs[0];
    g_pool[0].wseq = ++g_wseq;
    g_pool[0].next = g_wait;
    g_wait = &g_pool[0];
    assert(verify_bmap_locked());
    int more0 = -1;
    assert(pick_more(3, (uint64_t)&g_addrs[0], &more0) == &g_pool[0] && more0 == 0);
    g_unlock();

    // 3. SignalToAddress(type=2) direct single-waiter & cnt==1 wake parity
    for (int mode = 0; mode <= 1; mode++) {
        reset_pool();
        g_wait_trim = mode;
        atomic_store(&g_addrs[0], 100);
        // nw == 1, cnt == 1 -> val - 1, wakes single waiter directly
        g_pool[0].prio = 32;
        g_pool[0].waddr = (uint64_t)&g_addrs[0];
        link_waiter(&g_pool[0], 3);
        uint64_t r[32] = {(uint64_t)&g_addrs[0], 2, 100, 1};
        svc_thread_impl(0x35, r, thr_self());
        assert(r[0] == 0 && atomic_load(&g_addrs[0]) == 99 && g_pool[0].woke == 1);
        g_lock(); assert(verify_bmap_locked()); g_unlock();

        // nw == 1, cnt == -1 -> val - 2, wakes single waiter directly
        reset_pool();
        g_wait_trim = mode;
        atomic_store(&g_addrs[0], 100);
        g_pool[0].prio = 32;
        g_pool[0].waddr = (uint64_t)&g_addrs[0];
        link_waiter(&g_pool[0], 3);
        r[0] = (uint64_t)&g_addrs[0]; r[1] = 2; r[2] = 100; r[3] = (uint64_t)(int64_t)-1;
        svc_thread_impl(0x35, r, thr_self());
        assert(r[0] == 0 && atomic_load(&g_addrs[0]) == 98 && g_pool[0].woke == 1);
        g_lock(); assert(verify_bmap_locked()); g_unlock();

        // nw == 3, cnt == 1 -> val unchanged, wakes lowest (prio, wseq) waiter directly
        reset_pool();
        g_wait_trim = mode;
        atomic_store(&g_addrs[0], 50);
        int prios[3] = {44, 28, 28};
        for (int i = 0; i < 3; i++) {
            g_pool[i].prio = prios[i];
            g_pool[i].waddr = (uint64_t)&g_addrs[0];
            link_waiter(&g_pool[i], 3);
        }
        r[0] = (uint64_t)&g_addrs[0]; r[1] = 2; r[2] = 50; r[3] = 1;
        svc_thread_impl(0x35, r, thr_self());
        assert(r[0] == 0 && atomic_load(&g_addrs[0]) == 50);
        assert(g_pool[1].woke == 1 && g_pool[2].woke == 0 && g_pool[0].woke == 0);
        g_lock(); assert(verify_bmap_locked()); g_unlock();

        // Wake remaining 2 with cnt == 2 -> val - 1, wakes both
        r[0] = (uint64_t)&g_addrs[0]; r[1] = 2; r[2] = 50; r[3] = 2;
        svc_thread_impl(0x35, r, thr_self());
        assert(r[0] == 0 && atomic_load(&g_addrs[0]) == 49);
        assert(g_pool[2].woke == 1 && g_pool[0].woke == 1);
        g_lock(); assert(verify_bmap_locked()); g_unlock();
    }

    // 4. fnv_mix determinism & distinctness + inline helpers
    uint64_t h1 = fnv_mix(0x18, 0x1000);
    uint64_t h2 = fnv_mix(0x18, 0x1004);
    assert(h1 == fnv_mix(0x18, 0x1000) && h1 != h2);
    assert(yield_backoff_cap() == (uint64_t)g_bo_cap);
    (void)ystorm_mode();
    (void)park_mode();

    printf("W56_THREAD_WBKT_OK\n");
    return 0;
}
"""


C_BIGSTACK_HARNESS = r"""
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>

extern uintptr_t dm_bigstack_top(uintptr_t sp);
extern uintptr_t dm_guest_as_base;
extern size_t dm_guest_as_size;

static _Atomic uintptr_t g_lo, g_hi;
static _Atomic uint64_t g_calls;

int dm_guest_as_contains(uintptr_t a) {
    atomic_fetch_add_explicit(&g_calls, 1, memory_order_relaxed);
    uintptr_t lo = atomic_load_explicit(&g_lo, memory_order_relaxed);
    uintptr_t hi = atomic_load_explicit(&g_hi, memory_order_relaxed);
    return lo && a >= lo && a < hi;
}

int main(void) {
    size_t sz = 65536u;
    uint8_t *m = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(m != MAP_FAILED);
    uintptr_t lo = (uintptr_t)m;
    uintptr_t hi = lo + sz;
    atomic_store(&g_lo, lo);
    atomic_store(&g_hi, hi);

    // Phase 1: dm_guest_as_size == 0 -> falls back to dm_guest_as_contains()
    assert(dm_guest_as_size == 0);
    uint64_t c0 = atomic_load(&g_calls);
    uintptr_t top = dm_bigstack_top(hi - 64);
    assert(top != 0 && (top & 15u) == 0);
    assert(atomic_load(&g_calls) == c0 + 1);
    volatile int local = 0;
    assert(dm_bigstack_top((uintptr_t)&local) == 0);
    assert(atomic_load(&g_calls) == c0 + 2);

    // Phase 2: dm_guest_as_base/size published -> inline check with ZERO dm_guest_as_contains() calls
    dm_guest_as_base = lo;
    __atomic_store_n(&dm_guest_as_size, sz, __ATOMIC_RELEASE);
    uint64_t c1 = atomic_load(&g_calls);
    assert(dm_bigstack_top(lo) == top);
    assert(dm_bigstack_top(hi - 16) == top);
    assert(dm_bigstack_top(lo - 16) == 0);
    assert(dm_bigstack_top(hi) == 0);
    assert(dm_bigstack_top(hi + 4096) == 0);
    assert(dm_bigstack_top((uintptr_t)&local) == 0);
    assert(atomic_load(&g_calls) == c1);

    munmap(m, sz);
    printf("W56_BIGSTACK_INLINE_OK\n");
    return 0;
}
"""


C_SF_HARNESS = r"""
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define DM_LOG_IMPL
#include "hle.h"

static _Atomic uint64_t g_sf_cmd_logs;
void dm_log(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (strstr(buf, " object ") && strstr(buf, " command "))
        atomic_fetch_add_explicit(&g_sf_cmd_logs, 1, memory_order_relaxed);
}

#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#include "hle_sf.c"

uint32_t hle_new_event(uint32_t *write_end) {
    if (write_end) *write_end = 0x2001u;
    return 0x1001u;
}

static Result send_cmd(uint32_t h, uint32_t *m, unsigned cmd) {
    memset(m, 0xcc, 0x100);
    m[0] = 4; m[1] = 8;
    m[4] = 0x49434653u; m[5] = 0; m[6] = cmd; m[7] = 0;
    return h_sf_Send(h, m, 0x100);
}

static Result send_dom_cmd(uint32_t h, uint32_t *m, uint32_t obj, unsigned cmd) {
    memset(m, 0xcc, 0x100);
    m[0] = 4; m[1] = 16;
    m[4] = 1 | (16u << 16); m[5] = obj; m[6] = 0; m[7] = 0;
    m[8] = 0x49434653u; m[9] = 0; m[10] = cmd; m[11] = 0;
    return h_sf_Send(h, m, 0x100);
}

typedef struct {
    uint32_t h;
    int tid;
} sf_worker_t;

static void *sf_worker_fn(void *arg) {
    sf_worker_t *w = (sf_worker_t *)arg;
    uint32_t m[0x40];
    for (int r = 0; r < 4000; r++) {
        unsigned cmd = (r & 7) == 7 ? (500u + (unsigned)((r >> 3) & 3)) : (unsigned)((r + w->tid) & 31);
        Result rc = send_cmd(w->h, m, cmd);
        assert(rc == RES_OK && m[4] == 0x4f434653u && m[6] == RES_OK);
    }
    return NULL;
}

int main(void) {
    uint32_t m[0x40];

    // 1. Alternating low commands (A, B, A, B x 1000) log ONCE each (2 total, not 2000!)
    uint32_t cam = 0;
    assert(h_cam_Context(&cam) == RES_OK && cam != 0);
    atomic_store(&g_sf_cmd_logs, 0);
    for (int i = 0; i < 1000; i++) {
        assert(send_cmd(cam, m, 3) == RES_OK && m[6] == RES_OK);
        assert(send_cmd(cam, m, 29) == RES_OK && m[6] == 0x7c4u);
    }
    assert(atomic_load(&g_sf_cmd_logs) == 2);

    // 2. Alternating high commands (>= 128) on domain session log ONCE each
    uint32_t notif = 0, obj = 0;
    assert(h_sf_Connect(&notif, "notif:a") == RES_OK && notif != 0);
    assert(h_sf_ToDomain(&obj, notif) == RES_OK && obj == 1);
    atomic_store(&g_sf_cmd_logs, 0);
    for (int i = 0; i < 1000; i++) {
        assert(send_dom_cmd(notif, m, 1, 500) == RES_OK && m[8] == 0x4f434653u);
        assert(send_dom_cmd(notif, m, 1, 520) == RES_OK && m[8] == 0x4f434653u);
    }
    assert(atomic_load(&g_sf_cmd_logs) == 2);

    // 3. Separate obj==0 vs obj!=0 bitmap halves
    atomic_store(&g_sf_cmd_logs, 0);
    assert(send_dom_cmd(notif, m, 0, 7) == RES_OK);
    assert(send_dom_cmd(notif, m, 1, 7) == RES_OK);
    assert(send_dom_cmd(notif, m, 0, 7) == RES_OK);
    assert(send_dom_cmd(notif, m, 1, 7) == RES_OK);
    assert(atomic_load(&g_sf_cmd_logs) == 2);

    // 4. Close clears seen_cmd & seen_hi on slot reuse
    h_sf_Close(cam);
    uint32_t cam2 = 0;
    assert(h_cam_Context(&cam2) == RES_OK && cam2 == cam);
    atomic_store(&g_sf_cmd_logs, 0);
    assert(send_cmd(cam2, m, 3) == RES_OK);
    assert(send_cmd(cam2, m, 3) == RES_OK);
    assert(atomic_load(&g_sf_cmd_logs) == 1);

    // 5. Multi-threaded lock-free stress test (8 threads x 4,000 requests + Dup)
    uint32_t olsc = 0, dup = 0;
    assert(h_sf_Connect(&olsc, "olsc:u") == RES_OK);
    assert(h_sf_Dup(&dup, olsc) == RES_OK && dup != olsc);
    atomic_store(&g_sf_cmd_logs, 0);
    pthread_t th[8];
    sf_worker_t args[8];
    for (int i = 0; i < 8; i++) {
        args[i].h = olsc;
        args[i].tid = i;
        assert(pthread_create(&th[i], NULL, sf_worker_fn, &args[i]) == 0);
    }
    for (int i = 0; i < 8; i++) assert(pthread_join(th[i], NULL) == 0);
    // 32 low cmds (0..31) + 4 high cmds (500..503) == exactly 36 logs across 32,000 concurrent sends!
    assert(atomic_load(&g_sf_cmd_logs) == 36);

    h_sf_Close(dup);
    h_sf_Close(olsc);
    h_sf_Close(cam2);
    h_sf_Close(notif);
    printf("W56_SF_LOCKFREE_OK\n");
    return 0;
}
"""


C_UEMALLOC_HARNESS = r"""
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "hle_uemalloc.c"

module_t *g_mod;
int g_nmod;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
int gate_obs_present(int id) { (void)id; return 0; }
void gate_obs_set(int id, void (*callback)(uint64_t *, int)) { (void)id; (void)callback; }

static void *ue_worker(void *arg) {
    (void)arg;
    assert(t_ue_tls == NULL);
    void *big = m_Malloc(NULL, 1536u * 1024u, 0);
    assert(big != NULL);
    memset(big, 0xA5, 64);
    void *ptrs[32] = {0};
    for (int r = 0; r < 2000; r++) {
        int k = r & 31;
        if (ptrs[k]) {
            m_Free(NULL, ptrs[k]);
            ptrs[k] = NULL;
        }
        size_t n = 16u + (size_t)((r * 37) & 4095);
        ptrs[k] = m_Malloc(NULL, n, 0);
        assert(ptrs[k] != NULL);
        memset(ptrs[k], (int)(r & 0xff), 16);
        assert(t_ue_tls != NULL);
        assert(ue_tls() == t_ue_tls);
        assert(pthread_getspecific(g_ue_key) == t_ue_tls);
    }
    for (int k = 0; k < 32; k++) {
        if (ptrs[k]) m_Free(NULL, ptrs[k]);
    }
    m_Free(NULL, big);
    return NULL;
}

int main(void) {
    g_zone = malloc_create_zone(0, 0);
    assert(g_zone != NULL);
    zone_ready();
    assert(g_fast == 1);

    pthread_t th[8];
    for (int i = 0; i < 8; i++) assert(pthread_create(&th[i], NULL, ue_worker, NULL) == 0);
    for (int i = 0; i < 8; i++) assert(pthread_join(th[i], NULL) == 0);

    late_flush();
    assert(used_now() == 0);
    assert(atomic_load(&g_peak) > 0);
    malloc_destroy_zone(g_zone);
    printf("W56_UEMALLOC_TLS_OK\n");
    return 0;
}
"""


C_DM_COPY_HARNESS = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "dm_copy.c"

int main(void) {
    size_t pg = host_page_size();
    assert(pg >= 4096u);
    size_t sz = 256u << 10; // <= 1 MiB (16 host pages on 16 KiB Apple Silicon)
    assert(sz / pg <= 64u);

    uint8_t *src = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(src != MAP_FAILED);
    for (size_t i = 0; i < sz; i++) src[i] = (uint8_t)((i * 131u) ^ 0x5au);

    dm_copy_big_force(-1);
    char line[512];
    dm_copy_big_text(line, sizeof line); // drain

    // 1. Interior untouched page in <= 1 MiB mmap buffer where first, middle, and last pages ARE touched:
    //    1-syscall mincore() catches the interior non-resident page (page 3) and falls back to memcpy (0.0 MB streamed).
    uint8_t *dst_hole = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(dst_hole != MAP_FAILED);
    size_t npg = sz / pg;
    dst_hole[0] = 1;
    dst_hole[(npg >> 1) * pg] = 2;
    dst_hole[(npg - 1) * pg] = 3;
    dm_copy_big(dst_hole, src, sz, DMC_SPARSE);
    assert(memcmp(dst_hole, src, sz) == 0);
    assert(dm_copy_big_text(line, sizeof line) && strstr(line, "0.0 MB streamed") != NULL);
    assert(strstr(line, " ms (") != NULL);
    munmap(dst_hole, sz);

    // 2. Interior mprotect(PROT_NONE) hole in <= 1 MiB buffer: ssve_chunks() detects it via 1-syscall mincore()
    //    and returns 0 safely without faulting or touching page 3!
    uint8_t *dst_prot = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(dst_prot != MAP_FAILED);
    dst_prot[0] = 1;
    dst_prot[(npg >> 1) * pg] = 2;
    dst_prot[(npg - 1) * pg] = 3;
    assert(mprotect(dst_prot + 3 * pg, pg, PROT_NONE) == 0);
    assert(ssve_chunks(dst_prot, src, sz) == 0);
    munmap(dst_prot, sz);

    // 3. Fully resident <= 1 MiB buffer streams cleanly (when SME2 present) and reports mach_absolute_time() ms
    uint8_t *dst_res = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(dst_res != MAP_FAILED);
    memset(dst_res, 0x33, sz);
    dm_copy_big(dst_res, src, sz, DMC_LINEAR);
    assert(memcmp(dst_res, src, sz) == 0);
    assert(dm_copy_big_text(line, sizeof line) && strstr(line, "linear texture rows 1,") != NULL);
    assert(strstr(line, " ms (") != NULL);
    if (dm_copy_ssve()) assert(strstr(line, "0.0 MB streamed") == NULL);
    munmap(dst_res, sz);

    munmap(src, sz);
    printf("W56_DM_COPY_OK\n");
    return 0;
}
"""


class TestW56StaticAndHygiene(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for rel in OWNED_FILES:
            raw = (REPO / rel).read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {rel}")

    def test_env_switches_clean(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_line128_no_new_unpadded_shared_globals(self) -> None:
        line128_py = HOST_TESTS_DIR / "line128.py"
        if not line128_py.is_file():
            self.skipTest("line128.py not present")
        ns: dict[str, Any] = {"__file__": str(line128_py)}
        exec(compile(line128_py.read_text(encoding="utf-8"), str(line128_py), "exec"), ns)  # noqa: S102
        declared_fn = ns["declared"]
        shared_fn = ns["declared_shared"]
        c_files = [str(REPO / rel) for rel in OWNED_FILES if rel.endswith(".c")]
        dm_lines = declared_fn(c_files)
        shared = shared_fn(c_files, dm_lines)
        self.assertIn("g_sf_mu", dm_lines)
        for sym in ("g_sf_mu", "g_wbkt", "g_wbkt_bmap", "dm_guest_as_base", "dm_guest_as_size", "t_ue_tls"):
            self.assertNotIn(sym, shared, f"W56 symbol {sym} flagged as unpadded shared global: {shared.get(sym)}")
        sf_shared = shared_fn([str(REPO / "dm/host/hle_sf.c")], declared_fn([str(REPO / "dm/host/hle_sf.c")]))
        self.assertEqual(sf_shared, {}, f"unpadded shared globals in hle_sf.c: {sf_shared}")

    def test_hle_thread_contracts(self) -> None:
        src = _read_text("dm/host/hle_thread.c")
        self.assertIn("enum { WBKT_N = 256, WBKT_MASK = 255 };", src)
        self.assertIn("_Alignas(128) static thr_t *g_wbkt[WBKT_N];", src)
        self.assertIn("static uint64_t g_wbkt_bmap[4];", src)
        self.assertIn("memset(g_wbkt_bmap, 0, sizeof g_wbkt_bmap);", src)

        m_pm = re.search(r"static thr_t \*pick_more\(int kind, uint64_t a, int \*more\) \{.*?\n\}", src, re.S)
        assert m_pm is not None
        pm = m_pm.group(0)
        self.assertIn("if (!(g_wbkt_bmap[slot >> 6] & (1ull << (slot & 63))))", pm)
        self.assertIn("!head->bnext", pm)

        # W48 contract: block() ns == 0 fast exit stays before wbkt_sync_locked()
        m_blk = re.search(r"static int64_t block\(thr_t \*t, int kind, int64_t ns\) \{.*?\n\}", src, re.S)
        assert m_blk is not None
        blk = m_blk.group(0)
        self.assertLess(
            blk.index("if (ns == 0) { wait_ov_set(t, NULL); return R_TIMEOUT; }"),
            blk.index("wbkt_sync_locked();"),
        )

        # case 0x35 tracks first_w and directly wakes without pick_more when nw == 1 || (nw > 0 && cnt == 1)
        m_sig = re.search(r"case 0x35: \{.*?\n    \}", src, re.S)
        assert m_sig is not None
        sig = m_sig.group(0)
        self.assertIn("thr_t *first_w = NULL;", sig)
        self.assertIn("nw == 1 || (nw > 0 && cnt == 1)", sig)
        self.assertIn("wake(first_w, 0);", sig)

        # Inline mode readers & CRC32 fnv_mix
        self.assertIn("static inline uint64_t yield_backoff_cap(void)", src)
        self.assertIn("static inline int ystorm_mode(void) {", src)
        self.assertIn("static inline int park_mode(void) {", src)
        self.assertIn("__builtin_expect(m >= 0, 1)", src)
        m_fnv = re.search(r"static inline uint64_t fnv_mix\(uint64_t sig, uint64_t v\) \{.*?\n\}", src, re.S)
        assert m_fnv is not None
        self.assertIn("__crc32cd", m_fnv.group(0))

    def test_hle_svc_and_bigstack_contracts(self) -> None:
        svc = _read_text("dm/host/hle_svc.c")
        self.assertIn("uintptr_t dm_guest_as_base = 0;", svc)
        self.assertIn("size_t dm_guest_as_size = 0;", svc)
        self.assertIn("dm_guest_as_base = (uintptr_t)g_as;", svc)
        self.assertIn("__atomic_store_n(&dm_guest_as_size, g_reserve, __ATOMIC_RELEASE);", svc)

        m_disp = re.search(r"uint64_t svc_dispatch\(int num, uint64_t \*regs, uint64_t orig_addr\) \{.*?switch \(num\)", svc, re.S)
        assert m_disp is not None
        disp = m_disp.group(0)
        self.assertIn("#if !defined(TARGET_OS_IPHONE) || !TARGET_OS_IPHONE", disp)
        self.assertIn("hlecount_svc(num);", disp)
        self.assertLess(disp.index("if (svc_thread(num, regs)) return regs[0];"), disp.index("mem_init();"))
        self.assertIn("atomic_load_explicit(&g_mem_ready, memory_order_acquire)", disp)

        bs = _read_text("dm/host/hle_bigstack.c")
        self.assertIn("extern uintptr_t dm_guest_as_base __attribute__((weak));", bs)
        self.assertIn("extern size_t dm_guest_as_size __attribute__((weak));", bs)
        m_top = re.search(r"uintptr_t dm_bigstack_top\(uintptr_t sp\) \{.*?\n\}", bs, re.S)
        assert m_top is not None
        top = m_top.group(0)
        self.assertIn("dm_guest_as_size", top)
        self.assertIn("sp - dm_guest_as_base", top)
        self.assertIn("dm_guest_as_contains(sp)", top)

    def test_hle_sf_uemalloc_and_dm_copy_contracts(self) -> None:
        sf = _read_text("dm/host/hle_sf.c")
        self.assertIn("_Atomic uint8_t domain;", sf)
        self.assertIn("_Atomic uint64_t seen_cmd[4];", sf)
        self.assertIn("_Atomic uint32_t seen_hi[4];", sf)
        self.assertIn("DM_LINE(pthread_mutex_t, g_sf_mu, PTHREAD_MUTEX_INITIALIZER);", sf)
        m_send = re.search(r'HLE_FORCE\("_ZN2nn2sf4hipc15SendSyncRequest.*?\n\}', sf, re.S)
        assert m_send is not None
        self.assertNotIn("pthread_mutex_lock", m_send.group(0))
        self.assertNotIn("pthread_mutex_unlock", m_send.group(0))
        self.assertIn("atomic_fetch_or_explicit(&g_sf[i].seen_cmd[w]", m_send.group(0))
        self.assertIn("atomic_compare_exchange_strong_explicit(&g_sf[i].seen_hi[k]", m_send.group(0))

        ue = _read_text("dm/host/hle_uemalloc.c")
        self.assertIn("static _Thread_local ue_tls_t *t_ue_tls;", ue)
        self.assertIn("static void ue_tls_exit(void *p) { t_ue_tls = NULL; ue_tls_give_back(p); free(p); }", ue)
        m_tls = re.search(r"static ue_tls_t \*ue_tls\(void\) \{.*?\n\}", ue, re.S)
        assert m_tls is not None
        self.assertIn("if (__builtin_expect(t_ue_tls != NULL, 1)) return t_ue_tls;", m_tls.group(0))
        self.assertIn("t_ue_tls = s;", m_tls.group(0))

        cp = _read_text("dm/gfx/nvn/dm_copy.c")
        self.assertIn("#include <mach/mach_time.h>", cp)
        self.assertNotIn("clock_gettime_nsec_np", cp)
        self.assertIn("if (npages <= 64u)", cp)
        self.assertIn("mincore((const void *)lo, hi - lo, vec64)", cp)
        self.assertIn("mach_absolute_time()", cp)
        self.assertIn("mach_timebase_info(&tb)", cp)


@unittest.skipUnless(IS_DARWIN_ARM64, "Native C harnesses require Darwin arm64")
class TestW56DarwinNativeHarnesses(unittest.TestCase):
    def test_thread_wbkt_bitmap_and_signal_to_address(self) -> None:
        out = _compile_and_run_c(
            "w56_thread_wbkt",
            C_THREAD_WBKT_HARNESS,
            extra_srcs=(HOST_TESTS_DIR / "t_condvar_stub.c",),
            extra_flags=("-Wno-unused-function",),
        )
        self.assertIn("W56_THREAD_WBKT_OK", out)

    def test_bigstack_inline_and_fallback_parity(self) -> None:
        out = _compile_and_run_c(
            "w56_bigstack",
            C_BIGSTACK_HARNESS,
            extra_srcs=(HOST_DIR / "hle_bigstack.c",),
        )
        self.assertIn("W56_BIGSTACK_INLINE_OK", out)

    def test_sf_lockfree_dedup_and_concurrency(self) -> None:
        out = _compile_and_run_c(
            "w56_sf",
            C_SF_HARNESS,
            extra_flags=("-Wno-unused-function",),
        )
        self.assertIn("W56_SF_LOCKFREE_OK", out)

    def test_uemalloc_tls_init_and_exit_cleanup(self) -> None:
        out = _compile_and_run_c(
            "w56_uemalloc",
            C_UEMALLOC_HARNESS,
            extra_flags=("-Wno-unused-function",),
        )
        self.assertIn("W56_UEMALLOC_TLS_OK", out)

    def test_dm_copy_one_syscall_mincore_and_mach_ticks(self) -> None:
        out = _compile_and_run_c(
            "w56_dm_copy",
            C_DM_COPY_HARNESS,
            extra_srcs=(NVN_DIR / "dm_copy_ssve.S",),
            extra_flags=("-Wno-unused-function",),
            extra_env={"DM_SSVE_COPY": "1"},
        )
        self.assertIn("W56_DM_COPY_OK", out)


if __name__ == "__main__":
    unittest.main()
