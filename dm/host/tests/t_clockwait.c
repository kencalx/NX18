// Clock waits (hle_thread.c clock_wait), through real yield SVCs on one guest thread: a frame limiter that yields and reads the clock until its deadline, on a test clock that
// only sleeps and yields advance (nanosleep moves it by the time asked, sched_yield by 0.5 µs), so where each wait ends is exact.
#include "../dm.h"
#include <assert.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

static _Atomic uint64_t clk = 1000000000ull;
static uint64_t test_now_ns(void) { return atomic_load(&clk); }
static int test_nanosleep(const struct timespec *ts, struct timespec *rem) { (void)rem; atomic_fetch_add(&clk, (uint64_t)ts->tv_sec * 1000000000ull + (uint64_t)ts->tv_nsec); return 0; }
static int test_sched_yield(void) { atomic_fetch_add(&clk, 500); return 0; }
#define now_ns test_now_ns
#define nanosleep test_nanosleep
#define sched_yield test_sched_yield
#include "../hle_thread.c"
#undef now_ns
#undef nanosleep
#undef sched_yield

static thr_t *self(void) { thr_t *me = pthread_getspecific(g_keythr); assert(me); return me; }
static void other_svc(void) { uint64_t r[32] = {0, self()->handle}; svc_thread(0x0C, r); }   // GetThreadPriority: ends a run of yields
// One yield of a loop that keeps x19–x28 (a poll; base tells loops apart); reads = clock reads before it
static void yield_loop(uint64_t base, int reads) { dm_clock_reads += (uint64_t)reads; uint64_t r[32] = {0}; for (int i = 19; i <= 28; i++) r[i] = base + (uint64_t)i; svc_thread(0x0B, r); }
static void yield_poll(int reads) { yield_loop(0x1000, reads); }
// A frame limiter's wait: yield, read the clock, until dl has passed; returns where it ended
static uint64_t limiter(uint64_t dl) {
    other_svc();
    do yield_poll(1); while (test_now_ns() < dl);
    return test_now_ns();
}
// Another loop of the same thread that waits len ns by the clock: its yields that kept the core, its back-off sleeps, and how late it ended
struct other_wait { uint64_t yields, sleeps, late; };
static struct other_wait other_loop(uint64_t len) {
    thr_t *me = self(); uint64_t y = me->nyield, b = me->nbackoff;
    other_svc(); uint64_t dl = test_now_ns() + len;
    do yield_loop(0x6000, 1); while (test_now_ns() < dl);
    b = me->nbackoff - b;
    return (struct other_wait){me->nyield - y - b, b, test_now_ns() - dl};
}
static int other_same(const char *what, struct other_wait a, struct other_wait b) {
    printf("  another loop's wait %s: %llu yields, %llu sleeps, ends %llu ns late; after a predicted sleep %llu, %llu, %llu ns\n", what, (unsigned long long)a.yields, (unsigned long long)a.sleeps,
           (unsigned long long)a.late, (unsigned long long)b.yields, (unsigned long long)b.sleeps, (unsigned long long)b.late);
    return a.yields == b.yields && a.sleeps == b.sleeps && a.late == b.late;
}
int main(void) {
    alarm(20);
    // parked yields (DM_YIELD_PARK, on by default) wait on the real clock, which the test clock does not follow: off here; t_yieldpark tests them
    setenv("DM_YIELD_PARK", "0", 1);
    svc_thread_main_init();

    // A run of yields with no clock read: plain yields for its first 2 ms; with a read in each pass: back-off sleeps from its second yield (its first follows another SVC)
    other_svc(); uint64_t b0 = self()->nbackoff, t0 = test_now_ns();
    while (test_now_ns() - t0 < 1900000) yield_poll(0);
    assert(self()->nbackoff == b0);
    other_svc(); b0 = self()->nbackoff;
    yield_poll(1); assert(self()->nbackoff == b0);
    yield_poll(1); assert(self()->nbackoff == b0 + 1);
    puts("PASS: a yield loop that reads the clock backs off from its start, one that does not after 2 ms");

    // A limiter at a steady period (its deadline is its last end + 16.68 ms, after 3 ms of work a frame): the period is learned, and the waits then sleep to their predicted end
    const uint64_t P60 = 16683333, P30 = 2 * P60, WORK = 3000000;
    uint64_t end = limiter(test_now_ns() + P60), late_max = 0, p0 = self()->ncwpred;
    for (int f = 0; f < 20; f++) {
        uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl);
        if (f >= 5 && end - dl > late_max) late_max = end - dl;
    }
    printf("  steady 60: predicted sleeps %llu of 20 waits, latest end %llu ns after the deadline\n", (unsigned long long)(self()->ncwpred - p0), (unsigned long long)late_max);
    assert(self()->ncwpred - p0 >= 15);
    assert(late_max < 2000);   // the polls after the sleep end it within a few yields (the back-off alone ended up to 250 µs late)
    puts("PASS: a limiter at a steady period sleeps to its predicted end and ends on time");

    // The period gets longer (60 → 30): a prediction that comes early costs polls, not lateness
    late_max = 0;
    for (int f = 0; f < 10; f++) { uint64_t dl = end + P30; atomic_fetch_add(&clk, WORK); end = limiter(dl); if (end - dl > late_max) late_max = end - dl; }
    printf("  60 → 30: latest end %llu ns after the deadline\n", (unsigned long long)late_max);
    assert(late_max < 2000 + 250000 / 4 * 5);   // never later than the back-off's own lateness (its sleep, with slack)
    puts("PASS: a longer period never makes a wait end late beyond the back-off's own lateness");

    // The period gets shorter (30 → 60): two waits end late (the first is taken for lateness the learned period carried, the second relearns it), then the waits end on time once more
    int late_frames = 0; late_max = 0;
    for (int f = 0; f < 20; f++) {
        uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl);
        if (end - dl > 1000000) late_frames++;
        if (f >= 10 && end - dl > late_max) late_max = end - dl;
    }
    printf("  30 → 60: %d waits ended over 1 ms late, then latest end %llu ns after the deadline\n", late_frames, (unsigned long long)late_max);
    assert(late_frames == 2);
    assert(late_max < 2000);
    puts("PASS: a shorter period costs two late waits, then the waits end on time again");

    // Two loops in one thread: another one waits by the clock right after the limiter's wait and once more in the frame's work. Its waits are its own: they back off from their own
    // start, the same when the limiter's last wait slept to a predicted end as when it did not (DM_YIELD_CLOCK=1), and the limiter still ends on time
    const uint64_t SHORT = 100000, LONG = 800000;
    struct other_wait ref[2], got[2];
    g_yield_clock = 1; p0 = self()->ncwpred;
    { uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl); }
    ref[0] = other_loop(SHORT); atomic_fetch_add(&clk, WORK); ref[1] = other_loop(LONG);
    assert(self()->ncwpred == p0);
    g_yield_clock = 2; late_max = 0;
    for (int f = 0; f < 10; f++) {
        uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl);
        if (f >= 5 && end - dl > late_max) late_max = end - dl;
        got[0] = other_loop(SHORT); atomic_fetch_add(&clk, WORK); got[1] = other_loop(LONG);
    }
    assert(self()->ncwpred - p0 >= 8);
    int same = other_same("right after the limiter's", ref[0], got[0]);
    same &= other_same("in the frame's work", ref[1], got[1]);
    assert(same);
    assert(late_max < 2000);
    puts("PASS: a wait in another loop of the thread backs off from its own start while the limiter's waits are predicted");

    // The other loop's yields are no polls of the limiter: a shorter period (30 → 60) costs two late waits with it too
    for (int f = 0; f < 10; f++) { uint64_t dl = end + P30; atomic_fetch_add(&clk, WORK); end = limiter(dl); other_loop(LONG); }
    late_frames = 0; late_max = 0; t0 = end;
    uint64_t late_end = end;
    for (int f = 0; f < 200; f++) {
        uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl);
        if (end - dl > 1000000) { late_frames++; late_end = end; }
        if (f >= 190 && end - dl > late_max) late_max = end - dl;
        other_loop(LONG);
    }
    printf("  30 → 60 with another loop in the thread: %d waits ended over 1 ms late, the last %llu ms after the change, then latest end %llu ns after the deadline\n", late_frames,
           (unsigned long long)((late_end - t0) / 1000000), (unsigned long long)late_max);
    assert(late_frames == 2);
    assert(late_max < 2000);
    puts("PASS: a shorter period costs two late waits beside another loop as well");

    // Returning from another loop directly to the limiter with no intervening SVC: yrun_sigs keeps both signatures so yrun_t0 stays at the other loop's start,
    // and cw_run must still hold the limiter's previous run so the limiter enters its run-start path and predicts its sleep on return
    {
        uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); end = limiter(dl);
        uint64_t bdl = test_now_ns() + LONG;
        do yield_loop(0x6000, 1); while (test_now_ns() < bdl);
        p0 = self()->ncwpred;
        dl = end + P60; atomic_fetch_add(&clk, WORK);
        do yield_poll(1); while (test_now_ns() < dl);
        end = test_now_ns();
        assert(self()->ncwpred == p0 + 1);
        assert(end - dl < 2000);
        puts("PASS: returning from another loop to the limiter with no intervening SVC still predicts the wait");
    }

    // The limiter stops and the other loop goes on at a steady period: it is followed after a second, and its waits then sleep to their predicted end
    p0 = self()->ncwpred;
    for (int f = 0; f < 100; f++) { uint64_t dl = end + P60; atomic_fetch_add(&clk, WORK); other_loop(dl - test_now_ns()); end = test_now_ns(); late_max = end - dl; }
    assert(self()->ncwpred - p0 >= 30);
    assert(late_max < 2000);
    puts("PASS: the loop followed changes to the other one once the limiter has stopped for a second");

    // A timed poll loop that keeps live guest_ticks() values in callee-saved registers (x23, x24) across YieldThread:
    // the changing tick values must be masked so the poll backs off immediately without entering clock_wait prediction.
    other_svc(); b0 = self()->nbackoff; p0 = self()->ncwpred;
    for (int k = 0; k < 20; k++) {
        uint64_t t1 = test_now_ns() / 52, t2 = t1 + 1;
        dm_clock_reads++; dm_clock_ticks[dm_clock_reads & 3] = t1;
        dm_clock_reads++; dm_clock_ticks[dm_clock_reads & 3] = t2;
        uint64_t r[32] = {0};
        for (int i = 19; i <= 28; i++) r[i] = 0x2000 + (uint64_t)i;
        r[23] = t1; r[24] = t2;
        svc_thread(0x0B, r);
    }
    assert(self()->nbackoff >= b0 + 18);
    assert(self()->ncwpred == p0);
    puts("PASS: a poll loop holding live clock ticks in x19-x28 backs off without clock_wait prediction");

    // A work loop that reads the clock AND advances a non-tick counter in x21 must NOT be backed off.
    other_svc(); b0 = self()->nbackoff;
    for (int k = 0; k < 20; k++) {
        uint64_t t1 = test_now_ns() / 52 + (uint64_t)k;
        dm_clock_reads++; dm_clock_ticks[dm_clock_reads & 3] = t1;
        uint64_t r[32] = {0};
        for (int i = 19; i <= 28; i++) r[i] = 0x3000 + (uint64_t)i;
        r[21] = 0x100 + (uint64_t)k;
        r[23] = t1;
        svc_thread(0x0B, r);
    }
    assert(self()->nbackoff == b0);
    puts("PASS: a clock-reading work loop with a changing non-tick register does not back off");
    return 0;
}
