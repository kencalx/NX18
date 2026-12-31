// Runtime-dispatched FEAT_CSSC scalar kernels (ARMv8.9+/M5/A19+) with -mcpu=apple-m1 fallbacks.
#include "dm_cssc.h"

#if defined(__APPLE__) && defined(__aarch64__)
#include <pthread.h>
#include <sys/sysctl.h>
#endif

static int g_cssc_flag = 0;

#if defined(__APPLE__) && defined(__aarch64__)
static void cssc_probe_once(void) {
    int val = 0;
    size_t sz = sizeof val;
    if (sysctlbyname("hw.optional.arm.FEAT_CSSC", &val, &sz, NULL, 0) == 0 && val != 0) {
        g_cssc_flag = 1;
    }
}
#endif

int dm_cssc_available(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, cssc_probe_once);
    return g_cssc_flag;
#else
    return 0;
#endif
}

// ---- Portable -mcpu=apple-m1 fallbacks ----

void dm_cssc_max_xor_u16_fb(const uint16_t *lens, size_t n, uint16_t *out_max, uint16_t *out_xor) {
    uint16_t mx = 0, xr = 0;
    for (size_t i = 0; i < n; i++) {
        uint16_t v = lens[i];
        if (v > mx) mx = v;
        xr ^= v;
    }
    if (out_max) *out_max = mx;
    if (out_xor) *out_xor = xr;
}

void dm_cssc_clamp_i32_batch_fb(const int32_t *in, int32_t *out, size_t n, int32_t lo, int32_t hi) {
    for (size_t i = 0; i < n; i++) {
        int32_t v = in[i];
        if (v < lo) v = lo;
        if (v > hi) v = hi;
        out[i] = v;
    }
}

void dm_cssc_ctz_popcnt_u64_fb(const uint64_t *words, size_t n, uint32_t *out_total_pop, int32_t *out_first_bit) {
    uint32_t pop = 0;
    int32_t first = -1;
    for (size_t i = 0; i < n; i++) {
        uint64_t w = words[i];
        if (w == 0) continue;
        if (first < 0) first = (int32_t)(i * 64u) + __builtin_ctzll(w);
        pop += (uint32_t)__builtin_popcountll(w);
    }
    if (out_total_pop) *out_total_pop = pop;
    if (out_first_bit) *out_first_bit = first;
}

// ---- FEAT_CSSC hardware-specialized entry points (RUN_GUARDED in cpu_scan.py) ----

#if defined(__APPLE__) && defined(__aarch64__) && defined(__clang__)

__attribute__((noinline, target("arch=armv8.9-a+cssc")))
void dm_cssc_max_xor_u16_hw(const uint16_t *lens, size_t n, uint16_t *out_max, uint16_t *out_xor) {
    uint32_t mx = 0, xr = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t v = lens[i];
        uint32_t m;
        __asm__("umax %w0, %w1, %w2" : "=r"(m) : "r"(mx), "r"(v));
        mx = m;
        xr ^= v;
    }
    if (out_max) *out_max = (uint16_t)mx;
    if (out_xor) *out_xor = (uint16_t)xr;
}

__attribute__((noinline, target("arch=armv8.9-a+cssc")))
void dm_cssc_clamp_i32_batch_hw(const int32_t *in, int32_t *out, size_t n, int32_t lo, int32_t hi) {
    for (size_t i = 0; i < n; i++) {
        int32_t v = in[i];
        __asm__("smax %w0, %w1, %w2\n\tsmin %w0, %w0, %w3"
                : "=&r"(v)
                : "r"(v), "r"(lo), "r"(hi));
        out[i] = v;
    }
}

__attribute__((noinline, target("arch=armv8.9-a+cssc")))
void dm_cssc_ctz_popcnt_u64_hw(const uint64_t *words, size_t n, uint32_t *out_total_pop, int32_t *out_first_bit) {
    uint32_t pop = 0;
    int32_t first = -1;
    for (size_t i = 0; i < n; i++) {
        uint64_t w = words[i];
        if (w == 0) continue;
        if (first < 0) {
            uint64_t z;
            __asm__("ctz %0, %1" : "=r"(z) : "r"(w));
            first = (int32_t)(i * 64u + z);
        }
        uint64_t c;
        __asm__("cnt %0, %1" : "=r"(c) : "r"(w));
        pop += (uint32_t)c;
    }
    if (out_total_pop) *out_total_pop = pop;
    if (out_first_bit) *out_first_bit = first;
}

#endif

void dm_cssc_max_xor_u16(const uint16_t *lens, size_t n, uint16_t *out_max, uint16_t *out_xor) {
#if defined(__APPLE__) && defined(__aarch64__) && defined(__clang__)
    if (dm_cssc_available()) {
        dm_cssc_max_xor_u16_hw(lens, n, out_max, out_xor);
        return;
    }
#endif
    dm_cssc_max_xor_u16_fb(lens, n, out_max, out_xor);
}

void dm_cssc_clamp_i32_batch(const int32_t *in, int32_t *out, size_t n, int32_t lo, int32_t hi) {
#if defined(__APPLE__) && defined(__aarch64__) && defined(__clang__)
    if (dm_cssc_available()) {
        dm_cssc_clamp_i32_batch_hw(in, out, n, lo, hi);
        return;
    }
#endif
    dm_cssc_clamp_i32_batch_fb(in, out, n, lo, hi);
}

void dm_cssc_ctz_popcnt_u64(const uint64_t *words, size_t n, uint32_t *out_total_pop, int32_t *out_first_bit) {
#if defined(__APPLE__) && defined(__aarch64__) && defined(__clang__)
    if (dm_cssc_available()) {
        dm_cssc_ctz_popcnt_u64_hw(words, n, out_total_pop, out_first_bit);
        return;
    }
#endif
    dm_cssc_ctz_popcnt_u64_fb(words, n, out_total_pop, out_first_bit);
}
