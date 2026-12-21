"""Super Mario Odyssey (0100000000010000) build-specific patches.

v1.3.0 / v1.4.0 / v1.4.1 (main build b424be150a8e7d78701cbe7a439d9ebf):
- Native camera aspect ratio (CAMERA_ASPECT):
  - main+0x74d2d0 (al::getSceneFrameBufferMainAspect): returns the host's screen aspect ratio R
    at state +0x64 when non-zero (acknowledged at state +0x68 with `stlr`), else runs the game's
    own 16:9 framebuffer ratio.
  - main+0x6330d4 / +0x6330fc (layout width `ucvtf s0, w0`) and main+0x6330e8 / +0x63310c (layout
    height `ucvtf s0, w0`): scales the 1280x720 HUD orthographic projection to match R
    (width = 720 * R on screens wider than 16:9; height = 1280 / R on screens taller than 16:9)
    so the HUD stays at 1:1 proportions across any device aspect ratio."""
from nso_asm import ADDI, ADRP, B

BUILD_141 = 'b424be150a8e7d78701cbe7a439d9ebf'

SITE_ASPECT = 0x74d2d0
ORIG_ASPECT = '086840f9'   # ldr x8, [x0, #0xd0]

SITES_LAYOUT_W = (0x6330d4, 0x6330fc)   # ucvtf s0, w0 (after bl al::getLayoutDisplayWidth)
SITES_LAYOUT_H = (0x6330e8, 0x63310c)   # ucvtf s0, w0 (after bl al::getLayoutDisplayHeight)
ORIG_UCVTF = '0000231e'                 # ucvtf s0, w0


def _b_cond(from_off, to_off, cond):
    d = to_off - from_off
    assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
    return 0x54000000 | (((d >> 2) & 0x7ffff) << 5) | (cond & 0xf)


def _stubs_141(ctx):
    # 1. al::getSceneFrameBufferMainAspect -> return R (if state +0x64 != 0) and acknowledge at +0x68.
    ctx.site(SITE_ASPECT, ORIG_ASPECT)
    ctx.area(SITE_ASPECT)
    entry = ctx.here()
    for w in (
        ADRP(16, entry, ctx.state),       # adrp x16, state
        0xb9406611,                       # ldr  w17, [x16, #0x64]
        ADDI(16, 16, 0x68),               # add  x16, x16, #0x68
        0x889ffe11,                       # stlr w17, [x16]
        0x34000071,                       # cbz  w17, +12 (fallback)
        0x1e270220,                       # fmov s0, w17
        0xd65f03c0,                       # ret
        0xf9406808,                       # original: ldr x8, [x0, #0xd0]
        B(entry + 8 * 4, SITE_ASPECT + 4),
    ):
        ctx.emit(w)
    ctx.put(SITE_ASPECT, [B(SITE_ASPECT, entry)],
            'camera aspect (al::getSceneFrameBufferMainAspect): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68')

    # 2. Layout width (wider screens: 720.0f * R) and height (taller screens: 1280.0f / R).
    def emit_layout(site, wider):
        ctx.site(site, ORIG_UCVTF)
        ctx.area(site)
        e = ctx.here()
        done = e + 17 * 4
        # 720.0f = 0x44340000, 1280.0f = 0x44a00000
        base_hi = 0x4434 if wider else 0x44a0
        # wider: fmul s0, s2, s1 (720 * R); taller: fdiv s0, s2, s1 (1280 / R)
        op_word = 0x1e210840 if wider else 0x1e211840
        cond = 0xd if wider else 0xa   # wider: skip if R <= 16/9 (le=0xd); taller: skip if R >= 16/9 (ge=0xa)
        for w in (
            0x1e230000,                             # 0:  ucvtf s0, w0
            0xd10083ff,                             # 1:  sub  sp, sp, #0x20
            0xa90047f0,                             # 2:  stp  x16, x17, [sp]
            0x6d010be1,                             # 3:  stp  d1, d2, [sp, #0x10]
            ADRP(16, e + 4 * 4, ctx.state),         # 4:  adrp x16, state
            0xb9406611,                             # 5:  ldr  w17, [x16, #0x64]
            0x1e270221,                             # 6:  fmov s1, w17
            0x1e202028,                             # 7:  fcmp s1, #0.0
            _b_cond(e + 8 * 4, done, 0xd),          # 8:  b.le done
            0x5291c731,                             # 9:  movz w17, #0x8e39
            0x72a7fc71,                             # 10: movk w17, #0x3fe3, lsl #16
            0x1e270222,                             # 11: fmov s2, w17
            0x1e222020,                             # 12: fcmp s1, s2
            _b_cond(e + 13 * 4, done, cond),        # 13: b.le/b.ge done
            0x52a00011 | (base_hi << 5),            # 14: movz w17, #base_hi, lsl #16
            0x1e270222,                             # 15: fmov s2, w17
            op_word,                                # 16: fmul/fdiv s0, s2, s1
            0x6d410be1,                             # 17: ldp  d1, d2, [sp, #0x10]
            0xa94047f0,                             # 18: ldp  x16, x17, [sp]
            0x910083ff,                             # 19: add  sp, sp, #0x20
            B(e + 20 * 4, site + 4),                # 20: b    site + 4
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, e)],
                f'layout {"width" if wider else "height"}: scaled to host screen ratio (state +0x64) for 1:1 HUD')

    for s in SITES_LAYOUT_W:
        emit_layout(s, wider=True)
    for s in SITES_LAYOUT_H:
        emit_layout(s, wider=False)
    ctx.capabilities.add('CAMERA_ASPECT')


_stubs_141.switches = True

STUBS = {BUILD_141: _stubs_141}
