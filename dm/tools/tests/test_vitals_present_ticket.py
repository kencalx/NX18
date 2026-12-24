#!/usr/bin/env python3
"""Regression tests for Vitals & on-screen present accounting across window resets,
background discard, dropped-frame bursts, and async queue worker lag/catch-up.

Compiles dm/gfx/nvn/hle_nvn.c + nvn_queue.inc directly with a mocked Metal
present-queue ring (PRING = 1024, monotonic g_pq_in) mirroring nvn_mtl.m.
Verifies both -O2 and -fsanitize=address,undefined builds.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

HARNESS_C = r"""
#define _DARWIN_C_SOURCE
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach_time.h>

#include "hle_nvn.c"

/* Controllable monotonic clock (seconds -> ns) so vitals_tick windows are deterministic. */
static _Atomic uint64_t g_test_now_ns = 10000000000ULL;
uint64_t now_ns(void) { return atomic_load_explicit(&g_test_now_ns, memory_order_relaxed); }
uint64_t guest_ns(void) { return now_ns(); }

/* Minimal host stubs so hle_nvn.c + nvn_queue.inc compile cleanly as pure C. */
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod;
int g_nmod;
void svc_thread_dump(void) {}
void *objc_autoreleasePoolPush(void) { return NULL; }
void objc_autoreleasePoolPop(void *p) { (void)p; }
void dm_thread_yield(void) {}
int dm_gpu_wait_active(void) { return 0; }
void dm_frame_present(void) {}
void dm_front_gpu_lost(const char *why) { (void)why; }
int dm_front_in_background(void) { return 0; }
void dm_front_fps_cap(int fps) { (void)fps; }
void dm_front_frame_time(double ms) { (void)ms; }
void dm_sleep_poll_wake(void) {}
void dm_nvn_present_tick(void) {}
void dm_gfx_addr_note(uint64_t a, char *note, size_t n) { (void)a; if (note && n) note[0] = 0; }
void (*g_exec_yield)(void);
_Atomic int g_exec_yield_want;

/* Simulated nvn_mtl.m present queue & PRING=1024 presented-time ring. */
#define TEST_PRING 1024
typedef struct { uint64_t n; double t; } test_pres_ent;
static pthread_mutex_t g_tpq_mu = PTHREAD_MUTEX_INITIALIZER;
static test_pres_ent g_tpres[TEST_PRING];
static uint64_t g_tpq_in = 0;
static int g_tdiscard = 0;
static int g_talt_drop = 0;
static int g_tfrozen_pq = 0;
static uint64_t g_tfrozen_val = 0;

