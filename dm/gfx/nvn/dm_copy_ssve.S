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
    rdsvl x4, #4                 // 4 vectors (256 B on SVL=64)
    rdsvl x5, #8                 // 8 vectors (512 B on SVL=64)
    ptrue pn8.b
    cmp x2, x5
    b.lo 3f
    // Align dst (x0) to a 128-byte Shared LL cache line before non-temporal stores (Guide 5.0 Ch. 5.6.9 / Ch. 6.9.3)
    neg x6, x0
    and x6, x6, #127
    cbz x6, 2f
    mov x7, #0
1:  whilelo p1.b, x7, x6
    b.none 10f
    ld1b {z0.b}, p1/z, [x1, x7]
    st1b {z0.b}, p1, [x0, x7]
    incb x7
    b 1b
10: add x0, x0, x6
    add x1, x1, x6
    sub x2, x2, x6
    cmp x2, x5
    b.lo 3f
    // Main loop: double-buffered 8-vector (512 B) non-temporal stream into aligned 128 B lines
2:  ldnt1b {z0.b-z3.b}, pn8/z, [x1]
    ldnt1b {z4.b-z7.b}, pn8/z, [x1, x4]
    stnt1b {z0.b-z3.b}, pn8, [x0]
    stnt1b {z4.b-z7.b}, pn8, [x0, x4]
    add x1, x1, x5
    add x0, x0, x5
    sub x2, x2, x5
    cmp x2, x5
    b.hs 2b
3:  cmp x2, x4                   // optional 4-vector chunk
    b.lo 4f
    ldnt1b {z0.b-z3.b}, pn8/z, [x1]
    stnt1b {z0.b-z3.b}, pn8, [x0]
    add x1, x1, x4
    add x0, x0, x4
    sub x2, x2, x4
4:  mov x6, #0                   // tail: fewer than 4 vectors, a predicated vector at a time
5:  whilelo p1.b, x6, x2
    b.none 6f
    ld1b {z0.b}, p1/z, [x1, x6]
    st1b {z0.b}, p1, [x0, x6]
    incb x6
    b 5b
6:  smstop sm
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
    ret
#endif
