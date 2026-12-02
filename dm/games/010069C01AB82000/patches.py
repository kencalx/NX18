# SHIN MEGAMI TENSEI V: Vengeance (010069C01AB82000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS as described there.
# Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B

smt_main = '0a4f14a5c12f470a4d3168a8f2ae6005'   # v196608 (1.0.3)

# The render thread's task poll (DM_UE_RT_POLL; NX18-X2.0 s1-ghidra-2026-11-29.md E9). Unreal 4.27 registers TaskGraph.RenderThreadPollPeriodMs with default 1 (its registration's
# mov w2,#1 at main+0x2ad80f4, after the name's adrp / add x1 at main+0x2ad80e0 / +0x2ad80e4 and the help text's adrp / add x3, before blr x8 at main+0x2ad80fc; the on-change callback
# main+0x2ac43f0 copies it to the static main+0x5a7c2d8 and the polling flag main+0x7225a50; no ini sets it): the render thread waits for its tasks in 1 ms timed passes (FEvent::Wait,
# blr at main+0x1432228 in the readers main+0x1432050 / +0x1432218), 500-1,000 timed wakes a second. -1 is the engine's own mode in which a queued task wakes the render thread.
# With the switch at 0 the stub registers -1 (mov w2,#-1, 12800002) instead; 1, the default, keeps the game's 1 word for word, so the game runs as shipped until a Mac check of the
# title screen, Shinagawa, a battle and a movie (the stall-allow path of the pop was not traced). The stub takes the mov's place and writes only x16, x17 and w2 (the registration's
# default, which the original sets there); cbnz leaves the flags alone; x16 / x17 are free there (nothing between the site and the blr reads them, and the blr may clobber them).
# The registration runs once in a static constructor, after the loader has written the switch page (dm_fps_state_apply, before any guest code). No branch lands on the site
sw_rt_poll = 0x300   # switch page word: DM_UE_RT_POLL (1 = as shipped, 0 = tasks wake the render thread)
rt_site, rt_back = 0x2ad80f4, 0x2ad80f8
rt_context = ((0x2ad80e4, 0x91215021),   # add x1,x1,#0x854        the name TaskGraph.RenderThreadPollPeriodMs (UTF-16 at main+0x53ba854)
              (0x2ad80e8, 0xd00150a3),   # adrp x3                 the help text
              (0x2ad80ec, 0x911f7863),   # add x3,x3,#0x7de
              (0x2ad80f0, 0xf9400508),   # ldr x8,[x8,#8]          IConsoleManager's RegisterConsoleVariable (int)
              (rt_site, 0x52800022),     # mov w2,#1               the site: the default
              (0x2ad80f8, 0x2a1f03e4),   # mov w4,wzr              its flags
              (0x2ad80fc, 0xd63f0100))   # blr x8


def rt_poll(ctx):
    for at, w in rt_context: ctx.site(at, struct.pack('<I', w).hex())
    getattr(ctx, 'env', lambda *a: None)('DM_UE_RT_POLL', sw_rt_poll, 1, 1, 1)   # the loader's ENV row (patch_nso.py ctx.env): 0 or 1, 1 (as shipped) until a Mac check
    getattr(ctx, 'area', lambda a: None)(rt_site)   # the patch area that reaches the site
    start = ctx.here()
    ctx.emit(ADRP(16, start, ctx.state))                 # adrp x16,state
    ctx.emit(0xb9400211 | (sw_rt_poll // 4) << 10)       # ldr w17,[x16,#0x300]   DM_UE_RT_POLL
    ctx.emit(0x52800022)                                 # mov w2,#1              the game's default (original)
    ctx.emit(0x35000051)                                 # cbnz w17,back (+8)     1: as shipped
    ctx.emit(0x12800002)                                 # mov w2,#-1             0: tasks wake the render thread
    assert ctx.here() == start + 20
    ctx.emit(B(ctx.here(), rt_back))
    ctx.put(rt_site, [B(rt_site, start)], f'TaskGraph.RenderThreadPollPeriodMs registered as -1 with DM_UE_RT_POLL=0 (state +{sw_rt_poll:#x}; 1 = the game\'s 1 ms)')


def smt_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page (patch_nso.py SW_WANT makes one for this build's main): nothing written, a red line
        print('[RED] the render thread\'s task poll (DM_UE_RT_POLL): no switch page in this module; left out'); return
    rt_poll(ctx)


smt_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {smt_main: smt_stubs}

BINDING = [
    {'what': "the render thread's task poll registered as -1, tasks waking the render thread (DM_UE_RT_POLL=0; 1, as shipped, by default)", 'now': 'build', 'goal': 'engine', 'purpose': 'power',
     'why': "the default immediate of one Unreal 4.27 registration at a fixed site of one build; an engine-wide rule (found by the name) once the Mac check passes",
     'blocked': 'a Mac check of the title screen, Shinagawa, a battle and a movie with DM_UE_RT_POLL=0 (the pop\'s stall-allow path was not traced)',
     'checked': "v196608 main: the registration's seven words main+0x2ad80e4..+0x2ad80fc, the name at main+0x53ba854 and no branch onto the site by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
]
