#!/usr/bin/env python3
"""Wave 58 Track W58-2 verification suite:
- Broken host test restoration & hle_os.c signed-subtraction UB fix
- 7 host production race, UAF, and handle-leak fixes:
  1. svcCloseHandle (hle_thread.c) -> hle_sf.c sf_close_session + hle_sf.c in_flight/closing + domain cleanup
     + hle_audren_sv.c sv_close event handle close
  2. hle_thread.c hle_bind_system_event TOCTOU & dm_thread_service_connect 128 B condvar wake
  3. hle_codec_video.c cv_pool::img[i] UAF protection, cv_dec_init OOM/overwrite safety & NEON vld2q_u8 UV de-interleave
  4. hle_audio.c ostream::_Atomic state, h_os_Purge consumer quiesce, QOS_CLASS_UTILITY on au_watchdog
  5. hle_codec.c opus_mgr teardown UAF refcount, pooled opus_req freelist, lock-off decode, symbol cache & fast read
  6. hle_movie_vt.h GOP > 256 clear instead of P-frame eviction
  7. Host memory diet & 128 B isolation across hle_svc.c, loader.c, hle_uemalloc.c, dm_zstd.h, hle_fs.c,
     hle_movie.c, hle_movie_vp9.c, hle_movie_av1.c

Runs static & hygiene contracts on all platforms and compiles + executes native Darwin arm64
multi-threaded verification harnesses on Apple Silicon.
"""

from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
HOST_TESTS_DIR = HOST_DIR / "tests"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
THIRD_PARTY_DIR = REPO / "dm" / "third_party"
IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"

OWNED_C_FILES = (
    "dm/host/hle_thread.c",
    "dm/host/hle_svc.c",
    "dm/host/hle_sf.c",
    "dm/host/hle_os.c",
    "dm/host/hle.c",
    "dm/host/loader.c",
    "dm/host/hle_uemalloc.c",
    "dm/host/dm_zstd.h",
    "dm/host/hle_fs.c",
    "dm/host/hle_movie.c",
    "dm/host/hle_movie_vt.h",
    "dm/host/hle_movie_vp9.c",
    "dm/host/hle_movie_av1.c",
    "dm/host/hle_codec_video.c",
    "dm/host/hle_codec.c",
    "dm/host/hle_audio.c",
    "dm/host/hle_audren_sv.c",
    "dm/host/tests/t_w42_rewriter_fastgate.c",
    "dm/host/tests/t_w45_a20_fastgate_guestfile_romfs.c",
)

OWNED_ALL_FILES = OWNED_C_FILES + (
    "dm/tools/tests/test_w58_host_races_mem_and_media.py",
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
    with tempfile.TemporaryDirectory(prefix=f"w58_t2_{name}_") as td:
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
            "-Wno-unused-function",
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
        ]
        comp = subprocess.run(cmd, capture_output=True, text=True)
        if comp.returncode != 0:
            raise AssertionError(
                f"compile failed for {name}:\ncmd: {' '.join(cmd)}\nstdout:\n{comp.stdout}\nstderr:\n{comp.stderr}"
            )
        env = os.environ.copy()
        if extra_env:
            env.update(extra_env)
        run = subprocess.run([str(bin_path)], capture_output=True, text=True, env=env, timeout=60)
        if run.returncode != 0:
            raise AssertionError(
                f"run failed for {name} (rc={run.returncode}):\nstdout:\n{run.stdout}\nstderr:\n{run.stderr}"
            )
        return run.stdout + run.stderr


