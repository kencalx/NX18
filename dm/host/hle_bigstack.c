// Big-stack entry (hle.h HLE_FORCE_BIG): a take-over function runs directly on the stack of the guest thread that calls it, and the stack a game gives a thread can be small --
// the save thread of Super Mario 3D World + Bowser's Fury has only 8 KB (CreateThread stack top 0x…9fe0, crash 0x21a0 below it); when it calls fs::MountSaveData,
// the host's mount path (two 1 KB-class path buffers in h_fs_MountSave + two 1100-byte ones in mount_ex + snprintf) ran past the stack bottom, SIGBUS in __vfprintf.
// On hardware this call is one IPC that needs a few hundred bytes of stack; the host's file system take-overs size their buffers by PATH_MAX, and one file open takes 6-7 KB (-fstack-usage: OpenFile 1.3 KB -> host_path_ex 1.9 KB -> path_component 3.2 KB).
// How: what gets registered is a static stub (one per take-over function, which loads the implementation's address into x16 and jumps to dm_bigstack_enter). The entry looks at the current sp: inside the guest address block (a guest thread stack)
// it switches to this thread's host stack (512 KB, mapped on first use, with a guard page), calls the implementation with x0-x8 / d0-d7 untouched, and switches back after it returns; outside the guest block (a host thread, or already on the host stack) it jumps straight through.
// The implementation's own return address is then the instruction after the entry's call, not the game's call site: the entry keeps the game's return address beside the saved sp at the top of the host stack,
// and dm_bigstack_caller (hle.h) gives it back, so take-overs that log their call site (audio Start / Stop / Close) name the game's code on either path.
// Only register arguments are carried over: functions with more than 8 integer / 8 floating-point arguments, or variadic ones reading from the stack, cannot use it.
// iOS does not allow generating executable code at run time, so the stubs are generated at compile time by the macro, not written at run time as DM_HLECOUNT does
// Log lines take the same entry (dm_log below, dm.h LOG): any take-over may log, and formatting one line takes about 2.7 KB of stack, so a line logged on a guest stack is
// written on the host stack whether or not its take-over is registered through HLE_FORCE_BIG (the controller applet's stand-in from a game thread of Drag x Drive, PR #1943)
#include <stdatomic.h>
#include <time.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#define DM_LOG_IMPL   // dm_log is defined here, not by dm.h's weak definition
#include "dm.h"
#include "dm_gov.h"
#include "dm_line.h"

int dm_guest_as_contains(uintptr_t a);   // hle_svc.c
extern uintptr_t dm_guest_as_base __attribute__((weak));
extern size_t dm_guest_as_size __attribute__((weak));
__attribute__((weak)) uintptr_t dm_guest_as_base = 0;
__attribute__((weak)) size_t dm_guest_as_size = 0;

#define BS_SIZE (512u << 10)
#define BS_GUARD 16384u
static pthread_key_t g_bs_key;
static pthread_once_t g_bs_once = PTHREAD_ONCE_INIT;
DM_LINE(_Atomic uint32_t, g_bs_tier2_ep, 0);
#define g_bs_tier2_ep (g_bs_tier2_ep_line_.g_bs_tier2_ep)
void dm_bigstack_note_tier2_trim(void) {
    atomic_fetch_add_explicit(&g_bs_tier2_ep, 1u, memory_order_relaxed);
}
static _Thread_local uintptr_t t_bs_top;
static _Thread_local uint32_t t_bs_trim_ep;
static _Thread_local uint32_t t_bs_tier2_ep;
static void bs_free(void *top) {
    t_bs_top = 0;
    t_bs_trim_ep = 0;
    t_bs_tier2_ep = 0;
    if (!top) return;
    // Active-stack teardown guard (LNPANDY/NX2Apple 0050, MIT): if a thread terminates while still
    // executing on its own bigstack, skip munmap instead of unmapping the active stack frame.
    uintptr_t base = (uintptr_t)top - BS_SIZE - BS_GUARD;
    uintptr_t end = (uintptr_t)top;
#if defined(__aarch64__)
    uintptr_t sp;
    __asm__ volatile("mov %0, sp" : "=r"(sp));
#else
    volatile uint8_t probe = 0;
    uintptr_t sp = (uintptr_t)&probe;
#endif
    if (sp >= base && sp < end) return;
    munmap((void *)base, BS_SIZE + BS_GUARD);
}
static void bs_init(void) { if (pthread_key_create(&g_bs_key, bs_free)) die("big stack pthread_key_create"); }

