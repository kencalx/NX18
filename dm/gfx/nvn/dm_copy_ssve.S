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

// size_t dm_ssve_zero_sparse(void *page_aligned_dst, size_t page_aligned_len)
// Scans 4 KiB-aligned pages at 256 B/cyc (4-vector ld1d + 4-vector UMAX) and non-temporally zeroes (stnt1b) only dirty
// 4 KiB pages. Uses a 64 KiB coarse zero check (1 SME->core flag check per 64 KiB) to avoid per-4 KiB pipeline drains
// on sparse clean regions, falling back to exact 4 KiB page granularity only on dirty 64 KiB superblocks.
// Returns the count of dirty 4 KiB pages zeroed. Processed in 256 KiB outer chunks (smstart sm .. smstop sm, ZA off).
    .globl _dm_ssve_zero_sparse
    .p2align 4
_dm_ssve_zero_sparse:
    and x1, x1, #-4096
    cbz x1, 9f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x2, #0                   // dirty 4 KiB page count
    mov x7, #0x40000             // 256 KiB outer chunk
    mov x9, #0x10000             // 64 KiB coarse superblock
1:  cmp x1, x7
    csel x3, x1, x7, lo          // x3 = min(remaining, 256 KiB)
    sub x1, x1, x3
    smstart sm
    rdsvl x4, #4                 // 4 * VL (256 B on SVL=64)
    ptrue p0.d
    ptrue pn8.d
    ptrue pn9.b
    mov z8.d, #0
    mov z9.d, #0
    mov z10.d, #0
    mov z11.d, #0
2:  cmp x3, x9                   // >= 64 KiB left in chunk? Try coarse 64 KiB clean skip (1 flag check / 64 KiB)
    b.lo 20f
    mov x6, x0
    mov x5, x9
    ld1d {z4.d-z7.d}, pn8/z, [x6]
    add x6, x6, x4
    subs x5, x5, x4
    b.ls 12f
11: ld1d {z0.d-z3.d}, pn8/z, [x6]
    umax {z4.d-z7.d}, {z4.d-z7.d}, {z0.d-z3.d}
    add x6, x6, x4
    subs x5, x5, x4
    b.hi 11b
12: umax {z4.d-z5.d}, {z4.d-z5.d}, {z6.d-z7.d}
    umax z4.d, p0/m, z4.d, z5.d
    cmpne p1.d, p0/z, z4.d, #0
    b.none 19f                   // entire 64 KiB superblock is clean: 0 stores!
    mov x8, x9                   // dirty 64 KiB superblock: scan exact 4 KiB sub-pages
    b 21f
19: add x0, x0, x9
    subs x3, x3, x9
    b.hi 2b
    b 29f
20: mov x8, x3                   // tail < 64 KiB: scan exact 4 KiB pages
21: mov x6, x0                   // per-4 KiB-page exact scan
    mov x5, #4096
    ld1d {z4.d-z7.d}, pn8/z, [x6]
    add x6, x6, x4
    subs x5, x5, x4
    b.ls 23f
22: ld1d {z0.d-z3.d}, pn8/z, [x6]
    umax {z4.d-z7.d}, {z4.d-z7.d}, {z0.d-z3.d}
    add x6, x6, x4
    subs x5, x5, x4
    b.hi 22b
23: umax {z4.d-z5.d}, {z4.d-z5.d}, {z6.d-z7.d}
    umax z4.d, p0/m, z4.d, z5.d
    cmpne p1.d, p0/z, z4.d, #0
    b.none 25f
    mov x6, x0                   // dirty 4 KiB page: non-temporal zero fill
    mov x5, #4096
24: stnt1b {z8.b-z11.b}, pn9, [x6]
    add x6, x6, x4
    subs x5, x5, x4
    b.hi 24b
    add x2, x2, #1
25: add x0, x0, #4096
    sub x3, x3, #4096
    subs x8, x8, #4096
    b.hi 21b
    cbnz x3, 2b
29: smstop sm
    cbnz x1, 1b
    mov x0, x2
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
    ret
9:  mov x0, #0
    ret

