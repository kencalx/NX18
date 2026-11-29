// Frame history sleeps woken by the frame's hand-on (hle_thread.c dm_vihist_note, dm_vihist_publish, vihist_sleep; DM_VI_HISTORY_WAKE; NX18-X2.0 s1-ghidra-2026-11-29.md E4) on
// real threads and the real clock. A guest thread does what Luigi's Mansion 3's render thread does before each present (main+0xb7a4f0..+0xb7a544, build 79e5950f): it reads the frame
// history, finds its newest frame queued (hle_vi.c notes the present queue's handed-on count and that frame's ticket), then SleepThread(16,666,667 ns) through the gate's entry and exit
// as an SVC does; another thread hands presents on as nvn_mtl.m does (the count stored under its lock, then dm_vihist_publish). Checked:
//  1. the switch: unset or 1 on, 0 off;
//  2. a frame that is handed on 1-4 ms into the sleep ends it there; =0 (the negative control of the switch) sleeps the whole vsync, as before;
//  3. a frame never handed on: the sleep's whole time, slept out;
//  4. what is no history sleep sleeps as before: another SVC between, a sleep under 5 ms, a sleep begun 2 ms after the read, a frame already handed on at the read;
//  5. no lost wakeup: 2,000 rounds whose hand-on lands 0-40 µs after the sleep begins or as it begins, each sleep 16.67 ms, its first step 12.5 ms: none found the frame handed on only at
//     a timer with its wait begun before the store and the wake made well before that timer;
//  6. the detector's negative control: the count moved with its publish left out is found at a timer and caught by the same check, so 5 can see a lost wakeup (half of 20
//     at least: on a machine at load 200 the presenter thread itself ran 12 ms late, past the sleep's first timer, in up to half of the rounds);
//  7. the threads line names the frame history sleeps only once there were some.
// Prints the numbers; the bounds are loose enough for a loaded machine
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static __thread uint64_t t_wait_start, t_wait_step;   // the sleep's last wait on the word: when it began and its timer (EP_TEST_WAIT)
#define EP_TEST_WAIT(start, step) (t_wait_start = (start), t_wait_step = (step))
#include "../hle_thread.c"

static _Alignas(128) _Atomic uint64_t done;   // nvn_mtl.m g_pq_done: the presents the present queue has handed on
static int list_newest(uint64_t ticket) { if (atomic_load(&done) >= ticket) return 2; dm_vihist_note((const volatile uint64_t *)&done, ticket); return 1; }   // hle_vi.c h_vi_FrameHist's note
static _Atomic int no_publish;   // the detector's negative control: the store without its wake
static void hand_on(uint64_t t) { atomic_store(&done, t); if (!atomic_load(&no_publish)) dm_vihist_publish((const volatile uint64_t *)&done); }
static void gate_svc(int num, uint64_t x0, uint64_t x1) { uint64_t r[32] = {x0, x1}; thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }   // hle.c gate_dispatch around an SVC
static void gate_sleep(int64_t ns) { gate_svc(0x0B, (uint64_t)ns, 0); }
static void gate_other(void) { gate_svc(0x0C, 0, H_CUR_THREAD); }   // GetThreadPriority: some other SVC
static void vh_set(const char *v) { if (v) setenv("DM_VI_HISTORY_WAKE", v, 1); else unsetenv("DM_VI_HISTORY_WAKE"); g_vh_mode = -1; }
static void busy_until(uint64_t t) { while (now_ns() < t) { } }
#define VSYNC 16666667ll

