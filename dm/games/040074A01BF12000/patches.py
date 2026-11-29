# Donkey Kong Bananza (040074A01BF12000): patches of this game's own builds, keyed by NSO build ID.
import struct
from nso_asm import ADRP, B
# OBS: an observation gate in the game's frame-rate controller (main+0x204a18, v458752). At the gate (its test of its off switch, main+0x204a44) x20 is the controller, x8 its
# measure of the frame in system ticks (from the frame's start to the later of its submission and the GPU's end), w9 its off switch. The host's callback (dm/host/hle_fctl.c,
# number 27 = OBS_FPS_CTL in dm/host/dm.h) hands it the measure nvn_fctl.h decides: the phone lowers its clocks at 30 fps, so the game's own measure never saw 60 fit again
# (the game's note, Frame rate on the iPhone). The instruction is the gate's original one, run after the callback
OBS = {
  'e25c90c1c136638885659fd55bf8a03b': [
    (0x204a44, 27, '7100013f', "frame-rate controller: its measure of the frame (x8, system ticks) judged with the host's clocks; cmp w9, #0 (its off switch) runs after the callback"),
  ],
}

# The presets' picture trades (NX18-X2.0 s2-ghidra-2026-11-28.md section 1c), v458752's main only: game switches the stubs read from the state page while the game runs
# (ctx.env: the loader writes each one when the game starts and again about once a second, so a preset picked in game applies). The main has no frame step, so the page is
# its STUBS' switch page (switches = True below; patch_nso.py SW_WANT, loader.c install_switch_page): the host's pacing and the frame-rate controller's gate are as before. 0, the default,
# runs the game's own code word for word
v458752_main = 'e25c90c1c136638885659fd55bf8a03b'
sw_ndsr, sw_cube = 0x300, 0x304   # state page offsets (ctx.env)


def _env(ctx, name, off, default, lo, hi):
    getattr(ctx, 'env', lambda *a: None)(name, off, default, lo, hi)


