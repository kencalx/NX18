# Mario Kart 8 Deluxe (0100152000022000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS and OBS as described
# there ("Registered patches", "Stubs"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B, BL

# Ultrawide without the mod's code cave (DM_MK8D_UW_NATIVE; NX18-X2.0 s1-ghidra-2026-11-29.md C2), 4.0.1 main only. The owner's ultrawide mod for this build ('21:9 Ultrawide
# Adjusted HUD', a .pchtxt: the NSP script packs it as the launcher's Ultrawide, dm/tools/game_mods.py, and its aspect values are set to the iPhone's screen, adapt_aspect) hooks
# the camera's aspect division at main+0x3cd314 (fdiv s0,s1,s0, stored at [x9+0xb0] by the next instruction) with a branch to its cave at main+0xafee4c, where it writes ret and
# then its code: s0 x the wider shape's scale, and back to main+0x3cd318. But main+0xafee4c is a live gsys function (0x268 bytes, sub sp,sp,#0x140 ... ret at main+0xaff0b0; its
# one caller, bl at main+0x6b59fc in main+0x6b55a8, draws a 0x410-byte entry of kind 2 through main+0x64ae4c), so under the mod it returns at once and its effect is missing (which
# effect it is, and whether races reach it, is not known). The mod's other part, the HUD, replaces the bl memcpy at main+0x8baaf8 (which copies a 3x4 identity matrix, 48 bytes from
# [GOT main+0x12fa188], to [[x19+0x60]+0x50]) with a store of the HUD's x scale (16:9 / the shape) and 0.
# These stubs do the same in the patch area: the camera's scale after the fdiv (s16 / w16 / x16 / x17 only: the function main+0x3cd194 never uses them, and the bl at main+0x3cd334
# clobbers them anyway), and after the memcpy, which still runs, the HUD's x scale at the matrix's first word (the rest is the identity, as under the mod: [x0+4] is 0 there too),
# both only while the launcher's Ultrawide is on (DM_MOD_ULTRAWIDE, a game switch at state +0x300 the loader writes from the same environment the front end sets). The scales are
# the mod's as the NSP script adapts them (game_mods.py DEVICE_ASPECT, the iPhone 18 Pro Max's 2868 / 1320: x 1.2222 for the camera, x 0.8182 for the HUD; checked equal by
# dm/tools/tests/test_mk8d_switches.py), so the picture is the mod's. The live function keeps running: its entry branches to a stub that returns at once only with Ultrawide
# on and DM_MK8D_UW_NATIVE=0 (state +0x304), which is the mod's behaviour, for an A/B of the missing effect; with 1 (the default) it runs as without Ultrawide. The entry is a
# function's: x16 / x17 and the flags are free there, the sub is replayed and nothing branches to main+0xafee50.
# The mod itself must not go in over these sites: MOD_NATIVE names them, and game_mods.py leaves its records there out at pack time (they are carried here), so the mod's packing
# still offers Ultrawide in the launcher, with no bytes of its own (dm/tools/game_mods.py "native"). Each site's word and the words around it are asserted
uw_build = '158c0c7399aabd7bf83795c2ef3484c7'   # 4.0.1 (v1507328) main
sw_uw, sw_native = 0x300, 0x304   # switch page words: DM_MOD_ULTRAWIDE (the launcher's Ultrawide), DM_MK8D_UW_NATIVE
aspect_site, hud_site, fn_entry = 0x3cd314, 0x8baaf8, 0xafee4c
memcpy_plt = 0xb52ae0   # memcpy's PLT stub, the bl at main+0x8baaf8 names it
camera_scale, hud_scale = 0x3f9c6fb6, 0x3f517722   # 2868 / 1320 / (16 / 9) and its inverse as floats: game_mods.adapt_aspect's values for the mod's 1.34375 and 0.74419
uw_context = ((0x3cd30c, 0x1e213861),   # fsub s1,s3,s1
              (0x3cd310, 0x1e223800),   # fsub s0,s0,s2
              (0x3cd318, 0xbd00b120),   # str s0,[x9,#0xb0]     the aspect stored
              (0x8baae4, 0xf9403268),   # ldr x8,[x19,#0x60]
              (0x8baae8, 0x90005201),   # adrp x1,main+0x12fa000
              (0x8baaec, 0xf940c421),   # ldr x1,[x1,#0x188]    the identity matrix
              (0x8baaf0, 0x91014100),   # add x0,x8,#0x50       the destination: [x19+0x60]+0x50
              (0x8baaf4, 0x321c07e2),   # mov w2,#0x30          48 bytes
              (0xafee48, 0xd65f03c0),   # ret                   the function before
              (0xafee50, 0xa90e6ffc),   # stp x28,x27,[sp,#0xe0]
              (0x6b59fc, BL(0x6b59fc, fn_entry)))   # its one caller
