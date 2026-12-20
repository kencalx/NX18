// Time-constraint (real-time) declarations for the NVN layer's own worker threads: the queue replay ('NVN queue replay', nvn_queue.inc nq_worker) and the encode thread ('dm-encode',
// nvn_rec.h rec_thread). The profile key replay_rt, DM_REPLAY_RT=1 / 0 overriding it (nvn_replay_rt); off by default, so every other game's threads keep their QoS alone.
// Each thread ticks itself once a frame (nvn_rtw_tick, hle_nvn.c): it measures its own CPU time per frame and declares period = the present thread's period (rt_period_ns at the
// acquire), constraint = period, preemptible, computation = max(1.25 x the 90th percentile, 1.1 x the peak) of its last 120 frames, between NVN_RTW_FLOOR and NVN_RTW_CAP of the
// period (nvn_rtw_size_ms); half the period until the first 120 frames are measured, and declared again when the size moves by more than 15%, as the present thread's (rt_comp_tick).
// A frame whose CPU time runs past the declaration raises it at once to 1.1 x that frame (within the cap); only the window lowers it.
// Both threads sleep between their nodes or blocks: XNU gives a real-time thread a new deadline and its whole computation at each wakeup, so a thread that blocks often (the replay
// waits for the encode thread about 20 times a frame in Ocarina of Time) starts each run with its full budget; sizing to the whole frame's CPU covers the case where the nodes run back to
// back without blocking. A run past the computation is what stalled Dark Souls Remastered's render thread for 30-60 ms (docs/reference/frame-rate.md, Time-constraint computation declared
// below the thread's peaks), hence the peak in the size
#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif
enum { NVN_RTW_WIN = 120 };
#define NVN_RTW_FLOOR 0.1   // of the period, and at least 1 ms
#define NVN_RTW_CAP 0.9     // of the period: matches the acquiring thread's 0.9 cap (hle_nvn.c) so heavy replay frames (13.3-15 ms under CLPC floor) do not overrun and spill to E-cores
#define NVN_RTW_START 0.20  // of the period for replay, until the first 16-frame bootstrap window settles
#define NVN_RTW_ENCODE_START 0.10 // of the period for dm-encode, until the first 16-frame bootstrap window settles
#define NVN_RTW_ENCODE_CAP 0.30   // cap dm-encode to 30% of period (5.0 ms at 60 Hz) under 2-P-core aggregate budget
#define NVN_RT_BUDGET_PCT_2P 145  // default aggregate RT computation budget (% of frame period) on <=2 P-cores
enum { NVN_RT_SLOT_MAIN = 0, NVN_RT_SLOT_REPLAY = 1, NVN_RT_SLOT_ENCODE = 2 };
typedef struct nvn_rtw {
    const char *name;           // the thread's name, for the log
    int started, failed, logged;
    uint64_t frame, cpu, wall;  // the frame, this thread's CPU time (ns), and wall time (ns) at the last tick
    double win[NVN_RTW_WIN]; int n, over_streak;   // CPU ms per frame, this window; consecutive overruns for immediate boost
    double comp_ms, period_ms;  // what is declared (0: nothing yet)
    double recent_ema_ms;       // lightweight 24-frame rolling EMA (ms) for prompt downward RT release
    uint8_t settled;            // 0: bootstrap window (16 frames); 1: post-bootstrap steady sizing
    uint64_t over, over_shown;  // frames whose CPU time ran past comp_ms (the thread itself, atomically), and that count at the last thread policy line (rtw_states, under g_rt_mu)
#ifdef __APPLE__
    mach_port_t port;           // this thread, a send right of our own: the thread policy line reads it (rt_policy_line)
#else
    uint32_t port;
#endif
} nvn_rtw;
typedef nvn_rtw nvn_rtw_t;
static inline double nvn_rtw_floor_ms(double period_ms) { return fmin(1.25, fmax(0.65, period_ms * 0.04)); }
int nvn_replay_rt(void);                                     // the profile's replay_rt, DM_REPLAY_RT overriding it; logs once when on
void nvn_rtw_tick(nvn_rtw *w, uint64_t frame);               // on the thread itself, at each new frame it works on (a frame that goes back is ignored)
double nvn_rtw_size_ms(const double *v, int n, double period_ms);   // the computation for n per-frame CPU times (ms), sorted or not; floor and cap applied

// Parse DM_RT_BUDGET_PCT: 0 = disabled, 50..400 = explicit % of frame period; unset/empty/invalid uses default (145 on <=2 P-cores, 0 on >2 P-cores).
static inline int nvn_rt_budget_pct_parse(const char *env, int pcores) {
    int dflt = pcores <= 2 ? NVN_RT_BUDGET_PCT_2P : 0;
    if (!env || !*env) return dflt;
    char *end = NULL;
    long v = strtol(env, &end, 10);
    if (end == env) return dflt;
    while (*end == ' ' || *end == '\t') end++;
    if (*end != '\0') return dflt;
    if (v == 0) return 0;
    if (v < 50 || v > 400) return dflt;
    return (int)v;
}

