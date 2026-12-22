// Unified CPU/GPU slowdown timeline and interleaved single-arm pause-recovery experiment (pure C, shared by Mac / iOS; tested by test_w68).
// Detects qualifying sustained FPS collapses at nominal/fair thermal state (thermal <= 1, target >= 40 fps, fps < 0.85 * target for 2 consecutive 1 s windows),
// logs a unified 1 Hz CPU + GPU + present-pacing timeline across the episode, applies strictly ONE intervention arm per episode rotating 0 -> 1 -> 2 -> 3
// (never chaining arms within an episode, and never injecting a 120-250 ms GPU present freeze), and scores sustained recovery over the final 3 s of a 5 s window.
#pragma once
#include <stdint.h>
#include <string.h>

enum {
    NVN_SD_ARM_NOOP          = 0,   // control: observe without intervening
    NVN_SD_ARM_CADENCE_RESET = 1,   // pacer / fctl / frame-step cadence reset without present freeze
    NVN_SD_ARM_WG_REARM      = 2,   // thread-local AudioWorkInterval leave + rejoin
    NVN_SD_ARM_RT_REAPPLY    = 3,   // owning-thread THREAD_TIME_CONSTRAINT_POLICY re-apply
    NVN_SD_ARM_COUNT         = 4
};

enum {
    NVN_SD_EV_NONE    = 0,
    NVN_SD_EV_START   = 1,   // qualifying slowdown episode entered; apply ev->arm once
    NVN_SD_EV_TICK    = 2,   // 1 Hz timeline sample during evaluation (steps 1..4)
    NVN_SD_EV_VERDICT = 3,   // 5 s evaluation finished; scored on final 3 s
    NVN_SD_EV_ABORT   = 4    // exogenous inhibit mid-episode (menu, movie, thermal >= 2, bg)
};

enum {
    NVN_SD_VERDICT_STUCK     = 0,
    NVN_SD_VERDICT_PARTIAL   = 1,
    NVN_SD_VERDICT_RECOVERED = 2
};

#define NVN_SD_ENTER_STREAK 2
#define NVN_SD_EVAL_TICKS   5
#define NVN_SD_SETTLE_TICKS 2
#define NVN_SD_COOLDOWN_S   12.0

typedef struct {
    double now_s;
    uint64_t frame;
    double fps;
    double target_fps;
    double pcpu_ms_pf;      // task_ptime ms per frame
    double pcpu_share_pct;  // P-core share of total CPU (0..100)
    double pclk_ghz;        // P-core clock from nvn_pd_read when available (0 otherwise)
    double gpu_ms_pf;       // GPU busy ms per frame
    double gpu_busy_pct;    // GPU busy share of wall second (0..100)
    double gpu_probe_ratio; // mtl_gpu_probe_last ratio vs session fastest (0 if unavailable)
    double scale;           // active render scale (0..1)
    double max_gap_ms;      // longest present gap in this 1 s window
    uint32_t late_presents; // presents in this 1 s window with gap > 1.35 * period
    int thermal;            // NSProcessInfo thermal state (0..3, -1 on Mac)
    int link_hz;            // active display link cadence Hz
    int pace_itv;           // active fctl/fstep/window interval
    int inhibited;          // 1 if thermal > 1, LPM, movie, UI overlay, hold30, loading, bg, or GPU kick active
} nvn_slowdown_in;

typedef struct {
    int kind;               // NVN_SD_EV_*
    uint32_t episode_id;
    int arm;                // NVN_SD_ARM_*
    int eval_step;          // 0 on START, 1..5 during eval
    int verdict;            // NVN_SD_VERDICT_* (on VERDICT)
    double entry_fps;
    double post_fps;        // sustained mean FPS over final 3 s
    double post_pcpu_ms;
    double post_gpu_ms;
    double post_probe;
    double post_max_gap_ms;
    uint32_t post_late;     // total late presents across final 3 s
} nvn_slowdown_ev;

typedef struct {
    uint32_t episode_id;
    int next_arm;           // rotates 0 -> 1 -> 2 -> 3 strictly once per episode
    int active_arm;
    int below_streak;
    int eval_left;          // > 0 while evaluating an episode (5..1)
    int eval_step;          // 1..5
    double cooldown_until;
    double entry_fps;
    double entry_target;
    double sum_fps_last3;
    double sum_pcpu_last3;
    double sum_gpu_last3;
    double max_gap_last3;
    double last_probe;
    uint32_t sum_late_last3;
    int last3_n;
    uint32_t arm_trials[NVN_SD_ARM_COUNT];
    uint32_t arm_recovered[NVN_SD_ARM_COUNT];
    uint32_t arm_partial[NVN_SD_ARM_COUNT];
    uint32_t aborts;
} nvn_slowdown;

static inline const char *nvn_slowdown_arm_name(int arm) {
    switch (arm) {
    case NVN_SD_ARM_NOOP:          return "noop_control";
    case NVN_SD_ARM_CADENCE_RESET: return "cadence_reset";
    case NVN_SD_ARM_WG_REARM:      return "frame_wg_rearm";
    case NVN_SD_ARM_RT_REAPPLY:    return "rt_policy_reapply";
    default:                       return "unknown";
    }
}

