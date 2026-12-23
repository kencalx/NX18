"""Unicorn Overlord (010069401ADB8000) build-specific patches.

v1.0.5 (main build c841ffe2717ff03a13990480c51da73f):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0x1c8a50, main+0x5037cc, and main+0x511810:
  replaces the three hardcoded 16:9 float loads (`mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16`)
  with the host's screen aspect ratio at state +0x64 (falling back to 16:9 when 0), acknowledged
  at state +0x68 with `stlr`. Preserves w9 (live at 0x1c8a50) by using x16/w17."""
from nso_asm import ADDI, ADRP, B, NOP

build_105 = 'c841ffe2717ff03a13990480c51da73f'

sites_aspect = (0x1c8a50, 0x5037cc, 0x511810)
orig_aspect = '28c7915268fca772'


def _stubs_105(ctx):
    for site in sites_aspect:
        ctx.site(site, orig_aspect)
        ctx.area(site)
        entry = ctx.here()
        for w in (
            0xa9bf47f0,                   # stp  x16, x17, [sp, #-0x10]!
            ADRP(16, entry + 4, ctx.state),   # adrp x16, state
            0xb9406611,                   # ldr  w17, [x16, #0x64]     requested aspect R (0 = game's own 16:9)
            0x5291c728,                   # mov  w8, #0x8e39
            0x72a7fc68,                   # movk w8, #0x3fe3, lsl #16  16.0f / 9.0f
            0x34000051,                   # cbz  w17, +8               keep 16:9 if R == 0
            0x2a1103e8,                   # mov  w8, w17               w8 = R
            ADDI(16, 16, 0x68),           # add  x16, x16, #0x68
            0x889ffe11,                   # stlr w17, [x16]            acknowledge R (or 0)
            0xa8c147f0,                   # ldp  x16, x17, [sp], #0x10
            B(entry + 10 * 4, site + 8),
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, entry), NOP],
                'camera aspect: host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


_stubs_105.switches = True

STUBS = {build_105: _stubs_105}

BINDING = [
    {'what': 'native camera aspect ratio float loads (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': "three hardcoded 16:9 float loads are fixed sites of the 1.0.5 main build",
     'kept': 'one build (1.0.5); convert to a function-matched stub if another update appears'},
]