void mtl_init(void) {}
void mtl_prepare(void) {}
void mtl_pc_claim(void) {}
void mtl_prog_snapshot(prog_t *dst, const prog_t *src) { memcpy(dst, src, sizeof *dst); }
void mtl_prog_unpin(prog_t *p) { (void)p; }
void mtl_prog_release(prog_t *p) { (void)p; }
void mtl_prog_release_later(uint64_t serial) { (void)serial; }
void mtl_prog_release_drain(void) {}
void mtl_prog_forget(const prog_t *p) { (void)p; }
void mtl_prog_prefetch(const prog_t *p) { (void)p; }
void mtl_tex_init(const tex_t *t) { (void)t; }
int mtl_tex_release(tex_t *t) { (void)t; return 1; }
void mtl_tex_pin(uint64_t serial) { (void)serial; }
void mtl_tex_unpin(uint64_t serial) { (void)serial; }
void mtl_tex_gpu_written(const tex_t *t) { (void)t; }
void mtl_tex_cpu_written(const tex_t *t) { (void)t; }
void mtl_tex_linear_cpu_written(const tex_t *t) { (void)t; }
int mtl_tex_gpu_owned(uint64_t serial) { (void)serial; return 0; }
int mtl_tex_cpu_rewritten(const tex_t *t) { (void)t; return MTL_REWRITE_UPLOADED; }
int mtl_tex_advise_pending(void) { return 0; }
void mtl_tex_submit_advise(const uint8_t *bytes, size_t len) { (void)bytes; (void)len; }
void mtl_reg_tex(int id, const tex_t *t, const view_t *v) { (void)id; (void)t; (void)v; }
void mtl_reg_tex_gone(int id) { (void)id; }
void mtl_reg_image(int id, const tex_t *t, const view_t *v) { (void)id; (void)t; (void)v; }
void mtl_reg_samp(int id, const samp_par *p) { (void)id; (void)p; }
void mtl_read_texels(const tex_t *t, unsigned level, unsigned layer0, const NVNcopyRegion *r, uint8_t *dst, size_t row, size_t img) {
    (void)t; (void)level; (void)layer0; (void)r; (void)dst; (void)row; (void)img;
}
void mtl_sub_begin(void) {}
uint64_t mtl_sub_commit(void) { return 1; }
void mtl_sub_ready(uint64_t ns) { (void)ns; }
void mtl_sub_cpu_limit(uint64_t clk) { (void)clk; }
void mtl_sub_fill(uint64_t dst, uint64_t n, uint32_t value) { (void)dst; (void)n; (void)value; }
void mtl_sub_copy(uint64_t src, uint64_t dst, uint64_t n) { (void)src; (void)dst; (void)n; }
void mtl_sub_event(volatile uint32_t *val, uint32_t mode, uint32_t v) { (void)val; (void)mode; (void)v; }
void mtl_sub_counter(uint64_t addr, uint32_t type) { (void)addr; (void)type; }
void mtl_pool_add(const void *mem, uint64_t size) { (void)mem; (void)size; }
void mtl_pool_add_flags(const void *mem, uint64_t size, uint32_t flags) { (void)mem; (void)size; (void)flags; }
void mtl_preread(const void *mem, uint64_t size) { (void)mem; (void)size; }
void mtl_pool_addressed(const void *mem, uint64_t size) { (void)mem; (void)size; }
void mtl_pool_addressed_k(const void *mem, uint64_t size, int kind) { (void)mem; (void)size; (void)kind; }
void mtl_pool_unaddress(const void *mem, uint64_t size) { (void)mem; (void)size; }
uint64_t mtl_pool_addr_rem_gen(void) { return 0; }
void mtl_unwire_report(void) {}
void pool_res_classes(char *out, size_t n) { if (out && n) out[0] = 0; }
void mtl_pool_code_address(const void *mem, uint64_t size) { (void)mem; (void)size; }
void mtl_pool_del(const void *mem) { (void)mem; }
void mtl_pool_retire(const void *mem, uint64_t size, uint64_t after) { (void)mem; (void)size; (void)after; }
void mtl_pool_reap(uint64_t oldest) { (void)oldest; }
void mtl_pool_replace(const void *const *del, int ndel, const void *const *add, const uint64_t *size, int nadd) {
    (void)del; (void)ndel; (void)add; (void)size; (void)nadd;
}
void mtl_alias_drop_pool(const void *pool) { (void)pool; }
void mtl_pool_obj_init(const void *pool, int sparse) { (void)pool; (void)sparse; }
void mtl_pool_obj_sparse(const void *pool, int sparse) { (void)pool; (void)sparse; }
void mtl_sp_phys_gone(const void *mem, uint64_t size) { (void)mem; (void)size; }
int mtl_addr(uint64_t addr, uint64_t len, void **buf, uint64_t *off) { (void)addr; (void)len; (void)buf; (void)off; return 0; }
int mtl_addr_known(uint64_t addr, uint64_t len) { (void)addr; (void)len; return 0; }
void mtl_res_counts(uint32_t tick, const char *why) { (void)tick; (void)why; }
void mtl_res_snapshot(mtl_res_count *out) { if (out) memset(out, 0, sizeof *out); }
void mtl_exec(const uint8_t *handle) { (void)handle; }
void mtl_exec_rest(const uint64_t *handles, int n) { (void)handles; (void)n; }
void mtl_exec_has_dispatch(int has) { (void)has; }
void mtl_queue_activate(uint64_t serial) { (void)serial; }
void mtl_queue_forget(uint64_t serial) { (void)serial; }
void mtl_dlss_forget(uint64_t serial) { (void)serial; }
void mtl_set_depth_zero(int on) { (void)on; }
void mtl_set_origin_lower_left(int on) { (void)on; }
void mtl_set_queue_origin_lower_left(int ll) { (void)ll; }
void mtl_set_frame(uint64_t f) { (void)f; }
void mtl_pf_scope(int on) { (void)on; }
uint64_t mtl_present(const tex_t *t, double period_s, const int crop[4], uint64_t *copy) {
    (void)t; (void)period_s; (void)crop; if (copy) *copy = 0;
    pthread_mutex_lock(&g_tpq_mu);
    if (g_tdiscard) { pthread_mutex_unlock(&g_tpq_mu); return 0; }
    uint64_t tk = ++g_tpq_in;
    double tt = (g_talt_drop && (tk & 1)) ? -1.0 : (double)now_ns() / 1e9;
    g_tpres[tk % TEST_PRING] = (test_pres_ent){tk, tt};
    pthread_mutex_unlock(&g_tpq_mu);
    return tk;
}
void mtl_present_wait(uint64_t ticket) { (void)ticket; }
void mtl_present_wait_texture(uint64_t ticket, uint64_t copy) { (void)ticket; (void)copy; }
void mtl_present_progress(uint64_t *queued, uint64_t *done) {
    pthread_mutex_lock(&g_tpq_mu);
    uint64_t q = g_tfrozen_pq ? g_tfrozen_val : g_tpq_in;
    if (queued) *queued = q;
    if (done) *done = q;
    pthread_mutex_unlock(&g_tpq_mu);
}
void mtl_present_flush(void) {}
void mtl_present_test_stall(uint64_t ns) { (void)ns; }
int mtl_display_hz(void) { return 60; }
void mtl_set_tex_pool_n(int n) { (void)n; }
void mtl_ub_present(double iv_ms) { (void)iv_ms; }
double mtl_gpu_ms(uint64_t f) { (void)f; return -1.0; }
uint64_t mtl_gpu_busy_ns(void) { return 0; }
void mtl_ab_gpu(uint64_t f, double gpu_ms, double frame_ms) { (void)f; (void)gpu_ms; (void)frame_ms; }
int mtl_gpu_span(uint64_t f, uint64_t *t0, uint64_t *t1) { (void)f; (void)t0; (void)t1; return 0; }
void mtl_stats(uint64_t *passes, uint64_t *draws) { if (passes) *passes = 0; if (draws) *draws = 0; }
void mtl_args_stats(uint64_t *enc, uint64_t *reuse, uint64_t *patch) { if (enc) *enc = 0; if (reuse) *reuse = 0; if (patch) *patch = 0; }
uint64_t mtl_args_partial_stat(void) { return 0; }
uint64_t mtl_args_xpass_stat(void) { return 0; }
int mtl_args_stats_log(uint64_t frame, double frames) { (void)frame; (void)frames; return 0; }
void mtl_use_stats(uint64_t *call, uint64_t *skip) { if (call) *call = 0; if (skip) *skip = 0; }
uint64_t mtl_drawable_ns_take(void) { return 0; }
void mtl_bw(uint64_t *load, uint64_t *store, uint64_t *full_rw_passes) { if (load) *load = 0; if (store) *store = 0; if (full_rw_passes) *full_rw_passes = 0; }
uint64_t mtl_udc_saved_bytes(void) { return 0; }
void mtl_wait_stats(uint64_t v[11]) { memset(v, 0, 11 * sizeof(uint64_t)); }
uint64_t mtl_rec_wakes(void) { return 0; }
int mtl_has_window(void) { return 1; }
int mtl_fps_target(void) { return 60; }
int mtl_warm_wait(int timeout_ms) { (void)timeout_ms; return 1; }
int mtl_link_active(void) { return 1; }
int mtl_link_wait_tick(int vsyncs, uint64_t timeout_ns) { (void)vsyncs; (void)timeout_ns; return 0; }
int mtl_link_wait_ticks(int ticks, uint64_t timeout_ns) { (void)ticks; (void)timeout_ns; return 0; }
int mtl_link_rate(void) { return 60; }
void mtl_link_mode_set(int mode) { (void)mode; }
double mtl_presented_time(uint64_t n) {
    pthread_mutex_lock(&g_tpq_mu);
    test_pres_ent e = g_tpres[n % TEST_PRING];
    pthread_mutex_unlock(&g_tpq_mu);
    return e.n == n ? e.t : 0.0;
}
double mtl_presented_shift(uint64_t n) { (void)n; return 0.0; }
int mtl_link_tick(uint64_t n, double *target, double *lead_ms, int *ticks, double *gap_ms) {
    (void)n; (void)target; (void)lead_ms; (void)ticks; (void)gap_ms; return 0;
}
int mtl_link_stalled(void) { return 0; }
int mtl_snap_on(void) { return 0; }
uint64_t mtl_snap_acquire_wait(void) { return 0; }
void mtl_pkg_stats(uint64_t *uploads, uint64_t *reuploads) { if (uploads) *uploads = 0; if (reuploads) *reuploads = 0; }
unsigned mtl_cpu_tex_count(void) { return 0; }
uint64_t mtl_pkg_edge_skips(void) { return 0; }
uint64_t mtl_pkg_miss(void) { return 0; }
uint64_t mtl_upload_ns_take(void) { return 0; }
uint64_t mtl_upload_gpu_ns_take(void) { return 0; }
void mtl_create_stats(uint64_t *lib, uint64_t *pso) { if (lib) *lib = 0; if (pso) *pso = 0; }
int mtl_edge_poll_on(void) { return 0; }
void mtl_pkg_edge_poll_stats(uint64_t *live, uint64_t *checks) { if (live) *live = 0; if (checks) *checks = 0; }
uint64_t mtl_completed_fence(void) { return 1000000; }
uint64_t mtl_last_fence(void) { return 1000000; }
void mtl_pool_stats(uint64_t s[POOL_STATS]) { memset(s, 0, POOL_STATS * sizeof(uint64_t)); }
int mtl_wait(uint64_t fence, uint64_t timeout_ns) { (void)fence; (void)timeout_ns; return 1; }
int mtl_wait_acq(uint64_t fence, uint64_t timeout_ns) { (void)fence; (void)timeout_ns; return 1; }
static volatile uint64_t g_stub_done = 1000000;
const volatile uint64_t *mtl_done_word(void) { return &g_stub_done; }
int mtl_gpu_gone(void) { return 0; }
void mtl_finish(void) {}
void mtl_drain(void) {}
void mtl_wait_state_dump(void) {}
const char *mtl_drain_by(uint64_t by) { (void)by; return NULL; }
uint64_t mtl_res_commit_stuck(uint64_t min_ns, char *out, size_t n) { (void)min_ns; if (out && n) out[0] = 0; return 0; }
void mtl_pso_guard_away(int why, int on) { (void)why; (void)on; }
void mtl_pso_bundle_preopen(void) {}
int mtl_pressure(int level) { (void)level; return 0; }
uint64_t mtl_trim(int level) { (void)level; return 0; }
int mtl_bg_trim_on(void) { return 0; }
void mtl_bg_purge(int bg) { (void)bg; }
int mtl_bg_purge_on(void) { return 0; }
void mtl_arch_save(int wait_ms, int ending) { (void)wait_ms; (void)ending; }
void mtl_arch_hold(void) {}
void mtl_arch_resume(void) {}
void mtl_gpu_keep_suspend(int on) { (void)on; }
void mtl_gpu_keep_hold(int bit, int on) { (void)bit; (void)on; }
void mtl_set_present_cap_fps(int fps) { (void)fps; }
int mtl_arch_wait(int wait_ms) { (void)wait_ms; return 1; }
void mtl_warm_stop(void) {}
void mtl_vbuf_stats(uint64_t *a, uint64_t *b, uint64_t *c, uint64_t *d, uint64_t *e, uint64_t *f) {
    if (a) *a = 0; if (b) *b = 0; if (c) *c = 0; if (d) *d = 0; if (e) *e = 0; if (f) *f = 0;
}
void mtl_ft_stats(uint64_t *a, uint64_t *b) { if (a) *a = 0; if (b) *b = 0; }
void mtl_gpu_probe_tick(void) {}
int mtl_gpu_probe_line(char *out, size_t n) { if (out && n) out[0] = 0; return 0; }
void mtl_present_config(int hz, int mode) { (void)hz; (void)mode; }
void mtl_present_layer(uint32_t w, uint32_t h) { (void)w; (void)h; }
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
void nvn_cap_queue(uint64_t serial, int waits) { (void)serial; (void)waits; }
void nvn_cap_submit(int n, const uint64_t *h) { (void)n; (void)h; }
void nvn_cap_present(const tex_t *t, const int crop[4]) { (void)t; (void)crop; }
void mtl_present_stretch(int on) { (void)on; }
void mtl_present_upscale_set(const char *m) { (void)m; }
void mtl_present_sharpen_set(const char *l) { (void)l; }
void mtl_present_aa_set(const char *m) { (void)m; }
uint64_t mtl_framegen_frames(void) { return 0; }
void mtl_perf_profile_watch(void) {}
void mtl_gpu_stretch_set(double k) { (void)k; }
void mtl_render_scale_note(double v) { (void)v; }
void mtl_create_ns(uint64_t *a, uint64_t *b) { if (a) *a = 0; if (b) *b = 0; }
void mtl_hybrid_stats(uint64_t *a, uint64_t *b, uint64_t *c) { if (a) *a = 0; if (b) *b = 0; if (c) *c = 0; }
uint64_t mtl_upload_bytes(void) { return 0; }
void mtl_pf_take(uint64_t pf[PF_N]) { memset(pf, 0, PF_N * sizeof(uint64_t)); }
int mtl_sop_text(char *b, size_t n) { if (b && n) b[0] = 0; return 0; }
void mtl_lft_take(nvn_lft *out) { if (out) memset(out, 0, sizeof *out); }
int mtl_fstep_gpu_retry_on(void) { return 0; }
int mtl_probe_ramp_on(void) { return 0; }
int dm_focus_now(void) { return 1; }
int dm_detclock_enabled(void) { return 0; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = name ? getenv(name) : NULL;
    if (out && cap) { snprintf(out, cap, "%s", e ? e : ""); }
    return e != NULL;
}
int front_screen_max_fps(void) { return 60; }
int front_screen_capable_fps(void) { return 60; }
int mtl_fg_pacing_active(void) { return 0; }
uint64_t mtl_gpu_probe_last(double *ratio) { if (ratio) *ratio = 1.0; return 0; }
void dm_guest_frame_tick(void) {}
void dm_cheats_present(void) {}
void dm_vi_frame_queued(uint64_t f) { (void)f; }
void dm_vi_frame_ticket(uint64_t f, uint64_t t) { (void)f; (void)t; }

