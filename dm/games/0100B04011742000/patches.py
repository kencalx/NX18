# Monster Hunter Rise (0100B04011742000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS as described there
# ("Registered patches", "Stubs"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B, BL

# The frame limiter's last stretch slept, not spun (DM_MHR_LIMIT_SLEEP; NX18-X2.0 s1-ghidra-2026-11-29.md E5), 16.0.2 main only. The frame loop main+0x6b1041c (0x468 bytes,
# virtual through the thunk main+0x6b0fc44) waits out the frame in main+0x6b10774..+0x6b107d4: it reads the tick (GetSystemTickOrdered, each read a host clock gate), works out
# the milliseconds left in d0 (main+0x6b107c0) and, while 2 ms or more are left (d10, fmov d10,#2.0 at main+0x6b106d4), calls SleepThread(1 ms) through the game's sleep wrapper
# (mov w0,#1 at main+0x6b107cc; bl main+0x6c77610, which tail-branches to SleepThread with w0 x 1,000,000 ns); under 2 ms it re-reads the tick with no sleep. So a frame with
# headroom costs one wake a millisecond and up to 2 ms of a core spinning on the clock: at 30 fps (Battery Saver, the heat and Low Power Mode holds) about 15 wakes a frame.
# With the switch (a game switch at state +0x300 of the switch page) the threshold is 0.5 ms (fmov d10,#0.5) and each pass at the sleep sleeps the time left less 0.3 ms in one
# SleepThread (d0 x 1,000,000 - 300,000 ns, at least 0), straight to the PLT stub, then goes on at the loop's head as the game's own sleep does. The game steps by the time that
# really passed (+0x41c), so pacing stays its own; the 0.3 ms margin covers the host's late wake. Both stubs write only x16 / x17 besides what the game's own code there writes
# (d10; x0, d16 and x30 at the call, which the game's bl clobbers too): the function never reads x16 / x17 or v16 / v17, the flags are set again by the loop's fcmp before any
# branch reads them, and the stack is not touched. With the switch 0 both run the shipped instructions. The two sites, the loop's words around them and the sleep wrapper's
# words (its tail branch names the PLT stub the stub calls) are asserted
limit_build = 'c9a3dd7702075ecd90101f4555389582'   # 16.0.2 (v2228224) main
sw_limit = 0x300   # switch page word: DM_MHR_LIMIT_SLEEP
thr_site, sleep_site, loop_head = 0x6b106d4, 0x6b107cc, 0x6b10774
fmov_d10_2, fmov_d10_half = 0x1e60100a, 0x1e6c100a   # fmov d10,#2.0 / #0.5
mov_w0_1 = 0x52800020
sleep_wrapper = 0x6c77610
limit_context = ((0x6b107c0, 0x1e6c0860),   # fmul d0,d3,d12        the milliseconds left
                 (0x6b107c4, 0x1e6a2000),   # fcmp d0,d10
                 (0x6b107c8, 0x54fffd6b),   # b.lt main+0x6b10774   under the threshold: the tick again
                 (0x6b107d0, BL(0x6b107d0, sleep_wrapper)),   # bl the sleep wrapper (milliseconds)
                 (0x6b107d4, B(0x6b107d4, loop_head)),        # b the loop's head
                 (0x6b106d0, 0x1e68192d),   # fdiv d13,d9,d8        before the threshold
                 (0x6b106d8, 0xd2c80017))   # mov x23,#0x400000000000
wrapper_words = (0xb005cd48, 0xb9463108, 0x7100001f, 0x52807d09, 0x5288480a, 0x72a001ea, 0x9a8a0129, 0x1a800108, 0x2a0803e8, 0x9b087d20)   # adrp / ldr the global, cmp w0,#0, the two units, csel, mul x0


