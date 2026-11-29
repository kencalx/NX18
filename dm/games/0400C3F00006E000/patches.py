# Mario Kart World (0400C3F00006E000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py;
# MATCH_FRAME_STEP as described there ("Registered patches"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B, BL

# The framework's frame interval. Once a frame the function at main+0x3a9e28 (v0; x19 the framework) picks the interval in vsyncs at [x19+0x214]: its frame mode at [x19+0x210]
# (+0xa0) is 1 = interval 1, 2 = interval 2 (the game's 30 fps mode), 0 = chosen from the frame's CPU time alone ([x19+0x128], the time to the end of the calc call; the whole
# frame's is [x19+0xe8]), so a frame that waits on the GPU keeps interval 1. The interval is added to the vsync counter the game steps by (the global at main+0x33e6ae8) and set
# as the present interval. On a Mac whose frames take longer than a vsync the game played in slow motion (seen by the user, 2026-11-08). The stub hands the interval the host's step
# instead, at most 2 (the game's own intervals), and counts the vsyncs stepped; the game's 30 fps mode stays its own and is published as a step the game fixes (state +0x24), so the
# host holds those frames 2 vsyncs. Until the host has decided a step, and at fps_target 0, the game's own choice runs. x8, x16 and x17 are free at the site (x8 is loaded there;
# the function uses neither x16 nor x17). Lichii (a GPL emulator; only the facts were taken) found the mode load (its commit 8f70204825: ldr w8,[x19,#0x210], 2 = 30 fps,
# CPU time at +0x128, whole frame at +0xe8)
def frame_step(ctx):
    here, emit, fs_site, fs_put, FS_STATE_OFF, base = ctx.here, ctx.emit, ctx.site, ctx.put, ctx.state, ctx.base
    site, interval = base + 0xa0, base + 0x13c
    ctx.step_max = 2   # the stub caps the step at the game's own intervals: the host holds frames at most 2 vsyncs, or hold 3 played at 2/3 speed and the debt it paid back was lost (upstream 1e3fd031)
    fs_site(site, '681242b9')       # ldr w8,[x19,#0x210]
    fs_site(interval, '681602b9')   # str w8,[x19,#0x214]: the interval, then the frame goes on
    start = here(); emit(ADRP(16, here(), FS_STATE_OFF))
    for w in (0xb9400211,   # ldr w17,[x16]          target fps (0 = off)
              0x34000211,   # cbz w17,orig (+16)
              0xb9421268,   # ldr w8,[x19,#0x210]    the game's frame mode
              0x7100091f,   # cmp w8,#2
              0x54000100,   # b.eq fixed (+8)        its 30 fps mode
              0xb900261f,   # str wzr,[x16,#0x24]    no step the game fixes
              0xb9402211,   # ldr w17,[x16,#0x20]    step in vsyncs
              0x34000151,   # cbz w17,orig (+10)     not decided yet
              0x52800048,   # mov w8,#2
              0x71000a3f,   # cmp w17,#2
              0x1a889228,   # csel w8,w17,w8,ls      at most 2
              0x14000002,   # b count (+2)
              0xb9002608,   # fixed: str w8,[x16,#0x24]   the host holds 2 vsyncs
              0xf9401a11,   # count: ldr x17,[x16,#0x30]
              0x8b284231,   # add x17,x17,w8,uxtw
              0xf9001a11):  # str x17,[x16,#0x30]    vsyncs stepped
        emit(w)
    emit(B(here(), interval))
    emit(0xb9421268); emit(B(here(), site + 4))   # orig: ldr w8,[x19,#0x210]; back
    fs_put(site, [B(site, start)], 'frame interval: the host\'s step, at most 2, unless the game\'s 30 fps mode is set (state page target fps; 0 = the game\'s choice by CPU time)')

MATCH_FRAME_STEP = {'main': [
    {'name': 'frame interval from the host\'s step', 'size': 0x290, 'fingerprints': ['fe68735d459ac00d848aa10c5da10964193abc0c950c35cafe5203606de3ea29'], 'stub': frame_step},   # v0 main+0x3a9e28
]}

