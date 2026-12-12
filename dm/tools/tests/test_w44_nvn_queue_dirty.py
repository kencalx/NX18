"""Wave 44 Track 3 (W44-3): NVN queue flatten bulk-run consolidation, batch release,
and nvn_dirty MRU span lookup + 64B NEON generation scan acceleration.

Cross-platform static & contract verification (runs everywhere including Windows PC):
  - Pure LF line endings (CR == 0) across all W44-3 owned files.
  - Zero new DM_* environment switches introduced in W44-3 owned files.
  - NQ_SPECIAL mask and OP_COUNT_ == 61 static assert preserved intact for t_nvn.
  - nq_bulk_copy_ok, OP_SET_RT inline snapshot fast path, hoisted compact expansion,
    nq_batch_release / nq_spare_give_batch present in dm/gfx/nvn/nvn_queue.inc.
  - mru_span 64B-aligned 1-entry fast path, 8-page 64B vcgtq_u64 NEON scan, and
    range_t 128B layout static assert preserved in dm/gfx/nvn/nvn_dirty.c.

Darwin-native compiled ARM64 C harnesses (-O2 and -fsanitize=thread TSan on Apple Silicon):
  - Queue harness:
      * Bit-for-bit identical flattened output between DM_NVN_NQ_BULK=1 and =0 across
        mixed OPC_* + OP_BIND_VBUF + OP_MULTI_DRAW + OP_SET_RT + OP_BIND_PROGRAM +
        plain ops + OP_SIGNAL_EVENT.
      * Corrupt OP_BIND_VBUF / OP_MULTI_DRAW / OP_SET_RT / OP_BIND_PROGRAM rejection
        parity via forked child exit.
      * Bananza-shaped draw+vbuf stream bulk-run count reduction (>100x fewer bulk runs)
        and CPU ns/frame speedup (before vs after).
      * Batch free-list release (nq_batch_release / nq_spare_give_batch) with pooled
        and DM_NVN_NODE_POOL=0 fallback + multi-thread TSan stress.
  - Dirty harness:
      * find_span MRU hit + promotion + linear-scan parity across overlapping/nested/retired pools.
      * gen_span_dirty boundary coverage across 1..128 pages, alignment offsets 0..7,
        and full 64-bit unsigned edge values.
      * Multi-thread concurrent stress (4 readers + 1 writer) under -O2 and TSan.
      * Before/after benchmarks for 8-page 64B NEON scan and MRU find_span.
"""

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
GAMES_PY = REPO_ROOT / "dm" / "games" / "game.py"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_QUEUE_INC = NVN_DIR / "nvn_queue.inc"
NVN_DIRTY_C = NVN_DIR / "nvn_dirty.c"
THIS_TEST = Path(__file__).resolve()