def _ldr_w(rt, rn, off): return 0xb9400000 | (off // 4) << 10 | rn << 5 | rt   # ldr wT,[xN,#off]


# P4 (Battery Saver): the game's dynamic resolution is agl's NDSR upscaler rate, output side / input side (RomFS ProjectGraphicsParam NdsrUpscaleMinRate 1.375, MaxRate 2.0,
# MaintainGpuPercentage 90: 1676x943 to 1152x648 under the 2304x1296 output). Its controller (main+0x38db98, one caller main+0x38d564; x19 the controller, x20 the frame's
# timing) picks the next rate in s8 on each path and they meet at main+0x38de2c, before it compares s8 with the current rate (s9, [[x19+0xf0]+0x270]+0xc) and, on a change,
# clamps it to the state's maximum (+0x8), snaps it to the largest step at or under it in the state's table (+0x18) and sets the upscaler's sizes. With DM_BNZ_NDSR_RATE=1
# (state +0x300; 0, the default, is the game's own) the stub there raises s8 to 2.0 when it is under it, so the game holds its own lowest-resolution step from the next frame,
# whatever GPU time it reads. The path with the game's dynamic resolution off (main+0x38de6c: the fixed rate at x20+0x2c) branches past the raise (its b at main+0x38de70),
# so a fixed rate the game chooses stays its own. No rate past 2.0: the 9-step table the controller walks ([main+0x26ce408]+0x78, built at run time) was not read, and 2.0 is
# the RomFS maximum. Rates are positive floats, so their bits compare as integers. x16 / x17 are not used by the controller; the flags are set again by the fcmp after the site
def ndsr_rate(ctx):
    _env(ctx, 'DM_BNZ_NDSR_RATE', sw_ndsr, 0, 1, 1)
    site, off_path, after = 0x38de2c, 0x38de70, 0x38de30
    ctx.site(site, '697a40f9')       # ldr x9,[x19,#0xf0]
    ctx.site(after, '0021291e')      # fcmp s8,s9
    ctx.site(0x38de6c, '882e40bd')   # ldr s8,[x20,#0x2c]   the fixed rate (dynamic resolution off)
    ctx.site(off_path, 'efffff17')   # b 0x38de2c
    assert struct.pack('<I', B(off_path, site)).hex() == 'efffff17'
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    for w in (_ldr_w(16, 16, sw_ndsr),   # DM_BNZ_NDSR_RATE
              0x340000d0,                # cbz w16,back (+6)
              0x1e260110,                # fmov w16,s8          the rate the controller chose
              0x52a80011,                # mov w17,#0x40000000  2.0
              0x6b11021f,                # cmp w16,w17
              0x5400004a,                # b.ge back (+2)       2.0 or more stands
              0x1e270228):               # fmov s8,w17          held at 2.0
        ctx.emit(w)
    back = ctx.here(); ctx.emit(0xf9407a69)   # back: ldr x9,[x19,#0xf0], the site's own load
    ctx.emit(B(ctx.here(), after))
    ctx.put(site, [B(site, start)], f'NDSR upscaler rate raised to 2.0 (the lowest resolution) with DM_BNZ_NDSR_RATE=1 (state +{sw_ndsr:#x}; 0 = the game\'s own rate, as shipped)')
    ctx.put(off_path, [B(off_path, back)], "NDSR controller's fixed-rate path (dynamic resolution off) past the raise: the game's own fixed rate, as shipped")


# P6 (Battery Saver): the environment cube's shot interval. CubeMapShotInterval (scene parameter +0x220, value at +0x64; RomFS 8 in all six ProjectGraphicsParam files, code
# default 8) is read by its getter main+0x6ab028 (ldr x8,[x0,#0x220]; ldr w0,[x8,#0x64]; ret), whose one caller is the CubeMapDirector's setup main+0x6aaba4 (bl at
# main+0x6aac1c, stored at director +0x94 and, with CubeMapInitializeShotNum -1 as the RomFS has it, into its blend unit's +0x14: two base cubes and a blend cube, default 8
# at main+0x6ab688). With DM_BNZ_CUBE_INTERVAL=<n> (state +0x304; 0, the default, is the game's own value) the getter returns max(its value, n) for a value of 1 or more, so a
# new cube is shot half as often at 16 (the preset's value); 0 and negative values are the game's. Read when a director is set up, so a change applies at the next area load.
# The getter is a leaf called with bl: x8, x16 and the flags are free at its entry, and the stub returns with ret
def cube_interval(ctx):
    _env(ctx, 'DM_BNZ_CUBE_INTERVAL', sw_cube, 0, 1, 64)
    site = 0x6ab028
    ctx.site(site, '081041f9006540b9c0035fd6')   # ldr x8,[x0,#0x220]; ldr w0,[x8,#0x64]; ret
    start = ctx.here()
    for w in (0xf9411008,                # ldr x8,[x0,#0x220]   the getter's own loads
              0xb9406500):               # ldr w0,[x8,#0x64]    CubeMapShotInterval
        ctx.emit(w)
    ctx.emit(ADRP(16, ctx.here(), ctx.state))
    for w in (_ldr_w(16, 16, sw_cube),   # DM_BNZ_CUBE_INTERVAL
              0x340000b0,                # cbz w16,done (+5)
              0x7100041f,                # cmp w0,#1
              0x5400006b,                # b.lt done (+3)       0 or negative: the game's own
              0x6b10001f,                # cmp w0,w16
              0x1a80b200,                # csel w0,w16,w0,lt    max(its value, n)
              0xd65f03c0):               # done: ret
        ctx.emit(w)
    ctx.put(site, [B(site, start)], f'CubeMapShotInterval getter: max(its value, DM_BNZ_CUBE_INTERVAL) (state +{sw_cube:#x}; 0 = the game\'s value, as shipped)')


def v458752_stubs(ctx):
    ndsr_rate(ctx)
    cube_interval(ctx)


v458752_stubs.switches = True   # the switch page for the switches above (patch_nso.py SW_WANT; no frame step: the host keeps the game's own pacing)
STUBS = {v458752_main: v458752_stubs}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md)
BINDING = [
    {'what': "frame-rate controller's measure judged with the host's clocks", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'checked': "v458752's main: the controller main+0x204a18, its one caller main+0x203718 (the controller is the frame object's +0x218), its settings in its first 0x14 bytes and the interval at +0x40 (2026-11-15)",
     'why': "the game's own controller and its registers at one instruction; a fingerprint of the function would carry it to updates that keep it",
     'blocked': "its MATCH_OBS rule needs the fingerprint of v458752's main (nso_match.py --gates on it), and an update's main to check it on"},
    {'what': "Battery Saver's NDSR upscaler rate held at 2.0, the lowest resolution (DM_BNZ_NDSR_RATE)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'checked': "v458752's main: the controller main+0x38db98 (its one caller main+0x38d564), the paths that meet at main+0x38de2c and the fixed-rate path's b at main+0x38de70, "
                'with radare2 and Ghidra (2026-11-28); RomFS ProjectGraphicsParam NdsrUpscaleMinRate 1.375 / MaxRate 2.0 in all six files',
     'why': "the game's own NDSR controller at the point its paths meet; the switch through the state page is host behaviour",
     'blocked': 'the stubs have no function-matched form yet (NX 18 has no MATCH_STUBS), and no update of the game to check one on'},
    {'what': "Battery Saver's environment cube shot at least every 16 frames (DM_BNZ_CUBE_INTERVAL)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'checked': "v458752's main: the CubeMapShotInterval getter main+0x6ab028, its one caller main+0x6aac1c in the CubeMapDirector's setup main+0x6aaba4 and the blend unit's "
                'default 8 at main+0x6ab688, with radare2 and Ghidra (2026-11-28); RomFS CubeMapShotInterval 8 in all six ProjectGraphicsParam files',
     'why': "the game's own scene-parameter getter; the switch through the state page is host behaviour",
     'blocked': 'the stubs have no function-matched form yet (NX 18 has no MATCH_STUBS), and no update of the game to check one on'},
]
