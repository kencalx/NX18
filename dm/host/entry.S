// Common entries + static stub tables.
// 0) unimpl_stubs: named stubs for unimplemented imports, the k-th = movz x9,#k; b unimpl_entry (static code; iOS does not allow runtime generation)
// 1) unimpl_entry: stub entry for unimplemented imports, x9 = stub number; save x0-x8+lr and call unimpl_c(idx, regs).
// 2) dm_gate_stubs + dm_gate: the rewriter replaces svc / cntpct reads with a gate block that pushes the guest's x29 / x30 and calls the address in the thread's KGATE slot, which is
//    this thread's stub (thread.c guest_gate_stack). The stub passes the top of the thread's gate stack to dm_gate, which saves x0-x30 there, calls gate_dispatch(ret, regs) on that stack,
//    writes the registers back and returns. Horizon's kernel never writes a thread's stack during an SVC; the gate stack keeps it so.
    .text
    .globl _unimpl_stubs
    .p2align 3
_unimpl_stubs:
    .set k, 0
    .rept 4096                // = hle.c MAX_STUB
    movz x9, #k
    b _unimpl_entry
    .set k, k + 1
    .endr

    .globl _unimpl_entry
    .p2align 2
_unimpl_entry:
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    stp x2, x3, [sp, #32]
    stp x4, x5, [sp, #48]
    stp x6, x7, [sp, #64]
    str x8, [sp, #80]
    mov x0, x9
    add x1, sp, #16
    bl _unimpl_c
    ldp x29, x30, [sp], #96
    ret

// The gate stacks' tops, one per gate slot (thread.c guest_gate_stack). Page-aligned, so that stub k reaches its entry with adrp and an immediate offset alone
    .globl _dm_gate_top
    .zerofill __DATA,__bss,_dm_gate_top,8192,12      // 8 × 1024 (= thread.c GATE_SLOTS)

// Stub k (16 bytes) serves gate slot k: x29 = the return point (the gate block holds the guest's x29 at [sp] and reloads it after the gate), x30 = the slot's gate stack top.
// Page-aligned to 16 KiB (0x4000) so KGATE = _dm_gate_stubs + 16*k lets fast stubs reach:
//   +0x0000..+0x3fff: _dm_gate_stubs[k]       (classic full gate)
//   +0x4000..+0x7fff: _dm_fast_gate_stubs[k]  (KGATE + 0x4000 -> _dm_fast_gate)
//   +0x8000:          _dm_fast_cntfrq         ((KGATE & ~0x3fff) + 0x8000 -> b _dm_fast_cntfrq_impl)
//   +0x8004:          _dm_fast_cntpct         ((KGATE & ~0x3fff) + 0x8004 -> b _dm_fast_cntpct_impl)
    .globl _dm_gate_stubs
    .p2align 14
_dm_gate_stubs:
    .set k, 0
    .rept 1024                // = thread.c GATE_SLOTS (1024 × 16 B = 0x4000)
    mov x29, x30
    adrp x30, _dm_gate_top@PAGE
    ldr x30, [x30, #(8 * k)]
    b _dm_gate
    .set k, k + 1
    .endr

    .globl _dm_fast_gate_stubs
_dm_fast_gate_stubs:
    .set k, 0
    .rept 1024                // exact offset _dm_gate_stubs + 0x4000 (1024 × 16 B = 0x4000)
    mov x29, x30
    movz x17, #k
    b _dm_fast_gate
    nop
    .set k, k + 1
    .endr

    .globl _dm_fast_cntfrq
_dm_fast_cntfrq:              // exact offset _dm_gate_stubs + 0x8000
    b _dm_fast_cntfrq_impl

    .globl _dm_fast_cntpct
_dm_fast_cntpct:              // exact offset _dm_gate_stubs + 0x8004
    b _dm_fast_cntpct_impl

    .globl _dm_gate
    .p2align 2
_dm_gate:
    // The register frame (800 bytes) goes at the top of the gate stack, not below the guest's sp: on Horizon an SVC leaves the thread's stack as it was, including the words below sp.
    // A collector that records a thread's sp before a blocking call and then scans from there finds pointers its callees left below their returned frames: Streets of Rage 4's BRUTE
    // garbage collector parks a thread in Thread.Sleep with the caller's x20 only in such a word (main+0x2ff4c80's frame), which the old frame here overwrote, so a live array was freed.
    // Layout as before: x0..x30 at +0 (x30 = the return point), q0..q31 at +256, nzcv / fpsr / fpcr at +768 / +776 / +784, and at +792 the gate block's sp
    // (the guest's x29 / x30 the block pushed; the guest's stack follows at +16)
    sub x30, x30, #800
    stp x0, x1, [x30, #0]
    stp x2, x3, [x30, #16]
    stp x4, x5, [x30, #32]
    stp x6, x7, [x30, #48]
    stp x8, x9, [x30, #64]
    stp x10, x11, [x30, #80]
    stp x12, x13, [x30, #96]
    stp x14, x15, [x30, #112]
    stp x16, x17, [x30, #128]
    stp x18, x19, [x30, #144]
    stp x20, x21, [x30, #160]
    stp x22, x23, [x30, #176]
    stp x24, x25, [x30, #192]
    stp x26, x27, [x30, #208]
    str x28, [x30, #224]
    stp q0, q1, [x30, #256]
    stp q2, q3, [x30, #288]
    stp q4, q5, [x30, #320]
    stp q6, q7, [x30, #352]
    stp q8, q9, [x30, #384]
    stp q10, q11, [x30, #416]
    stp q12, q13, [x30, #448]
    stp q14, q15, [x30, #480]
    stp q16, q17, [x30, #512]
    stp q18, q19, [x30, #544]
    stp q20, q21, [x30, #576]
    stp q22, q23, [x30, #608]
    stp q24, q25, [x30, #640]
    stp q26, q27, [x30, #672]
    stp q28, q29, [x30, #704]
    stp q30, q31, [x30, #736]
    mrs x9, nzcv
    str x9, [x30, #768]
    mrs x9, fpsr
    str x9, [x30, #776]
    mrs x9, fpcr
    str x9, [x30, #784]
    ldr x9, [sp]              // the guest's x29 (the crash backtrace walks the x29 chain from here)
    stp x9, x29, [x30, #232]  // x29, then x30 = the return point
    mov x9, sp
    str x9, [x30, #792]
    // A gate entered on its own gate stack would overwrite the frame of the gate below it: none is (gate handlers do not run guest code); stop if one ever is
    add x10, x30, #800
    cmp x9, x10
    b.hs 1f
    sub x10, x10, #0x100000   // = thread.c GATE_STACK_SIZE
    cmp x9, x10
    b.lo 1f
    mov sp, x30
    mov x0, x9
    bl _dm_gate_nested
1:  mov sp, x30
    ldr x29, [sp, #232]
    ldr x0, [sp, #240]        // Return point = gate identifier
    mov x1, sp                // regs
    bl _gate_dispatch
    // Avoid serializing msr fpcr/fpsr pipeline flushes when host code left FP control/status unchanged (the common case for SVCs).
    ldr x9, [sp, #784]
    mrs x10, fpcr
    cmp x9, x10
    b.eq 2f
    msr fpcr, x9
2:  ldr x9, [sp, #776]
    mrs x10, fpsr
    cmp x9, x10
    b.eq 3f
    msr fpsr, x9
3:  ldr x9, [sp, #768]
    msr nzcv, x9
    ldp q0, q1, [sp, #256]
    ldp q2, q3, [sp, #288]
    ldp q4, q5, [sp, #320]
    ldp q6, q7, [sp, #352]
    ldp q8, q9, [sp, #384]
    ldp q10, q11, [sp, #416]
    ldp q12, q13, [sp, #448]
    ldp q14, q15, [sp, #480]
    ldp q16, q17, [sp, #512]
    ldp q18, q19, [sp, #544]
    ldp q20, q21, [sp, #576]
    ldp q22, q23, [sp, #608]
    ldp q24, q25, [sp, #640]
    ldp q26, q27, [sp, #672]
    ldp q28, q29, [sp, #704]
    ldp q30, q31, [sp, #736]
    // A gate may modify any general-purpose register: svc out-parameters are in x0..x8, and the target of mrs cntpct can be any xN (14 of the 33 sites in sdk are x19..x23)
    // ⇒ read back all of x0..x28 (x18 is the Apple platform register; the guest's x18 has been rewritten to the thread slot, so skip it and leave it alone).
    // x29 / x30 are the gate block's to restore (from the words it pushed): here they carry the block's sp and the return point
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldr x19, [sp, #152]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldr x28, [sp, #224]
    ldr x30, [sp, #240]
    ldr x29, [sp, #792]
    mov sp, x29
    ret

// 2b) Zero-NEON fast cntfrq_el0 reader (reached via _dm_fast_cntfrq at _dm_gate_stubs + 0x8000).
//     Contract: x16 = KGATE (&_dm_gate_stubs + 16*k), x17 = scratch, x30 = return address in patch stub,
//     patch stub saved guest x16/x17 at [sp+0..15] and guest x29/x30 at [sp+16..31].
//     Returns guest counter frequency in x16; preserves x0..x15, x18..x29, q0..q31, nzcv, fpcr, fpsr, sp.
    .globl _dm_fast_cntfrq_impl
    .p2align 2
_dm_fast_cntfrq_impl:
    adrp x17, _dm_cntfrq_cached@PAGE
    add x17, x17, _dm_cntfrq_cached@PAGEOFF
    ldar x17, [x17]
    cbz x17, Lcntfrq_slow
    mov x16, x17
    ret
Lcntfrq_slow:
    ubfx x17, x16, #4, #10
    adrp x16, _dm_gate_top@PAGE
    add x16, x16, _dm_gate_top@PAGEOFF
    ldr x16, [x16, x17, lsl #3]
    sub x16, x16, #720
    stp x0, x1, [x16, #0]
    stp x2, x3, [x16, #16]
    stp x4, x5, [x16, #32]
    stp x6, x7, [x16, #48]
    stp x8, x9, [x16, #64]
    stp x10, x11, [x16, #80]
    stp x12, x13, [x16, #96]
    stp x14, x15, [x16, #112]
    stp x29, x30, [x16, #128]
    mrs x0, nzcv
    mov x1, sp
    stp x0, x1, [x16, #144]
    mrs x0, fpsr
    mrs x2, fpcr
    stp x0, x2, [x16, #160]
    stp q0, q1, [x16, #176]
    stp q2, q3, [x16, #208]
    stp q4, q5, [x16, #240]
    stp q6, q7, [x16, #272]
    stp q8, q9, [x16, #304]
    stp q10, q11, [x16, #336]
    stp q12, q13, [x16, #368]
    stp q14, q15, [x16, #400]
    stp q16, q17, [x16, #432]
    stp q18, q19, [x16, #464]
    stp q20, q21, [x16, #496]
    stp q22, q23, [x16, #528]
    stp q24, q25, [x16, #560]
    stp q26, q27, [x16, #592]
    stp q28, q29, [x16, #624]
    stp q30, q31, [x16, #656]
    add x2, x16, #720
    cmp x1, x2
    b.hs 1f
    sub x2, x2, #0x100000
    cmp x1, x2
    b.lo 1f
    mov sp, x16
    mov x0, x1
    bl _dm_gate_nested
1:  mov sp, x16
    ldr x29, [x1, #16]
    bl _dm_cntfrq_init_fast
    mov x16, x0
    ldp q0, q1, [sp, #176]
    ldp q2, q3, [sp, #208]
    ldp q4, q5, [sp, #240]
    ldp q6, q7, [sp, #272]
    ldp q8, q9, [sp, #304]
    ldp q10, q11, [sp, #336]
    ldp q12, q13, [sp, #368]
    ldp q14, q15, [sp, #400]
    ldp q16, q17, [sp, #432]
    ldp q18, q19, [sp, #464]
    ldp q20, q21, [sp, #496]
    ldp q22, q23, [sp, #528]
    ldp q24, q25, [sp, #560]
    ldp q26, q27, [sp, #592]
    ldp q28, q29, [sp, #624]
    ldp q30, q31, [sp, #656]
    ldp x0, x2, [sp, #160]
    msr fpsr, x0
    msr fpcr, x2
    ldr x0, [sp, #144]
    msr nzcv, x0
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x29, x30, [sp, #128]
    ldr x17, [sp, #152]
    mov sp, x17
    ret

// 2c) Zero-NEON inline CNTVCTSS_EL0 fast cntpct_el0 / cntvct_el0 reader (reached via _dm_fast_cntpct at _dm_gate_stubs + 0x8004).
//     Contract: same as _dm_fast_cntfrq_impl. Switches to a tiny 64-byte frame on private dm_gate_top[k] (never writes below guest sp),
//     spills only x0..x5 + nzcv + guest_sp (zero bl, zero ISB, zero q0..q31, zero fpcr/fpsr), reads self-synchronizing CNTVCTSS_EL0
//     (S3_3_C14_C0_6) + dm_clock_fast.cntvct_off, bounds-checks [mat_min, tbc_lim], converts bit-identically to guest_ticks()
//     (Switch 2: guest_ns >> 5; Switch 1: exact (guest_ns * 12) / 625 via umulh 0x346dc5d63886594b >> 7), and increments
//     *dm_gate_clk_ptr[k] (dm_clock_reads). Falls back to full-context _dm_cntpct_slow_full when slow_flag != 0, clk_ptr == NULL,
//     or counter falls outside [mat_min, tbc_lim].
    .globl _dm_fast_cntpct_impl
    .p2align 2
_dm_fast_cntpct_impl:
    ubfx x17, x16, #4, #10
    adrp x16, _dm_gate_top@PAGE
    add x16, x16, _dm_gate_top@PAGEOFF
    ldr x16, [x16, x17, lsl #3]
    sub x16, x16, #64
    stp x0, x1, [x16, #0]
    stp x2, x3, [x16, #16]
    stp x4, x5, [x16, #32]
    mrs x0, nzcv
    mov x1, sp
    stp x0, x1, [x16, #48]
    add x2, x16, #64
    cmp x1, x2
    b.hs 1f
    sub x2, x2, #0x100000
    cmp x1, x2
    b.lo 1f
    mov sp, x16
    mov x0, x1
    bl _dm_gate_nested
1:  mov sp, x16
    adrp x2, _dm_clock_fast@PAGE
    add x2, x2, _dm_clock_fast@PAGEOFF
    add x3, x2, #32
    ldar w4, [x3]
    cbnz w4, Lcntpct_slow
    adrp x3, _dm_gate_clk_ptr@PAGE
    add x3, x3, _dm_gate_clk_ptr@PAGEOFF
    ldr x3, [x3, x17, lsl #3]
    cbz x3, Lcntpct_slow
    mrs x0, S3_3_C14_C0_6               // CNTVCTSS_EL0 (self-synchronizing, zero ISB)
    ldp x1, x4, [x2, #48]               // cntvct_off, mat_min
    add x0, x0, x1
    cmp x0, x4
    b.lo Lcntpct_slow
    ldp x4, x5, [x2, #16]               // tbc_lim, lag
    cmp x0, x4
    b.hi Lcntpct_slow
    ldp x4, x1, [x2, #0]                // tbc_hi, tbc_lo
    mul x4, x0, x4
    umulh x1, x0, x1
    add x0, x4, x1                      // host_ns
    sub x0, x0, x5                      // guest_ns = host_ns - lag
    ldr w4, [x2, #36]                   // is_ounce
    cbnz w4, Lcntpct_ounce
    add x0, x0, x0, lsl #1              // guest_ns * 3
    lsl x0, x0, #2                      // guest_ns * 12 (mod 2^64, bit-identical to C)
    movz x1, #0x594b
    movk x1, #0x3886, lsl #16
    movk x1, #0xc5d6, lsl #32
    movk x1, #0x346d, lsl #48
    umulh x16, x0, x1
    lsr x16, x16, #7                    // exact floor((guest_ns * 12) / 625) for all uint64_t
    b Lcntpct_inc
Lcntpct_ounce:
    lsr x16, x0, #5
Lcntpct_inc:
    ldr x1, [x3]
    add x1, x1, #1
    str x1, [x3]
Lcntpct_done:
    ldr x0, [sp, #48]
    msr nzcv, x0
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldr x17, [sp, #56]
    mov sp, x17
    ret
Lcntpct_slow:
    sub sp, sp, #624
    stp x6, x7, [sp, #0]
    stp x8, x9, [sp, #16]
    stp x10, x11, [sp, #32]
    stp x12, x13, [sp, #48]
    stp x14, x15, [sp, #64]
    stp x29, x30, [sp, #80]
    mrs x0, fpsr
    mrs x1, fpcr
    stp x0, x1, [sp, #96]
    stp q0, q1, [sp, #112]
    stp q2, q3, [sp, #144]
    stp q4, q5, [sp, #176]
    stp q6, q7, [sp, #208]
    stp q8, q9, [sp, #240]
    stp q10, q11, [sp, #272]
    stp q12, q13, [sp, #304]
    stp q14, q15, [sp, #336]
    stp q16, q17, [sp, #368]
    stp q18, q19, [sp, #400]
    stp q20, q21, [sp, #432]
    stp q22, q23, [sp, #464]
    stp q24, q25, [sp, #496]
    stp q26, q27, [sp, #528]
    stp q28, q29, [sp, #560]
    stp q30, q31, [sp, #592]
    ldr x1, [sp, #680]                  // guest_sp ([old_sp + 56] == [sp + 624 + 56])
    ldr x29, [x1, #16]
    bl _dm_cntpct_slow_full
    mov x16, x0
    ldp q0, q1, [sp, #112]
    ldp q2, q3, [sp, #144]
    ldp q4, q5, [sp, #176]
    ldp q6, q7, [sp, #208]
    ldp q8, q9, [sp, #240]
    ldp q10, q11, [sp, #272]
    ldp q12, q13, [sp, #304]
    ldp q14, q15, [sp, #336]
    ldp q16, q17, [sp, #368]
    ldp q18, q19, [sp, #400]
    ldp q20, q21, [sp, #432]
    ldp q22, q23, [sp, #464]
    ldp q24, q25, [sp, #496]
    ldp q26, q27, [sp, #528]
    ldp q28, q29, [sp, #560]
    ldp q30, q31, [sp, #592]
    ldp x0, x1, [sp, #96]
    msr fpsr, x0
    msr fpcr, x1
    ldp x6, x7, [sp, #0]
    ldp x8, x9, [sp, #16]
    ldp x10, x11, [sp, #32]
    ldp x12, x13, [sp, #48]
    ldp x14, x15, [sp, #64]
    ldp x29, x30, [sp, #80]
    add sp, sp, #624
    b Lcntpct_done

// 2d) Fast-gate leaf dispatch (_dm_fast_gate_stubs[k] -> _dm_fast_gate) and static-packed full gate (_dm_gate_static).
//     Entry: x29 = ret_addr, x17 = gate slot k (0..1023), x16 = packed ((kind << 24) | (arg & 0xffffff)), x30 = scratch,
//            [sp+0]=guest_x16, [sp+8]=guest_x17, [sp+16]=guest_x29, [sp+24]=guest_x30.
//     Pure flag-preserving GPR assembly (ZERO NEON q0..q31, ZERO fpcr/fpsr, ZERO NZCV clobber, ZERO writes below guest sp):
//       - kind == 3 (G_OBS): inactive OBS no-op leaf when dm_obs_fn[id] == NULL (zero stack writes).
//       - kind == 0 (G_SVC): non-blocking leaf SVCs 0x10 (GetCurrentProcessorNumber), 0x25 (GetThreadId),
//         0x0C (GetThreadPriority), 0x0E (GetThreadCoreMask), 0x27 (OutputDebugString), 0x29 (static GetInfo), 0x1E (GetSystemTick).
//     Any active G_OBS, slow flag, dynamic GetInfo, non-self handle, or non-leaf gate loads dm_gate_top[k] into x30 and tail-jumps to _dm_gate_static.
    .globl _dm_fast_gate
    .p2align 2
_dm_fast_gate:
    lsr x30, x16, #24
    cbz x30, Lfast_gate_svc
    eor x30, x30, #3
    cbnz x30, Lfast_gate_slow
    // kind == 3 (G_OBS): inactive OBS no-op leaf when 1 <= id <= 32 and dm_obs_fn[id] == NULL
    and x30, x16, #0xffffff
    cbz x30, Lfast_gate_slow
    sub x30, x30, #1
    lsr x30, x30, #5
    cbnz x30, Lfast_gate_slow
    and x16, x16, #0x3f
    adrp x30, _dm_obs_fn@PAGE
    add x30, x30, _dm_obs_fn@PAGEOFF
    ldr x30, [x30, x16, lsl #3]
    cbnz x30, Lfast_gate_obs_slow
    mov x30, x29
    ret
Lfast_gate_obs_slow:
    orr x16, x16, #0x03000000
    b Lfast_gate_slow

Lfast_gate_svc:
    // Global slow path check:
    //   bits 16..31: non-bypassable modes (DM_HLECOUNT | g_core_preempt) -> drop all SVCs
    //   bits  0..15: active parked sleepers in park_yield -> allow 0x10/0x1E/0x27/0x29, drop 0x0C/0x0E/0x25
    adrp x30, _dm_fast_svc_slow@PAGE
    add x30, x30, _dm_fast_svc_slow@PAGEOFF
    ldar w30, [x30]
    lsr w30, w30, #16
    cbnz w30, Lfast_gate_slow
    // DM_THR trace logging check (g_flag.thr at offset +0)
    adrp x30, _g_flag@PAGE
    add x30, x30, _g_flag@PAGEOFF
    ldr w30, [x30]
    cbnz w30, Lfast_gate_slow
    // Per-slot dm_fast_thr_t *tf (NULL in standalone tests without hle_thread.c)
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x30, [x30, x17, lsl #3]
    cbz x30, Lfast_gate_slow
    // Per-thread slow bitmask (pause_req | qos_pending | yield_pending | br_n | park_self) at tf+48
    add x30, x30, #48
    ldar w30, [x30]
    cbnz w30, Lfast_gate_slow
    // Dispatch non-thread leaf SVCs without touching NZCV (safe even while sibling sleepers are parked)
    sub w30, w16, #0x10
    cbz w30, Lfast_svc_10
    sub w30, w16, #0x1e
    cbz w30, Lfast_svc_1e
    sub w30, w16, #0x29
    cbz w30, Lfast_svc_29
    sub w30, w16, #0x27
    cbz w30, Lfast_svc_27
    // Thread-query leaf SVCs (0x25, 0x0C, 0x0E) drop to slow path when any sleeper is parked
    adrp x30, _dm_fast_svc_slow@PAGE
    add x30, x30, _dm_fast_svc_slow@PAGEOFF
    ldar w30, [x30]
    cbnz w30, Lfast_gate_slow
    sub w30, w16, #0x25
    cbz w30, Lfast_svc_25
    sub w30, w16, #0x0c
    cbz w30, Lfast_svc_0c
    sub w30, w16, #0x0e
    cbz w30, Lfast_svc_0e
    b Lfast_gate_slow

Lfast_svc_10:
    // SVC 0x10: GetCurrentProcessorNumber() -> w0 = tf->fast_core (zero-extended into x0)
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    ldr w0, [x17, #40]
    b Lfast_svc_ret

Lfast_svc_25:
    // SVC 0x25: GetThreadId(out*, w1 handle) -> x0 = 0, x1 = tf->id (self handle or H_CUR_THREAD)
    mov w30, #0xffff8000
    eor w30, w1, w30
    cbz w30, Lfast_svc_25_ok
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x30, [x30, x17, lsl #3]
    ldr w30, [x30, #32]
    eor w30, w1, w30
    cbnz w30, Lfast_gate_slow
    add w30, w1, #1
    cbz w30, Lfast_gate_slow
Lfast_svc_25_ok:
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    ldr x1, [x17, #16]
    mov x0, #0
    b Lfast_svc_ret

Lfast_svc_0c:
    // SVC 0x0C: GetThreadPriority(out*, w1 handle) -> x0 = 0, x1 = (int64_t)(int32_t)tf->prio
    mov w30, #0xffff8000
    eor w30, w1, w30
    cbz w30, Lfast_svc_0c_ok
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x30, [x30, x17, lsl #3]
    ldr w30, [x30, #32]
    eor w30, w1, w30
    cbnz w30, Lfast_gate_slow
    add w30, w1, #1
    cbz w30, Lfast_gate_slow
Lfast_svc_0c_ok:
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    ldrsw x1, [x17, #36]
    mov x0, #0
    b Lfast_svc_ret

Lfast_svc_0e:
    // SVC 0x0E: GetThreadCoreMask(out_core*, out_mask*, w2 handle) -> x0 = 0, x1 = (uint64_t)(uint32_t)tf->core, x2 = tf->mask
    mov w30, #0xffff8000
    eor w30, w2, w30
    cbz w30, Lfast_svc_0e_ok
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x30, [x30, x17, lsl #3]
    ldr w30, [x30, #32]
    eor w30, w2, w30
    cbnz w30, Lfast_gate_slow
    add w30, w2, #1
    cbz w30, Lfast_gate_slow
Lfast_svc_0e_ok:
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    ldr w1, [x17, #52]
    ldr x2, [x17, #56]
    mov x0, #0
    b Lfast_svc_ret

Lfast_svc_27:
    // SVC 0x27: OutputDebugString(x0 str, x1 len) -> x0 = 0 when g_flag.dbg == 0
    adrp x30, _g_flag@PAGE
    add x30, x30, _g_flag@PAGEOFF
    ldr w30, [x30, #12]
    cbnz w30, Lfast_gate_slow
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    mov x0, #0
    b Lfast_svc_ret

Lfast_svc_29:
    // SVC 0x29: GetInfo(out*, w1 id, handle, subid) -> x0 = 0, x1 = dm_fast_info_val[w1] for immutable id < 32
    lsr w30, w1, #5
    cbnz w30, Lfast_gate_slow
    adrp x30, _dm_fast_info_mask@PAGE
    add x30, x30, _dm_fast_info_mask@PAGEOFF
    ldar w30, [x30]
    lsr w30, w30, w1
    tbz w30, #0, Lfast_gate_slow
    adrp x30, _dm_fast_info_val@PAGE
    add x30, x30, _dm_fast_info_val@PAGEOFF
    and x16, x1, #31
    ldr x1, [x30, x16, lsl #3]
    mov x0, #0
    mov w16, #0x29
    adrp x30, _dm_gate_fast_thr@PAGE
    add x30, x30, _dm_gate_fast_thr@PAGEOFF
    ldr x17, [x30, x17, lsl #3]
    b Lfast_svc_ret

Lfast_svc_ret:
    // Shared flag-preserving epilogue: x17 = tf, w16 = svc_num, x29 = ret_addr (guest regs[30])
    str w16, [x17, #44]                 // tf->last_svc = svc_num
    str x29, [x17, #24]                 // tf->last_lr = ret_addr
    ldr x30, [x17, #0]                  // tf->nsvc_any++
    add x30, x30, #1
    str x30, [x17, #0]
    ldr x30, [x17, #8]                  // tf->nsvc++
    add x30, x30, #1
    str x30, [x17, #8]
    mov x30, x29
    ret

Lfast_svc_1e:
    // SVC 0x1E: GetSystemTick() -> x0 = 0, x1 = guest_ticks(), dm_clock_reads++ (inline CNTVCTSS_EL0, zero bl, private 64 B gate stack)
    adrp x30, _dm_clock_fast@PAGE
    add x30, x30, _dm_clock_fast@PAGEOFF
    add x16, x30, #32
    ldar w16, [x16]                     // dm_clock_fast.slow_flag
    cbnz w16, Lfast_svc_1e_early_slow
    adrp x16, _dm_gate_clk_ptr@PAGE
    add x16, x16, _dm_gate_clk_ptr@PAGEOFF
    ldr x16, [x16, x17, lsl #3]         // clk_ptr (&dm_clock_reads)
    cbz x16, Lfast_svc_1e_early_slow
    adrp x16, _dm_gate_top@PAGE
    add x16, x16, _dm_gate_top@PAGEOFF
    ldr x16, [x16, x17, lsl #3]         // dm_gate_top[k]
    sub x16, x16, #64
    stp x0, x1, [x16, #0]
    stp x2, x3, [x16, #16]
    stp x4, x5, [x16, #32]
    mrs x0, nzcv
    mov x1, sp
    stp x0, x1, [x16, #48]              // [sp+48]=nzcv, [sp+56]=guest_sp
    add x2, x16, #64
    cmp x1, x2
    b.hs 1f
    sub x2, x2, #0x100000
    cmp x1, x2
    b.lo 1f
    mov sp, x16
    mov x0, x1
    bl _dm_gate_nested
1:  mov sp, x16
    mrs x0, S3_3_C14_C0_6               // CNTVCTSS_EL0 (self-synchronizing, zero ISB)
    ldp x1, x2, [x30, #48]              // cntvct_off, mat_min
    add x0, x0, x1
    cmp x0, x2
    b.lo Lfast_svc_1e_slow_restore
    ldp x2, x3, [x30, #16]              // tbc_lim, lag
    cmp x0, x2
    b.hi Lfast_svc_1e_slow_restore
    ldp x4, x5, [x30, #0]               // tbc_hi, tbc_lo
    mul x4, x0, x4
    umulh x5, x0, x5
    add x0, x4, x5                      // host_ns
    sub x0, x0, x3                      // guest_ns = host_ns - lag
    ldr w4, [x30, #36]                  // is_ounce
    cbnz w4, Lfast_svc_1e_ounce
    add x0, x0, x0, lsl #1              // guest_ns * 3
    lsl x0, x0, #2                      // guest_ns * 12 (mod 2^64, bit-identical to C)
    movz x1, #0x594b
    movk x1, #0x3886, lsl #16
    movk x1, #0xc5d6, lsl #32
    movk x1, #0x346d, lsl #48
    umulh x1, x0, x1
    lsr x1, x1, #7                      // exact floor((guest_ns * 12) / 625)
    b Lfast_svc_1e_done
Lfast_svc_1e_ounce:
    lsr x1, x0, #5
Lfast_svc_1e_done:
    adrp x2, _dm_gate_clk_ptr@PAGE
    add x2, x2, _dm_gate_clk_ptr@PAGEOFF
    ldr x2, [x2, x17, lsl #3]
    ldr x3, [x2]
    add x3, x3, #1
    str x3, [x2]
    adrp x2, _dm_gate_fast_thr@PAGE
    add x2, x2, _dm_gate_fast_thr@PAGEOFF
    ldr x2, [x2, x17, lsl #3]
    mov w3, #0x1e
    str w3, [x2, #44]                   // tf->last_svc = 0x1E
    str x29, [x2, #24]                  // tf->last_lr = ret_addr
    ldr x3, [x2, #0]
    add x3, x3, #1
    str x3, [x2, #0]                    // tf->nsvc_any++
    ldr x3, [x2, #8]
    add x3, x3, #1
    str x3, [x2, #8]                    // tf->nsvc++
    ldr x4, [sp, #48]
    msr nzcv, x4
    mov x0, #0
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    mov x30, x29
    ldr x17, [sp, #56]
    mov sp, x17
    ret
Lfast_svc_1e_slow_restore:
    ldr x4, [sp, #48]
    msr nzcv, x4
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldr x30, [sp, #56]
    mov sp, x30
Lfast_svc_1e_early_slow:
    mov x16, #0x1e                      // restore packed(0, 0x1e)
Lfast_gate_slow:
    adrp x30, _dm_gate_top@PAGE
    add x30, x30, _dm_gate_top@PAGEOFF
    ldr x30, [x30, x17, lsl #3]
    b _dm_gate_static

    .globl _dm_gate_static
    .p2align 2
_dm_gate_static:
    sub x30, x30, #816
    stp x0, x1, [x30, #0]
    stp x2, x3, [x30, #16]
    stp x4, x5, [x30, #32]
    stp x6, x7, [x30, #48]
    stp x8, x9, [x30, #64]
    stp x10, x11, [x30, #80]
    stp x12, x13, [x30, #96]
    stp x14, x15, [x30, #112]
    ldp x9, x10, [sp, #0]
    stp x9, x10, [x30, #128]
    stp x18, x19, [x30, #144]
    stp x20, x21, [x30, #160]
    stp x22, x23, [x30, #176]
    stp x24, x25, [x30, #192]
    stp x26, x27, [x30, #208]
    str x28, [x30, #224]
    stp q0, q1, [x30, #256]
    stp q2, q3, [x30, #288]
    stp q4, q5, [x30, #320]
    stp q6, q7, [x30, #352]
    stp q8, q9, [x30, #384]
    stp q10, q11, [x30, #416]
    stp q12, q13, [x30, #448]
    stp q14, q15, [x30, #480]
    stp q16, q17, [x30, #512]
    stp q18, q19, [x30, #544]
    stp q20, q21, [x30, #576]
    stp q22, q23, [x30, #608]
    stp q24, q25, [x30, #640]
    stp q26, q27, [x30, #672]
    stp q28, q29, [x30, #704]
    stp q30, q31, [x30, #736]
    mrs x9, nzcv
    str x9, [x30, #768]
    mrs x9, fpsr
    str x9, [x30, #776]
    mrs x9, fpcr
    str x9, [x30, #784]
    ldr x9, [sp, #16]
    stp x9, x29, [x30, #232]
    mov x9, sp
    add x10, x9, #16
    str x10, [x30, #792]
    str x16, [x30, #800]
    add x10, x30, #816
    cmp x9, x10
    b.hs 1f
    sub x10, x10, #0x100000
    cmp x9, x10
    b.lo 1f
    mov sp, x30
    mov x0, x9
    bl _dm_gate_nested
1:  mov sp, x30
    ldr x29, [sp, #232]
    ldr x0, [sp, #240]
    mov x1, sp
    ldr x2, [sp, #800]
    bl _gate_dispatch_static
    ldr x9, [sp, #792]
    ldr x10, [sp, #232]
    str x10, [x9, #0]
    ldp x10, x11, [sp, #128]
    stp x10, x11, [x9, #-16]
    // Avoid serializing msr fpcr/fpsr pipeline flushes when host code left FP control/status unchanged (the common case for SVCs).
    ldr x9, [sp, #784]
    mrs x10, fpcr
    cmp x9, x10
    b.eq 2f
    msr fpcr, x9
2:  ldr x9, [sp, #776]
    mrs x10, fpsr
    cmp x9, x10
    b.eq 3f
    msr fpsr, x9
3:  ldr x9, [sp, #768]
    msr nzcv, x9
    ldp q0, q1, [sp, #256]
    ldp q2, q3, [sp, #288]
    ldp q4, q5, [sp, #320]
    ldp q6, q7, [sp, #352]
    ldp q8, q9, [sp, #384]
    ldp q10, q11, [sp, #416]
    ldp q12, q13, [sp, #448]
    ldp q14, q15, [sp, #480]
    ldp q16, q17, [sp, #512]
    ldp q18, q19, [sp, #544]
    ldp q20, q21, [sp, #576]
    ldp q22, q23, [sp, #608]
    ldp q24, q25, [sp, #640]
    ldp q26, q27, [sp, #672]
    ldp q28, q29, [sp, #704]
    ldp q30, q31, [sp, #736]
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldr x19, [sp, #152]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldr x28, [sp, #224]
    ldr x30, [sp, #240]
    ldr x29, [sp, #792]
    sub sp, x29, #16
    ret

// 3) dm_thread_enter(entry, arg, sp): guest thread start. Switch to the guest stack given by the SDK and call entry with x0 = argument;
//    Horizon threads must exit via ExitThread; returning from entry is reported as an error.
    .globl _dm_thread_enter
    .p2align 2
_dm_thread_enter:
    mov sp, x2
    mov x29, #0
    mov x16, x0
    mov x0, x1
    adr x30, 1f
    br x16
1:  bl _dm_thread_returned
    brk #0