def limit_sleep(ctx):
    ctx.site(thr_site, struct.pack('<I', fmov_d10_2).hex())
    ctx.site(sleep_site, struct.pack('<I', mov_w0_1).hex())
    plt = None
    if hasattr(ctx, 'orig_words'):
        for at, w in limit_context:
            got = ctx.orig_words(at, 1)[0]
            assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} in the frame limiter\'s wait'
        got = ctx.orig_words(sleep_wrapper, len(wrapper_words) + 1)
        assert tuple(got[:-1]) == wrapper_words, f'main+{sleep_wrapper:#x}: not the sleep wrapper (milliseconds to SleepThread)'
        tail = got[-1]
        assert tail & 0xfc000000 == 0x14000000, f'main+{sleep_wrapper + 0x28:#x}: {tail:08x}, not the wrapper\'s tail branch to SleepThread'
        plt = sleep_wrapper + 0x28 + ((((tail & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)
    plt = plt or 0x7d42b10   # docs_patches.py's dry run has no text: the 16.0.2 PLT stub, as the tail branch names it
    # the threshold: 0.5 ms with the switch
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    for w in (0xb9400211 | (sw_limit // 4) << 10,   # ldr w17,[x16,#0x300]   DM_MHR_LIMIT_SLEEP
              fmov_d10_2,                            # fmov d10,#2.0          as shipped
              0x34000051,                            # cbz w17,+8
              fmov_d10_half):                        # fmov d10,#0.5
        ctx.emit(w)
    ctx.emit(B(ctx.here(), thr_site + 4))
    ctx.put(thr_site, [B(thr_site, start)], f'frame limiter: it spins under 0.5 ms left, not 2 ms, with DM_MHR_LIMIT_SLEEP (state +{sw_limit:#x}; 0 = as shipped)')
    # the sleep: the time left less 0.3 ms with the switch
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    for w in (0xb9400211 | (sw_limit // 4) << 10,   # ldr w17,[x16,#0x300]   DM_MHR_LIMIT_SLEEP
              0x34000191,                            # cbz w17,+48            0: the game's 1 ms
              0xd2e825d0,                            # movz x16,#0x412e,lsl #48
              0xf2d09010,                            # movk x16,#0x8480,lsl #32   1e6 as a double
              0x9e670210,                            # fmov d16,x16
              0x1e700810,                            # fmul d16,d0,d16        the milliseconds left in ns
              0x9e780200,                            # fcvtzs x0,d16
              0x52927c10,                            # mov w16,#0x93e0
              0x72a00090,                            # movk w16,#0x4,lsl #16  300,000 ns
              0xcb100000,                            # sub x0,x0,x16
              0x8aa0fc00):                           # bic x0,x0,x0,asr #63   at least 0
        ctx.emit(w)
    ctx.emit(BL(ctx.here(), plt))                    # bl SleepThread
    ctx.emit(B(ctx.here(), loop_head))               # b the loop's head, as the game's own sleep does
    assert ctx.here() == start + 4 * 14
    ctx.emit(mov_w0_1)                               # mov w0,#1              as shipped: 1 ms
    ctx.emit(B(ctx.here(), sleep_site + 4))          # b the bl
    ctx.put(sleep_site, [B(sleep_site, start)], f'frame limiter: one sleep of the time left less 0.3 ms with DM_MHR_LIMIT_SLEEP (state +{sw_limit:#x}; 0 = 1 ms steps as shipped)')


def mhr_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page: nothing written, a red line
        print('[RED] the frame limiter sleep (DM_MHR_LIMIT_SLEEP): no switch page in this module; left out'); return
    getattr(ctx, 'env', lambda *a: None)('DM_MHR_LIMIT_SLEEP', sw_limit, 1, 1, 1)   # on by default (the test policy: efficiency on); 0 = as shipped
    limit_sleep(ctx)


mhr_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {limit_build: mhr_stubs}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md)
BINDING = [
    {'what': "the frame limiter's last 2 ms of clock spin and 1 ms sleeps as one sleep of the time left less 0.3 ms (DM_MHR_LIMIT_SLEEP)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "RE Engine's frame loop wait at fixed sites of one build (its threshold constant and its sleep call)",
     'kept': 'one build (16.0.2); convert to a function-matched site when an update appears',
     'checked': "16.0.2 main: the frame loop main+0x6b1041c, its wait main+0x6b10774..+0x6b107d4, the sleep wrapper main+0x6c77610 and its PLT tail branch, and the function's register use by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
]