QUEUE_HARNESS_C = r"""
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <sys/wait.h>
#include <mach/mach_time.h>

#include "hle_nvn.c"

/* Minimal host & Metal stubs so hle_nvn.c + nvn_queue.inc compile cleanly as pure C
   without ObjC/Metal framework dependencies (fast -O2 and clean TSan). */
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod;
int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
void *objc_autoreleasePoolPush(void) { return NULL; }
void objc_autoreleasePoolPop(void *p) { (void)p; }
uint64_t guest_ns(void) { return now_ns(); }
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

/* Minimal mtl_* stubs for queue flattening and worker tests */
static _Atomic uint64_t g_stub_prog_snaps, g_stub_prog_unpins;
static _Atomic uint64_t g_stub_tex_pins, g_stub_tex_unpins;

void mtl_init(void) {}
void mtl_prepare(void) {}
void mtl_pc_claim(void) {}
void mtl_prog_snapshot(prog_t *dst, const prog_t *src) {
    memcpy(dst, src, sizeof *dst);
    atomic_fetch_add_explicit(&g_stub_prog_snaps, 1, memory_order_relaxed);
}
void mtl_prog_unpin(prog_t *p) { (void)p; atomic_fetch_add_explicit(&g_stub_prog_unpins, 1, memory_order_relaxed); }
void mtl_prog_release(prog_t *p) { (void)p; }
void mtl_prog_release_later(uint64_t serial) { (void)serial; }
void mtl_prog_release_drain(void) {}
void mtl_prog_forget(const prog_t *p) { (void)p; }
void mtl_prog_prefetch(const prog_t *p) { (void)p; }
void mtl_tex_init(const tex_t *t) { (void)t; }
int mtl_tex_release(tex_t *t) { (void)t; return 1; }
void mtl_tex_pin(uint64_t serial) { (void)serial; atomic_fetch_add_explicit(&g_stub_tex_pins, 1, memory_order_relaxed); }
void mtl_tex_unpin(uint64_t serial) { (void)serial; atomic_fetch_add_explicit(&g_stub_tex_unpins, 1, memory_order_relaxed); }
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
    (void)t; (void)period_s; (void)crop; if (copy) *copy = 0; return 1;
}
void mtl_present_wait(uint64_t ticket) { (void)ticket; }
void mtl_present_wait_texture(uint64_t ticket, uint64_t copy) { (void)ticket; (void)copy; }
void mtl_present_progress(uint64_t *queued, uint64_t *done) { if (queued) *queued = 0; if (done) *done = 0; }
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
int mtl_has_window(void) { return 0; }
int mtl_fps_target(void) { return 60; }
int mtl_warm_wait(int timeout_ms) { (void)timeout_ms; return 1; }
int mtl_link_active(void) { return 0; }
int mtl_link_wait_tick(int vsyncs, uint64_t timeout_ns) { (void)vsyncs; (void)timeout_ns; return 0; }
int mtl_link_wait_ticks(int ticks, uint64_t timeout_ns) { (void)ticks; (void)timeout_ns; return 0; }
int mtl_link_rate(void) { return 60; }
void mtl_link_mode_set(int mode) { (void)mode; }
double mtl_presented_time(uint64_t n) { (void)n; return 0.0; }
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

static int g_fail = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        g_fail++; \
    } \
} while (0)

static mach_timebase_info_data_t g_qtb;
static double q_ns_of(uint64_t ticks) {
    return (double)ticks * (double)g_qtb.numer / (double)g_qtb.denom;
}

/* Helper to build a single-chunk control list pointing at [buf, buf+len). */
static void make_single_chunk_ctl(uint64_t *ctl_slot, const uint8_t *buf, size_t len) {
    *ctl_slot = ctl_e(CTL_CHUNK, buf, (uint64_t)len) | CTL_LAST;
}

static uint8_t *emit_rec(uint8_t *dst, uint32_t op, const void *payload, size_t plen) {
    uint32_t sz = (uint32_t)((8 + plen + 7) & ~(size_t)7);
    op_hdr h = {op, sz};
    memcpy(dst, &h, 8);
    if (plen) memcpy(dst + 8, payload, plen);
    size_t pad = (size_t)sz - 8 - plen;
    if (pad) memset(dst + 8 + plen, 0, pad);
    return dst + sz;
}

static void free_job_and_nodes(nq_job *j) {
    for (nq_node *n = j->first, *nx; n; n = nx) { nx = n->next; nq_node_free(n); }
    for (nq_owned *o = j->owned, *nx; o; o = nx) {
        nx = o->next;
        if (o->kind == CAP_K_PROG) mtl_prog_unpin((prog_t *)o->data);
        else if (o->kind == CAP_K_TEX) mtl_tex_unpin(((tex_t *)o->data)->serial);
        free(o);
    }
    free(j->objects.keys);
    free(j->objects.vals);
}

/* Compare two flattened node streams for bit-for-bit parity (comparing snapshotted
   prog_t / tex_t contents and pointer deduplication for OP_BIND_PROGRAM / OP_SET_RT). */
static int compare_jobs_bit_exact(const nq_job *a, const nq_job *b) {
    const nq_node *na = a->first, *nb = b->first;
    int nodes = 0;
    while (na || nb) {
        if (!na || !nb) return 0;
        if (na->kind != nb->kind || na->length != nb->length ||
            na->nsignals != nb->nsignals || na->closed != nb->closed ||
            na->has_dispatch != nb->has_dispatch) return 0;
        for (unsigned i = 0; i < na->nsignals; i++) {
            if (na->signals[i].word != nb->signals[i].word ||
                na->signals[i].mode != nb->signals[i].mode ||
                na->signals[i].value != nb->signals[i].value) return 0;
        }
        size_t off = 0;
        while (off < na->length) {
            op_hdr ha, hb;
            memcpy(&ha, na->bytes + off, 8);
            memcpy(&hb, nb->bytes + off, 8);
            if (ha.op != hb.op || ha.size != hb.size || off + ha.size > na->length) return 0;
            if (ha.op == OP_BIND_PROGRAM) {
                p_bind_program pa, pb;
                memcpy(&pa, na->bytes + off + 8, sizeof pa);
                memcpy(&pb, nb->bytes + off + 8, sizeof pb);
                if (pa.stages != pb.stages) return 0;
                if ((pa.prog == NULL) != (pb.prog == NULL)) return 0;
                if (pa.prog && memcmp(pa.prog, pb.prog, sizeof(prog_t)) != 0) return 0;
            } else if (ha.op == OP_SET_RT) {
                p_set_rt ra, rb;
                memcpy(&ra, na->bytes + off + 8, sizeof ra);
                memcpy(&rb, nb->bytes + off + 8, sizeof rb);
                if (ra.n != rb.n || ra.site != rb.site || ra.has_dview != rb.has_dview) return 0;
                if (memcmp(ra.has_cview, rb.has_cview, sizeof ra.has_cview) != 0) return 0;
                if (memcmp(ra.cview, rb.cview, sizeof ra.cview) != 0) return 0;
                if (memcmp(&ra.dview, &rb.dview, sizeof ra.dview) != 0) return 0;
                for (int i = 0; i < ra.n; i++) {
                    if ((ra.color[i] == NULL) != (rb.color[i] == NULL)) return 0;
                    if (ra.color[i] && memcmp(ra.color[i], rb.color[i], sizeof(tex_t)) != 0) return 0;
                }
                if ((ra.depth == NULL) != (rb.depth == NULL)) return 0;
                if (ra.depth && memcmp(ra.depth, rb.depth, sizeof(tex_t)) != 0) return 0;
                /* Compare any tail bytes beyond p_set_rt verbatim */
                if (ha.size > 8 + sizeof(p_set_rt)) {
                    if (memcmp(na->bytes + off + 8 + sizeof(p_set_rt),
                               nb->bytes + off + 8 + sizeof(p_set_rt),
                               ha.size - 8 - sizeof(p_set_rt)) != 0) return 0;
                }
            } else {
                if (memcmp(na->bytes + off, nb->bytes + off, ha.size) != 0) return 0;
            }
            off += ha.size;
        }
        na = na->next;
        nb = nb->next;
        nodes++;
    }
    return nodes > 0;
}

/* ---- Test 1: Bit-for-bit flatten parity across all op families ---- */
static void test_1_flatten_parity(void) {
    static uint8_t cmd_buf[1 << 18] __attribute__((aligned(64)));
    static prog_t prog_a, prog_b;
    static tex_t tex_c0, tex_c1, tex_d0;
    static volatile uint32_t ev_words[2];
    memset(&prog_a, 0, sizeof prog_a); prog_a.magic = MAGIC('P','R','G',0); prog_a.nstage = 2; prog_a.serial = 0x1111;
    memset(&prog_b, 0, sizeof prog_b); prog_b.magic = MAGIC('P','R','G',0); prog_b.nstage = 3; prog_b.serial = 0x2222;
    memset(&tex_c0, 0, sizeof tex_c0); tex_c0.magic = MAGIC('T','E','X',0); tex_c0.serial = 0xaaaa; tex_c0.d.width = 1920; tex_c0.d.height = 1080;
    memset(&tex_c1, 0, sizeof tex_c1); tex_c1.magic = MAGIC('T','E','X',0); tex_c1.serial = 0xbbbb; tex_c1.d.width = 960; tex_c1.d.height = 540;
    memset(&tex_d0, 0, sizeof tex_d0); tex_d0.magic = MAGIC('T','E','X',0); tex_d0.serial = 0xcccc; tex_d0.d.width = 1920; tex_d0.d.height = 1080;

    uint8_t *w = cmd_buf;
    for (int i = 0; i < 64; i++) {
        /* Plain ops */
        p_depth_bounds db = {1, 0.1f, 0.9f};
        w = emit_rec(w, OP_DEPTH_BOUNDS, &db, sizeof db);
        p_line_width lw = {1.5f + (float)(i & 3)};
        w = emit_rec(w, OP_LINE_WIDTH, &lw, sizeof lw);
        p_bind_ubo_small ubo = {1, (uint16_t)(i & 7), 256, 0x100000ull + (uint64_t)i * 256};
        w = emit_rec(w, OP_BIND_UBO_SMALL, &ubo, sizeof ubo);

        /* Canonical OP_BIND_VBUF (varying n: 0, 1, 3, 8) */
        p_bind_vbuf vb;
        memset(&vb, 0, sizeof vb);
        int nv = (i & 3) == 0 ? 0 : (i & 3) == 1 ? 1 : (i & 3) == 2 ? 3 : 8;
        vb.first = i & 3;
        vb.n = nv;
        for (int k = 0; k < nv; k++) { vb.r[k].address = 0x200000ull + (uint64_t)k * 4096; vb.r[k].size = 4096ull + (uint64_t)k * 16; }
        w = emit_rec(w, OP_BIND_VBUF, &vb, offsetof(p_bind_vbuf, r) + sizeof(NVNbufferRange) * (size_t)nv);

        /* OP_MULTI_DRAW (indexed positive stride, non-indexed negative stride, non-indexed positive stride) */
        p_multi_draw md;
        if ((i % 3) == 0) md = (p_multi_draw){0x300000ull, 0x310000ull, 0x320000ull, 24, 16, 4, 1};
        else if ((i % 3) == 1) md = (p_multi_draw){0x300400ull, 0x310000ull, 0, -24, 8, 4, -1};
        else md = (p_multi_draw){0x300000ull, 0x310000ull, 0, 16, 1, 4, -1};
        w = emit_rec(w, OP_MULTI_DRAW, &md, sizeof md);

        /* Compact ops run: OPC_UBO, OPC_BUFS, OPC_VBUFS, OPC_SCISSOR, OPC_STATE, OPC_DRAW_IDX, OPC_DRAW_IDX_INST, OPC_DRAW */
        {
            /* OPC_UBO: 2 UBOs */
            uint32_t args = (uint32_t)(1 | (0 << 3) | (2 << 7));
            uint64_t entries[2] = { (0x400000ull >> 8) | (256ull << 40), (0x401000ull >> 8) | (512ull << 40) };
            w = emit_rec(w, OPC_UBO | (args << 8), entries, sizeof entries);
            /* OPC_BUFS: 2 SSBOs */
            uint32_t bargs = (uint32_t)(OP_BIND_SSBO | (4 << 6) | (0 << 9) | (2 << 17));
            uint8_t bpl[24];
            uint64_t a0 = 0x500000ull, a1 = 0x502000ull; uint32_t s0 = 1024, s1 = 2048;
            memcpy(bpl + 0, &a0, 8); memcpy(bpl + 8, &s0, 4);
            memcpy(bpl + 12, &a1, 8); memcpy(bpl + 20, &s1, 4);
            w = emit_rec(w, OPC_BUFS | (bargs << 8), bpl, sizeof bpl);
            /* OPC_SCISSOR */
            uint16_t sc[4] = {(uint16_t)i, 0, 1280, 720};
            w = emit_rec(w, OPC_SCISSOR, sc, sizeof sc);
            /* OPC_STATE (4-byte color state) */
            uint32_t sargs = 1u | (0x15u << 3);
            w = emit_rec(w, OPC_STATE | (sargs << 8), NULL, 0);
            /* OPC_DRAW_IDX */
            uint32_t dargs = 4u | (1u << 8);
            uint8_t dpl[16];
            uint32_t cnt = 36 + (uint32_t)i, bv = 4; uint64_t ib = 0x600000ull;
            memcpy(dpl, &cnt, 4); memcpy(dpl + 4, &bv, 4); memcpy(dpl + 8, &ib, 8);
            w = emit_rec(w, OPC_DRAW_IDX | (dargs << 8), dpl, sizeof dpl);
            /* OPC_DRAW_IDX_INST */
            uint8_t dipl[24];
            uint32_t bi = 2, inst = 5;
            memcpy(dipl, &cnt, 4); memcpy(dipl + 4, &bv, 4); memcpy(dipl + 8, &bi, 4); memcpy(dipl + 12, &inst, 4); memcpy(dipl + 16, &ib, 8);
            w = emit_rec(w, OPC_DRAW_IDX_INST | (dargs << 8), dipl, sizeof dipl);
        }

        /* OP_BIND_PROGRAM (repeated same prog_a, then prog_b, then NULL) */
        if ((i & 3) == 0) {
            p_bind_program bp = {&prog_a, 0x1f};
            w = emit_rec(w, OP_BIND_PROGRAM, &bp, sizeof bp);
            w = emit_rec(w, OP_BIND_PROGRAM, &bp, sizeof bp);
        } else if ((i & 3) == 1) {
            p_bind_program bp = {&prog_b, 0x1f};
            w = emit_rec(w, OP_BIND_PROGRAM, &bp, sizeof bp);
        } else if ((i & 3) == 2) {
            p_bind_program bp = {NULL, 0x1f};
            w = emit_rec(w, OP_BIND_PROGRAM, &bp, sizeof bp);
        }

        /* OP_SET_RT (varying color count and null slots) */
        if ((i & 7) == 0) {
            p_set_rt rt; memset(&rt, 0, sizeof rt);
            rt.n = 2; rt.color[0] = &tex_c0; rt.color[1] = &tex_c1; rt.depth = &tex_d0; rt.site = 7;
            w = emit_rec(w, OP_SET_RT, &rt, sizeof rt);
        } else if ((i & 7) == 3) {
            p_set_rt rt; memset(&rt, 0, sizeof rt);
            rt.n = 2; rt.color[0] = NULL; rt.color[1] = &tex_c0; rt.depth = NULL;
            w = emit_rec(w, OP_SET_RT, &rt, sizeof rt);
        } else if ((i & 7) == 5) {
            p_set_rt rt; memset(&rt, 0, sizeof rt);
            rt.n = 0; rt.depth = &tex_d0;
            w = emit_rec(w, OP_SET_RT, &rt, sizeof rt);
        }

        /* OP_DISPATCH (tests has_dispatch propagation inside bulk run) */
        if (i == 20) {
            p_dispatch dp = {8, 4, 1, 0x1234, 0};
            w = emit_rec(w, OP_DISPATCH, &dp, sizeof dp);
        }

        /* OP_SIGNAL_EVENT (tests node split on second signal of same word) */
        if (i == 15 || i == 45) {
            uint8_t spl[16];
            volatile uint32_t *ew = &ev_words[0]; uint32_t mode = 0, val = (uint32_t)i;
            memcpy(spl, &ew, 8); memcpy(spl + 8, &mode, 4); memcpy(spl + 12, &val, 4);
            w = emit_rec(w, OP_SIGNAL_EVENT, spl, sizeof spl);
        }
    }

    uint64_t ctl[1] __attribute__((aligned(8)));
    make_single_chunk_ctl(ctl, cmd_buf, (size_t)(w - cmd_buf));

    nq_job j_bulk = {0}, j_slow = {0};
    j_bulk.objects.klen = 16;
    j_slow.objects.klen = 16;

    int saved_bulk = atomic_load(&nq_bulk);
    atomic_store(&nq_bulk, 1);
    nq_flatten(&j_bulk, (const uint8_t *)ctl);
    nq_end(&j_bulk);

    atomic_store(&nq_bulk, 0);
    nq_flatten(&j_slow, (const uint8_t *)ctl);
    nq_end(&j_slow);
    atomic_store(&nq_bulk, saved_bulk);

    CHECK(compare_jobs_bit_exact(&j_bulk, &j_slow), "DM_NVN_NQ_BULK=1 vs =0 bit-exact parity");
    CHECK(j_bulk.first && j_bulk.first->next != NULL, "duplicate signal split into multiple nodes");
    int any_disp = 0;
    for (nq_node *nd = j_bulk.first; nd; nd = nd->next) any_disp |= nd->has_dispatch;
    CHECK(any_disp == 1, "has_dispatch propagated through bulk run");

    free_job_and_nodes(&j_bulk);
    free_job_and_nodes(&j_slow);
    printf("QUEUE_TEST_1_PARITY_OK\n");
}

/* ---- Test 2: Corrupt record rejection parity via fork() ---- */
static int run_corrupt_case_child(const uint8_t *rec, size_t len, int bulk_mode) {
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    if (pid == 0) {
        /* Silence stderr die() message in child */
        freopen("/dev/null", "w", stderr);
        freopen("/dev/null", "w", stdout);
        uint64_t ctl[1] __attribute__((aligned(8)));
        make_single_chunk_ctl(ctl, rec, len);
        nq_job j = {0};
        j.objects.klen = 16;
        atomic_store(&nq_bulk, bulk_mode);
        nq_flatten(&j, (const uint8_t *)ctl);
        _exit(0);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

static void test_2_corrupt_rejection_parity(void) {
    _Alignas(8) uint8_t buf[512];

    /* 2a. Corrupt OP_BIND_VBUF: n = -1 */
    {
        p_bind_vbuf vb = {0}; vb.n = -1;
        uint8_t *e = emit_rec(buf, OP_BIND_VBUF, &vb, 8);
        CHECK(nq_bulk_copy_ok(OP_BIND_VBUF, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects vbuf n=-1");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects corrupt vbuf n=-1");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects corrupt vbuf n=-1");
    }
    /* 2b. Corrupt OP_BIND_VBUF: n = 17 */
    {
        p_bind_vbuf vb = {0}; vb.n = 17;
        uint8_t *e = emit_rec(buf, OP_BIND_VBUF, &vb, sizeof vb);
        CHECK(nq_bulk_copy_ok(OP_BIND_VBUF, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects vbuf n=17");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects corrupt vbuf n=17");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects corrupt vbuf n=17");
    }
    /* 2c. Corrupt OP_BIND_VBUF: n = 4 but record only holds 1 range (size 32) */
    {
        p_bind_vbuf vb = {0}; vb.n = 4;
        uint8_t *e = emit_rec(buf, OP_BIND_VBUF, &vb, 24);
        CHECK(nq_bulk_copy_ok(OP_BIND_VBUF, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects truncated vbuf");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects truncated vbuf");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects truncated vbuf");
    }
    /* 2d. Corrupt OP_MULTI_DRAW: max = 0 */
    {
        p_multi_draw md = {0x1000, 0x2000, 0, 16, 0, 4, -1};
        uint8_t *e = emit_rec(buf, OP_MULTI_DRAW, &md, sizeof md);
        CHECK(nq_bulk_copy_ok(OP_MULTI_DRAW, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects multidraw max=0");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects multidraw max=0");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects multidraw max=0");
    }
    /* 2e. Corrupt OP_MULTI_DRAW: itype = 3 */
    {
        p_multi_draw md = {0x1000, 0x2000, 0, 16, 4, 4, 3};
        uint8_t *e = emit_rec(buf, OP_MULTI_DRAW, &md, sizeof md);
        CHECK(nq_bulk_copy_ok(OP_MULTI_DRAW, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects multidraw itype=3");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects multidraw itype=3");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects multidraw itype=3");
    }
    /* 2f. Corrupt OP_MULTI_DRAW: stride mul overflow */
    {
        p_multi_draw md = {0x100000, 0x2000, 0, (int64_t)(1ull << 40), 0x40000000, 4, -1};
        uint8_t *e = emit_rec(buf, OP_MULTI_DRAW, &md, sizeof md);
        CHECK(nq_bulk_copy_ok(OP_MULTI_DRAW, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects multidraw overflow");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects multidraw overflow");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects multidraw overflow");
    }
    /* 2g. Corrupt OP_MULTI_DRAW: negative stride underflows ind */
    {
        p_multi_draw md = {32, 0x2000, 0, -64, 4, 4, -1};
        uint8_t *e = emit_rec(buf, OP_MULTI_DRAW, &md, sizeof md);
        CHECK(nq_bulk_copy_ok(OP_MULTI_DRAW, buf, (uint32_t)(e - buf)) == 0, "bulk_copy_ok rejects multidraw ind<back");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects multidraw ind<back");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects multidraw ind<back");
    }
    /* 2h. Corrupt OP_SET_RT: n = 9 and truncated size */
    {
        p_set_rt rt = {0}; rt.n = 9;
        uint8_t *e = emit_rec(buf, OP_SET_RT, &rt, sizeof rt);
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects set_rt n=9");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects set_rt n=9");
        rt.n = 1;
        e = emit_rec(buf, OP_SET_RT, &rt, 64);
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects truncated set_rt");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects truncated set_rt");
    }
    /* 2i. Corrupt OP_BIND_PROGRAM: truncated size 8 */
    {
        uint8_t *e = emit_rec(buf, OP_BIND_PROGRAM, NULL, 0);
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 1) != 0, "bulk=1 rejects truncated bind_program");
        CHECK(run_corrupt_case_child(buf, (size_t)(e - buf), 0) != 0, "bulk=0 rejects truncated bind_program");
    }
    printf("QUEUE_TEST_2_CORRUPT_OK\n");
}

/* Pre-W44-3 baseline nq_flatten reference (nq_plain_op only, per-record nq_reserve, OP_SET_RT via nq_record_one)
   for apples-to-apples before/after measurement in the same process. */
static void nq_flatten_baseline_pre_w44(nq_job *j, const uint8_t *list, uint64_t *runs_out) {
    const int sig_node = nq_signals_in_node();
    uint64_t bulk_runs = 0;
    nq_node *cur = j->last; if (cur && (cur->kind != NQ_COMMANDS || cur->closed)) cur = NULL;
    for (const uint8_t *e = list;; e += 8) {
        uint64_t v; memcpy(&v, e, 8); unsigned k = ctl_kind(v);
        if (k == CTL_LINK) { e = ctl_addr(v) - 8; continue; }
        const uint8_t *p = ctl_addr(v), *pe = p + ctl_chunk_bytes(v); op_hdr h;
        for (int have = nvn_piece_record(list, v, p, pe, &h); have;) {
            if (nq_plain_op(h.op)) {
                const uint8_t *run = p; uint8_t has_disp = 0;
                do { if (h.op == OP_DISPATCH) has_disp = 1; p += h.size; have = nvn_piece_record(list, v, p, pe, &h); } while (have && nq_plain_op(h.op));
                if (!cur) { size_t rem = (size_t)(pe - run); cur = nq_open_commands_hint(j, sig_node ? rem + rem / 2 : 0); }
                nq_bytes(cur, run, (size_t)(p - run));
                if (has_disp) cur->has_dispatch = 1;
                bulk_runs++;
            } else if (rec_compact(h.op)) {
                if (!cur) { size_t rem = (size_t)(pe - p); cur = nq_open_commands_hint(j, sig_node ? rem + rem / 2 : 0); }
                do { nq_reserve(cur, REC_EXPAND_MAX); cur->length += rec_expand(p, cur->bytes + cur->length); p += h.size; have = nvn_piece_record(list, v, p, pe, &h); } while (have && rec_compact(h.op));
                bulk_runs++;
            } else if (h.op == OP_BIND_PROGRAM) {
                if (!cur) { size_t rem = (size_t)(pe - p); cur = nq_open_commands_hint(j, sig_node ? rem + rem / 2 : 0); }
                size_t offset = cur->length; nq_bytes(cur, p, h.size);
                uint64_t field; memcpy(&field, cur->bytes + offset + 8, 8);
                nq_snapshot_object(j, CAP_K_PROG, &field, cur->bytes + offset + 8, h.size);
                memcpy(cur->bytes + offset + 8, &field, 8);
                p += h.size; have = nvn_piece_record(list, v, p, pe, &h);
            } else {
                nq_record_one(j, p, h); p += h.size; have = nvn_piece_record(list, v, p, pe, &h);
                cur = j->last; if (cur && (cur->kind != NQ_COMMANDS || cur->closed)) cur = NULL;
            }
        }
        if (v & CTL_LAST) break;
    }
    if (runs_out) *runs_out = bulk_runs;
}

/* ---- Test 3: Bananza-shaped draw+vbuf bulk-run reduction (>100x) & speedup benchmark ---- */
static void test_3_bananza_bulk_bench(void) {
    enum { NDRAWS = 2000 };
    static uint8_t stream_vbuf[1 << 20] __attribute__((aligned(64)));
    static uint8_t stream_mixed[1 << 20] __attribute__((aligned(64)));
    static prog_t progs[16];
    static tex_t texs[16];
    for (int i = 0; i < 16; i++) {
        memset(&progs[i], 0, sizeof progs[i]); progs[i].magic = MAGIC('P','R','G',0); progs[i].serial = 0x1000 + (uint64_t)i;
        memset(&texs[i], 0, sizeof texs[i]); texs[i].magic = MAGIC('T','E','X',0); texs[i].serial = 0x2000 + (uint64_t)i;
    }

    /* Stream A: Bananza-shaped draw+vbuf+multi_draw stream (plain binds + OP_BIND_VBUF + OP_MULTI_DRAW) */
    uint8_t *wa = stream_vbuf;
    for (int i = 0; i < NDRAWS; i++) {
        p_bind_ubo_small ubo = {1, (uint16_t)(i & 7), 256, 0x100000ull + (uint64_t)i * 64};
        wa = emit_rec(wa, OP_BIND_UBO_SMALL, &ubo, sizeof ubo);
        p_bind_tex1 tx = {1 | BIND_TEX1_NOBASE, i & 7, (uint64_t)(10 + (i & 31)), 0, 0};
        wa = emit_rec(wa, OP_BIND_TEX1, &tx, 16);
        p_bind_vbuf vb = {0}; vb.first = 0; vb.n = 2;
        vb.r[0] = (NVNbufferRange){0x200000ull + (uint64_t)i * 64, 4096};
        vb.r[1] = (NVNbufferRange){0x300000ull + (uint64_t)i * 64, 2048};
        wa = emit_rec(wa, OP_BIND_VBUF, &vb, offsetof(p_bind_vbuf, r) + 2 * sizeof(NVNbufferRange));
        p_multi_draw md = {0x400000ull, 0x410000ull, 0x420000ull, 20, 8, 4, 1};
        wa = emit_rec(wa, OP_MULTI_DRAW, &md, sizeof md);
    }
    uint64_t ctl_a[1] __attribute__((aligned(8)));
    make_single_chunk_ctl(ctl_a, stream_vbuf, (size_t)(wa - stream_vbuf));

    /* Stream B: Full mixed frame (plain + OP_BIND_VBUF + OP_MULTI_DRAW + compact runs + OP_SET_RT + OP_BIND_PROGRAM) */
    uint8_t *wb = stream_mixed;
    for (int p = 0; p < 40; p++) {
        p_set_rt rt = {0};
        rt.n = 2; rt.color[0] = &texs[p & 7]; rt.color[1] = &texs[(p + 1) & 7]; rt.depth = &texs[8 + (p & 3)];
        wb = emit_rec(wb, OP_SET_RT, &rt, sizeof rt);
        for (int d = 0; d < 50; d++) {
            if ((d % 10) == 0) {
                p_bind_program bp = {&progs[(p + d) & 15], 0x1f};
                wb = emit_rec(wb, OP_BIND_PROGRAM, &bp, sizeof bp);
            }
            p_bind_vbuf vb = {0}; vb.first = 0; vb.n = 2;
            vb.r[0] = (NVNbufferRange){0x200000ull + (uint64_t)d * 64, 4096};
            vb.r[1] = (NVNbufferRange){0x300000ull + (uint64_t)d * 64, 2048};
            wb = emit_rec(wb, OP_BIND_VBUF, &vb, offsetof(p_bind_vbuf, r) + 2 * sizeof(NVNbufferRange));
            p_multi_draw md = {0x400000ull, 0x410000ull, 0x420000ull, 20, 4, 4, 1};
            wb = emit_rec(wb, OP_MULTI_DRAW, &md, sizeof md);
            uint32_t uargs = (uint32_t)(1 | (0 << 3) | (3 << 7));
            uint64_t uent[3] = { (0x500000ull >> 8) | (256ull << 40), (0x501000ull >> 8) | (256ull << 40), (0x502000ull >> 8) | (256ull << 40) };
            wb = emit_rec(wb, OPC_UBO | (uargs << 8), uent, sizeof uent);
            uint16_t sc[4] = {0, 0, 1280, 720};
            wb = emit_rec(wb, OPC_SCISSOR, sc, sizeof sc);
            uint32_t dargs = 4u | (1u << 8);
            uint8_t dpl[16]; uint32_t cnt = 120, bv = 0; uint64_t ib = 0x600000ull;
            memcpy(dpl, &cnt, 4); memcpy(dpl + 4, &bv, 4); memcpy(dpl + 8, &ib, 8);
            wb = emit_rec(wb, OPC_DRAW_IDX | (dargs << 8), dpl, sizeof dpl);
        }
    }
    uint64_t ctl_b[1] __attribute__((aligned(8)));
    make_single_chunk_ctl(ctl_b, stream_mixed, (size_t)(wb - stream_mixed));

    int saved_bulk = atomic_load(&nq_bulk);
    atomic_store(&nq_bulk, 1);

    /* Measure bulk-run reduction on Stream A */
    uint64_t runs_before = 0, runs_after = 0;
    {
        nq_job jb = {0}, ja = {0}; jb.objects.klen = 16; ja.objects.klen = 16;
        nq_flatten_baseline_pre_w44(&jb, (const uint8_t *)ctl_a, &runs_before); nq_end(&jb);
        uint64_t r0 = atomic_load(&nq_stat_bulk_runs);
        nq_flatten(&ja, (const uint8_t *)ctl_a); nq_end(&ja);
        runs_after = atomic_load(&nq_stat_bulk_runs) - r0;
        CHECK(compare_jobs_bit_exact(&jb, &ja), "stream A baseline vs W44-3 parity");
        free_job_and_nodes(&jb);
        free_job_and_nodes(&ja);
    }
    CHECK(runs_before >= NDRAWS, "baseline had >= NDRAWS broken runs");
    CHECK(runs_after == 1, "W44-3 collapsed entire draw+vbuf+multidraw stream into 1 run");
    CHECK(runs_before / runs_after >= 100, "W44-3 achieved >100x bulk-run reduction");

    /* Time Stream A & Stream B (best of 25 iterations each after warmup) */
    enum { ITERS = 25 };
    double best_a_before = 1e18, best_a_after = 1e18;
    double best_b_before = 1e18, best_b_after = 1e18;
    for (int it = 0; it < ITERS; it++) {
        nq_job j1 = {0}, j2 = {0}; j1.objects.klen = 16; j2.objects.klen = 16;
        uint64_t t0 = mach_absolute_time();
        nq_flatten_baseline_pre_w44(&j1, (const uint8_t *)ctl_a, NULL); nq_end(&j1);
        double ns1 = q_ns_of(mach_absolute_time() - t0);
        if (ns1 < best_a_before) best_a_before = ns1;
        free_job_and_nodes(&j1);

        t0 = mach_absolute_time();
        nq_flatten(&j2, (const uint8_t *)ctl_a); nq_end(&j2);
        double ns2 = q_ns_of(mach_absolute_time() - t0);
        if (ns2 < best_a_after) best_a_after = ns2;
        free_job_and_nodes(&j2);
    }
    for (int it = 0; it < ITERS; it++) {
        nq_job j1 = {0}, j2 = {0}; j1.objects.klen = 16; j2.objects.klen = 16;
        uint64_t t0 = mach_absolute_time();
        nq_flatten_baseline_pre_w44(&j1, (const uint8_t *)ctl_b, NULL); nq_end(&j1);
        double ns1 = q_ns_of(mach_absolute_time() - t0);
        if (ns1 < best_b_before) best_b_before = ns1;
        free_job_and_nodes(&j1);

        t0 = mach_absolute_time();
        nq_flatten(&j2, (const uint8_t *)ctl_b); nq_end(&j2);
        double ns2 = q_ns_of(mach_absolute_time() - t0);
        if (ns2 < best_b_after) best_b_after = ns2;
        free_job_and_nodes(&j2);
    }
    atomic_store(&nq_bulk, saved_bulk);

    printf("BENCH_QUEUE_BANANZA_VBUF runs_before=%llu runs_after=%llu reduction=%.1fx before_ns=%.0f after_ns=%.0f speedup=%.2fx\n",
           (unsigned long long)runs_before, (unsigned long long)runs_after,
           (double)runs_before / (double)runs_after,
           best_a_before, best_a_after, best_a_before / best_a_after);
    printf("BENCH_QUEUE_MIXED_FRAME before_ns=%.0f after_ns=%.0f speedup=%.2fx\n",
           best_b_before, best_b_after, best_b_before / best_b_after);
    printf("QUEUE_TEST_3_BENCH_OK\n");
}

/* ---- Test 4: Batch free-list release (pooled & unpooled) + multi-thread TSan stress ---- */
static void *pool_stress_worker(void *arg) {
    int rounds = (int)(intptr_t)arg;
    for (int r = 0; r < rounds; r++) {
        nq_node *batch[16];
        nq_receipt *dead = NULL;
        for (int i = 0; i < 16; i++) {
            batch[i] = nq_node_new();
            nq_spare_take_hint(batch[i], 8192);
            if (!batch[i]->bytes) nq_reserve(batch[i], 4096);
            nq_receipt *rc = nq_new();
            /* Single-owner local refcount drop */
            nq_put_collect(rc, &dead);
        }
        nq_spare_give_batch(batch, 16);
        nq_batch_release(batch, 16, dead);
    }
    return NULL;
}

static void test_4_batch_release_and_tsan(void) {
    int saved_pool = atomic_load(&nq_pool);

    /* Mode 1: pooled (including overflow past NQ_POOL_MAX) */
    atomic_store(&nq_pool, 1);
    {
        enum { N = NQ_POOL_MAX + 64 };
        nq_node *nodes[N];
        nq_receipt *dead = NULL;
        for (int i = 0; i < N; i++) {
            nodes[i] = nq_node_new();
            nq_receipt *rc = nq_new();
            nq_put_collect(rc, &dead);
        }
        nq_batch_release(nodes, N, dead);
        os_unfair_lock_lock(&nq_pool_mu);
        unsigned nn = nq_node_npool, nr = nq_receipt_npool;
        os_unfair_lock_unlock(&nq_pool_mu);
        CHECK(nn == NQ_POOL_MAX, "batch release caps node pool at NQ_POOL_MAX");
        CHECK(nr == NQ_POOL_MAX, "batch release caps receipt pool at NQ_POOL_MAX");
    }

    /* Mode 2: DM_NVN_NODE_POOL=0 fallback */
    atomic_store(&nq_pool, 0);
    {
        nq_node *nodes[32];
        nq_receipt *dead = NULL;
        for (int i = 0; i < 32; i++) {
            nodes[i] = nq_node_new();
            nq_receipt *rc = nq_new();
            nq_put_collect(rc, &dead);
        }
        nq_batch_release(nodes, 32, dead);
    }

    /* Multi-thread stress in both pooled and unpooled modes */
    for (int mode = 1; mode >= 0; mode--) {
        atomic_store(&nq_pool, mode);
        pthread_t th[4];
        for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, pool_stress_worker, (void *)(intptr_t)300);
        for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
    }

    atomic_store(&nq_pool, saved_pool);
    printf("QUEUE_TEST_4_POOL_OK\n");
}

int main(void) {
    mach_timebase_info(&g_qtb);
    test_1_flatten_parity();
    test_2_corrupt_rejection_parity();
    test_3_bananza_bulk_bench();
    test_4_batch_release_and_tsan();
    if (g_fail) {
        fprintf(stderr, "QUEUE TOTAL FAILURES: %d\n", g_fail);
        return 1;
    }
    printf("ALL_W44_3_QUEUE_TESTS_PASSED\n");
    return 0;
}
"""


