// A game's allocator retrying a full heap (hle_thread.c alloc_retry_note; the profile keys alloc_retry_lr / alloc_wait_lr, game.py; DM_ALLOC_RETRY_LOG), through real SleepThread SVCs
// on one guest thread whose registers name a fake game: module_of answers "main" and "sdk" over two address ranges, and x29 points at frame records on this test's own stack, as a
// guest's would. Checked: a retry through a wrapper that tail-branches to SleepThread (x30 in the SDK) is named by the wrapper's caller and is a red line with its caller, the heap and
// the pool; at most one line a second, the next one counting the retries since; a lock-word sleep is counted on the threads line, never a red line; another site and a sleep out of
// 100 µs..10 ms are neither; DM_ALLOC_RETRY_LOG=0 and another main build turn it off (the build with a red line saying so)
// DM_TEST_MODULE_OF (the Makefile defines it for t_condvar_stub.c too): this test supplies module_of
#define DM_LOG_IMPL
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static module_t g_main_m = {.name = "main", .base = (uint8_t *)0x10000000, .size = 0x10000000}, g_sdk_m = {.name = "sdk", .base = (uint8_t *)0x20000000, .size = 0x10000000};
module_t *module_of(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= 0x10000000 && a < 0x20000000 ? &g_main_m : a >= 0x20000000 && a < 0x30000000 ? &g_sdk_m : NULL;
}
module_t *g_mod = &g_main_m; int g_nmod = 1;   // dm_main_build: main's build
static char g_log[64][1024]; static int g_nlog;
void dm_log(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vsnprintf(g_log[g_nlog % 64], sizeof g_log[0], fmt, ap); va_end(ap); g_nlog++; }
static int count(const char *s) { int n = 0; for (int i = 0; i < g_nlog && i < 64; i++) n += strstr(g_log[i], s) != NULL; return n; }
#define DM_TEST_MEM_HELD 1   // hle_thread.c's weak default left out: this one
void svc_mem_held(uint64_t *heap, uint64_t *alias, uint64_t *pool) { *heap = 2880ull << 20; *alias = 16ull << 20; *pool = 0xCD500000ull; }
#include "../hle_thread.c"

#define MAIN(o) (0x10000000ull + (o))
#define SDK(o) (0x20000000ull + (o))
static _Alignas(16) uint64_t stk[64];   // the fake guest stack: frame records [previous fp, return address]
static uint64_t chain(const uint64_t *r, int n) {
    for (int i = 0; i < n; i++) { stk[2 * (i + 4)] = i + 1 < n ? (uint64_t)(uintptr_t)&stk[2 * (i + 5)] : 0; stk[2 * (i + 4) + 1] = r[i]; }
    return (uint64_t)(uintptr_t)&stk[8];
}
static void gate_svc(int num, uint64_t x0, uint64_t fp, uint64_t lr) { uint64_t r[32] = {x0}; r[29] = fp; r[30] = lr; thr_svc_enter(r, 0x1000); svc_thread(num, r); thr_svc_leave(); }
static void calls(int n, int64_t ns, uint64_t fp, uint64_t lr) { for (int i = 0; i < n; i++) gate_svc(0x0B, (uint64_t)ns, fp, lr); }
static const uint32_t retry[] = {0x6c20ef4, 0x6c210e4}, waits[] = {0x12884a4};
static void reset(const char *env, const char *build) {
    if (env) setenv("DM_ALLOC_RETRY_LOG", env, 1); else unsetenv("DM_ALLOC_RETRY_LOG");
    g_ar_lr = retry; g_ar_nlr = 2; g_aw_lr = waits; g_aw_nlr = 1; g_ar_build = build;
    g_ar_on = -1; g_ar_n = g_ar_logged = g_ar_last_ns = g_aw_n = 0; g_nlog = 0;
}

int main(void) {
    alarm(120);
    svc_thread_main_init(); pthread_key_create(&g_key18, NULL);
    strcpy(g_main_m.build_id, "c9a3dd7702075ecd90101f4555389582");
    char line[8192];
    dm_wake_stats(line, sizeof line, 1);   // a first window
    // the retry sleep as Monster Hunter Rise makes it: the allocator's bl to its sleep wrapper, which tail-branches to SleepThread (x30 and the first record in the SDK)
    uint64_t via[] = {SDK(0x4510a0), MAIN(0x6c20ef4), MAIN(0x6c2a000)};
    reset(NULL, dm_main_build());
    calls(5, 200000, chain(via, 3), SDK(0x6d6448));
    assert(count("DM_ALLOC_RETRY_LOG: 2 allocator retry sleeps") == 1);
    assert(count("[RED] heap full") == 1 && count("sleeps 0.2 ms and retries (main+0x6c20ef4 from main+0x6c2a000): 1 retries so far, 1 in all; it holds a 2880 MB heap and 16 MB in its alias region of the 3285 MB application pool") == 1);
    puts("PASS: on by default: a retry through the SDK named by the wrapper's caller, a red line with its caller, the heap and the pool");
    assert(count("[RED] heap full") == 1); puts("PASS: at most one line a second");
    g_ar_last_ns -= 1100000000ull;   // a second later
    calls(1, 200000, chain(via, 3), SDK(0x6d6448));
    assert(count("[RED] heap full") == 2 && count("(main+0x6c20ef4 from main+0x6c2a000): 5 retries since the last line, 6 in all") == 1);
    puts("PASS: the next line counts the retries since the last one");
    // a lock-word sleep (Xenoblade Chronicles 3's new / delete: bl SleepThread straight, x30 in main): counted, no line; another site and a 20 ms sleep: nothing
    calls(7, 200000, chain(via, 3), MAIN(0x12884a4));
    uint64_t other[] = {SDK(0x4510a0), MAIN(0x500000)};
    calls(3, 200000, chain(other, 2), SDK(0x6d6448));
    calls(1, 20000000, chain(via, 3), SDK(0x6d6448));
    assert(count("[RED] heap full") == 2 && g_aw_n == 7 && g_ar_n == 6);
    dm_wake_stats(line, sizeof line, 1);
    const char *a = strstr(line, "; allocator retry sleeps "); assert(a); printf("  %.120s\n", a);
    assert(strstr(a, "allocator retry sleeps 6 (heap full), lock-word sleeps 7"));
    dm_wake_stats(line, sizeof line, 1); assert(!strstr(line, "allocator retry sleeps"));
    puts("PASS: lock-word sleeps counted on the threads line, not red; other sites and long sleeps not counted; the next window without new ones has no field");
    // DM_ALLOC_RETRY_LOG=0: nothing, no line
    reset("0", dm_main_build());
    calls(3, 200000, chain(via, 3), SDK(0x6d6448)); calls(2, 200000, chain(via, 3), MAIN(0x12884a4));
    assert(g_nlog == 0 && g_ar_n == 0 && g_aw_n == 0 && g_ar_on == 0); puts("PASS: DM_ALLOC_RETRY_LOG=0 turns it off");
    // another main build: off, with a red line once
    reset(NULL, "0123456789abcdef0123456789abcdef");
    calls(3, 200000, chain(via, 3), SDK(0x6d6448));
    assert(g_ar_n == 0 && count("[RED] alloc_retry_lr: main's build") == 1 && count("[RED] heap full") == 0); puts("PASS: another main build: not logged, one red line");
    puts("allocator retries (alloc_retry_lr / alloc_wait_lr): all checks passed");
    return 0;
}
