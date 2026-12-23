# Luigi's Mansion 3 (0100DCA0064A6000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS as described there
# ("Registered patches", "Stubs"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADDI, ADRP, B, BL, LDRX

# The Ghost Gallery crash (upstream NXNative 089c1e5b1, seedds with Eduard Rotaru; upstream issue #672): SIGSEGV / SIGBUS at main+0x4723a0 / +0x4723c8 (once +0x47241c in
# normal play) on 1.4.0. Inside RenderManager::RenderFrame (main+0x464920 on 1.4.0) the pass over ECS component list 0x3cd (vtable 0x16babf0: screen-space glow / halo
# billboards) projects up to 5 bones of each entity's model ([comp + 0xb8] -> vtable +0x98 -> skeleton instance) and builds a 4-vertex quad. For each bone hash it takes the
# skeleton handle ([x0]), indexes the engine's handle table (main+0x18868e0: 0x20000 pointers indexed by handle & 0x1ffff, a u16 generation per slot at
# table + 0xffff8 + slot * 2 compared with handle >> 17), binary-searches the skeleton's sorted {hash, index} pairs (count +0x14, offset +0xc) and reads the bone matrix at
# [x0 + 0x10] + index * 64.
# Two bugs in this reader (upstream's reading, by disassembly of the game's own main):
# 1. Unlike 113 other skeleton handle lookups in main (component 0x3cd's own activation helper main+0x48b7b0 among them), it checks neither the handle's generation nor the
#    slot pointer. When ProcessBundleUnloadQueue (main+0x96ece0) frees a ghost's skeleton while its component 0x3cd is still registered, the handle-free routine
#    (main+0x7cb760) puts a free-list link (next_slot | 1) in the slot and bumps its generation, so the lookup reads an odd non-pointer, or an unrelated object once reused.
# 2. A skeleton with no bone pairs, or a hash not found, leaves the index at -1, and the matrix read zero-extends it: +0xffffffff * 64 (+256 GiB), a fault at +0x47241c.
# The stub checks x0 != 0, a non-zero generation equal to table + 0xffff8 + slot * 2, a non-null even slot pointer and a non-zero pair count, then goes on with the search at
# `ldr w11, [x9, #0xc]` (lookup + 0x1c). Any failed check, and a missing hash (the search's b.ne and its mov wN, #-1 now branch to the same exit), restores the component
# loop's index register from its stack slot, sets x22 = 0x100000000 and branches to the loop's own clean skip (main+0x4730b0), so no quad is built from uninitialized
# coordinates.
# NX 18 has no function-matched STUBS (upstream's MATCH_STUBS, which places this on 1.0.0 and 1.4.0 by RenderManager::RenderFrame's fingerprint), so this is a STUBS entry
# of the 1.4.0 main alone (its build ID is the profile's, game.tsv) at upstream's offsets. Without the game's files here, the offsets and original words are upstream's (its
# full rewrites of both mains and instruction replay of every path, 2026-11-28); patch_nso.py asserts the three sites' original words, that none is a rewrite site, and that
# the adrp in the lookup and the one in the handle-free routine name the same table (main+0x18868e0 in upstream's reading), before anything is written. Upstream's live Ghost Gallery retest is still pending.
handle_table = 0x18868e0   # the engine's handle table (1.4.0, upstream's reading; the stub takes it from the lookup's adrp, which must name what the handle-free routine's does)
at_140 = {'lookup': 0x464920 + 0xda34,       # ldr w8, [x0]: the skeleton handle
          'bne': 0x464920 + 0xdacc,          # b.ne +0x14: the search's not-equal exit, into the matrix read with index -1
          'not_found': 0x464920 + 0xdadc,    # mov w28, #-1
          'not_found_orig': '1c008012',
          'skip': 0x464920 + 0xe790,         # the component loop's clean skip
          'idx_reg': 16, 'idx_sp': 0xf0,     # the loop's component index, x16, kept at [sp, #0xf0]
          'handle_free': 0x7cb760}           # the handle-free routine: its adrp at +0x24 names the same table