C_SF_RACE_HARNESS = r"""
#include "hle.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
static _Atomic int g_closed_handles;
#define DM_HLE_CLOSE_HANDLE_DEFINED 1
void hle_close_handle(uint32_t h) {
    if (h) atomic_fetch_add(&g_closed_handles, 1);
}
uint32_t hle_new_event(uint32_t *w) { if (w) *w = 0x1002; return 0x1001; }

#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#include "hle_sf.c"

typedef struct {
    _Atomic int alive;
    _Atomic int in_answer;
    _Atomic int freed;
    _Atomic int uaf_seen;
} test_ctx_t;

static _Atomic uint32_t g_test_h;
static _Atomic int g_entered_answer;
static _Atomic int g_allow_leave;

static Result slow_answer(sf_req *q) {
    test_ctx_t *c = (test_ctx_t *)q->ctx;
    atomic_fetch_add(&c->in_answer, 1);
    atomic_store_explicit(&g_entered_answer, 1, memory_order_release);
    while (!atomic_load_explicit(&g_allow_leave, memory_order_acquire)) usleep(100);
    if (!atomic_load_explicit(&c->alive, memory_order_acquire)) {
        atomic_store(&c->uaf_seen, 1);
    }
    atomic_fetch_sub(&c->in_answer, 1);
    return RES_OK;
}

static void slow_close(void *ctx) {
    test_ctx_t *c = (test_ctx_t *)ctx;
    assert(atomic_load_explicit(&c->in_answer, memory_order_acquire) == 0);
    atomic_store_explicit(&c->alive, 0, memory_order_release);
    atomic_store_explicit(&c->freed, 1, memory_order_release);
}

static void build_sfci_req(uint32_t *m, int dom, uint32_t cmd) {
    memset(m, 0, 0x100);
    m[0] = 4u;
    m[1] = 16u;
    size_t off = 16;
    if (dom) {
        uint8_t *b = (uint8_t *)m;
        b[off] = 1;
        uint32_t obj = 1;
        memcpy(b + off + 4, &obj, 4);
        off += 16;
    }
    uint32_t *c = (uint32_t *)((uint8_t *)m + off);
    c[0] = 0x49434653u;
    c[1] = 0;
    c[2] = cmd;
    c[3] = 0;
}

static void *sender_thread(void *arg) {
    (void)arg;
    uint32_t msg[64];
    build_sfci_req(msg, 0, 1);
    uint32_t h = atomic_load_explicit(&g_test_h, memory_order_acquire);
    Result r = h_sf_Send(h, msg, sizeof msg);
    assert(r == RES_OK);
    return NULL;
}

static _Atomic int g_child_closed;
static void child_close(void *ctx) { (void)ctx; atomic_fetch_add(&g_child_closed, 1); }
static Result dom_move_answer(sf_req *q) {
    q->out_move = sf_session("child", NULL, NULL, child_close);
    q->out_copy = 0x1055u;
    return RES_OK;
}

int main(void) {
    test_ctx_t ctx = {0};
    atomic_store(&ctx.alive, 1);
    uint32_t h = sf_session("race:u", slow_answer, &ctx, slow_close);
    atomic_store_explicit(&g_test_h, h, memory_order_release);
    atomic_store(&g_entered_answer, 0);
    atomic_store(&g_allow_leave, 0);

    pthread_t th;
    assert(pthread_create(&th, NULL, sender_thread, NULL) == 0);
    while (!atomic_load_explicit(&g_entered_answer, memory_order_acquire)) usleep(100);

    // Close while slow_answer is in flight: must defer slow_close until sender returns!
    sf_close_session(h);
    assert(sf_slot(h) < 0);
    assert(atomic_load_explicit(&ctx.freed, memory_order_acquire) == 0);
    assert(atomic_load_explicit(&ctx.alive, memory_order_acquire) == 1);

    atomic_store_explicit(&g_allow_leave, 1, memory_order_release);
    pthread_join(th, NULL);
    assert(atomic_load_explicit(&ctx.uaf_seen, memory_order_acquire) == 0);
    assert(atomic_load_explicit(&ctx.freed, memory_order_acquire) == 1);

    // Verify domain out_move + out_copy cleanup on error
    uint32_t dh = sf_session("dom:u", dom_move_answer, NULL, NULL);
    uint32_t obj = 0;
    assert(h_sf_ToDomain(&obj, dh) == RES_OK && obj == 1);
    uint32_t dmsg[64];
    build_sfci_req(dmsg, 1, 7);
    assert(h_sf_Send(dh, dmsg, sizeof dmsg) == RES_OK);
    assert(atomic_load(&g_child_closed) == 1);
    assert(atomic_load(&g_closed_handles) == 1);
    sf_close_session(dh);
    puts("PASS: sf_race_w58");
    return 0;
}
"""


