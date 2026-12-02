// Event polls woken by their event (hle_thread.c evpoll_sleep, dm_evpoll_note, dm_evpoll_publish; DM_NVN_EVPOLL_WAKE) on real threads and the real clock. A guest thread polls a word
// the way Ocarina of Time's Presentation Thread polls its frame's event (nvnEventGetValue, then SleepThread(1 ms), again until the value is 1; main+0x570500..0x570538): the read
// is hle_nvn.c's (an acquire load, then dm_evpoll_note), each SleepThread goes through the gate's entry and exit (thr_svc_enter / thr_svc_leave) as an SVC does, and another
// thread writes the word as nq_event_publish does (the store, a fence, then dm_evpoll_publish). Checked:
//  1. the switch: unset or 1 on, 0 off;
//  2. a poll whose word is never written sleeps its whole time, as sleep_precise does (within its 20 µs of the deadline, never later than its steps' slack), timed out;
//  3. the guest-like loop over 300 frames, the word written 0-3 ms into each: with the switch on the wait ends within a fraction of a millisecond of the write (the sleep the write
//     lands in ends there; those before it time out as before); with =0 (the negative control) it ends at the next 1 ms timer, about 0.5 ms later on average, as before;
//  4. no lost wakeup: 20,000 rounds whose write lands 0-5 or 0-40 µs after the read, or (a quarter) just before the sleep begins, so both sides of the race (written before the
//     sleep begins, written while it waits) occur many times, each sleep 5 ms long, its first step 3.75 ms: a wake lost would leave the waiter in that step until its timer, and it would find the word written only then (EP_TIMER)
//     with that wait begun before the store and its timer due well after the writer's wake call returned; none may (a waiter or writer that ran late on a loaded machine is told apart);
//  5. what is no poll sleeps as before: another SVC between the read and the sleep, a sleep begun more than 50 µs after the read, a sleep longer than 5 ms;
//  6. the threads line names the polls only once there were some.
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

static _Atomic uint32_t word;
static uint32_t get_value(void) { uint32_t v = atomic_load_explicit(&word, memory_order_acquire); dm_evpoll_note((volatile uint32_t *)&word, v); return v; }   // h_nvnEventGetValue
static void publish(uint32_t v) {   // nq_event_publish: the store (under its lock), a fence, then the call after its unlock
    atomic_store_explicit(&word, v, memory_order_release); atomic_thread_fence(memory_order_seq_cst); dm_evpoll_publish((volatile uint32_t *)&word);
}
static void gate_svc(int num, uint64_t x0, uint64_t x1) { uint64_t r[32] = {x0, x1}; thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }   // hle.c gate_dispatch around an SVC
static void gate_sleep(int64_t ns) { gate_svc(0x0B, (uint64_t)ns, 0); }
static void gate_other(void) { gate_svc(0x0C, 0, H_CUR_THREAD); }   // GetThreadPriority: some other SVC
static void ep_set(const char *v) { if (v) setenv("DM_NVN_EVPOLL_WAKE", v, 1); else unsetenv("DM_NVN_EVPOLL_WAKE"); g_ep_mode = -1; }
static void busy_until(uint64_t t) { while (now_ns() < t) { } }
static int cmp_u64(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }

// The writer: for each round, the word written to a value at a time the waiter set (pub_at); when it began the store (pub_store) and when its wake call had returned (pub_ns)
static _Atomic uint64_t pub_at, pub_ns, pub_store; static _Atomic uint32_t pub_v; static _Atomic int pub_go, quit;
static void *writer(void *a) {
    (void)a; int seen = 0; pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        while (atomic_load(&pub_go) == seen && !atomic_load(&quit)) { }
        if (atomic_load(&quit)) return NULL;
        seen = atomic_load(&pub_go);
        busy_until(atomic_load(&pub_at)); uint64_t ts = now_ns(); publish(atomic_load(&pub_v)); atomic_store(&pub_store, ts); atomic_store(&pub_ns, now_ns());
    }
}
static void arm(uint64_t at, uint32_t v) { atomic_store(&pub_ns, 0); atomic_store(&pub_v, v); atomic_store(&pub_at, at); atomic_fetch_add(&pub_go, 1); }
static uint64_t written(void) { uint64_t t; while (!(t = atomic_load(&pub_ns))) { } return t; }
static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

