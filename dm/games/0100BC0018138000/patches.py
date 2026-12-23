"""Super Mario RPG (0100BC0018138000) build-specific patches.

v1.0.1 (main build 97f9664cfb2721546954cdeb3b303a4c):
- Native camera aspect ratio (CAMERA_ASPECT) at main+0x23758c (Unity Camera::GetAspect `fdiv s0, s0, s2`):
  reads the host's screen aspect ratio R from state +0x64 (falling back to the game's own 16:9 ratio
  when 0) and acknowledges it at state +0x68 with `stlr`.
  Supports both wider (Hor+, e.g. iPhone 19.5:9) and taller (Vert+, e.g. iPhone Duo 1.43:1, iPad 4:3) screens."""
from nso_asm import ADDI, ADRP, B

build_101 = '97f9664cfb2721546954cdeb3b303a4c'

site_aspect = 0x23758c
orig_aspect = '0018221e'   # fdiv s0, s0, s2


def _stubs_101(ctx):
    ctx.site(site_aspect, orig_aspect)
    ctx.area(site_aspect)
    entry = ctx.here()
    for w in (
        0x1e221800,                         # original: fdiv s0, s0, s2
        0xa9bf47f0,                         # stp  x16, x17, [sp, #-0x10]!
        ADRP(16, entry + 2 * 4, ctx.state), # adrp x16, state
        0xb9406611,                         # ldr  w17, [x16, #0x64]
        0x34000051,                         # cbz  w17, +8
        0x1e270220,                         # fmov s0, w17
        ADDI(16, 16, 0x68),                 # add  x16, x16, #0x68
        0x889ffe11,                         # stlr w17, [x16]
        0xa8c147f0,                         # ldp  x16, x17, [sp], #0x10
        B(entry + 9 * 4, site_aspect + 4),
    ):
        ctx.emit(w)
    ctx.put(site_aspect, [B(site_aspect, entry)],
            'camera aspect (Unity Camera::GetAspect): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


_stubs_101.switches = True

STUBS = {build_101: _stubs_101}

BINDING = [
    {'what': 'native camera aspect ratio in Unity Camera::GetAspect (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': "Unity Camera::GetAspect fdiv is a fixed site of the 1.0.1 main build",
     'kept': 'one build (1.0.1); convert to a function-matched stub if another update appears'},
]