// int dm_ssve_has_nonfinite(const void *data, size_t byte_len, int elem_bytes)
// Read-only SME2 scan for NaN / Inf in FP16 (elem_bytes == 2, +Inf/NaN >= 0x7c00 signed, -Inf/NaN >= 0xfc00 unsigned)
// or FP32 (elem_bytes == 4, +Inf/NaN >= 0x7f800000 signed, -Inf/NaN >= 0xff800000 unsigned).
// Runs 3 SSVE ops per 256 B (4-vector load + 4-vector SMAX + 4-vector UMAX) across 16 KiB blocks, checking flags once
// per 16 KiB, and handles any < 4*VL tail via whilelo predicated loads. Returns 1 on first non-finite element, else 0.
    .globl _dm_ssve_has_nonfinite
    .p2align 4
_dm_ssve_has_nonfinite:
    cmp w2, #2
    b.eq 10f
    cmp w2, #4
    b.eq 30f
    mov w0, #-1
    ret

10: bic x1, x1, #1               // FP16: floor to whole 2-byte elements
    cbz x1, 90f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #0x40000             // 256 KiB outer chunk
    mov w8, #0x7c00              // FP16 +Inf/+NaN threshold (signed >=) & exponent mask
    mov w9, #0xfc00              // FP16 -Inf/-NaN threshold (unsigned >=)
11: cmp x1, x7
    csel x3, x1, x7, lo
    sub x1, x1, x3
    smstart sm
    rdsvl x4, #4                 // 4 * VL (256 B on SVL=64)
    ptrue p0.h
    ptrue pn8.h
    dup z8.h, w8
    dup z9.h, w9
12: cmp x3, x4
    b.lo 15f
    sub x6, x4, #1
    bic x5, x3, x6               // full 256 KiB chunk (multiple of 4*VL): 1 flag check per 256 KiB!
    sub x3, x3, x5
    mov z4.d, #0
    mov z5.d, #0
    mov z6.d, #0
    mov z7.d, #0
    mov z12.d, #0
    mov z13.d, #0
    mov z14.d, #0
    mov z15.d, #0
13: ld1h {z0.h-z3.h}, pn8/z, [x0]
    smax {z4.h-z7.h}, {z4.h-z7.h}, {z0.h-z3.h}
    umax {z12.h-z15.h}, {z12.h-z15.h}, {z0.h-z3.h}
    add x0, x0, x4
    subs x5, x5, x4
    b.hi 13b
    smax {z4.h-z5.h}, {z4.h-z5.h}, {z6.h-z7.h}
    smax z4.h, p0/m, z4.h, z5.h
    umax {z12.h-z13.h}, {z12.h-z13.h}, {z14.h-z15.h}
    umax z12.h, p0/m, z12.h, z13.h
    cmpge p1.h, p0/z, z4.h, z8.h
    cmphs p2.h, p0/z, z12.h, z9.h
    orrs p1.b, p0/z, p1.b, p2.b
    b.any 80f
    cbnz x3, 15f
    b 17f
15: lsr x5, x3, #1               // remaining halfword count (< 4*VL bytes)
    mov x6, #0
