// GPU sync polls woken by their fence (hle_thread.c syncpoll_sleep, syncpoll_yield, dm_syncpoll_note, dm_syncpoll_publish; DM_NVN_SYNCPOLL_WAKE) on real threads and the real clock.
// A guest thread polls a fence the way Koei Tecmo's KTGL backend does (Pokémon Pokopia: nvnSyncWait(sync, 0), then SleepThread(100 µs) or a yield, again until the fence is reached;
// main+0x17aad60 and its sleeps, e.g. main+0x17bb8f4): the poll is hle_nvn.c sync_wait_plain's (the completed-fence word read, then dm_syncpoll_note with the fence), each
// SleepThread and yield goes through the gate's entry and exit (thr_svc_enter / thr_svc_leave) as an SVC does, and another thread completes fences as post_complete does (the
// word stored, then dm_syncpoll_publish), sometimes a fence short of the one polled first. Checked:
//  1. the switch: unset or 1 on, 0 off;
//  2. a poll whose fence never completes sleeps its whole time (within sleep_precise's 20 µs of the deadline), timed out;
//  3. the guest loop over 300 frames with 300 µs sleeps, the fence completed 0-2 ms into each: on, the wait ends near the completion; =0 (the negative control) at the next timer, as before;
//  4. with 100 µs sleeps the yield back-off stretches them past 2 ms of polling, and the stretched sleep still ends at the completion, never later than the back-off's length;
//  5. a fence short of the goal completing first is no wake for the poll: it waits on, and ends at the goal;
//  6. no lost wakeup: 10,000 rounds whose completion lands 0-5 or 0-40 µs after the poll, or (a quarter) just before the sleep begins, each sleep 1 ms long, its first step 750 µs;
//  7. yields after a poll that back off wait on the fence the same way, some woken by the completion; =0 backs off on no word;
//  8. what is no poll sleeps as before: another SVC between, a sleep begun more than 50 µs after the poll, a sleep longer than 1 ms, a fence already reached at the poll;
//  9. the threads line names the sync polls only once there were some.
// Prints the numbers; the bounds are loose enough for a loaded machine
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static __thread uint64_t t_wait_start, t_wait_step;   // the poll's last wait on the word: when it began and its timer (EP_TEST_WAIT)
#define EP_TEST_WAIT(start, step) (t_wait_start = (start), t_wait_step = (step))
#include "../hle_thread.c"

static _Alignas(128) _Atomic uint64_t done;   // nvn_mtl.m g_done: the fences the GPU has completed
static int poll_fence(uint64_t f) { uint64_t d = atomic_load(&done); if (d >= f) return 1; dm_syncpoll_note((const volatile uint64_t *)&done, f); return 0; }   // sync_wait_plain, timeout 0
static void complete(uint64_t f) { atomic_store(&done, f); dm_syncpoll_publish((const volatile uint64_t *)&done); }   // post_complete: the store under g_mu, then the wake
static void gate_svc(int num, uint64_t x0, uint64_t x1) { uint64_t r[32] = {x0, x1}; thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }   // hle.c gate_dispatch around an SVC
static void gate_sleep(int64_t ns) { gate_svc(0x0B, (uint64_t)ns, 0); }
static void gate_yield(void) { gate_svc(0x0B, (uint64_t)-1, 0); }
static void gate_other(void) { gate_svc(0x0C, 0, H_CUR_THREAD); }   // GetThreadPriority: some other SVC
static void spw_set(const char *v) { if (v) setenv("DM_NVN_SYNCPOLL_WAKE", v, 1); else unsetenv("DM_NVN_SYNCPOLL_WAKE"); g_spw_mode = -1; }
static void busy_until(uint64_t t) { while (now_ns() < t) { } }
static int cmp_u64(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }
static uint64_t nsum(int k) { return g_spw_n[k][0] + g_spw_n[k][1] + g_spw_n[k][2] + g_spw_n[k][3]; }