DIRTY_HARNESS_C = r"""
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>

#include "nvn_dirty.c"

void dm_fault_hook_register(int (*fn)(void *addr, int is_write, void *uc)) { (void)fn; }
void dm_guest_write_prep_register(void (*fn)(void *addr, size_t len)) { (void)fn; }

static int g_fail = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        g_fail++; \
    } \
} while (0)

static double ticks_to_ns_f(uint64_t ticks) {
    return (double)ticks * (double)g_tb.numer / (double)g_tb.denom;
}

static uint32_t xorshift32(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    *s = x;
    return x;
}

static range_t *linear_find_span(uintptr_t a, size_t len) {
    uintptr_t e = a + len;
    int n = atomic_load(&g_nr);
    for (int i = 0; i < n; i++) {
        range_t *r = rg(i);
        if (live_at(i) && a >= rb(r) && e <= re(r)) return r;
    }
    return NULL;
}

/* ---- Test A: find_span MRU + promotion + linear-scan parity across overlapping/nested/retired pools ---- */
static void test_a_find_span_mru(void) {
    enum { NP = 256 };
    size_t pg = (size_t)g_pg;
    size_t bytes = (size_t)NP * 4 * pg;
    uint8_t *arena = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(arena != MAP_FAILED, "mmap arena");
    if (arena == MAP_FAILED) return;

    uint8_t *pools[NP + 16];
    size_t plens[NP + 16];
    int np = 0;
    size_t off = 0;
    uint32_t rng = 0x12345678u;
    for (int i = 0; i < NP && off + 8 * pg < bytes; i++) {
        size_t len = (1 + (xorshift32(&rng) % 6)) * 4096;
        pools[np] = arena + off;
        plens[np] = len;
        nvn_dirty_add_range(pools[np], len);
        np++;
        off += len;
    }
    /* Add nested/overlapping ranges */
    for (int k = 0; k < 8; k++) {
        size_t o = (xorshift32(&rng) % (off / 4096 - 16)) * 4096;
        pools[np] = arena + o + 4096;
        plens[np] = 8 * 4096;
        nvn_dirty_add_range(pools[np], plens[np]);
        np++;
    }

    /* Warm cache with 8 distinct pools, then repeatedly hit oldest slot (forces promotion to mru_span) */
    for (int i = 0; i < 8; i++) {
        range_t *got = find_span((uintptr_t)pools[i], plens[i]);
        range_t *want = linear_find_span((uintptr_t)pools[i], plens[i]);
        CHECK(got == want && got != NULL, "initial find_span matches linear");
    }
    for (int rep = 0; rep < 32; rep++) {
        range_t *got = find_span((uintptr_t)pools[0], plens[0]);
        range_t *want = linear_find_span((uintptr_t)pools[0], plens[0]);
        CHECK(got == want && got != NULL, "promoted MRU hit matches linear");
    }

    /* Retire pools[0] -> epoch increments, MRU must invalidate and never return stale range */
    nvn_dirty_remove_range(pools[0]);
    CHECK(find_span((uintptr_t)pools[0], plens[0]) == linear_find_span((uintptr_t)pools[0], plens[0]),
          "MRU invalidated after remove_range");

    /* Random probes across edges and interiors */
    for (int k = 0; k < 2000; k++) {
        uintptr_t a = (uintptr_t)arena + (xorshift32(&rng) % off);
        size_t len = 1 + (xorshift32(&rng) % 8192);
        CHECK(find_span(a, len) == linear_find_span(a, len), "random find_span parity");
    }

    /* Cold span (NULL) dirty lookups with single find_span + nvn_dirty_needed */
    range_t *r1 = find_span((uintptr_t)pools[1], plens[1]);
    CHECK(r1 != NULL, "pools[1] found");
    if (r1) {
        uint64_t st0 = nvn_dirty_now();
        CHECK(nvn_dirty_since_span(NULL, pools[1], plens[1], st0) == 0, "cold clean since_span");
        CHECK(nvn_dirty_needed(NULL, pools[1], plens[1], st0, st0, st0 + 100) == 0, "clean dirty_needed fast skip");
        stamp_page(r1, 0);
        CHECK(nvn_dirty_since_span(NULL, pools[1], plens[1], st0) == 1, "cold dirty since_span");
        uint64_t st1 = nvn_dirty_now();
        CHECK(nvn_dirty_needed(NULL, pools[1], plens[1], st0, st0, st1) == 1, "dirty dirty_needed detects write");
    }

    for (int i = 1; i < np; i++) nvn_dirty_remove_range(pools[i]);
    munmap(arena, bytes);
    printf("DIRTY_TEST_A_MRU_OK\n");
}

/* ---- Test B: gen_span_dirty exact boundary coverage across 1..128 pages, offsets 0..7 ---- */
static void test_b_gen_span_dirty(void) {
    static const size_t counts[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 15, 16, 17, 23, 24, 31, 32, 63, 64, 127, 128};
    static const struct { uint64_t stamp, dirty_v, clean_v; } cases[] = {
        {0ull,                    1ull,                    0ull},
        {1ull,                    2ull,                    1ull},
        {0x7ffffffffffffffeull,   0x7fffffffffffffffull,   0x7ffffffffffffffeull},
        {0x7fffffffffffffffull,   0x8000000000000000ull,   0x7fffffffffffffffull},
        {0x8000000000000000ull,   0x8000000000000001ull,   0x8000000000000000ull},
        {0x8000000000000000ull,   0xffffffffffffffffull,   0x7fffffffffffffffull},
        {0xfffffffffffffffeull,   0xffffffffffffffffull,   0xfffffffffffffffeull},
        {0xffffffffffffffffull,   0xffffffffffffffffull,   0xffffffffffffffffull},
    };
    _Atomic uint64_t buf[160];

    for (size_t ci = 0; ci < sizeof(counts) / sizeof(counts[0]); ci++) {
        size_t cnt = counts[ci];
        for (size_t off = 1; off <= 8; off++) {
            uintptr_t p = off, q = off + cnt - 1;
            for (size_t vi = 0; vi < sizeof(cases) / sizeof(cases[0]); vi++) {
                uint64_t stamp = cases[vi].stamp, dv = cases[vi].dirty_v, cv = cases[vi].clean_v;
                for (size_t k = 0; k < 160; k++) atomic_store_explicit(&buf[k], UINT64_MAX, memory_order_relaxed);
                for (uintptr_t k = p; k <= q; k++) atomic_store_explicit(&buf[k], cv, memory_order_relaxed);
                CHECK(gen_span_dirty(buf, p, q, stamp) == 0, "all-clean with sentinels");
                if (dv > stamp) {
                    uintptr_t probes[12]; size_t np = 0;
                    probes[np++] = p; probes[np++] = q; probes[np++] = p + cnt / 2;
                    for (size_t d = 1; d <= 8 && d < cnt; d++) {
                        if (np < 12) probes[np++] = p + d;
                        if (np < 12) probes[np++] = q - d;
                    }
                    for (size_t pi = 0; pi < np; pi++) {
                        atomic_store_explicit(&buf[probes[pi]], dv, memory_order_relaxed);
                        CHECK(gen_span_dirty(buf, p, q, stamp) == 1, "dirty lane detected");
                        atomic_store_explicit(&buf[probes[pi]], cv, memory_order_relaxed);
                    }
                }
            }
        }
    }
    printf("DIRTY_TEST_B_NEON_OK\n");
}

/* ---- Test C: Multi-thread concurrent stress (4 readers + 1 writer) ---- */
enum { C_READERS = 4, C_ITERS = 40000, C_CHURN_PAGES = 32, C_SENT_PAGES = 16 };
static uint8_t *g_c_churn, *g_c_sent;
static _Atomic int g_c_stop;
static _Atomic uint64_t g_c_stale, g_c_reads, g_c_pre_stamp;
static _Atomic uintptr_t g_c_dirty_pg;
static _Atomic int g_c_ready;

static void *dirty_writer(void *arg) {
    (void)arg;
    uint32_t rng = 0x13579bdfu;
    size_t pg = (size_t)g_pg;
    uint8_t *cur = g_c_churn;
    nvn_dirty_add_range(cur, 8 * pg);
    nvn_dirty_add_range(g_c_sent, C_SENT_PAGES * pg);
    range_t *rs = find_span((uintptr_t)g_c_sent, C_SENT_PAGES * pg);

    for (int it = 0; it < C_ITERS; it++) {
        if ((it & 63) == 0) {
            nvn_dirty_remove_range(cur);
            size_t sp = xorshift32(&rng) % (C_CHURN_PAGES / 2);
            size_t lp = 1 + (xorshift32(&rng) % (C_CHURN_PAGES / 2));
            cur = g_c_churn + sp * pg;
            nvn_dirty_add_range(cur, lp * pg);
        } else {
            range_t *rc = find_span((uintptr_t)cur, pg);
            if (rc && pin(rc)) {
                uintptr_t np = (re(rc) - rb(rc)) >> g_shift;
                if (np > 0) stamp_page(rc, xorshift32(&rng) % np);
                unpin(rc);
            }
        }
        if ((it & 7) == 0 && rs) {
            uint64_t pre = nvn_dirty_now();
            uintptr_t spg = (uintptr_t)(xorshift32(&rng) % (C_SENT_PAGES - 4));
            stamp_page(rs, spg);
            atomic_store_explicit(&g_c_dirty_pg, spg, memory_order_relaxed);
            atomic_store_explicit(&g_c_pre_stamp, pre, memory_order_release);
            atomic_store_explicit(&g_c_ready, 1, memory_order_release);
        }
    }
    atomic_store_explicit(&g_c_stop, 1, memory_order_release);
    nvn_dirty_remove_range(cur);
    return NULL;
}

static void *dirty_reader(void *arg) {
    int id = (int)(intptr_t)arg;
    uint32_t rng = 0x2468ace1u ^ ((uint32_t)id * 0x9e3779b9u);
    size_t pg = (size_t)g_pg;
    const void *cspan = NULL, *sspan = NULL;
    uint64_t reads = 0;

    while (!atomic_load_explicit(&g_c_stop, memory_order_acquire)) {
        size_t p = xorshift32(&rng) % (C_CHURN_PAGES - 1);
        const void *addr = g_c_churn + p * pg;
        uint64_t now = nvn_dirty_now();
        int m = (int)(xorshift32(&rng) % 3);
        if (m == 0) {
            const void *wp = NULL; uint64_t w = 0;
            (void)nvn_dirty_since_seq(cspan, addr, pg, now, &wp, &w);
            if (nvn_dirty_since_seq(cspan, addr, pg, 0, &wp, &w) == 0) atomic_fetch_add(&g_c_stale, 1);
        } else if (m == 1) {
            (void)nvn_dirty_since_last(&cspan, addr, pg, now);
            if (nvn_dirty_since_last(&cspan, addr, pg, 0) == 0) atomic_fetch_add(&g_c_stale, 1);
        } else {
            (void)nvn_dirty_since_cached(&cspan, addr, pg, now);
            if (nvn_dirty_since_cached(&cspan, addr, pg, 0) == 0) atomic_fetch_add(&g_c_stale, 1);
        }
        if (atomic_load_explicit(&g_c_ready, memory_order_acquire)) {
            uint64_t pre = atomic_load_explicit(&g_c_pre_stamp, memory_order_acquire);
            uintptr_t spg = atomic_load_explicit(&g_c_dirty_pg, memory_order_relaxed);
            const void *saddr = g_c_sent + spg * pg;
            if (nvn_dirty_since_cached(&sspan, saddr, 4 * pg, pre) == 0) atomic_fetch_add(&g_c_stale, 1);
            if (nvn_dirty_since_span(NULL, saddr, 4 * pg, pre) == 0) atomic_fetch_add(&g_c_stale, 1);
        }
        reads++;
    }
    atomic_fetch_add_explicit(&g_c_reads, reads, memory_order_relaxed);
    return NULL;
}

static void test_c_concurrent_stress(void) {
    size_t pg = (size_t)g_pg;
    g_c_churn = mmap(NULL, C_CHURN_PAGES * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    g_c_sent = mmap(NULL, C_SENT_PAGES * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(g_c_churn != MAP_FAILED && g_c_sent != MAP_FAILED, "mmap stress");
    if (g_c_churn == MAP_FAILED || g_c_sent == MAP_FAILED) return;

    atomic_store(&g_c_stop, 0); atomic_store(&g_c_stale, 0); atomic_store(&g_c_reads, 0); atomic_store(&g_c_ready, 0);
    pthread_t wr, rd[C_READERS];
    pthread_create(&wr, NULL, dirty_writer, NULL);
    for (int i = 0; i < C_READERS; i++) pthread_create(&rd[i], NULL, dirty_reader, (void *)(intptr_t)i);
    pthread_join(wr, NULL);
    for (int i = 0; i < C_READERS; i++) pthread_join(rd[i], NULL);

    CHECK(atomic_load(&g_c_stale) == 0, "zero stale-clean results under concurrent stress");
    CHECK(atomic_load(&g_c_reads) > 0, "readers executed");
    nvn_dirty_remove_range(g_c_sent);
    munmap(g_c_churn, C_CHURN_PAGES * pg);
    munmap(g_c_sent, C_SENT_PAGES * pg);
    printf("DIRTY_TEST_C_STRESS_OK reads=%llu\n", (unsigned long long)atomic_load(&g_c_reads));
}

/* Pre-W44-3 baselines for apples-to-apples benchmark on M4 Max */
static __attribute__((noinline)) int gen_span_dirty_baseline_w41(const _Atomic uint64_t *gen, uintptr_t p, uintptr_t q, uint64_t stamp) {
    uintptr_t i = p;
#if defined(__aarch64__) && !DM_DIRTY_TSAN
    if (q >= p + 3) {
        const uint64x2_t sign = vdupq_n_u64(0x8000000000000000ull);
        const int64x2_t vstamp = vreinterpretq_s64_u64(veorq_u64(vdupq_n_u64(stamp), sign));
        for (; i + 3 <= q; i += 4) {
            uint64x2_t a0 = vld1q_u64((const uint64_t *)&gen[i]);
            uint64x2_t a1 = vld1q_u64((const uint64_t *)&gen[i + 2]);
            uint64x2_t c0 = vcgtq_s64(vreinterpretq_s64_u64(veorq_u64(a0, sign)), vstamp);
            uint64x2_t c1 = vcgtq_s64(vreinterpretq_s64_u64(veorq_u64(a1, sign)), vstamp);
            if (vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(c0, c1))) != 0) {
                atomic_thread_fence(memory_order_acquire);
                return 1;
            }
        }
    }
#endif
    for (; i <= q; i++) {
        if (atomic_load_explicit(&gen[i], memory_order_relaxed) > stamp) {
            atomic_thread_fence(memory_order_acquire);
            return 1;
        }
    }
    atomic_thread_fence(memory_order_acquire);
    return 0;
}

static __attribute__((noinline)) int gen_span_dirty_w44_wrap(const _Atomic uint64_t *gen, uintptr_t p, uintptr_t q, uint64_t stamp) {
    return gen_span_dirty(gen, p, q, stamp);
}

static __attribute__((noinline)) range_t *find_span_baseline_no_mru(uintptr_t start, size_t length, cached_span_t *ring, unsigned next_slot) {
    uintptr_t end = start + length;
    uint64_t epoch = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
    if (!(epoch & 1)) {
        for (unsigned offset = 0; offset < SPAN_CACHE_SIZE; offset++) {
            unsigned slot = (next_slot - 1 - offset) & SPAN_CACHE_MASK;
            const cached_span_t *entry = &ring[slot];
            if (!entry->range || entry->epoch != epoch) continue;
            if (start < entry->base || end > entry->end) continue;
            if (start >= entry->start_upper_bound || end <= entry->end_lower_bound) continue;
            if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) return entry->range;
        }
    }
    return NULL;
}

/* ---- Benchmark D: NEON 64B scan & MRU find_span before vs after ---- */
static void benchmark_d(void) {
    /* 1. NEON dirty-page scan across 64, 256, 1024, 4096 pages */
    static const size_t sizes[] = {64, 256, 1024, 4096};
    _Atomic uint64_t *gen = calloc(4096, sizeof(*gen));
    CHECK(gen != NULL, "calloc bench gen");
    if (!gen) return;
    for (size_t i = 0; i < 4096; i++) atomic_store_explicit(&gen[i], 100ull, memory_order_relaxed);

    volatile int sink = 0;
    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
        size_t np = sizes[si];
        int iters = (int)(4000000 / np);
        uint64_t t0 = mach_absolute_time();
        for (int it = 0; it < iters; it++) sink += gen_span_dirty_baseline_w41(gen, 0, np - 1, 200ull);
        double old_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        t0 = mach_absolute_time();
        for (int it = 0; it < iters; it++) sink += gen_span_dirty_w44_wrap(gen, 0, np - 1, 200ull);
        double new_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        printf("BENCH_DIRTY_NEON_%zuP before_ns=%.2f after_ns=%.2f speedup=%.2fx\n",
               np, old_ns, new_ns, new_ns > 0.0 ? old_ns / new_ns : 0.0);
    }
    CHECK(sink == 0, "bench scan returned 0");
    free((void *)gen);

    /* 2. find_span MRU hit vs 8-slot scan when hot pool sits at offset 6 */
    size_t pg = (size_t)g_pg;
    uint8_t *arena = mmap(NULL, 16 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (arena != MAP_FAILED) {
        for (int i = 0; i < 8; i++) nvn_dirty_add_range(arena + (size_t)i * 2 * pg, pg);
        uint64_t ep = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
        cached_span_t ring[SPAN_CACHE_SIZE];
        for (int i = 0; i < 8; i++) {
            uintptr_t a = (uintptr_t)(arena + (size_t)i * 2 * pg);
            range_t *r = find_span(a, pg);
            ring[i] = (cached_span_t){ .range = r, .base = rb(r), .end = re(r),
                .start_upper_bound = a + 1, .end_lower_bound = a + pg - 1, .epoch = ep };
        }
        /* Access pool[1] (offset 6 in ring) repeatedly */
        uintptr_t hot_a = (uintptr_t)(arena + 1 * 2 * pg);
        (void)find_span(hot_a, pg);   /* promotes into mru_span */
        enum { NQ = 500000 };
        volatile uintptr_t psink = 0;
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < NQ; i++) psink += (uintptr_t)find_span_baseline_no_mru(hot_a, pg, ring, 8);
        double before_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)NQ;

        t0 = mach_absolute_time();
        for (int i = 0; i < NQ; i++) psink += (uintptr_t)find_span(hot_a, pg);
        double after_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)NQ;

        CHECK(psink != 0, "find_span bench non-null");
        printf("BENCH_FIND_SPAN_MRU before_ns=%.2f after_ns=%.2f speedup=%.2fx\n",
               before_ns, after_ns, after_ns > 0.0 ? before_ns / after_ns : 0.0);
        for (int i = 0; i < 8; i++) nvn_dirty_remove_range(arena + (size_t)i * 2 * pg);
        munmap(arena, 16 * pg);
    }
}

int main(void) {
    test_a_find_span_mru();
    test_b_gen_span_dirty();
    test_c_concurrent_stress();
    benchmark_d();
    if (g_fail) {
        fprintf(stderr, "DIRTY TOTAL FAILURES: %d\n", g_fail);
        return 1;
    }
    printf("ALL_W44_3_DIRTY_TESTS_PASSED\n");
    return 0;
}
"""