static _Atomic uint64_t pub_at, pub_ns, pub_store, pub_t; static _Atomic int pub_go, quit;
static void *presenter(void *a) {
    (void)a; int seen = 0; pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        while (atomic_load(&pub_go) == seen && !atomic_load(&quit)) { }
        if (atomic_load(&quit)) return NULL;
        seen = atomic_load(&pub_go);
        busy_until(atomic_load(&pub_at)); uint64_t ts = now_ns(); hand_on(atomic_load(&pub_t)); atomic_store(&pub_store, ts); atomic_store(&pub_ns, now_ns());
    }
}
static void arm(uint64_t at, uint64_t t) { atomic_store(&pub_ns, 0); atomic_store(&pub_t, t); atomic_store(&pub_at, at); atomic_fetch_add(&pub_go, 1); }
static uint64_t handed(void) { uint64_t t; while (!(t = atomic_load(&pub_ns))) { } return t; }
static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }
static uint64_t g_next = 1;   // the next ticket
// One read and sleep: the frame handed on hand_after ns after the read (0: never, handed on after the sleep); its length in ns
static uint64_t one_sleep(int64_t ns, uint64_t hand_after, int svc_between, uint64_t gap) {
    uint64_t tk = ++g_next; gate_other();
    int st = list_newest(tk); assert(st == 1);
    uint64_t t0 = now_ns();
    if (hand_after) arm(t0 + hand_after, tk);
    if (svc_between) gate_other();
    if (gap) busy_until(t0 + gap);
    uint64_t s0 = now_ns(); gate_sleep(ns); uint64_t d = now_ns() - s0;
    if (hand_after) (void)handed(); else hand_on(tk);
    return d;
}

