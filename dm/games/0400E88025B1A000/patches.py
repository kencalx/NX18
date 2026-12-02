# Star Fox (0400E88025B1A000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS and OBS as described there.
# Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B

sf_main = 'a7730d0f74d168d90422354c8317f76f'   # v131072

# The socket monitor's poll (Ghidra study 2026-11-28, E10; DM_SF_SOCKMON_MS). Its thread (main+0xb835280) calls its callback, then sleeps 16.67 ms (SleepThread(0xfe4d90 ns): the mov /
# movk at main+0xb8352c0 / +0xb8352c4), 60 times a second for as long as the game runs, with nothing to watch offline (NX 18 has no online play). With the switch the sleep is
# that many milliseconds instead (100 by default: 10 wakes a second; 16 to 1000); 0 or 16 keep the game's 16.67 ms. The stub takes the movk's place and writes only x16, x17 and
# x0, the sleep's argument (a 64-bit TimeSpan the original also builds with 32-bit writes); no compare, so the flags are kept
sw_sockmon = 0x300   # switch page word: DM_SF_SOCKMON_MS
sockmon_site, sockmon_movk = 0xb8352c4, 0x72a01fc0   # movk w0,#0xfe,lsl#16
sockmon_context = ((0xb8352bc, 0x941eefc9),   # bl GetSystemTick
                   (0xb8352c0, 0x5289b200),   # mov w0,#0x4d90         0xfe4d90 ns = 16.67 ms with the movk
                   (0xb8352c8, 0x941eec4a))   # bl SleepThread


def tbnz(rt, bit, frm, to):   # tbnz wt, #bit, to
    off = to - frm; assert -(1 << 15) <= off < (1 << 15) and off % 4 == 0 and 0 <= bit < 32
    return 0x37000000 | (bit << 19) | (((off >> 2) & 0x3fff) << 5) | rt