// sp inside the guest address block -> the top of this thread's host stack (16-byte aligned); otherwise 0 (no switch)
uintptr_t dm_bigstack_top(uintptr_t sp);
uintptr_t dm_bigstack_top(uintptr_t sp) {
    uintptr_t cached = t_bs_top;
    if (cached && sp - (cached - BS_SIZE) <= BS_SIZE) return 0;
    size_t as_size = __atomic_load_n(&dm_guest_as_size, __ATOMIC_ACQUIRE);
    if (__builtin_expect(as_size != 0, 1)) {
        if ((sp - dm_guest_as_base) >= as_size) return 0;
    } else {
        if (!dm_guest_as_contains(sp)) return 0;
    }
    if (cached) {
        int do_trim = 0;
        uint32_t t2_ep = atomic_load_explicit(&g_bs_tier2_ep, memory_order_relaxed);
        if (__builtin_expect(t2_ep != t_bs_tier2_ep, 0)) {
            t_bs_tier2_ep = t2_ep;
            do_trim = 1;
        }
#ifndef NX_DM_GOV_STRONG
        if (&dm_gov_ctrl_line_)
#endif
        {
            uint32_t ep = atomic_load_explicit(&dm_gov_ctrl_line_.trim_epoch, memory_order_relaxed);
            if (__builtin_expect(ep != t_bs_trim_ep, 0)) {
                t_bs_trim_ep = ep;
                if (atomic_load_explicit(&dm_gov_ctrl_line_.trim_tier, memory_order_relaxed) >= 2u) {
                    do_trim = 1;
                }
            }
        }
        if (__builtin_expect(do_trim, 0)) {
            (void)madvise((void *)(cached - BS_SIZE), BS_SIZE - 65536u, MADV_FREE_REUSABLE);
        }
        return cached;
    }
    pthread_once(&g_bs_once, bs_init);
    uint8_t *top = pthread_getspecific(g_bs_key);
    if (!top) {
        uint8_t *m = mmap(NULL, BS_SIZE + BS_GUARD, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (m == MAP_FAILED) { fputs("[dm] [RED] big stack mapping failed, staying on the guest stack this time\n", stderr); return 0; }   // not LOG: its dm_log comes back here for a stack
        mprotect(m, BS_GUARD, PROT_NONE);   // guard page: running off the host stack itself crashes here instead of quietly corrupting another mapping
        top = m + BS_GUARD + BS_SIZE;
        pthread_setspecific(g_bs_key, top);
    }
    t_bs_top = (uintptr_t)top;
    t_bs_tier2_ep = atomic_load_explicit(&g_bs_tier2_ep, memory_order_relaxed);
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_ctrl_line_)
#endif
    {
        t_bs_trim_ep = atomic_load_explicit(&dm_gov_ctrl_line_.trim_epoch, memory_order_relaxed);
    }
    return (uintptr_t)top;
}

// x16 = implementation. Frame (on the original stack, 0xa0 bytes): +0x00 x0-x8, x16, +0x50 d0-d7, +0x90 x29 / x30. After the switch the original sp and the game's return address are stored at the new stack top; the sp is restored when the implementation returns
__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _dm_bigstack_enter\n"
    ".private_extern _dm_bigstack_enter\n"
    "_dm_bigstack_enter:\n"
    "    sub sp, sp, #0xa0\n"
    "    stp x29, x30, [sp, #0x90]\n"
    "    add x29, sp, #0x90\n"
    "    stp x0, x1, [sp, #0x00]\n"
    "    stp x2, x3, [sp, #0x10]\n"
    "    stp x4, x5, [sp, #0x20]\n"
    "    stp x6, x7, [sp, #0x30]\n"
    "    stp x8, x16, [sp, #0x40]\n"
    "    stp d0, d1, [sp, #0x50]\n"
    "    stp d2, d3, [sp, #0x60]\n"
    "    stp d4, d5, [sp, #0x70]\n"
    "    stp d6, d7, [sp, #0x80]\n"
    "    mov x0, sp\n"
    "    bl _dm_bigstack_top\n"
    "    mov x17, x0\n"
    "    ldp x0, x1, [sp, #0x00]\n"
    "    ldp x2, x3, [sp, #0x10]\n"
    "    ldp x4, x5, [sp, #0x20]\n"
    "    ldp x6, x7, [sp, #0x30]\n"
    "    ldp x8, x16, [sp, #0x40]\n"
    "    ldp d0, d1, [sp, #0x50]\n"
    "    ldp d2, d3, [sp, #0x60]\n"
    "    ldp d4, d5, [sp, #0x70]\n"
    "    ldp d6, d7, [sp, #0x80]\n"
    "    cbz x17, 1f\n"
    "    mov x9, sp\n"
    "    ldr x10, [x9, #0x98]\n"
    "    mov sp, x17\n"
    "    stp x9, x10, [sp, #-16]!\n"
    "    blr x16\n"
    ".globl _dm_bigstack_ret\n"
    ".private_extern _dm_bigstack_ret\n"
    ".alt_entry _dm_bigstack_ret\n"
    "_dm_bigstack_ret:\n"
    "    ldr x9, [sp]\n"
    "    mov sp, x9\n"
    "    ldp x29, x30, [sp, #0x90]\n"
    "    add sp, sp, #0xa0\n"
    "    ret\n"
    "1:\n"
    "    ldp x29, x30, [sp, #0x90]\n"
    "    add sp, sp, #0xa0\n"
    "    br x16\n");