C_OPUS_MGR_HARNESS = r"""
#include "hle.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;

static pthread_mutex_t g_om_mu = PTHREAD_MUTEX_INITIALIZER;
static struct { const void *k; void *v; } g_om[64];
void *objmap_get(const void *k) {
    pthread_mutex_lock(&g_om_mu);
    void *r = NULL;
    for (int i = 0; i < 64; i++) if (g_om[i].k == k) { r = g_om[i].v; break; }
    pthread_mutex_unlock(&g_om_mu);
    return r;
}
void objmap_put(const void *k, void *v) {
    pthread_mutex_lock(&g_om_mu);
    for (int i = 0; i < 64; i++) if (!g_om[i].k) { g_om[i].k = k; g_om[i].v = v; pthread_mutex_unlock(&g_om_mu); return; }
    abort();
}
void *objmap_del(const void *k) {
    pthread_mutex_lock(&g_om_mu);
    void *r = NULL;
    for (int i = 0; i < 64; i++) if (g_om[i].k == k) { r = g_om[i].v; g_om[i].k = g_om[i].v = NULL; break; }
    pthread_mutex_unlock(&g_om_mu);
    return r;
}
void hle_bind_system_event(void *e, int a) { (void)e; (void)a; }
uint64_t hle_system_event_binding(void *e) { return (uint64_t)(uintptr_t)e; }
int hle_signal_system_event_binding(uint64_t b) { (void)b; return 1; }
#define DM_GUEST_AS_CONTAINS_DEFINED 1
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }

static _Atomic int g_sym_lookups;
static _Atomic int g_decode_calls;
static _Atomic int g_in_decode;
static _Atomic int g_allow_decode_exit;

static size_t fake_wsize(int rate, int ch) { (void)rate; (void)ch; return 256; }
static int fake_init(void *s, int rate, int ch, void *buf, size_t size) {
    (void)s; (void)rate; (void)ch; (void)buf; (void)size; return 0;
}
static void fake_fini(void *s) { (void)s; }
static void fake_reset(void *s) { (void)s; }
static int fake_decode(void *s, size_t *c, int *smp, int16_t *o, size_t osz, const void *i, size_t isz) {
    (void)s; (void)i;
    atomic_store_explicit(&g_in_decode, 1, memory_order_release);
    while (!atomic_load_explicit(&g_allow_decode_exit, memory_order_acquire)) usleep(100);
    *c = isz;
    *smp = 960;
    if (osz >= 960 * 4) memset(o, 0x2a, 960 * 4);
    atomic_fetch_add(&g_decode_calls, 1);
    return 0;
}

void *guest_sym(const char *n) {
    atomic_fetch_add(&g_sym_lookups, 1);
    if (!strcmp(n, "_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii")) return fake_wsize;
    if (!strcmp(n, "_ZN2nn5codec21InitializeOpusDecoderEPNS0_15OpusDecoderTypeEiiPvm")) return fake_init;
    if (!strcmp(n, "_ZN2nn5codec19FinalizeOpusDecoderEPNS0_15OpusDecoderTypeE")) return fake_fini;
    if (!strcmp(n, "_ZN2nn5codec16ResetOpusDecoderEPNS0_15OpusDecoderTypeE")) return fake_reset;
    if (!strcmp(n, "_ZN2nn5codec21DecodeOpusInterleavedEPNS0_15OpusDecoderTypeEPmPiPsmPKvm")) return fake_decode;
    return NULL;
}

#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#undef HLE_FORCE_ALIAS
#define HLE_FORCE_ALIAS(mangled, target, why) typedef int hle_alias_unused_##__LINE__
#include "hle_codec.c"

static uint64_t g_mgr[4];
static uint64_t g_dec[8];
static uint64_t g_ev[8];

static void *exec_worker(void *arg) {
    (void)arg;
    h_codec_HwOpusExecute(g_mgr);
    return NULL;
}

int main(void) {
    assert(h_codec_HwOpusMgrInit(g_mgr, g_ev, 48000, 2, 20000000, 4, 8, NULL, 0) == 0);
    opus_mgr *m = opus_mgr_load(g_mgr);
    assert(m != NULL && m->req_slab != NULL && m->free_reqs != NULL);
    assert(h_codec_HwOpusMgrDecInit(g_dec, 48000, 2, 20000000, g_mgr) == 0);

    // Steady-state pooled opus_req: enqueue -> execute -> dequeue returns node to free_reqs
    uint8_t pkt[32] = {0};
    size_t consumed = 0;
    int16_t pcm[960 * 2];
    int samples = 0;
    atomic_store(&g_allow_decode_exit, 1);
    for (int iter = 0; iter < 16; iter++) {
        assert(h_codec_HwOpusEnqueue(g_dec, &consumed, pkt, sizeof pkt) == 0 && consumed == sizeof pkt);
        assert(h_codec_HwOpusExecute(g_mgr) == 0);
        assert(h_codec_HwOpusDequeue(g_dec, &samples, pcm, sizeof pcm) == 0 && samples == 960);
    }
    // Verify symbol cache bounded guest_sym lookups (<= 6 total even across 16 decode cycles)
    assert(atomic_load(&g_sym_lookups) <= 6);

    // Concurrent Execute (decoding outside m->lock) + Enqueue + HwOpusMgrFini race
    atomic_store(&g_in_decode, 0);
    atomic_store(&g_allow_decode_exit, 0);
    assert(h_codec_HwOpusEnqueue(g_dec, &consumed, pkt, sizeof pkt) == 0);
    pthread_t th;
    assert(pthread_create(&th, NULL, exec_worker, NULL) == 0);
    while (!atomic_load_explicit(&g_in_decode, memory_order_acquire)) usleep(100);

    // Enqueue must NOT block while Execute is decoding outside m->lock!
    assert(h_codec_HwOpusEnqueue(g_dec, &consumed, pkt, sizeof pkt) == 0);
    assert(h_codec_HwOpusMgrUsingIo(g_mgr) == 2);

    // Now race MgrFini while Execute is still inside fake_decode
    atomic_store_explicit(&g_allow_decode_exit, 1, memory_order_release);
    h_codec_HwOpusMgrFini(g_mgr);
    pthread_join(th, NULL);
    h_codec_HwOpusFini(g_dec);
    puts("PASS: opus_mgr_w58");
    return 0;
}
"""


C_UEMALLOC_XTHREAD_HARNESS = r"""
#include "hle.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
#define DM_GUEST_AS_CONTAINS_DEFINED 1
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
int gate_obs_present(int kind) { (void)kind; return 0; }
void gate_obs_set(int kind, void (*fn)(uint64_t *, int)) { (void)kind; (void)fn; }

#include "hle_uemalloc.c"

static _Atomic int g_worker_parked;
static _Atomic int g_trim_finished;
static _Atomic(ue_tls_t *) g_worker_tls;

static void *parked_worker(void *arg) {
    (void)arg;
    void *sm = alloc(256, 16);
    void *lg = alloc(8192, 16);
    assert(sm && lg);
    memset(sm, 0x5a, 256);
    memset(lg, 0xa5, 8192);
    release(sm);
    release(lg);
    atomic_store_explicit(&g_worker_tls, t_ue_tls, memory_order_release);
    atomic_store_explicit(&g_worker_parked, 1, memory_order_release);
    // Stay completely parked (never calling alloc/release) while main trims!
    while (!atomic_load_explicit(&g_trim_finished, memory_order_acquire)) usleep(500);
    return NULL;
}

int main(void) {
    setenv("DM_UE_HEAP_FAST", "1", 1);
    g_zone = malloc_create_zone(0, 0);
    assert(g_zone != NULL);
    zone_ready();

    pthread_t th;
    assert(pthread_create(&th, NULL, parked_worker, NULL) == 0);
    while (!atomic_load_explicit(&g_worker_parked, memory_order_acquire)) usleep(500);

    ue_tls_t *wt = atomic_load_explicit(&g_worker_tls, memory_order_acquire);
    assert(wt != NULL);

    // Trim while worker is parked: large classes 6..11 MUST drain immediately, small classes 0..5 MUST stay intact!
    dm_uemalloc_trim(1);
    int large_left = 0, small_left = 0;
    os_unfair_lock_lock(&wt->lock);
    for (int i = 0; i < k_freed_ring[6].off; i++) if (wt->late[i].p) small_left++;
    for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++) if (wt->late[i].p) large_left++;
    os_unfair_lock_unlock(&wt->lock);
    assert(large_left == 0);
    assert(small_left == 1);

    atomic_store_explicit(&g_trim_finished, 1, memory_order_release);
    pthread_join(th, NULL);
    late_flush();
    malloc_destroy_zone(g_zone);
    g_zone = NULL;
    puts("PASS: uemalloc_xthread_w58");
    return 0;
}
"""


