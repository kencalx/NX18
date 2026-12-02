// Streaming-SVE copy kernel for dm_copy_big (dm_copy.c, which calls it only on a CPU with SME2, on at most one thread at a time, in chunks of at most DMC_CHUNK bytes
// whose pages it has touched first). void dm_ssve_copy(void *dst, const void *src, size_t n): n bytes, the ranges do not overlap, any alignment.
// In streaming mode the SVE loads and stores run on the cluster's SME unit, which has its own path to the L2: four vectors of SVL bytes (64 on the M4 and the A20) per
// iteration, with non-temporal hints (ldnt1b / stnt1b, the multi-vector forms are SME2), then the tail one predicated vector at a time.
// Measured on the M4 Max (NX18-X2.0 a20-items-2026-12-01.md, t_dm_copy bench): 1.3-2.2x memcpy with the source in the caches, 1.0-1.1x from DRAM; the plain stores
// (st1b) and the plain loads and stores (ld1b / st1b) lost to memcpy from DRAM (0.8-1.0x), so they are not used.
// smstart sm / smstop sm zero every Z, P and V register, and d8-d15 are callee-saved (AAPCS64): they are kept on the stack across the switch. smstart sm, not smstart:
// ZA stays off, so a context switch saves no ZA or ZT0 state. No call is made in streaming mode (no NEON or FP there: no FA64 on Apple cores).
#if defined(__aarch64__)
    .arch armv9-a+sme2
    .text
    .globl _dm_ssve_copy
    .p2align 4
_dm_ssve_copy:
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    smstart sm
    rdsvl x3, #4                 // bytes per iteration: 4 vectors
    ptrue pn8.b
    cmp x2, x3
    b.lo 2f
1:  ldnt1b {z0.b-z3.b}, pn8/z, [x1]
    stnt1b {z0.b-z3.b}, pn8, [x0]
    add x1, x1, x3
    add x0, x0, x3
    sub x2, x2, x3
    cmp x2, x3
    b.hs 1b
2:  mov x4, #0                   // the tail: fewer than 4 vectors, a predicated vector at a time
3:  whilelo p1.b, x4, x2
    b.none 4f
    ld1b {z0.b}, p1/z, [x1, x4]
    st1b {z0.b}, p1, [x0, x4]
    incb x4
    b 3b
4:  smstop sm
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
    ret
#endif
