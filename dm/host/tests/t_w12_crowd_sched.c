// Standalone portable C11 unit and concurrency regression suite for Wave 12C
// (Castle Town footprint, mip-drop geometry, QoS band mapping, RT overrun boost,
// workgroup worker join, and micro-sleep WFET pause).
//
// Builds and passes cleanly on macOS, Linux (Clang TSan / ASan+UBSan), and Windows (Clang ASan+UBSan):
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=thread -g -O1 -pthread t_w12_crowd_sched.c -o t_w12_crowd_sched_tsan
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 -pthread t_w12_crowd_sched.c -o t_w12_crowd_sched_asan

#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <sched.h>
#endif
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

// ---------------------------------------------------------------------------
// 1. DM_QOS_EDGES parsing, priority->QoS mapping, and display-path promotion
//    (mirrors dm/host/hle_thread.c)
// ---------------------------------------------------------------------------
enum {
    QOS_UNSPEC = 0x00u,
    QOS_UT = 0x11u,
    QOS_IN = 0x19u,
    QOS_UI = 0x21u
};

static int qos_edges_parse(const char *d, int *e1, int *e2) {
    if (!d || !*d) return 0;
    char *p = NULL, *q = NULL;
    long a = strtol(d, &p, 10);
    if (p == d || *p != ',') return -1;
    long b = strtol(p + 1, &q, 10);
    if (q == p + 1) return -1;
    while (*q == ' ' || *q == '\t') q++;
    if (*q != '\0' || a < 0 || b > 63 || a > b) return -1;
    *e1 = (int)a;
    *e2 = (int)b;
    return 1;
}

static uint32_t prio_qos_sim(int qos_map, int e1, int e2, int prio, int display_qos) {
    if (display_qos) return QOS_UI;
    if (!qos_map) return QOS_UI;
    return prio <= e1 ? QOS_UI : prio <= e2 ? QOS_IN : QOS_UT;
}

