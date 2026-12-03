// Frame step controller unit tests (nvn_fstep.h): frames are simulated in vsyncs. A frame whose work w fits its hold k stays on screen k vsyncs; a longer one takes w
// (the next frame starts at once, as the display-link wait does when behind). Game time is the sum of the steps, real time the sum of the frame times.
// The iPhone's rule (nvn_fstep.h FSTEP_FIT_WIDE 0: a fit of 0.85) runs the whole suite here; t_fstep_wide.c builds this file with the Mac's (0.95, a held trial judged by
// its run, the GPU slowed only when it does not fit kmin: upstream NXNative 293b1d4db) and runs wide_cases alone
#ifndef FSTEP_FIT_WIDE
#define FSTEP_FIT_WIDE 0
#endif
#include "../nvn/nvn_fstep.h"
#include <stdio.h>
#include <string.h>

static int fail, checks;
static void check(int ok, const char *what) { checks++; fail += !ok; printf("%-78s %s\n", what, ok ? "✓" : "✗"); }

typedef struct { nvn_fstep s; double real, game; int next, slow; } sim;
// g_scr: each frame carries the screen's verdict at once (late on screen = shown past its hold), as the host's present snapshots give it (hle_nvn.c fstep_tick, the profile's
// present_snap: Ocarina of Time and Breath of the Wild). The screen's verdict keeps the step-up rule of three late frames in a row (upstream 1e3fd031 keeps it there), so the
// Ocarina of Time replays below, taken from logs with snapshots on, run with it
static int g_scr;
// n frames of work w (vsyncs) each; GPU-or-CPU cost = w; slow: the CPU is reported slowed for reasons other than heat (probes)
static void run(sim *m, int n, double w, int kmin, int kmax, int fixed) {
    for (int i = 0; i < n; i++) {
        int k = m->s.k ? m->s.k : kmin, step = m->next ? m->next : kmin;
        double shown = w > k ? w : k;
        m->real += shown; m->game += step;
        if (g_scr && m->s.k) m->s.screen = shown > m->s.k + FSTEP_LATE ? 2 : 1;
        m->next = nvn_fstep_next(&m->s, shown, w, kmin, kmax, fixed, m->slow);
    }
}
// A hitch that steps hold 1 up (upstream 1e3fd031, edc07d34b): seven frames of 1.6 vsyncs (pipeline compiles), 4.2 vsyncs behind in the last 30 frames and 3.6 without the
// longest, more than FSTEP_LATE a frame on average. Three such frames among frames on time are paid back by the step and keep hold 1 (below)
static void hitch(sim *m) { run(m, 7, 1.6, 1, 3, 0); }

// Gaps between probes from the i-th on (vsyncs): each the hold-off of two failed probes over budget (FSTEP_PHOLD_MAX), give or take the probe's own frames
static int gaps_from(const double *gaps, int i, int n) { for (; i < n; i++) if (gaps[i] < FSTEP_PHOLD_MAX || gaps[i] > FSTEP_PHOLD_MAX + 120) return 0; return 1; }

// The same with the host's present snapshots (hle_nvn.c fstep_tick): lateness is what the screen showed 8 presents back (screen = 2 late, 1 on time), so the verdicts of the
// frames before a step up arrive after it. gpu: the GPU's own clock-follows-the-hold reference (nvn_fstep_gpu_slowed) feeds slow; shown_ms > 0 overrides what a frame shows
typedef struct { sim m; nvn_fgpu g; unsigned char lateq[8]; long n; } ssim;
static void srun(ssim *x, int n, double w, double shown_v) {
    for (int i = 0; i < n; i++) {
        sim *m = &x->m; int k = m->s.k ? m->s.k : 1, step = m->next ? m->next : 1;
        double shown = shown_v > 0 ? shown_v : w > k ? w : k;
        m->real += shown; m->game += step;
        if (x->n >= 8) m->s.screen = x->lateq[x->n % 8] ? 2 : 1;
        x->lateq[x->n % 8] = shown > k + FSTEP_LATE; x->n++;
        m->slow = nvn_fstep_gpu_slowed(&x->g, w, &m->s, 1);
        m->next = nvn_fstep_next(&m->s, shown, w, 1, 3, 0, m->slow);
    }
}
// Breath of the Wild on an iPhone 18 Pro Max (2026-11): GPU 0.86 vsyncs at hold 1 for 20 s, then an area whose GPU work takes 1.4 vsyncs (23 ms) at every hold: hold 1 cannot
// be held, and the GPU at hold 2 is 1.6 times its hold-1 reference. Returns the probes in the next 60 s of real time
static uint64_t heavy_stretch(ssim *x, int screen) {
    for (int i = 0; i < 1200; i++) { if (screen) srun(x, 1, 0.86, 0); else { x->m.slow = nvn_fstep_gpu_slowed(&x->g, 0.86, &x->m.s, 1); run(&x->m, 1, 0.86, 1, 3, 0); } }
    uint64_t p0 = x->m.s.probes; double t0 = x->m.real;
    while (x->m.real - t0 < 3600) { if (screen) srun(x, 1, 1.4, 0); else { x->m.slow = nvn_fstep_gpu_slowed(&x->g, 1.4, &x->m.s, 1); run(&x->m, 1, 1.4, 1, 3, 0); } }
    return x->m.s.probes - p0;
}
// One frame whose GPU time gpu feeds the GPU reference (nvn_fstep_gpu_slowed's advice is the frame step's slow) and whose cost is w, at a cap of kmin and kmax
static void gpu_frame_at(sim *m, nvn_fgpu *g, double gpu, double w, int kmin, int kmax) { m->slow = nvn_fstep_gpu_slowed(g, gpu, &m->s, kmin); m->s.gpu = gpu; run(m, 1, w, kmin, kmax, 0); }
static void step1(ssim *x, int screen, double w) { if (screen) srun(x, 1, w, 0); else { x->m.slow = nvn_fstep_gpu_slowed(&x->g, w, &x->m.s, 1); run(&x->m, 1, w, 1, 3, 0); } }
// Real time (vsyncs) from the cost falling to w until the hold is 1, then 600 frames more; *held: the hold stayed 1 through them
static double recover(ssim *x, int screen, double w, int *held) {
    double t0 = x->m.real, t = -1;
    for (int i = 0; i < 2000 && t < 0; i++) { step1(x, screen, w); if (x->m.s.k == 1) t = x->m.real - t0; }
    *held = t >= 0; uint64_t ups = x->m.s.ups;
    for (int i = 0; i < 600; i++) step1(x, screen, w);
    *held = *held && x->m.s.k == 1 && x->m.s.ups == ups;
    return t;
}

// Ocarina of Time on an iPhone 18 Pro Max (X1.0, run B, 90-120 s, log.txt:607-708): hold 1 at a cost of 0.88 (GPU 0.75) for 20 s, then a short burst on the CPU side ends each
// run at hold 1: 3 frames of 1.2 vsyncs whose GPU was 0.98, 0.81, 1.05, 1.13 and 0.92 at the five step ups, the first at once, the next ones 114, 108, 78 and 138 frames after each
// probe began (the runs at hold 1 the log shows). At hold 2 the scene costs about 0.80, a frame of 0.90 every 20 so that no fit trial starts: the probes, as in the log, are what
// brought hold 1 back. stretch: the frames of each stay at hold 2; returns the frames at hold 2 in the first 1,800 of the bursty stretch
static int oot_b(int backoff, int *stretch, int *nst) {
    static const double gb[5] = {0.98, 0.81, 1.05, 1.13, 0.92}; static const int run1[4] = {114, 108, 78, 138};
    sim m = {0}; m.s.backoff = backoff;
    for (int i = 0; i < 1200; i++) { m.s.gpu = 0.75; run(&m, 1, 0.88, 1, 3, 0); }
    int nb = 0, at1 = 1000, burst = 0, cur = 0, f2 = 0; *nst = 0;
    for (int i = 0; i < 1800; i++) {
        int k = m.s.k;
        if (k == 1 && !burst && at1 >= (nb ? run1[(nb - 1) % 4] - 3 : 0)) burst = 3;
        double w = burst ? 1.2 : k == 1 ? 0.88 : i % 20 == 19 ? 0.90 : 0.80;
        m.s.gpu = burst ? gb[nb % 5] : 0.75;
        if (burst && !--burst) nb++;
        run(&m, 1, w, 1, 3, 0);
        if (k > 1) { cur++; f2++; } else if (cur) { if (*nst < 16) stretch[(*nst)++] = cur; cur = 0; }
        if (m.s.k == 1 && k > 1) at1 = 0; else if (m.s.k == 1) at1++;
    }
    return f2;
}
// The same stretch with the bursts on a clock of their own (the CPU side's, which the hold does not move): one every 114, 108, 78 and 138 vsyncs of real time (1.3-2.3 s), 3 frames
// of 1.2 vsyncs with the GPU times above, late at hold 1 and within hold 2. Returns the frames at hold 2 in T vsyncs; *ups the step ups, *late1 the late frames at hold 1
static int oot_bt(int backoff, double T, uint64_t *ups, int *late1) {
    static const double gb[5] = {0.98, 0.81, 1.05, 1.13, 0.92}; static const int gap[4] = {114, 108, 78, 138};
    sim m = {0}; m.s.backoff = backoff;
    for (int i = 0; i < 1200; i++) { m.s.gpu = 0.75; run(&m, 1, 0.88, 1, 3, 0); }
    uint64_t u0 = m.s.ups; double t0 = m.real, next = t0; int nb = 0, burst = 0, f2 = 0; *late1 = 0;
    while (m.real - t0 < T) {
        int k = m.s.k;
        if (!burst && m.real >= next) { burst = 3; next += gap[nb % 4]; }
        double w = burst ? 1.2 : k == 1 ? 0.88 : 0.80;
        m.s.gpu = burst ? gb[nb % 5] : 0.75;
        if (burst && !--burst) nb++;
        run(&m, 1, w, 1, 3, 0);
        if (k > 1) f2++; else *late1 += w > 1 + FSTEP_LATE;
    }
    *ups = m.s.ups - u0; return f2;
}
// Ocarina of Time's heavy areas (run A, log.prev.txt:898-1206): GPU-bound at hold 1 (cost and GPU 1.3), at hold 2 the GPU 1.6 times that (the clock follows the hold), with a short
// burst on the CPU side (GPU 0.95) every 2 s at hold 1; ss: the screen's verdicts. Returns the probes in 60 s of real time; *ups the step ups
static uint64_t oot_a(int backoff, double w1, uint64_t *ups) {
    ssim x = {0}; x.m.s.backoff = backoff; double tb = 0;
    for (int i = 0; i < 1200; i++) { x.m.s.gpu = 0.86; step1(&x, 0, 0.86); }
    uint64_t p0 = x.m.s.probes, u0 = x.m.s.ups; double t0 = x.m.real;
    while (x.m.real - t0 < 3600) {
        int k = x.m.s.k, b = k == 1 && x.m.real - tb > 120; if (b) tb = x.m.real;
        double w = k == 1 ? (b ? 1.35 : w1) : 1.6 * w1; x.m.s.gpu = b ? 0.95 : w;
        x.m.slow = nvn_fstep_gpu_slowed(&x.g, x.m.s.gpu, &x.m.s, 1); run(&x.m, 1, w, 1, 3, 0);
    }
    *ups = x.m.s.ups - u0; return x.m.s.probes - p0;
}
// Run A's held probe ended by a burst (log.prev.txt:906-971): hold 1 at 0.86 for 20 s, a GPU-bound stretch (1.3 at hold 1) that steps up, then a lighter one (0.95, GPU 0.92)
// where a probe back to hold 1 holds; reps times: 150 frames at hold 1 (the log: 151), a burst on the CPU side (3 frames of 1.35, GPU 0.92: the log's 1.35 / 0.92 and 1.43 /
// 0.99 at :944 and :1267), then the GPU-bound scene again for `heavy` vsyncs of real time, then the lighter one until a probe holds and 150 frames more. The GPU at hold 2 is 1.6
// times its time at hold 1. Returns the step ups from the first burst on; *late1 the late frames at hold 1, *bursts the bursts
static uint64_t oot_a_held(int backoff, int reps, double heavy, uint64_t *late1, uint64_t *bursts) {
    ssim x = {0}; x.m.s.backoff = backoff;
    for (int i = 0; i < 1200; i++) { x.m.s.gpu = 0.75; step1(&x, 0, 0.86); }
    #define OOT_A1(wh1) do { int k_ = x.m.s.k; double w_ = k_ == 1 ? (wh1) : 1.6 * (wh1); x.m.s.gpu = w_; \
                             x.m.slow = nvn_fstep_gpu_slowed(&x.g, x.m.s.gpu, &x.m.s, 1); run(&x.m, 1, w_, 1, 3, 0); } while (0)
    for (double t0 = x.m.real; x.m.real - t0 < 300;) OOT_A1(1.3);
    for (int i = 0, at1 = 0; i < 5000 && at1 < 150; i++) { OOT_A1(0.95); at1 = x.m.s.k == 1 && x.m.s.probe == 2 ? at1 + 1 : 0; }
    uint64_t u0 = x.m.s.ups; *late1 = 0;
    for (int r = 0; r < reps; r++) {
        for (int i = 0; i < 3; i++) { int k = x.m.s.k; double w = k == 1 ? 1.35 : 1.6 * 0.95; x.m.s.gpu = k == 1 ? 0.92 : w; uint64_t l = x.m.s.late;
                                      x.m.slow = nvn_fstep_gpu_slowed(&x.g, x.m.s.gpu, &x.m.s, 1); run(&x.m, 1, w, 1, 3, 0); *late1 += k == 1 && x.m.s.late > l; }
        for (double t0 = x.m.real; x.m.real - t0 < heavy;) { int k = x.m.s.k; uint64_t l = x.m.s.late; OOT_A1(1.3); *late1 += k == 1 && x.m.s.late > l; }
        for (int i = 0, at1 = 0; i < 5000 && at1 < 150; i++) { int k = x.m.s.k; uint64_t l = x.m.s.late; OOT_A1(0.95); *late1 += k == 1 && x.m.s.late > l; at1 = x.m.s.k == 1 && (x.m.s.probe == 2 || x.m.s.probe == 0) ? at1 + 1 : 0; }
    }
    #undef OOT_A1
    *bursts = x.m.s.bursts; return x.m.s.ups - u0;
}
// The edge of run A's heavy areas (log.prev.txt:906-970): hold 1 near its budget (cost and GPU 0.95) with a short burst on the CPU side (GPU 0.92) 150 frames into each run at
// hold 1, and the GPU at hold 2 1.6 times its hold-1 time. Returns the share of real time at hold 2 in 60 s; *ups the step ups
static double oot_edge(int backoff, uint64_t *ups) {
    ssim x = {0}; x.m.s.backoff = backoff; int at1 = 0, left = 0; double t2 = 0;
    for (int i = 0; i < 1200; i++) { x.m.s.gpu = 0.86; step1(&x, 0, 0.86); }
    uint64_t u0 = x.m.s.ups; double t0 = x.m.real;
    while (x.m.real - t0 < 3600) {
        int k = x.m.s.k; if (k == 1 && ++at1 >= 150 && !left) { left = 3; at1 = 0; }
        int b = left && k == 1; if (left) left--;
        double w = k == 1 ? (b ? 1.35 : 0.95) : 1.52, r0 = x.m.real; x.m.s.gpu = b ? 0.92 : w;
        x.m.slow = nvn_fstep_gpu_slowed(&x.g, x.m.s.gpu, &x.m.s, 1); run(&x.m, 1, w, 1, 3, 0);
        if (k > 1) t2 += x.m.real - r0;
    }
    *ups = x.m.s.ups - u0; return t2 / (x.m.real - t0);
}
// Ocarina of Time's trip out of the app in run B (log.txt:742-768): hold 1 at 0.85 for 20 s, a frame of 41.3 ms at the focus loss, the frame across the stay (40,454.8 ms: about
// 39.3 s suspended, the rest the focus changes around it), one of 93.2 ms (page-ins), then GPU frames of 26 ms (1.57 vsyncs) for `slow`
// frames and 0.85 after. mode 0: today; 1: the caller marks the frame across the stay (fps_resume). *paid: the vsyncs paid back from the focus loss on, *dropped: dropped then;
// returns the step ups in the 10 s from the focus loss
static uint64_t oot_trip(int mode, int slow, uint64_t *paid, double *dropped) {
    sim m = {0}; run(&m, 1200, 0.85, 1, 3, 0);
    uint64_t u0 = m.s.ups, p0 = m.s.paid; double d0 = m.s.dropped;
    run(&m, 1, 41.3 / (1000.0 / 60), 1, 3, 0);
    double stay = 40454.8 / (1000.0 / 60); m.real += stay; m.game += m.next; m.s.away = mode == 1; m.next = nvn_fstep_next(&m.s, stay, stay, 1, 3, 0, 0);
    run(&m, 1, 93.2 / (1000.0 / 60), 1, 3, 0);
    run(&m, slow, 1.57, 1, 3, 0); run(&m, 600 - slow, 0.85, 1, 3, 0);
    *paid = m.s.paid - p0; *dropped = m.s.dropped - d0;
    return m.s.ups - u0;
}
// A fit trial the mean started (nvn_fstep.tbym) is one X1.0's iPhone rule would not have started on the same frame: a frame among the last FSTEP_RUN of its fit run fitted
// only through ccur. With the screen's verdicts (g_scr): hold 1 at 0.40 for 10 s (no cost that held hold 1 near the scene's, so no same-cost probe), a step up to hold 2,
// then fit trials failed by three frames of 1.3 until the wait is `wait` vsyncs; a stay at hold 2 of 0.70 with one frame of 0.90 (over the fit of 0.85, within it through
// the mean) as its frame `at` (1 = the first at hold 2), until the next trial starts; that trial's 30 frames at hold 1 and 60 more, then three late frames of 1.3.
// Returns the trial's tbym; *stay: the frames of the stay, *failed: the step up counted as a failed trial, *hold: the wait after it
static void mean_wait(sim *m, double wait) {
    run(m, 600, 0.4, 1, 3, 0); run(m, 3, 1.3, 1, 3, 0);
    while (m->s.hold < wait) { while (!m->s.trial) run(m, 1, 0.7, 1, 3, 0); run(m, 3, 1.3, 1, 3, 0); }
}
static int mean_frame(double wait, int at, int *stay, int *failed, double *hold) {
    sim m = {0}; mean_wait(&m, wait);
    int n = 0; while (!m.s.trial) { n++; run(&m, 1, n == at ? 0.9 : 0.7, 1, 3, 0); }
    int tbym = m.s.tbym; uint64_t f = m.s.failed; *stay = n;
    run(&m, FSTEP_RUN + 60, 0.7, 1, 3, 0); run(&m, 3, 1.3, 1, 3, 0);
    *failed = m.s.failed > f; *hold = m.s.hold;
    return tbym;
}
// The same scene for 5 minutes once the wait is 8 s: each stay at hold 1 ends in a burst of three frames of 1.2 200 frames in, each stay at hold 2 has its frame of 0.90 as
// its 5th. Returns the share of the vsyncs at hold 2
static double mean_periodic(void) {
    sim m = {0}; mean_wait(&m, FSTEP_HOLD_MAX);
    double t0 = m.real, at2 = 0; int prev = m.s.k, n = 0;
    while (m.real - t0 < 18000) {
        int k = m.s.k; if (k != prev) { prev = k; n = 0; } n++;
        double r0 = m.real; run(&m, 1, k == 1 ? (n > 200 && n <= 203 ? 1.2 : 0.7) : n == 5 ? 0.9 : 0.7, 1, 3, 0);
        if (k == 2) at2 += m.real - r0;
    }
    return at2 / (m.real - t0);
}