C_ZSTD_PARKED_HARNESS = r"""
#define DM_ZSTD 1
#include "dm_zstd.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static _Atomic int g_ready;
static _Atomic int g_go_release;
static _Atomic int g_trimmed;
static _Atomic(dm_zstd_tls *) g_wtls;

static void *zstd_worker(void *arg) {
    (void)arg;
    int owned = 0;
    uint8_t *sc = dm_zstd_scratch(768u * 1024u, &owned);
    assert(sc != NULL && owned == 0);
    uint32_t cap = 0;
    uint8_t *blk = dm_zstd_take_blk(512u * 1024u, &cap);
    assert(blk != NULL && cap >= 512u * 1024u);
    dm_zstd_give_blk(blk, cap);
    atomic_store_explicit(&g_wtls, dm_zstd_tls_get(), memory_order_release);
    atomic_store_explicit(&g_ready, 1, memory_order_release);
    while (!atomic_load_explicit(&g_go_release, memory_order_acquire)) usleep(500);
    // Mark scratch no longer in use and park
    dm_zstd_scratch_release();
    atomic_store_explicit(&g_ready, 2, memory_order_release);
    while (!atomic_load_explicit(&g_trimmed, memory_order_acquire)) usleep(500);
    return NULL;
}

int main(void) {
    pthread_t th;
    assert(pthread_create(&th, NULL, zstd_worker, NULL) == 0);
    while (atomic_load_explicit(&g_ready, memory_order_acquire) < 1) usleep(500);
    dm_zstd_tls *wt = atomic_load_explicit(&g_wtls, memory_order_acquire);
    assert(wt != NULL);

    // While in_use == 1: spare_blk is freed immediately, but cbuf MUST NOT be freed out from under active caller!
    size_t f1 = dm_zstd_tls_trim_all();
    assert(f1 >= 512u * 1024u);
    pthread_mutex_lock(&wt->mu);
    assert(wt->spare_blk == NULL && wt->cbuf != NULL);
    pthread_mutex_unlock(&wt->mu);

    // Now let worker finish (in_use == 0) and stay parked: cbuf MUST be freed immediately!
    atomic_store_explicit(&g_go_release, 1, memory_order_release);
    while (atomic_load_explicit(&g_ready, memory_order_acquire) < 2) usleep(500);
    size_t f2 = dm_zstd_tls_trim_all();
    assert(f2 >= 768u * 1024u);
    pthread_mutex_lock(&wt->mu);
    assert(wt->spare_blk == NULL && wt->cbuf == NULL);
    pthread_mutex_unlock(&wt->mu);

    atomic_store_explicit(&g_trimmed, 1, memory_order_release);
    pthread_join(th, NULL);
    puts("PASS: zstd_parked_trim_w58");
    return 0;
}
"""


