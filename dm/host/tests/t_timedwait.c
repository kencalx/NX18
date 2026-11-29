// Timed waits counted by how they ended (hle_thread.c tw_count, DM_TIMED_WAIT_STATS), through real SVCs on one guest thread: WaitForAddress (0x34) with a timeout of 1 ms on a word
// nobody changes times out; WaitSynchronization (0x18) on an event signalled first ends signalled. Checked: off by default (the threads line names no timed waits); on, the 1 ms waits
// counted as timed out and the signalled ones as signalled; waits under 20 µs (polls) and a wait with no timeout not counted; each line its own window; =0 off
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "../hle_thread.c"

static void svc(int num, uint64_t *r) { thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }
static _Alignas(8) uint32_t word = 7;
static void wait_addr(int64_t ns) { uint64_t r[32] = {(uint64_t)(uintptr_t)&word, 2, 7, (uint64_t)ns}; svc(0x34, r); assert((uint32_t)r[0] == R_TIMEOUT || ns <= 0); }   // wait if equal: times out
static uint32_t ev_w, ev_r;
static void wait_signalled(int64_t ns) {
    uint64_t s[32] = {ev_w}; svc(0x11, s); assert(!s[0]);   // SignalEvent
    uint32_t h = ev_r; uint64_t r[32] = {0, (uint64_t)(uintptr_t)&h, 1, (uint64_t)ns}; svc(0x18, r); assert(!r[0]);
    uint64_t c[32] = {ev_r}; svc(0x17, c);   // ResetSignal: the next round signals again
}
static void tw_set(const char *v) { if (v) setenv("DM_TIMED_WAIT_STATS", v, 1); else unsetenv("DM_TIMED_WAIT_STATS"); g_tw_mode = -1; }

int main(void) {
    alarm(60);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    { uint64_t r[32] = {0}; svc(0x45, r); assert(!r[0]); ev_w = (uint32_t)r[1]; ev_r = (uint32_t)r[2]; }
    char line[8192];
    dm_wake_stats(line, sizeof line, 1);   // a first window

    tw_set(NULL);
    for (int i = 0; i < 3; i++) wait_addr(1000000);
    dm_wake_stats(line, sizeof line, 1);
    assert(!strstr(line, "timed waits")); puts("PASS: off by default: the threads line names no timed waits");

    tw_set("1");
    for (int i = 0; i < 4; i++) wait_addr(1000000);   // timed out
    for (int i = 0; i < 2; i++) wait_signalled(5000000);   // signalled
    for (int i = 0; i < 3; i++) wait_addr(10000);   // a 10 µs poll: not counted
    wait_signalled(-1);   // no timeout: not counted
    dm_wake_stats(line, sizeof line, 1);
    const char *s = strstr(line, "; timed waits (20 µs or more):"); assert(s); printf("  %s\n", s);
    assert(strstr(s, "timed out 4 / signalled 2 a second"));
    puts("PASS: on: 1 ms waits that timed out and waits that were signalled, per thread; polls under 20 µs and waits without a timeout not counted");
    dm_wake_stats(line, sizeof line, 1);
    s = strstr(line, "; timed waits (20 µs or more):"); assert(s && strstr(s, " none")); puts("PASS: each line its own window");

    tw_set("0"); wait_addr(1000000); dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "timed waits")); puts("PASS: =0 off");
    puts("t_timedwait: all passed");
    return 0;
}