// The completer: for each round, fence mid (when not 0) at mid_at, then fence f at pub_at; when it began the last store (pub_store) and when its wake call had returned (pub_ns)
static _Atomic uint64_t pub_at, pub_ns, pub_store, pub_f, mid_at, mid_f; static _Atomic int pub_go, quit, pub_nap;   // pub_nap: sleep to the time instead of spinning
// (a sched_yield on macOS gives the core away for up to 10 ms while another thread spins at the same or a higher priority: the yields' part 7 would time that, not the poll)
static void wait_until(uint64_t t) { if (atomic_load(&pub_nap)) { uint64_t n; while ((n = now_ns()) + 1000 < t) { struct timespec ts = {0, (long)((t - n) / 2 + 500)}; nanosleep(&ts, 0); } } else busy_until(t); }
static void *completer(void *a) {
    (void)a; int seen = 0; pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        while (atomic_load(&pub_go) == seen && !atomic_load(&quit)) { }
        if (atomic_load(&quit)) return NULL;
        seen = atomic_load(&pub_go);
        if (atomic_load(&mid_f)) { wait_until(atomic_load(&mid_at)); complete(atomic_load(&mid_f)); }
        wait_until(atomic_load(&pub_at)); uint64_t ts = now_ns(); complete(atomic_load(&pub_f)); atomic_store(&pub_store, ts); atomic_store(&pub_ns, now_ns());
    }
}
static void arm2(uint64_t mid, uint64_t mf, uint64_t at, uint64_t f) { atomic_store(&pub_ns, 0); atomic_store(&mid_at, mid); atomic_store(&mid_f, mf); atomic_store(&pub_f, f); atomic_store(&pub_at, at); atomic_fetch_add(&pub_go, 1); }
static void arm(uint64_t at, uint64_t f) { arm2(0, 0, at, f); }
static uint64_t completed(void) { uint64_t t; while (!(t = atomic_load(&pub_ns))) { } return t; }
static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }
static uint64_t g_next = 1;   // the next fence

typedef struct { double p50_us, p99_us, max_us, polls; } loop_result;
// The guest loop: frames whose fence completes 20 µs to 20 µs + span into each; latency from the completion to the loop's exit
static loop_result guest_loop(int frames, int64_t sleep_ns, uint64_t span) {
    static uint64_t lat[1024]; assert(frames > 0 && frames <= 1024); uint64_t polls = 0;
    for (int f = 0; f < frames; f++) {
        uint64_t fence = ++g_next; gate_other();
        uint64_t t0 = now_ns(); arm(t0 + 20000 + rnd() % span, fence);
        while (!poll_fence(fence)) { gate_sleep(sleep_ns); polls++; }
        uint64_t seen = now_ns(), w = completed(); lat[f] = seen > w ? seen - w : 0;
    }
    qsort(lat, (size_t)frames, sizeof lat[0], cmp_u64);
    return (loop_result){lat[frames / 2] / 1e3, lat[frames * 99 / 100] / 1e3, lat[frames - 1] / 1e3, (double)polls / frames};
}
// One sleep after a poll of a fence completed at complete_after ns after the poll (0: never); its length in ns
static uint64_t one_sleep(int64_t ns, uint64_t complete_after, int svc_between, uint64_t gap) {
    uint64_t fence = ++g_next; gate_other();
    int r = poll_fence(fence); assert(!r);
    uint64_t t0 = now_ns();
    if (complete_after) arm(t0 + complete_after, fence);
    if (svc_between) gate_other();
    if (gap) busy_until(t0 + gap);
    uint64_t s0 = now_ns(); gate_sleep(ns); uint64_t d = now_ns() - s0;
    if (complete_after) (void)completed(); else atomic_store(&done, fence);   // a fence nobody completed: completed now, for the next round
    return d;
}