C_SVC_STACK_UNMAP_HARNESS = r"""
#include "hle.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
int dm_sdk_ounce(void) { return 0; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void dm_backtrace(uint64_t fp) { (void)fp; }
void hlecount_svc(int num) { (void)num; }
void guest_clock_read_wait(void) {}
uint64_t guest_ticks(void) { return 0; }
uint64_t now_ns(void) { return 0; }
uint64_t dm_entropy64(void) { return 1; }
int thr_limit_used(void) { return 1; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void dm_guest_write_prepare(void *addr, size_t size) { (void)addr; (void)size; }
void gate_obs_set(int kind, void (*fn)(uint64_t *, int)) { (void)kind; (void)fn; }

#include "hle_svc.c"

static _Atomic int g_lock_held;
static _Atomic int g_release_lock;

static void *lock_holder(void *arg) {
    (void)arg;
    pthread_mutex_lock(&g_map_lock);
    atomic_store_explicit(&g_lock_held, 1, memory_order_release);
    while (!atomic_load_explicit(&g_release_lock, memory_order_acquire)) usleep(500);
    pthread_mutex_unlock(&g_map_lock);
    return NULL;
}

int main(void) {
    setenv("DM_GUEST_FILE", "0", 1);
    setenv("DM_ALIAS_SIZE", "268435456", 1);
    setenv("DM_STACK_SIZE", "67108864", 1);
    uint64_t r[31] = {0};

    // Grow heap by 2 MiB
    r[0] = 0; r[1] = 2u << 20;
    svc_dispatch(0x01, r, 0);
    assert(r[0] == 0);
    uint64_t heap = r[1];

    // Map two stacks sharing one 16 KiB boundary page:
    // S1 = [g_stack + 0x0000, +0x22000) (136 KiB, ends 8 KiB into page 8)
    // S2 = [g_stack + 0x22000, +0x24000) (8 KiB, shares page 8 with S1)
    uint64_t s1_dst = (uint64_t)(uintptr_t)g_stack;
    uint64_t s1_src = heap;
    uint64_t s1_sz  = 0x22000u;
    uint64_t s2_dst = s1_dst + s1_sz;
    uint64_t s2_src = heap + 0x40000u;
    uint64_t s2_sz  = 0x2000u;
    memset((void *)(uintptr_t)s1_src, 0x33, (size_t)s1_sz);
    memset((void *)(uintptr_t)s2_src, 0x77, (size_t)s2_sz);

    r[0] = s1_dst; r[1] = s1_src; r[2] = s1_sz;
    svc_dispatch(0x04, r, 0); assert(r[0] == 0);
    r[0] = s2_dst; r[1] = s2_src; r[2] = s2_sz;
    svc_dispatch(0x04, r, 0); assert(r[0] == 0);

    // Dirty all pages of S1 and S2
    memset((void *)(uintptr_t)s1_dst, 0x44, (size_t)s1_sz);
    memset((void *)(uintptr_t)s2_dst, 0x88, (size_t)s2_sz);

    // Unmap S1: pages 0..7 (0x00000..0x20000) MUST be released (not resident), while shared page 8 MUST stay readable for S2!
    r[0] = s1_dst; r[1] = s1_src; r[2] = s1_sz;
    svc_dispatch(0x05, r, 0); assert(r[0] == 0);
    assert(((const uint8_t *)(uintptr_t)s1_src)[0] == 0x44);
    assert(((const uint8_t *)(uintptr_t)s2_dst)[0] == 0x88);

    char vec[8] = {0};
    assert(mincore((void *)(uintptr_t)s1_dst, 0x20000u, vec) == 0);
    for (int i = 0; i < 8; i++) assert((vec[i] & MINCORE_INCORE) == 0);

    // Now unmap S2: shared page 8 MUST now be released too!
    r[0] = s2_dst; r[1] = s2_src; r[2] = s2_sz;
    svc_dispatch(0x05, r, 0); assert(r[0] == 0);
    assert(((const uint8_t *)(uintptr_t)s2_src)[0] == 0x88);
    char vec8 = 1;
    assert(mincore((void *)(uintptr_t)(s1_dst + 0x20000u), 0x4000u, &vec8) == 0);
    assert((vec8 & MINCORE_INCORE) == 0);

    // Lock-free I_UsedMem / I_UsedNonSys MUST NOT stall while another thread holds g_map_lock!
    pthread_t th;
    assert(pthread_create(&th, NULL, lock_holder, NULL) == 0);
    while (!atomic_load_explicit(&g_lock_held, memory_order_acquire)) usleep(500);
    r[0] = 0; r[1] = I_UsedMem;
    svc_dispatch(0x29, r, 0);
    assert(r[0] == 0 && r[1] == (2u << 20) + DM_GAME_MEM_USED);
    r[0] = 0; r[1] = I_UsedNonSys;
    svc_dispatch(0x29, r, 0);
    assert(r[0] == 0 && r[1] == (2u << 20) + DM_GAME_MEM_USED);
    atomic_store_explicit(&g_release_lock, 1, memory_order_release);
    pthread_join(th, NULL);

    puts("PASS: svc_stack_unmap_w58");
    return 0;
}
"""