def _cbz(is64, reg, frm, to):
    off = to - frm
    assert -(1 << 20) <= off < (1 << 20) and off % 4 == 0
    return (0xB4000000 if is64 else 0x34000000) | (((off >> 2) & 0x7FFFF) << 5) | reg


def _bne(frm, to):
    off = to - frm
    assert -(1 << 20) <= off < (1 << 20) and off % 4 == 0
    return 0x54000001 | (((off >> 2) & 0x7FFFF) << 5)


def _tbnz_w(reg, bit, frm, to):
    off = to - frm
    assert -(1 << 15) <= off < (1 << 15) and off % 4 == 0
    return 0x37000000 | ((bit & 0x1F) << 19) | (((off >> 2) & 0x3FFF) << 5) | reg


def skeleton_guard(ctx, at):
    """The billboard skeleton lookup's guard (at: the build's offsets, as at_140)"""
    lookup, bne_site, not_found, skip_target = at['lookup'], at['bne'], at['not_found'], at['skip']
    got = ctx.address(lookup + 8)
    assert got == ctx.address(at['handle_free'] + 0x24), 'billboard skeleton lookup: the handle table address disagrees with the handle-free routine'
    ctx.site(lookup, '080040b9')                 # ldr w8, [x0]
    ctx.site(bne_site, 'a1000054')               # b.ne +0x14
    ctx.site(not_found, at['not_found_orig'])    # mov w28 / w27, #-1

    start = ctx.here()
    skip = start + 18 * 4
    ctx.emit(_cbz(True, 0, ctx.here(), skip))          # cbz x0, skip
    ctx.emit(0xB9400008)                               # ldr w8, [x0]
    ctx.emit(0xD3517D0A)                               # ubfx x10, x8, #17, #15      the handle's generation
    ctx.emit(_cbz(False, 10, ctx.here(), skip))        # cbz w10, skip
    ctx.emit(0x92404108)                               # and x8, x8, #0x1ffff       the slot
    ctx.emit(ADRP(9, ctx.here(), got))                 # adrp x9, table
    ctx.emit(ADDI(9, 9, got & 0xFFF))                  # add x9, x9, #(table & 0xfff)
    ctx.emit(0x8B08052B)                               # add x11, x9, x8, lsl #1
    ctx.emit(0x321D43EC)                               # mov w12, #0xffff8          the generation table
    ctx.emit(0x786C696B)                               # ldrh w11, [x11, x12]
    ctx.emit(0x6B0B015F)                               # cmp w10, w11
    ctx.emit(_bne(ctx.here(), skip))                   # b.ne skip                  a freed or reused slot
    ctx.emit(0xF8687929)                               # ldr x9, [x9, x8, lsl #3]
    ctx.emit(_cbz(True, 9, ctx.here(), skip))          # cbz x9, skip               a null slot
    ctx.emit(_tbnz_w(9, 0, ctx.here(), skip))          # tbnz w9, #0, skip          a free-list link
    ctx.emit(0xB940152A)                               # ldr w10, [x9, #0x14]       the bone pair count
    ctx.emit(_cbz(False, 10, ctx.here(), skip))        # cbz w10, skip              no bones
    ctx.emit(B(ctx.here(), lookup + 0x1C))             # b lookup + 0x1c            ldr w11, [x9, #0xc]: the search
    assert ctx.here() == skip
    ctx.emit(LDRX(at['idx_reg'], 31, at['idx_sp'] // 8))   # ldr xN, [sp, #off]   the component loop's index, which the bone loop overwrote
    ctx.emit(0xD2C00036)                                   # movz x22, #1, lsl #32
    ctx.emit(B(ctx.here(), skip_target))                   # the loop's clean skip: no quad for this component

    ctx.put(lookup, [B(lookup, start)], 'billboard skeleton lookup (Ghost Gallery crash): check the handle\'s generation, the slot pointer and the bone count first')
    ctx.put(bne_site, [0x54000081], 'billboard skeleton lookup (Ghost Gallery crash): a missing bone hash goes to the skip, not on with index -1')
    ctx.put(not_found, [B(not_found, skip)], 'billboard skeleton lookup (Ghost Gallery crash): skip the component when the bone hash is not found')


# Worker core 1 waits on its light event (DM_LM3_WORKER_WAIT; NX18-X2.0 s1-ghidra-2026-11-29.md E3), 1.4.0 main only. The job system has three contexts ([main+0x1cea930] + 8:
# their array); a worker whose context has byte +0x61 set waits on its light event when it finds no job (WaitLightEvent at main+0x7a91a0 in the worker loop main+0x7a9130), and
# with +0x61 clear it polls with SleepThread(0) (main+0x7a91ac). nnMain sets +0x61 and registers the context in both signal lists for context 2 only (main+0xb5eef4..+0xb5ef40,
# inline), so worker core 1 polls whenever it is idle: 220k-525k yields per 300 frames on the iPhone (lm3-r2, before the 11-21 yield parks), 'moved on' 0. The game's own setter
# main+0x7a8e90 (w0 the context, w1 the flag) does the same for any context and is what it uses around its applets (it sets every context and restores each after: the web
# page's restore loop at main+0xb5cd00). With the switch (a game switch at state +0x300 of the switch page) nnMain calls it for context 1 just after its context-2 block, before
# the workers are created (from main+0xb5ef4c): mov w0,#1; mov w1,#1; bl main+0x7a8e90, then the add the site held. At that point x0 / x1 are written before they are read
# (main+0xb5ef70, +0xb5ef78), the setter writes only x8-x11 and the flags (x8 is written by the site's own add, x9-x11 and the flags are not read before the blr at main+0xb5ef84),
# and nnMain keeps x30 on its stack (it has called memset). x16 / x17 are the stub's scratch; the stack is not touched. Both paths into the site (the context-2 block and its
# b.eq at main+0xb5ef04) go through the stub
worker_build = '79e5950ffa85acf63e28c9aec051eac2'   # 1.4.0 (v327680) main
sw_worker = 0x300   # switch page word: DM_LM3_WORKER_WAIT
worker_site, worker_setter = 0xb5ef44, 0x7a8e90
worker_context = ((0xb5eef4, 0xf9400668),   # ldr x8,[x19,#8]          the job system's context array
                  (0xb5eef8, 0xf9400908),   # ldr x8,[x8,#0x10]         context 2
                  (0xb5eefc, 0x39418509),   # ldrb w9,[x8,#0x61]        its event-wait flag
                  (0xb5ef04, 0x54000200),   # b.eq main+0xb5ef44        already set: on at the site
                  (0xb5ef48, 0x91004113),   # add x19,x8,#0x10          after the site
                  (worker_setter + 0x8, 0xf9400509),    # ldr x9,[x8,#8]   the setter: the context array
                  (worker_setter + 0xc, 0xf860d92a),    # ldr x10,[x9,w0,sxtw #3]
                  (worker_setter + 0x10, 0x39418549),   # ldrb w9,[x10,#0x61]
                  (worker_setter + 0x14, 0x1200002b),   # and w11,w1,#1
                  (worker_setter + 0x20, 0x3901854b))   # strb w11,[x10,#0x61]
add_x8_sp_110 = 0x910443e8


def worker_wait(ctx):
    ctx.site(worker_site, struct.pack('<I', add_x8_sp_110).hex())
    if hasattr(ctx, 'orig_words'):
        for at, w in worker_context:
            got = ctx.orig_words(at, 1)[0]
            assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} beside nnMain\'s job contexts / the event-wait setter'
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    ctx.emit(0xb9400211 | (sw_worker // 4) << 10)    # ldr w17,[x16,#0x300]   DM_LM3_WORKER_WAIT
    ctx.emit(0x34000091)                             # cbz w17,+16            0: as shipped
    ctx.emit(0x52800020)                             # mov w0,#1              context 1 (worker core 1)
    ctx.emit(0x52800021)                             # mov w1,#1              event wait on
    ctx.emit(BL(ctx.here(), worker_setter))          # bl main+0x7a8e90       the game's setter
    ctx.emit(add_x8_sp_110)                          # add x8,sp,#0x110       the site's instruction
    ctx.emit(B(ctx.here(), worker_site + 4))
    ctx.put(worker_site, [B(worker_site, start)], f'nnMain: job context 1 waits on its light event when idle with DM_LM3_WORKER_WAIT (state +{sw_worker:#x}; 0 = it polls with SleepThread(0) as shipped)')


# The dynamic resolution acts at 60 fps (DM_LM3_DRS60; NX18-X2.0 s1-ghidra-2026-11-29.md P2), 1.4.0 main only. The controller main+0x45d420 (from the frame task main+0x79f480)
# averages the last frames' frame time (s9, main+0x45dbe8) and GPU time (s14, main+0x45dcf0, from the ring main+0x17ce020) in milliseconds, and drops the scale to its floor
# (0.8333, main+0x13c95a8) when the frame time is over 34.0 (main+0x13c9134, loaded at main+0x45ddb8) or the GPU time over 32.0 (main+0x13c959c, loaded at main+0x45ddcc); else it
# climbs back toward 1.0. Before that, where [main+0x1be5944] is 1 and the performance configuration is not the handheld one (0x20004), it treats the GPU as the limit only when
# the GPU time is over the same 32.0 (loaded again at main+0x45dd7c) and the frame time at least 0.95 of it; otherwise it scales the GPU time by 0.8 for the test and holds the
# climb ([+0xc148] >= 20). Those are 30 fps budgets: at 60 the phone's GPU times of 12-22 ms never pass 32, so the scale stays 1.0 while the heavy rooms drop frames (lm3-r2: GPU
# p50 17-19 ms, 153 drops in two windows). With the switch, each of the three loads goes to a stub that loads the game's value first and, while the game's own frame limiter
# (main+0x13c94dc, the float hle_fpslock.c writes: 16.167 ms at 60, the shipped 33.333 at 30 and under the heat or Low Power Mode hold) is under 25 ms, puts the 60 fps budget in
# its place: 17.0 ms for the frame, 16.0 for the GPU (half the game's, the same margins over a 16.67 ms frame). At 30 the game's own budgets stay, so Battery Saver and the holds
# need nothing else, and the limiter word follows a preset picked in game. The constants themselves are not rewritten (32.0 has 6 readers). Each site's adrp (x8: the page of
# main+0x13c9000, which holds the budgets and the limiter's float) and load are asserted; the stubs use x16 / x17 and s16 / s17 (the function never reads v16 / v17, and the
# flags are written again by the fcmp after each site before any read)
drs_sites = ((0x45ddb8, 0x45ddb4, 0xbd413500, 0, 0x134, 0x31),   # ldr s0,[x8,#0x134]   frame time budget 34.0 -> 17.0
             (0x45ddcc, 0x45ddc8, 0xbd459d00, 0, 0x59c, 0x30),   # ldr s0,[x8,#0x59c]   GPU budget 32.0 -> 16.0
             (0x45dd7c, 0x45dd78, 0xbd459d01, 1, 0x59c, 0x30))   # ldr s1,[x8,#0x59c]   the GPU-bound test's 32.0 -> 16.0
drs_page_adrp = 0x90007b68   # adrp x8, main+0x13c9000 from the page of main+0x45d000
drs_limiter = 0x4dc          # main+0x13c94dc: the limiter's frame time in ms, on the same page
sw_drs60 = 0x304             # switch page word: DM_LM3_DRS60
drs_controller_words = ((0x45dbe8, 0x1e211809),   # fdiv s9,s0,s1      the frame time average
                        (0x45dcf0, 0x1e22180e),   # fdiv s14,s0,s2     the GPU time average
                        (0x45ddc0, 0x1e202120),   # fcmp s9,s0         against the frame budget
                        (0x45ddd0, 0x1e2021c0),   # fcmp s14,s0        against the GPU budget
                        (0x45dd84, 0x1e2121c0),   # fcmp s14,s1        the GPU-bound test
                        (0x45ddbc, 0xbd45aa6d))   # ldr s13,[x19,#0x5a8]   the floor, 0.8333


def _fmov_s(rd, imm8): return 0x1e201000 | imm8 << 13 | rd   # fmov sD, #imm (0x30 16.0, 0x31 17.0, 0x39 25.0)


def drs60(ctx):
    if hasattr(ctx, 'orig_words'):
        for site, adrp_at, ldr, *_ in drs_sites:
            got = ctx.orig_words(adrp_at, 1)[0]
            assert got == drs_page_adrp, f'main+{adrp_at:#x}: {got:08x}, not adrp x8 of main+0x13c9000 before the budget load at main+{site:#x}'
        for at, w in drs_controller_words:
            got = ctx.orig_words(at, 1)[0]
            assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} in the dynamic-resolution controller'
    for site, _, ldr, rt, off, imm8 in drs_sites:
        ctx.site(site, struct.pack('<I', ldr).hex())
        assert ldr == 0xbd400000 | (off // 4) << 10 | 8 << 5 | rt
        start = ctx.here()
        ctx.emit(ldr)                                                 # ldr sT,[x8,#off]       the game's 30 fps budget
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        ctx.emit(0xb9400211 | (sw_drs60 // 4) << 10)                  # ldr w17,[x16,#0x304]   DM_LM3_DRS60
        back = start + 9 * 4
        ctx.emit(0x34000000 | ((back - ctx.here()) >> 2) << 5 | 17)   # cbz w17,back           0: the game's budget
        ctx.emit(0xbd400000 | (drs_limiter // 4) << 10 | 8 << 5 | 16)   # ldr s16,[x8,#0x4dc]   the limiter's frame time
        ctx.emit(_fmov_s(17, 0x39))                                   # fmov s17,#25.0
        ctx.emit(0x1e312200)                                          # fcmp s16,s17
        ctx.emit(0x54000005 | ((back - ctx.here()) >> 2) << 5)        # b.pl back              25 ms or more (30 fps), or not a number: the game's budget
        ctx.emit(_fmov_s(rt, imm8))                                   # fmov sT,#17.0 / #16.0  the 60 fps budget
        assert ctx.here() == back
        ctx.emit(B(ctx.here(), site + 4))
        ctx.put(site, [B(site, start)], f'dynamic resolution: the {"frame time" if off == 0x134 else "GPU"} budget at main+{0x13c9000 + off:#x} becomes '
                f'{16 + (imm8 & 0xf)}.0 ms while the frame limiter is under 25 ms (60 fps), with DM_LM3_DRS60 (state +{sw_drs60:#x}; 0 = the game\'s 30 fps budgets)')


# Native camera aspect ratio (CAMERA_ASPECT), 1.4.0 main: main+0x67c24 (`fdiv s0, s0, s1` right before `add sp, sp, #0x20; ret`)
# returns the host's screen aspect ratio R at state +0x64 when non-zero (falling back to 16:9 when 0), acknowledged at +0x68 with `stlr`.
aspect_site = 0x67c24
aspect_orig = '0018211e'   # fdiv s0, s0, s1


def camera_aspect(ctx):
    ctx.site(aspect_site, aspect_orig)
    entry = ctx.here()
    for w in (
        0x1e211800,                         # original: fdiv s0, s0, s1
        ADRP(16, entry + 4, ctx.state),     # adrp x16, state
        0xb9406611,                         # ldr  w17, [x16, #0x64]
        0x34000051,                         # cbz  w17, +8
        0x1e270220,                         # fmov s0, w17
        ADDI(16, 16, 0x68),                 # add  x16, x16, #0x68
        0x889ffe11,                         # stlr w17, [x16]
        B(entry + 7 * 4, aspect_site + 4),
    ):
        ctx.emit(w)
    ctx.put(aspect_site, [B(aspect_site, entry)],
            'camera aspect: host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


def lm3_stubs(ctx):
    skeleton_guard(ctx, at_140)
    if not getattr(ctx, 'state', 0):   # no switch page: the worker wait is left out, a red line
        print('[RED] worker core 1\'s event wait (DM_LM3_WORKER_WAIT) and the 60 fps dynamic resolution (DM_LM3_DRS60): no switch page in this module; left out'); return
    env = getattr(ctx, 'env', lambda *a: None)
    env('DM_LM3_WORKER_WAIT', sw_worker, 1, 1, 1)   # on by default (the test policy: efficiency on); 0 = as shipped
    worker_wait(ctx)
    env('DM_LM3_DRS60', sw_drs60, 1, 1, 1)   # on by default (Balanced and Battery Saver; Quality's preset 0, game.tsv); 0 = the game's 30 fps budgets at any frame rate
    drs60(ctx)
    camera_aspect(ctx)


lm3_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {worker_build: lm3_stubs}   # 1.4.0 (v327680) main

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md)
BINDING = [
    {'what': 'RenderManager::RenderFrame\'s billboard skeleton lookup checks the handle and skips missing bones (the Ghost Gallery crash)', 'now': 'build', 'goal': 'game', 'purpose': 'runtime',
     'why': "the game's own billboard pass reads a skeleton handle without the generation check of the game's other lookups and goes on with index -1 for a missing bone hash; "
            "upstream NXNative 089c1e5b1 places it by the function's fingerprint on 1.0.0 and 1.4.0",
     'blocked': 'NX 18 has no function-matched STUBS (upstream\'s MATCH_STUBS): a STUBS entry of the 1.4.0 main at upstream\'s offsets, its three sites\' words and the handle table\'s address asserted',
     'checked': "upstream's: 1.0.0 and 1.4.0 mains by disassembly, full rewrites and instruction replay of every path (2026-11-28); not on the game's files here"},
    {'what': "worker core 1 waits on its light event when idle instead of polling with SleepThread(0) (DM_LM3_WORKER_WAIT)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "nnMain's job-context setup, at a fixed site of one build, calls the game's own event-wait setter for context 1 as it does for context 2 inline",
     'kept': 'one build (1.4.0); convert to a function-matched site when an update appears',
     'checked': "1.4.0 main: nnMain main+0xb5eef4..+0xb5ef84, the setter main+0x7a8e90, the worker loop main+0x7a9130 and the register use after the site by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
    {'what': "the dynamic resolution's frame-time and GPU budgets are 60 fps ones while the frame limiter is at 60 (DM_LM3_DRS60)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the controller compares only against 30 fps budgets (34.0 / 32.0 ms), so at 60 it never lowers the resolution; three budget loads of one build go through stubs keyed by the game's own limiter float",
     'kept': 'one build (1.4.0); convert to a function-matched site when an update appears',
     'checked': "1.4.0 main: the controller main+0x45d420..+0x45df58 by disassembly (Capstone, 2026-11-30): the three loads, their adrp, the averages and compares asserted; the real main rewritten, the stubs disassembled"},
    {'what': 'native camera aspect ratio return (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': 'the camera aspect return at main+0x67c24 (fdiv s0, s0, s1) is a fixed site of the 1.4.0 main build',
     'kept': 'one build (1.4.0); convert to a function-matched stub if another update appears'},
]