static int g_fail = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        g_fail++; \
    } \
} while (0)

static void init_win(NVNwindow *w, NVNtexture *texs, int interval) {
    NVNwindowBuilder wb;
    memset(&wb, 0, sizeof wb);
    NVNtexture *ptrs[3] = {&texs[0], &texs[1], &texs[2]};
    for (int i = 0; i < 3; i++) {
        tex_t *t = (tex_t *)&texs[i];
        memset(t, 0, sizeof *t);
        t->magic = MAGIC('T', 'E', 'X', 0);
        t->serial = (uint64_t)(100 + i);
        t->d.width = 1920;
        t->d.height = 1080;
        t->d.format = 0x6d;
    }
    ((win_builder_t *)&wb)->ntex = 3;
    ((win_builder_t *)&wb)->nactive = 3;
    ((win_builder_t *)&wb)->interval = interval;
    memcpy(((win_builder_t *)&wb)->tex, ptrs, sizeof ptrs);
    CHECK(h_nvnWindowInitialize(w, &wb) == 1, "nvnWindowInitialize succeeded");
}

static void step_presents(NVNqueue *q, NVNwindow *w, int count, uint64_t step_ns) {
    for (int i = 0; i < count; i++) {
        atomic_fetch_add_explicit(&g_test_now_ns, step_ns, memory_order_relaxed);
        h_nvnQueuePresentTexture(q, w, i % 3);
        nvn_queue_finish((queue_t *)q);
    }
}