// The return address inside an implementation that came through the switch is _dm_bigstack_ret; the game's own is in the slot the entry stored below this thread's host stack top. Only the outermost
// take-over of a thread switches (a nested one already runs off the guest block and is jumped to directly), so that slot belongs to the call in progress
void *dm_bigstack_caller(void *ra) {
    extern const char dm_bigstack_ret[];
    if (ra != (void *)dm_bigstack_ret) return ra;
    void **top = (void **)t_bs_top;
    if (!top) top = pthread_getspecific(g_bs_key);
    return top ? top[-1] : ra;
}

// A log line (dm.h LOG). The variable arguments stay where the caller put them (on its stack, which stays mapped); only the formatting moves: log_emit is entered through
// dm_bigstack_enter as a take-over is, with the argument list by address, so on a guest stack it runs on the host stack and anywhere else it is jumped to directly
// Privacy: the home folder in a line becomes ~, so a shared log names neither the Mac's account (/Users/<name>) nor the iOS app's data container (its UUID). A match must be the
// whole folder (followed by '/' or a character a folder name does not end in) and not the inside of a longer path; a "/private" in front of it goes too (iOS reports /var/mobile/... and
// /private/var/mobile/... for the same folder). In place, the line only shortens; returns its new length
size_t dm_log_tilde(char *s, size_t n, const char *home, size_t hn) {
    while (hn > 1 && home[hn - 1] == '/') hn--;
    if (!strncmp(home, "/private/", 9)) { home += 8; hn -= 8; }
    if (hn < 2 || n < hn) return n;
    size_t r = 0, w = 0;
#define LT_NAME(c) (((c) >= 'a' && (c) <= 'z') || ((c) >= 'A' && (c) <= 'Z') || ((c) >= '0' && (c) <= '9') || (c) == '.' || (c) == '-' || (c) == '_')
    while (r < n) {
        if (s[r] == home[0] && r + hn <= n && !memcmp(s + r, home, hn) && (r + hn == n || !LT_NAME(s[r + hn]))) {
            size_t b = w; if (b >= 8 && !memcmp(s + b - 8, "/private", 8)) b -= 8;
            if (!b || !(LT_NAME(s[b - 1]) || s[b - 1] == '/')) { w = b; s[w++] = '~'; r += hn; continue; }
        }
        s[w++] = s[r++];
    }
#undef LT_NAME
    return w;
}
static const char *g_log_home; static size_t g_log_home_n;
static pthread_once_t g_log_home_once = PTHREAD_ONCE_INIT;
static void log_home_init(void) { const char *h = getenv("HOME"); if (h && strlen(h) > 1) { g_log_home = strdup(h); g_log_home_n = strlen(h); } }
static void log_emit(const char *fmt, va_list *ap) __attribute__((used));
static void log_emit(const char *fmt, va_list *ap) {
    pthread_once(&g_log_home_once, log_home_init);
    char buf[4096], *s = buf; va_list cp; va_copy(cp, *ap);
    int n = vsnprintf(buf, sizeof buf, fmt, *ap);
    if (n >= (int)sizeof buf && (s = malloc((size_t)n + 1))) vsnprintf(s, (size_t)n + 1, fmt, cp); else if (n >= (int)sizeof buf) { s = buf; n = (int)sizeof buf - 1; }
    va_end(cp);
    size_t len = n < 0 ? 0 : (size_t)n;
    if (g_log_home) len = dm_log_tilde(s, len, g_log_home, g_log_home_n);
    flockfile(stderr); fwrite(s, 1, len, stderr); fputc('\n', stderr); funlockfile(stderr);
    if (s != buf) free(s);
}
void log_emit_bs(const char *fmt, va_list *ap);
__asm__(".text\n.p2align 2\n.globl _log_emit_bs\n.private_extern _log_emit_bs\n_log_emit_bs:\n"
        "    adrp x16, _log_emit@PAGE\n    add x16, x16, _log_emit@PAGEOFF\n    b _dm_bigstack_enter\n");
