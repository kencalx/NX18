// The yield and short-sleep call sites (hle_thread.c ysite_note, ysite_text; DM_YIELD_SITES), through real SleepThread SVCs (yields, sleeps of 20.1 µs or less, short sleeps) on
// one guest thread whose registers name a fake game: module_of answers "main" and "sdk" over two address ranges, and x29 points at frame records on this test's own stack, as a
// guest's would. Checked: off by default (no sites on the top yielders line); on, a yield whose x30 is in main (the SDK's tail branches) is named by x30 and its caller one frame
// up; a sleep whose x30 is in the SDK is named past it, by the first return address in main up the frame chain; one call in 64 sampled (the estimate is samples x 64); a wrapper's
// two callers stay apart by their caller; the 4 most sampled shown, most first; the kinds; a chain with no game address names nothing; the next line starts again; SleepThread of
// 1-5 ms sampled one in 8 into their own table, on the threads line's top sleepers (dm_wake_stats), and not under 1 ms or over 5 ms
// DM_TEST_MODULE_OF (the Makefile defines it for t_condvar_stub.c too): this test supplies module_of
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
static module_t g_main_m = {.name = "main", .base = (uint8_t *)0x10000000, .size = 0x10000000}, g_sdk_m = {.name = "sdk", .base = (uint8_t *)0x20000000, .size = 0x10000000};
module_t *module_of(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= 0x10000000 && a < 0x20000000 ? &g_main_m : a >= 0x20000000 && a < 0x30000000 ? &g_sdk_m : NULL;
}
#include "../hle_thread.c"

#define MAIN(o) (0x10000000ull + (o))
#define SDK(o) (0x20000000ull + (o))
static _Alignas(16) uint64_t stk[64];   // the fake guest stack: frame records [previous fp, return address]
// A frame chain of return addresses r[0..n-1] (r[0] the record x29 points at), the outermost record ending the chain (its previous fp 0); → the x29 to pass
static uint64_t chain(const uint64_t *r, int n) {
    for (int i = 0; i < n; i++) { stk[2 * (i + 4)] = i + 1 < n ? (uint64_t)(uintptr_t)&stk[2 * (i + 5)] : 0; stk[2 * (i + 4) + 1] = r[i]; }
    return (uint64_t)(uintptr_t)&stk[8];
}
static void gate_svc(int num, uint64_t x0, uint64_t fp, uint64_t lr) { uint64_t r[32] = {x0}; r[29] = fp; r[30] = lr; thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }
static void calls(int n, int64_t ns, uint64_t fp, uint64_t lr) { for (int i = 0; i < n; i++) gate_svc(0x0B, (uint64_t)ns, fp, lr); }
static void ys_set(const char *v) { if (v) setenv("DM_YIELD_SITES", v, 1); else unsetenv("DM_YIELD_SITES"); g_ysites = -1; }