16: whilelo p1.h, x6, x5
    b.none 17f
    ld1h {z0.h}, p1/z, [x0, x6, lsl #1]
    and z0.d, z0.d, z8.d
    cmpeq p2.h, p1/z, z0.h, z8.h
    b.any 80f
    inch x6
    b 16b
17: smstop sm
    cbnz x1, 11b
    mov w0, #0
    b 81f

30: bic x1, x1, #3               // FP32: floor to whole 4-byte elements
    cbz x1, 90f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #0x40000             // 256 KiB outer chunk
    movz w8, #0x7f80, lsl #16    // FP32 +Inf/+NaN threshold 0x7f800000
    movz w9, #0xff80, lsl #16    // FP32 -Inf/-NaN threshold 0xff800000
31: cmp x1, x7
    csel x3, x1, x7, lo
    sub x1, x1, x3
    smstart sm
    rdsvl x4, #4
    ptrue p0.s
    ptrue pn8.s
    dup z8.s, w8
    dup z9.s, w9
32: cmp x3, x4
    b.lo 35f
    sub x6, x4, #1
    bic x5, x3, x6               // full 256 KiB chunk (multiple of 4*VL): 1 flag check per 256 KiB!
    sub x3, x3, x5
    mov z4.d, #0
    mov z5.d, #0
    mov z6.d, #0
    mov z7.d, #0
    mov z12.d, #0
    mov z13.d, #0
    mov z14.d, #0
    mov z15.d, #0
33: ld1w {z0.s-z3.s}, pn8/z, [x0]
    smax {z4.s-z7.s}, {z4.s-z7.s}, {z0.s-z3.s}
    umax {z12.s-z15.s}, {z12.s-z15.s}, {z0.s-z3.s}
    add x0, x0, x4
    subs x5, x5, x4
    b.hi 33b
    smax {z4.s-z5.s}, {z4.s-z5.s}, {z6.s-z7.s}
    smax z4.s, p0/m, z4.s, z5.s
    umax {z12.s-z13.s}, {z12.s-z13.s}, {z14.s-z15.s}
    umax z12.s, p0/m, z12.s, z13.s
    cmpge p1.s, p0/z, z4.s, z8.s
    cmphs p2.s, p0/z, z12.s, z9.s
    orrs p1.b, p0/z, p1.b, p2.b
    b.any 80f
    cbnz x3, 35f
    b 37f
35: lsr x5, x3, #2               // remaining word count (< 4*VL bytes)
    mov x6, #0
36: whilelo p1.s, x6, x5
    b.none 37f
    ld1w {z0.s}, p1/z, [x0, x6, lsl #2]
    and z0.d, z0.d, z8.d
    cmpeq p2.s, p1/z, z0.s, z8.s
    b.any 80f
    incw x6
    b 36b
37: smstop sm
    cbnz x1, 31b
    mov w0, #0
    b 81f

80: smstop sm
    mov w0, #1
81: ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
    ret
90: mov w0, #0
    ret

// void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride)
// Deswizzles num_gobs_x horizontal Tegra X1 512 B GOBs (64 B x 8 rows, spaced by gob_stride) into 8 linear rows
// at dst_row0 + r*pitch (r = 0..7) via 2 strided 4-vector loads + 8 2-register TBL shuffles + 8 64 B normal stores (st1b, avoiding half-line NT RMWs on 128 B Shared LL cache lines).
// Preconditions: SVL == 64 B (Apple Silicon SME), dst_row0 and pitch 64 B-aligned, dst pages disjoint from core dirty lines.
    .globl _dm_ssve_deswizzle_gobs
    .p2align 4
_dm_ssve_deswizzle_gobs:
    cbz x3, 9f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    add x5, x0, x1               // r1
    add x6, x5, x1               // r2
    add x7, x6, x1               // r3
    add x8, x7, x1               // r4
    add x9, x8, x1               // r5
    add x10, x9, x1              // r6
    add x11, x10, x1             // r7
    mov x12, #0                  // byte offset along each linear row (0, 64, 128, ...)
    mov x13, #512                // max 512 GOBs (256 KiB) per smstart/smstop chunk
1:  cmp x3, x13
    csel x14, x3, x13, lo        // x14 = GOBs in this chunk
    sub x3, x3, x14
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    // Build .d TBL index vectors purely in registers (zero stack/memory access):
    //   z30.d = {0, 1, 4, 5, 8, 9, 12, 13}  (even rows: r0, r2, r4, r6)
    //   z31.d = {2, 3, 6, 7, 10, 11, 14, 15} (odd rows:  r1, r3, r5, r7)
    index z29.d, #0, #1
    mov z30.d, z29.d
    and z30.d, z30.d, #-2
    add z30.d, z30.d, z29.d
    mov z31.d, z30.d
    add z31.d, z31.d, #2
2:  ld1b {z0.b, z4.b, z8.b, z12.b}, pn8/z, [x2]
    ld1b {z1.b, z5.b, z9.b, z13.b}, pn8/z, [x2, #4, mul vl]
    tbl z16.d, {z0.d, z1.d}, z30.d
    tbl z17.d, {z0.d, z1.d}, z31.d
    tbl z18.d, {z4.d, z5.d}, z30.d
    tbl z19.d, {z4.d, z5.d}, z31.d
    tbl z20.d, {z8.d, z9.d}, z30.d
    tbl z21.d, {z8.d, z9.d}, z31.d
    tbl z22.d, {z12.d, z13.d}, z30.d
    tbl z23.d, {z12.d, z13.d}, z31.d
    st1b {z16.b}, p0, [x0, x12]
    st1b {z17.b}, p0, [x5, x12]
    st1b {z18.b}, p0, [x6, x12]
    st1b {z19.b}, p0, [x7, x12]
    st1b {z20.b}, p0, [x8, x12]
    st1b {z21.b}, p0, [x9, x12]
    st1b {z22.b}, p0, [x10, x12]
    st1b {z23.b}, p0, [x11, x12]
    add x12, x12, #64
    add x2, x2, x4
    subs x14, x14, #1
    b.ne 2b
    smstop sm
    cbnz x3, 1b
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
9:  ret
#endif
