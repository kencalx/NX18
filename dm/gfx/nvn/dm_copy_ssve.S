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

// ============================================================================
// Wave 62 Track 4 (W62-4): FEAT_SME2 Streaming-SVE BC4 (UNORM/SNORM) &
// BC5 (UNORM/SNORM) Block Texture Decode.
// Placed strictly above _dm_ssve_rgba8_to_nchw4_f16_2d to preserve
// W53/W58/W59/W60/W61 assembly slice invariants.
// ============================================================================

// void dm_ssve_decode_bc45_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type)
// Bit-exact (0-LSB diff vs DX10/NVN spec) FEAT_SME2 SSVE (SVL=64 B) BC4_UNORM(4), BC4_SNORM(5),
// BC5_UNORM(6), BC5_SNORM(7) block texture decoder. Decodes 16 4x4 blocks/iter (1024 B output/iter)
// via ld2w (BC4) / ld4w (BC5), branchless fixed-point div7/div5 palette synthesis, SVE2 2-register
// TBL byte lookup, 4-stage 16x16 .s transpose, and 16 full 64 B stores (with 1..15 block tail).
// Saves d8-d15; ZA stays off (smstart sm / smstop sm).
.macro BC45_AP_DUAL dst_reg, sh, w0_7, w1_7, w0_5, w1_5, is_init
    movprfx z6, z4
    mul z6.s, z6.s, #\w0_7
    movprfx z7, z5
    mul z7.s, z7.s, #\w1_7
    add z6.s, z6.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    movprfx z8, z4
    mul z8.s, z8.s, #\w0_5
    movprfx z9, z5
    mul z9.s, z9.s, #\w1_5
    add z8.s, z8.s, z9.s
    add z8.s, z8.s, #2
    mul z8.s, p0/m, z8.s, z13.s
    lsr z8.s, z8.s, #16
    sel z6.s, p3, z6.s, z8.s
    .if \sh
        lsl z6.s, z6.s, #\sh
    .endif
    .if \is_init
        mov \dst_reg\().d, z6.d
    .else
        orr \dst_reg\().d, \dst_reg\().d, z6.d
    .endif
.endm

.macro BC45_BUILD_PAL w0_reg, lbl_pre, lbl_post
    movprfx z4, \w0_reg
    and z4.s, z4.s, #0xff
    lsr z5.s, \w0_reg\().s, #8
    and z5.s, z5.s, #0xff
    tbz w3, #0, \lbl_pre
    eor z4.s, z4.s, #0x80
    umax z4.s, z4.s, #1
    eor z5.s, z5.s, #0x80
    umax z5.s, z5.s, #1
\lbl_pre:
    cmphi p3.s, p0/z, z4.s, z5.s
    dup z12.s, w10
    dup z13.s, w11
    lsl z6.s, z5.s, #8
    orr z10.d, z4.d, z6.d
    BC45_AP_DUAL z10, 16, 6, 1, 4, 1, 0
    BC45_AP_DUAL z10, 24, 5, 2, 3, 2, 0
    BC45_AP_DUAL z11,  0, 4, 3, 2, 3, 1
    BC45_AP_DUAL z11,  8, 3, 4, 1, 4, 0
    movprfx z6, z4
    mul z6.s, z6.s, #2
    movprfx z7, z5
    mul z7.s, z7.s, #5
    add z6.s, z6.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    dup z8.s, w9
    sel z6.s, p3, z6.s, z8.s
    lsl z6.s, z6.s, #16
    orr z11.d, z11.d, z6.d
    movprfx z7, z5
    mul z7.s, z7.s, #6
    add z6.s, z4.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    mov z8.s, #255
    sel z6.s, p3, z6.s, z8.s
    lsl z6.s, z6.s, #24
    orr z11.d, z11.d, z6.d
    tbz w3, #0, \lbl_post
    lsr z6.b, z10.b, #7
    sub z10.b, z10.b, #1
    add z10.b, z10.b, z6.b
    lsr z6.b, z11.b, #7
    sub z11.b, z11.b, #1
    add z11.b, z11.b, z6.b
\lbl_post:
    zip1 z6.s, z10.s, z11.s
    zip2 z11.s, z10.s, z11.s
    mov z10.d, z6.d
.endm

.macro BC45_PX_R dst, abreg, do_shift
    movprfx z6, \abreg
    and z6.s, z6.s, #7
    add z6.s, z6.s, z14.s
    tbl z7.b, {z10.b, z11.b}, z6.b
    orr \dst\().d, z7.d, z15.d
    .if \do_shift
        lsr \abreg\().s, \abreg\().s, #3
    .endif
.endm

.macro BC45_PX_G dst, abreg, do_shift
    movprfx z6, \abreg
    and z6.s, z6.s, #7
    add z6.s, z6.s, z14.s
    tbl z7.b, {z10.b, z11.b}, z6.b
    lsl z7.s, z7.s, #8
    orr \dst\().d, \dst\().d, z7.d
    .if \do_shift
        lsr \abreg\().s, \abreg\().s, #3
    .endif
.endm