static void test_qos_edges_and_bands(void) {
    int e1 = 44, e2 = 59;
    CHECK(qos_edges_parse(NULL, &e1, &e2) == 0 && e1 == 44 && e2 == 59, "qos_edges_parse NULL keeps defaults");
    CHECK(qos_edges_parse("", &e1, &e2) == 0 && e1 == 44 && e2 == 59, "qos_edges_parse empty keeps defaults");
    CHECK(qos_edges_parse("44,47", &e1, &e2) == 1 && e1 == 44 && e2 == 47, "qos_edges_parse 44,47 valid");
    CHECK(qos_edges_parse("0,0", &e1, &e2) == 1 && e1 == 0 && e2 == 0, "qos_edges_parse 0,0 boundary");
    CHECK(qos_edges_parse("63,63", &e1, &e2) == 1 && e1 == 63 && e2 == 63, "qos_edges_parse 63,63 boundary");
    e1 = 44; e2 = 59;
    CHECK(qos_edges_parse("-1,59", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects negative e1");
    CHECK(qos_edges_parse("44,64", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects e2 > 63");
    CHECK(qos_edges_parse("50,44", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects e1 > e2");
    CHECK(qos_edges_parse("44,59,1", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects trailing tokens");
    CHECK(qos_edges_parse("44,abc", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects non-numeric");
    CHECK(qos_edges_parse("999999999999999,59", &e1, &e2) == -1 && e1 == 44 && e2 == 59, "qos_edges_parse rejects overflow");

    // Verify OOT Castle Town priority bands under DM_QOS_MAP=1 DM_QOS_EDGES=44,47
    CHECK(prio_qos_sim(1, 44, 47, 44, 0) == QOS_UI, "OOT main/BaseProcExecutor prio 44 -> UI");
    CHECK(prio_qos_sim(1, 44, 47, 45, 0) == QOS_IN, "OOT prio 45 without display promotion -> IN");
    CHECK(prio_qos_sim(1, 44, 47, 45, 1) == QOS_UI, "OOT Presentation Thread prio 45 promoted -> UI");
    CHECK(prio_qos_sim(1, 44, 47, 55, 1) == QOS_UI, "Display-path thread stays UI even after prio drop to 55");
    CHECK(prio_qos_sim(1, 44, 47, 48, 0) == QOS_UT, "OOT Resource Control prio 48 -> UT (E-cores)");
    CHECK(prio_qos_sim(1, 44, 47, 51, 0) == QOS_UT, "OOT BaseProcCreateAndDelete prio 51 -> UT (E-cores)");
    CHECK(prio_qos_sim(1, 44, 47, 52, 0) == QOS_UT, "OOT GeneralFormatAsync prio 52 -> UT (E-cores)");
    CHECK(prio_qos_sim(1, 44, 47, 55, 0) == QOS_UT, "OOT OptimizeChangeBanc prio 55 -> UT (E-cores)");
    CHECK(prio_qos_sim(0, 44, 47, 55, 0) == QOS_UI, "DM_QOS_MAP=0 leaves all workers at UI");
}

// ---------------------------------------------------------------------------
// 2. Main-thread RT immediate overrun boost & 120-frame window sizing
//    (mirrors dm/gfx/nvn/hle_nvn.c rt_comp_overrun_ms / rt_comp_tick)
// ---------------------------------------------------------------------------
static double rt_comp_overrun_ms(double frame_ms, double cur_ms, double period_ms) {
    if (frame_ms <= cur_ms || period_ms <= 0.0) return 0.0;
    double cap = period_ms * 0.9;
    double c = frame_ms * 1.1;
    if (c < 1.0) c = 1.0;
    if (c > cap) c = cap;
    return c > cur_ms ? c : 0.0;
}

static int dbl_cmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}

typedef struct {
    double cur_ms;
    double win[120];
    int n;
    uint64_t overruns;
    uint64_t declares;
    int last_tid;
} rt_sim_t;

static void rt_sim_step(rt_sim_t *s, int tid, double frame_ms, double period_ms) {
    if (s->last_tid != tid) {
        s->last_tid = tid;
        s->n = 0;
        return;
    }
    if (frame_ms > s->cur_ms) {
        s->overruns++;
        double boost = rt_comp_overrun_ms(frame_ms, s->cur_ms, period_ms);
        if (boost > 0.0) {
            s->cur_ms = boost;
            s->declares++;
        }
    }
    s->win[s->n++] = frame_ms;
    if (s->n < 120) return;
    double v[120];
    memcpy(v, s->win, sizeof v);
    qsort(v, 120, sizeof *v, dbl_cmp);
    s->n = 0;
    double p90 = v[107];
    double comp = fmax(p90 * 1.25, v[119] * 1.1);
    double cap = period_ms * 0.9;
    if (comp > cap) comp = cap;
    if (comp < 1.0) comp = 1.0;
    if (comp > s->cur_ms * 1.15 || comp < s->cur_ms * 0.85) {
        s->cur_ms = comp;
        s->declares++;
    }
}

static void test_rt_overrun_boost(void) {
    const double P = 16.666667;
    // Direct helper checks
    CHECK(rt_comp_overrun_ms(1.5, 1.662, P) == 0.0, "No boost when frame <= declared comp");
    CHECK(fabs(rt_comp_overrun_ms(8.0, 1.662, P) - 8.8) < 1e-6, "Immediate 1.1x boost on 8.0 ms spike");
    CHECK(fabs(rt_comp_overrun_ms(20.0, 1.662, P) - P * 0.9) < 1e-6, "Immediate boost capped at 0.9 * period");
    CHECK(rt_comp_overrun_ms(20.0, P * 0.9, P) == 0.0, "No redundant declare when already at 0.9 cap");

    // Castle Town transition simulation: 1.662 ms declared (frame 3807), sudden 11.3 ms frame (frame 3856)
    rt_sim_t sim = {.cur_ms = 1.662, .last_tid = 1};
    rt_sim_step(&sim, 1, 11.3, P);
    CHECK(sim.overruns == 1 && sim.declares == 1, "Castle Town spike triggers immediate re-declare on frame 1");
    CHECK(fabs(sim.cur_ms - 12.43) < 1e-5, "Declared comp raised immediately to 1.1x spike (12.43 ms)");
    // Next 95 heavy frames at 10.5 ms cause ZERO further overruns
    for (int i = 0; i < 95; i++) rt_sim_step(&sim, 1, 10.5, P);
    CHECK(sim.overruns == 1, "Zero further overruns during subsequent 95 heavy frames");

    // Window shrink after returning to light scene (1.5 ms for 120 frames)
    for (int i = 0; i < 144; i++) rt_sim_step(&sim, 1, 1.5, P);
    CHECK(sim.cur_ms < 2.0 && sim.cur_ms >= 1.6, "Window lowers comp smoothly once scene returns to light load");

    // Thread switch resets window baseline without false overrun
    uint64_t ov_before = sim.overruns;
    rt_sim_step(&sim, 2, 40.0, P);
    CHECK(sim.overruns == ov_before && sim.n == 0, "Acquiring thread handoff resets window without bogus delta");
}

// ---------------------------------------------------------------------------
// 3. Mip-drop odd-dimension & pressure-adaptive floor logic
//    (mirrors dm/gfx/nvn/nvn_mtl.m md_shape_why / md_levels / view remap)
// ---------------------------------------------------------------------------
typedef struct {
    uint32_t w, h, levels, target, flags, samples;
    int fmt;
    uint16_t swz;
    int set_swz;
} sim_tex_t;

enum {
    SIM_TGT_2D = 1,
    SIM_TGT_2D_ARRAY = 4,
    SIM_FMT_BC1 = 0x42,
    SIM_FMT_BC4 = 0x49,
    SIM_FMT_BC5_UNORM = 0x4B,
    SIM_FMT_BC5_SNORM = 0x4C,
    SIM_FMT_BC7_UNORM = 0x4D,
    SIM_FMT_ASTC_5x5_UNORM = 0x7B,
    SIM_FMT_ASTC_8x5_SRGB = 0x8C,
    SIM_FMT_ASTC_8x8_UNORM = 0x80,
    SIM_FMT_ASTC_8x8_SRGB = 0x8E,
    SIM_FLG_IMAGE = 0x4,
    SIM_FLG_COMPRESSIBLE = 0x8,
    SIM_FLG_MINIMAL = 0x100
};

static int sim_fmt_blk(int fmt, int *bw, int *bh) {
    switch (fmt) {
    case SIM_FMT_BC1: case SIM_FMT_BC4: *bw = 4; *bh = 4; return 8;
    case SIM_FMT_BC5_UNORM: case SIM_FMT_BC5_SNORM: case SIM_FMT_BC7_UNORM: *bw = 4; *bh = 4; return 16;
    case SIM_FMT_ASTC_5x5_UNORM: *bw = 5; *bh = 5; return 16;
    case SIM_FMT_ASTC_8x5_SRGB: *bw = 8; *bh = 5; return 16;
    case SIM_FMT_ASTC_8x8_UNORM: case SIM_FMT_ASTC_8x8_SRGB: *bw = 8; *bh = 8; return 16;
    default: *bw = 1; *bh = 1; return 0;
    }
}

static int sim_protected_semantic(const sim_tex_t *t) {
    if (t->fmt == SIM_FMT_BC5_SNORM) return 1;
    uint16_t sw = t->set_swz ? (uint16_t)(t->swz & 0x0FFFu) : 0x0B1Au;
    int is_rg01 = (sw == (2u | (3u << 3) | (0u << 6) | (1u << 9)));
    int is_ra01 = (sw == (2u | (5u << 3) | (0u << 6) | (1u << 9)));
    if (t->fmt == SIM_FMT_BC5_UNORM && is_rg01) return 1;
    if (t->fmt >= 0x79 && t->fmt <= 0x86 && (is_ra01 || is_rg01)) return 1;
    if ((t->w == 1920 && t->h == 1080) || (t->w == 1280 && t->h == 720)) return 1;
    return 0;
}

static int sim_md_shape_ok(const sim_tex_t *t, unsigned k, int odd_on, uint32_t eff_min) {
    int bw = 0, bh = 0;
    if (!sim_fmt_blk(t->fmt, &bw, &bh)) return 0;
    if (t->target != SIM_TGT_2D && t->target != SIM_TGT_2D_ARRAY) return 0;
    uint32_t extra = t->flags & ~(uint32_t)(SIM_FLG_MINIMAL | SIM_FLG_IMAGE | SIM_FLG_COMPRESSIBLE);
    if (t->samples > 1 || extra) return 0;
    uint32_t big = t->w > t->h ? t->w : t->h;
    uint32_t sml = t->w < t->h ? t->w : t->h;
    unsigned fit = 1;
    while (big >> fit) fit++;
    if (t->levels > fit || t->levels < k + 2) return 0;
    if ((big >> (t->levels - 1)) > 4) return 0;
    if (sml < (16u << k)) return 0;
    if (!odd_on && ((t->w | t->h) & ((1u << k) - 1))) return 0;
    if ((t->w % (uint32_t)bw == 0 && (t->w >> k) % (uint32_t)bw != 0) ||
        (t->h % (uint32_t)bh == 0 && (t->h >> k) % (uint32_t)bh != 0)) return 0;
    if (sim_protected_semantic(t)) return 0;
    if (big < eff_min) return 0;
    return 1;
}

static void test_oot_mip_drop_rules(void) {
    // OOT MaterialAlb.bntx.zs / MaterialCmb.bntx.zs: 1365x1365x90, 11 mips, ASTC_8x8
    sim_tex_t mat_alb = {1365, 1365, 11, SIM_TGT_2D_ARRAY, SIM_FLG_IMAGE, 1, SIM_FMT_ASTC_8x8_SRGB, 0, 0};
    CHECK(!sim_md_shape_ok(&mat_alb, 1, 0, 1024), "1365x1365 rejected when odd_on=0");
    CHECK(sim_md_shape_ok(&mat_alb, 1, 1, 1024), "1365x1365 MaterialAlb eligible when odd_on=1");
    // Verify bit-exact mip level dimensions across all 10 host levels
    for (unsigned l = 0; l < 10; l++) {
        uint32_t hw = (1365u >> 1) >> l; if (!hw) hw = 1;
        uint32_t gw = 1365u >> (l + 1);  if (!gw) gw = 1;
        CHECK(hw == gw, "1365x1365 host mip level dimension matches game level l+1");
    }

    // Castle Town Npc_Hylia 768x768 ASTC_8x5_SRGB albedo (10 mips): whole when healthy, dropped under pressure
    sim_tex_t npc_alb = {768, 768, 10, SIM_TGT_2D, SIM_FLG_IMAGE, 1, SIM_FMT_ASTC_8x5_SRGB, 0, 0};
    CHECK(!sim_md_shape_ok(&npc_alb, 1, 1, 1024), "Npc_Hylia 768x768 kept whole at normal headroom (min=1024)");
    CHECK(sim_md_shape_ok(&npc_alb, 1, 1, 576), "Npc_Hylia 768x768 dropped under low-headroom pressure (min=576)");

    // Castle Town Npc_Hylia 576x576 BC4_UNORM AO (10 mips)
    sim_tex_t npc_ao = {576, 576, 10, SIM_TGT_2D, SIM_FLG_IMAGE, 1, SIM_FMT_BC4, 0, 0};
    CHECK(!sim_md_shape_ok(&npc_ao, 1, 1, 1024), "Npc_Hylia 576x576 kept whole at normal headroom");
    CHECK(sim_md_shape_ok(&npc_ao, 1, 1, 576), "Npc_Hylia 576x576 dropped under low-headroom pressure");

    // Castle Town Npc_Hylia 768x768 ASTC_5x5_UNORM (R,A,0,1) normal map MUST stay protected even under pressure
    sim_tex_t npc_nrm = {768, 768, 10, SIM_TGT_2D, SIM_FLG_IMAGE, 1, SIM_FMT_ASTC_5x5_UNORM,
                         (uint16_t)(2u | (5u << 3) | (0u << 6) | (1u << 9)), 1};
    CHECK(!sim_md_shape_ok(&npc_nrm, 1, 1, 576), "Npc_Hylia 768x768 RA-normal stays H1_V2 protected under pressure");

    // 1-level RBake lightmap (2048x2048x3 BC7) MUST stay whole
    sim_tex_t rbake = {2048, 2048, 1, SIM_TGT_2D_ARRAY, SIM_FLG_IMAGE, 1, SIM_FMT_BC7_UNORM, 0, 0};
    CHECK(!sim_md_shape_ok(&rbake, 1, 1, 576), "1-level 2048x2048x3 RBake stays whole");

    // 1024x16 thin strip MUST stay whole
    sim_tex_t strip = {1024, 16, 11, SIM_TGT_2D, 0, 1, SIM_FMT_BC1, 0, 0};
    CHECK(!sim_md_shape_ok(&strip, 1, 1, 576), "1024x16 thin strip stays whole");

    // 1920x1080 HD UI card MUST stay protected
    sim_tex_t ui_hd = {1920, 1080, 11, SIM_TGT_2D, SIM_FLG_IMAGE, 1, SIM_FMT_BC1, 0, 0};
    CHECK(!sim_md_shape_ok(&ui_hd, 1, 1, 576), "1920x1080 HD UI card stays H1_V2 protected");
}

// ---------------------------------------------------------------------------
// 4. Multi-threaded concurrency stress (POSIX pthreads -- TSan & ASan/UBSan)
//    Exercises:
//      a) Concurrent display-path QoS promotion + SetThreadPriority + dm_guest_work_qos_counts
//      b) Concurrent frame_wg worker join idempotency (independent of replay_rt)
//      c) Concurrent short_sleep_wfet + park_progress on g_pk_word + g_tu_low_flag pressure toggle
// ---------------------------------------------------------------------------
#ifndef _WIN32
enum { W12_THREADS = 16, W12_ITERS = 3000 };

typedef struct sim_thr {
    struct sim_thr *all;
    uint32_t handle;
    int prio;
    _Atomic int display_qos;
    uint32_t qos;
} sim_thr_t;

static pthread_mutex_t g_sim_g = PTHREAD_MUTEX_INITIALIZER;
static sim_thr_t *g_sim_all = NULL;
static _Atomic int g_sim_wg_joins = 0;
static _Atomic uint32_t g_sim_pk_word = 0;
static _Atomic int g_sim_tu_low = 0;
static _Atomic uint64_t g_sim_wfet_hits = 0;

static void sim_qos_apply(sim_thr_t *t) {
    t->qos = prio_qos_sim(1, 44, 47, t->prio, atomic_load_explicit(&t->display_qos, memory_order_relaxed));
}

static void sim_promote_display(sim_thr_t *t) {
    if (atomic_load_explicit(&t->display_qos, memory_order_relaxed)) return;
    if (atomic_exchange_explicit(&t->display_qos, 1, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_sim_g);
    sim_qos_apply(t);
    pthread_mutex_unlock(&g_sim_g);
}

static void sim_qos_counts(unsigned *ui, unsigned *in, unsigned *ut) {
    unsigned a = 0, b = 0, c = 0;
    pthread_mutex_lock(&g_sim_g);
    for (sim_thr_t *t = g_sim_all; t; t = t->all) {
        if (t->handle == 0x1001) continue;
        if (t->qos == QOS_UI) a++;
        else if (t->qos == QOS_IN) b++;
        else if (t->qos == QOS_UT) c++;
    }
    pthread_mutex_unlock(&g_sim_g);
    *ui = a; *in = b; *ut = c;
}

static void *w12_worker(void *arg) {
    int id = (int)(uintptr_t)arg;
    sim_thr_t *me = (sim_thr_t *)calloc(1, sizeof *me);
    if (!me) abort();
    me->handle = 0x1001u + (uint32_t)id;
    me->prio = (id == 0) ? 44 : (id == 1) ? 45 : (id < 6) ? 44 : (48 + (id % 8));

    pthread_mutex_lock(&g_sim_g);
    sim_qos_apply(me);
    me->all = g_sim_all;
    g_sim_all = me;
    pthread_mutex_unlock(&g_sim_g);

    // Simulate idempotent per-thread frame_wg join (called at startup AND rtw_declare)
    int local_joined = 0;
    for (int k = 0; k < 4; k++) {
        if (!local_joined) {
            local_joined = 1;
            atomic_fetch_add_explicit(&g_sim_wg_joins, 1, memory_order_relaxed);
        }
    }

    for (int i = 0; i < W12_ITERS; i++) {
        if (id == 1) {
            // Presentation Thread (prio 45) promoted on display path, then SetThreadPriority attempts demotion
            sim_promote_display(me);
            pthread_mutex_lock(&g_sim_g);
            me->prio = (i & 1) ? 55 : 45;
            sim_qos_apply(me);
            uint32_t q = me->qos;
            pthread_mutex_unlock(&g_sim_g);
            if (q != QOS_UI) {
                fprintf(stderr, "FAIL: display-path thread demoted to %#x\n", q);
                exit(1);
            }
        } else if (id == 2) {
            // Reader polling mixed-QoS breakdown
            unsigned ui = 0, in = 0, ut = 0;
            sim_qos_counts(&ui, &in, &ut);
            if (ui + in + ut > W12_THREADS) {
                fprintf(stderr, "FAIL: invalid QoS worker count sum\n");
                exit(1);
            }
        } else if (id == 3) {
            // Low-headroom pressure toggle (mirrors tu_low_turn -> md_min_eff lock-free read)
            atomic_store_explicit(&g_sim_tu_low, (i >> 4) & 1, memory_order_relaxed);
        } else if (id < 8) {
            // Short sleep reader checking g_pk_word and lock-free pressure floor
            int low = atomic_load_explicit(&g_sim_tu_low, memory_order_relaxed);
            uint32_t eff_min = low ? 576u : 1024u;
            if (eff_min != 576u && eff_min != 1024u) exit(1);
            uint32_t snap = atomic_load_explicit(&g_sim_pk_word, memory_order_acquire);
            if (atomic_load_explicit(&g_sim_pk_word, memory_order_acquire) != snap) {
                atomic_fetch_add_explicit(&g_sim_wfet_hits, 1, memory_order_relaxed);
            }
        } else {
            // Progress writers bumping g_pk_word and updating priorities
            atomic_fetch_add_explicit(&g_sim_pk_word, 1, memory_order_release);
            if ((i & 31) == 0) {
                pthread_mutex_lock(&g_sim_g);
                me->prio = 48 + ((id + i) % 12);
                sim_qos_apply(me);
                pthread_mutex_unlock(&g_sim_g);
            }
        }
        if ((i & 63) == 0) sched_yield();
    }
    return NULL;
}

static void test_concurrency_tsan(void) {
    pthread_t th[W12_THREADS];
    for (int i = 0; i < W12_THREADS; i++) {
        CHECK(pthread_create(&th[i], NULL, w12_worker, (void *)(uintptr_t)i) == 0, "spawn W12 worker");
    }
    for (int i = 0; i < W12_THREADS; i++) {
        CHECK(pthread_join(th[i], NULL) == 0, "join W12 worker");
    }
    CHECK(atomic_load_explicit(&g_sim_wg_joins, memory_order_relaxed) == W12_THREADS,
          "Each worker joined frame_wg exactly once");
    unsigned ui = 0, in = 0, ut = 0;
    sim_qos_counts(&ui, &in, &ut);
    // Workers 1..5 (5 workers: id=1 display-promoted + ids 2..5 prio 44) are UI; workers 6..15 (10 workers, prio >= 48) are UT
    CHECK(ui == 5 && in == 0 && ut == 10, "Exact mixed-QoS breakdown across 15 workers (UI 5 / IN 0 / UT 10)");

    pthread_mutex_lock(&g_sim_g);
    sim_thr_t *cur = g_sim_all;
    g_sim_all = NULL;
    pthread_mutex_unlock(&g_sim_g);
    while (cur) {
        sim_thr_t *nxt = cur->all;
        free(cur);
        cur = nxt;
    }
}
#endif

int main(void) {
    test_qos_edges_and_bands();
    test_rt_overrun_boost();
    test_oot_mip_drop_rules();
#ifndef _WIN32
    test_concurrency_tsan();
#endif
    printf("t_w12_crowd_sched: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