int main(void) {
    alarm(240);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    pthread_t pt; assert(!pthread_create(&pt, 0, presenter, 0));
    char line[4096];
    thr_t *me = pthread_getspecific(g_keythr); assert(me);

    // 1. the switch
    vh_set(NULL); assert(vh_mode() == 1);
    vh_set("1"); assert(vh_mode() == 1);
    vh_set("0"); assert(vh_mode() == 0);
    puts("PASS: DM_VI_HISTORY_WAKE unset or 1 is on, 0 off");
    dm_wake_stats(line, sizeof line, 1); dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "frame history sleeps"));   // 7, first half

    // 2. handed on 1-4 ms into the sleep: on, it ends there; =0 the whole vsync
    vh_set("1");
    uint64_t w0 = g_vh_n[EP_WOKEN]; double worst_on = 0, best_off = 1e9;
    for (int i = 0; i < 20; i++) { uint64_t after = 1000000 + rnd() % 3000000; uint64_t d = one_sleep(VSYNC, after, 0, 0); double over = ((double)d - (double)after) / 1e3; if (over > worst_on) worst_on = over; }
    uint64_t woken = g_vh_n[EP_WOKEN] - w0;
    vh_set("0");
    for (int i = 0; i < 6; i++) { uint64_t d = one_sleep(VSYNC, 1000000 + rnd() % 3000000, 0, 0); if (d / 1e3 < best_off) best_off = d / 1e3; }
    printf("  handed on 1-4 ms into a vsync's sleep: on, the sleep ends at most %.0f µs after it (woken %llu of 20); =0 it lasts at least %.0f µs\n", worst_on, (unsigned long long)woken, best_off);
    assert(woken >= 18 && worst_on < 3000 && best_off >= VSYNC / 1e3 - 100);
    puts("PASS: a frame handed on during the sleep ends it then; =0 (the negative control) sleeps the whole vsync");

    // 3. never handed on: the whole sleep, slept out
    vh_set("1"); uint64_t s0 = g_vh_n[EP_SLEPT]; uint64_t mn = UINT64_MAX;
    for (int i = 0; i < 5; i++) { uint64_t d = one_sleep(VSYNC, 0, 0, 0); if (d < mn) mn = d; }
    assert(mn >= (uint64_t)VSYNC - SP_NEAR_NS && g_vh_n[EP_SLEPT] - s0 == 5);
    puts("PASS: a frame never handed on: the sleep's whole time, counted slept out");

    // 4. what is no history sleep: another SVC between, a 1 ms sleep, a sleep begun 2 ms after the read, a frame already handed on at the read
    uint64_t n0 = g_vh_n[0] + g_vh_n[1] + g_vh_n[2] + g_vh_n[3];
    uint64_t d1 = one_sleep(VSYNC, 1000000, 1, 0), d2 = one_sleep(1000000, 300000, 0, 0), d3 = one_sleep(VSYNC, 3000000, 0, 2000000);
    uint64_t tk = ++g_next; hand_on(tk); assert(list_newest(tk) == 2); uint64_t a = now_ns(); gate_sleep(VSYNC); uint64_t d4 = now_ns() - a;
    printf("  no history sleep: SVC between %.2f ms, a 1 ms sleep %.2f ms, begun 2 ms late %.2f ms, already handed on %.2f ms\n", d1 / 1e6, d2 / 1e6, d3 / 1e6, d4 / 1e6);
    assert(g_vh_n[0] + g_vh_n[1] + g_vh_n[2] + g_vh_n[3] == n0 && d1 >= (uint64_t)VSYNC - SP_NEAR_NS && d2 >= 1000000 - SP_NEAR_NS && d3 >= (uint64_t)VSYNC - SP_NEAR_NS && d4 >= (uint64_t)VSYNC - SP_NEAR_NS);
    puts("PASS: another SVC between, a short sleep, a late sleep and a frame already shown sleep as before");

    // 5. no lost wakeup: the hand-on races the sleep's start
    int rounds = 2000, lost = 0, at_timer = 0, plain = 0, slept = 0; uint64_t ea = g_vh_n[EP_WOKEN], ra = g_vh_n[EP_READY];
    for (int i = 0; i < rounds; i++) {
        uint64_t t = ++g_next; gate_other();
        assert(list_newest(t) == 1); uint64_t t0 = now_ns();
        arm(t0 + (i % 4 == 0 ? 0 : rnd() % (i & 1 ? 40000 : 5000)), t);
        if (i % 4 == 0) while (atomic_load(&done) < t) { }   // a quarter handed on before the sleep begins
        me->ep_how = -1; gate_sleep(VSYNC);
        uint64_t w = handed();
        if (me->ep_how == EP_TIMER) { at_timer++; if (t_wait_start < atomic_load(&pub_store) && w + 100000 < t_wait_start + t_wait_step) lost++; }
        if (me->ep_how < 0) plain++;
        if (me->ep_how == EP_SLEPT) slept++;
    }
    uint64_t early = g_vh_n[EP_WOKEN] - ea, ready = g_vh_n[EP_READY] - ra;
    printf("  %d racing rounds: woken by the hand-on %llu, found it handed on %llu, at a timer %d (%d lost), no history sleep %d, slept out %d\n", rounds, (unsigned long long)early, (unsigned long long)ready, at_timer, lost, plain, slept);
    assert(lost == 0 && early > (uint64_t)rounds / 2 && ready > (uint64_t)rounds / 5 && early + ready + (uint64_t)(at_timer + plain + slept) == (uint64_t)rounds && plain + slept < rounds / 10);
    puts("PASS: no lost wakeup in 2,000 rounds with the hand-on on both sides of the sleep's start");

    // 6. the detector's negative control: the store without its publish is found only at a timer, and the same check calls it lost
    atomic_store(&no_publish, 1); int caught = 0;
    for (int i = 0; i < 20; i++) {
        uint64_t t = ++g_next; gate_other(); assert(list_newest(t) == 1); uint64_t t0 = now_ns();
        arm(t0 + 200000, t); me->ep_how = -1; gate_sleep(VSYNC); uint64_t w = handed();
        if (me->ep_how == EP_TIMER && t_wait_start < atomic_load(&pub_store) && w + 100000 < t_wait_start + t_wait_step) caught++;
    }
    atomic_store(&no_publish, 0);
    printf("  negative control: %d of 20 hand-ons without their publish caught as lost\n", caught);
    assert(caught >= 10);
    puts("PASS: the detector's negative control: a missing wake is caught");

    // 7. the threads line
    dm_wake_stats(line, sizeof line, 1); assert(strstr(line, "; frame history sleeps (SleepThread after a queued newest frame) woken by its hand-on "));
    dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "frame history sleeps"));
    puts("PASS: the threads line names the frame history sleeps only once there were some");
    atomic_store(&quit, 1); pthread_join(pt, NULL);
    puts("t_vihist_wake: all passed");
    return 0;
}
