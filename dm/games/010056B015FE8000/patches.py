# NieR:Automata (010056B015FE8000): patches of this game's own builds, keyed by NSO build ID.
# The rewriter asserts each original byte sequence before applying a CUTS entry.
from nso_asm import ADDI, ADRP, B

CUTS = {
  # 1.0.3 (v131072) main: dynamic resolution compares measured frame cost with 45 / 32.01 / 30 ms thresholds for the Switch's 30 fps target.
  # At 60 fps use 1.35 / 0.9603 / 0.9 times 1000/60 ms: 22.5 / 16.005 / 15 ms. These are the four sites verified by FPSLocker Warehouse:
  # https://github.com/masagrator/FPSLocker-Warehouse/blob/v4/SaltySD/plugins/FPSLocker/patches/010056B015FE8000/3C10EC35C5EF4C36.yaml
  # Keep the instruction sequence and replace its constants directly; the profile's present_interval display supplies the 60 Hz presentation target.
  # The game clock already measures elapsed time at 60 ticks per second (main+0x8fc7a8); it needs no frame-step rewrite.
  '3c10ec35c5ef4c3686b4053afb0e58e7': [
    (0x591198, '20008052', '00008052', '60 FPS present interval mode: 1 -> 0'),
    (0x9bad68, '41008052', '21008052', '60 FPS NVN present interval: 2 -> 1'),
    (0x9bf528, 'ac9999528cd9a772', '0c0080520cf0a772', 'handheld lower bound follows preset minimum'),
    (0x9bf534, 'cc648a52aceaa772', '0c0080520cf0a772', 'docked lower bound follows preset minimum'),
    (0x9bf434, '8c46a8528301271e', '8c36a8528301271e', 'dynamic resolution: bad frame cost 45 -> 22.5 ms at 60 fps'),
    (0x9bf484, 'ac4781520c40a872', 'ac4781520c30a872', 'dynamic resolution: optimal frame cost 32.01 -> 16.005 ms at 60 fps (first load)'),
    (0x9bf4d4, 'ac4781520c40a87283cc201e8001271e', 'ac4781520c30a87283cc201e8001271e', 'dynamic resolution: optimal frame cost 32.01 -> 16.005 ms at 60 fps (second load)'),
    (0x9bf4f8, '00d0271e', '00d0251e', 'dynamic resolution: good frame cost 30 -> 15 ms at 60 fps'),
  ],
}

# Offered only for the verified rewrite with native scale/UV publication intact.
CAPABILITIES = {"3c10ec35c5ef4c3686b4053afb0e58e7": ("DYNAMIC_RESOLUTION",)}

# Native camera aspect ratio (CAMERA_ASPECT), 1.0.3 main: cCameraApp computes actualAspect = width / height
# at main+0x973950 and main+0x973e10 (`fdiv s0, s8, s0`), then aspectScale = (16/9) / actualAspect -> [x19, #0xd8].
# Replacing s0 with the host's screen aspect ratio R at state +0x64 (when non-zero) gives (16/9) / R natively
# on both wider (iPhone 19.5:9) and taller (iPhone Duo 1.43:1, iPad 4:3) screens, acknowledged at +0x68 with `stlr`.
build_103 = '3c10ec35c5ef4c3686b4053afb0e58e7'
aspect_sites = (0x973950, 0x973e10)
aspect_orig = '0019201e'   # fdiv s0, s8, s0


def _stubs_103(ctx):
    for site in aspect_sites:
        ctx.site(site, aspect_orig)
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


_stubs_103.switches = True
STUBS = {build_103: _stubs_103}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md): what, its binding now, the loosest it could have (goal),
# purpose, why; blocked or kept: why the gap stays open (cannot close yet, or left open on purpose); checked: what was checked on game files (else a judgement)
BINDING = [
    {'what': '60 fps intervals and dynamic-resolution constants', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'checked': "both releases' mains, where the host's rows for them were found; the global main's sites mapped into ASTRAL CHAIN and Bayonetta 1-3 (2026-11-09)",
     'why': "the game's own constants; the Asian release's function is the global one's 0x13c0 further on, so one function-matched rule could serve both releases. No PlatinumGames sibling shares the code: none of its sites has an exact match in ASTRAL CHAIN or Bayonetta 1-3 (nso_fnmap, 2026-11-09)",
     'kept': "1.0.3 (v131072) is the newest update of both releases and likely their last: a function match would serve no other build; the rewriter would also need matched rules that write fixups and declare capabilities, a new mechanism (2026-11-09)"},
]
