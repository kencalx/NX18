// Portable unit test for dm_spin.h (128-bit overflow-free dm_cnt_ticks_for_freq, yield-mode dm_spin_ge64 / dm_spin_ne64)
// and dm_line.h (128-byte Shared LL cache-line alignment and spacing per Apple Silicon CPU Optimization Guide 5.0).
#include "../dm_line.h"
#include "../dm_spin.h"
#include <stdalign.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int g_checks, g_failed;
#define CHECK(cond, ...)                                                     \
    do {                                                                     \
        g_checks++;                                                          \
        if (!(cond)) {                                                       \
            g_failed++;                                                      \
            fprintf(stderr, "FAIL (%s:%d): ", __FILE__, __LINE__);           \
            fprintf(stderr, __VA_ARGS__);                                    \
            fputc('\n', stderr);                                             \
        }                                                                    \
    } while (0)

DM_LINE(_Atomic uint64_t, t_line_a, 1);
static int t_neighbor_mid = 7;
DM_LINE(_Atomic uint64_t, t_line_b, 2);
DM_LINE_ARR(_Atomic uint64_t, t_line_arr, [4]);

_Static_assert(__alignof__(t_line_a_line_) == 128 && sizeof(t_line_a_line_) == 128,
               "DM_LINE must align and pad a scalar atomic to 128 B");
_Static_assert(__alignof__(t_line_b_line_) == 128 && sizeof(t_line_b_line_) == 128,
               "DM_LINE must align and pad a scalar atomic to 128 B");
_Static_assert(__alignof__(t_line_arr_line_) == 128 && sizeof(t_line_arr_line_) == 128,
               "DM_LINE_ARR must align and pad a 32 B array to 128 B");

static uint64_t ref_cnt_ticks(uint64_t ns, uint64_t freq) {
    if (freq == 1000000000ull) return ns;
    return (ns / 1000000000ull) * freq + ((ns % 1000000000ull) * freq) / 1000000000ull;
}

static uintptr_t abs_diff(uintptr_t a, uintptr_t b) { return a >= b ? a - b : b - a; }

static void test_cnt_ticks(void) {
    static const uint64_t freqs[] = {
        0ull,
        1ull,
        19200000ull,     // 19.2 MHz
        24000000ull,     // 24 MHz (Apple Silicon M1-M3 / older macOS timebase)
        125000000ull,    // 125 MHz
        1000000000ull,   // 1 GHz (Apple Silicon M4+ / macOS 27 timebase)
    };
    static const uint64_t cases[] = {
        0ull,
        1ull,
        41ull,
        42ull,
        1000ull,
        1000000ull,
        1000000000ull,        // 1 s
        768614336404ull,      // max ns before old 64-bit ns*24MHz wrapped
        768614336405ull,      // first ns where old 64-bit (ns*24MHz)/1e9 wrapped to 0
        1000000000000ull,     // 1000 s (1e12 ns)
        UINT64_MAX / 2ull,
        UINT64_MAX - 1ull,
        UINT64_MAX,
    };

    for (size_t fi = 0; fi < sizeof freqs / sizeof freqs[0]; fi++) {
        uint64_t f = freqs[fi];
        uint64_t prev = 0;
        for (size_t ci = 0; ci < sizeof cases / sizeof cases[0]; ci++) {
            uint64_t ns = cases[ci];
            uint64_t got = dm_cnt_ticks_for_freq(ns, f);
            uint64_t exp = ref_cnt_ticks(ns, f);
            CHECK(got == exp, "freq=%llu ns=%llu: got=%llu exp=%llu",
                  (unsigned long long)f, (unsigned long long)ns,
                  (unsigned long long)got, (unsigned long long)exp);
            CHECK(got >= prev, "monotonicity violated at freq=%llu ns=%llu: %llu < %llu",
                  (unsigned long long)f, (unsigned long long)ns,
                  (unsigned long long)got, (unsigned long long)prev);
            prev = got;
        }
    }

    // Exact spot checks for 24 MHz and 1 GHz (including past the 768.6 s 64-bit wrap boundary)
    CHECK(dm_cnt_ticks_for_freq(0ull, 24000000ull) == 0ull, "24 MHz ns=0");
    CHECK(dm_cnt_ticks_for_freq(1ull, 24000000ull) == 0ull, "24 MHz ns=1");
    CHECK(dm_cnt_ticks_for_freq(1000000000ull, 24000000ull) == 24000000ull, "24 MHz ns=1e9");
    CHECK(dm_cnt_ticks_for_freq(768614336405ull, 24000000ull) == 18446744073ull, "24 MHz wrap boundary");
    CHECK(dm_cnt_ticks_for_freq(1000000000000ull, 24000000ull) == 24000000000ull, "24 MHz ns=1e12");
    CHECK(dm_cnt_ticks_for_freq(UINT64_MAX / 2ull, 24000000ull) == 221360928884514619ull, "24 MHz UINT64_MAX/2");
    CHECK(dm_cnt_ticks_for_freq(UINT64_MAX, 24000000ull) == 442721857769029238ull, "24 MHz UINT64_MAX");

    CHECK(dm_cnt_ticks_for_freq(0ull, 1000000000ull) == 0ull, "1 GHz ns=0");
    CHECK(dm_cnt_ticks_for_freq(1ull, 1000000000ull) == 1ull, "1 GHz ns=1");
    CHECK(dm_cnt_ticks_for_freq(1000000000ull, 1000000000ull) == 1000000000ull, "1 GHz ns=1e9");
    CHECK(dm_cnt_ticks_for_freq(1000000000000ull, 1000000000ull) == 1000000000000ull, "1 GHz ns=1e12");
    CHECK(dm_cnt_ticks_for_freq(UINT64_MAX / 2ull, 1000000000ull) == UINT64_MAX / 2ull, "1 GHz UINT64_MAX/2");
    CHECK(dm_cnt_ticks_for_freq(UINT64_MAX, 1000000000ull) == UINT64_MAX, "1 GHz UINT64_MAX");
}