C_MEDIA_AND_UB_HARNESS = r"""
#include <arm_neon.h>
#include <assert.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// 1. hle_os.c unsigned offset delta check under UBSan
static int os_offset_changed(int cal_valid, int64_t new_off, int64_t old_off) {
    uint64_t abs_d = (new_off >= old_off)
                         ? ((uint64_t)new_off - (uint64_t)old_off)
                         : ((uint64_t)old_off - (uint64_t)new_off);
    return !cal_valid || abs_d > 1000ull;
}

// 2. NEON stereo f32->s16 interleave parity (hle_movie.c md_vorbis_interleave_f32_to_s16)
static void vorbis_neon(int16_t *o, float *const *pcm, int ns, int ch) {
    int i = 0;
    if (ch == 2) {
        const float *l = pcm[0], *r = pcm[1];
        float32x4_t scale = vdupq_n_f32(32767.0f);
        for (; i + 4 <= ns; i += 4) {
            int16x4_t ls = vqmovn_s32(vcvtq_s32_f32(vmulq_f32(vld1q_f32(l + i), scale)));
            int16x4_t rs = vqmovn_s32(vcvtq_s32_f32(vmulq_f32(vld1q_f32(r + i), scale)));
            int16x4x2_t st = { { ls, rs } };
            vst2_s16(o + i * 2, st);
        }
    }
    for (; i < ns; i++) {
        for (int c = 0; c < ch; c++) {
            float v = pcm[c][i] * 32767.0f;
            if (!(v == v)) v = 0.0f;
            o[i * ch + c] = (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : v);
        }
    }
}
static void vorbis_scalar(int16_t *o, float *const *pcm, int ns, int ch) {
    for (int i = 0; i < ns; i++) {
        for (int c = 0; c < ch; c++) {
            float v = pcm[c][i] * 32767.0f;
            if (!(v == v)) v = 0.0f;
            o[i * ch + c] = (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : v);
        }
    }
}

// 3. NEON UV de-interleave parity (hle_codec_video.c img_copy)
static void uv_deinterleave_neon(const uint8_t *uv, uint8_t *u, uint8_t *v, unsigned cw) {
    unsigned x = 0;
    for (; x + 16 <= cw; x += 16) {
        uint8x16x2_t p = vld2q_u8(uv + 2 * x);
        vst1q_u8(u + x, p.val[0]);
        vst1q_u8(v + x, p.val[1]);
    }
    for (; x < cw; x++) { u[x] = uv[2 * x]; v[x] = uv[2 * x + 1]; }
}

int main(void) {
    // Unsigned offset diff edge cases (no signed UB!)
    assert(os_offset_changed(0, 0, 0) == 1);
    assert(os_offset_changed(1, 500, 0) == 0);
    assert(os_offset_changed(1, -1000, 0) == 0);
    assert(os_offset_changed(1, 1000, 0) == 0);
    assert(os_offset_changed(1, 1001, 0) == 1);
    assert(os_offset_changed(1, -1001, 0) == 1);
    assert(os_offset_changed(1, INT64_MAX, INT64_MIN) == 1);
    assert(os_offset_changed(1, INT64_MIN, INT64_MAX) == 1);

    // Vorbis stereo NEON vs scalar bit-exactness
    float l[23] = {0.0f, -0.0f, 1.0f, -1.0f, 2.0f, -2.0f, 0.5f, -0.5f, NAN, INFINITY, -INFINITY,
                   0.123456f, -0.987654f, 0.99999f, -1.00003f, 1e-7f, -1e-7f, 0.25f, -0.75f, 0.3333f, -0.6666f, 3.5f, -3.5f};
    float r[23] = {-0.25f, 0.75f, -1.5f, 1.5f, NAN, 0.0f, 1.0f, -1.0f, 0.42f, -0.42f, INFINITY,
                   -INFINITY, 0.0001f, -0.0001f, 0.999f, -0.999f, 0.8f, -0.8f, 0.1f, -0.1f, 0.6f, -0.6f, 0.0f};
    float *pcm[2] = {l, r};
    int16_t out_n[46], out_s[46];
    vorbis_neon(out_n, pcm, 23, 2);
    vorbis_scalar(out_s, pcm, 23, 2);
    assert(memcmp(out_n, out_s, sizeof out_n) == 0);

    // UV de-interleave parity across widths 1..131
    uint8_t uv[262], u[131], v[131];
    for (int i = 0; i < 262; i++) uv[i] = (uint8_t)((i * 37 + 13) & 0xff);
    for (unsigned cw = 1; cw <= 131; cw++) {
        memset(u, 0, sizeof u);
        memset(v, 0, sizeof v);
        uv_deinterleave_neon(uv, u, v, cw);
        for (unsigned x = 0; x < cw; x++) {
            assert(u[x] == uv[2 * x] && v[x] == uv[2 * x + 1]);
        }
    }
    puts("PASS: media_and_ub_w58");
    return 0;
}
"""