# The job runners' per-item yields (Ghidra study 2026-11-28, E3; DM_MKW_YIELD_MASK). Four copies of the engine's parallel job runner (main+0x18fc80, 0x11dc B, which the main thread
# runs through main+0x18f940; main+0x1cd220 for RenderDisplay::calcDL; main+0xe32ba0, the WorkerMgr workers'; and the low-level runners at main+0x0..+0x5800) claim each item,
# phase or record with an atomic add (ldadd) and call nn::os::YieldThread right after every claim, whether the item had work or not (a no-op item is only claimed). On the phone
# (mkw-r2, 2026-11-16) the main thread made 8,000-10,000 yields a frame (0.4-0.75 ms of host time a frame) and WorkerMgr/Worker1-3 2.0-3.6 M a window each: 1.3-2.0 s of CPU in
# tight runs per 300 frames; their lock spins were only 46-583 a window, so the cost is the yields, each an SVC on the host where the Switch's is cheap. Each of these bl goes to
# a stub that yields only when the claimed index (the ldadd's old value, still in its register) has no bit of DM_MKW_YIELD_MASK set (state +0x300; 31 by default: one claim in
# 32; 0: every claim, as shipped). No counter of its own: the index spreads the yields over the threads, with no store and no cache line. Left out: main+0x1c54, the claim loop of
# the join helper that waits for its counter to turn positive (a wait, not a run of items). The sites are calls, so x16 / x17 and the flags are the callee's; the stub writes
# only w17 and x16 and never the flags. At some low-level sites the ldadd's addend is not read, so the rate there may not be exactly one in 32
sw_yield_mask = 0x300
yield_plt = 0x282c5b0   # nn::os::YieldThread's PLT stub
claim_yields = (   # (site, original bl, the claimed index register, the ldadd right before it: its old value is that register)
    (0x418, '66b0a094', 22, 0xb8350116), (0x590, '08b0a094', 22, 0xb8350116), (0x6b4, 'bfafa094', 22, 0xb8350116), (0xdec, 'f1ada094', 22, 0xb8290116),
    (0x11a4, '03ada094', 24, 0xb8290118), (0x19cc, 'f9aaa094', 23, 0xb8280337), (0x5784, '8b9ba094', 21, 0xb8390115),
    (0x190218, 'e6709a94', 24, 0xb8290118), (0x1902a0, 'c4709a94', 24, 0xb8290118), (0x1903c8, '7a709a94', 24, 0xb8280138), (0x190ce4, '336e9a94', 24, 0xb8290118),
    (0x1cd43c, '5d7c9994', 21, 0xb8380115), (0x1cd7c4, '7b7b9994', 19, 0xb8290113), (0x1cd8d8, '367b9994', 21, 0xb8330355), (0x1cdd04, '2b7a9994', 19, 0xb8290113),
    (0xe3316c, '11e56794', 24, 0xb8290118), (0xe331f4, 'efe46794', 24, 0xb8290118), (0xe3331c, 'a5e46794', 24, 0xb8280138), (0xe33ca4, '43e26794', 24, 0xb8290118))


def ldadd_old(w):   # the register an ldadd (any order, 32-bit) loads the old value into, or None
    return w & 31 if w & 0xff20fc00 == 0xb8200000 else None


def claim_yield(ctx):
    # No state page (the frame step was not placed: a rewrite without DM_GAME): the change is left out with a red line, and the rest of the rewrite goes on as before it
    if not getattr(ctx, 'state', 0):
        print('[RED] the job runners\' claim yields (DM_MKW_YIELD_MASK): no frame step state page in this main; left out'); return
    getattr(ctx, 'env', lambda *a: None)('DM_MKW_YIELD_MASK', sw_yield_mask, 31, 1, 4095)   # 0 = every claim yields, as shipped
    for site, orig, rt, claim in claim_yields:
        assert struct.pack('<I', BL(site, yield_plt)).hex() == orig and ldadd_old(claim) == rt, f'main+{site:#x}: the table is not a bl to YieldThread after an ldadd into w{rt}'
        ctx.site(site, orig)
        if hasattr(ctx, 'orig_words'):   # the ldadd as the file has it (an exclusive access may gain ordering in the rewrite: ldadd_old ignores those bits)
            got = ctx.orig_words(site - 4, 1)[0]
            assert got == claim, f'main+{site - 4:#x}: {got:08x}, not the ldadd {claim:08x} whose old value is w{rt}'
        start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
        for w in (0xb9400211 | (sw_yield_mask // 4) << 10,   # ldr w17,[x16,#0x300]   DM_MKW_YIELD_MASK
                  0x0a000231 | rt << 16,                     # and w17,w17,wRT         the claimed index's bits in the mask
                  0x35000051):                               # cbnz w17,+2             any: this claim does not yield
            ctx.emit(w)
        ctx.emit(B(ctx.here(), yield_plt))   # yield: YieldThread returns to the site's next instruction
        ctx.emit(0xd65f03c0)                 # ret
        ctx.put(site, [BL(site, start)], f'YieldThread after a job claim only when the claimed index (w{rt}) has no bit of DM_MKW_YIELD_MASK (state +{sw_yield_mask:#x}; 0 = every claim)')


STUBS = {'9e244438c3d8ef1c703a6a85ef99c4f0': claim_yield}   # v0 main

BINDING = [
    {'what': 'frame interval from the host\'s step', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's own interval choice, found by its function's fingerprint on any build that keeps the function",
     'checked': 'v0 main: one function with this fingerprint, the site and its free registers read by disassembly (2026-11-08)'},
    {'what': "the job runners' per-item yields on one claim in 32 (DM_MKW_YIELD_MASK)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "19 bl YieldThread right after an ldadd claim in four copies of the engine's job runner, at fixed sites of one build; a generic claim_yield rule of the rewriter (OoT's 11, Bananza's 8 sites) would carry it",
     'kept': 'one build (v0); the generic rule waits for the OoT and Bananza sites to be checked as progress loops',
     'checked': 'v0 main: the 19 sites, their bl words and the ldadd before each by disassembly of main.elf (radare2, 2026-11-28); the real v0 main rewritten'},
]