int main(void) {
    alarm(120);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    char line[8192];
    uint64_t up_a[] = {MAIN(0x2611f0), MAIN(0x500000)}, up_b[] = {MAIN(0x2622a4), MAIN(0x500000)};
    dm_yield_top(line, sizeof line);   // a first window

    // off by default
    ys_set(NULL);
    calls(640, -1, chain(up_a, 2), MAIN(0x24a9e4));
    dm_yield_top(line, sizeof line);
    assert(!strstr(line, "; sites ")); puts("PASS: off by default: no sites on the top yielders line");

    ys_set("1");
    // a yield in main from caller a (6,400 calls), the same yield from caller b (1,280): x30 is the game's site, the frame record its caller
    calls(6400, -1, chain(up_a, 2), MAIN(0x24a9e4));
    calls(1280, -1, chain(up_b, 2), MAIN(0x24a9e4));
    // a SleepThread of 1 µs through the SDK (x30 in sdk, the first record in sdk too, then the game): named past the SDK, 640 calls
    uint64_t via_sdk[] = {SDK(0x4510a0), MAIN(0x31cec4), MAIN(0x33d70c), MAIN(0x500000)};
    calls(640, 1000, chain(via_sdk, 4), SDK(0x6d6448));
    // a short sleep (30 µs, poll_sleep's) in main, 128 calls
    calls(128, 30000, chain(up_a, 2), MAIN(0x17bb8f8));
    // a chain with no game address: nothing
    uint64_t none[] = {SDK(0x100), SDK(0x200)};
    calls(640, -1, chain(none, 2), SDK(0x300));
    dm_yield_top(line, sizeof line);
    const char *st = strstr(line, "; sites "); assert(st); printf("  %.400s\n", st);
    const char *a = strstr(st, "main+0x24a9e4 from main+0x2611f0 ~6400 yields"), *b = strstr(st, "main+0x24a9e4 from main+0x2622a4 ~1280 yields"),
               *c = strstr(st, "main+0x31cec4 from main+0x33d70c ~640 sleeps <=20.1 us"), *d = strstr(st, "main+0x17bb8f8 from main+0x2611f0 ~128 short sleeps");
    assert(a && b && c && d && a < b && b < c && c < d);   // most first
    assert(!strstr(st, "sdk+"));
    puts("PASS: sites named by x30 or past the SDK, with their callers, sampled one in 64, most first, by kind; an SDK-only chain names none");

    // the next window starts again
    calls(64, -1, chain(up_b, 2), MAIN(0x1c54));
    dm_yield_top(line, sizeof line);
    st = strstr(line, "; sites "); assert(st && strstr(st, "main+0x1c54 from main+0x2622a4 ~64 yields") && !strstr(st, "0x24a9e4"));
    puts("PASS: each top yielders line counts its own window");

    // at most 4 shown
    for (int k = 0; k < 6; k++) calls(64 * (k + 1), -1, chain(up_a, 2), MAIN(0x1000 + 0x10 * k));
    dm_yield_top(line, sizeof line);
    st = strstr(line, "; sites "); assert(st);
    int shown = 0; for (const char *q = st; (q = strstr(q, " yields")); q++) shown++;
    assert(shown == 4 && strstr(st, "main+0x1050") && !strstr(st, "main+0x1000 ") && !strstr(st, "main+0x1010 "));
    puts("PASS: the 4 most sampled sites");

    // SleepThread of 1-5 ms (NX18-X2.0 s1-ghidra-2026-11-29.md E12): one in 8 sampled into a table of their own, named on the threads line's top sleepers. 80 sleeps of 1 ms from a
    // sead-like wrapper's caller a, 16 of 2 ms from caller b; 16 of 600 µs (under 1 ms) and 8 of 6 ms (over 5 ms) are not sampled
    char wk[8192]; dm_wake_stats(wk, sizeof wk, 1);   // a first window
    uint64_t sead_a[] = {MAIN(0x6a0010), MAIN(0x500000)}, sead_b[] = {MAIN(0x6b0020), MAIN(0x500000)};
    calls(80, 1000000, chain(sead_a, 2), MAIN(0x6188d0));
    calls(16, 2000000, chain(sead_b, 2), MAIN(0x6188d0));
    calls(16, 600000, chain(up_a, 2), MAIN(0x7a91b0));
    calls(8, 6000000, chain(up_a, 2), MAIN(0x7a91c0));
    dm_wake_stats(wk, sizeof wk, 1);
    st = strstr(wk, " [1-5 ms sleep sites "); assert(st); printf("  %.300s\n", st);
    const char *sa = strstr(st, "main+0x6188d0 from main+0x6a0010 ~80 sleeps of 1-5 ms"), *sb = strstr(st, "main+0x6188d0 from main+0x6b0020 ~16 sleeps of 1-5 ms"), *e = strchr(st, ']');
    assert(sa && sb && e && sa < sb && sb < e);   // the wrapper's two callers apart, most first
    assert(!strstr(wk, "main+0x7a91b0") && !strstr(wk, "main+0x7a91c0"));   // under 1 ms and over 5 ms: not sampled
    dm_wake_stats(wk, sizeof wk, 1); assert(!strstr(wk, "1-5 ms sleep sites"));   // the next line starts again
    puts("PASS: SleepThread of 1-5 ms sampled one in 8 for its site and caller, on the threads line's top sleepers; under 1 ms and over 5 ms not; each line its own window");

    // =0 off
    ys_set("0"); calls(640, -1, chain(up_a, 2), MAIN(0x24a9e4)); dm_yield_top(line, sizeof line); assert(!strstr(line, "; sites "));
    calls(16, 1000000, chain(sead_a, 2), MAIN(0x6188d0)); dm_wake_stats(wk, sizeof wk, 1); assert(!strstr(wk, "1-5 ms sleep sites"));
    puts("PASS: =0 off");
    puts("t_yieldsites: all passed");
    return 0;
}