int main(void) {
    setenv("DM_DIAG", "0", 1);
    setenv("DM_POWER_DETAIL", "0", 1);
    setenv("DM_LONGFRAME", "0", 1);
    setenv("DM_NVN_PRESENT_FINISH", "0", 1);
    setenv("DM_NVN_ACQ_NEXT", "0", 1);

    NVNqueue q_mem;
    memset(&q_mem, 0, sizeof q_mem);
    queue_t *q = (queue_t *)&q_mem;
    q->magic = MAGIC('Q', 'U', 'E', 'U');
    q->serial = 1;

    NVNtexture texs1[3], texs2[3];
    NVNwindow w1, w2;
    const uint64_t frame60_ns = 16666667ULL;

    dm_vitals_level_set(1);

    /* 1. Window #1 (e.g. LEGO HP launcher NRO nro2): 1,200 presents (> PRING=1024). */
    init_win(&w1, texs1, 1);
    step_presents(&q_mem, &w1, 1200, frame60_ns);
    nvn_vitals v1 = {0};
    CHECK(dm_vitals_read(&v1) == 1, "win1 vitals read");
    CHECK(v1.fps10 >= 580 && v1.fps10 <= 620, "win1 reports ~60 fps");
    printf("TEST1_WIN1_OK fps10=%d\n", v1.fps10);

    /* 2. Window #2 (e.g. LEGO HP game NRO nro1 calling WindowInitialize twice):
          o->presents resets to 0 while g_pq_in is already 1200 (> PRING). */
    init_win(&w2, texs2, 1);
    init_win(&w2, texs2, 1);
    CHECK(((win_t *)&w2)->presents == 0, "win2 presents reset to 0");
    g_presn = 0;
    step_presents(&q_mem, &w2, 130, frame60_ns);
    nvn_vitals v2 = {0};
    CHECK(dm_vitals_read(&v2) == 1, "win2 vitals read");
    CHECK(v2.fps10 >= 580 && v2.fps10 <= 620, "win2 still reports ~60 fps after window reset");
    unsigned non_zero_iv = 0;
    for (unsigned i = 0; i < (g_presn < TWIN ? g_presn : TWIN); i++) {
        if (g_pres_iv[i] > 10.0 && g_pres_iv[i] < 25.0) non_zero_iv++;
    }
    CHECK(non_zero_iv >= 100, "win2 g_pres_iv populated with real ~16.7ms intervals");
    printf("TEST2_MULTIWIN_OK fps10=%d non_zero_iv=%u\n", v2.fps10, non_zero_iv);

    /* 3. Background discard: 30 presents discarded (g_pq_in frozen, o->presents += 30), then resume. */
    pthread_mutex_lock(&g_tpq_mu); g_tdiscard = 1; pthread_mutex_unlock(&g_tpq_mu);
    step_presents(&q_mem, &w2, 30, frame60_ns);
    pthread_mutex_lock(&g_tpq_mu); g_tdiscard = 0; pthread_mutex_unlock(&g_tpq_mu);
    step_presents(&q_mem, &w2, 130, frame60_ns);
    nvn_vitals v3 = {0};
    CHECK(dm_vitals_read(&v3) == 1, "post-bg vitals read");
    CHECK(v3.fps10 >= 580 && v3.fps10 <= 620, "post-bg still reports ~60 fps after discarded presents");
    printf("TEST3_BG_DISCARD_OK fps10=%d\n", v3.fps10);

    /* 4. Alternating dropped frames (ticket n-1 dropped -1, ticket n shown):
          Vitals must still count shown frames (~30 fps) and record ~33.3 ms max gap. */
    pthread_mutex_lock(&g_tpq_mu); g_talt_drop = 1; pthread_mutex_unlock(&g_tpq_mu);
    step_presents(&q_mem, &w2, 150, frame60_ns);
    pthread_mutex_lock(&g_tpq_mu); g_talt_drop = 0; pthread_mutex_unlock(&g_tpq_mu);
    nvn_vitals v4 = {0};
    CHECK(dm_vitals_read(&v4) == 1, "alt-drop vitals read");
    CHECK(v4.fps10 >= 280 && v4.fps10 <= 320, "alt-drop reports ~30 fps instead of 0");
    CHECK(v4.max_gap_100us >= 320 && v4.max_gap_100us <= 350, "alt-drop records ~33.3 ms max gap");
    printf("TEST4_ALT_DROP_OK fps10=%d max_gap_100us=%d\n", v4.fps10, v4.max_gap_100us);

    /* 5. Async worker lag & catch-up: freeze reported pq for 3 frames then unfreeze -> no double count or skip. */
    step_presents(&q_mem, &w2, 130, frame60_ns); /* settle back to 60 fps */
    pthread_mutex_lock(&g_tpq_mu); g_tfrozen_val = g_tpq_in; g_tfrozen_pq = 1; pthread_mutex_unlock(&g_tpq_mu);
    step_presents(&q_mem, &w2, 3, frame60_ns);
    pthread_mutex_lock(&g_tpq_mu); g_tfrozen_pq = 0; pthread_mutex_unlock(&g_tpq_mu);
    step_presents(&q_mem, &w2, 127, frame60_ns);
    nvn_vitals v5 = {0};
    CHECK(dm_vitals_read(&v5) == 1, "async-lag vitals read");
    CHECK(v5.fps10 >= 580 && v5.fps10 <= 620, "async-lag catchup keeps exact ~60 fps");
    printf("TEST5_ASYNC_CATCHUP_OK fps10=%d\n", v5.fps10);

    /* 6. g_hold_ring indexed by physical ticket after window reset: interval=2 -> pres_expect_ms == 33.33 ms. */
    h_nvnWindowSetPresentInterval(&w2, 2);
    step_presents(&q_mem, &w2, 20, frame60_ns * 2);
    uint64_t pq_now = 0, pd_now = 0;
    mtl_present_progress(&pq_now, &pd_now);
    double exp_ms = pres_expect_ms(pq_now - 8);
    CHECK(fabs(exp_ms - 1000.0 / 30.0) < 0.2, "pres_expect_ms tracks interval=2 by physical ticket after window reset");
    printf("TEST6_HOLD_RING_OK pq=%llu exp_ms=%.2f\n", (unsigned long long)pq_now, exp_ms);

    if (g_fail) {
        fprintf(stderr, "FAILED %d check(s)\n", g_fail);
        return 1;
    }
    printf("ALL_VITALS_PRESENT_TICKET_TESTS_PASSED\n");
    return 0;
}
"""


class VitalsPresentTicketTest(unittest.TestCase):
    def _compile_and_run(self, label: str, extra_flags: list[str]) -> str:
        with tempfile.TemporaryDirectory(prefix=f"vitals_ticket_{label}_") as tmp:
            src_file = Path(tmp) / "harness.c"
            bin_file = Path(tmp) / "harness"
            src_file.write_text(HARNESS_C, encoding="utf-8")
            cmd = [
                "clang",
                "-O2",
                "-g",
                "-Wno-unused-function",
                "-Wno-unused-const-variable",
                f"-I{NVN_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{HOST_DIR}",
                f"-I{HOST_DIR / 'gen' / '010052A00B5D2000'}",
                f"-I{REPO_ROOT / 'dm' / 'gfx'}",
                *extra_flags,
                str(src_file),
                str(NVN_DIR / "nvn_capture.c"),
                str(NVN_DIR / "nvn_tex.c"),
                str(NVN_DIR / "nvn_dirty.c"),
                str(NVN_DIR / "dm_copy.c"),
                str(NVN_DIR / "dm_copy_ssve.S"),
                str(NVN_DIR / "nvn_entry.S"),
                str(NVN_DIR / "nvn_thunks.S"),
                str(REPO_ROOT / "dm" / "gfx" / "tex" / "nvn_deswizzle.c"),
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(TESTS_DIR / "t_host_stubs.c"),
                "-framework",
                "CoreFoundation",
                "-Wl,-undefined,dynamic_lookup",
                "-o",
                str(bin_file),
                "-lpthread",
            ]
            env = dict(os.environ)
            env["CCACHE_DISABLE"] = "1"
            comp = subprocess.run(cmd, capture_output=True, text=True, env=env)
            self.assertEqual(
                comp.returncode,
                0,
                f"clang ({label}) failed ({comp.returncode}):\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}",
            )
            if "-fsanitize=thread" in extra_flags:
                env["TSAN_OPTIONS"] = "halt_on_error=1:abort_on_error=0"
            run = subprocess.run([str(bin_file)], capture_output=True, text=True, timeout=60, env=env)
            self.assertEqual(
                run.returncode,
                0,
                f"harness ({label}) failed ({run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}",
            )
            return run.stdout

    @unittest.skipUnless(sys.platform == "darwin", "macOS Darwin test")
    def test_vitals_present_ticket_o2(self) -> None:
        out = self._compile_and_run("o2", [])
        for marker in (
            "TEST1_WIN1_OK",
            "TEST2_MULTIWIN_OK",
            "TEST3_BG_DISCARD_OK",
            "TEST4_ALT_DROP_OK",
            "TEST5_ASYNC_CATCHUP_OK",
            "TEST6_HOLD_RING_OK",
            "ALL_VITALS_PRESENT_TICKET_TESTS_PASSED",
        ):
            self.assertIn(marker, out)
        print("\n[vitals_ticket -O2]\n" + out.strip())

    @unittest.skipUnless(sys.platform == "darwin", "macOS Darwin test")
    def test_vitals_present_ticket_tsan(self) -> None:
        out = self._compile_and_run("tsan", ["-fsanitize=thread"])
        self.assertIn("ALL_VITALS_PRESENT_TICKET_TESTS_PASSED", out)
        print("\n[vitals_ticket TSan]\n" + out.strip())


if __name__ == "__main__":
    unittest.main()
