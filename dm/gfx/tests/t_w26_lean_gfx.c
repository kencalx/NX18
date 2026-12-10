// Standalone Wave 26 Track A (NVN/GFX lean probes, zero-trap submit scopes, conditional gfx_leave broadcast,
// decoupled GPU probe consumer matrix, lean 60-second / suspend summary, and WindowSetNumActiveTextures gating).
// Portable C11: compiles with both Apple Clang and Windows Clang (-std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined).
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks, g_failed;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { g_failed++; fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, (label)); } \
} while (0)

// ---------- 1. DM_DIAG and DM_LONGFRAME parsing (mirrors hle_diag_on / mtl_diag_on / longframe_on) ----------
static int parse_diag(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static int parse_longframe(const char *e) {
    return !(e && (!strcmp(e, "0") || !strcmp(e, "off")));
}

static void test_diag_and_longframe_parsing(void) {
    CHECK(parse_diag(NULL) == 0, "DM_DIAG unset -> 0 (lean)");
    CHECK(parse_diag("") == 0, "DM_DIAG empty -> 0 (lean)");
    CHECK(parse_diag("0") == 0, "DM_DIAG=0 -> 0 (lean)");
    CHECK(parse_diag("off") == 0, "DM_DIAG=off -> 0 (lean)");
    CHECK(parse_diag("1") == 1, "DM_DIAG=1 -> 1 (full)");
    CHECK(parse_diag("on") == 1, "DM_DIAG=on -> 1 (full)");
    CHECK(parse_diag("verbose") == 1, "DM_DIAG=verbose -> 1 (full)");

    CHECK(parse_longframe(NULL) == 1, "DM_LONGFRAME unset -> 1");
    CHECK(parse_longframe("") == 1, "DM_LONGFRAME empty -> 1");
    CHECK(parse_longframe("1") == 1, "DM_LONGFRAME=1 -> 1");
    CHECK(parse_longframe("0") == 0, "DM_LONGFRAME=0 -> 0");
    CHECK(parse_longframe("off") == 0, "DM_LONGFRAME=off -> 0");
}

// ---------- 2. 3-state nq_probe_mode & nq_cost_begin / nq_cost_end_role (mirrors dm/gfx/nvn/nvn_queue.inc) ----------
static int parse_probe_mode(const char *e) {
    if (e && !strcmp(e, "full")) return 2;
    if (e && (!strcmp(e, "0") || !strcmp(e, "off") || !strcmp(e, "lean"))) return 0;
    return 1;
}

typedef struct { uint64_t wall, cpu, instr, cycles, sys, out, pin, flt; } nq_cost;

static struct {
    int mode;
    uint64_t clk_ns;
    uint64_t cost_out_ns;
    unsigned traps_task_info;
    unsigned traps_thread_info;
    unsigned traps_thread_self;
    unsigned traps_thr_counts;
    unsigned calls_clock_cpu;
    _Atomic uint64_t g_nvn_ns, g_sub_wall_ns, g_cum_sub_wall_ns;
    _Atomic uint64_t g_sub_cpu_ns, g_cum_sub_cpu_ns;
    _Atomic uint64_t g_sub_instr, g_cum_sub_instr, g_cum_sub_cyc, g_cum_sub_sys_ns;
    _Atomic uint64_t g_lfs_wall[2], g_lfs_cpu[2], g_lfs_sys[2], g_lfs_pin[2], g_lfs_flt[2];
} S;

static void sim_reset(int mode) {
    memset(&S, 0, sizeof S);
    S.mode = mode;
    S.clk_ns = 1000000ull;
}

static uint64_t sim_now_ns(void) { return S.clk_ns; }

static void sim_task_events(uint64_t *pin, uint64_t *flt) {
    S.traps_task_info++;
    *pin = 10 + S.traps_task_info;
    *flt = 100 + S.traps_task_info * 2;
}

static void sim_thr_times(uint64_t *cpu, uint64_t *sys) {
    S.traps_thread_info++;
    *cpu = S.clk_ns / 2;
    *sys = S.clk_ns / 10;
}

static uint64_t sim_clock_cpu(void) {
    S.calls_clock_cpu++;
    return S.clk_ns / 2;
}

static uint64_t sim_thr_sys_ns(void) {
    S.traps_thread_self++;
    S.traps_thread_info++;
    return S.clk_ns / 10;
}

static void sim_thr_counts(uint64_t *ins, uint64_t *cyc) {
    S.traps_thr_counts++;
    *ins = S.clk_ns * 3;
    *cyc = S.clk_ns * 2;
}

static nq_cost sim_cost_begin(void) {
    nq_cost c = {.wall = sim_now_ns(), .out = S.cost_out_ns};
    if (!S.mode) return c;
    sim_task_events(&c.pin, &c.flt);
    if (S.mode == 2) { c.cpu = sim_clock_cpu(); c.sys = sim_thr_sys_ns(); }
    else sim_thr_times(&c.cpu, &c.sys);
    sim_thr_counts(&c.instr, &c.cycles);
    return c;
}

static nq_cost sim_cost_end_role(nq_cost c, int replay) {
    uint64_t dw = sim_now_ns() - c.wall, out = S.cost_out_ns - c.out;
    dw = dw > out ? dw - out : 0;
    atomic_fetch_add(&S.g_nvn_ns, dw);
    atomic_fetch_add(&S.g_sub_wall_ns, dw);
    atomic_fetch_add(&S.g_cum_sub_wall_ns, dw);
    const int k = replay ? 0 : 1;
    atomic_fetch_add_explicit(&S.g_lfs_wall[k], dw, memory_order_relaxed);
    if (!S.mode) return (nq_cost){.wall = dw};
    uint64_t cpu = 0, sys = 0, ins = 0, cyc = 0;
    if (S.mode == 2) cpu = sim_clock_cpu(); else sim_thr_times(&cpu, &sys);
    sim_thr_counts(&ins, &cyc);
    if (S.mode == 2) sys = sim_thr_sys_ns();
    uint64_t dc = cpu - c.cpu;
    atomic_fetch_add(&S.g_sub_cpu_ns, dc);
    atomic_fetch_add(&S.g_cum_sub_cpu_ns, dc);
    uint64_t pin = 0, flt = 0;
    sim_task_events(&pin, &flt);
    if (c.pin | c.flt) {
        atomic_fetch_add_explicit(&S.g_lfs_pin[k], pin - c.pin, memory_order_relaxed);
        atomic_fetch_add_explicit(&S.g_lfs_flt[k], flt - c.flt, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&S.g_lfs_cpu[k], dc, memory_order_relaxed);
    atomic_fetch_add_explicit(&S.g_lfs_sys[k], sys - c.sys, memory_order_relaxed);
    atomic_fetch_add(&S.g_sub_instr, ins - c.instr);
    atomic_fetch_add(&S.g_cum_sub_instr, ins - c.instr);
    atomic_fetch_add(&S.g_cum_sub_cyc, cyc - c.cycles);
    atomic_fetch_add(&S.g_cum_sub_sys_ns, sys - c.sys);
    return (nq_cost){.wall = dw, .cpu = dc};
}

static void test_submit_probes(void) {
    CHECK(parse_probe_mode("0") == 0, "DM_NVN_SUBMIT_PROBES=0 -> mode 0 (lean)");
    CHECK(parse_probe_mode("off") == 0, "DM_NVN_SUBMIT_PROBES=off -> mode 0 (lean)");
    CHECK(parse_probe_mode("lean") == 0, "DM_NVN_SUBMIT_PROBES=lean -> mode 0 (lean)");
    CHECK(parse_probe_mode(NULL) == 1, "DM_NVN_SUBMIT_PROBES unset -> mode 1 (default; t_wait_event compatible)");
    CHECK(parse_probe_mode("1") == 1, "DM_NVN_SUBMIT_PROBES=1 -> mode 1");
    CHECK(parse_probe_mode("default") == 1, "DM_NVN_SUBMIT_PROBES=default -> mode 1");
    CHECK(parse_probe_mode("full") == 2, "DM_NVN_SUBMIT_PROBES=full -> mode 2");

    enum { N = 1000 };
    // Mode 0: lean wall-only -> ZERO Mach traps across 1000 scopes
    sim_reset(0);
    for (int i = 0; i < N; i++) {
        nq_cost c = sim_cost_begin();
        S.clk_ns += 5000;
        if (i % 2 == 0) S.cost_out_ns += 1000;   // replay yielded 1000 ns
        nq_cost res = sim_cost_end_role(c, i % 2 == 0 ? 1 : 0);
        CHECK(res.wall == (i % 2 == 0 ? 4000ull : 5000ull) && res.cpu == 0, "lean scope returns adjusted wall and 0 cpu");
    }
    CHECK(S.traps_task_info == 0, "mode 0: 0 task_info traps");
    CHECK(S.traps_thread_info == 0, "mode 0: 0 thread_info traps");
    CHECK(S.traps_thread_self == 0, "mode 0: 0 mach_thread_self traps");
    CHECK(S.traps_thr_counts == 0, "mode 0: 0 thread_selfcounts traps");
    CHECK(S.calls_clock_cpu == 0, "mode 0: 0 clock_gettime CPU calls");
    CHECK(atomic_load(&S.g_lfs_wall[0]) == 500ull * 4000ull, "mode 0: replay wall accounted accurately");
    CHECK(atomic_load(&S.g_lfs_wall[1]) == 500ull * 5000ull, "mode 0: game-thread wall accounted accurately");
    CHECK(atomic_load(&S.g_nvn_ns) == 500ull * 9000ull, "mode 0: g_nvn_ns matches total wall");
    CHECK(atomic_load(&S.g_cum_sub_wall_ns) == 500ull * 9000ull, "mode 0: g_cum_sub_wall_ns matches total wall");
    CHECK(atomic_load(&S.g_cum_sub_cpu_ns) == 0, "mode 0: cpu counters untouched");

    // Mode 0 clamp when out > dw
    {
        nq_cost c = sim_cost_begin();
        S.clk_ns += 100;
        S.cost_out_ns += 500;
        nq_cost res = sim_cost_end_role(c, 1);
        CHECK(res.wall == 0, "mode 0: dw clamped to 0 when out > wall");
    }

    // Mode 1: default -> 0 mach_thread_self, 2*N thread_info, 2*N task_info, 2*N thr_counts
    sim_reset(1);
    for (int i = 0; i < N; i++) {
        nq_cost c = sim_cost_begin();
        S.clk_ns += 6000;
        nq_cost res = sim_cost_end_role(c, 0);
        CHECK(res.wall == 6000ull && res.cpu == 3000ull, "mode 1 returns wall and cpu");
    }
    CHECK(S.traps_thread_self == 0 && S.traps_thread_info == 2u * N, "mode 1: t_wait_event contract (self==0, info==2*N)");
    CHECK(S.traps_task_info == 2u * N && S.traps_thr_counts == 2u * N, "mode 1: task_info and thr_counts called twice per scope");
    CHECK(atomic_load(&S.g_lfs_pin[1]) == N && atomic_load(&S.g_lfs_flt[1]) == 2u * N, "mode 1: page-ins and faults accumulated");

    // Mode 2: full -> 2*N mach_thread_self, 2*N thread_info, 2*N clock_gettime
    sim_reset(2);
    for (int i = 0; i < N; i++) {
        nq_cost c = sim_cost_begin();
        S.clk_ns += 6000;
        (void)sim_cost_end_role(c, 1);
    }
    CHECK(S.traps_thread_self == 2u * N && S.traps_thread_info == 2u * N, "mode 2: t_wait_event full contract (self==2*N, info==2*N)");
    CHECK(S.calls_clock_cpu == 2u * N && S.traps_task_info == 2u * N, "mode 2: clock_gettime and task_info called twice per scope");

    // Per-present nq_task_events gated by longframe_on()
    unsigned present_traps_off = 0, present_traps_on = 0;
    for (int f = 0; f < 300; f++) {
        if (parse_longframe("0")) present_traps_off++;
        if (parse_longframe(NULL)) present_traps_on++;
    }
    CHECK(present_traps_off == 0 && present_traps_on == 300, "per-present nq_task_events skipped when DM_LONGFRAME=0");
}

// ---------- 3. Conditional pthread_cond_broadcast in gfx_leave() (mirrors hle_nvn.c:2611) ----------
static struct {
    int susp;
    int inflight;
    unsigned broadcasts;
} G;

static void sim_gfx_leave(void) {
    G.inflight--;
    if (G.susp && !G.inflight) G.broadcasts++;
}

static void test_gfx_leave_broadcast(void) {
    memset(&G, 0, sizeof G);
    // Steady state: 1000 enter/leave pairs with susp==0 -> 0 broadcasts
    for (int i = 0; i < 1000; i++) {
        G.inflight++;
        sim_gfx_leave();
    }
    CHECK(G.broadcasts == 0 && G.inflight == 0, "gfx_leave: 0 broadcasts in steady state (g_susp==0)");

    // Overlapping submits while suspending: 3 calls in flight, susp turns on
    G.inflight = 3;
    G.susp = 1;
    sim_gfx_leave();   // 3 -> 2
    CHECK(G.broadcasts == 0, "gfx_leave: no broadcast while 2 calls still in flight");
    sim_gfx_leave();   // 2 -> 1
    CHECK(G.broadcasts == 0, "gfx_leave: no broadcast while 1 call still in flight");
    sim_gfx_leave();   // 1 -> 0
    CHECK(G.broadcasts == 1 && G.inflight == 0, "gfx_leave: broadcasts exactly once when last in-flight call exits under g_susp");
}

// ---------- 4. gpu_probe_wanted() consumer matrix & power_tick() decoupling (mirrors hle_nvn.c:3828) ----------
typedef struct {
    const char *env_gpu_probe;
    int diag;
    int power_detail;
    int clock_kick;
    int clock_rescue;
    int drs_gpu;
} probe_cfg;

static int eval_gpu_probe_wanted(const probe_cfg *c) {
    if (c->env_gpu_probe && *c->env_gpu_probe) {
        return (strcmp(c->env_gpu_probe, "0") != 0 && strcmp(c->env_gpu_probe, "off") != 0) ? 1 : 0;
    }
    return c->diag || c->power_detail || c->clock_kick || c->clock_rescue || c->drs_gpu;
}

static void test_gpu_probe_matrix(void) {
    // Explicit off overrides everything
    probe_cfg c = {.env_gpu_probe = "0", .diag = 1, .power_detail = 1, .clock_kick = 1, .clock_rescue = 1, .drs_gpu = 1};
    CHECK(eval_gpu_probe_wanted(&c) == 0, "DM_GPU_PROBE=0 overrides all consumers and diag");
    c.env_gpu_probe = "off";
    CHECK(eval_gpu_probe_wanted(&c) == 0, "DM_GPU_PROBE=off overrides all consumers and diag");

    // Explicit on forces probe even when all consumers and power_detail are off
    probe_cfg c_on = {.env_gpu_probe = "1"};
    CHECK(eval_gpu_probe_wanted(&c_on) == 1, "DM_GPU_PROBE=1 forces probe on");

    // Lean default with no consumers -> off (0 GPU probes)
    probe_cfg lean = {0};
    CHECK(eval_gpu_probe_wanted(&lean) == 0, "lean mode with no consumers -> gpu_probe_wanted == 0");

    // Each individual consumer enables probe even when DM_POWER_DETAIL=0 and DM_DIAG=0
    probe_cfg p1 = {.diag = 1};
    probe_cfg p2 = {.power_detail = 1};
    probe_cfg p3 = {.clock_kick = 1};
    probe_cfg p4 = {.clock_rescue = 1};
    probe_cfg p5 = {.drs_gpu = 1};
    CHECK(eval_gpu_probe_wanted(&p1) == 1, "DM_DIAG=1 enables GPU probe");
    CHECK(eval_gpu_probe_wanted(&p2) == 1, "DM_POWER_DETAIL=1 enables GPU probe");
    CHECK(eval_gpu_probe_wanted(&p3) == 1, "clock_kick enables GPU probe even with DM_POWER_DETAIL=0");
    CHECK(eval_gpu_probe_wanted(&p4) == 1, "clock_rescue enables GPU probe even with DM_POWER_DETAIL=0");
    CHECK(eval_gpu_probe_wanted(&p5) == 1, "drs_gpu enables GPU probe even with DM_POWER_DETAIL=0");

    // Verify 1 Hz decoupling in power_tick: never called twice per second when power_detail==1,
    // still called once per second when power_detail==0 and clock_kick==1, and 0 times when lean.
    for (int scenario = 0; scenario < 3; scenario++) {
        probe_cfg cfg = scenario == 0 ? lean : (scenario == 1 ? p3 : p2);
        uint64_t pt0 = 0, t0 = 0;
        unsigned probe_calls = 0, detail_calls = 0;
        for (int sec = 0; sec < 5; sec++) {
            for (int f = 0; f < 60; f++) {
                uint64_t t = 1000000000ull + (uint64_t)sec * 1000000000ull + (uint64_t)f * 16666667ull;
                if (!pt0 || t - pt0 >= 1000000000ull) {
                    pt0 = t;
                    if (eval_gpu_probe_wanted(&cfg)) probe_calls++;
                }
                if (!cfg.power_detail) continue;
                if (t0 && t - t0 < 1000000000ull) continue;
                detail_calls++;
                t0 = t;
            }
        }
        if (scenario == 0) CHECK(probe_calls == 0 && detail_calls == 0, "power_tick lean: 0 probes, 0 power ticks");
        if (scenario == 1) CHECK(probe_calls == 5 && detail_calls == 0, "power_tick clock_kick + power_detail=0: 5 probes (1/s), 0 power ticks");
        if (scenario == 2) CHECK(probe_calls == 5 && detail_calls == 5, "power_tick power_detail=1: 5 probes (1/s, not 2/s), 5 power ticks");
    }
}

// ---------- 5. WindowSetNumActiveTextures (active_count) gating (mirrors hle_nvn.c:6041) ----------
typedef struct {
    int diag;
    int wa_log;
    _Atomic int once;
    unsigned red_logs;
    unsigned info_logs;
} wa_sim;

static int sim_active_count(wa_sim *w, int n, int ntex) {
    if (n < 1 || (ntex && n > ntex)) { w->red_logs++; return 0; }
    if (w->diag || w->wa_log) {
        if (!ntex) w->info_logs++;
        else if (n != ntex) w->info_logs++;
    } else if (ntex && n != ntex) {
        if (!atomic_exchange_explicit(&w->once, 1, memory_order_relaxed)) w->info_logs++;
    }
    return n;
}

static void test_window_active_textures_gating(void) {
    wa_sim w = {0};
    // Lean mode: out-of-range ALWAYS logs [RED]
    CHECK(sim_active_count(&w, 0, 3) == 0 && w.red_logs == 1, "active_count(0, 3) -> [RED] in lean mode");
    CHECK(sim_active_count(&w, 4, 3) == 0 && w.red_logs == 2, "active_count(4, 3) -> [RED] again in lean mode (never suppressed)");
    // Lean mode: ntex==0 is quiet; n==ntex is quiet; n!=ntex logs at most ONCE
    CHECK(sim_active_count(&w, 2, 0) == 2 && w.info_logs == 0, "lean: ntex==0 produces no spam");
    CHECK(sim_active_count(&w, 3, 3) == 3 && w.info_logs == 0, "lean: n==ntex produces no spam");
    CHECK(sim_active_count(&w, 2, 3) == 2 && w.info_logs == 1, "lean: first n!=ntex logs once");
    for (int i = 0; i < 50; i++) {
        CHECK(sim_active_count(&w, 2, 3) == 2, "lean: repeated n!=ntex still returns n");
    }
    CHECK(w.info_logs == 1, "lean: repeated n!=ntex logged only once total");

    // Diag mode: logs every time as before
    wa_sim wd = {.diag = 1};
    CHECK(sim_active_count(&wd, 2, 0) == 2 && wd.info_logs == 1, "diag: ntex==0 logs");
    CHECK(sim_active_count(&wd, 2, 3) == 2 && wd.info_logs == 2, "diag: first n!=ntex logs");
    CHECK(sim_active_count(&wd, 2, 3) == 2 && wd.info_logs == 3, "diag: second n!=ntex logs");

    // DM_NVN_WIN_ACTIVE_LOG (wa_log) mode: logs every time even when DM_DIAG=0
    wa_sim wl = {.wa_log = 1};
    CHECK(sim_active_count(&wl, 2, 3) == 2 && wl.info_logs == 1, "wa_log: first n!=ntex logs");
    CHECK(sim_active_count(&wl, 2, 3) == 2 && wl.info_logs == 2, "wa_log: second n!=ntex logs");
}

// ---------- 6. lean_summary 60-second / suspend cadence & ring reset (mirrors hle_nvn.c) ----------
static int dcmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static void test_lean_summary_policy(void) {
    enum { TWIN = 300 };
    uint64_t t0 = 1000000000ull, last_ns = 0, last_f = 0;
    unsigned win_drop = 0, prints = 0, g_presn = 0, g_ui_pw[2] = {0, 0};
    double win_p99 = 0, last_fps = 0, last_p99 = 0;
    unsigned last_drop = 0;
    double g_pres_iv[TWIN], g_pres_exp[TWIN];

    // Simulate 12 windows of 300 frames each (5 s per window = 60 s at 60 fps)
    for (int w = 1; w <= 12; w++) {
        uint64_t frame = (uint64_t)w * TWIN;
        uint64_t now = t0 + (uint64_t)w * 5000000000ull;
        for (unsigned i = 0; i < TWIN; i++) {
            g_pres_exp[i] = 16.667;
            g_pres_iv[i] = (w == 4 && i == 299) ? 33.333 : 16.667;   // 1 dropped frame in window 4
        }
        g_presn = TWIN;
        g_ui_pw[0] = 3;

        // Non-forced 300-frame boundary
        unsigned n = g_presn < TWIN ? g_presn : TWIN, k = 0, drop = 0;
        double v[TWIN];
        for (unsigned i = 0; i < n; i++) {
            double x = g_pres_iv[i];
            if (x < 0) drop++;
            else if (x > 0) { v[k++] = x; drop += x > g_pres_exp[i] * 1.5; }
        }
        double p99 = 0;
        if (k) { qsort(v, k, sizeof *v, dcmp); p99 = v[(k * 99) / 100 < k ? (k * 99) / 100 : k - 1]; }
        win_drop += drop;
        if (p99 > win_p99) win_p99 = p99;
        g_presn = 0;
        memset(g_ui_pw, 0, sizeof g_ui_pw);

        CHECK(g_presn == 0 && g_ui_pw[0] == 0, "lean_summary resets g_presn and g_ui_pw on every 300-frame boundary");

        if (!last_ns) last_ns = t0;
        uint64_t dt_ns = now - last_ns;
        if (dt_ns >= 60000000000ull) {
            prints++;
            last_fps = (double)(frame - last_f) / (dt_ns / 1e9);
            last_p99 = win_p99;
            last_drop = win_drop;
            last_ns = now;
            last_f = frame;
            win_drop = 0;
            win_p99 = 0;
        }
        if (w < 12) CHECK(prints == 0, "lean_summary stays silent before 60 s");
    }
    CHECK(prints == 1, "lean_summary prints once at 60 s");
    CHECK(last_fps > 59.9 && last_fps < 60.1, "lean_summary computes 60.0 fps over 60 s window");
    CHECK(last_drop == 1, "lean_summary accumulates dropped frames across 300-frame slices");
    CHECK(last_p99 > 16.5 && last_p99 < 16.8, "lean_summary tracks p99 across 300-frame slices");

    // Forced suspend summary with no new frames -> suppressed (0 duplicate prints)
    if (3600ull > last_f) prints++;
    CHECK(prints == 1, "forced suspend summary skips duplicate when frame == last_f");

    // Forced suspend summary after 150 more frames -> emits immediately
    uint64_t susp_frame = 3750ull;
    if (susp_frame > last_f) { prints++; last_f = susp_frame; }
    CHECK(prints == 2, "forced suspend summary emits when frame > last_f");
}

int main(void) {
    test_diag_and_longframe_parsing();
    test_submit_probes();
    test_gfx_leave_broadcast();
    test_gpu_probe_matrix();
    test_window_active_textures_gating();
    test_lean_summary_policy();
    printf("t_w26_lean_gfx: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