def sockmon(ctx):
    ctx.site(sockmon_site, struct.pack('<I', sockmon_movk).hex())
    if hasattr(ctx, 'orig_words'):
        for at, w in sockmon_context:
            got = ctx.orig_words(at, 1)[0]
            assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} beside the socket monitor\'s sleep'
    getattr(ctx, 'area', lambda a: None)(sockmon_site)   # the patch area that reaches the site: this main's text is longer than a branch reaches (patch_nso.py TWO)
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    ctx.emit(0xb9400211 | (sw_sockmon // 4) << 10)   # ldr w17,[x16,#0x300]   DM_SF_SOCKMON_MS
    ctx.emit(sockmon_movk)                           # movk w0,#0xfe,lsl#16   the game's 16.67 ms
    ctx.emit(0x51004630)                             # sub w16,w17,#17
    ctx.emit(tbnz(16, 31, ctx.here(), start + 32))   # tbnz w16,#31,back      0 to 16: the game's
    for w in (0x52884810,                            # mov w16,#0x4240
              0x72a001f0,                            # movk w16,#0xf,lsl#16   1,000,000
              0x1b107e20):                           # mul w0,w17,w16         milliseconds in ns
        ctx.emit(w)
    assert ctx.here() == start + 32
    ctx.emit(B(ctx.here(), sockmon_site + 4))
    ctx.put(sockmon_site, [B(sockmon_site, start)], f'socket monitor: its poll sleeps DM_SF_SOCKMON_MS ms (state +{sw_sockmon:#x}; 0 or 16 = the game\'s 16.67 ms)')


# The presets' dynamic-resolution target (Balanced and Battery Saver; NX18-X2.0 s2-ghidra-2026-11-28.md P2 (a)), v131072 main only. The game's own dynamic resolution (update
# main+0xb45ae40) runs its mode-1 controller main+0xb45b960 (handheld; docked the NDSR upscaler turns it off) with the frame's GPU budget at [x1+0x34] (s3) and aims the GPU time
# at max(budget x (1 - 0.1), budget - 2 ms) (the 0.1 at [x1+0x38], the 2 ms at [x1+0x3c]): 15 ms at 60 fps, so on the phone it sits just under its own target and a GPU saving
# turns into resolution, not power. The controller's fcsel at main+0xb45b97c picks that target into s0; the stub runs it, and with DM_SF_DRS_MARGIN=<n> (a game
# switch at state +0x304 of the switch page: ctx.env, the loader writes it at start and about once a second, so the in-game menu's preset change applies at once) sets s0 = budget x (1 - n/16) instead
# (ucvtf s0,w16,#4; fmsub s0,s0,s3,s3, the controller's own multiply-subtract at main+0xb45b96c): 3 (0.1875: 13.5 ms at 60) by default, Balanced; 4 (0.25: 12.5 ms) Battery Saver;
# 0 = the game's own target, word for word (Quality). s1, s2 and the flags keep the game's values. x16 is free there: the controller (a function from main+0xb45b960) writes w16
# before each of its reads (main+0xb45ba24, +0xb45ba4c, +0xb45bb64, +0xb45bb8c) and never reads x17; no branch lands on main+0xb45b97c. The eight words from the function's entry
# to the site are asserted, so a build whose words differ stops instead of patching other code. The mode-2 controller (main+0xb45bde0) takes its target in s0 from its caller and is
# not changed
drs_build = sf_main   # v131072 main
drs_site, drs_back, drs_state = 0xb45b97c, 0xb45b980, 0x304   # +0x300 is DM_SF_SOCKMON_MS's word
drs_context = ((0xb45b960, 0x2d468023),   # ldp s3,s0,[x1,#0x34]   the budget, the 0.1
               (0xb45b964, 0xbd403c21),   # ldr s1,[x1,#0x3c]      the 2 ms
               (0xb45b968, 0xb940d409),   # ldr w9,[x0,#0xd4]
               (0xb45b96c, 0x1f038c00),   # fmsub s0,s0,s3,s3      budget x (1 - 0.1)
               (0xb45b970, 0x1e213862),   # fsub s2,s3,s1          budget - 2 ms
               (0xb45b974, 0x1e202028),   # fcmp s1,#0.0
               (0xb45b978, 0x1e226802),   # fmaxnm s2,s0,s2
               (drs_site, 0x1e20cc40))    # fcsel s0,s2,s0,gt      the site: the target
drs_stub = (0x1e20cc40,   # fcsel s0,s2,s0,gt      the game's target (original)
            None,         # adrp x16,state
            0xb9400210 | (drs_state // 4) << 10,   # ldr w16,[x16,#0x304]   DM_SF_DRS_MARGIN in sixteenths (0 = the game's)
            0x34000070,   # cbz w16,back (+12)
            0x1e03f200,   # ucvtf s0,w16,#4        n / 16
            0x1f038c00)   # fmsub s0,s0,s3,s3      budget x (1 - n / 16)


def drs_margin(ctx):
    for at, w in drs_context: ctx.site(at, struct.pack('<I', w).hex())
    getattr(ctx, 'env', lambda *a: None)('DM_SF_DRS_MARGIN', drs_state, 3, 1, 8)   # the loader's ENV row (patch_nso.py ctx.env): 0 or 1..8 sixteenths, 3 (Balanced) by default
    getattr(ctx, 'area', lambda a: None)(drs_site)   # this main's patch area is split (192 MB of text): the one that reaches the site
    start = ctx.here()
    for w in drs_stub: ctx.emit(ADRP(16, ctx.here(), ctx.state) if w is None else w)
    ctx.emit(B(ctx.here(), drs_back))
    ctx.put(drs_site, [B(drs_site, start)], "dynamic resolution's GPU target at budget x (1 - DM_SF_DRS_MARGIN / 16) (state +0x304; 0 = as shipped)")



def sf_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page (patch_nso.py SW_WANT makes one for this build's main): nothing written, a red line
        print('[RED] the socket monitor\'s poll (DM_SF_SOCKMON_MS) and the dynamic-resolution target (DM_SF_DRS_MARGIN): no switch page in this module; left out'); return
    env = getattr(ctx, 'env', lambda *a: None)   # docs_patches.py's dry run has none
    env('DM_SF_SOCKMON_MS', sw_sockmon, 100, 16, 1000)   # 100 by default (the test policy: efficiency on); 0 or 16 = as shipped
    sockmon(ctx)
    drs_margin(ctx)   # DM_SF_DRS_MARGIN at state +0x304


sf_stubs.switches = True   # its game switches need a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {sf_main: sf_stubs}

# The game's dynamic resolution, logged (DM_SF_DRS_LOG=1; Ghidra study 2026-11-28, E10): an observation gate at the DRS update's entry (main+0xb45ae40; the gate is its mov x19,x0
# at main+0xb45ae74, x0 the render state) hands the host the render state; every 300th call the host logs the scale pair at +0x451ea0 / +0x451ea4 (number 29 = OBS_DRS_SCALE in
# dm/host/dm.h, hle_gamelog.c; the offset / 16 in the number's upper bits). Without it no Star Fox GPU A/B can be read: its DRS turns GPU savings into resolution
OBS = {sf_main: [(0xb45ae74, 29 | (0x451ea0 // 16) << 8, 'aa0003f3', "dynamic resolution update's entry: the render state (x0), whose scale pair at +0x451ea0 the host logs with DM_SF_DRS_LOG=1; mov x19,x0 runs after the callback")]}

BINDING = [
    {'what': "the socket monitor's 16.67 ms poll as 100 ms (DM_SF_SOCKMON_MS)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "the mov / movk of the sleep in the game's own monitor thread, at a fixed site of one build; nothing to watch without online play",
     'kept': 'one build (v131072); convert to a function-matched site when an update appears',
     'checked': "v131072 main: the monitor main+0xb835280, its sleep's mov / movk and the calls around them by disassembly of main.elf (radare2, 2026-11-28); the real main rewritten"},
    {'what': "the dynamic resolution's scale pair logged every 300 updates (DM_SF_DRS_LOG)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "an observation gate at the game's DRS update and the field offset of its render state in one build",
     'kept': 'a diagnostic on one build (v131072)',
     'checked': "v131072 main: the update main+0xb45ae40, its mov x19,x0 at +0x34 and the render state's +0x451000 fields by disassembly of main.elf (radare2, 2026-11-28); the real main rewritten"},
    {'what': "Balanced's and Battery Saver's dynamic-resolution target: the GPU time the game's own controller aims at, lowered (DM_SF_DRS_MARGIN)", 'now': 'build',
     'goal': 'game', 'purpose': 'power',
     'why': "the game's own dynamic-resolution controller (mode 1, handheld) at a fixed site in the v131072 main; the switch through the switch page is host behaviour",
     'blocked': 'the controller has no reviewed function fingerprint yet',
     'checked': "the eight words from the controller's entry to the site, its free x16 / x17 and its callers' fields with radare2 / capstone and Ghidra (main.elf, 2026-11-28); not run"},
]