class TestW58HostStaticContracts(unittest.TestCase):
    def test_owned_files_pure_lf(self) -> None:
        bad: list[tuple[str, int]] = []
        for rel in OWNED_ALL_FILES:
            data = (REPO / rel).read_bytes()
            cr = data.count(b"\r")
            if cr:
                bad.append((rel, cr))
        self.assertEqual(bad, [], f"CRLF found in owned files: {bad}")

    def test_zero_new_or_removed_env_switches(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f"env_switches.py --check failed:\n{proc.stdout}\n{proc.stderr}")

    def test_line128_no_new_unpadded_shared_globals(self) -> None:
        sys.path.insert(0, str(HOST_TESTS_DIR))
        try:
            import line128  # type: ignore[import-not-found]
        finally:
            sys.path.pop(0)
        prod_files = [REPO / rel for rel in OWNED_C_FILES if not rel.startswith("dm/host/tests/")]
        dml = line128.declared(prod_files)
        unpadded = line128.declared_shared(prod_files, dml)
        # Every new W58-2 shared mutex/atomic MUST be in DM_LINE or *_line_ (never in unpadded)
        for name in (
            "g_se_bind_mu",
            "g_enter_sync_line_",
            "g_opus_mgr_mu",
            "g_opus_sym_mu",
            "g_mdec_mu",
            "g_ue_tls_reg_line_",
            "dm_zstd_reg_line_",
            "g_as_ro_line_",
            "g_zone_line_",
            "g_heap_cur",
            "g_heap_seen",
            "g_alias_mapped",
            "g_used",
            "g_peak",
        ):
            self.assertNotIn(name, unpadded, f"{name} must be 128 B cache-line isolated")

    def test_host_tests_restored_and_hle_os_ub_fixed(self) -> None:
        for rel in ("dm/host/hle_thread.c", "dm/host/hle_svc.c"):
            src = _read_text(rel)
            self.assertIn("#ifndef DM_GATE_ORIG_FOR_RET_WEAK_DEFINED", src)
            self.assertIn("#define DM_GATE_ORIG_FOR_RET_WEAK_DEFINED 1", src)

        for rel in ("dm/host/hle.c", "dm/host/hle_fs.c", "dm/host/hle_svc.c", "dm/host/hle_movie.c"):
            src = _read_text(rel)
            self.assertIn("#ifndef DM_COPY_BIG_WEAK_DEFINED", src)
            self.assertIn("#define DM_COPY_BIG_WEAK_DEFINED 1", src)

        for rel in (
            "dm/host/tests/t_w42_rewriter_fastgate.c",
            "dm/host/tests/t_w45_a20_fastgate_guestfile_romfs.c",
        ):
            src = _read_text(rel)
            self.assertIn("int64_t  cntvct_off;", src)
            self.assertIn("uint64_t mat_min;", src)
            self.assertIn("sizeof(dm_clock_fast_view_t) == 128", src)

        os_c = _read_text("dm/host/hle_os.c")
        self.assertIn("uint64_t abs_d = (new_off >= old_off)", os_c)
        self.assertIn("if (!cal_valid || abs_d > 1000ull)", os_c)

    def test_sf_thread_audren_and_audio_race_contracts(self) -> None:
        sf = _read_text("dm/host/hle_sf.c")
        self.assertIn("_Atomic int closing;", sf)
        self.assertIn("int in_flight;", sf)
        self.assertIn("void sf_close_session(uint32_t h)", sf)
        self.assertIn("sf_release_in_flight(i);", sf)
        self.assertIn("sf_close_session(q.out_move);", sf)

        thr = _read_text("dm/host/hle_thread.c")
        self.assertIn("void hle_close_handle(uint32_t h)", thr)
        self.assertIn("if (h >= 0xd0000u && h < 0xd0040u)", thr)
        self.assertIn("if (sf_close_session) sf_close_session(h);", thr)
        self.assertIn("DM_LINE(pthread_mutex_t, g_se_bind_mu, PTHREAD_MUTEX_INITIALIZER);", thr)
        self.assertIn("uint32_t existing = se_find(ev);", thr)
        self.assertIn("g_enter_sync_line_", thr)
        self.assertIn("pthread_cond_timedwait_relative_np(&g_enter_sync_line_.v.cv", thr)
        self.assertNotIn("usleep(50);", thr)
        # Standing W57 invariant: sp_mode() untouched
        self.assertIn(
            "static int sp_mode(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, sp_mode_init); return g_sp_mode; }",
            thr,
        )

        sv = _read_text("dm/host/hle_audren_sv.c")
        self.assertIn("extern void hle_close_handle(uint32_t h) __attribute__((weak));", sv)
        self.assertIn("if (r->ev_r) { hle_close_handle(r->ev_r); r->ev_r = 0; }", sv)
        self.assertIn("if (r->ev_w) { hle_close_handle(r->ev_w); r->ev_w = 0; }", sv)

        au = _read_text("dm/host/hle_audio.c")
        self.assertIn("int cap, queued, nblk;\n    _Atomic int state;", au)
        self.assertIn("dm_host_helper_qos(QOS_CLASS_UTILITY);", au)
        m = re.search(r"h_os_Purge,\s*void\s*\*g\)\s*\{(.*?)\n\}", au, re.S)
        self.assertIsNotNone(m)
        assert m is not None
        purge_body = m.group(1)
        self.assertIn("au_halt(a)", purge_body)
        self.assertIn("null_stop(a)", purge_body)
        self.assertIn("au_release_pending(a)", purge_body)

    def test_video_codec_opus_and_vt_contracts(self) -> None:
        cv = _read_text("dm/host/hle_codec_video.c")
        self.assertIn("pool_img_acquire", cv)
        self.assertIn("pool_img_release", cv)
        self.assertIn("pool_img_swap", cv)
        self.assertIn("if (cv_of(t)) cv_dec_fin(t);", cv)
        self.assertIn("vld2q_u8(uv + 2 * x)", cv)
        self.assertIn("mvpx_decode_deferred", cv)
        self.assertIn("mav1_decode_deferred", cv)

        opus = _read_text("dm/host/hle_codec.c")
        self.assertIn("DM_LINE(pthread_mutex_t, g_opus_mgr_mu, PTHREAD_MUTEX_INITIALIZER);", opus)
        self.assertIn("opus_mgr_retain_dec", opus)
        self.assertIn("opus_mgr_release", opus)
        self.assertIn("m->req_slab", opus)
        self.assertIn("m->free_reqs", opus)
        self.assertIn("opus_sym_cached", opus)
        self.assertIn("dm_guest_as_contains(addr)", opus)

        vt = _read_text("dm/host/hle_movie_vt.h")
        self.assertIn("if (h->count >= MOVIE_VT_HISTORY_MAX)", vt)
        m_vt = re.search(r"static void movie_vt_history_push\([^)]*\)\s*\{(.*?)\n\}", vt, re.S)
        self.assertIsNotNone(m_vt)
        assert m_vt is not None
        self.assertIn("movie_vt_clear(h);", m_vt.group(1))
        self.assertNotIn("memmove(h->samples", m_vt.group(1))

    def test_memory_diet_and_media_contracts(self) -> None:
        svc = _read_text("dm/host/hle_svc.c")
        self.assertIn("svc_as_ro_line_t", svc)
        self.assertIn("g_as_ro_line_", svc)
        self.assertIn("g_big_bss_bytes = big_bss_bytes();", svc)
        self.assertIn("guest_release((uintptr_t)rel_lo, (uintptr_t)rel_hi, 0)", svc)
        self.assertIn("if (size >= 65536u) dm_copy_big((void *)dst", svc)
        self.assertIn("if (size >= 65536u) dm_copy_big((void *)src", svc)
        # Lock-free I_UsedMem / I_UsedNonSys
        m_used = re.search(r"case I_UsedMem:\s*case I_UsedNonSys:\s*\{(.*?)\}", svc, re.S)
        self.assertIsNotNone(m_used)
        assert m_used is not None
        self.assertNotIn("g_map_lock", m_used.group(1))
        # Standing W57 invariant: guest_file_sweep QoS boost/restore intact
        self.assertIn("if (boost_qos) (void)pthread_set_qos_class_self_np(prev_qos, prev_rel);", svc)

        ldr = _read_text("dm/host/loader.c")
        self.assertIn("if (!m->nro) build_symhash(m);", ldr)
        self.assertIn("MADV_FREE_REUSABLE", ldr)
        self.assertIn("free(m->symh);", ldr)
        self.assertIn("nro_reclaim_unloaded(m);", ldr)

        ue = _read_text("dm/host/hle_uemalloc.c")
        self.assertIn("g_zone_line_", ue)
        self.assertIn("#define g_zone (g_zone_line_.g_zone)", ue)
        self.assertIn("g_ue_tls_reg_line_", ue)
        self.assertIn("for (ue_tls_t *s = g_ue_tls_reg_line_.v.head; s; s = s->next_tls)", ue)
        # Standing W57 SMT V safety invariant: small classes 0..5 untouched
        m_trim = re.search(r"static void ue_tls_trim_large\([^)]*\)\s*\{(.*?)\n\}", ue, re.S)
        self.assertIsNotNone(m_trim)
        assert m_trim is not None
        self.assertIn("for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++)", m_trim.group(1))
        self.assertNotIn("for (int i = 0;", m_trim.group(1))

        zstd = _read_text("dm/host/dm_zstd.h")
        self.assertIn("dm_zstd_reg_line_", zstd)
        self.assertIn("dm_zstd_tls_trim_all", zstd)
        self.assertIn("_Atomic int in_use;", zstd)

        fs = _read_text("dm/host/hle_fs.c")
        self.assertIn("dm_zstd_tls_trim_all()", fs)
        self.assertIn("dm_movie_memory_pressure(level)", fs)

        mov = _read_text("dm/host/hle_movie.c")
        self.assertIn("#define MD_INCAP_AUDIO (64u << 10)", mov)
        self.assertIn("void dm_movie_memory_pressure(int level)", mov)
        self.assertIn("mvpx_lock_picture", mov)
        self.assertIn("dm_guest_as_contains(slot_addr)", mov)
        self.assertIn("for (int x = cw; x < w; x++)", mov)
        self.assertIn("if (yn >= 65536u) dm_copy_big(ydst", mov)
        self.assertIn("vst2_s16(o + i * 2, st);", mov)
        self.assertIn("dm_host_helper_qos(QOS_CLASS_UTILITY);", mov)
        self.assertIn("int boost = d->noutq <= 2;", mov)

        vp9 = _read_text("dm/host/hle_movie_vp9.c")
        self.assertIn("int mvpx_decode_deferred(", vp9)
        self.assertIn("int mvpx_lock_picture(", vp9)

        av1 = _read_text("dm/host/hle_movie_av1.c")
        self.assertIn("int mav1_decode_deferred(", av1)