.macro BC45_TRANSPOSE_4GRP r0, r1, r2, r3, bidx
    tbl z0.d, {\r0\().d, \r1\().d}, z12.d
    tbl z1.d, {\r2\().d, \r3\().d}, z12.d
    tbl z2.d, {\r0\().d, \r1\().d}, z13.d
    tbl z3.d, {\r2\().d, \r3\().d}, z13.d
    tbl z4.d, {z0.d, z1.d}, z14.d
    tbl z5.d, {z0.d, z1.d}, z15.d
    tbl z6.d, {z2.d, z3.d}, z14.d
    tbl z7.d, {z2.d, z3.d}, z15.d
    st1b {z4.b}, p1, [x0, #\bidx, mul vl]
    st1b {z5.b}, p1, [x0, #(\bidx + 4), mul vl]
    st1b {z6.b}, p1, [x8, #\bidx, mul vl]
    st1b {z7.b}, p1, [x8, #(\bidx + 4), mul vl]
.endm

.macro BC45_COND_ST reg, base, idx_vl, blk_idx
    cmp x6, #\blk_idx
    b.ls 91f
    st1b {\reg\().b}, p1, [\base, #\idx_vl, mul vl]
91:
.endm

.macro BC45_TRANSPOSE_4GRP_TAIL r0, r1, r2, r3, bidx
    tbl z0.d, {\r0\().d, \r1\().d}, z12.d
    tbl z1.d, {\r2\().d, \r3\().d}, z12.d
    tbl z2.d, {\r0\().d, \r1\().d}, z13.d
    tbl z3.d, {\r2\().d, \r3\().d}, z13.d
    tbl z4.d, {z0.d, z1.d}, z14.d
    tbl z5.d, {z0.d, z1.d}, z15.d
    tbl z6.d, {z2.d, z3.d}, z14.d
    tbl z7.d, {z2.d, z3.d}, z15.d
    BC45_COND_ST z4, x0, \bidx, \bidx
    BC45_COND_ST z5, x0, (\bidx + 4), (\bidx + 4)
    BC45_COND_ST z6, x8, \bidx, (\bidx + 8)
    BC45_COND_ST z7, x8, (\bidx + 4), (\bidx + 12)
.endm

    .globl _dm_ssve_decode_bc45_blocks
    .p2align 4
_dm_ssve_decode_bc45_blocks:
    cbz x0, Lbc45_ret
    cbz x1, Lbc45_ret
    cbz x2, Lbc45_ret
    cmp w3, #4
    b.lt Lbc45_ret
    cmp w3, #7
    b.gt Lbc45_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #2048                // max 2048 blocks (128 KiB output) per smstart/smstop chunk
    and w9, w3, #1               // p6 fallback: 0 (UNORM) or 1 (SNORM, maps -> 0)
    mov w10, #9363               // div7 fixed-point multiplier
    mov w11, #13108              // div5 fixed-point multiplier
    movz w12, #0xff00, lsl #16   // opaque alpha mask 0xFF000000
    mov x13, #128                // src stride per 16 blocks: 128 B (BC4) or 256 B (BC5)
    mov x16, #256
    tst w3, #2
    csel x13, x16, x13, ne
    mov w14, #-256               // 0xFFFFFF00: TBL base mask (bytes 1..3 >= 128 -> zero)
    mov w15, #8                  // +8 bytes per block palette in {z10.b, z11.b}
Lbc45_chunk:
    cmp x2, x7
    csel x4, x2, x7, lo          // x4 = blocks in this chunk
    sub x2, x2, x4
    smstart sm
    ptrue p0.s
    ptrue p1.b
Lbc45_batch:
    mov x5, #16
    cmp x4, x5
    csel x6, x4, x5, lo          // x6 = 1..16 blocks in this batch
    whilelo p2.s, xzr, x6
    tbnz w3, #1, Lbc45_ld5
    ld2w {z0.s, z1.s}, p2/z, [x1]
    b Lbc45_chan0
Lbc45_ld5:
    ld4w {z0.s, z1.s, z2.s, z3.s}, p2/z, [x1]
Lbc45_chan0:
    BC45_BUILD_PAL z0, Lbc45_r_pre, Lbc45_r_post
    index z14.s, w14, w15
    dup z15.s, w12
    lsr z8.s, z0.s, #16
    BC45_PX_R z16, z8, 1
    BC45_PX_R z17, z8, 1
    BC45_PX_R z18, z8, 1
    BC45_PX_R z19, z8, 1
    BC45_PX_R z20, z8, 1
    lsr z8.s, z0.s, #31
    lsl z9.s, z1.s, #1
    orr z8.d, z8.d, z9.d
    BC45_PX_R z21, z8, 1
    BC45_PX_R z22, z8, 1
    BC45_PX_R z23, z8, 1
    BC45_PX_R z24, z8, 1
    BC45_PX_R z25, z8, 1
    BC45_PX_R z26, z8, 1
    BC45_PX_R z27, z8, 1
    BC45_PX_R z28, z8, 1
    BC45_PX_R z29, z8, 1
    BC45_PX_R z30, z8, 1
    lsr z8.s, z1.s, #29
    BC45_PX_R z31, z8, 0
    tbz w3, #1, Lbc45_transpose
    // BC5 channel 1 (G) from (z2, z3) -> OR into byte 1 of z16..z31
    BC45_BUILD_PAL z2, Lbc45_g_pre, Lbc45_g_post
    lsr z8.s, z2.s, #16
    BC45_PX_G z16, z8, 1
    BC45_PX_G z17, z8, 1
    BC45_PX_G z18, z8, 1
    BC45_PX_G z19, z8, 1
    BC45_PX_G z20, z8, 1
    lsr z8.s, z2.s, #31
    lsl z9.s, z3.s, #1
    orr z8.d, z8.d, z9.d
    BC45_PX_G z21, z8, 1
    BC45_PX_G z22, z8, 1
    BC45_PX_G z23, z8, 1
    BC45_PX_G z24, z8, 1
    BC45_PX_G z25, z8, 1
    BC45_PX_G z26, z8, 1
    BC45_PX_G z27, z8, 1
    BC45_PX_G z28, z8, 1
    BC45_PX_G z29, z8, 1
    BC45_PX_G z30, z8, 1
    lsr z8.s, z3.s, #29
    BC45_PX_G z31, z8, 0
Lbc45_transpose:
    // 4-stage 16x16 .s transpose: z16..z31 (pixel-major) -> 16 contiguous 64 B blocks
    trn1 z0.s,  z16.s, z17.s
    trn2 z1.s,  z16.s, z17.s
    trn1 z2.s,  z18.s, z19.s
    trn2 z3.s,  z18.s, z19.s
    trn1 z4.s,  z20.s, z21.s
    trn2 z5.s,  z20.s, z21.s
    trn1 z6.s,  z22.s, z23.s
    trn2 z7.s,  z22.s, z23.s
    trn1 z8.s,  z24.s, z25.s
    trn2 z9.s,  z24.s, z25.s
    trn1 z10.s, z26.s, z27.s
    trn2 z11.s, z26.s, z27.s
    trn1 z12.s, z28.s, z29.s
    trn2 z13.s, z28.s, z29.s
    trn1 z14.s, z30.s, z31.s
    trn2 z15.s, z30.s, z31.s
    trn1 z16.d, z0.d,  z2.d
    trn2 z24.d, z0.d,  z2.d
    trn1 z20.d, z1.d,  z3.d
    trn2 z28.d, z1.d,  z3.d
    trn1 z17.d, z4.d,  z6.d
    trn2 z25.d, z4.d,  z6.d
    trn1 z21.d, z5.d,  z7.d
    trn2 z29.d, z5.d,  z7.d
    trn1 z18.d, z8.d,  z10.d
    trn2 z26.d, z8.d,  z10.d
    trn1 z22.d, z9.d,  z11.d
    trn2 z30.d, z9.d,  z11.d
    trn1 z19.d, z12.d, z14.d
    trn2 z27.d, z12.d, z14.d
    trn1 z23.d, z13.d, z15.d
    trn2 z31.d, z13.d, z15.d
    index z11.d, #0, #1
    mov z14.d, z11.d
    and z14.d, z14.d, #4
    lsr z12.d, z14.d, #1
    add z14.d, z14.d, z11.d
    mov z15.d, z14.d
    add z15.d, z15.d, #4
    mov z10.d, z11.d
    and z10.d, z10.d, #1
    orr z12.d, z12.d, z10.d
    mov z10.d, z11.d
    and z10.d, z10.d, #2
    lsl z10.d, z10.d, #2
    orr z12.d, z12.d, z10.d
    mov z13.d, z12.d
    add z13.d, z13.d, #4
    add x8, x0, #512
    cmp x6, #16
    b.ne Lbc45_tail_store
    BC45_TRANSPOSE_4GRP z16, z17, z18, z19, 0
    BC45_TRANSPOSE_4GRP z20, z21, z22, z23, 1
    BC45_TRANSPOSE_4GRP z24, z25, z26, z27, 2
    BC45_TRANSPOSE_4GRP z28, z29, z30, z31, 3
    add x0, x0, #1024
    add x1, x1, x13
    subs x4, x4, #16
    b.ne Lbc45_batch
    b Lbc45_chunk_done
Lbc45_tail_store:
    BC45_TRANSPOSE_4GRP_TAIL z16, z17, z18, z19, 0
    BC45_TRANSPOSE_4GRP_TAIL z20, z21, z22, z23, 1
    BC45_TRANSPOSE_4GRP_TAIL z24, z25, z26, z27, 2
    BC45_TRANSPOSE_4GRP_TAIL z28, z29, z30, z31, 3
Lbc45_chunk_done:
    smstop sm
    cbnz x2, Lbc45_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lbc45_ret:
    ret
.purgem BC45_AP_DUAL
.purgem BC45_BUILD_PAL
.purgem BC45_PX_R
.purgem BC45_PX_G
.purgem BC45_TRANSPOSE_4GRP
.purgem BC45_COND_ST
.purgem BC45_TRANSPOSE_4GRP_TAIL

// ============================================================================
// Wave 63 Track 4 (W63-4): FEAT_SME2 Streaming-SVE TexAneRestoreNet overlap-add
// accumulation & 1/w -> RGBA8 normalization, I420 -> RGBA8, and I420 UV -> NV12.
// Placed strictly above _dm_ssve_rgba8_to_nchw4_f16_2d to preserve W53..W62 invariants.
// ============================================================================

// Helper macro for 64-pixel FP16 overlap-add accumulation on one RGB channel:
//   d = clean_delta(delta, dz, max)
//   v = clamp(fma(base_u8, 1/255.0h, d), 0.0h, 1.0h)
//   acc = first_visit ? (v * w) : fma(acc, v, w)
.macro W63_TEX_ACCUM_FULL ch_reg, del_ptr, acc_ptr
    ld1h {z4.h, z5.h}, pn9/z, [\del_ptr]
    fabs z10.h, p1/m, z4.h
    fcmge p2.h, p1/z, z10.h, z30.h
    fcmle p2.h, p2/z, z10.h, z31.h
    sel z4.h, p2, z4.h, z28.h
    fabs z11.h, p1/m, z5.h
    fcmge p2.h, p1/z, z11.h, z30.h
    fcmle p2.h, p2/z, z11.h, z31.h
    sel z5.h, p2, z5.h, z28.h
    uunpklo z10.h, \ch_reg\().b
    uunpkhi z11.h, \ch_reg\().b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmla z4.h, p1/m, z10.h, z27.h
    fmla z5.h, p1/m, z11.h, z27.h
    fmaxnm z4.h, p1/m, z4.h, z28.h
    fmaxnm z5.h, p1/m, z5.h, z28.h
    fminnm z4.h, p1/m, z4.h, z29.h
    fminnm z5.h, p1/m, z5.h, z29.h
    tbnz w5, #16, 101f
    ld1h {z6.h, z7.h}, pn9/z, [\acc_ptr]
    fmla z6.h, p1/m, z4.h, z24.h
    fmla z7.h, p1/m, z5.h, z25.h
    st1h {z6.h, z7.h}, pn9, [\acc_ptr]
    b 102f
101:
    fmul z4.h, p1/m, z4.h, z24.h
    fmul z5.h, p1/m, z5.h, z25.h
    st1h {z4.h, z5.h}, pn9, [\acc_ptr]
102:
.endm

.macro W63_TEX_ACCUM_TAIL ch_reg, del_ptr, acc_ptr
    ld1h {z4.h}, p3/z, [\del_ptr]
    ld1h {z5.h}, p4/z, [\del_ptr, #1, mul vl]
    fabs z10.h, p1/m, z4.h
    fcmge p2.h, p1/z, z10.h, z30.h
    fcmle p2.h, p2/z, z10.h, z31.h
    sel z4.h, p2, z4.h, z28.h
    fabs z11.h, p1/m, z5.h
    fcmge p2.h, p1/z, z11.h, z30.h
    fcmle p2.h, p2/z, z11.h, z31.h
    sel z5.h, p2, z5.h, z28.h
    uunpklo z10.h, \ch_reg\().b
    uunpkhi z11.h, \ch_reg\().b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmla z4.h, p1/m, z10.h, z27.h
    fmla z5.h, p1/m, z11.h, z27.h
    fmaxnm z4.h, p1/m, z4.h, z28.h
    fmaxnm z5.h, p1/m, z5.h, z28.h
    fminnm z4.h, p1/m, z4.h, z29.h
    fminnm z5.h, p1/m, z5.h, z29.h
    tbnz w5, #16, 103f
    ld1h {z6.h}, p3/z, [\acc_ptr]
    ld1h {z7.h}, p4/z, [\acc_ptr, #1, mul vl]
    fmla z6.h, p1/m, z4.h, z24.h
    fmla z7.h, p1/m, z5.h, z25.h
    st1h {z6.h}, p3, [\acc_ptr]
    st1h {z7.h}, p4, [\acc_ptr, #1, mul vl]
    b 104f
103:
    fmul z4.h, p1/m, z4.h, z24.h
    fmul z5.h, p1/m, z5.h, z25.h
    st1h {z4.h}, p3, [\acc_ptr]
    st1h {z5.h}, p4, [\acc_ptr, #1, mul vl]
104:
.endm

// void dm_ssve_tex_ane_accum_f16(uint16_t *const acc_planes[3], const uint8_t *base_rgba,
//                                const uint16_t *const delta_planes[3], const uint16_t *wx_f16,
//                                size_t npixels, uint32_t wy_and_flags, uint32_t dz_max_f16_packed)
    .globl _dm_ssve_tex_ane_accum_f16
    .p2align 4
_dm_ssve_tex_ane_accum_f16:
    cbz x0, Lw63_acc_ret
    cbz x1, Lw63_acc_ret
    cbz x2, Lw63_acc_ret
    cbz x4, Lw63_acc_ret
    ldp x8, x9, [x0]
    ldr x10, [x0, #16]
    ldp x11, x12, [x2]
    ldr x13, [x2, #16]
    cbz x8, Lw63_acc_ret
    cbz x9, Lw63_acc_ret
    cbz x10, Lw63_acc_ret
    cbz x11, Lw63_acc_ret
    cbz x12, Lw63_acc_ret
    cbz x13, Lw63_acc_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    cbnz w6, Lw63_acc_w6_chk
    movz w6, #0x1c19
    movk w6, #0x7bff, lsl #16
    b Lw63_acc_w6_ok
Lw63_acc_w6_chk:
    lsr w15, w6, #16
    cbnz w15, Lw63_acc_w6_ok
    movk w6, #0x7bff, lsl #16
Lw63_acc_w6_ok:
    mov x7, #32
Lw63_acc_chunk:
    mov x14, #4096
    cmp x4, x14
    csel x14, x4, x14, lo
    sub x4, x4, x14
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    and w15, w5, #0xffff
    dup z26.h, w15               // wy_f16
    mov z24.d, z26.d
    mov z25.d, z26.d
    mov w15, #0x1c04             // (_Float16)(1.0f / 255.0f)
    dup z27.h, w15
    mov z28.d, #0                // 0.0h
    mov w15, #0x3c00             // 1.0h
    dup z29.h, w15
    and w15, w6, #0xffff
    dup z30.h, w15               // dz_f16
    lsr w15, w6, #16
    dup z31.h, w15               // max_f16
    cmp x14, #64
    b.lo Lw63_acc_tail
Lw63_acc_loop:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x1]
    cbz x3, Lw63_acc_nowx
    ld1h {z24.h, z25.h}, pn9/z, [x3]
    fmul z24.h, p1/m, z24.h, z26.h
    fmul z25.h, p1/m, z25.h, z26.h
    add x3, x3, #128
Lw63_acc_nowx:
    W63_TEX_ACCUM_FULL z0, x11, x8
    W63_TEX_ACCUM_FULL z1, x12, x9
    W63_TEX_ACCUM_FULL z2, x13, x10
    add x1, x1, #256
    add x8, x8, #128
    add x9, x9, #128
    add x10, x10, #128
    add x11, x11, #128
    add x12, x12, #128
    add x13, x13, #128
    sub x14, x14, #64
    cmp x14, #64
    b.hs Lw63_acc_loop
Lw63_acc_tail:
    cbz x14, Lw63_acc_chunk_end
    whilelo p5.b, xzr, x14
    whilelo p3.h, xzr, x14
    whilelo p4.h, x7, x14
    ld4b {z0.b, z1.b, z2.b, z3.b}, p5/z, [x1]
    cbz x3, Lw63_acc_tail_nowx
    ld1h {z24.h}, p3/z, [x3]
    ld1h {z25.h}, p4/z, [x3, #1, mul vl]
    fmul z24.h, p1/m, z24.h, z26.h
    fmul z25.h, p1/m, z25.h, z26.h
    add x3, x3, x14, lsl #1
Lw63_acc_tail_nowx:
    W63_TEX_ACCUM_TAIL z0, x11, x8
    W63_TEX_ACCUM_TAIL z1, x12, x9
    W63_TEX_ACCUM_TAIL z2, x13, x10
    add x1, x1, x14, lsl #2
    add x8, x8, x14, lsl #1
    add x9, x9, x14, lsl #1
    add x10, x10, x14, lsl #1
    add x11, x11, x14, lsl #1
    add x12, x12, x14, lsl #1
    add x13, x13, x14, lsl #1
Lw63_acc_chunk_end:
    smstop sm
    cbnz x4, Lw63_acc_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lw63_acc_ret:
    ret
.purgem W63_TEX_ACCUM_FULL
.purgem W63_TEX_ACCUM_TAIL

// Helper macro for 64-pixel FP16 normalization (acc * sc -> clamp [0, 255] -> frintn -> u8)
.macro W63_TEX_NORM_CHAN ch_reg
    fmul z4.h, p1/m, z4.h, z24.h
    fmul z5.h, p1/m, z5.h, z25.h
    fmaxnm z4.h, p1/m, z4.h, z28.h
    fmaxnm z5.h, p1/m, z5.h, z28.h
    fminnm z4.h, p1/m, z4.h, z29.h
    fminnm z5.h, p1/m, z5.h, z29.h
    frintn z4.h, p1/m, z4.h
    frintn z5.h, p1/m, z5.h
    fcvtzu z4.h, p1/m, z4.h
    fcvtzu z5.h, p1/m, z5.h
    uzp1 \ch_reg\().b, z4.b, z5.b
.endm

// void dm_ssve_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
//                                 const uint16_t *const acc_planes[3], const uint16_t *inv_wx_f16,
//                                 size_t npixels, uint16_t row_sc_f16)
    .globl _dm_ssve_tex_ane_norm_rgba8
    .p2align 4
_dm_ssve_tex_ane_norm_rgba8:
    cbz x0, Lw63_nrm_ret
    cbz x1, Lw63_nrm_ret
    cbz x2, Lw63_nrm_ret
    cbz x4, Lw63_nrm_ret
    ldp x8, x9, [x2]
    ldr x10, [x2, #16]
    cbz x8, Lw63_nrm_ret
    cbz x9, Lw63_nrm_ret
    cbz x10, Lw63_nrm_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #32
Lw63_nrm_chunk:
    mov x14, #4096
    cmp x4, x14
    csel x14, x4, x14, lo
    sub x4, x4, x14
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    and w15, w5, #0xffff
    dup z26.h, w15               // row_sc_f16
    mov z24.d, z26.d
    mov z25.d, z26.d
    mov z28.d, #0                // 0.0h
    mov w15, #0x5bf8             // 255.0h
    dup z29.h, w15
    cmp x14, #64
    b.lo Lw63_nrm_tail
Lw63_nrm_loop:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x1]
    cbz x3, Lw63_nrm_nowx
    ld1h {z24.h, z25.h}, pn9/z, [x3]
    fmul z24.h, p1/m, z24.h, z26.h
    fmul z25.h, p1/m, z25.h, z26.h
    add x3, x3, #128
Lw63_nrm_nowx:
    ld1h {z4.h, z5.h}, pn9/z, [x8]
    W63_TEX_NORM_CHAN z0
    ld1h {z4.h, z5.h}, pn9/z, [x9]
    W63_TEX_NORM_CHAN z1
    ld1h {z4.h, z5.h}, pn9/z, [x10]
    W63_TEX_NORM_CHAN z2
    st4b {z0.b, z1.b, z2.b, z3.b}, p0, [x0]
    add x0, x0, #256
    add x1, x1, #256
    add x8, x8, #128
    add x9, x9, #128
    add x10, x10, #128
    sub x14, x14, #64
    cmp x14, #64
    b.hs Lw63_nrm_loop
Lw63_nrm_tail:
    cbz x14, Lw63_nrm_chunk_end
    whilelo p5.b, xzr, x14
    whilelo p3.h, xzr, x14
    whilelo p4.h, x7, x14
    ld4b {z0.b, z1.b, z2.b, z3.b}, p5/z, [x1]
    cbz x3, Lw63_nrm_tail_nowx
    ld1h {z24.h}, p3/z, [x3]
    ld1h {z25.h}, p4/z, [x3, #1, mul vl]
    fmul z24.h, p1/m, z24.h, z26.h
    fmul z25.h, p1/m, z25.h, z26.h
    add x3, x3, x14, lsl #1
Lw63_nrm_tail_nowx:
    ld1h {z4.h}, p3/z, [x8]
    ld1h {z5.h}, p4/z, [x8, #1, mul vl]
    W63_TEX_NORM_CHAN z0
    ld1h {z4.h}, p3/z, [x9]
    ld1h {z5.h}, p4/z, [x9, #1, mul vl]
    W63_TEX_NORM_CHAN z1
    ld1h {z4.h}, p3/z, [x10]
    ld1h {z5.h}, p4/z, [x10, #1, mul vl]
    W63_TEX_NORM_CHAN z2
    st4b {z0.b, z1.b, z2.b, z3.b}, p5, [x0]
    add x0, x0, x14, lsl #2
    add x1, x1, x14, lsl #2
    add x8, x8, x14, lsl #1
    add x9, x9, x14, lsl #1
    add x10, x10, x14, lsl #1
Lw63_nrm_chunk_end:
    smstop sm
    cbnz x4, Lw63_nrm_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lw63_nrm_ret:
    ret
.purgem W63_TEX_NORM_CHAN

// Helper macro for 16-pixel I420 -> RGBA8 quarter-tile (matches NV12_QUARTER bit-for-bit):
.macro W63_I420_QUARTER unpk, zipop, y0_reg, y1_reg, cr_reg, cg_reg, cb_reg, out0, out1
    \unpk z15.s, \y0_reg\().h
    mul z15.s, p0/m, z15.s, z24.s
    \zipop z5.s, \cr_reg\().s, \cr_reg\().s
    add z6.s, z15.s, z5.s
    asr z6.s, z6.s, #16
    smax z6.s, z6.s, #0
    umin z6.s, z6.s, #255
    \zipop z7.s, \cg_reg\().s, \cg_reg\().s
    add z8.s, z15.s, z7.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #8
    orr z6.d, z6.d, z8.d
    \zipop z4.s, \cb_reg\().s, \cb_reg\().s
    add z8.s, z15.s, z4.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #16
    orr z6.d, z6.d, z8.d
    orr \out0\().d, z6.d, z31.d
    \unpk z15.s, \y1_reg\().h
    mul z15.s, p0/m, z15.s, z24.s
    add z6.s, z15.s, z5.s
    asr z6.s, z6.s, #16
    smax z6.s, z6.s, #0
    umin z6.s, z6.s, #255
    add z8.s, z15.s, z7.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #8
    orr z6.d, z6.d, z8.d
    add z8.s, z15.s, z4.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #16
    orr z6.d, z6.d, z8.d
    orr \out1\().d, z6.d, z31.d
.endm

// void dm_ssve_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
//                           const uint8_t *const yuv_planes[3], const size_t yuv_strides[3],
//                           uint32_t width, uint32_t height, const int32_t coeffs[6])
// Processes floor64(width) x floor2(height) in 64x2 pixel blocks (256 B x 2 rows per inner iter).
// Loads all plane pointers, strides, and coefficients before smstart sm so zero metadata is read while PSTATE.SM == 1.
    .globl _dm_ssve_i420_to_rgba
    .p2align 4
_dm_ssve_i420_to_rgba:
    cbz x0, Lw63_i420_ret
    cbz x2, Lw63_i420_ret
    cbz x3, Lw63_i420_ret
    cbz x6, Lw63_i420_ret
    and w4, w4, #-64
    and w5, w5, #-2
    cbz x4, Lw63_i420_ret
    cbz x5, Lw63_i420_ret
    stp d8, d9, [sp, #-144]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    stp x19, x20, [sp, #64]
    stp x21, x22, [sp, #80]
    stp x23, x24, [sp, #96]
    stp x25, x26, [sp, #112]
    stp x27, x28, [sp, #128]
    ldp x19, x20, [x2]           // y_plane, u_plane
    ldr x21, [x2, #16]           // v_plane
    ldp x22, x23, [x3]           // y_stride, u_stride
    ldr x24, [x3, #16]           // v_stride
    cbz x19, Lw63_i420_pop
    cbz x20, Lw63_i420_pop
    cbz x21, Lw63_i420_pop
    ldp w25, w26, [x6]           // Y, RV
    ldp w27, w28, [x6, #8]       // GU, GV
    ldp w7, w8, [x6, #16]        // BU, y0
    mov x17, #32                 // 32 rows (16 row-pairs) per smstart/smstop chunk
Lw63_i420_chunk:
    cmp x5, x17
    csel x9, x5, x17, lo
    sub x5, x5, x9
    smstart sm
    ptrue p0.s
    ptrue p1.b
    ptrue pn8.b
    mov x16, #32
    whilelo p2.b, xzr, x16       // low 32 bytes for U and V loads
    dup z24.s, w25               // Y
    dup z25.s, w26               // RV
    dup z26.s, w27               // GU
    dup z27.s, w28               // GV
    dup z28.s, w7                // BU
    mov w16, #32768
    dup z29.s, w16               // rounding bias (+32768)
    dup z30.h, w8                // y0 (0 or 16)
    movz w16, #0xff00, lsl #16
    dup z31.s, w16               // opaque alpha 0xff000000
Lw63_i420_row:
    mov x10, x0                  // cur_dst0
    add x11, x0, x1              // cur_dst1
    mov x12, x19                 // cur_y0
    add x13, x19, x22            // cur_y1
    mov x14, x20                 // cur_u
    mov x6, x21                  // cur_v
    mov x15, x4                  // cols_rem
Lw63_i420_col:
    ld1b {z0.b}, p1/z, [x12]     // 64 Y samples for row 0
    ld1b {z1.b}, p1/z, [x13]     // 64 Y samples for row 1
    ld1b {z3.b}, p2/z, [x14]     // 32 U samples in low 32 bytes
    ld1b {z4.b}, p2/z, [x6]      // 32 V samples in low 32 bytes
    uunpklo z3.h, z3.b
    sub z3.h, z3.h, #128
    sunpklo z5.s, z3.h           // u_lo (pairs 0..15)
    sunpkhi z6.s, z3.h           // u_hi (pairs 16..31)
    uunpklo z4.h, z4.b
    sub z4.h, z4.h, #128
    sunpklo z7.s, z4.h           // v_lo (pairs 0..15)
    sunpkhi z8.s, z4.h           // v_hi (pairs 16..31)
    mov z9.d, z29.d
    mla z9.s, p0/m, z7.s, z25.s  // cr_lo = 32768 + RV * v_lo
    mov z10.d, z29.d
    mla z10.s, p0/m, z8.s, z25.s // cr_hi = 32768 + RV * v_hi
    mov z11.d, z29.d
    mls z11.s, p0/m, z5.s, z26.s
    mls z11.s, p0/m, z7.s, z27.s // cg_lo = 32768 - GU * u_lo - GV * v_lo
    mov z12.d, z29.d
    mls z12.s, p0/m, z6.s, z26.s
    mls z12.s, p0/m, z8.s, z27.s // cg_hi = 32768 - GU * u_hi - GV * v_hi
    mov z13.d, z29.d
    mla z13.s, p0/m, z5.s, z28.s // cb_lo = 32768 + BU * u_lo
    mov z14.d, z29.d
    mla z14.s, p0/m, z6.s, z28.s // cb_hi = 32768 + BU * u_hi
    uunpkhi z2.h, z0.b
    uunpklo z0.h, z0.b
    uunpkhi z3.h, z1.b
    uunpklo z1.h, z1.b
    sub z0.h, z0.h, z30.h
    sub z2.h, z2.h, z30.h
    sub z1.h, z1.h, z30.h
    sub z3.h, z3.h, z30.h
    W63_I420_QUARTER sunpklo, zip1, z0, z1, z9,  z11, z13, z16, z20
    W63_I420_QUARTER sunpkhi, zip2, z0, z1, z9,  z11, z13, z17, z21
    W63_I420_QUARTER sunpklo, zip1, z2, z3, z10, z12, z14, z18, z22
    W63_I420_QUARTER sunpkhi, zip2, z2, z3, z10, z12, z14, z19, z23
    st1b {z16.b-z19.b}, pn8, [x10]
    st1b {z20.b-z23.b}, pn8, [x11]
    add x10, x10, #256
    add x11, x11, #256
    add x12, x12, #64
    add x13, x13, #64
    add x14, x14, #32
    add x6, x6, #32
    subs x15, x15, #64
    b.ne Lw63_i420_col
    add x0, x0, x1, lsl #1
    add x19, x19, x22, lsl #1
    add x20, x20, x23
    add x21, x21, x24
    subs x9, x9, #2
    b.ne Lw63_i420_row
    smstop sm
    cbnz x5, Lw63_i420_chunk
Lw63_i420_pop:
    ldp x27, x28, [sp, #128]
    ldp x25, x26, [sp, #112]
    ldp x23, x24, [sp, #96]
    ldp x21, x22, [sp, #80]
    ldp x19, x20, [sp, #64]
    ldp d14, d15, [sp, #48]
    ldp d12, d13, [sp, #32]
    ldp d10, d11, [sp, #16]
    ldp d8, d9, [sp], #144
Lw63_i420_ret:
    ret
.purgem W63_I420_QUARTER

// void dm_ssve_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
//                                 const uint8_t *u_plane, size_t u_stride,
//                                 const uint8_t *v_plane, size_t v_stride,
//                                 uint32_t pairs_per_row, uint32_t nrows)
// Interleaves planar U + V rows into NV12 UV rows at 64 pairs (128 B) per iteration via
// zip1/zip2 + 2-vector contiguous st1b (full 128 B LL cache-line store), plus predicated st2b tail.
    .globl _dm_ssve_i420_uv_interleave
    .p2align 4
_dm_ssve_i420_uv_interleave:
    cbz x0, Lw63_uv_ret
    cbz x2, Lw63_uv_ret
    cbz x4, Lw63_uv_ret
    cbz w6, Lw63_uv_ret
    cbz w7, Lw63_uv_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov w6, w6                   // zero-extend pairs_per_row to x6
    mov w7, w7                   // zero-extend nrows to x7
    mov x17, #64                 // 64 rows per smstart/smstop chunk
Lw63_uv_chunk:
    cmp x7, x17
    csel x9, x7, x17, lo
    sub x7, x7, x9
    smstart sm
    ptrue p0.b
    ptrue pn8.b
Lw63_uv_row:
    mov x10, x0                  // cur_dst
    mov x11, x2                  // cur_u
    mov x12, x4                  // cur_v
    mov x13, x6                  // rem_pairs
    cmp x13, #64
    b.lo Lw63_uv_tail
Lw63_uv_col:
    ld1b {z0.b}, p0/z, [x11]
    ld1b {z1.b}, p0/z, [x12]
    zip1 z2.b, z0.b, z1.b
    zip2 z3.b, z0.b, z1.b
    st1b {z2.b, z3.b}, pn8, [x10]
    add x10, x10, #128
    add x11, x11, #64
    add x12, x12, #64
    sub x13, x13, #64
    cmp x13, #64
    b.hs Lw63_uv_col
Lw63_uv_tail:
    cbz x13, Lw63_uv_row_next
    whilelo p1.b, xzr, x13
    ld1b {z0.b}, p1/z, [x11]
    ld1b {z1.b}, p1/z, [x12]
    st2b {z0.b, z1.b}, p1, [x10]
Lw63_uv_row_next:
    add x0, x0, x1
    add x2, x2, x3
    add x4, x4, x5
    subs x9, x9, #1
    b.ne Lw63_uv_row
    smstop sm
    cbnz x7, Lw63_uv_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lw63_uv_ret:
    ret

// ============================================================================
// Wave 61 Track 4 (W61-4): FEAT_SME2 2D Tile-Batched 4-Channel TexAneNet Pack
// & Residual Delta Restore, Multi-Band GOB Deswizzle, and Write-Side GOB Swizzle.
// Placed strictly above _dm_ssve_decode_bc_blocks / _dm_ssve_deswizzle_gobs_sw2 /
// _dm_ssve_deswizzle_gobs to preserve W53/W58/W59/W60 assembly slice invariants.
// ============================================================================

// void dm_ssve_rgba8_to_nchw4_f16_2d(uint16_t *const dst_planes[4], const uint8_t *src_rgba,
//                                    size_t src_stride_bytes, size_t dst_row_stride_elems,
//                                    uint32_t row_px, uint32_t nrows)
// Converts all 4 channels (R, G, B, A) of a 2D RGBA8 tile to planar NCHW FP16 (u8 * (1/255))
// across up to 256 rows inside a single smstart sm / smstop sm session (64 px/iter + whilelo tail).
// Loads dst_planes[0..3] before smstart sm so zero stack/metadata is touched while PSTATE.SM == 1.
    .globl _dm_ssve_rgba8_to_nchw4_f16_2d
    .p2align 4
_dm_ssve_rgba8_to_nchw4_f16_2d:
    cbz x0, Lpk2d_ret
    cbz x1, Lpk2d_ret
    cbz w4, Lpk2d_ret
    cbz w5, Lpk2d_ret
    ldp x8, x9, [x0]
    ldp x10, x11, [x0, #16]
    cbz x8, Lpk2d_ret
    cbz x9, Lpk2d_ret
    cbz x10, Lpk2d_ret
    cbz x11, Lpk2d_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov w4, w4                   // zero-extend row_px to x4
    mov w5, w5                   // zero-extend nrows to x5
    lsl x3, x3, #1               // dst_row_stride_bytes = dst_row_stride_elems * 2
    mov w16, #0x1c04             // (_Float16)(1.0f / 255.0f)
    mov x7, #32
Lpk2d_chunk:
    mov x17, #256                // entire 256x256 tile in 1 smstart sm / smstop sm session
    cmp x5, x17
    csel x17, x5, x17, lo
    sub x5, x5, x17
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    dup z31.h, w16
Lpk2d_row:
    mov x0, x4                   // rem_px
    mov x6, x1                   // cur_src
    mov x12, x8                  // cur_dst_r
    mov x13, x9                  // cur_dst_g
    mov x14, x10                 // cur_dst_b
    mov x15, x11                 // cur_dst_a
    cmp x0, #64
    b.lo Lpk2d_tail
Lpk2d_col:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x6]
    uunpklo z4.h, z0.b
    uunpkhi z5.h, z0.b
    ucvtf z4.h, p1/m, z4.h
    ucvtf z5.h, p1/m, z5.h
    fmul z4.h, p1/m, z4.h, z31.h
    fmul z5.h, p1/m, z5.h, z31.h
    st1h {z4.h, z5.h}, pn9, [x12]
    uunpklo z6.h, z1.b
    uunpkhi z7.h, z1.b
    ucvtf z6.h, p1/m, z6.h
    ucvtf z7.h, p1/m, z7.h
    fmul z6.h, p1/m, z6.h, z31.h
    fmul z7.h, p1/m, z7.h, z31.h
    st1h {z6.h, z7.h}, pn9, [x13]
    uunpklo z8.h, z2.b
    uunpkhi z9.h, z2.b
    ucvtf z8.h, p1/m, z8.h
    ucvtf z9.h, p1/m, z9.h
    fmul z8.h, p1/m, z8.h, z31.h
    fmul z9.h, p1/m, z9.h, z31.h
    st1h {z8.h, z9.h}, pn9, [x14]
    uunpklo z10.h, z3.b
    uunpkhi z11.h, z3.b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmul z10.h, p1/m, z10.h, z31.h
    fmul z11.h, p1/m, z11.h, z31.h
    st1h {z10.h, z11.h}, pn9, [x15]
    add x12, x12, #128
    add x13, x13, #128
    add x14, x14, #128
    add x15, x15, #128
    add x6, x6, #256
    sub x0, x0, #64
    cmp x0, #64
    b.hs Lpk2d_col
Lpk2d_tail:
    cbz x0, Lpk2d_row_next
    whilelo p2.b, xzr, x0
    whilelo p3.h, xzr, x0
    whilelo p4.h, x7, x0
    ld4b {z0.b, z1.b, z2.b, z3.b}, p2/z, [x6]
    uunpklo z4.h, z0.b
    uunpkhi z5.h, z0.b
    ucvtf z4.h, p1/m, z4.h
    ucvtf z5.h, p1/m, z5.h
    fmul z4.h, p1/m, z4.h, z31.h
    fmul z5.h, p1/m, z5.h, z31.h
    st1h {z4.h}, p3, [x12]
    st1h {z5.h}, p4, [x12, #1, mul vl]
    uunpklo z6.h, z1.b
    uunpkhi z7.h, z1.b
    ucvtf z6.h, p1/m, z6.h
    ucvtf z7.h, p1/m, z7.h
    fmul z6.h, p1/m, z6.h, z31.h
    fmul z7.h, p1/m, z7.h, z31.h
    st1h {z6.h}, p3, [x13]
    st1h {z7.h}, p4, [x13, #1, mul vl]
    uunpklo z8.h, z2.b
    uunpkhi z9.h, z2.b
    ucvtf z8.h, p1/m, z8.h
    ucvtf z9.h, p1/m, z9.h
    fmul z8.h, p1/m, z8.h, z31.h
    fmul z9.h, p1/m, z9.h, z31.h
    st1h {z8.h}, p3, [x14]
    st1h {z9.h}, p4, [x14, #1, mul vl]
    uunpklo z10.h, z3.b
    uunpkhi z11.h, z3.b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmul z10.h, p1/m, z10.h, z31.h
    fmul z11.h, p1/m, z11.h, z31.h
    st1h {z10.h}, p3, [x15]
    st1h {z11.h}, p4, [x15, #1, mul vl]
Lpk2d_row_next:
    add x1, x1, x2
    add x8, x8, x3
    add x9, x9, x3
    add x10, x10, x3
    add x11, x11, x3
    subs x17, x17, #1
    b.ne Lpk2d_row
    smstop sm
    cbnz x5, Lpk2d_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lpk2d_ret:
    ret

// void dm_ssve_nchw_f16_delta_to_rgba8_2d(uint8_t *dst_rgba, const uint8_t *base_rgba,
//                                        size_t rgba_stride_bytes,
//                                        const uint16_t *const delta_planes[3],
//                                        size_t delta_row_stride_elems,
//                                        uint32_t row_px, uint32_t nrows,
//                                        uint32_t dz_max_f16_packed)
// Applies dead-zone + NaN/Inf-safe FP16 residual deltas onto base RGBA8 across an entire 2D tile
// (up to 256 rows) inside a single smstart sm / smstop sm session, preserving alpha bit-exact.
.macro DF2D_APPLY_CHAN ch_reg, d0_reg, d1_reg
    fabs z10.h, p1/m, \d0_reg\().h
    fcmge p2.h, p1/z, z10.h, z30.h
    fcmle p2.h, p2/z, z10.h, z31.h
    sel \d0_reg\().h, p2, \d0_reg\().h, z28.h
    fabs z11.h, p1/m, \d1_reg\().h
    fcmge p2.h, p1/z, z11.h, z30.h
    fcmle p2.h, p2/z, z11.h, z31.h
    sel \d1_reg\().h, p2, \d1_reg\().h, z28.h
    uunpklo z10.h, \ch_reg\().b
    uunpkhi z11.h, \ch_reg\().b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmla z10.h, p1/m, \d0_reg\().h, z29.h
    fmla z11.h, p1/m, \d1_reg\().h, z29.h
    fmaxnm z10.h, p1/m, z10.h, z28.h
    fmaxnm z11.h, p1/m, z11.h, z28.h
    fminnm z10.h, p1/m, z10.h, z29.h
    fminnm z11.h, p1/m, z11.h, z29.h
    frintn z10.h, p1/m, z10.h
    frintn z11.h, p1/m, z11.h
    fcvtzu z10.h, p1/m, z10.h
    fcvtzu z11.h, p1/m, z11.h
    uzp1 \ch_reg\().b, z10.b, z11.b
.endm

    .globl _dm_ssve_nchw_f16_delta_to_rgba8_2d
    .p2align 4
_dm_ssve_nchw_f16_delta_to_rgba8_2d:
    cbz x0, Ldf2d_ret
    cbz x1, Ldf2d_ret
    cbz x3, Ldf2d_ret
    cbz w5, Ldf2d_ret
    cbz w6, Ldf2d_ret
    ldp x8, x9, [x3]
    ldr x10, [x3, #16]
    cbz x8, Ldf2d_ret
    cbz x9, Ldf2d_ret
    cbz x10, Ldf2d_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov w5, w5                   // zero-extend row_px to x5
    mov w6, w6                   // zero-extend nrows to x6
    lsl x4, x4, #1               // delta_row_stride_bytes = delta_row_stride_elems * 2
    cbnz w7, Ldf2d_w7_chk
    movz w7, #0x1c19
    movk w7, #0x7bff, lsl #16
    b Ldf2d_w7_ok
Ldf2d_w7_chk:
    lsr w11, w7, #16
    cbnz w11, Ldf2d_w7_ok
    movk w7, #0x7bff, lsl #16
Ldf2d_w7_ok:
    mov x3, #32
Ldf2d_chunk:
    mov x17, #256                // entire 256x256 tile / solo interior in 1 smstart/smstop session
    cmp x6, x17
    csel x17, x6, x17, lo
    sub x6, x6, x17
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    mov z28.d, #0                // 0.0h
    mov w11, #0x5bf8             // 255.0h
    dup z29.h, w11
    and w11, w7, #0xffff
    dup z30.h, w11               // dz_f16
    lsr w11, w7, #16
    dup z31.h, w11               // max_f16
Ldf2d_row:
    mov x11, x0                  // cur_dst
    mov x12, x1                  // cur_base
    mov x13, x8                  // cur_dr
    mov x14, x9                  // cur_dg
    mov x15, x10                 // cur_db
    mov x16, x5                  // rem_px
    cmp x16, #64
    b.lo Ldf2d_tail
Ldf2d_col:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x12]
    ld1h {z4.h, z5.h}, pn9/z, [x13]
    DF2D_APPLY_CHAN z0, z4, z5
    ld1h {z6.h, z7.h}, pn9/z, [x14]
    DF2D_APPLY_CHAN z1, z6, z7
    ld1h {z8.h, z9.h}, pn9/z, [x15]
    DF2D_APPLY_CHAN z2, z8, z9
    st4b {z0.b, z1.b, z2.b, z3.b}, p0, [x11]
    add x11, x11, #256
    add x12, x12, #256
    add x13, x13, #128
    add x14, x14, #128
    add x15, x15, #128
    sub x16, x16, #64
    cmp x16, #64
    b.hs Ldf2d_col
Ldf2d_tail:
    cbz x16, Ldf2d_row_next
    whilelo p5.b, xzr, x16
    whilelo p3.h, xzr, x16
    whilelo p4.h, x3, x16
    ld4b {z0.b, z1.b, z2.b, z3.b}, p5/z, [x12]
    ld1h {z4.h}, p3/z, [x13]
    ld1h {z5.h}, p4/z, [x13, #1, mul vl]
    DF2D_APPLY_CHAN z0, z4, z5
    ld1h {z6.h}, p3/z, [x14]
    ld1h {z7.h}, p4/z, [x14, #1, mul vl]
    DF2D_APPLY_CHAN z1, z6, z7
    ld1h {z8.h}, p3/z, [x15]
    ld1h {z9.h}, p4/z, [x15, #1, mul vl]
    DF2D_APPLY_CHAN z2, z8, z9
    st4b {z0.b, z1.b, z2.b, z3.b}, p5, [x11]
Ldf2d_row_next:
    add x0, x0, x2
    add x1, x1, x2
    add x8, x8, x4
    add x9, x9, x4
    add x10, x10, x4
    subs x17, x17, #1
    b.ne Ldf2d_row
    smstop sm
    cbnz x6, Ldf2d_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Ldf2d_ret:
    ret
.purgem DF2D_APPLY_CHAN

// Shared GOB TBL index builders & per-GOB bodies for multi-band deswizzle and write-side swizzle
.macro GOB_BUILD_SW1_DESWZ_IDX
    index z29.d, #0, #1
    mov z30.d, z29.d
    and z30.d, z30.d, #-2
    add z30.d, z30.d, z29.d      // {0, 1, 4, 5, 8, 9, 12, 13}
    mov z31.d, z30.d
    add z31.d, z31.d, #2         // {2, 3, 6, 7, 10, 11, 14, 15}
.endm

.macro GOB_BUILD_SW2_IDX
    index z27.d, #0, #1
    mov z30.d, z27.d
    and z30.d, z30.d, #4
    lsr z28.d, z30.d, #1
    add z30.d, z30.d, z27.d      // {0, 1, 2, 3, 8, 9, 10, 11}
    mov z31.d, z30.d
    add z31.d, z31.d, #4         // {4, 5, 6, 7, 12, 13, 14, 15}
    mov z26.d, z27.d
    and z26.d, z26.d, #1
    orr z28.d, z28.d, z26.d
    mov z26.d, z27.d
    and z26.d, z26.d, #2
    lsl z26.d, z26.d, #2
    orr z28.d, z28.d, z26.d      // {0, 1, 8, 9, 2, 3, 10, 11}
    mov z29.d, z28.d
    add z29.d, z29.d, #4         // {4, 5, 12, 13, 6, 7, 14, 15}
.endm

.macro GOB_SW1_SWIZZLE_ONE gob_dst_reg, r0_reg
    ld1b {z0.b}, p0/z, [\r0_reg, x12]
    ld1b {z1.b}, p0/z, [x5, x12]
    ld1b {z2.b}, p0/z, [x6, x12]
    ld1b {z3.b}, p0/z, [x7, x12]
    ld1b {z4.b}, p0/z, [x8, x12]
    ld1b {z5.b}, p0/z, [x9, x12]
    ld1b {z6.b}, p0/z, [x10, x12]
    ld1b {z7.b}, p0/z, [x11, x12]
    tbl z16.d, {z0.d, z1.d}, z28.d
    tbl z17.d, {z2.d, z3.d}, z28.d
    tbl z18.d, {z4.d, z5.d}, z28.d
    tbl z19.d, {z6.d, z7.d}, z28.d
    tbl z20.d, {z0.d, z1.d}, z29.d
    tbl z21.d, {z2.d, z3.d}, z29.d
    tbl z22.d, {z4.d, z5.d}, z29.d
    tbl z23.d, {z6.d, z7.d}, z29.d
    st1b {z16.b-z19.b}, pn8, [\gob_dst_reg]
    st1b {z20.b-z23.b}, pn8, [\gob_dst_reg, #4, mul vl]
.endm

.macro GOB_SW2_SWIZZLE_ONE gob_dst_reg, r0_reg
    ld1b {z0.b}, p0/z, [\r0_reg, x12]
    ld1b {z1.b}, p0/z, [x5, x12]
    ld1b {z2.b}, p0/z, [x6, x12]
    ld1b {z3.b}, p0/z, [x7, x12]
    ld1b {z4.b}, p0/z, [x8, x12]
    ld1b {z5.b}, p0/z, [x9, x12]
    ld1b {z6.b}, p0/z, [x10, x12]
    ld1b {z7.b}, p0/z, [x11, x12]
    tbl z8.d,  {z0.d, z1.d}, z28.d
    tbl z9.d,  {z2.d, z3.d}, z28.d
    tbl z10.d, {z0.d, z1.d}, z29.d
    tbl z11.d, {z2.d, z3.d}, z29.d
    tbl z12.d, {z4.d, z5.d}, z28.d
    tbl z13.d, {z6.d, z7.d}, z28.d
    tbl z14.d, {z4.d, z5.d}, z29.d
    tbl z15.d, {z6.d, z7.d}, z29.d
    tbl z16.d, {z8.d,  z9.d},  z30.d
    tbl z17.d, {z8.d,  z9.d},  z31.d
    tbl z18.d, {z12.d, z13.d}, z30.d
    tbl z19.d, {z12.d, z13.d}, z31.d
    tbl z20.d, {z10.d, z11.d}, z30.d
    tbl z21.d, {z10.d, z11.d}, z31.d
    tbl z22.d, {z14.d, z15.d}, z30.d
    tbl z23.d, {z14.d, z15.d}, z31.d
    st1b {z16.b-z19.b}, pn8, [\gob_dst_reg]
    st1b {z20.b-z23.b}, pn8, [\gob_dst_reg, #4, mul vl]
.endm

// void dm_ssve_deswizzle_gobs_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
//                                   size_t num_gobs_x, size_t gob_stride, size_t num_bands,
//                                   size_t band_wrap_step, uint64_t bh_and_rem)
// Multi-band Tegra X1 GOB deswizzle: streams all num_bands contiguous 8-row bands inside a SINGLE
// smstart sm / smstop sm session (64-256 -> 1 transitions per slice). Saves x19-x24 & d8-d15; ZA off.
    .globl _dm_ssve_deswizzle_gobs_bands
    .p2align 4
_dm_ssve_deswizzle_gobs_bands:
    cbz x3, Ldb1_ret
    cbz x5, Ldb1_ret
    stp x19, x20, [sp, #-112]!
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp d8, d9, [sp, #48]
    stp d10, d11, [sp, #64]
    stp d12, d13, [sp, #80]
    stp d14, d15, [sp, #96]
    mov x19, x5                  // num_bands remaining
    mov x20, x6                  // band_wrap_step
    mov x21, x2                  // band_gob_src
    lsr x22, x7, #32             // bh
    and x23, x7, #0xffffffff     // rem_in_blk
    cbnz x22, Ldb1_bh_ok
    mov x22, #1
Ldb1_bh_ok:
    cbnz x23, Ldb1_rem_ok
    mov x23, x22
Ldb1_rem_ok:
    lsl x24, x1, #3              // 8 * pitch
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW1_DESWZ_IDX
Ldb1_band:
    add x5, x0, x1
    add x6, x5, x1
    add x7, x6, x1
    add x8, x7, x1
    add x9, x8, x1
    add x10, x9, x1
    add x11, x10, x1
    mov x12, #0
    mov x2, x21
    mov x14, x3
Ldb1_gob:
    ld1b {z0.b, z4.b, z8.b, z12.b}, pn8/z, [x2]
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
    b.ne Ldb1_gob
    add x0, x0, x24
    subs x23, x23, #1
    b.ne Ldb1_same_blk
    mov x23, x22
    add x21, x21, x20
    b Ldb1_next
Ldb1_same_blk:
    add x21, x21, #512
Ldb1_next:
    subs x19, x19, #1
    b.ne Ldb1_band
    smstop sm
    ldp d8, d9, [sp, #48]
    ldp d10, d11, [sp, #64]
    ldp d12, d13, [sp, #80]
    ldp d14, d15, [sp, #96]
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x19, x20, [sp], #112
Ldb1_ret:
    ret

// void dm_ssve_deswizzle_gobs_sw2_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
//                                       size_t num_gobs_x, size_t gob_stride, size_t num_bands,
//                                       size_t band_wrap_step, uint64_t bh_and_rem)
// Multi-band Switch 2 (NVN2) GOB deswizzle in a single smstart sm / smstop sm session.
    .globl _dm_ssve_deswizzle_gobs_sw2_bands
    .p2align 4
_dm_ssve_deswizzle_gobs_sw2_bands:
    cbz x3, Ldb2_ret
    cbz x5, Ldb2_ret
    stp x19, x20, [sp, #-112]!
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp d8, d9, [sp, #48]
    stp d10, d11, [sp, #64]
    stp d12, d13, [sp, #80]
    stp d14, d15, [sp, #96]
    mov x19, x5
    mov x20, x6
    mov x21, x2
    lsr x22, x7, #32
    and x23, x7, #0xffffffff
    cbnz x22, Ldb2_bh_ok
    mov x22, #1
Ldb2_bh_ok:
    cbnz x23, Ldb2_rem_ok
    mov x23, x22
Ldb2_rem_ok:
    lsl x24, x1, #3
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW2_IDX
Ldb2_band:
    add x5, x0, x1
    add x6, x5, x1
    add x7, x6, x1
    add x8, x7, x1
    add x9, x8, x1
    add x10, x9, x1
    add x11, x10, x1
    mov x12, #0
    mov x2, x21
    mov x14, x3
Ldb2_gob:
    ld1b {z0.b-z3.b}, pn8/z, [x2]
    ld1b {z4.b-z7.b}, pn8/z, [x2, #4, mul vl]
    tbl z8.d,  {z0.d, z1.d}, z28.d
    tbl z9.d,  {z4.d, z5.d}, z28.d
    tbl z10.d, {z0.d, z1.d}, z29.d
    tbl z11.d, {z4.d, z5.d}, z29.d
    tbl z12.d, {z2.d, z3.d}, z28.d
    tbl z13.d, {z6.d, z7.d}, z28.d
    tbl z14.d, {z2.d, z3.d}, z29.d
    tbl z15.d, {z6.d, z7.d}, z29.d
    tbl z16.d, {z8.d,  z9.d},  z30.d
    tbl z17.d, {z8.d,  z9.d},  z31.d
    tbl z18.d, {z10.d, z11.d}, z30.d
    tbl z19.d, {z10.d, z11.d}, z31.d
    tbl z20.d, {z12.d, z13.d}, z30.d
    tbl z21.d, {z12.d, z13.d}, z31.d
    tbl z22.d, {z14.d, z15.d}, z30.d
    tbl z23.d, {z14.d, z15.d}, z31.d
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
    b.ne Ldb2_gob
    add x0, x0, x24
    subs x23, x23, #1
    b.ne Ldb2_same_blk
    mov x23, x22
    add x21, x21, x20
    b Ldb2_next
Ldb2_same_blk:
    add x21, x21, #512
Ldb2_next:
    subs x19, x19, #1
    b.ne Ldb2_band
    smstop sm
    ldp d8, d9, [sp, #48]
    ldp d10, d11, [sp, #64]
    ldp d12, d13, [sp, #80]
    ldp d14, d15, [sp, #96]
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x19, x20, [sp], #112
Ldb2_ret:
    ret

// void dm_ssve_swizzle_gobs(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
//                           size_t num_gobs_x, size_t gob_stride)
// Write-side Tegra X1 GOB swizzle (inverse of dm_ssve_deswizzle_gobs): packs 8 linear rows into
// 512 B Tegra X1 GOBs using 8 ld1b + 8 TBL + 2 contiguous 256 B 4-vector st1b stores per GOB.
    .globl _dm_ssve_swizzle_gobs
    .p2align 4
_dm_ssve_swizzle_gobs:
    cbz x3, Lsw1_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    add x5, x1, x2               // r1
    add x6, x5, x2               // r2
    add x7, x6, x2               // r3
    add x8, x7, x2               // r4
    add x9, x8, x2               // r5
    add x10, x9, x2              // r6
    add x11, x10, x2             // r7
    mov x12, #0
    mov x13, #512
Lsw1_chunk:
    cmp x3, x13
    csel x14, x3, x13, lo
    sub x3, x3, x14
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW2_IDX
Lsw1_gob:
    GOB_SW1_SWIZZLE_ONE x0, x1
    add x12, x12, #64
    add x0, x0, x4
    subs x14, x14, #1
    b.ne Lsw1_gob
    smstop sm
    cbnz x3, Lsw1_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lsw1_ret:
    ret

// void dm_ssve_swizzle_gobs_sw2(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
//                               size_t num_gobs_x, size_t gob_stride)
// Write-side Switch 2 (NVN2) GOB swizzle (inverse of dm_ssve_deswizzle_gobs_sw2): packs 8 linear
// rows into 512 B Switch 2 GOBs with 2 contiguous 256 B 4-vector st1b stores per GOB.
    .globl _dm_ssve_swizzle_gobs_sw2
    .p2align 4
_dm_ssve_swizzle_gobs_sw2:
    cbz x3, Lsw2_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    add x5, x1, x2
    add x6, x5, x2
    add x7, x6, x2
    add x8, x7, x2
    add x9, x8, x2
    add x10, x9, x2
    add x11, x10, x2
    mov x12, #0
    mov x13, #512
Lsw2_chunk:
    cmp x3, x13
    csel x14, x3, x13, lo
    sub x3, x3, x14
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW2_IDX
Lsw2_gob:
    GOB_SW2_SWIZZLE_ONE x0, x1
    add x12, x12, #64
    add x0, x0, x4
    subs x14, x14, #1
    b.ne Lsw2_gob
    smstop sm
    cbnz x3, Lsw2_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lsw2_ret:
    ret

// void dm_ssve_swizzle_gobs_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
//                                 size_t num_gobs_x, size_t gob_stride, size_t num_bands,
//                                 size_t band_wrap_step, uint64_t bh_and_rem)
// Multi-band write-side Tegra X1 GOB swizzle inside a single smstart sm / smstop sm session.
    .globl _dm_ssve_swizzle_gobs_bands
    .p2align 4
_dm_ssve_swizzle_gobs_bands:
    cbz x3, Lsb1_ret
    cbz x5, Lsb1_ret
    stp x19, x20, [sp, #-112]!
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp d8, d9, [sp, #48]
    stp d10, d11, [sp, #64]
    stp d12, d13, [sp, #80]
    stp d14, d15, [sp, #96]
    mov x19, x5
    mov x20, x6
    mov x21, x0                  // band_gob_dst
    lsr x22, x7, #32
    and x23, x7, #0xffffffff
    cbnz x22, Lsb1_bh_ok
    mov x22, #1
Lsb1_bh_ok:
    cbnz x23, Lsb1_rem_ok
    mov x23, x22
Lsb1_rem_ok:
    lsl x24, x2, #3              // 8 * pitch
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW2_IDX
Lsb1_band:
    add x5, x1, x2
    add x6, x5, x2
    add x7, x6, x2
    add x8, x7, x2
    add x9, x8, x2
    add x10, x9, x2
    add x11, x10, x2
    mov x12, #0
    mov x0, x21
    mov x14, x3
Lsb1_gob:
    GOB_SW1_SWIZZLE_ONE x0, x1
    add x12, x12, #64
    add x0, x0, x4
    subs x14, x14, #1
    b.ne Lsb1_gob
    add x1, x1, x24
    subs x23, x23, #1
    b.ne Lsb1_same_blk
    mov x23, x22
    add x21, x21, x20
    b Lsb1_next
Lsb1_same_blk:
    add x21, x21, #512
Lsb1_next:
    subs x19, x19, #1
    b.ne Lsb1_band
    smstop sm
    ldp d8, d9, [sp, #48]
    ldp d10, d11, [sp, #64]
    ldp d12, d13, [sp, #80]
    ldp d14, d15, [sp, #96]
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x19, x20, [sp], #112
Lsb1_ret:
    ret

// void dm_ssve_swizzle_gobs_sw2_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
//                                     size_t num_gobs_x, size_t gob_stride, size_t num_bands,
//                                     size_t band_wrap_step, uint64_t bh_and_rem)
// Multi-band write-side Switch 2 (NVN2) GOB swizzle inside a single smstart sm / smstop sm session.
    .globl _dm_ssve_swizzle_gobs_sw2_bands
    .p2align 4
_dm_ssve_swizzle_gobs_sw2_bands:
    cbz x3, Lsb2_ret
    cbz x5, Lsb2_ret
    stp x19, x20, [sp, #-112]!
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp d8, d9, [sp, #48]
    stp d10, d11, [sp, #64]
    stp d12, d13, [sp, #80]
    stp d14, d15, [sp, #96]
    mov x19, x5
    mov x20, x6
    mov x21, x0
    lsr x22, x7, #32
    and x23, x7, #0xffffffff
    cbnz x22, Lsb2_bh_ok
    mov x22, #1
Lsb2_bh_ok:
    cbnz x23, Lsb2_rem_ok
    mov x23, x22
Lsb2_rem_ok:
    lsl x24, x2, #3
    smstart sm
    ptrue p0.b
    ptrue pn8.b
    GOB_BUILD_SW2_IDX
Lsb2_band:
    add x5, x1, x2
    add x6, x5, x2
    add x7, x6, x2
    add x8, x7, x2
    add x9, x8, x2
    add x10, x9, x2
    add x11, x10, x2
    mov x12, #0
    mov x0, x21
    mov x14, x3
Lsb2_gob:
    GOB_SW2_SWIZZLE_ONE x0, x1
    add x12, x12, #64
    add x0, x0, x4
    subs x14, x14, #1
    b.ne Lsb2_gob
    add x1, x1, x24
    subs x23, x23, #1
    b.ne Lsb2_same_blk
    mov x23, x22
    add x21, x21, x20
    b Lsb2_next
Lsb2_same_blk:
    add x21, x21, #512
Lsb2_next:
    subs x19, x19, #1
    b.ne Lsb2_band
    smstop sm
    ldp d8, d9, [sp, #48]
    ldp d10, d11, [sp, #64]
    ldp d12, d13, [sp, #80]
    ldp d14, d15, [sp, #96]
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x19, x20, [sp], #112
Lsb2_ret:
    ret
.purgem GOB_BUILD_SW1_DESWZ_IDX
.purgem GOB_BUILD_SW2_IDX
.purgem GOB_SW1_SWIZZLE_ONE
.purgem GOB_SW2_SWIZZLE_ONE

// void dm_ssve_decode_bc_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type)
// Bit-exact (0-LSB diff vs tex_ane_decode_bc) FEAT_SME2 SSVE (SVL=64 B) BC1/BC2/BC3 block texture decoder.
// Decodes 16 4x4 blocks per iteration (16 .s lanes, 1024 B output/iter) using ld2w (BC1) / ld4w (BC2/BC3),
// exact RGB565 bit-replication, fixed-point div3/div5/div7 interpolation, 4-stage 16x16 .s transpose, and
// 16 full 64 B stores (handling any 1..15 block tail inside SSVE). Saves d8-d15; ZA stays off (smstart sm).
.macro BC_COLOR_CH c0r, c1r, sh
    add z0.s, \c0r\().s, \c1r\().s
    add z4.s, z0.s, \c0r\().s
    add z4.s, z4.s, #1
    mul z4.s, p0/m, z4.s, z17.s
    lsr z4.s, z4.s, #16
    lsr z5.s, z0.s, #1
    sel z4.s, p3, z4.s, z5.s
    add z5.s, z0.s, \c1r\().s
    add z5.s, z5.s, #1
    mul z5.s, p0/m, z5.s, z17.s
    lsr z5.s, z5.s, #16
    .if \sh
        lsl z4.s, z4.s, #\sh
        lsl z5.s, z5.s, #\sh
    .endif
    orr z14.d, z14.d, z4.d
    orr z15.d, z15.d, z5.d
.endm

.macro BC_COLOR_PX dst
    movprfx z4, z1
    and z4.s, z4.s, #1
    cmpne p4.s, p0/z, z4.s, #0
    movprfx z4, z1
    and z4.s, z4.s, #2
    cmpne p5.s, p0/z, z4.s, #0
    sel z4.s, p4, z13.s, z12.s
    sel z5.s, p4, z15.s, z14.s
    sel \dst\().s, p5, z5.s, z4.s
    lsr z1.s, z1.s, #2
.endm

.macro BC2_ALPHA_PX dst, areg
    movprfx z4, \areg
    and z4.s, z4.s, #15
    lsl z5.s, z4.s, #4
    orr z4.d, z4.d, z5.d
    lsl z4.s, z4.s, #24
    orr \dst\().d, \dst\().d, z4.d
    lsr \areg\().s, \areg\().s, #4
.endm

.macro BC3_AP_DUAL dst_reg, sh, w0_7, w1_7, w0_5, w1_5, is_init
    movprfx z6, z4
    mul z6.s, z6.s, #\w0_7
    movprfx z7, z5
    mul z7.s, z7.s, #\w1_7
    add z6.s, z6.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    movprfx z8, z4
    mul z8.s, z8.s, #\w0_5
    movprfx z9, z5
    mul z9.s, z9.s, #\w1_5
    add z8.s, z8.s, z9.s
    add z8.s, z8.s, #2
    mul z8.s, p0/m, z8.s, z13.s
    lsr z8.s, z8.s, #16
    sel z6.s, p3, z6.s, z8.s
    .if \sh
        lsl z6.s, z6.s, #\sh
    .endif
    .if \is_init
        mov \dst_reg\().d, z6.d
    .else
        orr \dst_reg\().d, \dst_reg\().d, z6.d
    .endif
.endm

.macro BC3_ALPHA_PX dst, abreg, do_shift
    movprfx z6, \abreg
    and z6.s, z6.s, #4
    cmpne p4.s, p0/z, z6.s, #0
    sel z7.s, p4, z11.s, z10.s
    movprfx z6, \abreg
    and z6.s, z6.s, #3
    lsl z6.s, z6.s, #3
    lsr z7.s, p0/m, z7.s, z6.s
    lsl z7.s, z7.s, #24
    orr \dst\().d, \dst\().d, z7.d
    .if \do_shift
        lsr \abreg\().s, \abreg\().s, #3
    .endif
.endm

.macro BC_TRANSPOSE_4GRP r0, r1, r2, r3, bidx
    tbl z0.d, {\r0\().d, \r1\().d}, z12.d
    tbl z1.d, {\r2\().d, \r3\().d}, z12.d
    tbl z2.d, {\r0\().d, \r1\().d}, z13.d
    tbl z3.d, {\r2\().d, \r3\().d}, z13.d
    tbl z4.d, {z0.d, z1.d}, z14.d
    tbl z5.d, {z0.d, z1.d}, z15.d
    tbl z6.d, {z2.d, z3.d}, z14.d
    tbl z7.d, {z2.d, z3.d}, z15.d
    st1b {z4.b}, p1, [x0, #\bidx, mul vl]
    st1b {z5.b}, p1, [x0, #(\bidx + 4), mul vl]
    st1b {z6.b}, p1, [x8, #\bidx, mul vl]
    st1b {z7.b}, p1, [x8, #(\bidx + 4), mul vl]
.endm

.macro BC_COND_ST reg, base, idx_vl, blk_idx
    cmp x6, #\blk_idx
    b.ls 90f
    st1b {\reg\().b}, p1, [\base, #\idx_vl, mul vl]
90:
.endm

.macro BC_TRANSPOSE_4GRP_TAIL r0, r1, r2, r3, bidx
    tbl z0.d, {\r0\().d, \r1\().d}, z12.d
    tbl z1.d, {\r2\().d, \r3\().d}, z12.d
    tbl z2.d, {\r0\().d, \r1\().d}, z13.d
    tbl z3.d, {\r2\().d, \r3\().d}, z13.d
    tbl z4.d, {z0.d, z1.d}, z14.d
    tbl z5.d, {z0.d, z1.d}, z15.d
    tbl z6.d, {z2.d, z3.d}, z14.d
    tbl z7.d, {z2.d, z3.d}, z15.d
    BC_COND_ST z4, x0, \bidx, \bidx
    BC_COND_ST z5, x0, (\bidx + 4), (\bidx + 4)
    BC_COND_ST z6, x8, \bidx, (\bidx + 8)
    BC_COND_ST z7, x8, (\bidx + 4), (\bidx + 12)
.endm

    .globl _dm_ssve_decode_bc_blocks
    .p2align 4
_dm_ssve_decode_bc_blocks:
    cbz x2, Lbc_ret
    cmp w3, #1
    b.lt Lbc_ret
    cmp w3, #3
    b.gt Lbc_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #2048                // max 2048 blocks (128 KiB output) per smstart/smstop chunk
    mov w9, #21846               // div3 fixed-point multiplier
    mov w10, #9363               // div7 fixed-point multiplier
    mov w11, #13108              // div5 fixed-point multiplier
    movz w12, #0xff00, lsl #16
    cmp w3, #1
    csel w12, w12, wzr, eq       // BC1 opaque alpha mask (0xFF000000), 0 for BC2/BC3
    mov x13, #128
    mov x14, #256
    csel x13, x13, x14, eq       // src stride per 16 blocks: 128 B (BC1) or 256 B (BC2/BC3)
Lbc_chunk:
    cmp x2, x7
    csel x4, x2, x7, lo          // x4 = blocks in this chunk
    sub x2, x2, x4
    smstart sm
    ptrue p0.s
    ptrue p1.b
Lbc_batch:
    mov x5, #16
    cmp x4, x5
    csel x6, x4, x5, lo          // x6 = 1..16 blocks in this batch
    whilelo p2.s, xzr, x6
    cmp w3, #1
    b.ne Lbc_load23
    ld2w {z0.s, z1.s}, p2/z, [x1]
    b Lbc_color
Lbc_load23:
    ld4w {z2.s, z3.s, z4.s, z5.s}, p2/z, [x1]
    mov z0.d, z4.d
    mov z1.d, z5.d
Lbc_color:
    // z0.s = (c1 << 16) | c0, z1.s = 32-bit pixel selector bits
    movprfx z4, z0
    and z4.s, z4.s, #0xffff      // c0
    lsr z5.s, z0.s, #16          // c1
    cmp w3, #1
    b.ne Lbc_force4
    cmphi p3.s, p0/z, z4.s, z5.s // BC1: p3 = (c0 > c1)
    b Lbc_unpack
Lbc_force4:
    ptrue p3.s                   // BC2/BC3: always 4-color mode
Lbc_unpack:
    // RGB565 unpack c0 -> z6(R0), z7(G0), z8(B0)
    lsr z6.s, z4.s, #11
    lsr z0.s, z6.s, #2
    lsl z6.s, z6.s, #3
    orr z6.d, z6.d, z0.d
    lsr z7.s, z4.s, #5
    and z7.s, z7.s, #63
    lsr z0.s, z7.s, #4
    lsl z7.s, z7.s, #2
    orr z7.d, z7.d, z0.d
    movprfx z8, z4
    and z8.s, z8.s, #31
    lsr z0.s, z8.s, #2
    lsl z8.s, z8.s, #3
    orr z8.d, z8.d, z0.d
    // RGB565 unpack c1 -> z9(R1), z10(G1), z11(B1)
    lsr z9.s, z5.s, #11
    lsr z0.s, z9.s, #2
    lsl z9.s, z9.s, #3
    orr z9.d, z9.d, z0.d
    lsr z10.s, z5.s, #5
    and z10.s, z10.s, #63
    lsr z0.s, z10.s, #4
    lsl z10.s, z10.s, #2
    orr z10.d, z10.d, z0.d
    movprfx z11, z5
    and z11.s, z11.s, #31
    lsr z0.s, z11.s, #2
    lsl z11.s, z11.s, #3
    orr z11.d, z11.d, z0.d
    // Pack P0 (z12), P1 (z13), P2 (z14), P3 (z15)
    dup z16.s, w12
    dup z17.s, w9
    orr z12.d, z6.d, z16.d
    lsl z0.s, z7.s, #8
    orr z12.d, z12.d, z0.d
    lsl z0.s, z8.s, #16
    orr z12.d, z12.d, z0.d
    orr z13.d, z9.d, z16.d
    lsl z0.s, z10.s, #8
    orr z13.d, z13.d, z0.d
    lsl z0.s, z11.s, #16
    orr z13.d, z13.d, z0.d
    mov z14.d, z16.d
    mov z15.d, z16.d
    BC_COLOR_CH z6, z9, 0
    BC_COLOR_CH z7, z10, 8
    BC_COLOR_CH z8, z11, 16
    mov z0.d, #0
    sel z15.s, p3, z15.s, z0.s   // BC1 c0 <= c1: pal[3] = (0,0,0,0)
    // Expand 16 color pixels across all 16 blocks into z16..z31
    BC_COLOR_PX z16
    BC_COLOR_PX z17
    BC_COLOR_PX z18
    BC_COLOR_PX z19
    BC_COLOR_PX z20
    BC_COLOR_PX z21
    BC_COLOR_PX z22
    BC_COLOR_PX z23
    BC_COLOR_PX z24
    BC_COLOR_PX z25
    BC_COLOR_PX z26
    BC_COLOR_PX z27
    BC_COLOR_PX z28
    BC_COLOR_PX z29
    BC_COLOR_PX z30
    BC_COLOR_PX z31
    cmp w3, #1
    b.eq Lbc_transpose
    cmp w3, #2
    b.ne Lbc_alpha3
    // BC2 4-bit explicit alpha (a4 * 17 = (a4 << 4) | a4)
    BC2_ALPHA_PX z16, z2
    BC2_ALPHA_PX z17, z2
    BC2_ALPHA_PX z18, z2
    BC2_ALPHA_PX z19, z2
    BC2_ALPHA_PX z20, z2
    BC2_ALPHA_PX z21, z2
    BC2_ALPHA_PX z22, z2
    BC2_ALPHA_PX z23, z2
    BC2_ALPHA_PX z24, z3
    BC2_ALPHA_PX z25, z3
    BC2_ALPHA_PX z26, z3
    BC2_ALPHA_PX z27, z3
    BC2_ALPHA_PX z28, z3
    BC2_ALPHA_PX z29, z3
    BC2_ALPHA_PX z30, z3
    BC2_ALPHA_PX z31, z3
    b Lbc_transpose
Lbc_alpha3:
    // BC3 8-bit interpolated alpha: a0 = z2[7:0], a1 = z2[15:8], 48-bit abits = (z3 << 16) | (z2 >> 16)
    movprfx z4, z2
    and z4.s, z4.s, #0xff        // a0
    lsr z5.s, z2.s, #8
    and z5.s, z5.s, #0xff        // a1
    cmphi p3.s, p0/z, z4.s, z5.s // p3 = (a0 > a1)
    dup z12.s, w10               // 9363 (div7)
    dup z13.s, w11               // 13108 (div5)
    lsl z0.s, z5.s, #8
    orr z10.d, z4.d, z0.d        // z10 = A0 | (A1 << 8)
    BC3_AP_DUAL z10, 16, 6, 1, 4, 1, 0
    BC3_AP_DUAL z10, 24, 5, 2, 3, 2, 0
    BC3_AP_DUAL z11,  0, 4, 3, 2, 3, 1
    BC3_AP_DUAL z11,  8, 3, 4, 1, 4, 0
    // A6: div7(2*a0 + 5*a1 + 3) if p3 else 0
    movprfx z6, z4
    mul z6.s, z6.s, #2
    movprfx z7, z5
    mul z7.s, z7.s, #5
    add z6.s, z6.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    mov z8.d, #0
    sel z6.s, p3, z6.s, z8.s
    lsl z6.s, z6.s, #16
    orr z11.d, z11.d, z6.d
    // A7: div7(a0 + 6*a1 + 3) if p3 else 255
    movprfx z7, z5
    mul z7.s, z7.s, #6
    add z6.s, z4.s, z7.s
    add z6.s, z6.s, #3
    mul z6.s, p0/m, z6.s, z12.s
    lsr z6.s, z6.s, #16
    mov z8.s, #255
    sel z6.s, p3, z6.s, z8.s
    lsl z6.s, z6.s, #24
    orr z11.d, z11.d, z6.d
    // Apply 16 3-bit alpha selectors from 48-bit abits
    lsr z8.s, z2.s, #16          // abits[15:0]
    BC3_ALPHA_PX z16, z8, 1
    BC3_ALPHA_PX z17, z8, 1
    BC3_ALPHA_PX z18, z8, 1
    BC3_ALPHA_PX z19, z8, 1
    BC3_ALPHA_PX z20, z8, 1
    lsr z8.s, z2.s, #31
    lsl z9.s, z3.s, #1
    orr z8.d, z8.d, z9.d         // abits[46:15]
    BC3_ALPHA_PX z21, z8, 1
    BC3_ALPHA_PX z22, z8, 1
    BC3_ALPHA_PX z23, z8, 1
    BC3_ALPHA_PX z24, z8, 1
    BC3_ALPHA_PX z25, z8, 1
    BC3_ALPHA_PX z26, z8, 1
    BC3_ALPHA_PX z27, z8, 1
    BC3_ALPHA_PX z28, z8, 1
    BC3_ALPHA_PX z29, z8, 1
    BC3_ALPHA_PX z30, z8, 1
    lsr z8.s, z3.s, #29          // abits[47:45]
    BC3_ALPHA_PX z31, z8, 0
Lbc_transpose:
    // 4-stage 16x16 .s transpose: z16..z31 (pixel-major) -> 16 contiguous 64 B blocks
    // Stage 1: trn1/trn2 .s -> z0..z15
    trn1 z0.s,  z16.s, z17.s
    trn2 z1.s,  z16.s, z17.s
    trn1 z2.s,  z18.s, z19.s
    trn2 z3.s,  z18.s, z19.s
    trn1 z4.s,  z20.s, z21.s
    trn2 z5.s,  z20.s, z21.s
    trn1 z6.s,  z22.s, z23.s
    trn2 z7.s,  z22.s, z23.s
    trn1 z8.s,  z24.s, z25.s
    trn2 z9.s,  z24.s, z25.s
    trn1 z10.s, z26.s, z27.s
    trn2 z11.s, z26.s, z27.s
    trn1 z12.s, z28.s, z29.s
    trn2 z13.s, z28.s, z29.s
    trn1 z14.s, z30.s, z31.s
    trn2 z15.s, z30.s, z31.s
    // Stage 2: trn1/trn2 .d -> z16..z31 ordered as consecutive TBL pairs per group b=0..3
    trn1 z16.d, z0.d,  z2.d
    trn2 z24.d, z0.d,  z2.d
    trn1 z20.d, z1.d,  z3.d
    trn2 z28.d, z1.d,  z3.d
    trn1 z17.d, z4.d,  z6.d
    trn2 z25.d, z4.d,  z6.d
    trn1 z21.d, z5.d,  z7.d
    trn2 z29.d, z5.d,  z7.d
    trn1 z18.d, z8.d,  z10.d
    trn2 z26.d, z8.d,  z10.d
    trn1 z22.d, z9.d,  z11.d
    trn2 z30.d, z9.d,  z11.d
    trn1 z19.d, z12.d, z14.d
    trn2 z27.d, z12.d, z14.d
    trn1 z23.d, z13.d, z15.d
    trn2 z31.d, z13.d, z15.d
    // Build .d TBL index vectors in z12..z15 purely in registers:
    //   z12 = {0,1,8,9,2,3,10,11}, z13 = {4,5,12,13,6,7,14,15}
    //   z14 = {0,1,2,3,8,9,10,11}, z15 = {4,5,6,7,12,13,14,15}
    index z11.d, #0, #1
    mov z14.d, z11.d
    and z14.d, z14.d, #4
    lsr z12.d, z14.d, #1
    add z14.d, z14.d, z11.d
    mov z15.d, z14.d
    add z15.d, z15.d, #4
    mov z10.d, z11.d
    and z10.d, z10.d, #1
    orr z12.d, z12.d, z10.d
    mov z10.d, z11.d
    and z10.d, z10.d, #2
    lsl z10.d, z10.d, #2
    orr z12.d, z12.d, z10.d
    mov z13.d, z12.d
    add z13.d, z13.d, #4
    add x8, x0, #512
    cmp x6, #16
    b.ne Lbc_tail_store
    BC_TRANSPOSE_4GRP z16, z17, z18, z19, 0
    BC_TRANSPOSE_4GRP z20, z21, z22, z23, 1
    BC_TRANSPOSE_4GRP z24, z25, z26, z27, 2
    BC_TRANSPOSE_4GRP z28, z29, z30, z31, 3
    add x0, x0, #1024
    add x1, x1, x13
    subs x4, x4, #16
    b.ne Lbc_batch
    b Lbc_chunk_done
Lbc_tail_store:
    BC_TRANSPOSE_4GRP_TAIL z16, z17, z18, z19, 0
    BC_TRANSPOSE_4GRP_TAIL z20, z21, z22, z23, 1
    BC_TRANSPOSE_4GRP_TAIL z24, z25, z26, z27, 2
    BC_TRANSPOSE_4GRP_TAIL z28, z29, z30, z31, 3
Lbc_chunk_done:
    smstop sm
    cbnz x2, Lbc_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lbc_ret:
    ret
.purgem BC_COLOR_CH
.purgem BC_COLOR_PX
.purgem BC2_ALPHA_PX
.purgem BC3_AP_DUAL
.purgem BC3_ALPHA_PX
.purgem BC_TRANSPOSE_4GRP
.purgem BC_COND_ST
.purgem BC_TRANSPOSE_4GRP_TAIL

// void dm_ssve_rgba8_to_nchw_f16(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, const uint8_t *src_rgba, size_t npixels)
// Converts interleaved RGBA8 to planar NCHW FP16 (u8 * (1/255)) at 64 pixels/iter (SVL=64 B) via ld4b + ucvtf + fmul + st1h.
// Handles arbitrary npixels (including < 64 tail via whilelo inside SSVE). Saves d8-d15; ZA stays off (smstart sm).
    .globl _dm_ssve_rgba8_to_nchw_f16
    .p2align 4
_dm_ssve_rgba8_to_nchw_f16:
    cbz x4, Lpk_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x7, #0x10000             // 65536 pixels (256 KiB RGBA in) per smstart/smstop chunk
    mov w8, #0x1c04              // (_Float16)(1.0f / 255.0f)
Lpk_chunk:
    cmp x4, x7
    csel x5, x4, x7, lo          // x5 = pixels in this chunk
    sub x4, x4, x5
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    dup z31.h, w8
    cmp x5, #64
    b.lo Lpk_tail
Lpk_loop:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x3]
    uunpklo z4.h, z0.b
    uunpkhi z5.h, z0.b
    ucvtf z4.h, p1/m, z4.h
    ucvtf z5.h, p1/m, z5.h
    fmul z4.h, p1/m, z4.h, z31.h
    fmul z5.h, p1/m, z5.h, z31.h
    st1h {z4.h, z5.h}, pn9, [x0]
    uunpklo z6.h, z1.b
    uunpkhi z7.h, z1.b
    ucvtf z6.h, p1/m, z6.h
    ucvtf z7.h, p1/m, z7.h
    fmul z6.h, p1/m, z6.h, z31.h
    fmul z7.h, p1/m, z7.h, z31.h
    st1h {z6.h, z7.h}, pn9, [x1]
    uunpklo z8.h, z2.b
    uunpkhi z9.h, z2.b
    ucvtf z8.h, p1/m, z8.h
    ucvtf z9.h, p1/m, z9.h
    fmul z8.h, p1/m, z8.h, z31.h
    fmul z9.h, p1/m, z9.h, z31.h
    st1h {z8.h, z9.h}, pn9, [x2]
    add x0, x0, #128
    add x1, x1, #128
    add x2, x2, #128
    add x3, x3, #256
    sub x5, x5, #64
    cmp x5, #64
    b.hs Lpk_loop
Lpk_tail:
    cbz x5, Lpk_chunk_done
    whilelo p2.b, xzr, x5
    whilelo p3.h, xzr, x5
    mov x6, #32
    whilelo p4.h, x6, x5
    ld4b {z0.b, z1.b, z2.b, z3.b}, p2/z, [x3]
    uunpklo z4.h, z0.b
    uunpkhi z5.h, z0.b
    ucvtf z4.h, p1/m, z4.h
    ucvtf z5.h, p1/m, z5.h
    fmul z4.h, p1/m, z4.h, z31.h
    fmul z5.h, p1/m, z5.h, z31.h
    st1h {z4.h}, p3, [x0]
    st1h {z5.h}, p4, [x0, #1, mul vl]
    uunpklo z6.h, z1.b
    uunpkhi z7.h, z1.b
    ucvtf z6.h, p1/m, z6.h
    ucvtf z7.h, p1/m, z7.h
    fmul z6.h, p1/m, z6.h, z31.h
    fmul z7.h, p1/m, z7.h, z31.h
    st1h {z6.h}, p3, [x1]
    st1h {z7.h}, p4, [x1, #1, mul vl]
    uunpklo z8.h, z2.b
    uunpkhi z9.h, z2.b
    ucvtf z8.h, p1/m, z8.h
    ucvtf z9.h, p1/m, z9.h
    fmul z8.h, p1/m, z8.h, z31.h
    fmul z9.h, p1/m, z9.h, z31.h
    st1h {z8.h}, p3, [x2]
    st1h {z9.h}, p4, [x2, #1, mul vl]
    add x0, x0, x5, lsl #1
    add x1, x1, x5, lsl #1
    add x2, x2, x5, lsl #1
    add x3, x3, x5, lsl #2
Lpk_chunk_done:
    smstop sm
    cbnz x4, Lpk_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Lpk_ret:
    ret

// void dm_ssve_nchw_f16_delta_to_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
//                                      const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
//                                      size_t npixels, uint32_t dz_max_f16_packed)
// Fuses planar NCHW FP16 residual deltas onto base RGBA8 at 64 pixels/iter (SVL=64 B) via ld4b + FP16 clean
// (|d| >= dz && |d| <= max_f16, rejecting NaN/Inf) + FMA(base + d * 255) + clamp [0,255] + round-to-even + st4b,
// preserving source alpha A bit-exact. Handles arbitrary npixels and in-place dst == base. Saves d8-d15; ZA off.
.macro DF_APPLY_CHAN ch_reg, d0_reg, d1_reg
    fabs z10.h, p1/m, \d0_reg\().h
    fcmge p2.h, p1/z, z10.h, z30.h
    fcmle p2.h, p2/z, z10.h, z31.h
    sel \d0_reg\().h, p2, \d0_reg\().h, z28.h
    fabs z11.h, p1/m, \d1_reg\().h
    fcmge p2.h, p1/z, z11.h, z30.h
    fcmle p2.h, p2/z, z11.h, z31.h
    sel \d1_reg\().h, p2, \d1_reg\().h, z28.h
    uunpklo z10.h, \ch_reg\().b
    uunpkhi z11.h, \ch_reg\().b
    ucvtf z10.h, p1/m, z10.h
    ucvtf z11.h, p1/m, z11.h
    fmla z10.h, p1/m, \d0_reg\().h, z29.h
    fmla z11.h, p1/m, \d1_reg\().h, z29.h
    fmaxnm z10.h, p1/m, z10.h, z28.h
    fmaxnm z11.h, p1/m, z11.h, z28.h
    fminnm z10.h, p1/m, z10.h, z29.h
    fminnm z11.h, p1/m, z11.h, z29.h
    frintn z10.h, p1/m, z10.h
    frintn z11.h, p1/m, z11.h
    fcvtzu z10.h, p1/m, z10.h
    fcvtzu z11.h, p1/m, z11.h
    uzp1 \ch_reg\().b, z10.b, z11.b
.endm

    .globl _dm_ssve_nchw_f16_delta_to_rgba8
    .p2align 4
_dm_ssve_nchw_f16_delta_to_rgba8:
    cbz x5, Ldf_ret
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov w10, #0x1c19             // default dz_f16 = 0.004h
    mov w11, #0x7bff             // default max_f16 = 65504.0h
    cbz w6, Ldf_use_def
    and w8, w6, #0xffff
    lsr w9, w6, #16
    cmp w9, #0
    csel w9, w11, w9, eq
    b Ldf_consts_ok
Ldf_use_def:
    mov w8, w10
    mov w9, w11
Ldf_consts_ok:
    mov w11, #0x5bf8             // 255.0h
    mov x7, #0x10000             // 65536 pixels (256 KiB RGBA out) per smstart/smstop chunk
Ldf_chunk:
    cmp x5, x7
    csel x12, x5, x7, lo         // x12 = pixels in this chunk
    sub x5, x5, x12
    smstart sm
    ptrue p0.b
    ptrue p1.h
    ptrue pn9.h
    mov z28.d, #0                // 0.0h
    dup z29.h, w11               // 255.0h
    dup z30.h, w8                // dz_f16
    dup z31.h, w9                // max_f16
    cmp x12, #64
    b.lo Ldf_tail
Ldf_loop:
    ld4b {z0.b, z1.b, z2.b, z3.b}, p0/z, [x1]
    ld1h {z4.h, z5.h}, pn9/z, [x2]
    DF_APPLY_CHAN z0, z4, z5
    ld1h {z6.h, z7.h}, pn9/z, [x3]
    DF_APPLY_CHAN z1, z6, z7
    ld1h {z8.h, z9.h}, pn9/z, [x4]
    DF_APPLY_CHAN z2, z8, z9
    st4b {z0.b, z1.b, z2.b, z3.b}, p0, [x0]
    add x0, x0, #256
    add x1, x1, #256
    add x2, x2, #128
    add x3, x3, #128
    add x4, x4, #128
    sub x12, x12, #64
    cmp x12, #64
    b.hs Ldf_loop
Ldf_tail:
    cbz x12, Ldf_chunk_done
    whilelo p5.b, xzr, x12
    whilelo p3.h, xzr, x12
    mov x13, #32
    whilelo p4.h, x13, x12
    ld4b {z0.b, z1.b, z2.b, z3.b}, p5/z, [x1]
    ld1h {z4.h}, p3/z, [x2]
    ld1h {z5.h}, p4/z, [x2, #1, mul vl]
    DF_APPLY_CHAN z0, z4, z5
    ld1h {z6.h}, p3/z, [x3]
    ld1h {z7.h}, p4/z, [x3, #1, mul vl]
    DF_APPLY_CHAN z1, z6, z7
    ld1h {z8.h}, p3/z, [x4]
    ld1h {z9.h}, p4/z, [x4, #1, mul vl]
    DF_APPLY_CHAN z2, z8, z9
    st4b {z0.b, z1.b, z2.b, z3.b}, p5, [x0]
    add x0, x0, x12, lsl #2
    add x1, x1, x12, lsl #2
    add x2, x2, x12, lsl #1
    add x3, x3, x12, lsl #1
    add x4, x4, x12, lsl #1
Ldf_chunk_done:
    smstop sm
    cbnz x5, Ldf_chunk
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
Ldf_ret:
    ret
.purgem DF_APPLY_CHAN

// void dm_ssve_deswizzle_gobs_sw2(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride)
// Deswizzles num_gobs_x horizontal Switch 2 (NVN2) 512 B GOBs (64 B x 8 rows, spaced by gob_stride) into 8 linear rows
// at dst_row0 + r*pitch (r = 0..7):
//   gob_off_sw2(x, y) = (x%64/32)*256 + (y%8/4)*128 + (x%32/16)*64 + (y%4/2)*32 + (y%2)*16 + x%16
// Loads all 8 64 B chunks via two contiguous 4-vector loads, runs a two-stage 2-register .d TBL transpose, and writes
// 8 normal 64 B stores (st1b, keeping L2 warm and avoiding half-line NT RMWs on 128 B Shared LL cache lines).
    .globl _dm_ssve_deswizzle_gobs_sw2
    .p2align 4
_dm_ssve_deswizzle_gobs_sw2:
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
    //   z28.d = {0, 1, 8, 9,  2, 3, 10, 11}  (combine 16 B halves for rows r0/r1, r4/r5)
    //   z29.d = {4, 5, 12, 13, 6, 7, 14, 15} (combine 16 B halves for rows r2/r3, r6/r7)
    //   z30.d = {0, 1, 2, 3,  8, 9, 10, 11}  (join left+right 32 B halves for even rows)
    //   z31.d = {4, 5, 6, 7, 12, 13, 14, 15} (join left+right 32 B halves for odd rows)
    index z27.d, #0, #1
    mov z30.d, z27.d
    and z30.d, z30.d, #4
    lsr z28.d, z30.d, #1
    add z30.d, z30.d, z27.d
    mov z31.d, z30.d
    add z31.d, z31.d, #4
    mov z26.d, z27.d
    and z26.d, z26.d, #1
    orr z28.d, z28.d, z26.d
    mov z26.d, z27.d
    and z26.d, z26.d, #2
    lsl z26.d, z26.d, #2
    orr z28.d, z28.d, z26.d
    mov z29.d, z28.d
    add z29.d, z29.d, #4
2:  ld1b {z0.b-z3.b}, pn8/z, [x2]
    ld1b {z4.b-z7.b}, pn8/z, [x2, #4, mul vl]
    tbl z8.d,  {z0.d, z1.d}, z28.d
    tbl z9.d,  {z4.d, z5.d}, z28.d
    tbl z10.d, {z0.d, z1.d}, z29.d
    tbl z11.d, {z4.d, z5.d}, z29.d
    tbl z12.d, {z2.d, z3.d}, z28.d
    tbl z13.d, {z6.d, z7.d}, z28.d
    tbl z14.d, {z2.d, z3.d}, z29.d
    tbl z15.d, {z6.d, z7.d}, z29.d
    tbl z16.d, {z8.d,  z9.d},  z30.d
    tbl z17.d, {z8.d,  z9.d},  z31.d
    tbl z18.d, {z10.d, z11.d}, z30.d
    tbl z19.d, {z10.d, z11.d}, z31.d
    tbl z20.d, {z12.d, z13.d}, z30.d
    tbl z21.d, {z12.d, z13.d}, z31.d
    tbl z22.d, {z14.d, z15.d}, z30.d
    tbl z23.d, {z14.d, z15.d}, z31.d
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

// void dm_ssve_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels)
// RGBA8 <-> BGRA8 R/B channel swap at 512 B/iter (8 x 64 B = 128 pixels/iter) via SVE single-vector TBL.
// Handles both out-of-place and in-place (dst == src), arbitrary alignment, and arbitrary pixel counts (tail
// handled with whilelo p1.b inside SSVE so core NEON never touches the same 4 KiB page as SME).
    .globl _dm_ssve_swizzle_rb_u8
    .p2align 4
_dm_ssve_swizzle_rb_u8:
    cbz x2, 9f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    lsl x2, x2, #2               // total bytes = npixels * 4
    mov x7, #0x40000             // 256 KiB outer chunk per smstart sm / smstop sm block
    movz w9, #0x0102
    movk w9, #0x0300, lsl #16    // little-endian bytes [2, 1, 0, 3]
    movz w10, #0x0404
    movk w10, #0x0404, lsl #16   // +4 per 32-bit pixel lane
1:  cmp x2, x7
    csel x3, x2, x7, lo          // x3 = bytes in this chunk (multiple of 4)
    sub x2, x2, x3
    smstart sm
    rdsvl x4, #4                 // 256 B (4 * VL)
    rdsvl x5, #8                 // 512 B (8 * VL)
    ptrue pn8.b
    index z31.s, w9, w10         // [2,1,0,3, 6,5,4,7, ..., 62,61,60,63]
    cmp x3, x5
    b.lo 4f
2:  ld1b {z0.b-z3.b}, pn8/z, [x1]
    ld1b {z4.b-z7.b}, pn8/z, [x1, x4]
    tbl z0.b, {z0.b}, z31.b
    tbl z1.b, {z1.b}, z31.b
    tbl z2.b, {z2.b}, z31.b
    tbl z3.b, {z3.b}, z31.b
    tbl z4.b, {z4.b}, z31.b
    tbl z5.b, {z5.b}, z31.b
    tbl z6.b, {z6.b}, z31.b
    tbl z7.b, {z7.b}, z31.b
    st1b {z0.b-z3.b}, pn8, [x0]
    st1b {z4.b-z7.b}, pn8, [x0, x4]
    add x1, x1, x5
    add x0, x0, x5
    sub x3, x3, x5
    cmp x3, x5
    b.hs 2b
4:  mov x6, #0                   // < 512 B tail (64 B steps + predicated final < 64 B) inside SSVE
5:  whilelo p1.b, x6, x3
    b.none 6f
    ld1b {z0.b}, p1/z, [x1, x6]
    tbl z0.b, {z0.b}, z31.b
    st1b {z0.b}, p1, [x0, x6]
    incb x6
    b 5b
6:  add x0, x0, x3
    add x1, x1, x3
    smstop sm
    cbnz x2, 1b
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
9:  ret

// void dm_ssve_nv12_to_rgba(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
//                           const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
//                           const int32_t coeffs[6])
// Bit-exact (0-LSB diff vs md_rgba_strided) 2-row-fused NV12 -> RGBA8 conversion across BT.601/BT.709/BT.2020
// studio/full matrices: coeffs = { Y, RV, GU, GV, BU, y0 }. Processes (width & ~63) x (height & ~1) in 64x2 tiles
// (computing chroma once per 2 rows and emitting two 256 B 4-vector st1b stores per tile, 512 B output/iter).
.macro NV12_QUARTER unpk, zipop, y0_reg, y1_reg, cr_src, cg_src, cb_src, out0, out1
    \zipop z4.s, \cr_src\().s, \cr_src\().s
    \zipop z5.s, \cg_src\().s, \cg_src\().s
    \zipop z6.s, \cb_src\().s, \cb_src\().s
    // Row 0 (16 pixels -> packed RGBA8 in out0)
    \unpk z7.s, \y0_reg\().h
    mul z7.s, p0/m, z7.s, z24.s
    add \out0\().s, z7.s, z4.s
    asr \out0\().s, \out0\().s, #16
    smax \out0\().s, \out0\().s, #0
    umin \out0\().s, \out0\().s, #255
    orr \out0\().d, \out0\().d, z31.d
    add z8.s, z7.s, z5.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #8
    orr \out0\().d, \out0\().d, z8.d
    add z15.s, z7.s, z6.s
    asr z15.s, z15.s, #16
    smax z15.s, z15.s, #0
    umin z15.s, z15.s, #255
    lsl z15.s, z15.s, #16
    orr \out0\().d, \out0\().d, z15.d
    // Row 1 (16 pixels -> packed RGBA8 in out1, reusing zipped chroma z4..z6)
    \unpk z7.s, \y1_reg\().h
    mul z7.s, p0/m, z7.s, z24.s
    add \out1\().s, z7.s, z4.s
    asr \out1\().s, \out1\().s, #16
    smax \out1\().s, \out1\().s, #0
    umin \out1\().s, \out1\().s, #255
    orr \out1\().d, \out1\().d, z31.d
    add z8.s, z7.s, z5.s
    asr z8.s, z8.s, #16
    smax z8.s, z8.s, #0
    umin z8.s, z8.s, #255
    lsl z8.s, z8.s, #8
    orr \out1\().d, \out1\().d, z8.d
    add z15.s, z7.s, z6.s
    asr z15.s, z15.s, #16
    smax z15.s, z15.s, #0
    umin z15.s, z15.s, #255
    lsl z15.s, z15.s, #16
    orr \out1\().d, \out1\().d, z15.d
.endm

    .globl _dm_ssve_nv12_to_rgba
    .p2align 4
_dm_ssve_nv12_to_rgba:
    ldr x8, [sp]                 // 9th arg: const int32_t coeffs[6]
    cbz x8, 9f
    and w6, w6, #-64             // floor width to multiple of 64 (zero-extends x6)
    and w7, w7, #-2              // floor height to multiple of 2 (zero-extends x7)
    cbz x6, 9f
    cbz x7, 9f
    stp d8, d9, [sp, #-64]!
    stp d10, d11, [sp, #16]
    stp d12, d13, [sp, #32]
    stp d14, d15, [sp, #48]
    mov x17, #32                 // 32 rows (16 row-pairs) per smstart/smstop chunk (~245 KiB at 1080p)
1:  cmp x7, x17
    csel x9, x7, x17, lo
    sub x7, x7, x9
    smstart sm
    ptrue p0.s
    ptrue p1.b
    ptrue pn8.b
    ldr w16, [x8, #0]
    dup z24.s, w16               // Y
    ldr w16, [x8, #4]
    dup z25.s, w16               // RV
    ldr w16, [x8, #8]
    dup z26.s, w16               // GU
    ldr w16, [x8, #12]
    dup z27.s, w16               // GV
    ldr w16, [x8, #16]
    dup z28.s, w16               // BU
    mov w16, #32768
    dup z29.s, w16               // rounding bias (+32768)
    ldr w16, [x8, #20]
    dup z30.h, w16               // y0 (0 or 16)
    movz w16, #0xff00, lsl #16
    dup z31.s, w16               // opaque alpha 0xff000000
2:  mov x10, x0                  // cur_dst0
    add x11, x0, x1              // cur_dst1
    mov x12, x2                  // cur_y0
    add x13, x2, x3              // cur_y1
    mov x14, x4                  // cur_uv
    mov x15, x6                  // cols_rem
3:  ld1b {z0.b}, p1/z, [x12]     // 64 Y samples for row 0
    ld1b {z1.b}, p1/z, [x13]     // 64 Y samples for row 1
    ld1b {z2.b}, p1/z, [x14]     // 32 interleaved (U, V) pairs for both rows
    uzp1 z3.b, z2.b, z2.b        // U[0..31] in low 32 bytes
    uzp2 z4.b, z2.b, z2.b        // V[0..31] in low 32 bytes
    uunpklo z3.h, z3.b
    sub z3.h, z3.h, #128
    sunpklo z5.s, z3.h           // u_lo (pairs 0..15)
    sunpkhi z6.s, z3.h           // u_hi (pairs 16..31)
    uunpklo z4.h, z4.b
    sub z4.h, z4.h, #128
    sunpklo z7.s, z4.h           // v_lo (pairs 0..15)
    sunpkhi z8.s, z4.h           // v_hi (pairs 16..31)
    // Chroma terms with +32768 folded once for both rows:
    mov z9.d, z29.d
    mla z9.s, p0/m, z7.s, z25.s  // cr_lo = 32768 + RV * v_lo
    mov z10.d, z29.d
    mla z10.s, p0/m, z8.s, z25.s // cr_hi = 32768 + RV * v_hi
    mov z11.d, z29.d
    mls z11.s, p0/m, z5.s, z26.s
    mls z11.s, p0/m, z7.s, z27.s // cg_lo = 32768 - GU * u_lo - GV * v_lo
    mov z12.d, z29.d
    mls z12.s, p0/m, z6.s, z26.s
    mls z12.s, p0/m, z8.s, z27.s // cg_hi = 32768 - GU * u_hi - GV * v_hi
    mov z13.d, z29.d
    mla z13.s, p0/m, z5.s, z28.s // cb_lo = 32768 + BU * u_lo
    mov z14.d, z29.d
    mla z14.s, p0/m, z6.s, z28.s // cb_hi = 32768 + BU * u_hi
    // Unpack row 0 and row 1 luma to s16 (subtracting y0):
    uunpkhi z2.h, z0.b           // row0[32..63]
    uunpklo z0.h, z0.b           // row0[0..31]
    uunpkhi z3.h, z1.b           // row1[32..63]
    uunpklo z1.h, z1.b           // row1[0..31]
    sub z0.h, z0.h, z30.h
    sub z2.h, z2.h, z30.h
    sub z1.h, z1.h, z30.h
    sub z3.h, z3.h, z30.h
    NV12_QUARTER sunpklo, zip1, z0, z1, z9,  z11, z13, z16, z20
    NV12_QUARTER sunpkhi, zip2, z0, z1, z9,  z11, z13, z17, z21
    NV12_QUARTER sunpklo, zip1, z2, z3, z10, z12, z14, z18, z22
    NV12_QUARTER sunpkhi, zip2, z2, z3, z10, z12, z14, z19, z23
    st1b {z16.b-z19.b}, pn8, [x10]
    st1b {z20.b-z23.b}, pn8, [x11]
    add x10, x10, #256
    add x11, x11, #256
    add x12, x12, #64
    add x13, x13, #64
    add x14, x14, #64
    subs x15, x15, #64
    b.ne 3b
    add x0, x0, x1, lsl #1
    add x2, x2, x3, lsl #1
    add x4, x4, x5
    subs x9, x9, #2
    b.ne 2b
    smstop sm
    cbnz x7, 1b
    ldp d10, d11, [sp, #16]
    ldp d12, d13, [sp, #32]
    ldp d14, d15, [sp, #48]
    ldp d8, d9, [sp], #64
9:  ret
.purgem NV12_QUARTER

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