int main(void) {
    alarm(180);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    pthread_t wt; assert(!pthread_create(&wt, 0, completer, 0));
    char line[4096];
    thr_t *me = pthread_getspecific(g_keythr); assert(me);

    // 1. the switch
    spw_set(NULL); assert(spw_mode() == 1);
    spw_set("1"); assert(spw_mode() == 1);
    spw_set(""); assert(spw_mode() == 1);
    spw_set("0"); assert(spw_mode() == 0);
    puts("PASS: DM_NVN_SYNCPOLL_WAKE unset, empty or 1 is on, 0 off");

    // 9 (first half): nothing counted yet, so the threads line has no sync polls part
    dm_wake_stats(line, sizeof line, 1); dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "GPU sync polls"));

    // 2. a poll whose fence never completes sleeps its whole time
    spw_set("1");
    uint64_t sl0 = g_spw_n[0][EP_SLEPT], mn = UINT64_MAX; int late0 = 0;
    for (int i = 0; i < 50; i++) { me->ep_how = -1; uint64_t d = one_sleep(300000, 0, 0, 0); if (d < mn) mn = d; late0 += me->ep_how < 0; gate_other(); }   // -1: no poll (begun past 50 µs on a loaded machine)
    printf("  on, never completed: 50 polls of 300 µs slept at least %.0f µs, %llu counted timed out, %d no poll (begun late)\n", mn / 1e3, (unsigned long long)(g_spw_n[0][EP_SLEPT] - sl0), late0);
    assert(mn >= 300000 - SP_NEAR_NS && g_spw_n[0][EP_SLEPT] - sl0 + (uint64_t)late0 == 50 && late0 < 5);
    puts("PASS: a poll whose fence nobody completes sleeps its whole time (timed out on the threads line)");

    // 3. the guest loop with 300 µs sleeps, on, then =0
    uint64_t e0 = g_spw_n[0][EP_WOKEN];
    loop_result on = guest_loop(300, 300000, 2000000);
    printf("  on: 300 frames of 300 µs polls, end after the completion p50 %.1f / p99 %.1f / max %.1f µs, %.2f sleeps a frame (woken by the fence %llu)\n", on.p50_us, on.p99_us, on.max_us, on.polls,
           (unsigned long long)(g_spw_n[0][EP_WOKEN] - e0));
    spw_set("0");
    uint64_t a0 = nsum(0) + nsum(1);
    loop_result off = guest_loop(300, 300000, 2000000);
    printf("  =0: 300 frames of 300 µs polls, end after the completion p50 %.1f / p99 %.1f / max %.1f µs, %.2f sleeps a frame\n", off.p50_us, off.p99_us, off.max_us, off.polls);
    assert(nsum(0) + nsum(1) == a0);   // =0 waits on no word
    assert(on.p50_us < 150 && off.p50_us > 90 && on.p50_us * 2 < off.p50_us);   // on: the sleep the completion lands in ends there; =0: at the next timer, half a sleep later on average
    puts("PASS: the guest loop's poll ends at the completion (on), at the next timer with =0, as before");

    // 4. 100 µs polls past 2 ms: the back-off stretches each sleep (up to 250 µs), and the stretched sleep ends at the completion
    spw_set("1");
    uint64_t bo0 = me->nbackoff, w4 = g_spw_n[0][EP_WOKEN];
    loop_result st = guest_loop(100, 100000, 4000000);
    // the same loop's frames whose completion lands past 2 ms of polling sleep the back-off's length; their ends follow the completion as closely as the short sleeps'
    printf("  on: 100 frames of 100 µs polls (completion 0-4 ms in), end after the completion p50 %.1f / p99 %.1f µs, %.2f sleeps a frame, %llu backed off, woken by the fence %llu\n", st.p50_us, st.p99_us, st.polls,
           (unsigned long long)(me->nbackoff - bo0), (unsigned long long)(g_spw_n[0][EP_WOKEN] - w4));
    assert(me->nbackoff > bo0 && st.p50_us < 150 && g_spw_n[0][EP_WOKEN] > w4);
    puts("PASS: past 2 ms the back-off's longer sleeps wait on the fence too, and end at the completion");

    // 5. a fence short of the goal first: no wake for the poll; it ends at the goal
    {
        int ok = 0, early = 0, n = 20;
        for (int i = 0; i < n; i++) {
            uint64_t fence = (g_next += 2); gate_other();
            int r = poll_fence(fence); assert(!r);
            uint64_t t0 = now_ns(); arm2(t0 + 30000, fence - 1, t0 + 200000, fence);
            me->ep_how = -1; gate_sleep(800000); uint64_t end = now_ns(); (void)completed();
            int reached = me->ep_how == EP_WOKEN || me->ep_how == EP_TIMER || me->ep_how == EP_READY, before = end < atomic_load(&pub_store);
            early += reached && before;   // an end that found its goal reached before the goal was stored: the fence short of it ended the wait (the bug this checks)
            ok += reached && !before;     // ended once the goal was stored (a sleep that timed out first is the completer running late on a loaded machine, and no fault)
            if (!(reached && !before)) printf("    round %d: how %d, end %+.1f µs from the goal's store\n", i, me->ep_how, ((double)end - (double)atomic_load(&pub_store)) / 1e3);
        }
        printf("  a fence short of the goal completed first: %d of %d sleeps ended after the goal's completion, %d before it\n", ok, n, early);
        assert(early == 0 && ok >= n / 4);
        puts("PASS: a fence short of the goal is a look again, not the end");
    }

    // 6. no lost wakeup: the completion races the sleep's start
    int rounds = 10000, lost = 0, at_timer = 0, plain = 0, slept = 0; uint64_t ea = g_spw_n[0][EP_WOKEN], ra = g_spw_n[0][EP_READY], worst = 0;
    for (int i = 0; i < rounds; i++) {
        uint64_t fence = ++g_next; gate_other();
        int r = poll_fence(fence); assert(!r); uint64_t t0 = now_ns();
        arm(t0 + (i % 4 == 0 ? 0 : rnd() % (i & 1 ? 40000 : 5000)), fence);
        if (i % 4 == 0) while (atomic_load(&done) < fence) { }   // a quarter completed before the sleep begins (still within 50 µs of the poll)
        me->ep_how = -1; gate_sleep(1000000); uint64_t end = now_ns();   // -1: no poll (a plain sleep: begun late on a loaded machine)
        uint64_t w = completed(), late = end > w ? end - w : 0; if (late > worst) worst = late;
        // Found only at a timer: lost if that wait began before the store and its timer was due more than 100 µs after the completer's wake call had returned
        if (me->ep_how == EP_TIMER) { at_timer++; if (t_wait_start < atomic_load(&pub_store) && w + 100000 < t_wait_start + t_wait_step) lost++; }
        if (me->ep_how < 0) plain++;
        if (me->ep_how == EP_SLEPT) slept++;
    }
    uint64_t early = g_spw_n[0][EP_WOKEN] - ea, ready = g_spw_n[0][EP_READY] - ra;
    printf("  %d racing rounds: woken by the completion %llu, found it reached %llu, at a timer %d (%d with the wake made while the waiter was blocked: lost), no poll %d, slept out %d; latest end after it %.1f µs\n", rounds,
           (unsigned long long)early, (unsigned long long)ready, at_timer, lost, plain, slept, worst / 1e3);
    assert(lost == 0 && early > (uint64_t)rounds / 2 && ready > (uint64_t)rounds / 5 && early + ready + (uint64_t)(at_timer + plain + slept) == (uint64_t)rounds && plain + slept < rounds / 10);
    puts("PASS: no lost wakeup in 10,000 rounds with the completion on both sides of the sleep's start");

    // 7. yields after a poll: past the back-off's start they back off, and the back-off waits on the fence. The start is 0 here: a plain sched_yield on a loaded Mac gives the core
    // to other processes for up to 10 ms, so the 2 ms of plain yields before it would time the machine, not the poll
    uint64_t y0 = nsum(1), yw = g_spw_n[1][EP_WOKEN]; atomic_store(&pub_nap, 1); int64_t bo_start = g_bo_start; g_bo_start = 0;
    {
        static uint64_t lat[64]; int n = 40;
        for (int f = 0; f < n; f++) {
            uint64_t fence = ++g_next; gate_other();
            uint64_t t0 = now_ns(); arm(t0 + 1000000 + rnd() % 2000000, fence);   // 1-3 ms in
            while (!poll_fence(fence)) gate_yield();
            uint64_t seen = now_ns(), w = completed(); lat[f] = seen > w ? seen - w : 0;
        }
        qsort(lat, (size_t)n, sizeof lat[0], cmp_u64);
        printf("  yields: %llu backed-off yields waited on the fence (woken by it %llu); %d frames completed 1-3 ms in, end after the completion p50 %.1f / max %.1f µs\n",
               (unsigned long long)(nsum(1) - y0), (unsigned long long)(g_spw_n[1][EP_WOKEN] - yw), n, lat[n / 2] / 1e3, lat[n - 1] / 1e3);
        assert(nsum(1) > y0 && g_spw_n[1][EP_WOKEN] > yw && lat[n / 2] < 2000000);   // the end's latency is the loaded machine's scheduling more than the wait's (load averages near 110 here)
        spw_set("0"); uint64_t y1 = nsum(1);
        for (int f = 0; f < 5; f++) { uint64_t fence = ++g_next; gate_other(); arm(now_ns() + 1000000, fence); while (!poll_fence(fence)) gate_yield(); (void)completed(); }
        assert(nsum(1) == y1); spw_set("1");   // =0: the back-off sleeps as before, on no word
    }
    atomic_store(&pub_nap, 0); g_bo_start = bo_start;
    puts("PASS: a yield after a poll that backs off waits on the fence (woken by its completion); =0 backs off as before");

    // 8. what is no poll sleeps as before
    uint64_t all = nsum(0);
    uint64_t d1 = one_sleep(300000, 100000, 1, 0), d2 = one_sleep(300000, 100000, 0, 60000), d3 = one_sleep(2000000, 300000, 0, 0);
    printf("  not polls: an SVC between %.0f µs, the sleep 60 µs after the poll %.0f µs, a sleep of 2 ms %.0f µs\n", d1 / 1e3, d2 / 1e3, d3 / 1e3);
    assert(d1 >= 300000 - SP_NEAR_NS && d2 >= 300000 - SP_NEAR_NS && d3 >= 2000000 - SP_NEAR_NS && nsum(0) == all);
    {   // a fence reached at the poll notes nothing
        uint64_t fence = ++g_next; atomic_store(&done, fence); gate_other();
        assert(poll_fence(fence)); uint64_t s0 = now_ns(); gate_sleep(300000); uint64_t d = now_ns() - s0;
        assert(d >= 300000 - SP_NEAR_NS && nsum(0) == all);
    }
    spw_set("0");
    uint64_t d4 = one_sleep(300000, 100000, 0, 0);
    assert(d4 >= 300000 - SP_NEAR_NS && nsum(0) == all);
    puts("PASS: another SVC between, a late sleep, a long sleep, a fence already reached and =0 sleep their whole time");

    // 9. the threads line
    dm_wake_stats(line, sizeof line, 1);
    const char *sp = strstr(line, "; GPU sync polls"); assert(sp); printf("  threads line:%.320s\n", sp);
    dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "GPU sync polls"));
    puts("PASS: the threads line counts the sync polls, and only once there were some");

    atomic_store(&quit, 1); pthread_join(wt, 0);
    puts("t_syncpoll_wake: all passed");
    return 0;
}