typedef struct { double p50_us, p99_us, max_us, polls; } loop_result;
// Part 3: frames of the guest loop, the word written 0-3 ms into each; latency from the write to the loop's exit
static loop_result guest_loop(int frames) {
    static uint64_t lat[1024]; assert(frames > 0 && frames <= 1024); uint64_t polls = 0;
    for (int f = 0; f < frames; f++) {
        atomic_store(&word, 0); gate_other();
        uint64_t t0 = now_ns(); arm(t0 + 20000 + rnd() % 3000000, 1);
        while (get_value() != 1) { gate_sleep(1000000); polls++; }
        uint64_t seen = now_ns(), w = written(); lat[f] = seen > w ? seen - w : 0;
    }
    qsort(lat, (size_t)frames, sizeof lat[0], cmp_u64);
    return (loop_result){lat[frames / 2] / 1e3, lat[frames * 99 / 100] / 1e3, lat[frames - 1] / 1e3, (double)polls / frames};
}
// One sleep after a read, the word written at write_after ns after the read (0: never); its length in ns
static uint64_t one_sleep(int64_t ns, uint64_t write_after, int svc_between, uint64_t gap) {
    atomic_store(&word, 0); gate_other();
    uint32_t v = get_value(); assert(v == 0);
    uint64_t t0 = now_ns();
    if (write_after) arm(t0 + write_after, 1);
    if (svc_between) gate_other();
    if (gap) busy_until(t0 + gap);
    uint64_t s0 = now_ns(); gate_sleep(ns); uint64_t d = now_ns() - s0;
    if (write_after) (void)written();
    return d;
}

