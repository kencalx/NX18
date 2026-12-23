"""Persona 5 Royal (01005CA01580E000) build-specific patches.

v1.0.2 (main build d4b150b29a931cd381e2a30318fc299f):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0xce3cc8: replaces the hardcoded 16:9 float load
  (`mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16`) before SetAspect(x20, s0) with the host's screen aspect
  ratio at state +0x64 (falling back to 16:9 when 0), acknowledged at state +0x68 with `stlr`.
  Supports both wider (Hor+, e.g. iPhone 19.5:9) and taller (Vert+, e.g. iPhone Duo 1.43:1, iPad 4:3) screens."""
from nso_asm import ADDI, ADRP, B, NOP

build_102 = 'd4b150b29a931cd381e2a30318fc299f'

# 0xce3cc8: mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16 (16.0f / 9.0f = 0x3fe38e39), right after bl #0xf95d40
site_aspect = 0xce3cc8
orig_aspect = '28c7915268fca772'


def _stubs_102(ctx):
    ctx.site(site_aspect, orig_aspect)
    ctx.area(site_aspect)
    entry = ctx.here()
    for w in (
        ADRP(16, entry, ctx.state),   # adrp x16, state
        0xb9406609,                   # ldr  w9, [x16, #0x64]      requested aspect R (0 = game's own 16:9)
        0x5291c728,                   # mov  w8, #0x8e39
        0x72a7fc68,                   # movk w8, #0x3fe3, lsl #16  16.0f / 9.0f
        0x34000049,                   # cbz  w9, +8                keep 16:9 if R == 0
        0x2a0903e8,                   # mov  w8, w9                w8 = R
        ADDI(16, 16, 0x68),           # add  x16, x16, #0x68
        0x889ffe09,                   # stlr w9, [x16]             acknowledge R (or 0)
        B(entry + 8 * 4, site_aspect + 8),
    ):
        ctx.emit(w)
    ctx.put(site_aspect, [B(site_aspect, entry), NOP],
            'camera aspect: host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


_stubs_102.switches = True

STUBS = {build_102: _stubs_102}

BINDING = [
    {'what': 'native camera aspect ratio before SetAspect (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': "hardcoded 16:9 float load before SetAspect is a fixed site of the 1.0.2 main build",
     'kept': 'one build (1.0.2); convert to a function-matched stub if another update appears'},
]
