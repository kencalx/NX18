"""13 Sentinels: Aegis Rim (01003FC01670C000) build-specific patches.

v1.10 (main build 4b632573ca5c160eabb70519fb622718):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0x30cc28 (`stp s0, s1, [x0, #0x30]`), where s0 is the
  viewport width (1920.0 docked / 1280.0 handheld) and s1 is the height (1080.0 / 720.0):
  reads the host's requested aspect ratio R at state +0x64:
  - R > 16/9 (Hor+, e.g. iPhone 19.5:9): s0 = s1 * R (works in both Docked and Handheld);
  - R < 16/9 (Vert+, e.g. iPhone Duo 1.43:1, iPad 4:3): s1 = s0 / R;
  acknowledges R (or 0) at state +0x68 with `stlr`, then executes the original `stp s0, s1, [x0, #0x30]`."""
from nso_asm import ADDI, ADRP, B

BUILD_110 = '4b632573ca5c160eabb70519fb622718'

SITE_VIEWPORT = 0x30cc28
ORIG_VIEWPORT = '0004062d'   # stp s0, s1, [x0, #0x30]


def _b_cond(from_off, to_off, cond):
    d = to_off - from_off
    assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
    return 0x54000000 | (((d >> 2) & 0x7ffff) << 5) | (cond & 0xf)


def _stubs_110(ctx):
    ctx.site(SITE_VIEWPORT, ORIG_VIEWPORT)
    ctx.area(SITE_VIEWPORT)
    entry = ctx.here()
    # Layout (22 words):
    #  0: sub sp, sp, #0x30
    #  1: stp x16, x17, [sp, #0x00]
    #  2: stp d2, d3, [sp, #0x10]
    #  3: adrp x16, state
    #  4: ldr w17, [x16, #0x64]       # requested aspect R (0 = game's own)
    #  5: fmov s2, w17
    #  6: fcmp s2, #0.0
    #  7: b.le ack (idx 15)
    #  8: movz w17, #0x8e39           # 16.0f / 9.0f = 0x3fe38e39
    #  9: movk w17, #0x3fe3, lsl #16
    # 10: fmov s3, w17
    # 11: fcmp s2, s3
    # 12: b.lt taller (idx 15? wait: idx 15 is taller!)
    # 13: fmul s0, s1, s2             # wider (Hor+): width = height * R
    # 14: b ack (idx 16)
    # taller = 15:
    # 15: fdiv s1, s0, s2             # taller (Vert+): height = width / R
    # ack = 16:
    # 16: fmov w17, s2
    # 17: add x16, x16, #0x68
    # 18: stlr w17, [x16]             # acknowledge R (or 0)
    # 19: ldp d2, d3, [sp, #0x10]
    # 20: ldp x16, x17, [sp, #0x00]
    # 21: add sp, sp, #0x30
    # 22: stp s0, s1, [x0, #0x30]
    # 23: b SITE_VIEWPORT + 4
    taller_off = entry + 15 * 4
    ack_off = entry + 16 * 4
    for w in (
        0xd100c3ff,                             # sub  sp, sp, #0x30
        0xa90047f0,                             # stp  x16, x17, [sp]
        0x6d010fe2,                             # stp  d2, d3, [sp, #0x10]
        ADRP(16, entry + 3 * 4, ctx.state),     # adrp x16, state
        0xb9406611,                             # ldr  w17, [x16, #0x64]
        0x1e270222,                             # fmov s2, w17
        0x1e202048,                             # fcmp s2, #0.0
        _b_cond(entry + 7 * 4, ack_off, 0xd),   # b.le ack
        0x5291c731,                             # movz w17, #0x8e39
        0x72a7fc71,                             # movk w17, #0x3fe3, lsl #16
        0x1e270223,                             # fmov s3, w17
        0x1e232040,                             # fcmp s2, s3
        _b_cond(entry + 12 * 4, taller_off, 0xb),  # b.lt taller
        0x1e220820,                             # fmul s0, s1, s2
        B(entry + 14 * 4, ack_off),             # b    ack
        0x1e221801,                             # fdiv s1, s0, s2
        0x1e260051,                             # fmov w17, s2
        ADDI(16, 16, 0x68),                     # add  x16, x16, #0x68
        0x889ffe11,                             # stlr w17, [x16]
        0x6d410fe2,                             # ldp  d2, d3, [sp, #0x10]
        0xa94047f0,                             # ldp  x16, x17, [sp]
        0x9100c3ff,                             # add  sp, sp, #0x30
        0x2d060400,                             # stp  s0, s1, [x0, #0x30]
        B(entry + 23 * 4, SITE_VIEWPORT + 4),
    ):
        ctx.emit(w)
    ctx.put(SITE_VIEWPORT, [B(SITE_VIEWPORT, entry)],
            'camera aspect: viewport width/height scaled to host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    ctx.capabilities.add('CAMERA_ASPECT')


_stubs_110.switches = True

STUBS = {BUILD_110: _stubs_110}