// Ticks of 1/120 s at 60 and 30 fps (nvn_fstep.t120: Ocarina of Time's FRAME_STEP_120 stub counts in them for the whole run, 40 fps or not): the same frames, every input twice
// as large, must give the same decisions frame for frame, each count twice as large (doubling a double is exact, so the comparisons are exact too). Two controllers in lockstep
// over random streams that pass through every rule: hitches and bursts, stalls, loads, a stay in the background, a fast movie's pin, screen verdicts, a slowed CPU, the GPU's
// own slowed reference, caps 60 ↔ 30, a step the game fixes itself, fps_hold_backoff, a game's largest step
typedef struct { nvn_fstep v, t; nvn_fgpu gv, gt; } lockp;
static int lock_bad; static uint64_t lock_ups, lock_probes, lock_failed, lock_bursts, lock_paid, lock_downs;
#define LS2(f) if (p->t.f != 2 * p->v.f) { if (lock_bad++ < 5) printf("    frame %ld: %s %g in ticks, %g in vsyncs\n", n, #f, (double)p->t.f, (double)p->v.f); }
#define LG2(f) if (p->gt.f != 2 * p->gv.f) { if (lock_bad++ < 5) printf("    frame %ld: GPU %s %g in ticks, %g in vsyncs\n", n, #f, (double)p->gt.f, (double)p->gv.f); }
#define LG1(f) if (p->gt.f != p->gv.f) { if (lock_bad++ < 5) printf("    frame %ld: GPU %s %g in ticks, %g in vsyncs\n", n, #f, (double)p->gt.f, (double)p->gv.f); }
#define LS1(f) if (p->t.f != p->v.f) { if (lock_bad++ < 5) printf("    frame %ld: %s %g in ticks, %g in vsyncs\n", n, #f, (double)p->t.f, (double)p->v.f); }
static void lock_cmp(const lockp *p, long n) {
    LS2(k) LS2(step) LS2(debt) LS2(hold) LS2(since) LS2(tsince) LS2(run) LS2(crun) LS2(cref) LS2(ccur) LS2(ck) LS2(ckmin) LS2(pk) LS2(pfrom) LS2(psum) LS2(phold)
    LS2(lgpu) LS2(over_sum) LS2(dropped) LS2(pa) LS2(pb) LS2(last_cost[0]) LS2(last_cost[1]) LS2(last_cost[2])
    for (int i = 1; i <= 2; i++) if (p->t.cref_at[2 * i] != 2 * p->v.cref_at[i]) { if (lock_bad++ < 5) printf("    frame %ld: cref_at[%d]\n", n, i); }
    if (p->v.kmin == FSTEP_MAX + 1 || p->v.kmin == FSTEP_OWN) { LS1(kmin) } else { LS2(kmin) }
    LS1(late_run) LS1(fit_run) LS1(trial) LS1(probe) LS1(grace) LS1(plate) LS1(ptotal) LS1(tpend) LS1(fbym) LS1(tbym) LS1(cn) LS1(pn) LS1(pover) LS1(upf) LS1(pinned) LS1(rgrace)
    LS1(inburst) LS1(bwait) LS1(over_i) LS1(late) LS1(paid) LS1(ups) LS1(downs) LS1(failed) LS1(probes) LS1(bursts)
    LG2(ref) LG2(cur) LG2(avg) LG2(pre) LG2(post) LG1(n) LG1(pn) LG1(fail) LG1(was) for (int i = 1; i <= 2; i++) if (p->gt.ref_at[2 * i] != 2 * p->gv.ref_at[i]) { if (lock_bad++ < 5) printf("    frame %ld: GPU ref_at[%d]\n", n, i); }
    if (p->gt.k != 2 * p->gv.k) { if (lock_bad++ < 5) printf("    frame %ld: GPU hold %d in ticks, %d in vsyncs\n", n, p->gt.k, p->gv.k); }
    if (p->gt.pre_k != 2 * p->gv.pre_k) { if (lock_bad++ < 5) printf("    frame %ld: GPU pre_k %d in ticks, %d in vsyncs\n", n, p->gt.pre_k, p->gv.pre_k); }
    for (int a = 1; a <= 2; a++) for (int b = 1; b <= 3; b++)
        if (p->gt.ratio_at[2 * a][2 * b] != p->gv.ratio_at[a][b] || p->gt.ratio_n[2 * a][2 * b] != p->gv.ratio_n[a][b]) { if (lock_bad++ < 5) printf("    frame %ld: GPU ratio [%d][%d]\n", n, a, b); }
}
#undef LS1
#undef LS2
#undef LG1
#undef LG2
static uint32_t lock_r;
static double lock_u(void) { lock_r = lock_r * 1664525u + 1013904223u; return ((lock_r >> 8) & 0xffff) / 65536.0; }
// One stream of n frames with the seed's mix; returns the frames compared
static long lockstep_run(uint32_t seed, long n, int backoff, int smax, int noretry, int ramp) {
    lockp p; memset(&p, 0, sizeof p); lock_r = seed;
    p.v.per_vsync = 1; p.t.per_vsync = 2; p.t.t120 = 1; p.v.backoff = p.t.backoff = backoff; p.v.smax = p.t.smax = smax; p.gv.noretry = p.gt.noretry = noretry; p.v.ramp = p.t.ramp = ramp;
    double base = 0.6; int kmin = 1, kmax = 3, fixed = 0, pin = 0, screen = 0, hold_on = 1; long left = 0; int mode = 0;
    unsigned char lateq[8] = {0}; long nq = 0;
    for (long i = 0; i < n; i++) {
        if (left-- <= 0) {   // a new stretch: its scene cost and what goes on in it
            mode = (int)(lock_u() * 10); left = 30 + (long)(lock_u() * 900);
            base = 0.3 + lock_u() * 1.6;
            if (lock_u() < 0.15) kmin = kmin == 1 ? 2 : 1;   // the cap: 60 ↔ 30 (a movie of 30, heat, Low Power Mode)
            if (lock_u() < 0.1) hold_on = !hold_on;
            kmax = !hold_on ? kmin : kmin >= 2 ? 2 : 3;
            fixed = lock_u() < 0.05 ? 2 + (lock_u() < 0.5) : 0;   // BotW's VFR override
            if (lock_u() < 0.1) pin = !pin;
            screen = lock_u() < 0.4;
        }
        double w = base * (0.9 + 0.2 * lock_u());
        if (mode == 1 && lock_u() < 0.05) w = 1.15 + 0.1 * lock_u();     // short bursts on the CPU side
        if (mode == 2 && lock_u() < 0.01) w = 3 + lock_u() * 30;         // stalls and loads
        double gpu = mode == 3 ? 0 : w * (mode == 4 ? 0.95 : 0.4 + 0.6 * lock_u());
        if (mode == 5 && lock_u() < 0.3) gpu = 0.05;                     // an idle GPU
        int k = p.v.k ? p.v.k : kmin;
        double shown = w > k ? w : k + (lock_u() < 0.1 ? 0.12 * lock_u() : 0);
        int away = mode == 6 && lock_u() < 0.003, slow = mode == 7 && lock_u() < 0.5;
        if (away) shown += 100 + lock_u() * 2000;
        double slack = mode == 8 ? 60.0 / 144 : 0;
        p.v.shown_slack = slack; p.t.shown_slack = 2 * slack;
        p.v.pin = p.t.pin = pin; p.v.away = p.t.away = away; p.v.gpu = gpu; p.t.gpu = 2 * gpu;
        if (screen && nq >= 8) { p.v.screen = p.t.screen = lateq[nq % 8] ? 2 : 1; }
        lateq[nq % 8] = shown > k + FSTEP_LATE; nq++;
        int hv = nvn_fstep_nothold(&p.v, kmin, shown, w, gpu, away), ht = nvn_fstep_nothold(&p.t, 2 * kmin, 2 * shown, 2 * w, 2 * gpu, away);
        int sv = nvn_fstep_gpu_slowed(&p.gv, gpu, &p.v, kmin), st = nvn_fstep_gpu_slowed(&p.gt, 2 * gpu, &p.t, 2 * kmin);
        int nv = nvn_fstep_next(&p.v, shown, w, kmin, kmax, fixed, slow || sv), nt = nvn_fstep_next(&p.t, 2 * shown, 2 * w, 2 * kmin, 2 * kmax, 2 * fixed, slow || st);
        int fv = nvn_fstep_fit60(&p.v, 1), ft = nvn_fstep_fit60(&p.t, 2);
        if ((nt != 2 * nv || hv != ht || sv != st || fv != ft) && lock_bad++ < 5) printf("    frame %ld: step %d / %d, not holding %d / %d, GPU slowed %d / %d, 60 fits %d / %d (ticks / vsyncs)\n", i, nt, nv, ht, hv, st, sv, ft, fv);
        lock_cmp(&p, i);
        if (lock_bad > 5) return i;
    }
    lock_ups += p.v.ups; lock_probes += p.v.probes; lock_failed += p.v.failed; lock_bursts += p.v.bursts; lock_paid += p.v.paid; lock_downs += p.v.downs;
    return n;
}
static void lockstep_cases(void) {
    char b[200]; long frames = 0; int seeds = 0;
    for (uint32_t seed = 1; seed <= 60; seed++, seeds++) frames += lockstep_run(seed, 40000, seed % 2, seed % 5 == 0 ? 2 : 0, seed % 3 == 0, seed % 4 != 0);
    snprintf(b, sizeof b, "ticks of 1/120 s at 60 / 30: %ld frames over %d streams, each decision the same as in vsyncs (%d differences)", frames, seeds, lock_bad);
    check(!lock_bad, b);
    snprintf(b, sizeof b, "  through %llu step ups, %llu downs, %llu probes, %llu failed trials, %llu bursts paid back, %llu frames paid back", (unsigned long long)lock_ups,
             (unsigned long long)lock_downs, (unsigned long long)lock_probes, (unsigned long long)lock_failed, (unsigned long long)lock_bursts, (unsigned long long)lock_paid);
    check(lock_ups > 300 && lock_probes > 300 && lock_failed > 200 && lock_bursts > 20 && lock_downs > 300, b);
}