// DM_LOG_COST=1 (diagnostic): what the log itself costs, for a run with many logging switches on (the owner's all-data runs of 2026-11-18): every 5 s one line with the lines
// written, the time spent writing them (formatting, the lock, the write) per second of the run, the slowest single line and how many lines took over 1 ms, all threads together.
// Two clock reads a line while on, one relaxed load while off
// Read again every 256th line only until host_preload() calls dm_log_env_ready() (the first lines come before the app applies env.txt); once frozen, every call is one relaxed atomic load with zero getenv calls.
static _Atomic int g_lc_state = -1;   // -1 unread, 0 off (pre-env), 1 on, 2 frozen off
void dm_log_env_ready(void) {
    const char *e = getenv("DM_LOG_COST");
    atomic_store_explicit(&g_lc_state, (e && *e == '1') ? 1 : 2, memory_order_relaxed);
}
static int log_cost_on(void) {
    int x = atomic_load_explicit(&g_lc_state, memory_order_relaxed);
    if (x > 0) return x == 1;
    static _Atomic uint32_t n;
    if (x < 0 || !(atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) & 255)) {
        const char *e = getenv("DM_LOG_COST");
        x = (e && *e == '1') ? 1 : 0;
        int cur = atomic_load_explicit(&g_lc_state, memory_order_relaxed);
        if (cur <= 0) atomic_compare_exchange_strong_explicit(&g_lc_state, &cur, x, memory_order_relaxed, memory_order_relaxed);
        else return cur == 1;
    }
    return x == 1;
}
static _Atomic uint64_t g_lc_ns, g_lc_lines, g_lc_max, g_lc_slow, g_lc_t0;
static void log_cost_line(const char *fmt, ...) { va_list ap; va_start(ap, fmt); log_emit_bs(fmt, &ap); va_end(ap); }
void dm_log(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    if (!log_cost_on()) { log_emit_bs(fmt, &ap); va_end(ap); return; }
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    log_emit_bs(fmt, &ap);
    va_end(ap);
    const uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), d = t1 - t0;
    atomic_fetch_add_explicit(&g_lc_ns, d, memory_order_relaxed); atomic_fetch_add_explicit(&g_lc_lines, 1, memory_order_relaxed);
    if (d > 1000000) atomic_fetch_add_explicit(&g_lc_slow, 1, memory_order_relaxed);
    uint64_t m = atomic_load_explicit(&g_lc_max, memory_order_relaxed); while (d > m && !atomic_compare_exchange_weak_explicit(&g_lc_max, &m, d, memory_order_relaxed, memory_order_relaxed)) {}
    uint64_t w0 = atomic_load_explicit(&g_lc_t0, memory_order_relaxed);
    if (!w0) { atomic_compare_exchange_strong(&g_lc_t0, &w0, t1); return; }
    if (t1 - w0 < 5000000000ull || !atomic_compare_exchange_strong(&g_lc_t0, &w0, t1)) return;   // one thread reports each window
    const uint64_t ns = atomic_exchange_explicit(&g_lc_ns, 0, memory_order_relaxed), n = atomic_exchange_explicit(&g_lc_lines, 0, memory_order_relaxed),
                   mx = atomic_exchange_explicit(&g_lc_max, 0, memory_order_relaxed), sl = atomic_exchange_explicit(&g_lc_slow, 0, memory_order_relaxed);
    const double s = (t1 - w0) / 1e9;
    log_cost_line("[dm] log cost over %.1f s: %llu lines (%.0f a second), %.2f ms a second writing them (all threads), slowest %.2f ms, %llu over 1 ms (DM_LOG_COST)",
                  s, (unsigned long long)n, n / s, ns / 1e6 / s, mx / 1e6, (unsigned long long)sl);
}
