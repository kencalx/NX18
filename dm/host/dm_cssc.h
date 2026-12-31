// Runtime-dispatched FEAT_CSSC scalar kernels (ARMv8.9+/M5/A19+) with -mcpu=apple-m1 fallbacks.
// Hardware functions are isolated with noinline + target("arch=armv8.9-a+cssc") and listed in
// dm/ios/tools/cpu_scan.py RUN_GUARDED so iPad/M1-M4 builds pass strict ISA verification.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int dm_cssc_available(void);

// Compute max and bitwise XOR over a slice of uint16_t lengths (FEC/packet headers).
void dm_cssc_max_xor_u16(const uint16_t *lens, size_t n, uint16_t *out_max, uint16_t *out_xor);

// Branchless batch clamp [lo, hi] for governor/audio/input samples.
void dm_cssc_clamp_i32_batch(const int32_t *in, int32_t *out, size_t n, int32_t lo, int32_t hi);

// Total popcount and index of first set bit across a uint64_t dirty-mask / replay window.
void dm_cssc_ctz_popcnt_u64(const uint64_t *words, size_t n, uint32_t *out_total_pop, int32_t *out_first_bit);

// Direct fallback entry points exposed for differential parity unit tests.
void dm_cssc_max_xor_u16_fb(const uint16_t *lens, size_t n, uint16_t *out_max, uint16_t *out_xor);
void dm_cssc_clamp_i32_batch_fb(const int32_t *in, int32_t *out, size_t n, int32_t lo, int32_t hi);
void dm_cssc_ctz_popcnt_u64_fb(const uint64_t *words, size_t n, uint32_t *out_total_pop, int32_t *out_first_bit);

#ifdef __cplusplus
}
#endif