#if FSTEP_FIT_WIDE
// The Mac's fit (FSTEP_FIT 0.95), from upstream NXNative 293b1d4db
static void wide_cases(void) {
    char b[200];
    check(FSTEP_FIT > 0.94 && FSTEP_FIT < 0.96, "the Mac's fit is 0.95");
    {   // issue #2400 (OoT on a base M5 and an M4 Pro, whose GPU clock barely follows the hold): a scene at 0.90 vsyncs (15 ms, ±0.03) at either hold after a heavier moment
        // stepped up from a light one. Hold 1 keeps it (none late), but with a fit of 0.85 it stayed at hold 2 for good. A scene at 1.14 (19 ms, the M5's frame time walking
        // in Kokiri Forest with the hold off: GPU 17.7 ms, 53 fps) stays at 30; NX 18's probes by the reference every 32 s (FSTEP_PHOLD_MAX) take some frames at hold 1 there
        for (int v = 0; v < 2; v++) {
            sim m = {0}; nvn_fgpu g = {0}; uint32_t r = 3; int at1 = 0; double c = v ? 1.14 : 0.90;
            for (int i = 0; i < 6700; i++) {
                r = r * 1664525u + 1013904223u; double j = ((r >> 8) % 1000) / 1000.0 * 0.06 - 0.03;
                double w = i < 600 ? 0.5 + j / 3 : i < 700 ? 1.2 + j : c + j;
                at1 += i >= 700 && m.s.k == 1;
                m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
                run(&m, 1, w, 1, 3, 0);
            }
            snprintf(b, sizeof b, "%s at either hold after a heavier moment: %s (frames at hold 1 %d of 6000, failed %llu, k %d)", v ? "1.14" : "0.90", v ? "30 fps" : "back to 60",
                     at1, (unsigned long long)m.s.failed, m.s.k);
            check(v ? at1 <= 300 && (m.s.k == 2 || m.s.probe == 1) : at1 >= 5900 && m.s.k == 1 && m.s.failed <= 1, b);   // the 1.14 run may end inside a probe
        }
    }
    {   // a trial that held is judged by its run: an edge scene (0.90 at either hold, three frames of 1.3 every 4 s at hold 1) steps up again within FSTEP_HOLD_MAX each
        // time; each such trial fails and doubles the wait, so it spends most of the time at hold 2 rather than going back every 1-2 s
        sim m = {0}; uint64_t ups0; int at1 = 0; run(&m, 600, 0.9, 1, 3, 0); hitch(&m); ups0 = m.s.ups;
        for (int i = 0, n1 = 0; i < 6000; i++) { int k = m.s.k; n1 = k == 1 ? n1 + 1 : 0; at1 += k == 1; run(&m, 1, k == 1 && n1 % 240 >= 233 ? 1.6 : 0.9, 1, 3, 0); }   // a hitch every 4 s
        snprintf(b, sizeof b, "edge scene stepping up within 8 s of each held trial: %llu step ups, %llu failed, wait %.0f vsyncs, %d frames at hold 1",
                 (unsigned long long)(m.s.ups - ups0), (unsigned long long)m.s.failed, m.s.hold, at1);
        check(m.s.failed >= 2 && m.s.hold == FSTEP_HOLD_MAX && m.s.ups - ups0 <= 14, b);   // a 1 s wait each time: about 18
        for (int lasted = 0; lasted < 2; lasted++) {
            sim t = {0}; run(&t, 200, 0.9, 1, 3, 0); hitch(&t); run(&t, 200, 0.9, 1, 3, 0);   // under 8 s at hold 1 first: no cost that held, so a fit trial, not a same-cost probe
            int pend = t.s.k == 1 && t.s.tpend;
            if (lasted) run(&t, 500, 0.9, 1, 3, 0);
            hitch(&t);
            check(pend && t.s.k == 2 && (lasted ? t.s.failed == 0 && t.s.hold == FSTEP_HOLD0 : t.s.failed == 1 && t.s.hold == 2 * FSTEP_HOLD0),
                  lasted ? "  a step up after the held trial's run lasted 8 s: no failure, the wait stays 1 s" : "  a step up 3 s after a held trial: a failed trial, the wait doubles");
        }
    }
    {   // the GPU counts as slowed only when it does not fit kmin: at hold 3, 1.87 vsyncs (1.3 times a reference of 0.6) fit hold 2 with 0.95, which sent it on a fit trial there
        nvn_fgpu g = {0}; g.n = FSTEP_GPU_N; g.k = 3; g.kmin = 1; g.cur = g.avg = 1.87; g.ref = 0.6;
        check(nvn_fgpu_slow(&g, 0) == 1, "a GPU at 1.87 vsyncs at hold 3 against 0.6 at hold 1 is slowed (it does not fit kmin)");
        g.cur = g.avg = 0.9; check(nvn_fgpu_slow(&g, 0) == 0, "  one at 0.9 fits kmin: not slowed");
    }
}
#endif
int main(void) {
#if FSTEP_FIT_WIDE
    wide_cases(); lockstep_cases(); printf("== %d checks, %d failed (the Mac's fit) ==\n", checks, fail); return fail != 0;
#endif
    {   // 120 fps (hle_nvn.c fps_high): kmin 1, kmax 2, in ticks of 1/120 s. The target follows the hold, so a hold above what frames take is the game at the right speed
        sim m = {0}; m.s.per_vsync = 2; m.s.no_payback = 1;
        run(&m, 120, 0.7, 1, 2, 0); check(m.s.k == 1, "120 fps: frames of 5.8 ms hold 120");
        check(m.s.hold == FSTEP_HOLD0 * 2, "120 fps: the wait before a trial is the same real time");
        run(&m, 10, 1.6, 1, 2, 0); check(m.s.k == 2, "120 fps: frames of 13 ms step down to 60");
        run(&m, 600, 1.6, 1, 2, 0); check(m.s.k == 2, "120 fps: they stay at 60 while they do not fit");
        run(&m, 60, 4.0, 1, 2, 0); check(m.s.k == 2, "120 fps: 33 ms frames stop at 60, never a longer hold");
        run(&m, 1200, 0.7, 1, 2, 0); check(m.s.k == 1, "120 fps: frames that fit return to 120");
        sim c = {0}; c.s.per_vsync = 2; c.s.no_payback = 1;
        run(&c, 120, 0.7, 1, 2, 0); run(&c, 30, 0.7, 2, 2, 0); check(c.s.k == 2, "120 fps: a cap of 60 (a movie, a 60 Hz screen) holds two ticks");
        run(&c, 120, 0.7, 1, 2, 0); check(c.s.k == 1, "120 fps: the cap's end returns to 120");
    }
    char b[160];
    {   // fps_hold off at 120 (hle_nvn.c fstep_kmax: kmax is the cap's vsyncs, 1 tick): frames 11 % over the tick (9.25 ms, just past FSTEP_LATE) stay at 120, each shown late rather than stepping the hold to 60
        sim f = {0}; f.s.per_vsync = 2; f.s.no_payback = 1;
        run(&f, 600, 1.11, 1, 1, 0);
        snprintf(b, sizeof b, "120 fps, fps_hold off: frames of 9.2 ms hold 120, no step to 60 (k %d, ups %llu, late %llu)", f.s.k, (unsigned long long)f.s.ups, (unsigned long long)f.s.late);
        check(f.s.k == 1 && f.s.ups == 0 && f.s.late > 100, b);
    }
    {   sim m = {0}; run(&m, 600, 0.5, 1, 3, 0);
        check(m.s.k == 1 && m.s.ups == 0 && m.s.paid == 0 && m.game == m.real, "steady 60: hold 1, step 1, game time = real time");
    }
    {   sim m = {0}; run(&m, 120, 0.5, 1, 3, 0); run(&m, 600, 1.32, 1, 3, 0);   // 22 ms frames
        snprintf(b, sizeof b, "steady 22 ms frames: 30 fps after three late frames, no flapping (k %d, ups %llu, downs %llu)", m.s.k, (unsigned long long)m.s.ups, (unsigned long long)m.s.downs);
        check(m.s.k == 2 && m.s.ups == 1 && m.s.downs == 0, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f)", m.game, m.real, m.s.debt);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.debt < 1, b);
    }
    {   sim m = {0}; run(&m, 120, 0.5, 1, 3, 0); run(&m, 300, 1.12, 1, 3, 0);   // 18.7 ms frames: 53 fps
        check(m.s.k == 2 && m.s.ups == 1, "steady 18.7 ms frames (53 fps): 30 fps, not 53 with a payback every 8 frames");
    }
    // Upstream NXNative 1e3fd031 and edc07d34b (issue #1823): three late frames step up only when the last FSTEP_RUN frames at the hold fall short of it on average
    {   // Mario Kart World on an M4 Max: frames scattered around one vsync, three in a row late by 4 ms every 20 frames, the rest on time. The rate holds 60 and the step pays
        // the late frames back, so hold 1 stays (three late frames alone stepped to 30 every second)
        sim m = {0}; run(&m, 120, 0.5, 1, 3, 0);
        for (int i = 0; i < 3000; i++) run(&m, 1, i % 20 < 3 ? 1.25 : 0.9, 1, 3, 0);
        snprintf(b, sizeof b, "near-misses, 3 of every 20 frames late by 4 ms: hold 1 (k %d, ups %llu, late %llu)", m.s.k, (unsigned long long)m.s.ups, (unsigned long long)m.s.late);
        check(m.s.k == 1 && m.s.ups == 0 && m.s.late >= 400, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f, paid %llu)", m.game, m.real, m.s.debt, (unsigned long long)m.s.paid);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.paid > 0, b);
        sim h = {0}; run(&h, 120, 0.5, 1, 3, 0); run(&h, 600, 0.9, 1, 3, 0); run(&h, 3, 1.6, 1, 3, 0); run(&h, 60, 0.9, 1, 3, 0);
        check(h.s.k == 1 && h.s.ups == 0, "  a hitch of three 27 ms frames among frames on time: hold 1");
    }
    {   // Lone stalls among near-misses (issue #1823, the reporter's M4 Max retest): every frame costs 0.45 vsyncs and the screen shows three in a row 5 ms late once every 20,
        // which keeps hold 1. Then one long frame at each present of the report (43-68 ms). Each counted FSTEP_SHORT_MAX (2) of the 30 frames' limit of 3, so the next three
        // late frames stepped to 30 for 30 presents. The step pays a stall back: one long frame is not a rate, so hold 1 throughout
        static const struct { int at; double ms; } st[] = {{1913, 67.7}, {10267, 57.7}, {10286, 43.1}, {10454, 54.9}, {11396, 65.4}};
        nvn_fstep s = {0}; s.smax = 2; int next = 1, at2 = 0; double real = 0, game = 0;
        for (int p = 0; p < 12000; p++) {
            int k = s.k ? s.k : 1; double shown = k == 1 && p % 20 >= 5 && p % 20 < 8 ? 1.3 : k;
            for (unsigned i = 0; i < sizeof st / sizeof *st; i++) if (p == st[i].at) shown = st[i].ms / (1000.0 / 60);
            real += shown; game += next; next = nvn_fstep_next(&s, shown, 0.45, 1, 3, 0, 0); at2 += s.k > 1;
        }
        snprintf(b, sizeof b, "lone stalls of 43-68 ms among near-misses (MKW, M4 Max): hold 1 (ups %llu, %d frames at hold 2)", (unsigned long long)s.ups, at2);
        check(s.ups == 0 && at2 == 0, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f)", game, real, s.debt);
        check(real - game - s.debt > -1.01 && real - game - s.debt < 1.01, b);
    }
    {   // a scene at 1.3 vsyncs whose twelfth late frame is a 50 ms hitch: the step goes to the cheapest of the last three (2), not to the hitch (3)
        sim m = {0}; run(&m, 120, 0.5, 1, 3, 0); run(&m, 11, 1.3, 1, 3, 0);
        check(m.s.k == 1, "scene at 1.3 vsyncs: eleven late frames are 3 vsyncs behind without the longest, not yet short of hold 1");
        run(&m, 1, 3.0, 1, 3, 0);
        snprintf(b, sizeof b, "  a 3-vsync frame then: hold 2, not 3 (k %d)", m.s.k);
        check(m.s.k == 2 && m.s.ups == 1, b);
    }
    {   // a game whose stub takes steps up to 2 (Mario Kart World's STEP_MAX): frames of 2.6 vsyncs stop at hold 2, and no step above 2 is handed out
        sim m = {0}; m.s.smax = 2; int over = 0;
        run(&m, 120, 0.5, 1, 3, 0);
        for (int i = 0; i < 600; i++) { run(&m, 1, i < 300 ? 2.6 : 1.3, 1, 3, 0); over += m.next > 2; }
        snprintf(b, sizeof b, "step cap 2: frames of 2.6 then 1.3 vsyncs hold 2 at most, steps at most 2 (k %d, steps over 2: %d)", m.s.k, over);
        check(m.s.k == 2 && over == 0, b);
        sim f = {0}; f.s.smax = 2; run(&f, 10, 0.5, 1, 3, 3);
        check(f.s.k == 2 && f.next == 2, "  a step the game fixes at 3 is held at the cap");
        sim p = {0}; p.s.smax = 2; p.s.pin = 1; run(&p, 60, 0.5, 1, 3, 0); p.real += 6; p.game += p.next; p.next = nvn_fstep_next(&p.s, 6, 6, 3, 3, 0, 0);
        check(p.s.k == 2 && p.next == 2, "  a fast movie under a cap above the step cap: hold 2, no paid-back 3");
    }
    {   // 120 fps (no payback: the game steps by its target, so a late frame is slow motion): three late frames step down to 60 whatever the average
        sim m = {0}; m.s.per_vsync = 2; m.s.no_payback = 1; run(&m, 120, 0.7, 1, 2, 0); run(&m, 3, 1.25, 1, 2, 0);
        check(m.s.k == 2, "120 fps, no payback: three frames late by 2 ms step down to 60");
    }
    {   sim m = {0}; run(&m, 120, 0.5, 1, 3, 0);   // present snapshots: the caller judges lateness by the screen
        for (int i = 0; i < 20; i++) { m.s.screen = 1; m.next = nvn_fstep_next(&m.s, 1.0, 1.3, 1, 3, 0, 0); }
        check(m.s.k == 1 && m.s.ups == 0, "snapshots: costly frames the screen shows on time keep hold 1");
        for (int i = 0; i < 3; i++) { m.s.screen = 2; m.next = nvn_fstep_next(&m.s, 1.0, 0.8, 1, 3, 0, 0); }
        check(m.s.k == 2 && m.s.ups == 1, "  three frames late on screen step up, whatever their cost");
        m.next = nvn_fstep_next(&m.s, 2.0, 0.5, 1, 3, 0, 0);
        check(m.s.screen == 0, "  the screen verdict holds for one call");
    }
    {   sim m = {0}; run(&m, 120, 0.5, 1, 3, 0);   // snapshots, a game steadily too slow: frames shown on time keep the cost they do not fit out of the probes' reference
        for (int i = 0; i < 600; i++) { m.s.screen = 1; m.next = nvn_fstep_next(&m.s, 1.0, 1.12, 1, 3, 0, 0); }
        for (int i = 0; i < 3; i++) { m.s.screen = 2; m.next = nvn_fstep_next(&m.s, 1.0, 1.12, 1, 3, 0, 0); }
        for (int i = 0; i < 600; i++) { m.s.screen = 1; m.next = nvn_fstep_next(&m.s, 2.0, 1.12, 1, 3, 0, 0); }
        snprintf(b, sizeof b, "snapshots, 18.7 ms work shown on time at hold 1, then late: hold 2 stays, no probes (k %d, probes %llu)", m.s.k, (unsigned long long)m.s.probes);
        check(m.s.k == 2 && m.s.probes == 0 && m.s.downs == 0, b);
    }
    {   sim m = {0}; run(&m, 60, 0.5, 1, 3, 0);
        m.real += 6; m.game += m.next; m.next = nvn_fstep_next(&m.s, 6, 6, 1, 3, 0, 0);   // one 100 ms hitch
        check(m.next == 2 && m.s.k == 1, "100 ms hitch: the next step pays back one vsync, hold stays 1");
        int two = 0; for (int i = 0; i < 20; i++) { int st = m.next; run(&m, 1, 0.5, 1, 3, 0); two += st == 2; }
        snprintf(b, sizeof b, "  five steps of 2, then 1 (%d steps of 2); game time %.0f = real time %.0f", two, m.game, m.real);
        check(two == 5 && m.game == m.real && m.s.k == 1, b);
    }
    {   sim m = {0}; run(&m, 60, 0.5, 1, 3, 0);
        m.real += 30; m.game += m.next; m.next = nvn_fstep_next(&m.s, 30, 30, 1, 3, 0, 0);   // a 0.5 s stall
        run(&m, 60, 0.5, 1, 3, 0);
        snprintf(b, sizeof b, "0.5 s stall: 15 vsyncs paid back, %.0f dropped, not replayed (paid %llu)", m.s.dropped, (unsigned long long)m.s.paid);
        check(m.s.dropped == 14 && m.s.paid == 15 && m.real - m.game == 14 && m.s.k == 1, b);
    }
    {   sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0);   // a heavy scene: 30 fps
        check(m.s.k == 2, "heavy scene: hold 2");
        run(&m, 29, 0.6, 1, 3, 0);
        check(m.s.k == 2, "  cost drops: 29 frames that fit 1 are not enough");
        run(&m, 1, 0.6, 1, 3, 0);
        check(m.s.k == 1 && m.s.trial == FSTEP_RUN, "  the 30th starts a trial at hold 1");
        run(&m, FSTEP_RUN + 10, 0.6, 1, 3, 0);
        check(m.s.k == 1 && m.s.trial == 0 && m.s.hold == FSTEP_HOLD0 && m.s.failed == 0, "  the trial holds: 60 fps again");
    }
    {   // the cost says 0.6, but frames at hold 1 take 1.5 (the cost misses something): each trial fails, and the trials spread out 1 → 2 → 4 → 8 s
        sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 30, 1.5, 1, 3, 0);
        check(m.s.k == 2, "frames at hold 1 take 1.5 vsyncs: hold 2");
        double last = m.real, gaps[4]; int ng = 0; uint64_t downs = m.s.downs;
        for (int i = 0; i < 4000 && ng < 4; i++) {
            double w = m.s.k == 1 ? 1.5 : 0.6;
            run(&m, 1, w, 1, 3, 0);
            if (m.s.downs != downs) { downs = m.s.downs; gaps[ng++] = m.real - last; last = m.real; }
        }
        snprintf(b, sizeof b, "  trials %.0f, %.0f, %.0f, %.0f vsyncs apart; %llu failed", gaps[0], gaps[1], gaps[2], gaps[3], (unsigned long long)m.s.failed);
        check(ng == 4 && gaps[0] >= 60 && gaps[1] >= 120 && gaps[2] >= 240 && gaps[3] >= 480 && gaps[3] < 560 && m.s.failed >= 3, b);
    }
    {   sim m = {0}; run(&m, 300, 0.5, 2, 2, 0);
        check(m.s.k == 2 && m.next == 2 && m.game == m.real, "30 fps cap: hold 2, step 2");
        m.real += 6; m.game += m.next; m.next = nvn_fstep_next(&m.s, 6, 6, 2, 2, 0, 0);
        int three = 0; for (int i = 0; i < 10; i++) { int st = m.next; run(&m, 1, 0.5, 2, 2, 0); three += st == 3; }
        snprintf(b, sizeof b, "  a hitch at the 30 cap is paid back with steps of 3 (%d), hold stays 2", three);
        check(three == 4 && m.s.k == 2 && m.game == m.real, b);
        run(&m, 300, 3.5, 2, 2, 0);
        check(m.s.k == 2, "  frames longer than the hold at the 30 cap: hold stays 2 (the 30 Hz link holds only even counts)");
    }
    {   sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 1, 0.5, 2, 3, 0);
        check(m.s.k == 2, "movie flag (kmin 2): hold 2 at once");
        run(&m, 120, 0.5, 2, 3, 0); run(&m, 1, 0.5, 1, 3, 0);
        check(m.s.k == 1 && m.s.ups == 0 && m.s.late == 0, "  movie ends (kmin 1): hold 1 at once");
    }
    {   // A 60 fps movie (nvn_fstep.pin: Ocarina of Time's opening, nn::codec, about 16.5 ms of GPU a frame on an iPhone): hold 1 while it plays, whatever the frames cost; no step
        // up, trial or probe, and the game's time stays real time through the debt. Before, three late frames at 1.1 vsyncs stepped to hold 2 and the probes back kept failing
        sim m = {0}; run(&m, 600, 0.6, 1, 3, 0);
        uint64_t ups = m.s.ups, probes = m.s.probes, downs = m.s.downs; double r0 = m.real, g0 = m.game;
        m.s.pin = 1;
        for (int i = 0; i < 9000; i++) run(&m, 1, i % 10 < 3 ? 1.15 : 0.98, 1, 3, 0);   // 150 s of frames around the budget: three of 19 ms in every ten
        snprintf(b, sizeof b, "60 fps movie (pin): hold 1 for 150 s of frames at 0.98-1.15 vsyncs (k %d, %llu up, %llu probes)", m.s.k, (unsigned long long)(m.s.ups - ups), (unsigned long long)(m.s.probes - probes));
        check(m.s.k == 1 && m.s.ups == ups && m.s.probes == probes && m.s.downs == downs, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.0f (debt %.2f): the late frames are paid back", m.game - g0, m.real - r0, m.s.debt);
        check(m.real - r0 - (m.game - g0) - m.s.debt > -1.01 && m.real - r0 - (m.game - g0) - m.s.debt < 1.01 && m.s.debt < 1.5, b);
        run(&m, 600, 2.4, 1, 3, 0);
        check(m.s.k == 1 && m.s.ups == ups, "  even 40 ms frames (a load during the movie) keep hold 1");
        m.s.pin = 0; run(&m, 3, 1.3, 1, 3, 0);
        check(m.s.k == 2 && m.s.ups == ups + 1, "  the movie ends: three late frames step up again");
        run(&m, 1200, 0.6, 1, 3, 0);
        check(m.s.k == 1, "  and a light scene comes back to hold 1");
    }
    {   // The same without the pin: what the iPhone did (the frame step left hold 1 at the first three late frames: its present snapshots judge by the screen, g_scr);
        // judged by the average (upstream 1e3fd031: no snapshots), three late frames in ten are paid back and hold 1 stays
        for (int scr = 1; scr >= 0; scr--) {
            g_scr = scr; sim m = {0}; run(&m, 600, 0.6, 1, 3, 0);
            for (int i = 0; i < 9000; i++) run(&m, 1, i % 10 < 3 ? 1.15 : 0.98, 1, 3, 0);
            snprintf(b, sizeof b, "  without the pin, %s: hold %d, %llu steps up, %llu probes in the 150 s", scr ? "the screen's verdict" : "by the average", m.s.k, (unsigned long long)m.s.ups, (unsigned long long)m.s.probes);
            check(scr ? m.s.ups >= 1 : m.s.ups == 0 && m.s.k == 1, b);
        }
        g_scr = 0;
    }
    {   // The thermal cap (kmin 2) during a 60 fps movie: hold 2, the fastest the cap allows, and never 3; the cap's end during the movie: hold 1 at once
        sim m = {0}; run(&m, 600, 0.6, 1, 3, 0); m.s.pin = 1;
        run(&m, 300, 1.1, 1, 3, 0); run(&m, 1, 1.1, 2, 2, 0);
        check(m.s.k == 2, "60 fps movie under the thermal cap (kmin 2): hold 2 at once");
        run(&m, 600, 2.3, 2, 2, 0);
        check(m.s.k == 2 && m.s.ups == 0, "  frames of 2.3 vsyncs under the cap: hold 2, no step up");
        run(&m, 1, 1.1, 1, 3, 0);
        check(m.s.k == 1 && !m.s.trial && !m.s.probe && m.s.ups == 0, "  the cap ends during the movie: hold 1 at once, no probe to judge");
    }
    {   // A movie's start and end forget the probes' hold-off (two failed probes over budget, nvn_fstep_pheld) as a cap change does: another scene
        ssim x = {0}; heavy_stretch(&x, 0);
        int held_before = nvn_fstep_pheld(&x.m.s, 1) && x.m.s.pk > 0;
        x.m.s.pin = 1; step1(&x, 0, 1.4);
        snprintf(b, sizeof b, "movie start: the hold-off of two failed probes over budget is forgotten (before %d, pover %d, pk %.2f)", held_before, x.m.s.pover, x.m.s.pk);
        check(held_before && x.m.s.pover == 0 && x.m.s.pk == 0 && x.m.s.phold == FSTEP_HOLD0 && x.m.s.k == 1, b);
        for (int i = 0; i < 300; i++) step1(&x, 0, 1.4);
        x.m.s.pover = 2; x.m.s.pk = 1.6; x.m.s.pfrom = 1.4; x.m.s.phold = FSTEP_PHOLD_MAX; x.m.s.hold = FSTEP_HOLD_MAX;   // as if measured during the movie
        x.m.s.pin = 0; step1(&x, 0, 0.6);
        check(x.m.s.pover == 0 && x.m.s.pk == 0 && x.m.s.phold == FSTEP_HOLD0 && x.m.s.hold == FSTEP_HOLD0 && x.m.s.k == 1, "  movie end: forgotten again, the trials' hold-off back to 1 s");
    }
    {   sim m = {0}; run(&m, 600, 0.86, 1, 3, 0); run(&m, 600, 1.5, 2, 2, 0); run(&m, 1, 1.5, 1, 3, 0);
        check(m.s.k == 1 && m.s.grace == FSTEP_GRACE && m.s.trial == FSTEP_RUN && m.s.probes == 1,
              "cap release: count a probe, with all grace frames left for hold 1");
        int frames = 0;
        while (m.s.k == 1 && frames < 100) { run(&m, 1, 1.3, 1, 3, 0); frames++; }
        check(frames == FSTEP_GRACE + 3 && m.s.k == 2 && m.s.failed == 1 && m.s.hold == 2 * FSTEP_HOLD0,
              "  recovery fails after 30 grace frames plus 3 late frames, then doubles the hold-off");
    }
    {   sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 120, 0.5, 1, 3, 2);
        check(m.s.k == 2 && m.next == 2 && m.s.debt == 0, "the game fixes its step at 2 (BotW's VFR override): hold 2, step 2");
        run(&m, 2, 0.5, 1, 3, 0);
        check(m.s.k == 1 && m.next == 1 && m.s.late == 0, "  the override ends: hold 1, step 1, no late frame counted");
    }
    {   // a parked CPU: 20 ms frames at hold 2 never fit hold 1, and without the slow report nothing tries it
        sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); run(&m, 2000, 1.2, 1, 3, 0);
        check(m.s.k == 2 && m.s.downs == 0 && m.s.probes == 0, "not slowed: 1.2-vsync frames at hold 2 stay at hold 2, no probe");
    }
    {   // the same with the CPU reported slowed: the probe goes to hold 1, its frames take 1.5 vsyncs for 20 frames while the clock rises, then 0.6
        sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); m.slow = 1;
        int at1 = 0, up_during_grace = 0; uint64_t ups = m.s.ups;
        for (int i = 0; i < 400; i++) {
            double w = m.s.k == 1 ? (at1++ < 20 ? 1.5 : 0.6) : 1.2;
            run(&m, 1, w, 1, 3, 0);
            if (m.s.grace > 0 && m.s.ups != ups) up_during_grace = 1;
        }
        snprintf(b, sizeof b, "slowed, the clock rises: one probe to hold 1 that holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(m.s.k == 1 && m.s.probes == 1 && m.s.failed == 0 && m.s.ups == ups && !up_during_grace && m.s.trial == 0 && m.s.probe == 2 && m.s.hold == FSTEP_HOLD0, b);
        snprintf(b, sizeof b, "  20 late frames in the grace are paid back: game time %.0f against real time %.2f (debt %.2f)", m.game, m.real, m.s.debt);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.dropped == 0, b);
    }
    {   // slowed, but hold 1 really does not fit (1.5 there, 1.2 at hold 2): each probe fails after its grace; two that measured hold 1 at 1.5 hold the probes off for 32 s
        // at a time while the cost at hold 2 stays (before: a probe every 8 s for good)
        sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); m.slow = 1;
        double last = m.real, gaps[16]; int ng = 0, at1 = 0, first_len = -1; uint64_t probes = m.s.probes;
        for (int i = 0; i < 6000; i++) {
            run(&m, 1, m.s.k == 1 ? 1.5 : 1.2, 1, 3, 0);
            if (m.s.k == 1) at1++; else if (at1 && first_len < 0) first_len = at1;
            if (m.s.probes != probes) { probes = m.s.probes; if (ng < 16) gaps[ng++] = m.real - last; last = m.real; }
        }
        snprintf(b, sizeof b, "slowed, hold 1 does not fit: the first probe lasts its grace + 3 late frames (%d frames at hold 1)", first_len);
        check(first_len == FSTEP_GRACE + 3, b);
        snprintf(b, sizeof b, "  two probes %.0f vsyncs apart, then one each 32 s (%d in 200 s, %.0f / %.0f apart; failed %llu, k %d)", ng > 1 ? gaps[1] : 0, ng, ng > 2 ? gaps[2] : 0, ng > 3 ? gaps[3] : 0, (unsigned long long)m.s.failed, m.s.k);
        check(ng >= 5 && ng <= 7 && gaps[1] >= 120 && gaps[1] < FSTEP_PHOLD_MAX && gaps_from(gaps, 2, ng) && m.s.failed == (uint64_t)ng && m.s.k == 2 && m.s.pover >= FSTEP_OVER_N, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f, dropped %.0f)", m.game, m.real, m.s.debt, m.s.dropped);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.dropped == 0, b);
        uint64_t p2 = m.s.probes;
        m.real += 20; m.game += m.next; m.next = nvn_fstep_next(&m.s, 20, 20, 1, 3, 0, 1);   // a load: a stall of 1/3 s
        for (int i = 0; i < 120; i++) run(&m, 1, m.s.k == 1 ? 1.5 : 1.2, 1, 3, 0);
        snprintf(b, sizeof b, "  a load (a stall of 1/3 s) forgets what they measured: a probe again at once (probes %llu → %llu)", (unsigned long long)p2, (unsigned long long)m.s.probes);
        check(m.s.probes == p2 + 1 && m.s.pover < FSTEP_OVER_N, b);
    }
    {   // slowed, hold 1 holds for a while: a probe that holds but whose run at hold 1 ends within 8 s counts as failed, and the next waits twice as long
        sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); m.slow = 1;
        for (int i = 0; i < 1000 && m.s.probe != 2; i++) run(&m, 1, m.s.k == 1 ? 0.6 : 1.2, 1, 3, 0);
        double hold0 = m.s.hold; uint64_t failed = m.s.failed;
        run(&m, 120, 0.6, 1, 3, 0); hitch(&m);
        snprintf(b, sizeof b, "slowed, hold 1 lasts 2 s after the probe: counted as failed (failed %llu, hold-off %.0f → %.0f vsyncs)", (unsigned long long)m.s.failed, hold0, m.s.hold);
        check(m.s.k == 2 && m.s.failed == failed + 1 && m.s.hold == 2 * hold0 && m.s.probe == 0, b);
        for (int i = 0; i < 2000 && m.s.probe != 2; i++) run(&m, 1, m.s.k == 1 ? 0.6 : 1.2, 1, 3, 0);
        hold0 = m.s.hold; failed = m.s.failed;
        run(&m, 600, 0.6, 1, 3, 0); hitch(&m);
        snprintf(b, sizeof b, "  hold 1 lasts 10 s after the next probe: the hold-off returns to 1 s (failed %llu, hold-off %.0f → %.0f vsyncs)", (unsigned long long)m.s.failed, hold0, m.s.hold);
        check(m.s.k == 2 && m.s.failed == failed && hold0 == 120 && m.s.hold == FSTEP_HOLD0, b);
    }
    {   sim m = {0}; m.slow = 1; run(&m, 600, 0.5, 1, 3, 0);
        check(m.s.k == 1 && m.s.probes == 0 && m.s.downs == 0 && m.game == m.real, "slowed at hold 1 already: nothing to probe");
        sim c = {0}; c.slow = 1; run(&c, 300, 0.5, 2, 2, 0);
        check(c.s.k == 2 && c.s.probes == 0, "  slowed at the 30 cap (kmin 2): nothing to probe");
    }
    {   // Breath of the Wild on an iPhone: GPU 0.86 at hold 1, three heavy frames step to 2, where the GPU clock falls (1.5); after the probe it rises again within 20 frames
        sim m = {0}; nvn_fgpu g = {0}; int at1 = 0, stepped = 0;
        for (int i = 0; i < 2000; i++) {
            double w = i < 600 ? 0.86 : i < 603 ? 1.25 : m.s.k >= 2 ? 1.5 : at1++ < 20 ? 1.5 : 0.86;
            stepped |= i >= 603 && m.s.k == 2;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
            run(&m, 1, w, 1, 3, 0);
        }
        snprintf(b, sizeof b, "GPU clock follows the hold (BotW): one probe back to hold 1 that holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(stepped && m.s.k == 1 && m.s.probes == 1 && m.s.failed == 0, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f, dropped %.0f)", m.game, m.real, m.s.debt, m.s.dropped);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.dropped == 0, b);
    }
    {   // a heavier scene at the same clock: 0.86 at hold 1, then 1.12 (19 ms) for good, which is 1.3 times less than enough to call the GPU slowed
        sim m = {0}; nvn_fgpu g = {0};
        for (int i = 0; i < 2000; i++) { double w = i < 600 ? 0.86 : 1.12; m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1); run(&m, 1, w, 1, 3, 0); }
        check(m.s.k == 2 && m.s.probes == 0, "heavier scene, GPU 0.86 → 1.12 at hold 2: not slowed, no probe");
    }
    {   // a loading screen: the GPU at 0.03, then lag on the CPU steps to 2, where the GPU takes 0.17 (5.7 times as much but 3 ms): the CPU holds the frame back, not the GPU
        sim m = {0}; nvn_fgpu g = {0}; int slowed = 0;
        for (int i = 0; i < 1200; i++) { double gp = i < 600 || m.s.k == 1 ? 0.03 : 0.17, w = i < 600 ? 0.5 : 1.3; m.slow = nvn_fstep_gpu_slowed(&g, gp, &m.s, 1); slowed |= m.slow; run(&m, 1, w, 1, 3, 0); }
        check(m.s.k == 2 && !slowed && m.s.probes == 0, "GPU 0.03 → 0.17 under CPU lag: a GPU at 3 ms is not called slowed, no probe");
    }
    // The fit by the mean (upstream NXNative 5b0f1372, PR #2367): a frame fits k − 1 when its own cost or the hold's running mean does
    {   // Ocarina of Time on a Mac: GPU 0.75 at hold 1, an area's load steps to 3, where the clock falls: 1.3 with a frame of 2.0 in every 12 (no 30 frames in a row fit hold 2),
        // and 1.0 at hold 2
        sim m = {0}; nvn_fgpu g = {0}; int at1 = 0, at3 = 0, at2 = 0;
        for (int i = 0; i < 3000; i++) {
            int k = m.s.k ? m.s.k : 1;
            double w = i < 600 ? 0.75 : i < 603 ? 3.4 : k == 3 ? (i % 12 ? 1.3 : 2.0) : k == 2 ? 1.0 : at1++ < 20 ? 1.0 : 0.75;
            at3 += i >= 603 && k == 3; at2 += i >= 603 && k == 2;
            m.slow = nvn_fstep_gpu_slowed(&g, i >= 600 && i < 603 ? 0.75 : w, &m.s, 1);   // the load's late frames are the CPU's
            run(&m, 1, w, 1, 3, 0);
        }
        snprintf(b, sizeof b, "frames over the fit at hold 3 (OoT): a trial to 2, back to 1 (k %d, failed %llu, %d frames at hold 3, %d at hold 2)", m.s.k, (unsigned long long)m.s.failed, at3, at2);
        check(m.s.k == 1 && m.s.failed == 0 && at3 <= 40 && at2 <= 70, b);
        sim c = {0};   // a mean that does not fit hold 2 keeps hold 3
        run(&c, 600, 0.75, 1, 3, 0); run(&c, 3, 3.4, 1, 3, 0);
        for (int i = 0; i < 2400; i++) run(&c, 1, i % 12 ? 1.75 : 2.0, 1, 3, 0);
        check(c.s.k == 3 && c.s.downs == 0, "  a mean of 1.77 at hold 3 does not fit hold 2: no trial");
    }
    {   // a scene at the edge that holds 60 (0.8, one frame in 10 at 1.05, none late at hold 1): a load's ten late frames step to 2 with nothing learned at hold 1
        sim m = {0}; int at2 = 0;
        for (int i = 0; i < 3000; i++) {
            double w = i >= 300 && i < 310 ? 1.4 : i % 10 ? 0.8 : 1.05;
            at2 += i >= 310 && m.s.k == 2;
            run(&m, 1, w, 1, 3, 0);
        }
        snprintf(b, sizeof b, "edge scene after a hitch (OoT): frames of 1.05 among 0.8 do not keep hold 2 (k %d, ups %llu, failed %llu, %d frames at hold 2)", m.s.k, (unsigned long long)m.s.ups, (unsigned long long)m.s.failed, at2);
        check(m.s.k == 1 && m.s.ups == 1 && m.s.failed == 0 && at2 <= 70, b);
    }
    {   // issue #2400 (OoT on an M4): 26 ms frames at hold 3 with every sixth at 30 or 31.7 ms, over the fit of hold 2 (28.3 ms) but all on time there
        for (int v = 0; v < 2; v++) {
            sim m = {0}; int at3 = 0; run(&m, 60, 0.5, 1, 3, 0); run(&m, 3, 3.5, 1, 3, 0);
            for (int i = 0; i < 600; i++) { at3 += m.s.k == 3; run(&m, 1, i % 6 == 5 ? (v ? 1.9 : 1.8) : 1.56, 1, 3, 0); }
            snprintf(b, sizeof b, "1.56 at hold 3, every sixth %.1f: hold 2 and it holds (k %d, %d frames at hold 3, failed %llu)", v ? 1.9 : 1.8, m.s.k, at3, (unsigned long long)m.s.failed);
            check(m.s.k == 2 && at3 <= 120 && m.s.failed == 0, b);
        }
    }
    {   // the cost of the mean: a scene at the edge whose mean fits hold 1 (0.7, a quarter of its frames at 1.3, late there) goes back and forth between holds 1 and 2, its
        // trials held and the hold stepping up again later (the per-frame rule kept hold 2 for good). The rate, a trial about every 15 s (70 in these 36,000 frames, 17
        // minutes of real time, most of it at hold 2), comes from how slowly a run that fits only through the mean builds (ccur sits near the fit), not from the wait: it is
        // the same 70 when such a trial that held reset the wait (efdaefcc^, none failed), so the first check bounds it at one per FSTEP_HOLD_MAX either way. Each of those
        // trials is the mean's (tbym) and fails at the next step up, which the second checks; the rate tbym sets is pinned by run B's scene below
        sim m = {0}; uint32_t r = 1; run(&m, 10, 1.6, 1, 3, 0);
        double t0 = m.real;
        for (int i = 0; i < 36000; i++) { r = r * 1664525u + 1013904223u; run(&m, 1, (r >> 8) % 4 ? 0.7 : 1.3, 1, 3, 0); }
        double cap = (m.real - t0) / FSTEP_HOLD_MAX;
        snprintf(b, sizeof b, "  edge scene with a heavy tail: steps down at most once per 8 s, each the mean's trial, failed at the next step up (downs %llu, at most %.0f, failed %llu)",
                 (unsigned long long)m.s.downs, cap, (unsigned long long)m.s.failed);
        check(m.s.downs <= cap && m.s.failed + 1 >= m.s.downs, b);
    }
    {   // the iPhone's rate (FSTEP_FIT_WIDE 0) with the screen's verdicts (present snapshots: Ocarina of Time, Breath of the Wild): a scene at hold 2 whose mean fits hold 1 (0.80,
        // a frame of 0.90 in every 20, over the fit) and a short burst on the CPU side 78-138 frames into each stay at hold 1 (Ocarina of Time's run B, 5 minutes). A fit trial
        // the mean started is judged by its run (nvn_fstep.tbym, tpend): each burst within 8 s of it fails it and the waits double to 8 s, about one step up each 8 s at hold 2
        // and a stay at hold 1. Judged as a trial whose every frame fitted (the wait back to 1 s once it held), it switched between 60 and 30 every 2-3 s: 100 or more step ups
        static const int run1[4] = {114, 108, 78, 138};
        g_scr = 1; sim m = {0}; for (int i = 0; i < 1200; i++) run(&m, 1, 0.88, 1, 3, 0);
        uint64_t u0 = m.s.ups, f0 = m.s.failed; double t0 = m.real; int at1 = 0, nb = 0, burst = 0, n2 = 0;
        while (m.real - t0 < 18000) {
            int k = m.s.k;
            if (k == 1 && !burst && at1 >= run1[nb % 4] - 3) burst = 3;
            double w = burst ? 1.2 : k == 1 ? 0.88 : n2++ % 20 == 19 ? 0.90 : 0.80;
            if (burst && !--burst) nb++;
            run(&m, 1, w, 1, 3, 0);
            at1 = m.s.k == 1 && k > 1 ? 0 : m.s.k == 1 ? at1 + 1 : at1;
        }
        g_scr = 0;
        uint64_t ups = m.s.ups - u0, fl = m.s.failed - f0; double most = (m.real - t0) / FSTEP_HOLD_MAX + 4;   // one each 8 s, and the waits' 1, 2 and 4 s before them
        snprintf(b, sizeof b, "  the mean's trials with screen verdicts (iPhone): %llu step ups in 5 min, %llu failed trials (at most %.0f)", (unsigned long long)ups, (unsigned long long)fl, most);
        check(ups <= most && fl + 1 >= ups, b);
    }
    {   // Only a frame among the last FSTEP_RUN of the fit run marks the trial as the mean's (mean_frame): once the wait has doubled, the run before a trial is 60-240 frames
        // long, and a frame over the fit early in it is one X1.0's per-frame rule had left behind by the same frame. Such a trial keeps X1.0's iPhone rule: held, the wait back
        // to 1 s, and a step up soon after it is no failed trial. Before, a frame anywhere in the run marked it, so the wait stayed at 8 s
        g_scr = 1;
        static const struct { double wait; int at, mean; } c[] = {{2 * FSTEP_HOLD0, 5, 0}, {2 * FSTEP_HOLD0, 30, 0}, {2 * FSTEP_HOLD0, 31, 1}, {2 * FSTEP_HOLD0, 50, 1},
                                                                 {FSTEP_HOLD_MAX, 5, 0}, {FSTEP_HOLD_MAX, 230, 1}};
        for (unsigned i = 0; i < sizeof c / sizeof *c; i++) {
            int stay, fl; double hold; int tb = mean_frame(c[i].wait, c[i].at, &stay, &fl, &hold);
            double want = c[i].mean ? (2 * c[i].wait < FSTEP_HOLD_MAX ? 2 * c[i].wait : FSTEP_HOLD_MAX) : FSTEP_HOLD0;
            snprintf(b, sizeof b, "  %.0f s wait, 0.90 as frame %d of %d at hold 2: %s (tbym %d, a step up 1 s after it held failed %d, the wait %.0f)", c[i].wait / FSTEP_HOLD0, c[i].at,
                     stay, c[i].mean ? "the mean's trial, judged by its run" : "X1.0's rule", tb, fl, hold);
            check(tb == c[i].mean && fl == c[i].mean && hold == want, b);
        }
        double sh = mean_periodic();
        snprintf(b, sizeof b, "  5 minutes of it with a burst at hold 1 every 200 frames: %.0f%% of the vsyncs at hold 2 (X1.0's header: 28%%)", 100 * sh);
        check(sh < 0.4, b);   // with a frame anywhere in the run marking the trial: 71%
        g_scr = 0;
    }
    {   // A trial whose every frame fitted ends the pending run of an earlier one the mean started (tpend; the iPhone, with the screen's verdicts): that run ended in a step
        // down, not up. A load to hold 3, a trial to hold 2 the mean started (1.5 with a 1.8 every 12) that holds, then a scene of 0.6 whose trial to hold 1 holds as X1.0's
        // rule has it, and three late frames 1 s later: no failed trial, the wait 1 s. Before, the first trial's pending run failed that step up and doubled the wait
        g_scr = 1; sim m = {0}; run(&m, 600, 0.4, 1, 3, 0); run(&m, 3, 2.9, 1, 3, 0);
        int k3 = m.s.k == 3;
        for (int i = 0; i < 2000 && !(m.s.k == 2 && !m.s.trial); i++) run(&m, 1, i % 12 == 11 ? 1.8 : 1.5, 1, 3, 0);
        int pend = m.s.k == 2 && m.s.tpend && m.s.tbym; uint64_t f0 = m.s.failed;
        for (int i = 0; i < 2000 && !(m.s.k == 1 && !m.s.trial); i++) run(&m, 1, 0.6, 1, 3, 0);
        int held = m.s.k == 1 && !m.s.tbym && !m.s.tpend;
        run(&m, 60, 0.6, 1, 3, 0); run(&m, 3, 1.3, 1, 3, 0); g_scr = 0;
        snprintf(b, sizeof b, "  an all-fit trial held below a held trial the mean started: a step up 1 s later failed %llu, the wait %.0f", (unsigned long long)(m.s.failed - f0), m.s.hold);
        check(k3 && pend && held && m.s.k == 2 && m.s.failed == f0 && m.s.hold == FSTEP_HOLD0, b);
    }
    {   // the GPU stays slow at hold 1 too: the probes fail, the reference stays the hold-1 time from before, and after two a probe only each 32 s while the GPU stays at 1.5
        // (before: one every 8 s); a cap change (a movie) is another scene, and the cap's end probes again
        // (the reference takes the late frames at hold 1 before the average steps up, upstream 1e3fd031: it is checked against its value at that step up)
        sim m = {0}; nvn_fgpu g = {0}; double last = 0, gaps[16], ref_up = 0; int ng = 0; uint64_t probes = 0;
        for (int i = 0; i < 6000; i++) {
            double w = i < 600 ? 0.86 : i < 603 ? 1.25 : 1.5;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
            run(&m, 1, w, 1, 3, 0);
            if (!ref_up && m.s.k > 1) ref_up = g.ref;
            if (m.s.probes != probes) { probes = m.s.probes; if (ng < 16) gaps[ng++] = m.real - last; last = m.real; }
        }
        snprintf(b, sizeof b, "GPU slow at hold 1 too: probes fail (%llu of %llu), reference kept at %.2f (%.2f at the step up)", (unsigned long long)m.s.failed, (unsigned long long)m.s.probes, g.ref, ref_up);
        check(ng >= 4 && m.s.failed == (uint64_t)ng && ref_up > 0 && g.ref == ref_up && g.ref < 1.1, b);
        snprintf(b, sizeof b, "  probes %.0f, then %.0f and %.0f vsyncs apart; game time %.0f against real time %.2f (debt %.2f)", gaps[1], ng > 2 ? gaps[2] : 0, ng > 3 ? gaps[3] : 0, m.game, m.real, m.s.debt);
        check(gaps[1] >= 120 && gaps[1] < FSTEP_PHOLD_MAX && gaps_from(gaps, 2, ng) && m.s.k >= 2 && m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01, b);
        uint64_t pm = m.s.probes;
        run(&m, 300, 0.5, 2, 2, 0); run(&m, 1, 0.5, 1, 3, 0);
        check(m.s.probes == pm + 1 && m.s.k == 1 && m.s.pover == 0, "  a movie (kmin 2) and its end: a probe at the cap's end, the measurement forgotten");
    }
    // The failed probes' ratio (upstream b1ba6570f, nvn_fgpu.ratio_at). NX 18 keeps one probe each FSTEP_PHOLD_MAX (32 s) since the last step up while the reference calls the
    // GPU slowed (nvn_fgpu_slow's late; DM_FSTEP_GPU_RETRY), so where upstream allows none after the ratio's two failed probes these allow one each 32 s of real time: PHOLDS(v)
    // is how many fit in v vsyncs. noretry (DM_FSTEP_GPU_RETRY=0) is upstream's rule, and upstream's counts are checked with it
    #define PHOLDS(v) ((int)((v) / FSTEP_PHOLD_MAX) + 1)
    for (int nr = 0; nr <= 1; nr++) {   // the GPU as slow at hold 1 as at hold 2 (1.5): two failed probes give the ratio 1; a lighter scene (0.95 at either hold, over the fit of
        // hold 1, so no trial) is 0.95 at hold 1 by that ratio, and its probe holds
        sim m = {0}; nvn_fgpu g = {0}; g.noretry = nr; uint64_t p1 = 0, f1 = 0; double r0 = 0, r1 = 0;
        for (int i = 0; i < 9000; i++) {
            double w = i < 600 ? 0.86 : i < 603 ? 1.25 : i < 6000 ? 1.5 : 0.95;
            if (i == 600) r0 = m.real;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
            run(&m, 1, w, 1, 3, 0);
            if (i == 5999) { p1 = m.s.probes; f1 = m.s.failed; r1 = m.real; }
        }
        snprintf(b, sizeof b, "GPU as slow at hold 1 (ratio%s): %llu probes, all failed, ratio %.2f", nr ? ", upstream's rule" : "", (unsigned long long)p1, g.ratio_at[1][2]);
        check(p1 >= FSTEP_GPU_FAILS && p1 <= (nr ? FSTEP_GPU_FAILS : FSTEP_GPU_FAILS + PHOLDS(r1 - r0)) && f1 == p1 && g.ratio_at[1][2] == 1, b);
        snprintf(b, sizeof b, "  a lighter scene that fits hold 1 by the ratio: its probe holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(m.s.k == 1 && m.s.probes == p1 + 1 && m.s.failed == f1, b);
    }
    for (int nr = 0; nr <= 1; nr++) {   // Ocarina of Time on an M4 Pro at render scale 1.333 (upstream, 2026-11-15), a clock that barely moves: Hyrule Field takes 1.00 vsyncs at
        // hold 2 and more at hold 1 (1.12 here), stepped up by a hitch. Two failed probes give a ratio under 1, so the estimate at hold 1 is over it (with the ratio taken as 1 the
        // estimate was 1.00, and they went on failing); a lighter scene after it (0.90 at hold 2, 0.94 at hold 1, over the fit, so no trial) is probed, and holds
        sim m = {0}; nvn_fgpu g = {0}; g.noretry = nr; uint64_t p1 = 0, f1 = 0; uint32_t r = 7; double r0 = 0, r1 = 0;
        for (int i = 0; i < 9600; i++) {
            int k = m.s.k ? m.s.k : 1; r = r * 1664525u + 1013904223u; double j = ((r >> 8) % 1000) / 1000.0 * 0.06 - 0.03;
            double w = i < 600 ? 0.25 : i < 603 ? 3.0 : i < 6600 ? (k == 1 ? 1.12 : 1.00) + j : (k == 1 ? 0.94 : 0.90) + j / 3;
            if (i == 600) r0 = m.real;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
            run(&m, 1, w, 1, 3, 0);
            if (i == 6599) { p1 = m.s.probes; f1 = m.s.failed; r1 = m.real; }
        }
        snprintf(b, sizeof b, "GPU a little slower at hold 1 (OoT, M4 Pro%s): %llu probes, %llu failed (ratio %.2f)", nr ? ", upstream's rule" : "", (unsigned long long)p1, (unsigned long long)f1, g.ratio_at[1][2]);
        check(p1 >= FSTEP_GPU_FAILS && p1 <= (nr ? FSTEP_GPU_FAILS : FSTEP_GPU_FAILS + PHOLDS(r1 - r0)) && f1 == p1 && g.ratio_at[1][2] < 1, b);
        snprintf(b, sizeof b, "  a lighter scene after it: its probe holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(m.s.k == 1 && m.s.probes == p1 + 1 && m.s.failed == f1, b);
    }
    {   // probes failed by a stall (a load: GPU 5 vsyncs for 10 frames after the grace; upstream's OoT on an M4 Pro gave 4.4 and 5.7) give no ratio: a scene of 0.84 at hold 1
        // and 1.34 at hold 2 (the clock lowered, over the fit, so no trial) is probed again after them, and holds; taken as the smallest ratio (0.75) they made it 1.79 at hold 1
        sim m = {0}; nvn_fgpu g = {0}; int stalls = 0, at1 = 0, post = 0;
        for (int i = 0; i < 4000; i++) {
            int k = m.s.k ? m.s.k : 1; at1 = k == 1 ? at1 + 1 : 0;
            post = m.s.probe == 1 && k == 1 && m.s.grace == 0 ? post + 1 : 0;
            double w = i < 600 ? 0.25 : i < 603 ? 3.0 : k > 1 ? 1.34 : stalls < 2 && m.s.probe == 1 && post >= 1 && post <= 10 ? 5.0 : at1 <= 20 ? 1.34 : 0.84;
            uint64_t f = m.s.failed;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, 1);
            run(&m, 1, w, 1, 3, 0);
            stalls += m.s.failed != f;
        }
        snprintf(b, sizeof b, "two probes failed by a stall give no ratio, the next probe holds (k %d, probes %llu, failed %llu, ratios %d)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed, g.ratio_n[1][2] + g.ratio_n[1][3]);
        check(m.s.k == 1 && m.s.failed == 2 && m.s.probes == 3 && g.ratio_n[1][2] + g.ratio_n[1][3] == 0, b);
    }
    // A GPU clock that follows the hold (dvfs): w is the scene's GPU time at hold 1's clock; at a longer hold it takes drop times as long, and the first 20 frames back at hold 1
    // still do. Each case starts on a title screen (0.25), whose reference the heavy scene's few frames at hold 1 move only part of the way before it steps up
    for (int nr = 0; nr <= 1; nr++)
    for (int c = 0; c < 4; c++)
        for (int d = 0; d < 3; d++) {
            static const double drops[] = {1.6, 2.0, 3.0};
            sim m = {0}; nvn_fgpu g = {0}; g.noretry = nr; int ramp = 0, k0 = 1, at1 = 0, n = c == 3 ? 12000 : 7800, from = c == 3 ? 6000 : 600; uint64_t p0 = 0, f0 = 0; double r0 = 0;
            for (int i = 0; i < n; i++) {
                int k = m.s.k ? m.s.k : 1;
                if (k == 1 && k0 > 1) ramp = 20;
                k0 = k;
                // c 0: Kokiri Forest (upstream: Ocarina of Time on an Android port): 1.25 at hold 1, 2.05 for 60 frames in every 400 as the camera turns; c 1: Hyrule Field at
                // night (upstream: OoT on an M2 Pro): 1.12; c 2: a scene at 0.6 after 1.25 from the start (the heavy scene's reference, over hold 1); c 3: Kokiri Forest, then 0.6
                double w = c == 2 ? (i < 1800 ? 1.25 : 0.6) : i < 600 ? 0.25 : c == 1 ? 1.12 : c == 3 && i >= 6000 ? 0.6 : i % 400 >= 340 ? 2.05 : 1.25;
                if (c == 2 && i == 0) from = 1800;
                double gt = k > 1 || ramp-- > 0 ? w * drops[d] : w;
                if (i == from) { p0 = m.s.probes; f0 = m.s.failed; r0 = m.real; }
                at1 += i >= from && k == 1;
                m.slow = nvn_fstep_gpu_slowed(&g, gt, &m.s, 1);
                run(&m, 1, gt, 1, 3, 0);
            }
            unsigned long long pr = m.s.probes - p0, fl = m.s.failed - f0;
            const char *rule = nr ? " (upstream's rule)" : "";
            if (c < 2) {
                snprintf(b, sizeof b, "%s, GPU %.1fx at a longer hold%s: %llu probes in %.0f s, all failed (frames at hold 1: %d)", c ? "  Hyrule Field 1.12 (OoT, M2 Pro)" : "Kokiri Forest 1.25 / 2.05 (OoT)", drops[d], rule, pr, (m.real - r0) / 60, at1);
                // upstream: 2-3 (3 at 1.6x: they fail from hold 3 and from 2); before the ratio, NX 18 made one each 32 s too, and upstream 15-48
                check(pr <= FSTEP_GPU_FAILS + 1 + (nr ? 0 : PHOLDS(m.real - r0)) && (fl == pr || (!nr && fl + 1 == pr && m.s.probe == 1)) && at1 <= 60 * (int)pr, b);   // NX 18's last probe may still run; each failed probe: its grace and the late frames until the average steps up
            } else if (c == 2 && d == 1 && !nr) {
                // NX 18's 32 s probes differ here: the failed probes start from hold 3 and give hold 3's ratio; when the scene gets light, the fit trial to hold 2 runs before a
                // probe may (the probes' hold-off, phold, has doubled to 32 s with the probes each 32 s), and hold 2 has no ratio of its own while the reference (1.25) does not
                // call 1.2 slowed: hold 2 until a load, as before this port. Upstream's rule (noretry) probes from hold 3 at once and holds. Open: whether this shape occurs
                snprintf(b, sizeof b, "  1.25 from the start, then 0.6, GPU 2.0x: hold 2, as before the ratio (k %d, probes %llu) [NX 18: open]", m.s.k, pr);
                check(m.s.k == 2 && pr == 0, b);
            } else {
                snprintf(b, sizeof b, "  %s, GPU %.1fx%s: back to hold 1 (k %d, frames at hold 1 %d of %d, probes %llu, failed %llu)", c == 2 ? "1.25 from the start, then 0.6" : "Kokiri Forest, then 0.6", drops[d], rule, m.s.k, at1, n - from, pr, fl);
                // NX 18's probes by the reference wait FSTEP_PHOLD_MAX (32 s of vsyncs) from the last step up, which the average (upstream 1e3fd031) moves: up to 1,000 frames
                check(m.s.k == 1 && at1 >= n - from - (nr ? 600 : 1000) && fl == 0, b);
            }
        }
    {   // NX 18's 32 s probe by the reference where the ratio decides: the heavy stretch's ratio (1.4 at either hold: 1) applied to a scene whose clock follows the hold (0.86 at
        // hold 1, 1.5 at hold 2) calls it not fitting; with upstream's rule (noretry) it stays at hold 2, with NX 18's a probe within FSTEP_PHOLD_MAX finds hold 1 (the screen
        // verdicts case above)
        ssim x = {0}; x.g.noretry = 1; heavy_stretch(&x, 1);
        int at1 = 0; for (int i = 0; i < 4000; i++) { int k = x.m.s.k ? x.m.s.k : 1; at1 = k == 1 ? at1 + 1 : 0; step1(&x, 1, k >= 2 ? 1.5 : at1 <= 10 ? 1.5 : 0.86); }
        snprintf(b, sizeof b, "  upstream's rule after the heavy stretch: the scene hold 1 holds stays at hold 2 (k %d, ratio %.2f)", x.m.s.k, x.g.ratio_at[1][2]);
        check(x.m.s.k == 2 && x.g.ratio_n[1][2] >= FSTEP_GPU_FAILS, b);
    }
    #undef PHOLDS
    {   // Breath of the Wild on an iPhone (2026-10-21): frames of 0.80 / 0.92 vsyncs at hold 1 for 20 s, pipeline compiles step to 2, and the scene costs the same there:
        // every other frame is above FSTEP_FIT, so no 30 fit in a row; the cost that held hold 1 starts one probe, which holds
        sim m = {0};
        for (int i = 0; i < 1200; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        hitch(&m);
        int stepped = m.s.k == 2; double ref = m.s.cref;
        for (int i = 0; i < 600; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        snprintf(b, sizeof b, "hitch after 20 s at hold 1, same cost at hold 2 (BotW): one probe back that holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(stepped && ref > 0.84 && ref < 0.88 && m.s.k == 1 && m.s.probes == 1 && m.s.failed == 0 && m.s.probe == 2 && m.s.downs == 1, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f, dropped %.0f)", m.game, m.real, m.s.debt, m.s.dropped);
        check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.dropped == 0, b);
    }
    {   // the scene gets heavier (1.15 / 1.25 at hold 1, 1.4 times what held): hold 2 and no probe; back to the old scene, the cost that held starts one
        sim m = {0};
        for (int i = 0; i < 1200; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        for (int i = 0; i < 1200; i++) run(&m, 1, i % 2 ? 1.25 : 1.15, 1, 3, 0);
        check(m.s.k == 2 && m.s.probes == 0 && m.s.downs == 0, "heavier scene, cost 1.4 times what held hold 1: hold 2, no probe");
        for (int i = 0; i < 600; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        check(m.s.k == 1 && m.s.probes == 1 && m.s.failed == 0, "  the scene gets lighter again, back to the cost that held: one probe back that holds");
    }
    {   // hold 1 held only 5 s before the hitch: that run proves nothing (a device that steps up every few seconds keeps 30 rather than flap)
        sim m = {0};
        for (int i = 0; i < 300; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        hitch(&m);
        for (int i = 0; i < 2000; i++) run(&m, 1, i % 2 ? 0.92 : 0.80, 1, 3, 0);
        check(m.s.k == 2 && m.s.probes == 0 && m.s.cref == 0, "hitch after 5 s at hold 1: no cost that held, no probe");
    }
    {   // the cost at hold 2 is what held, but hold 1 no longer fits (1.3 there): the probes fail and the cost that held is kept; after two a probe only each 32 s while hold 1
        // measured 1.3 and the cost at hold 2 stays (before: one every 8 s). The cost at hold 2 falling to 0.75 brings the estimate for hold 1 to 1.13: a probe again, which holds
        sim m = {0}; double last = 0, gaps[16]; int ng = 0; uint64_t probes = 0;
        run(&m, 1200, 0.86, 1, 3, 0); hitch(&m);
        for (int i = 0; i < 6000; i++) {
            run(&m, 1, m.s.k == 1 ? 1.3 : 0.86, 1, 3, 0);
            if (m.s.probes != probes) { probes = m.s.probes; if (ng < 16) gaps[ng++] = m.real - last; last = m.real; }
        }
        snprintf(b, sizeof b, "same cost at hold 2 but hold 1 does not fit: probes fail (%llu of %llu), cost that held kept at %.2f", (unsigned long long)m.s.failed, (unsigned long long)m.s.probes, m.s.cref);
        check(ng >= 4 && m.s.failed == (uint64_t)ng && m.s.cref > 0.85 && m.s.cref < 0.87, b);
        snprintf(b, sizeof b, "  probes %.0f, then %.0f and %.0f vsyncs apart; game time %.0f against real time %.2f (debt %.2f)", gaps[1], ng > 2 ? gaps[2] : 0, ng > 3 ? gaps[3] : 0, m.game, m.real, m.s.debt);
        check(gaps[1] >= 120 && gaps[1] < FSTEP_PHOLD_MAX && gaps_from(gaps, 2, ng) && m.s.k == 2 && m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01, b);
        uint64_t failed = m.s.failed;
        run(&m, 600, 0.75, 1, 3, 0);
        snprintf(b, sizeof b, "  the cost at hold 2 falls to 0.75: back to hold 1, and it holds (k %d, probes %llu, failed %llu)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed);
        check(m.s.k == 1 && m.s.failed == failed, b);
    }
    for (int sustained = 0; sustained < 2; sustained++) {
        // The first movie follows an uninterrupted run: no earlier hitch has saved cref. Only a run of at least 8 s proves that this cost held 60.
        sim m = {0}; run(&m, sustained ? 1200 : 300, 0.86, 1, 3, 0);
        run(&m, 600, 0.5, 2, 2, 0);
        check(sustained ? m.s.cref_at[1] > 0.85 && m.s.cref_at[1] < 0.87 : m.s.cref_at[1] == 0,
              sustained ? "first movie after 20 s at 60: save the sustained run without an earlier hitch"
                        : "first movie after only 5 s at 60: no proven cost to save");
        run(&m, 60, 0.86, 1, 3, 0); uint64_t probes = m.s.probes; hitch(&m);
        for (int i = 0; i < 1200; i++) run(&m, 1, m.s.k == 1 ? 0.86 : 0.9, 1, 3, 0);
        check(sustained ? m.s.k == 1 && m.s.probes > probes : m.s.k == 2 && m.s.probes == probes,
              sustained ? "  hitch 1 s after the first movie: the saved run brings 60 back"
                        : "  hitch after a short unproven run: keep 30 without a same-cost probe");
    }
    {   // Later movies keep the last proven cost through short runs, and replace it after another sustained run at a different cost.
        sim m = {0}; run(&m, 1200, 0.86, 1, 3, 0); run(&m, 120, 0.5, 2, 2, 0);
        run(&m, 120, 0.6, 1, 3, 0); run(&m, 120, 0.5, 2, 2, 0);
        check(m.s.cref_at[1] > 0.85 && m.s.cref_at[1] < 0.87, "second movie after only 2 s: keep the earlier proven cost");
        run(&m, 1200, 0.6, 1, 3, 0); run(&m, 120, 0.5, 2, 2, 0);
        check(m.s.cref_at[1] > 0.59 && m.s.cref_at[1] < 0.61, "  another sustained run before a movie: update the proven cost");
    }
    {   sim m = {0}; run(&m, 1200, 0.86, 1, 3, 0); hitch(&m); double held = m.s.cref; run(&m, 1, 0.5, 2, 3, 0);
        check(held > 0.85 && m.s.cref == 0 && m.s.run <= 2, "movie flag (kmin 2): the cost that held kmin 1 is set aside");
        run(&m, 120, 0.5, 2, 3, 0); run(&m, 1, 0.5, 1, 3, 0);
        check(m.s.cref == held, "  movie ends (kmin 1): the cost that held kmin 1 comes back");
    }
    {   // Tears of the Kingdom's prerendered movies set a 30 cap (kmin 2). A GPU-bound game at 0.86 vsyncs at hold 1 and 0.9 at hold 2 (the clock lowered for the longer hold)
        // has learned the cost that held hold 1 from a hitch; after a 10 s movie, pipeline compiles 1 s in (hitch) step it up before 8 s at hold 1 relearn it
        sim m = {0}; run(&m, 1200, 0.86, 1, 3, 0); hitch(&m);
        for (int i = 0; i < 1200; i++) run(&m, 1, m.s.k == 1 ? 0.86 : 0.9, 1, 3, 0);
        double held = m.s.cref; int at1 = 0;
        run(&m, 600, 0.5, 2, 2, 0); run(&m, 60, 0.86, 1, 3, 0); hitch(&m);
        for (int i = 0; i < 1200; i++) { run(&m, 1, m.s.k == 1 ? 0.86 : 0.9, 1, 3, 0); at1 += i >= 600 && m.s.k == 1; }
        snprintf(b, sizeof b, "  a hitch 1 s after a movie: the cost that held hold 1 starts a probe (k %d, at hold 1 %d of the last 600)", m.s.k, at1);
        check(held > 0.85 && m.s.k == 1 && at1 == 600, b);
    }
    // The iOS thermal cap (hle_nvn.c thermal_capped): 30 fps from frame 600 for 30 s. Breath of the Wild on an iPhone, GPU-bound: 0.86 vsyncs (14.4 ms) at hold 1, 1.5 (25 ms)
    // at hold 2, where the clock follows the hold. After the cap and after each run at hold 2, the first 10 frames at hold 1 take 1.5 until the clock rises again; c = 1: the
    // first 60 frames after the cap (a clock slower to come back), so the probe at the cap's end fails; c = 2: hold 1 takes 1.3 for good after the cap (a heavier scene)
    for (int c = 0; c < 3; c++) {
        static const char *const what[] = {"thermal cap ends: the probe's grace covers the clock, hold 1 at once and it stays (k %d, %d steps up after the cap, at hold 1 %d of the last 600)",
                                           "  the clock takes 1 s: the probe fails, the GPU against hold 1's own reference starts another (k %d, %d steps up, at hold 1 %d of the last 600)",
                                           "  hold 1 no longer fits (1.3): a probe at most every 8 s, at hold 1 %d of the last 600; game time %.0f against real time %.2f (probes %llu)"};
        int rise = 600 + 1800, since1 = 0, at1 = 0, n = rise + 3600; uint64_t probes = 0, ups = 0; double last = 0, gap = 1e9;
        sim m = {0}; nvn_fgpu g = {0};
        for (int i = 0; i < n; i++) {
            int kmin = i >= 600 && i < rise ? 2 : 1, kmax = kmin == 2 ? 2 : 3, k = m.s.k ? m.s.k : kmin;
            since1 = k == 1 ? since1 + 1 : 0;
            double w = k >= 2 ? 1.5 : i < rise ? 0.86 : c == 2 ? 1.3 : since1 <= 10 || (c == 1 && i < rise + 60) ? 1.5 : 0.86;
            m.slow = nvn_fstep_gpu_slowed(&g, w, &m.s, kmin);
            run(&m, 1, w, kmin, kmax, 0);
            if (i == rise - 1) ups = m.s.ups;
            if (i >= n - 600) at1 += m.s.k == 1;
            if (i > rise + 1200 && m.s.probes != probes) { if (last) gap = gap < m.real - last ? gap : m.real - last; last = m.real; }
            probes = m.s.probes;
        }
        int up = (int)(m.s.ups - ups);
        if (c < 2) { snprintf(b, sizeof b, what[c], m.s.k, up, at1); check(m.s.k == 1 && at1 == 600 && (c || !up), b); }
        else {
            snprintf(b, sizeof b, what[c], at1, m.game, m.real, (unsigned long long)m.s.probes);
            check(at1 < 100 && gap >= FSTEP_HOLD_MAX && m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01, b);
        }
    }
    {   // 165 Hz with virtual ticks (nvn_mtl.m link_range): cheap frames show on the refreshes nearest their slots, 12.1 / 18.2 ms at hold 1, 30.3 / 36.4 at 2, 48.5 / 54.5 at 3
        for (int sl = 1; sl >= 0; sl--) {
            nvn_fstep s = {.k = 3, .step = 3, .kmin = 1, .hold = FSTEP_HOLD0, .shown_slack = sl ? 60.0 / 165 : 0};
            for (int i = 0; i < 360; i++) {
                double ms = s.k == 3 ? (i % 4 ? 48.485 : 54.545) : s.k == 2 ? (i % 2 ? 30.303 : 36.364) : (i % 4 ? 18.182 : 12.121);
                nvn_fstep_next(&s, ms * 60 / 1000, 0.6, 1, 3, 0, 0);
            }
            snprintf(b, sizeof b, sl ? "165 Hz, cheap frames at hold 3, one refresh of slack: trials back to 2 and 1 (k %d, downs %llu)"
                                     : "  without the slack the 54.5 ms frames count as late: hold 3 (20 fps) for good (k %d, downs %llu)", s.k, (unsigned long long)s.downs);
            check(sl ? s.k == 1 && s.downs == 2 : s.k == 3 && s.downs == 0, b);
        }
        sim m = {0}; m.s.shown_slack = 60.0 / 165; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.32, 1, 3, 0);
        check(m.s.k == 2, "  the slack does not hide work: 22 ms frames still step to hold 2");
    }
    {   // A controller that raises the clock slowly (the Mac): the probe's frames at hold 1 start at 1.5 vsyncs and get 0.6% cheaper each frame, so they fit only after about 52 frames.
        // Without the ramp rule the probe fails after its 30 grace frames and 3 late ones; with it (nvn_fstep.ramp) the grace is renewed while the frames keep getting cheaper and the probe holds
        for (int ramp = 0; ramp <= 1; ramp++) {
            sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); m.slow = 1; m.s.ramp = ramp;
            int at1 = 0, first_len = -1;
            for (int i = 0; i < 400; i++) {
                double w = m.s.k == 1 ? fmax(0.6, 1.5 * pow(0.994, at1)) : 1.2;
                run(&m, 1, w, 1, 3, 0);
                if (m.s.k == 1) at1++; else if (at1 && first_len < 0) first_len = at1;
            }
            if (!ramp) {
                snprintf(b, sizeof b, "slowed, the clock rises slowly: without the ramp rule the probe fails after grace + 3 frames (%d frames at hold 1, failed %llu)", first_len, (unsigned long long)m.s.failed);
                check(first_len == FSTEP_GRACE + 3 && m.s.failed >= 1, b);
            } else {
                snprintf(b, sizeof b, "  with it the grace is renewed twice and the probe holds (k %d, probes %llu, failed %llu, grace frames %d)", m.s.k, (unsigned long long)m.s.probes, (unsigned long long)m.s.failed, m.s.ptotal);
                check(m.s.k == 1 && m.s.probes == 1 && m.s.failed == 0 && m.s.probe == 2 && m.s.trial == 0 && m.s.ptotal == 3 * FSTEP_GRACE && first_len < 0, b);
                snprintf(b, sizeof b, "  its late frames are paid back: game time %.0f against real time %.2f (debt %.2f)", m.game, m.real, m.s.debt);
                check(m.real - m.game - m.s.debt > -1.01 && m.real - m.game - m.s.debt < 1.01 && m.s.dropped == 0, b);
            }
        }
    }
    {   // The ramp rule with a cost that does not fall (1.5 flat), one that falls and then stops short of the hold (1.6 down to 1.3), and one that keeps falling but never reaches it (3.0 at 0.5% a frame):
        // the probe lasts grace + 3, two windows + 3, and FSTEP_PROBE_MAX + 3 frames
        static const char *const what[] = {"ramp rule, the cost does not fall: the probe lasts its grace + 3 late frames as before (%d frames at hold 1)",
                                           "  the cost falls, then holds at 1.3: one more window, then the probe fails (%d frames at hold 1)",
                                           "  the cost keeps falling without reaching the hold: the grace ends at FSTEP_PROBE_MAX (%d frames at hold 1, failed %llu)"};
        static const int want[] = {FSTEP_GRACE + 3, 2 * FSTEP_GRACE + 3, FSTEP_PROBE_MAX + 3};
        for (int c = 0; c < 3; c++) {
            sim m = {0}; run(&m, 60, 0.5, 1, 3, 0); run(&m, 300, 1.3, 1, 3, 0); m.slow = 1; m.s.ramp = 1;
            int at1 = 0, first_len = -1;
            for (int i = 0; i < 600 && first_len < 0; i++) {
                double w = m.s.k != 1 ? 1.2 : c == 0 ? 1.5 : c == 1 ? fmax(1.3, 1.6 * pow(0.99, at1)) : 3.0 * pow(0.995, at1);
                run(&m, 1, w, 1, 3, 0);
                if (m.s.k == 1) at1++; else if (at1 && first_len < 0) first_len = at1;
            }
            snprintf(b, sizeof b, what[c], first_len, (unsigned long long)m.s.failed);
            check(first_len == want[c] && m.s.k == 2 && m.s.failed == 1, b);
        }
    }
    // A GPU-bound stretch hold 1 cannot hold (BotW on an iPhone, 2026-11: GPU 22–24 ms at hold 2, 1.6–1.7 times its hold-1 time, and as much in each probe back to hold 1).
    // Before, a probe failed every 2–3 s for as long as the area lasted, each a stutter of 3 late frames; the measured cost at hold 1 now keeps the probes off after two
    for (int screen = 1; screen >= 0; screen--) {
        ssim x = {0}; uint64_t p = heavy_stretch(&x, screen);
        snprintf(b, sizeof b, "%sGPU-bound at 1.4 vsyncs for 60 s%s: two probes, a third 32 s on (%llu, %llu failed, k %d)", screen ? "" : "  ", screen ? " (screen verdicts)" : ", judged by cost",
                 (unsigned long long)p, (unsigned long long)x.m.s.failed, x.m.s.k);
        check(p >= 2 && p <= 3 && x.m.s.k >= 2, b);
        snprintf(b, sizeof b, "  game time %.0f against real time %.2f (debt %.2f, dropped %.0f)", x.m.game, x.m.real, x.m.s.debt, x.m.s.dropped);
        check(x.m.real - x.m.game - x.m.s.debt > -1.01 && x.m.real - x.m.game - x.m.s.debt < 1.01 && x.m.s.dropped == 0, b);
        int held; double t = recover(&x, screen, 0.55, &held);
        snprintf(b, sizeof b, "  the area gets light (0.55, 9 ms): back to hold 1 in %.0f vsyncs, and it holds", t);
        check(held && t <= 120, b);
    }
    // The heavy stretch, then a scene hold 1 can hold whose cost at the longer hold is as high: the GPU clock follows the hold (BotW on an iPhone: 14.4 ms at hold 1, about 25 at
    // hold 2, the heavy area 22–24), here 0.86 at hold 1 once the clock rose within 10 frames and 1.5 at hold 2. The cost at hold 2 does not show the change, so the hold-off of
    // the two failed probes would last until a load (c7f9e835: at hold 2 for good); the probe FSTEP_PHOLD_MAX after the last step up finds hold 1 again
    for (int screen = 1; screen >= 0; screen--) {
        ssim x = {0}; heavy_stretch(&x, screen);
        double t0 = x.m.real, t = -1; int at1 = 0;
        for (int i = 0; i < 4000 && t < 0; i++) {
            int k = x.m.s.k ? x.m.s.k : 1; at1 = k == 1 ? at1 + 1 : 0;
            step1(&x, screen, k >= 2 ? 1.5 : at1 <= 10 ? 1.5 : 0.86);
            if (x.m.s.probe == 2) t = x.m.real - t0;
        }
        for (int i = 0; i < 600; i++) { int k = x.m.s.k ? x.m.s.k : 1; at1 = k == 1 ? at1 + 1 : 0; step1(&x, screen, k >= 2 ? 1.5 : at1 <= 10 ? 1.5 : 0.86); }
        snprintf(b, sizeof b, "%sthen a scene hold 1 holds at 1.5 at hold 2 (the GPU-slowed case%s): a probe that holds after %.0f vsyncs (k %d)", screen ? "  " : "    ", screen ? "" : ", by cost", t, x.m.s.k);
        check(t >= 0 && t <= FSTEP_PHOLD_MAX + 120 && x.m.s.k == 1, b);
    }
    {   // a step the game fixes itself (BotW's cutscenes, the VFR override) is another scene: what the failed probes measured is forgotten
        ssim x = {0}; heavy_stretch(&x, 1);
        int held = x.m.s.pover >= FSTEP_OVER_N;
        run(&x.m, 1, 1.4, 1, 3, 2);
        check(held && x.m.s.pover == 0 && x.m.s.pk == 0, "  the game fixes its own step: the failed probes' measurement is forgotten");
    }
    {   // the scene gets light just after the second failed probe, when the hold-off has doubled twice: recovery does not wait it out
        ssim x = {0};
        for (int i = 0; i < 1200; i++) srun(&x, 1, 0.86, 0);
        for (int i = 0; i < 20000 && x.m.s.failed < 2; i++) srun(&x, 1, 1.4, 0);
        srun(&x, 10, 1.4, 0);
        int held; double t = recover(&x, 1, 0.55, &held);
        snprintf(b, sizeof b, "  the area gets light just after the second failed probe: hold 1 in %.0f vsyncs, and it holds", t);
        check(x.m.s.failed >= 2 && held && t <= 120, b);
    }
    {   // a GPU-bound stretch where hold 1 is only just out of reach (1.12 at hold 1, within FSTEP_OVER of it; 1.4 at the longer holds): the probes go on, but back off
        // 1 → 2 → 4 → 8 → 16 → 32 s (FSTEP_PHOLD_MAX) instead of stopping at 8 s
        ssim x = {0}; double last = 0, gaps[32]; int ng = 0; uint64_t probes = 0;
        for (int i = 0; i < 1200; i++) srun(&x, 1, 0.86, 0);
        while (x.m.real < 1200 + 9000 && ng < 32) {
            srun(&x, 1, x.m.s.k == 1 ? 1.12 : 1.4, 0);
            if (x.m.s.probes != probes) { probes = x.m.s.probes; gaps[ng++] = x.m.real - last; last = x.m.real; }
        }
        snprintf(b, sizeof b, "hold 1 just out of reach (1.12): %d probes in 150 s, %.0f, %.0f, %.0f vsyncs apart", ng, ng > 3 ? gaps[3] : 0, ng > 4 ? gaps[4] : 0, ng > 5 ? gaps[5] : 0);
        check(ng >= 6 && ng <= 8 && gaps[3] >= 480 && gaps[4] >= 960 && gaps[5] >= 1900, b);
    }
    {   // opening a menu (BotW on an iPhone): six frames shown 34 ms late at hold 1 while their work is 0.74 vsyncs. The screen's verdicts arrive 8 presents late, so the three
        // after the step up are about frames made before it: one step up, not 1 → 2 → 3
        ssim x = {0};
        for (int i = 0; i < 1200; i++) srun(&x, 1, 0.72, 0);
        srun(&x, 6, 0.74, 2.04);
        for (int i = 0; i < 12; i++) srun(&x, 1, 0.74, 0);
        snprintf(b, sizeof b, "a hitch of six late frames under budget (screen verdicts): one step up (ups %llu, k %d)", (unsigned long long)x.m.s.ups, x.m.s.k);
        check(x.m.s.ups == 1 && x.m.s.k == 2, b);
        srun(&x, 300, 0.74, 0);
        check(x.m.s.k == 1, "  and back to hold 1 by a trial");
        srun(&x, 3, 0.74, 2.04); srun(&x, 12, 0.74, 0); srun(&x, 3, 2.6, 0); srun(&x, 12, 2.6, 0);
        snprintf(b, sizeof b, "  frames that do not fit the new hold still step up again (k %d)", x.m.s.k);
        check(x.m.s.k == 3, b);
    }
    {   // Ocarina of Time's run B (oot_b): without backoff the replay gives the log's stays at hold 2 (presents 2770-2801, 2915-2976, 3084-3205, 3283-3523: 31, 61, 121 and 240,
        // within the present that starts or ends each); with it (fps_hold_backoff burst) a burst with the GPU under the late line keeps the wait at 1 s, and the one over it (1.13)
        // waits 2 s, not 4 then 8
        // With the fit by the mean (upstream 5b0f1372) a fit trial brings hold 1 back where the probes did (the scene at hold 2 costs 0.80 on average with a frame of 0.90 in
        // every 20, so its mean fits hold 1); a trial the mean started is judged by its run (nvn_fstep.tbym, tpend), so each burst within 8 s of it fails it and the waits
        // double as the probes' did: the log's stays again
        static const int log_st[4] = {31, 61, 121, 240};
        g_scr = 1;   // Ocarina of Time's present snapshots (present_snap on): the screen judges, so three late frames step up as in the logs
        int st[16], n, f2 = oot_b(0, st, &n), near = n >= 4; for (int i = 0; i < 4 && near; i++) near = st[i] >= log_st[i] - 1 && st[i] <= log_st[i] + 1;
        snprintf(b, sizeof b, "Ocarina run B, doubling: stays at hold 2 of %d, %d, %d, %d frames (the log: 31, 61, 121, 240); %d of 1,800 at hold 2", n > 0 ? st[0] : -1, n > 1 ? st[1] : -1, n > 2 ? st[2] : -1, n > 3 ? st[3] : -1, f2);
        check(near && f2 > 1000, b);
        // Bursts on their own clock (oot_bt): with backoff the four whose GPU fitted are paid back at hold 1, and only the one over the late line (1.13) steps up; before, each
        // burst stepped up and the next probe came after 1 s, switching between 60 and 30 every 1.3-2.3 s (13 step ups in 30 s), more often than doubling. The late frames at
        // hold 1 are the bursts' own (3 each, about 17 bursts): the frames late anyway, at 60 instead of before a second or more at 30
        uint64_t ud, ub; int ld, lb, fd = oot_bt(0, 1800, &ud, &ld), fb = oot_bt(1, 1800, &ub, &lb);
        snprintf(b, sizeof b, "  bursts every 1.3-2.3 s, doubling / backoff: step ups %llu / %llu, late at hold 1 %d / %d, frames at hold 2 %d / %d", (unsigned long long)ud,
                 (unsigned long long)ub, ld, lb, fd, fb);
        check(ub * 2 < ud && ub <= 4 && lb <= 3 * (1800 / 78 + 1) && fb * 4 < fd, b);
        // Over 5 minutes the bursts also land in probes' trials back to hold 1. Kept out of trials, each such burst failed the probe and doubled its wait: 41 step ups and 11,662
        // vsyncs at hold 2 of 18,000. Now the step ups are the bursts whose GPU was over the late line (1.13, every fifth: 33), and hold 2 is the second after each
        fd = oot_bt(0, 18000, &ud, &ld); fb = oot_bt(1, 18000, &ub, &lb);
        snprintf(b, sizeof b, "  5 minutes of them: step ups %llu / %llu, vsyncs at hold 2 %d / %d of 18,000", (unsigned long long)ud, (unsigned long long)ub, 2 * fd, 2 * fb);
        check(ub <= 18000 / 550 + 1 && fb * 2 * 5 < 18000, b);
        sim m = {0}; m.s.backoff = 1; for (int i = 0; i < 1200; i++) { m.s.gpu = 0.75; run(&m, 1, 0.88, 1, 3, 0); }
        check(m.s.bursts == 0 && m.s.failed == 0 && m.s.ups == 0, "  backoff changes nothing while hold 1 holds");
        // What is no short burst on the CPU side steps up as before: more than FSTEP_BURST_N late frames, the GPU over the late line, one asking for two vsyncs more, one within
        // FSTEP_RUN frames of the last burst; and a burst pays its lateness back
        m.s.gpu = 0.98; run(&m, 3, 1.4, 1, 3, 0); int one = m.s.bursts == 1 && m.s.ups == 0 && m.s.k == 1;
        m.s.gpu = 0.75; run(&m, 3, 0.88, 1, 3, 0); int paid = m.s.paid == 1 && m.s.debt < 1;   // 1.2 vsyncs behind: one step of 2
        m.s.gpu = 0.98; run(&m, 3, 1.2, 1, 3, 0); int soon = m.s.ups == 1 && m.s.bursts == 1;
        sim l = {0}; l.s.backoff = 1; for (int i = 0; i < 1200; i++) { l.s.gpu = 0.75; run(&l, 1, 0.88, 1, 3, 0); }
        l.s.gpu = 0.98; run(&l, FSTEP_BURST_N, 1.2, 1, 3, 0); int lng = l.s.ups == 0; run(&l, 1, 1.2, 1, 3, 0); lng = lng && l.s.ups == 1 && l.s.bursts == 1;
        sim g = {0}; g.s.backoff = 1; for (int i = 0; i < 1200; i++) { g.s.gpu = 0.75; run(&g, 1, 0.88, 1, 3, 0); }
        g.s.gpu = 1.13; run(&g, 3, 1.2, 1, 3, 0); int gpu = g.s.ups == 1 && !g.s.bursts;
        sim w = {0}; w.s.backoff = 1; for (int i = 0; i < 1200; i++) { w.s.gpu = 0.75; run(&w, 1, 0.88, 1, 3, 0); }
        w.s.gpu = 0.9; run(&w, 3, 2.3, 1, 3, 0); int two = w.s.ups == 1 && w.s.k == 3 && !w.s.bursts;
        check(one && paid && soon && lng && gpu && two, "  a burst is paid back at hold 1; longer, GPU-bound, larger or repeated within 30 frames steps up");
    }
    {   // Ocarina of Time's run A (oot_a): in its GPU-bound areas backoff starts no more probes and no more step ups, at 1.3 vsyncs at hold 1 and just out of reach at 1.12
        uint64_t u0, u1, p0 = oot_a(0, 1.3, &u0), p1 = oot_a(1, 1.3, &u1);
        snprintf(b, sizeof b, "Ocarina run A, GPU-bound at 1.3: probes %llu / %llu, step ups %llu / %llu (doubling / backoff)", (unsigned long long)p0, (unsigned long long)p1, (unsigned long long)u0, (unsigned long long)u1);
        check(p1 == p0 && u1 == u0 && p0 <= 4, b);
        p0 = oot_a(0, 1.12, &u0); p1 = oot_a(1, 1.12, &u1);
        snprintf(b, sizeof b, "  just out of reach at 1.12: probes %llu / %llu, step ups %llu / %llu", (unsigned long long)p0, (unsigned long long)p1, (unsigned long long)u0, (unsigned long long)u1);
        check(p1 == p0 && u1 == u0 && p0 <= 6, b);
        // A held probe's run ended by a burst, then the GPU-bound scene (oot_a_held, 8 times): the burst is paid back and the scene's own late frames step up as when doubling,
        // one frame later. With the waits after such a run capped at 2 s, each was followed by a probe into the GPU-bound scene that failed: 16 / 296 against 8 / 24
        for (int h = 0; h < 2; h++) {
            uint64_t l0, l1, b0, b1, v0 = oot_a_held(0, 8, h ? 900 : 300, &l0, &b0), v1 = oot_a_held(1, 8, h ? 900 : 300, &l1, &b1);
            snprintf(b, sizeof b, "  a held probe's run ended by a burst, then %d s GPU-bound (x8): step ups %llu / %llu, late at hold 1 %llu / %llu, bursts %llu", h ? 15 : 5,
                     (unsigned long long)v0, (unsigned long long)v1, (unsigned long long)l0, (unsigned long long)l1, (unsigned long long)b1);
            check(b0 == 0 && b1 == 8 && v1 <= v0 && l1 <= l0 + 8, b);
        }
        double a0 = oot_edge(0, &u0), a1 = oot_edge(1, &u1);
        snprintf(b, sizeof b, "  at the edge (0.95, a CPU burst every 2.5 s at hold 1): %.0f%% / %.0f%% of the time at hold 2, %llu / %llu step ups a minute", 100 * a0, 100 * a1, (unsigned long long)u0, (unsigned long long)u1);
        check(a1 < a0 && u1 <= u0, b);   // the bursts are paid back at hold 1: more of the minute at 60, and no more steps between 60 and 30
    }
    {   // Ocarina of Time's trip out of the app (oot_trip): today the frame across the stay is late and owes 15 vsyncs (the cap), and with the frames either side three late frames
        // step up; with fps_resume it is on time and owes nothing, and the late frames either side of it (the one after within the 30 of the grace) are paid back without a step up:
        // the payback is their own lateness, 41.3 and 93.2 ms and ten of 26 ms against 16.7 each, nothing for the stay
        uint64_t p0, p1; double d0, d1; uint64_t u0 = oot_trip(0, 10, &p0, &d0), u1 = oot_trip(1, 10, &p1, &d1);
        const double v = 1000.0 / 60, own = (41.3 / v - 1) + (93.2 / v - 1) + 10 * 0.57;
        snprintf(b, sizeof b, "Ocarina's trip out of the app, today: %llu step up, %llu vsyncs paid back, %.0f dropped", (unsigned long long)u0, (unsigned long long)p0, d0);
        check(u0 == 1 && p0 >= 15 && d0 > 2000, b);
        snprintf(b, sizeof b, "  with fps_resume: %llu step ups, %llu paid back (the frames' own lateness %.1f), %.0f dropped", (unsigned long long)u1, (unsigned long long)p1, own, d1);
        check(u1 == 0 && p1 + 1 > own - 1 && p1 <= own + 1 && d1 == 0, b);
        uint64_t u3 = oot_trip(1, 40, &p1, &d1);
        snprintf(b, sizeof b, "  GPU frames of 26 ms past the 30 frames of grace still step up (%llu)", (unsigned long long)u3);
        check(u3 == 1, b);
        sim m = {0}; run(&m, 600, 0.5, 1, 3, 0); m.s.away = 1; run(&m, 1, 0.5, 1, 3, 0);
        check(m.s.away == 0 && m.s.rgrace == FSTEP_GRACE, "  the mark holds for one call");
        double cr = m.s.crun; m.s.away = 1; m.next = nvn_fstep_next(&m.s, 2400, 2400, 1, 3, 0, 0);
        check(m.s.crun == cr && m.s.ups == 0 && m.s.debt < 1, "  the frame across the stay is no cost the scene has, and no debt");
        g_scr = 0;
        // A fit trial in progress at the stay: the grace after it does not let it hold. Before, its countdown ran through the grace's late frames, the trial ended as held (the
        // wait back to 1 s), and the step up after the grace was no failed trial
        sim t = {0}; run(&t, 600, 0.5, 1, 3, 0); hitch(&t);
        int k2 = t.s.k; for (int i = 0; i < 200 && !t.s.trial; i++) run(&t, 1, 0.5, 1, 3, 0);
        int tr = t.s.trial && t.s.k == 1; run(&t, 5, 0.5, 1, 3, 0);
        t.s.away = 1; t.next = nvn_fstep_next(&t.s, 2400, 2400, 1, 3, 0, 0);
        run(&t, FSTEP_GRACE, 1.6, 1, 3, 0);
        int during = t.s.trial > 0 && !t.s.failed && t.s.ups == 1; run(&t, 3, 1.6, 1, 3, 0);
        snprintf(b, sizeof b, "  a fit trial across a stay is judged after the grace: failed %llu, the wait %.0f vsyncs", (unsigned long long)t.s.failed, t.s.hold);
        check(k2 == 2 && tr && during && t.s.failed == 1 && t.s.hold == 2 * FSTEP_HOLD0 && t.s.ups == 2, b);
    }
    lockstep_cases();
    {   // The state page's unit (+0x38, FSTEP_UNIT_OFF): 120 for a FRAME_STEP_120 stub, else vsyncs
        _Alignas(8) uint8_t page[64] = {0}; nvn_fstep_target_put(page, 60);
        check(!nvn_fstep_t120(page) && !nvn_fstep_t120(NULL) && nvn_fstep_target(page) == 60, "a page in vsyncs (+0x38 0) is not in 1/120 s ticks");
        uint32_t unit = 120; memcpy(page + FSTEP_UNIT_OFF, &unit, 4);
        check(nvn_fstep_t120(page), "  a page whose unit is 120 counts in ticks of 1/120 s");
    }
    {   // 40 fps (upstream 5fc927d5e): kmin 3, kmax 4 with Hold frames on (hle_nvn.c fstep_kmax). Frames that fit hold 3 ticks (25 ms) and step 3: game time = real time
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2;
        run(&m, 600, 2.0, 3, 4, 0);
        snprintf(b, sizeof b, "40 fps: 16.7 ms frames hold 3 ticks and step 3, game time %.0f = real time %.0f ticks (k %d, ups %llu)", m.game, m.real, m.s.k, (unsigned long long)m.s.ups);
        check(m.s.k == 3 && m.next == 3 && m.s.ups == 0 && m.s.paid == 0 && m.game == m.real, b);
        int seen[8] = {0}; double real0 = m.real, game0 = m.game;
        for (int i = 0; i < 600; i++) { run(&m, 1, 3.6, 3, 4, 0); seen[m.s.k]++; }   // 30 ms frames: 40 does not hold
        snprintf(b, sizeof b, "  30 ms frames: to 30 (4 ticks), never 5 or 6 (k %d: 3 %d / 4 %d / 5 %d / 6 %d frames)", m.s.k, seen[3], seen[4], seen[5], seen[6]);
        check(m.s.k == 4 && !seen[5] && !seen[6] && seen[3] < 20, b);
        snprintf(b, sizeof b, "  game time %.1f against real time %.1f ticks (debt %.2f)", m.game - game0, m.real - real0, m.s.debt);
        check(fabs((m.real - real0) - (m.game - game0) - m.s.debt) < 2.01 && m.s.debt < 2.01, b);
        run(&m, 1200, 2.0, 3, 4, 0);
        snprintf(b, sizeof b, "  frames that fit 3 ticks again: a trial back to 40 holds (k %d, downs %llu)", m.s.k, (unsigned long long)m.s.downs);
        check(m.s.k == 3 && m.s.downs >= 1, b);
        uint64_t paid = m.s.paid; real0 = m.real; game0 = m.game;
        m.real += 12; m.game += m.next; m.next = nvn_fstep_next(&m.s, 12, 12, 3, 4, 0, 0);   // one 100 ms hitch
        run(&m, 60, 2.0, 3, 4, 0);
        snprintf(b, sizeof b, "  a 100 ms hitch: %llu ticks paid back one a frame (steps of 4), hold stays 3; game time %.0f = real time %.0f", (unsigned long long)(m.s.paid - paid), m.game - game0, m.real - real0);
        check(m.s.k == 3 && m.s.paid - paid == 9 && m.game - game0 == m.real - real0, b);
        sim f = {0}; f.s.t120 = 1; f.s.per_vsync = 2;   // Hold frames off (Ocarina of Time's default, D9): a fixed 40, late frames paid back
        run(&f, 300, 2.0, 3, 3, 0); run(&f, 300, 3.4, 3, 3, 0);
        snprintf(b, sizeof b, "  Hold frames off (kmax 3): 28 ms frames stay at hold 3, the lateness paid back (paid %llu, k %d)", (unsigned long long)f.s.paid, f.s.k);
        check(f.s.k == 3 && f.s.ups == 0 && f.s.paid > 100 && fabs(f.real - f.game - f.s.debt) < 1e-9 + f.s.dropped, b);
    }
    {   // 60 and 30 in ticks (the lockstep above in short): holds stay whole vsyncs, even ticks
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2; int odd = 0;
        for (int i = 0; i < 600; i++) { run(&m, 1, i < 120 ? 1.0 : 2.6, 2, 6, 0); odd += m.s.k % 2; }   // 21.7 ms frames at a 60 cap
        snprintf(b, sizeof b, "ticks at 60: 21.7 ms frames step to 4 ticks (30 fps), not 3 (k %d, odd holds %d)", m.s.k, odd);
        check(m.s.k == 4 && !odd, b);
        for (int i = 0; i < 300; i++) { run(&m, 1, 4.6, 2, 6, 0); odd += m.s.k % 2; }
        snprintf(b, sizeof b, "  38 ms frames: 6 ticks (20 fps), not 5 (k %d, odd holds %d)", m.s.k, odd);
        check(m.s.k == 6 && !odd, b);
        for (int i = 0; i < 2400; i++) { run(&m, 1, 1.0, 2, 6, 0); odd += m.s.k % 2; }
        snprintf(b, sizeof b, "  cheap frames again: back down by whole vsyncs to 2 ticks (k %d, odd holds %d)", m.s.k, odd);
        check(m.s.k == 2 && !odd, b);
        sim s = {0}; s.s.t120 = 1; s.s.per_vsync = 2; run(&s, 60, 1.0, 2, 6, 0);
        s.real += 60; s.game += s.next; s.next = nvn_fstep_next(&s.s, 60, 60, 2, 6, 0, 0);   // a 0.5 s stall: debt capped at 30 ticks (0.25 s)
        run(&s, 60, 1.0, 2, 6, 0);
        snprintf(b, sizeof b, "  0.5 s stall: 15 steps of 2 ticks paid back, %.0f ticks dropped (as 15 vsyncs, 29 dropped... in vsyncs) (paid %llu)", s.s.dropped, (unsigned long long)s.s.paid);
        check(s.s.paid == 15 && s.real - s.game == s.s.dropped && s.s.k == 2, b);
    }
    {   // Cap changes in ticks: 40 → 30 → 40 (a probe at once) → 60 → 40
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2;
        run(&m, 300, 1.5, 3, 4, 0); int k40 = m.s.k;
        run(&m, 1, 1.5, 4, 4, 0); int k30 = m.s.k;
        run(&m, 300, 1.5, 4, 4, 0);
        run(&m, 1, 1.5, 3, 4, 0); int k40b = m.s.k, probe = m.s.probe;
        run(&m, 300, 1.5, 3, 4, 0);
        run(&m, 1, 1.5, 2, 6, 0); int k60 = m.s.k;
        run(&m, 300, 1.5, 2, 6, 0);
        run(&m, 1, 1.5, 3, 4, 0); int k40c = m.s.k;
        snprintf(b, sizeof b, "cap changes in ticks (40 → 30 → 40 → 60 → 40): holds %d → %d → %d (probe %d) → %d → %d", k40, k30, k40b, probe, k60, k40c);
        check(k40 == 3 && k30 == 4 && k40b == 3 && probe == 1 && k60 == 2 && k40c == 3 && m.s.ups == 0, b);
        check(m.s.cref_at[3] >= 0 && m.s.ckmin == 3, "  each kmin keeps its own slot (2, 3 and 4 ticks)");
    }
    {   // The GPU reference: a slot for each kmin up to 4 ticks, ratios for each hold up to 6
        nvn_fgpu g = {0}; nvn_fstep at = {0}; at.t120 = 1; at.k = 4;
        for (int i = 0; i < 40; i++) nvn_fstep_gpu_slowed(&g, 1.0, &at, 4);
        check(g.ref_at[4] > 0.99 && g.ref_at[4] < 1.01, "GPU reference at kmin 4 ticks is kept (30 fps in ticks)");
        nvn_fgpu h = {0}; nvn_fstep s = {0}; s.t120 = 1; s.k = 3;
        for (int i = 0; i < 40; i++) nvn_fstep_gpu_slowed(&h, 2.0, &s, 3);
        s.k = 4; int sl = 0; for (int i = 0; i < 40; i++) sl = nvn_fstep_gpu_slowed(&h, 3.4, &s, 3);
        check(h.q == 1 && sl == FSTEP_FIT_WIDE * 0 + (3.4 > FSTEP_FIT * (FSTEP_FIT_WIDE ? 3 : 3)), "  at 40, hold 4: the GPU's fit is against 3 ticks (one tick down)");
    }
    {   // The heat ladder's measures in ticks at 40: "not holding" past 3 ticks and the late margin; "60 would fit" against 2 ticks
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2; run(&m, 120, 1.6, 3, 3, 0);
        check(nvn_fstep_nothold(&m.s, 3, 3.0, 2.0, 1.0, 0) == 0 && nvn_fstep_nothold(&m.s, 3, 3.3, 3.3, 3.2, 0) == 1 && nvn_fstep_nothold(&m.s, 3, 3.15, 2.0, 1.0, 0) == 0,
              "40 fps: a frame of 3 ticks holds, one 0.3 late with its GPU does not, 0.15 late is within the margin (0.2 ticks)");
        check(nvn_fstep_fit60(&m.s, 2) && !nvn_fstep_fit60(&m.s, 1), "  frames of 1.6 ticks at 40: 60 would fit (0.85 of 2 ticks), not 120");
    }
    {   // The long-frame log (nvn_lf_long): 60 fps at 16.7 ms frames with 10 ms of GPU work, then a step up to hold 2. Judged by the running mean alone (held 0, as before the
        // hold was passed) the first frames of 33.3 ms read as long until the mean caught up; judged against their hold none does, and a frame past the hold still counts
        const double v = 1000.0 / 60;
        int alone = 0, held = 0;
        nvn_lfmean a = {16.7, 8}, h = {16.7, 8};
        for (int i = 0; i < 120; i++) { alone += nvn_lf_long(&a, v, 10, 0); held += nvn_lf_long(&h, v, 10, 0); }
        check(!alone && !held, "long frames: none at a steady 16.7 ms");
        int first = alone;
        for (int i = 0; i < 30; i++) { alone += nvn_lf_long(&a, 2 * v + (i % 3 - 1) * 1.5, 10, 0); held += nvn_lf_long(&h, 2 * v + (i % 3 - 1) * 1.5, 10, 2 * v); }
        snprintf(b, sizeof b, "  a step to hold 2: %d frames of 31.8-34.8 ms long by the mean alone, %d against their hold", alone - first, held);
        check(alone - first >= 7 && alone - first <= 10 && held == 0, b);
        nvn_lfmean s = {16.7, 8};
        for (int i = 0; i < 120; i++) nvn_lf_long(&s, v, 10, 0);
        for (int i = 0; i < 3; i++) nvn_lf_long(&s, 2 * v, 10, 2 * v);
        check(nvn_lf_long(&s, 45, 10, 2 * v), "  a 45 ms frame at hold 2 (33.3 ms) is long: past its hold by more than the slack");
        check(!nvn_lf_long(&s, 40, 10, 2 * v), "  a 40 ms frame at hold 2 is not: within the slack of 1.25 holds");
        check(!nvn_lf_long(&s, 2 * v, 25, 2 * v), "  25 ms of GPU work at hold 2 is not long: it fits the hold");
        check(nvn_lf_long(&s, 2 * v, 40, 2 * v), "  40 ms of GPU work at hold 2 is");
        nvn_lfmean o = {16.7, 8};
        for (int i = 0; i < 120; i++) nvn_lf_long(&o, v, 10, 0);
        check(nvn_lf_long(&o, 25, 10, 0) && nvn_lf_long(&o, v, 18, 0), "  at hold 1 a 25 ms frame and 18 ms of GPU work are long, as before");
    }
    // Probes the CPU failed and ratios that go stale (upstream NXNative 5a855a5d5, issue #3083; nvn_fstep.h FSTEP_SLOW_*). Upstream's cases with NX 18's waits: the re-check where
    // the ratio says kmin does not fit is NX 18's probe by the reference FSTEP_PHOLD_MAX (32 s) after the last step up, where upstream's comes after 16 s doubled up to 120 s
    {   // 120 fps, Apple's GPU governor at a fixed busy share: GPU 0.83 ticks at hold 1, then a load where hold 1 takes 1.25 and the governor keeps hold 2 at 1.55 (78% busy) during
        // the load and after it. The load's two failed probes give hold 2 the ratio 1.24, which calls the light scene after it not fitting: the re-check finds hold 1, and once it
        // has held 8 s the ratio is cleared, so a second hitch comes back by the reference's probe within a second or two
        sim m = {0}; m.s.per_vsync = 2; m.s.no_payback = 1; nvn_fgpu g = {0};
        int at1_after = 0, trap = 0, seen = 0, cleared = 0, at2_second = 0;
        for (int i = 0; i < 9000; i++) {
            int k = m.s.k ? m.s.k : 1;
            double gt = i < 600 ? 0.83 : i < 1500 ? (k == 1 ? 1.25 : 1.55) : i >= 6000 && i < 6005 ? 1.6 : (k == 1 ? 0.83 : 1.55);
            if (g.ratio_n[1][2] >= FSTEP_GPU_FAILS) seen = 1;
            if (seen && i >= 1500 && i < 6000 && g.ratio_n[1][2] == 0) cleared = 1;
            if (i >= 1500 && i < 6000) { at1_after += k == 1; if (k > 1 && !at1_after) trap++; }
            if (i >= 6005) at2_second += k > 1;
            gpu_frame_at(&m, &g, gt, gt, 1, 2);
        }
        snprintf(b, sizeof b, "120 fps, GPU at a fixed busy share (#3083): hold 2 for %d frames after the load, %d of 4500 at 120, ratio cleared %d, 2nd hitch %d frames at 60",
                 trap, at1_after, cleared, at2_second);
        check(seen && cleared && m.s.k == 1 && trap <= FSTEP_PHOLD_MAX * 2 && at2_second <= 200, b);
    }
    for (int t120 = 0; t120 <= 1; t120++) {   // the same at 60 fps, in vsyncs and in ticks: 1.20 at hold 1 in the load, then 0.80, the governor keeping hold 2 at 1.55
        sim m = {0}; m.s.t120 = t120; m.s.per_vsync = t120 ? 2 : 1; nvn_fgpu g = {0};
        const int u = t120 ? 2 : 1, kmin = u, kmax = 3 * u;
        int at_kmin = 0, seen = 0, cleared = 0;
        for (int i = 0; i < 6600; i++) {
            int k = m.s.k ? m.s.k : kmin;
            double gt = (i < 600 ? 0.80 : i < 1600 ? (k == kmin ? 1.20 : 1.55) : (k == kmin ? 0.80 : 1.55)) * u;
            if (g.ratio_n[kmin][2 * u] >= FSTEP_GPU_FAILS) seen = 1;
            if (seen && i >= 1600 && g.ratio_n[kmin][2 * u] == 0) cleared = 1;
            if (i >= 1600) at_kmin += k == kmin;
            gpu_frame_at(&m, &g, gt, gt, kmin, kmax);
        }
        snprintf(b, sizeof b, "  60 fps (%s): back to hold %d (%d of 5000 frames there, ratio cleared %d)", t120 ? "ticks" : "vsyncs", kmin, at_kmin, cleared);
        check(seen && cleared && m.s.k == kmin && at_kmin >= 5000 - (int)FSTEP_PHOLD_MAX - 300 && fabs(m.real - m.game - m.s.debt) < 2.01, b);
    }
    {   // Ocarina of Time on an M5 Max at 60 fps in ticks (#3083): a CPU spike fails the probes while their GPU (1.40 ticks) fits hold 2: no ratio, and once the spike ends hold 2
        // comes back while the governor keeps hold 4 at 3.0 ticks (over the 1.35 × 2 the poisoned ratio called not fitting). NX 18's hold-off of probes over budget (the CPU's
        // 2.7 ticks at hold 2 in both, over 1.15 × 2) keeps the next probe up to FSTEP_PHOLD_MAX after the last step up (upstream: 2,700 frames or more at hold 2)
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2; nvn_fgpu g = {0};
        int at2_after = 0, max_rn = 0, cpu_failed = 0; uint64_t f_during = 0;
        for (int i = 0; i < 4200; i++) {
            int k = m.s.k ? m.s.k : 2;
            double gt = i < 600 ? 1.0 : k == 2 ? 1.40 : i < 1200 ? 2.0 : 3.0;
            double w = i >= 600 && i < 1200 ? 2.7 : gt;
            gpu_frame_at(&m, &g, gt, w, 2, 6);
            if (g.ratio_n[2][4] > max_rn) max_rn = g.ratio_n[2][4];
            cpu_failed |= g.cpu_fail;
            if (i == 1199) f_during = m.s.failed;
            if (i >= 1200) at2_after += k == 2;
        }
        snprintf(b, sizeof b, "probes the CPU failed (OoT, M5 Max, ticks): %llu failed, no ratio (%d), hold 2 again (%d of 3000 frames)", (unsigned long long)f_during, max_rn, at2_after);
        check(f_during >= 2 && cpu_failed && max_rn == 0 && g.ratio_at[2][4] == 0 && m.s.k == 2 && at2_after >= 3000 - (int)(FSTEP_PHOLD_MAX * 2 / 4) - 60, b);
    }
    {   // the CPU needs hold 4 for good (2.7 ticks) while the GPU fits hold 2 (1.3; 2.8 at hold 4): no ratio, and the probes back off to one each FSTEP_PHOLD_MAX (NX 18's
        // doubling hold-off of failed probes over budget; upstream's uhold, 60 s)
        sim m = {0}; m.s.t120 = 1; m.s.per_vsync = 2; nvn_fgpu g = {0};
        uint64_t p = 0; double last = 0, gap = 1e9; int late_probes = 0;
        for (int i = 0; i < 24000; i++) {
            int k = m.s.k ? m.s.k : 2;
            double gt = i < 600 ? 1.0 : k == 2 ? 1.3 : 2.8, w = i < 600 ? 1.0 : fmax(gt, 2.7);
            gpu_frame_at(&m, &g, gt, w, 2, 6);
            if (m.s.probes != p) { p = m.s.probes; if (m.real >= 12000 * 4) { late_probes++; if (last) gap = fmin(gap, m.real - last); } last = m.real; }
        }
        snprintf(b, sizeof b, "  the CPU needs hold 4 for good: no ratio (%d), probes %.0f s apart at least (%d in the last half)", g.ratio_n[2][4], gap / 120, late_probes);
        check(m.s.k == 4 && g.ratio_n[2][4] == 0 && late_probes >= 2 && gap >= FSTEP_PHOLD_MAX * 2, b);
    }
    {   // a scene the GPU cannot hold at hold 1 (1.25 there, 1.55 at hold 2): the ratio stays as its two probes gave it, and the re-checks come one each FSTEP_PHOLD_MAX
        sim m = {0}; nvn_fgpu g = {0}; uint64_t p = 0; double last = 0, gap = 1e9; int late_probes = 0; double r2 = 0;
        for (int i = 0; i < 36000; i++) {
            int k = m.s.k ? m.s.k : 1;
            double gt = i < 600 ? 0.80 : k == 1 ? 1.25 : 1.55;
            gpu_frame_at(&m, &g, gt, gt, 1, 3);
            if (!r2 && g.ratio_n[1][2] >= FSTEP_GPU_FAILS) r2 = g.ratio_at[1][2];
            if (m.s.probes != p) { p = m.s.probes; if (m.real >= 18000 * 2) { late_probes++; if (last) gap = fmin(gap, m.real - last); } last = m.real; }
        }
        snprintf(b, sizeof b, "  hold 1 does not fit: ratio %.2f kept (%d probes), re-checks %.0f s apart at least (%d in the last half)", g.ratio_at[1][2], g.ratio_n[1][2], gap / 60, late_probes);
        check(m.s.k == 2 && g.ratio_n[1][2] == FSTEP_GPU_FAILS && g.ratio_at[1][2] == r2 && late_probes >= 2 && gap >= FSTEP_PHOLD_MAX, b);
    }
    {   // a light menu (a fit trial to hold 1) does not clear the ratio, nor a re-check whose run at hold 1 ends within 8 s
        sim m = {0}; nvn_fgpu g = {0};
        for (int i = 0; i < 1600; i++) { int k = m.s.k ? m.s.k : 1; double gt = i < 600 ? 0.80 : k == 1 ? 1.25 : 1.55; gpu_frame_at(&m, &g, gt, gt, 1, 3); }
        double r0 = g.ratio_at[1][2]; int n0 = g.ratio_n[1][2];
        for (int i = 0; i < 700; i++) gpu_frame_at(&m, &g, 0.40, 0.40, 1, 3);
        int menu = n0 >= FSTEP_GPU_FAILS && m.s.k == 1 && g.ratio_n[1][2] == n0 && g.ratio_at[1][2] == r0;
        for (int i = 0; i < 30; i++) gpu_frame_at(&m, &g, 1.55, 1.55, 1, 3);
        int in_p2 = 0, p2_frames = 0; uint64_t f0 = m.s.failed;
        for (int i = 0; i < 6000 && m.s.failed == f0; i++) {
            int k = m.s.k ? m.s.k : 1;
            if (m.s.probe == 2) { in_p2 = 1; p2_frames++; }
            double gt = k > 1 ? 1.55 : in_p2 && p2_frames >= 120 ? 1.40 : 0.80;
            gpu_frame_at(&m, &g, gt, gt, 1, 3);
        }
        snprintf(b, sizeof b, "  a menu keeps the ratio (%d); a re-check held under 8 s keeps it (%d) and counts as failed (%llu)", menu, g.ratio_n[1][2] == n0, (unsigned long long)(m.s.failed - f0));
        check(menu && in_p2 && g.ratio_n[1][2] == n0 && g.ratio_at[1][2] == r0 && m.s.failed == f0 + 1, b);
    }
    {   // the advice itself: a probe the CPU failed marks the next ones (BACKOFF); where the ratio says kmin does not fit, the re-check (RETRY) only FSTEP_PHOLD_MAX after the step up
        nvn_fgpu g = {0}; nvn_fstep s = {0}; s.k = 1;
        for (int i = 0; i < 40; i++) nvn_fstep_gpu_slowed(&g, 0.5, &s, 1);
        s.k = 2; int a0 = 0; for (int i = 0; i < 40; i++) a0 = nvn_fstep_gpu_slowed(&g, 1.2, &s, 1);
        s.k = 1; s.probe = 1; s.grace = 0; for (int i = 0; i < 10; i++) nvn_fstep_gpu_slowed(&g, 0.9, &s, 1);
        s.k = 2; s.probe = 0; int a1 = 0; for (int i = 0; i < 40; i++) a1 = nvn_fstep_gpu_slowed(&g, 1.2, &s, 1);
        snprintf(b, sizeof b, "  advice: %d by the reference, %d after a probe whose GPU fit hold 1 (no ratio: %d)", a0, a1, g.ratio_n[1][2]);
        check(a0 == FSTEP_SLOW_FAST && a1 == FSTEP_SLOW_BACKOFF && g.cpu_fail && g.ratio_n[1][2] == 0, b);
        nvn_fgpu r = {0}; nvn_fstep q = {0}; q.k = 1;
        for (int i = 0; i < 40; i++) nvn_fstep_gpu_slowed(&r, 0.5, &q, 1);
        for (int n = 0; n < FSTEP_GPU_FAILS; n++) {
            q.k = 2; q.probe = 0; for (int i = 0; i < 40; i++) nvn_fstep_gpu_slowed(&r, 1.5, &q, 1);
            q.k = 1; q.probe = 1; q.grace = 0; for (int i = 0; i < 10; i++) nvn_fstep_gpu_slowed(&r, 1.4, &q, 1);
            q.k = 2; q.probe = 0;
        }
        int b0 = 0; for (int i = 0; i < 40; i++) b0 = nvn_fstep_gpu_slowed(&r, 1.5, &q, 1);
        q.since = FSTEP_PHOLD_MAX; int b1 = nvn_fstep_gpu_slowed(&r, 1.5, &q, 1);
        snprintf(b, sizeof b, "  ratio %.2f (%d probes): advice %d at once, %d after 32 s (the re-check)", r.ratio_at[1][2], r.ratio_n[1][2], b0, b1);
        check(r.ratio_n[1][2] == FSTEP_GPU_FAILS && b0 == FSTEP_SLOW_NONE && b1 == FSTEP_SLOW_RETRY, b);
        r.noretry = 1; check(nvn_fstep_gpu_slowed(&r, 1.5, &q, 1) == FSTEP_SLOW_NONE, "  DM_FSTEP_GPU_RETRY=0 (noretry): no re-check");
    }
    {   // the screen's verdict after a hold change (upstream 606b8eda4): the 8 presents read back are the old hold's frames, on time until P → P + 1 reaches the screen
        nvn_fstep_screen sc = {0};
        nvn_fstep_screen_note_hold(&sc, 1, 10);
        nvn_fstep_screen_note_hold(&sc, 2, 100);   // stepped up to hold 2 at present 100
        int pre = nvn_fstep_screen_verdict(&sc, 99, 40.0, 33.3, 0), dropped = nvn_fstep_screen_verdict(&sc, 100, -1, 33.3, 0);
        int after = nvn_fstep_screen_verdict(&sc, 101, 50.0, 33.3, 0), ok = nvn_fstep_screen_verdict(&sc, 102, 34.0, 33.3, 0), none = nvn_fstep_screen_verdict(&sc, 103, 0, 33.3, 0);
        snprintf(b, sizeof b, "  screen verdicts: %d before the change, %d dropped at it, %d late after it, %d on time, %d no reading", pre, dropped, after, ok, none);
        check(pre == 1 && dropped == 1 && after == 2 && ok == 1 && none == 0, b);
        nvn_fstep_screen_note_hold(&sc, 2, 200);   // the same hold: nothing changes
        int late12 = 0; for (int i = 0; i < 16; i++) late12 = nvn_fstep_screen_verdict(&sc, 104 + i, 34.0, 33.3, i % 4 != 0);
        snprintf(b, sizeof b, "  12 of 16 frames started late: verdict %d (k_at %llu)", late12, (unsigned long long)sc.k_at);
        check(late12 == 2 && sc.k_at == 100, b);
        nvn_fstep_screen_note_hold(&sc, 3, 300);
        check(sc.slow_bits == 0 && nvn_fstep_screen_verdict(&sc, 290, -1, 50.0, 1) == 1, "  a new hold clears the late frames and covers its own 8 presents back");
    }
    {   // a failed probe steps up at most back to where it started (upstream 606b8eda4): hold 2 at a 30 fps cap, the cap rises to 60 (a probe at once from 2 to 1), and its
        // frames cost 2.6 vsyncs on the clocks the longer hold left: the step up goes back to 2, not on to 3
        sim m = {0};
        for (int i = 0; i < 600; i++) run(&m, 1, 1.5, 2, 2, 0);
        int k30 = m.s.k; uint64_t u0 = m.s.ups; int first = 0;
        for (int i = 0; i < 400 && !first; i++) { run(&m, 1, 2.6, 1, 3, 0); if (m.s.ups > u0) first = m.s.k; }
        snprintf(b, sizeof b, "  failed cap probe: hold %d at 30, %d probe(s), first step up to %d", k30, (int)m.s.probes, first);
        check(k30 == 2 && m.s.probes >= 1 && first == 2 && m.s.pfk == 0, b);
        uint64_t u1 = m.s.ups; int second = 0;
        for (int i = 0; i < 400 && !second; i++) { run(&m, 1, 2.6, 1, 3, 0); if (m.s.ups > u1) second = m.s.k; }
        snprintf(b, sizeof b, "  still late at hold 2: the next step up goes to %d", second);
        check(second == 3, b);
    }
    printf("== %d checks, %d failed ==\n", checks, fail);
    return fail != 0;
}