int main(void) {
    alarm(120);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    pthread_t wt; assert(!pthread_create(&wt, 0, writer, 0));
    char line[2048];

    // 1. the switch
    ep_set(NULL); assert(ep_mode() == 1);
    ep_set("1"); assert(ep_mode() == 1);
    ep_set(""); assert(ep_mode() == 1);
    ep_set("0"); assert(ep_mode() == 0);
    puts("PASS: DM_NVN_EVPOLL_WAKE unset, empty or 1 is on, 0 off");

    // 6 (first half): nothing counted yet, so the threads line has no event polls part
    dm_wake_stats(line, sizeof line, 1); dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "event polls"));

    // 2. a poll whose word is never written sleeps its whole time, never less
    ep_set("1");
    uint64_t sl0 = g_ep_n[EP_SLEPT], mn = UINT64_MAX, mx = 0; int late0 = 0; thr_t *me0 = pthread_getspecific(g_keythr); assert(me0);
    for (int i = 0; i < 50; i++) { me0->ep_how = -1; uint64_t d = one_sleep(1000000, 0, 0, 0); if (d < mn) mn = d; if (d > mx) mx = d; late0 += me0->ep_how < 0; }   // -1: no poll (its sleep began past 50 µs on a loaded machine: a plain sleep)
    printf("  on, no write: 50 polls of 1 ms slept %.0f-%.0f µs, %llu counted timed out, %d no poll (begun late)\n", mn / 1e3, mx / 1e3, (unsigned long long)(g_ep_n[EP_SLEPT] - sl0), late0);
    assert(mn >= 1000000 - SP_NEAR_NS && g_ep_n[EP_SLEPT] - sl0 + (uint64_t)late0 == 50 && late0 < 5);
    puts("PASS: a poll nobody writes sleeps its whole time (timed out on the threads line)");

    // 3. the guest loop, on, then =0
    uint64_t e0 = g_ep_n[EP_WOKEN], r0 = g_ep_n[EP_READY];
    loop_result on = guest_loop(300);
    printf("  on: 300 frames, wake after the write p50 %.1f / p99 %.1f / max %.1f µs, %.2f sleeps a frame (woken early %llu, already written %llu)\n", on.p50_us, on.p99_us, on.max_us, on.polls,
           (unsigned long long)(g_ep_n[EP_WOKEN] - e0), (unsigned long long)(g_ep_n[EP_READY] - r0));
    ep_set("0");
    uint64_t e1 = g_ep_n[0] + g_ep_n[1] + g_ep_n[2] + g_ep_n[3];
    loop_result off = guest_loop(300);
    printf("  =0: 300 frames, wake after the write p50 %.1f / p99 %.1f / max %.1f µs, %.2f sleeps a frame\n", off.p50_us, off.p99_us, off.max_us, off.polls);
    assert(g_ep_n[0] + g_ep_n[1] + g_ep_n[2] + g_ep_n[3] == e1);   // =0 waits on no word
    assert(on.p50_us < 200 && off.p50_us > 250 && on.p50_us * 2 < off.p50_us);   // on: the sleep the write lands in ends there; =0: at the next 1 ms timer, half a sleep later on average
    puts("PASS: the guest loop's poll ends at the write (on), at the next 1 ms timer with =0, as before");

    // 4. no lost wakeup: the write races the sleep's start
    ep_set("1");
    int rounds = 20000, lost = 0, at_timer = 0, plain = 0, slept = 0; uint64_t ea = g_ep_n[EP_WOKEN], ra = g_ep_n[EP_READY], worst = 0;
    thr_t *me = pthread_getspecific(g_keythr);
    for (int i = 0; i < rounds; i++) {
        atomic_store(&word, (uint32_t)(2 * i)); gate_other();
        uint32_t v = get_value(); uint64_t t0 = now_ns();
        arm(t0 + (i % 4 == 0 ? 0 : rnd() % (i & 1 ? 40000 : 5000)), v + 1);
        if (i % 4 == 0) while (atomic_load(&word) == v) { }   // a quarter written before the sleep begins (still within 50 µs of the read)
        me->ep_how = -1; gate_sleep(5000000); uint64_t end = now_ns();   // -1: no poll (the read and the sleep more than 50 µs apart on a loaded machine: a plain sleep)
        uint64_t w = written(), late = end > w ? end - w : 0; if (late > worst) worst = late;
        // Found only at a timer: lost if that wait began before the store (so the kernel saw the old value and blocked it) and its timer was due more than 100 µs after the writer's
        // wake call had returned; otherwise the writer ran late (preempted between its store and its wake) or the waiter did (between a timer and its next look)
        if (me->ep_how == EP_TIMER) { at_timer++; if (t_wait_start < atomic_load(&pub_store) && w + 100000 < t_wait_start + t_wait_step) lost++; }
        if (me->ep_how < 0) plain++;
        if (me->ep_how == EP_SLEPT) slept++;   // the waiter or the writer held off its core past the 5 ms on a loaded machine
    }
    uint64_t early = g_ep_n[EP_WOKEN] - ea, ready = g_ep_n[EP_READY] - ra;
    printf("  %d racing rounds: woken by the write %llu, found it written %llu, found it at a timer %d (%d of them with the wake made while the waiter was blocked: lost), no poll %d, slept out %d; latest end after the write %.1f µs\n", rounds,
           (unsigned long long)early, (unsigned long long)ready, at_timer, lost, plain, slept, worst / 1e3);
    assert(lost == 0 && early > rounds / 2 && ready > rounds / 5 && early + ready + (uint64_t)(at_timer + plain + slept) == (uint64_t)rounds && plain + slept < rounds / 10);
    puts("PASS: no lost wakeup in 20,000 rounds with the write on both sides of the sleep's start");

    // 5. what is no poll sleeps as before
    uint64_t d1 = one_sleep(1000000, 200000, 1, 0), d2 = one_sleep(1000000, 200000, 0, 60000), d3 = one_sleep(8000000, 1000000, 0, 0);
    printf("  not polls: an SVC between %.0f µs, the sleep 60 µs after the read %.0f µs, a sleep of 8 ms %.0f µs\n", d1 / 1e3, d2 / 1e3, d3 / 1e3);
    assert(d1 >= 1000000 - SP_NEAR_NS && d2 >= 1000000 - SP_NEAR_NS && d3 >= 8000000 - SP_NEAR_NS);
    // a poll shorter than the back-off's longest sleep (yield_backoff_cap) stays poll_sleep's, whose back-off may stretch it: it waits on no word
    uint64_t ep_all = g_ep_n[0] + g_ep_n[1] + g_ep_n[2] + g_ep_n[3], d5 = one_sleep((int64_t)yield_backoff_cap() / 2, yield_backoff_cap() / 4, 0, 0);
    printf("  a %llu µs poll (under the back-off's longest sleep) %.0f µs, on no word\n", (unsigned long long)yield_backoff_cap() / 2000, d5 / 1e3);
    assert(g_ep_n[0] + g_ep_n[1] + g_ep_n[2] + g_ep_n[3] == ep_all && d5 >= yield_backoff_cap() / 2 - SP_NEAR_NS);
    ep_set("0");
    uint64_t d4 = one_sleep(1000000, 200000, 0, 0);
    assert(d4 >= 1000000 - SP_NEAR_NS);
    puts("PASS: another SVC between, a late sleep, a long sleep and =0 sleep their whole time");

    // 6. the threads line
    dm_wake_stats(line, sizeof line, 1);
    const char *ep = strstr(line, "; event polls"); assert(ep); printf("  threads line:%s\n", ep);
    dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "event polls"));
    puts("PASS: the threads line counts the polls, and only once there were some");

    atomic_store(&quit, 1); pthread_join(wt, 0);
    puts("t_evpoll_wake: all passed");
    return 0;
}