static inline const char *nvn_slowdown_verdict_name(int v) {
    switch (v) {
    case NVN_SD_VERDICT_RECOVERED: return "RECOVERED";
    case NVN_SD_VERDICT_PARTIAL:   return "PARTIAL";
    default:                       return "STUCK";
    }
}

static inline void nvn_slowdown_init(nvn_slowdown *s) {
    memset(s, 0, sizeof *s);
}

static inline int nvn_slowdown_active(const nvn_slowdown *s) {
    return s && s->eval_left > 0;
}

static inline int nvn_slowdown_step(nvn_slowdown *s, const nvn_slowdown_in *in, nvn_slowdown_ev *ev) {
    memset(ev, 0, sizeof *ev);
    if (!s || !in) return NVN_SD_EV_NONE;

    if (s->eval_left > 0) {
        if (in->inhibited || in->thermal > 1 || in->target_fps < 40.0 ||
            (s->entry_target >= 55.0 && in->target_fps < s->entry_target - 5.0)) {
            ev->kind = NVN_SD_EV_ABORT;
            ev->episode_id = s->episode_id;
            ev->arm = s->active_arm;
            ev->eval_step = s->eval_step;
            ev->entry_fps = s->entry_fps;
            s->eval_left = 0;
            s->eval_step = 0;
            s->below_streak = 0;
            s->cooldown_until = in->now_s + NVN_SD_COOLDOWN_S;
            s->aborts++;
            return ev->kind;
        }
        s->eval_step++;
        s->eval_left--;
        if (s->eval_step > NVN_SD_SETTLE_TICKS) {
            s->sum_fps_last3 += in->fps;
            s->sum_pcpu_last3 += in->pcpu_ms_pf;
            s->sum_gpu_last3 += in->gpu_ms_pf;
            s->sum_late_last3 += in->late_presents;
            if (in->max_gap_ms > s->max_gap_last3) s->max_gap_last3 = in->max_gap_ms;
            s->last3_n++;
        }
        if (in->gpu_probe_ratio > 0.0) s->last_probe = in->gpu_probe_ratio;
        if (s->eval_left > 0) {
            ev->kind = NVN_SD_EV_TICK;
            ev->episode_id = s->episode_id;
            ev->arm = s->active_arm;
            ev->eval_step = s->eval_step;
            ev->entry_fps = s->entry_fps;
            return ev->kind;
        }
        double denom = s->last3_n > 0 ? (double)s->last3_n : 1.0;
        double post_fps = s->sum_fps_last3 / denom;
        double ref_tgt = s->entry_target >= 40.0 ? s->entry_target : in->target_fps;
        int verdict = NVN_SD_VERDICT_STUCK;
        if (post_fps >= 0.92 * ref_tgt && s->sum_late_last3 <= 6u) {
            verdict = NVN_SD_VERDICT_RECOVERED;
            s->arm_recovered[s->active_arm]++;
        } else if (post_fps >= s->entry_fps + 0.15 * ref_tgt) {
            verdict = NVN_SD_VERDICT_PARTIAL;
            s->arm_partial[s->active_arm]++;
        }
        s->arm_trials[s->active_arm]++;
        ev->kind = NVN_SD_EV_VERDICT;
        ev->episode_id = s->episode_id;
        ev->arm = s->active_arm;
        ev->eval_step = s->eval_step;
        ev->verdict = verdict;
        ev->entry_fps = s->entry_fps;
        ev->post_fps = post_fps;
        ev->post_pcpu_ms = s->sum_pcpu_last3 / denom;
        ev->post_gpu_ms = s->sum_gpu_last3 / denom;
        ev->post_probe = s->last_probe;
        ev->post_max_gap_ms = s->max_gap_last3;
        ev->post_late = s->sum_late_last3;
        s->eval_step = 0;
        s->below_streak = 0;
        s->cooldown_until = in->now_s + NVN_SD_COOLDOWN_S;
        return ev->kind;
    }

    int qualifying = (!in->inhibited && in->thermal <= 1 && in->target_fps >= 40.0 &&
                      in->fps >= 5.0 && in->fps < 0.85 * in->target_fps);
    if (!qualifying) {
        s->below_streak = 0;
        return NVN_SD_EV_NONE;
    }
    if (in->now_s < s->cooldown_until) {
        s->below_streak = 0;
        return NVN_SD_EV_NONE;
    }
    if (++s->below_streak < NVN_SD_ENTER_STREAK) return NVN_SD_EV_NONE;

    s->below_streak = 0;
    s->episode_id++;
    s->active_arm = s->next_arm & (NVN_SD_ARM_COUNT - 1);
    s->next_arm = (s->active_arm + 1) & (NVN_SD_ARM_COUNT - 1);
    s->eval_left = NVN_SD_EVAL_TICKS;
    s->eval_step = 0;
    s->entry_fps = in->fps;
    s->entry_target = in->target_fps;
    s->sum_fps_last3 = 0.0;
    s->sum_pcpu_last3 = 0.0;
    s->sum_gpu_last3 = 0.0;
    s->max_gap_last3 = 0.0;
    s->last_probe = in->gpu_probe_ratio;
    s->sum_late_last3 = 0u;
    s->last3_n = 0;

    ev->kind = NVN_SD_EV_START;
    ev->episode_id = s->episode_id;
    ev->arm = s->active_arm;
    ev->eval_step = 0;
    ev->entry_fps = in->fps;
    return ev->kind;
}