class TestW44NvnQueueDirty(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for path in (HLE_NVN_C, NVN_QUEUE_INC, NVN_DIRTY_C, THIS_TEST):
            raw = path.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"{path.name} must have pure LF line endings (CR == 0)")

    def test_queue_flatten_and_batch_release_contract(self) -> None:
        qsrc = NVN_QUEUE_INC.read_text(encoding="utf-8")
        # Preserve NQ_SPECIAL and OP_COUNT_ == 61 static assert for t_nvn
        self.assertIn("_Static_assert(OP_COUNT_ == 61 && OP_COUNT_ <= 64,", qsrc)
        self.assertIn("#define NQ_SPECIAL", qsrc)
        self.assertIn("OP_MULTI_DRAW", qsrc)
        self.assertIn("OP_BIND_VBUF", qsrc)
        # W44-3 additions
        self.assertIn("static inline int nq_bulk_copy_ok(", qsrc)
        self.assertIn("if(nq_bulk_copy_ok(h.op,p,h.size))", qsrc)
        self.assertIn("h.op==OP_SET_RT && h.size>=8+offsetof(p_set_rt,depth)+8", qsrc)
        self.assertIn("cap-len<REC_EXPAND_MAX", qsrc)
        self.assertIn("static void nq_batch_release(", qsrc)
        self.assertIn("static void nq_spare_give_batch(", qsrc)

    def test_dirty_mru_and_neon_contract(self) -> None:
        dsrc = NVN_DIRTY_C.read_text(encoding="utf-8")
        self.assertIn("_Static_assert(sizeof(range_t) == 128 && offsetof(range_t, pins) == 64,", dsrc)
        self.assertIn("static _Thread_local _Alignas(64) cached_span_t mru_span;", dsrc)
        self.assertIn("vcgtq_u64(", dsrc)
        self.assertIn("pin_span(cand, a, len)", dsrc)

    def _compile_and_run_darwin(self, label: str, extra_flags: list[str], is_queue: bool) -> str:
        clang = shutil.which("clang")
        self.assertIsNotNone(clang, "clang must be installed on macOS")
        with tempfile.TemporaryDirectory(prefix=f"w44_3_{label}_") as tmp:
            tmp_path = Path(tmp)
            game_h = tmp_path / "game_profile.h"
            gen = subprocess.run(
                [sys.executable, "-B", str(GAMES_PY), "header", "0400486024DEC000", str(game_h)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(gen.returncode, 0, f"game.py header failed:\n{gen.stdout}\n{gen.stderr}")

            src_file = tmp_path / f"t_w44_{label}.c"
            bin_file = tmp_path / f"t_w44_{label}"
            src_file.write_text(QUEUE_HARNESS_C if is_queue else DIRTY_HARNESS_C, encoding="utf-8")

            cmd = [
                clang,
                "-std=gnu11",
                "-O2",
                "-Wall",
                "-Wno-unused-function",
                *extra_flags,
                f"-I{tmp_path}",
                f"-I{NVN_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{HOST_DIR}",
                str(src_file),
            ]
            if is_queue:
                cmd.extend([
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
                    str(REPO_ROOT / "dm" / "gfx" / "tests" / "t_host_stubs.c"),
                    "-framework",
                    "CoreFoundation",
                    "-Wl,-undefined,dynamic_lookup",
                ])
            cmd.extend(["-o", str(bin_file), "-lpthread"])
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(
                comp.returncode,
                0,
                f"clang ({label}) failed ({comp.returncode}):\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}",
            )
            env = None
            if "-fsanitize=thread" in extra_flags:
                import os
                env = dict(os.environ)
                env["TSAN_OPTIONS"] = "halt_on_error=1:abort_on_error=0"
            run = subprocess.run([str(bin_file)], capture_output=True, text=True, timeout=180, env=env)
            self.assertEqual(
                run.returncode,
                0,
                f"harness ({label}) failed ({run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}",
            )
            return run.stdout

    @unittest.skipUnless(sys.platform == "darwin", "Darwin-native compiled ARM64 test runs on macOS")
    def test_darwin_queue_o2(self) -> None:
        out = self._compile_and_run_darwin("queue_o2", [], is_queue=True)
        for marker in (
            "QUEUE_TEST_1_PARITY_OK",
            "QUEUE_TEST_2_CORRUPT_OK",
            "QUEUE_TEST_3_BENCH_OK",
            "QUEUE_TEST_4_POOL_OK",
            "BENCH_QUEUE_BANANZA_VBUF",
            "BENCH_QUEUE_MIXED_FRAME",
            "ALL_W44_3_QUEUE_TESTS_PASSED",
        ):
            self.assertIn(marker, out)
        print("\n[queue -O2]\n" + out.strip())

    @unittest.skipUnless(sys.platform == "darwin", "Darwin-native compiled ARM64 TSan test runs on macOS")
    def test_darwin_queue_tsan(self) -> None:
        out = self._compile_and_run_darwin("queue_tsan", ["-fsanitize=thread"], is_queue=True)
        self.assertIn("ALL_W44_3_QUEUE_TESTS_PASSED", out)
        print("\n[queue TSan]\n" + out.strip())

    @unittest.skipUnless(sys.platform == "darwin", "Darwin-native compiled ARM64 test runs on macOS")
    def test_darwin_dirty_o2(self) -> None:
        out = self._compile_and_run_darwin("dirty_o2", [], is_queue=False)
        for marker in (
            "DIRTY_TEST_A_MRU_OK",
            "DIRTY_TEST_B_NEON_OK",
            "DIRTY_TEST_C_STRESS_OK",
            "BENCH_DIRTY_NEON_64P",
            "BENCH_DIRTY_NEON_4096P",
            "BENCH_FIND_SPAN_MRU",
            "ALL_W44_3_DIRTY_TESTS_PASSED",
        ):
            self.assertIn(marker, out)
        print("\n[dirty -O2]\n" + out.strip())

    @unittest.skipUnless(sys.platform == "darwin", "Darwin-native compiled ARM64 TSan test runs on macOS")
    def test_darwin_dirty_tsan(self) -> None:
        out = self._compile_and_run_darwin("dirty_tsan", ["-fsanitize=thread"], is_queue=False)
        self.assertIn("ALL_W44_3_DIRTY_TESTS_PASSED", out)
        print("\n[dirty TSan]\n" + out.strip())


if __name__ == "__main__":
    unittest.main()