static void test_spin_yield_mode(void) {
    // Force yield fallback mode deterministically across all platforms.
    __atomic_store_n(&dm_spin_v, 0, __ATOMIC_RELAXED);
    CHECK(dm_spin_wfet() == 0, "forced yield mode must return 0 from dm_spin_wfet()");

    _Atomic uint64_t word = 10;
    CHECK(dm_spin_ge64(&word, 10, 10000ull, 64) == 1, "ge64 equal must succeed");
    CHECK(dm_spin_ge64(&word, 5, 10000ull, 64) == 1, "ge64 greater must succeed");
    CHECK(dm_spin_ge64(&word, 11, 10000ull, 32) == 0, "ge64 unmet must fail after yield iters");
    CHECK(dm_spin_ge64(&word, 11, 0ull, 0) == 0, "ge64 unmet with 0 iters must fail");

    CHECK(dm_spin_ne64(&word, 9, 10000ull, 64) == 10, "ne64 already different must return current value");
    CHECK(dm_spin_ne64(&word, 10, 10000ull, 32) == 10, "ne64 unchanged must return old value");
    CHECK(dm_spin_ne64(&word, 10, 0ull, 0) == 10, "ne64 unchanged with 0 iters must return old value");

    atomic_store_explicit(&word, 42, memory_order_release);
    CHECK(dm_spin_ge64(&word, 42, 1000ull, 8) == 1, "ge64 sees updated value");
    CHECK(dm_spin_ne64(&word, 10, 1000ull, 8) == 42, "ne64 sees updated value");
}

static void test_dm_line_layout(void) {
    uintptr_t pa = (uintptr_t)&t_line_a_line_;
    uintptr_t pb = (uintptr_t)&t_line_b_line_;
    uintptr_t parr = (uintptr_t)&t_line_arr_line_;
    uintptr_t pmid = (uintptr_t)&t_neighbor_mid;

    CHECK((pa % 128u) == 0, "t_line_a_line_ not 128 B aligned: %p", (void *)pa);
    CHECK((pb % 128u) == 0, "t_line_b_line_ not 128 B aligned: %p", (void *)pb);
    CHECK((parr % 128u) == 0, "t_line_arr_line_ not 128 B aligned: %p", (void *)parr);

    CHECK(abs_diff(pa, pb) >= 128u, "t_line_a and t_line_b within 128 B: diff=%zu", (size_t)abs_diff(pa, pb));
    CHECK(abs_diff(pa, parr) >= 128u, "t_line_a and t_line_arr within 128 B: diff=%zu", (size_t)abs_diff(pa, parr));
    CHECK(abs_diff(pb, parr) >= 128u, "t_line_b and t_line_arr within 128 B: diff=%zu", (size_t)abs_diff(pb, parr));

    // Neighbor must not land in any DM_LINE 128 B cache line.
    CHECK((pmid >> 7) != (pa >> 7), "t_neighbor_mid shares 128 B line with t_line_a");
    CHECK((pmid >> 7) != (pb >> 7), "t_neighbor_mid shares 128 B line with t_line_b");
    CHECK((pmid >> 7) != (parr >> 7), "t_neighbor_mid shares 128 B line with t_line_arr");

    CHECK(atomic_load(&t_line_a_line_.t_line_a) == 1ull, "DM_LINE initializer for t_line_a");
    CHECK(atomic_load(&t_line_b_line_.t_line_b) == 2ull, "DM_LINE initializer for t_line_b");
    atomic_store(&t_line_arr_line_.t_line_arr[3], 99ull);
    CHECK(atomic_load(&t_line_arr_line_.t_line_arr[3]) == 99ull, "DM_LINE_ARR read/write");
    CHECK(t_neighbor_mid == 7, "neighbor value intact");
}

int main(void) {
    test_cnt_ticks();
    test_spin_yield_mode();
    test_dm_line_layout();
    printf("t_w11_spin_line: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
