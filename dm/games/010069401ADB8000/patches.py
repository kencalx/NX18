"""Unicorn Overlord (010069401ADB8000) build-specific patches.

v1.0.5 (main build c841ffe2717ff03a13990480c51da73f):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0x1c8a50, main+0x5037cc, and main+0x511810:
  replaces the three hardcoded 16:9 float loads (`mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16`)
  with the host's screen aspect ratio at state +0x64 (falling back to 16:9 when 0), acknowledged
  at state +0x68 with `stlr`. Preserves w9 (live at 0x1c8a50) by using x16/w17."""
from nso_asm import ADDI, ADRP, B, NOP

BUILD_105 = 'c841ffe2717ff03a13990480c51da73f'

SITES_ASPECT = (0x1c8a50, 0x5037cc, 0x511810)
ORIG_ASPECT = '28c7915268fca772'


def _stubs_105(ctx):
    for site in SITES_ASPECT:
        ctx.site(site, ORIG_ASPECT)
        ctx.area(site)
        entry = ctx.here()
        for w in (
            ADRP(16, entry, ctx.state),   # adrp x16, state
            0xb9406611,                   # ldr  w17, [x16, #0x64]     requested aspect R (0 = game's own 16:9)
            0x5291c728,                   # mov  w8, #0x8e39
            0x72a7fc68,                   # movk w8, #0x3fe3, lsl #16  16.0f / 9.0f
            0x34000051,                   # cbz  w17, +8               keep 16:9 if R == 0
            0x2a1103e8,                   # mov  w8, w17               w8 = R
            ADDI(16, 16, 0x68),           # add  x16, x16, #0x68
            0x889ffe11,                   # stlr w17, [x16]            acknowledge R (or 0)
            B(entry + 8 * 4, site + 8),
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, entry), NOP],
                'camera aspect: host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    ctx.capabilities.add('CAMERA_ASPECT')


_stubs_105.switches = True

STUBS = {BUILD_105: _stubs_105}