# Ranges of main a switchable mod of a role writes that these stubs carry instead (game_mods.py leaves such records out, and offers the role): the mod's hook and HUD records and
# its cave over the live function. {build ID: {role: (((start, end), ...), why)}}
MOD_NATIVE = {uw_build: {'ultrawide': (((aspect_site, aspect_site + 4), (0x8baae8, 0x8baaf0), (hud_site, hud_site + 4), (fn_entry, fn_entry + 0x1c)),
                                       "the profile's own Ultrawide stubs (DM_MK8D_UW_NATIVE): the mod's code cave would overwrite the live gsys function at main+0xafee4c")}}
# The stubs take nothing from the mod (the camera and HUD scales above are the iPhone's own), so the launcher offers Ultrawide with no mod in the mods folder too (game_mods.py
# native_offered; owner, 2026-12-01)
MOD_NATIVE_OFFERED = {uw_build: {'ultrawide': "NX 18's own Ultrawide stubs (DM_MK8D_UW_NATIVE): the camera and the HUD, no mod needed"}}


def mov_w16(v): return (0x52800010 | (v & 0xffff) << 5, 0x72a00010 | (v >> 16) << 5)   # mov w16,#lo; movk w16,#hi,lsl #16


def ultrawide(ctx):
    ctx.site(aspect_site, struct.pack('<I', 0x1e201820).hex())   # fdiv s0,s1,s0
    ctx.site(hud_site, struct.pack('<I', BL(hud_site, memcpy_plt)).hex())   # bl memcpy
    ctx.site(fn_entry, struct.pack('<I', 0xd10503ff).hex())   # sub sp,sp,#0x140
    if hasattr(ctx, 'orig_words'):
        for at, w in uw_context:
            got = ctx.orig_words(at, 1)[0]
            assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} beside the Ultrawide sites'
    # the camera: s0 = the aspect x the wider shape's scale
    start = ctx.here()
    for w in (0x1e201820,                                # fdiv s0,s1,s0          as shipped
              None,                                      # adrp x16,state
              0xb9400211 | (sw_uw // 4) << 10,           # ldr w17,[x16,#0x300]   DM_MOD_ULTRAWIDE
              0x340000b1,                                # cbz w17,+20            off: the game's 16:9
              *mov_w16(camera_scale),                    # w16 = 1.2222f
              0x1e270210,                                # fmov s16,w16
              0x1e300800):                               # fmul s0,s0,s16
        ctx.emit(ADRP(16, ctx.here(), ctx.state) if w is None else w)
    ctx.emit(B(ctx.here(), aspect_site + 4))
    ctx.put(aspect_site, [B(aspect_site, start)], f'Ultrawide camera: the aspect x {struct.unpack("<f", struct.pack("<I", camera_scale))[0]:.4f} while DM_MOD_ULTRAWIDE is on (state +{sw_uw:#x}), in place of the mod\'s cave')
    # the HUD: the matrix copied as shipped, then its x scale
    start = ctx.here()
    ctx.emit(BL(ctx.here(), memcpy_plt))                 # bl memcpy              as shipped
    for w in (None,                                      # adrp x16,state
              0xb9400211 | (sw_uw // 4) << 10,           # ldr w17,[x16,#0x300]   DM_MOD_ULTRAWIDE
              0x340000b1,                                # cbz w17,+20
              0xf9403271,                                # ldr x17,[x19,#0x60]    x19 is kept across the call
              *mov_w16(hud_scale),                       # w16 = 0.8182f
              0xb9005230):                               # str w16,[x17,#0x50]    the matrix's x scale
        ctx.emit(ADRP(16, ctx.here(), ctx.state) if w is None else w)
    ctx.emit(B(ctx.here(), hud_site + 4))
    ctx.put(hud_site, [B(hud_site, start)], f'Ultrawide HUD: its x scale {struct.unpack("<f", struct.pack("<I", hud_scale))[0]:.4f} after the matrix copy while DM_MOD_ULTRAWIDE is on (state +{sw_uw:#x}), in place of the mod\'s store')
    # the live function: as the mod left it (returns at once) only with Ultrawide on and DM_MK8D_UW_NATIVE=0
    start = ctx.here()
    for w in (None,                                      # adrp x16,state
              0xb9400211 | (sw_uw // 4) << 10,           # ldr w17,[x16,#0x300]   DM_MOD_ULTRAWIDE
              0xb9400210 | (sw_native // 4) << 10,       # ldr w16,[x16,#0x304]   DM_MK8D_UW_NATIVE
              0x0a300231,                                # bic w17,w17,w16        Ultrawide and not native
              0x34000051,                                # cbz w17,+8
              0xd65f03c0,                                # ret                    as under the mod
              0xd10503ff):                               # sub sp,sp,#0x140       the entry, as shipped
        ctx.emit(ADRP(16, ctx.here(), ctx.state) if w is None else w)
    ctx.emit(B(ctx.here(), fn_entry + 4))
    ctx.put(fn_entry, [B(fn_entry, start)], f'gsys draw main+{fn_entry:#x}: returns at once only with Ultrawide on and DM_MK8D_UW_NATIVE=0 (state +{sw_uw:#x} / +{sw_native:#x}), as under the mod\'s cave; else it runs')


def mk8d_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page: nothing written, a red line
        print('[RED] the Ultrawide stubs (DM_MK8D_UW_NATIVE): no switch page in this module; left out'); return
    env = getattr(ctx, 'env', lambda *a: None)
    env('DM_MOD_ULTRAWIDE', sw_uw, 0, 1, 1)       # the launcher's Ultrawide (front end: only on a screen wider than 16:9); off by default
    env('DM_MK8D_UW_NATIVE', sw_native, 1, 1, 1)  # 1 (the default): the live function runs under Ultrawide; 0: it returns at once, as under the mod
    ultrawide(ctx)


mk8d_stubs.switches = True   # its game switches need a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {uw_build: mk8d_stubs}

# The gsys dynamic resolution controller's view 0, logged (DM_MK8D_DRS_LOG=1; NX18-X2.0 s1-ghidra-2026-11-29.md P2, E12). The controller main+0x71583c (0x98c bytes by main's eh_frame)
# takes its state in x0: the view count at +0x8, the views at [+0x10], 0x580 bytes each (madd at main+0x7158c0 with w14 = 0x580), each view's scale at +0x28, clamped to [+0x2c, 1.0].
# An observation gate on its mov x20,x0 (main+0x715864, aa0003f4; no branch lands there) hands the host the state; every 60th call the host logs view 0's scale and floor
# (number 30 = OBS_DRS_VIEW in dm/host/dm.h, hle_gamelog.c; the views pointer's offset / 8 and the scale's offset / 4 in the number's upper bits). It tells whether the controller
# runs in a 1P race and how far it lowers the resolution, before any heat_gpu_stretch / drs_gpu_scale row (P2)
OBS = {uw_build: [(0x715864, 30 | (0x10 // 8 | (0x28 // 4) << 8) << 8, 'aa0003f4', "gsys dynamic resolution controller (main+0x71583c): its state (x0), whose view 0 scale at [+0x10]+0x28 the host logs with DM_MK8D_DRS_LOG=1; mov x20,x0 runs after the callback")]}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md)
BINDING = [
    {'what': "Ultrawide's wider camera and HUD scale without the mod's code cave, which overwrote a live gsys function (DM_MK8D_UW_NATIVE, under DM_MOD_ULTRAWIDE)", 'now': 'build',
     'goal': 'game', 'purpose': 'rendering',
     'why': "the camera's aspect division, the HUD matrix copy and the entry of the function the mod's cave overwrote, at fixed sites of one build (the mod's own sites)",
     'kept': 'one build (4.0.1), as the mod is; convert to function-matched sites if an update gets a mod',
     'checked': "4.0.1 main: main+0x3cd194 (the aspect), main+0x8baae4..+0x8baafc (the HUD copy, its identity matrix at main+0xf572a0), main+0xafee4c..+0xaff0b0 and its caller main+0x6b59fc, the registers each stub writes, and the owner's adapted mod bytes (main.variants) by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
    {'what': "the gsys dynamic resolution controller's view 0 scale logged every 60 updates (DM_MK8D_DRS_LOG)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "an observation gate in the game's DRS controller and the field offsets of its views in one build",
     'kept': 'a diagnostic on one build (v1507328)',
     'checked': "v1507328 main: the controller main+0x71583c (eh_frame 0x98c B), its mov x20,x0 at +0x28, the views at [x0+0x10] by 0x580 and the scale at +0x28 by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
]
