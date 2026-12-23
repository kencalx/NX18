"""Bayonetta 3 (01004A4010FEA000) build-specific patches.

v1.2.0 (main build b47cc79b88b7091ea514b2b725c50ae0):
- Native camera aspect ratio (CAMERA_ASPECT) across Platinum Engine's camera/frustum sites:
  - main+0x706b70 (getAspectRatio), main+0xc2abe8 and main+0xc30668 (perspective frustum width = height * aspect):
    replace hardcoded 16:9 (`mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16`) with host screen ratio R at state +0x64.
  - main+0xca8dd0 and main+0xca9218 (cCameraApp `fdiv s0, s8, s0` before `(16/9) / actualAspect -> [x20, #0x38]`):
    replace actualAspect s0 with R at state +0x64 so aspectScale becomes (16/9) / R.
  All sites fall back to 16:9 when state +0x64 is 0 and acknowledge R at state +0x68 with `stlr`."""
from nso_asm import ADDI, ADRP, B, NOP

build_120 = 'b47cc79b88b7091ea514b2b725c50ae0'

sites_w8_169 = (0x706b70, 0xc2abe8, 0xc30668)
orig_w8_169 = '28c7915268fca772'   # mov w8, #0x8e39; movk w8, #0x3fe3, lsl #16

sites_cam_fdiv = (0xca8dd0, 0xca9218)
orig_cam_fdiv = '0019201e'         # fdiv s0, s8, s0


def _stubs_120(ctx):
    for site in sites_w8_169:
        ctx.site(site, orig_w8_169)
        ctx.area(site)
        entry = ctx.here()
        for w in (
            0xa9bf47f0,                         # stp  x16, x17, [sp, #-0x10]!
            ADRP(16, entry + 4, ctx.state),     # adrp x16, state
            0xb9406611,                         # ldr  w17, [x16, #0x64]
            0x5291c728,                         # mov  w8, #0x8e39
            0x72a7fc68,                         # movk w8, #0x3fe3, lsl #16
            0x34000051,                         # cbz  w17, +8
            0x2a1103e8,                         # mov  w8, w17
            ADDI(16, 16, 0x68),                 # add  x16, x16, #0x68
            0x889ffe11,                         # stlr w17, [x16]
            0xa8c147f0,                         # ldp  x16, x17, [sp], #0x10
            B(entry + 10 * 4, site + 8),
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, entry), NOP],
                'camera aspect (frustum/getter): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')

    for site in sites_cam_fdiv:
        ctx.site(site, orig_cam_fdiv)
        ctx.area(site)
        entry = ctx.here()
        for w in (
            0x1e201900,                         # original: fdiv s0, s8, s0
            0xa9bf47f0,                         # stp  x16, x17, [sp, #-0x10]!
            ADRP(16, entry + 2 * 4, ctx.state), # adrp x16, state
            0xb9406611,                         # ldr  w17, [x16, #0x64]
            0x34000051,                         # cbz  w17, +8
            0x1e270220,                         # fmov s0, w17
            ADDI(16, 16, 0x68),                 # add  x16, x16, #0x68
            0x889ffe11,                         # stlr w17, [x16]
            0xa8c147f0,                         # ldp  x16, x17, [sp], #0x10
            B(entry + 9 * 4, site + 4),
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, entry)],
                'camera aspect (cCameraApp): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')

    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


_stubs_120.switches = True

STUBS = {build_120: _stubs_120}

BINDING = [
    {'what': 'native camera aspect ratio across Platinum Engine frustum and cCameraApp sites (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': "frustum 16:9 loads and cCameraApp fdiv are fixed sites of the 1.2.0 main build",
     'kept': 'one build (1.2.0); convert to a function-matched stub if another update appears'},
]