// Clamp an RT computation declaration (ms) for slot 0 (main), 1 (replay), or 2 (dm-encode) so total declared RT across all active slots fits budget_pct% of period_ms.
// Pass budget_pct < 0 to select the default for pcores (145% on <=2 P-cores, 0 = uncapped on >2 P-cores); budget_pct == 0 disables clamping.
static inline double nvn_rt_budget_clamp_ms(int slot, double period_ms, double want_ms, const double active_ms[3], int pcores, int budget_pct) {
    if (slot < 0 || slot > 2 || period_ms <= 0.0 || want_ms <= 0.0) return want_ms;
    if (budget_pct < 0) budget_pct = pcores <= 2 ? NVN_RT_BUDGET_PCT_2P : 0;
    if (budget_pct == 0) return want_ms;
    double floor_ms = period_ms * NVN_RTW_FLOOR;
    if (floor_ms < 1.0) floor_ms = 1.0;
    double enc_cap = period_ms * NVN_RTW_ENCODE_CAP;
    if (enc_cap < floor_ms) enc_cap = floor_ms;
    double act0 = active_ms && active_ms[0] > 0.0 ? active_ms[0] : 0.0;
    double act1 = active_ms && active_ms[1] > 0.0 ? active_ms[1] : 0.0;
    double act2 = active_ms && active_ms[2] > 0.0 ? active_ms[2] : 0.0;
    double c = want_ms;
    double budget_ms = period_ms * (double)budget_pct / 100.0;
    if (slot == NVN_RT_SLOT_ENCODE) {
        double other = act0 + act1;
        double eff_enc_cap = enc_cap;
        if (act0 > 0.0 && act1 > 0.0 && other + enc_cap < budget_ms) {
            double slack = (budget_ms - enc_cap) - other;
            double max_cap = period_ms * NVN_RTW_CAP;
            eff_enc_cap = enc_cap + 0.75 * slack;
            if (eff_enc_cap > max_cap) eff_enc_cap = max_cap;
        }
        if (c > eff_enc_cap) c = eff_enc_cap;
        if (other + c > budget_ms) {
            double lim = budget_ms - other;
            if (lim < floor_ms) lim = floor_ms;
            if (c > lim) c = lim;
        }
        return c;
    }
    double enc_res = act2 > 0.0 ? (act2 < enc_cap ? act2 : enc_cap) : 0.0;
    double other_mr = (slot == NVN_RT_SLOT_MAIN) ? act1 : act0;
    if (c + other_mr + enc_res > budget_ms) {
        double avail_mr = budget_ms - enc_res;
        if (avail_mr < floor_ms) avail_mr = floor_ms;
        double rem = avail_mr - other_mr;
        double share_frac = (slot == NVN_RT_SLOT_MAIN) ? 0.48 : 0.52;
        double share = avail_mr * share_frac;
        double lim = other_mr > 0.0 ? (rem > share ? rem : share) : avail_mr;
        if (lim < floor_ms) lim = floor_ms;
        if (c > lim) c = lim;
    }
    return c;
}

// Return 1 when dm-encode is active (decl_enc_ms > 0) and clamped meaningfully below its desired computation (capped at enc_cap).
// Lets main and replay re-clamp promptly against dm-encode's actual demand so an early clamp cannot starve dm-encode permanently.
static inline int nvn_rt_enc_starved(double period_ms, double decl_enc_ms, double want_enc_ms) {
    if (period_ms <= 0.0 || decl_enc_ms <= 0.0 || want_enc_ms <= 0.0) return 0;
    double enc_cap = period_ms * NVN_RTW_ENCODE_CAP;
    double need = want_enc_ms < enc_cap ? want_enc_ms : enc_cap;
    return need > decl_enc_ms + 0.20;
}
static inline uint64_t nvn_rtw_over_count(const nvn_rtw *w) { return w ? __atomic_load_n(&w->over, __ATOMIC_RELAXED) : 0; }

// ASCII case-insensitive substring check (locale-independent, pure C).
static inline int nvn_ascii_icontains(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return 0;
    for (const char *h = hay; *h; h++) {
        const char *a = h, *b = needle;
        while (*a && *b) {
            unsigned char ca = (unsigned char)*a, cb = (unsigned char)*b;
            if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca + ('a' - 'A'));
            if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb + ('a' - 'A'));
            if (ca != cb) break;
            a++; b++;
        }
        if (!*b) return 1;
    }
    return 0;
}

// Identify generic work-stealing job-pool worker threads (e.g. Star Fox's 'job worker', Wwise's 'Wwise Job Worker N')
// so they are not promoted to Mach Realtime (THREAD_TIME_CONSTRAINT_POLICY), sticky USER_INTERACTIVE Display QoS,
// AudioWorkInterval membership, or g_ys_acq spin exemption. Dedicated graphics/render/core-pinned workers
// (e.g. 'worker core 1', 'UnityGfxDeviceWorker', 'job_render_0', 'output stage', 'Presentation Thread', 'RHIThread')
// are explicitly excluded first and return 0.
static inline int nvn_is_generic_job_worker_name(const char *nm) {
    if (!nm || !*nm) return 0;
    if (nvn_ascii_icontains(nm, "gfx") ||
        nvn_ascii_icontains(nm, "render") ||
        nvn_ascii_icontains(nm, "draw") ||
        nvn_ascii_icontains(nm, "present") ||
        nvn_ascii_icontains(nm, "display") ||
        nvn_ascii_icontains(nm, "rhi") ||
        nvn_ascii_icontains(nm, "vblank") ||
        nvn_ascii_icontains(nm, "vsync") ||
        nvn_ascii_icontains(nm, "flip") ||
        nvn_ascii_icontains(nm, "output") ||
        nvn_ascii_icontains(nm, "worker core"))
        return 0;
    return nvn_ascii_icontains(nm, "job worker") ||
           nvn_ascii_icontains(nm, "job_worker") ||
           nvn_ascii_icontains(nm, "jobworker") ||
           nvn_ascii_icontains(nm, "task worker") ||
           nvn_ascii_icontains(nm, "task_worker") ||
           nvn_ascii_icontains(nm, "taskworker") ||
           nvn_ascii_icontains(nm, "thread pool") ||
           nvn_ascii_icontains(nm, "threadpool") ||
           nvn_ascii_icontains(nm, "worker pool") ||
           nvn_ascii_icontains(nm, "workerpool");
}