@unittest.skipUnless(IS_DARWIN_ARM64, "Native Darwin arm64 multi-threaded harnesses run on Apple Silicon")
class TestW58HostDarwinRuntime(unittest.TestCase):
    def test_sf_concurrent_send_and_close_race(self) -> None:
        out = _compile_and_run_c("sf_race_w58", C_SF_RACE_HARNESS, extra_flags=("-lpthread",))
        self.assertIn("PASS: sf_race_w58", out)

    def test_opus_mgr_teardown_pool_and_lock_off_decode(self) -> None:
        out = _compile_and_run_c("opus_mgr_w58", C_OPUS_MGR_HARNESS, extra_flags=("-lpthread",))
        self.assertIn("PASS: opus_mgr_w58", out)

    def test_uemalloc_parked_thread_cross_thread_trim(self) -> None:
        out = _compile_and_run_c("uemalloc_xthread_w58", C_UEMALLOC_XTHREAD_HARNESS, extra_flags=("-lpthread",))
        self.assertIn("PASS: uemalloc_xthread_w58", out)

    def test_zstd_parked_thread_trim(self) -> None:
        zstd_dir = THIRD_PARTY_DIR / "zstd"
        zstd_lib = HOST_DIR / "gen" / "zstd" / "libzstd.a"
        zstd_src = zstd_dir / "zstddeclib.c"
        if zstd_lib.exists():
            extra_flags = (f"-I{zstd_dir}", str(zstd_lib), "-lpthread")
        elif zstd_src.exists():
            extra_flags = (f"-I{zstd_dir}", str(zstd_src), "-lpthread")
        else:
            self.skipTest(f"zstd sources not found at {zstd_dir}")
        out = _compile_and_run_c(
            "zstd_parked_w58",
            C_ZSTD_PARKED_HARNESS,
            extra_flags=extra_flags,
        )
        self.assertIn("PASS: zstd_parked_trim_w58", out)

    def test_svc_unmap_stack_page_release_and_lockfree_used_mem(self) -> None:
        out = _compile_and_run_c(
            "svc_stack_unmap_w58",
            C_SVC_STACK_UNMAP_HARNESS,
            extra_flags=("-framework", "CoreFoundation", "-lpthread"),
        )
        self.assertIn("PASS: svc_stack_unmap_w58", out)

    def test_media_neon_and_os_ubsan(self) -> None:
        out = _compile_and_run_c(
            "media_and_ub_w58",
            C_MEDIA_AND_UB_HARNESS,
            extra_flags=("-fsanitize=undefined", "-fno-sanitize-recover=all"),
        )
        self.assertIn("PASS: media_and_ub_w58", out)


if __name__ == "__main__":
    unittest.main()
