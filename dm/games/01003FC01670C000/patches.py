"""13 Sentinels: Aegis Rim (01003FC01670C000) build-specific patches.

v1.10 (main build 4b632573ca5c160eabb70519fb622718):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0x30cc28 (`stp s0, s1, [x0, #0x30]`), where s0 is the
  viewport width (1920.0 docked / 1280.0 handheld) and s1 is the height (1080.0 / 720.0):
  reads the host's requested aspect ratio R at state +0x64:
  - R > 16/9 (Hor+, e.g. iPhone 19.5:9): s0 = s1 * R (works in both Docked and Handheld);
  - R < 16/9 (Vert+, e.g. iPhone Duo 1.43:1, iPad 4:3): s1 = s0 / R;
  acknowledges R (or 0) at state +0x68 with `stlr`, then executes the original `stp s0, s1, [x0, #0x30]`."""
from nso_asm import ADDI, ADRP, B

build_110 = '4b632573ca5c160eabb70519fb622718'

site_viewport = 0x30cc28
orig_viewport = '0004062d'   # stp s0, s1, [x0, #0x30]


def _b_cond(from_off, to_off, cond):
    d = to_off - from_off
    assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
    return 0x54000000 | (((d >> 2) & 0x7ffff) << 5) | (cond & 0xf)


def _stubs_110(ctx):
    ctx.site(site_viewport, orig_viewport)
    ctx.area(site_viewport)
    entry = ctx.here()
    # Layout (28 words): preserves x16/x17, NZCV, and full 128-bit q2..q3.
    taller_off = entry + 17 * 4
    ack_off = entry + 18 * 4
    for w in (
        0xd10103ff,                                # 0:  sub  sp, sp, #0x40
        0xa90047f0,                                # 1:  stp  x16, x17, [sp]
        0xd53b4211,                                # 2:  mrs  x17, NZCV
        0xf9000bf1,                                # 3:  str  x17, [sp, #0x10]
        0xad010fe2,                                # 4:  stp  q2, q3, [sp, #0x20]
        ADRP(16, entry + 5 * 4, ctx.state),        # 5:  adrp x16, state
        0xb9406611,                                # 6:  ldr  w17, [x16, #0x64]
        0x1e270222,                                # 7:  fmov s2, w17
        0x1e202048,                                # 8:  fcmp s2, #0.0
        _b_cond(entry + 9 * 4, ack_off, 0xd),      # 9:  b.le ack
        0x5291c731,                                # 10: movz w17, #0x8e39
        0x72a7fc71,                                # 11: movk w17, #0x3fe3, lsl #16
        0x1e270223,                                # 12: fmov s3, w17
        0x1e232040,                                # 13: fcmp s2, s3
        _b_cond(entry + 14 * 4, taller_off, 0xb),  # 14: b.lt taller
        0x1e220820,                                # 15: fmul s0, s1, s2
        B(entry + 16 * 4, ack_off),                # 16: b    ack
        0x1e221801,                                # 17: fdiv s1, s0, s2
        0x1e260051,                                # 18: fmov w17, s2
        ADDI(16, 16, 0x68),                        # 19: add  x16, x16, #0x68
        0x889ffe11,                                # 20: stlr w17, [x16]
        0xad410fe2,                                # 21: ldp  q2, q3, [sp, #0x20]
        0xf9400bf1,                                # 22: ldr  x17, [sp, #0x10]
        0xd51b4211,                                # 23: msr  NZCV, x17
        0xa94047f0,                                # 24: ldp  x16, x17, [sp]
        0x910103ff,                                # 25: add  sp, sp, #0x40
        0x2d060400,                                # 26: stp  s0, s1, [x0, #0x30]
        B(entry + 27 * 4, site_viewport + 4),      # 27: b    site_viewport + 4
    ):
        ctx.emit(w)
    ctx.put(site_viewport, [B(site_viewport, entry)],
            'camera aspect: viewport width/height scaled to host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


_stubs_110.switches = True

STUBS = {build_110: _stubs_110}

BINDING = [
    {'what': 'native camera aspect ratio viewport scaling (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': "viewport width/height store is a fixed site in the 1.10 main build",
     'kept': 'one build (1.10); convert to a function-matched stub if another update appears'},
]
