# Super Smash Bros. Ultimate (01006A800016E000): the rewriter's patches of this game's own builds.
#
# The nu:: engine allocator reserves 62 GB of address space with nn::os::AllocateAddressRegion(0xf80000000) and hands it out in 64 KB units:
# first [0, 0xf7f20) units from the region's start, and the top 14 MB (region + 0xf7f200000) as the pool of its range nodes, committed 64 KB at a time up to the region's end.
# The Switch's 64 GB alias region holds it; an iPhone's single 6 GB reservation cannot and aborts on startup. Booted on Mac with a 64 GB alias region, the game commits from the
# region's start upward (1.73 GB contiguous at the title) and the node pool's first 64 KB at the top, so cutting the region to 4 GB (matching the 3.2 GB app pool bound) and every
# constant derived from its size (node pool at 4 GB - 14 MB = 0xff200000, first free range 0xff20 units, bound checks at 0x100000000) preserves behavior on both hosts.
import struct
from nso_asm import ADDI, ADRP, B, BL, NOP

from nso_match import MatchError


def _locate_nu_allocator_region(module):
    """Locate the nu:: allocator initializer and three bound-check functions structurally."""
    img = module.image
    aar_callers = module.callers('_ZN2nn2os21AllocateAddressRegionEPmm')
    amp_callers = module.callers('_ZN2nn2os19AllocateMemoryPagesEmm')

    init_cands = []
    for s in sorted(aar_callers):
        if s not in amp_callers:
            continue
        e = module.functions[s]
        for off in aar_callers[s]:
            if off >= 4 and struct.unpack_from('<I', img, s + off - 4)[0] == 0xb26113e1:
                init_cands.append(s)
                break
    if len(init_cands) != 1:
        raise MatchError(f'expected 1 nu:: AllocateAddressRegion initializer, found {len(init_cands)}')
    init = init_cands[0]
    init_end = module.functions[init]

    # Collect and verify the 8 constants inside the initializer.
    init_cuts = []
    size62_hits, top_lo_hits, top_hi_hits, start_lo_hits, start_hi_hits, free_lo_hits, free_hi_hits = ([] for _ in range(7))
    for p in range(init, init_end, 4):
        w = struct.unpack_from('<I', img, p)[0]
        r = w & 31
        hx = w.to_bytes(4, 'little').hex()
        if (w & 0xffffffe0) == 0xb26113e0:
            size62_hits.append((p - init, hx, (0xd2c00020 | r).to_bytes(4, 'little').hex(),
                                'AllocateAddressRegion/bound size 62 GB → 4 GB'))
        elif (w & 0xffffffe0) == 0xb27c7fe0:
            top_lo_hits.append((p - init, hx, (0xd29ffe00 | r).to_bytes(4, 'little').hex(),
                                'node pool top check low part → 0xfff0', r))
        elif (w & 0xffffffe0) == 0xf2afe400:
            top_hi_hits.append((p - init, hx, (0xf2bfe400 | r).to_bytes(4, 'little').hex(),
                                'node pool top check high part → 0xff20fff0', r))
        elif (w & 0xffffffe0) == 0xd2afe400:
            start_lo_hits.append((p - init, hx, (0xd2bfe400 | r).to_bytes(4, 'little').hex(),
                                  'node pool start low part → 0xff200000', r))
        elif (w & 0xffffffe0) == 0xf2c001e0:
            start_hi_hits.append((p - init, hx, (0xf2c00000 | r).to_bytes(4, 'little').hex(),
                                  'node pool start high part → 4 GB - 14 MB', r))
        elif (w & 0xffffffe0) == 0x528fe400:
            free_lo_hits.append((p - init, hx, (0x529fe400 | r).to_bytes(4, 'little').hex(),
                                 'first free range in 64 KB units → 0xff20', r))
        elif (w & 0xffffffe0) == 0x72a001e0:
            free_hi_hits.append((p - init, hx, (0x72a00000 | r).to_bytes(4, 'little').hex(),
                                 'first free range high part → 0xff20 units', r))
    if (len(size62_hits) != 2 or len(top_lo_hits) != 1 or len(top_hi_hits) != 1
            or len(start_lo_hits) != 1 or len(start_hi_hits) != 1
            or len(free_lo_hits) != 1 or len(free_hi_hits) != 1):
        raise MatchError('nu:: allocator initializer constant signature mismatch')
    if top_lo_hits[0][4] != top_hi_hits[0][4] or start_lo_hits[0][4] != start_hi_hits[0][4] or free_lo_hits[0][4] != free_hi_hits[0][4]:
        raise MatchError('nu:: allocator initializer paired mov/movk registers disagree')
    init_cuts = sorted(size62_hits + [x[:4] for x in top_lo_hits + top_hi_hits + start_lo_hits + start_hi_hits + free_lo_hits + free_hi_hits])

    # Three companion functions calling AllocateMemoryPages enforce the 62 GB region upper bound.
    companions = []
    for s in sorted(amp_callers):
        if s == init:
            continue
        e = module.functions[s]
        hits = []
        for p in range(s, e, 4):
            w = struct.unpack_from('<I', img, p)[0]
            if (w & 0xffffffe0) == 0xb26113e0:
                r = w & 31
                hits.append((p - s, w.to_bytes(4, 'little').hex(), (0xd2c00020 | r).to_bytes(4, 'little').hex(),
                             'node pool bound: region end 62 GB → 4 GB'))
        if hits:
            if len(hits) != 1:
                raise MatchError(f'nu:: bound function {s:#x} has {len(hits)} 62 GB bounds (expected 1)')
            companions.append((s, hits))
    if len(companions) != 3:
        raise MatchError(f'expected 3 nu:: region-end bound functions, found {len(companions)}')
    return sorted([(init, init_cuts)] + companions)


region = 'engine region 62 GB → 4 GB (11 instructions in four functions)'
MATCH_CUTS = {'main': [{'name': region, 'locate': _locate_nu_allocator_region}]}

# The music decode thread's poll (DM_SMASH_OPUS_POLL_US; NX18-X2.0 s1-ghidra-2026-11-29.md E1), 13.0.5 main only. 'nus3::nopus decode' (its loop main+0x3994f00, 0x718 bytes, started
# through the nus3 thread trampoline main+0x399dbc0 and created in main+0x3993b30) decodes 0xf00-byte blocks (20 ms of 48 kHz stereo 16-bit) into a ring of four (the index's and at
# main+0x39950a4), 80 ms deep and drained one block per 20 ms, and between looks it sleeps 1 ms (SleepThread(1,000,000 ns): mov w0,#0x4240; movk w0,#0xf,lsl #16; bl SleepThread)
# at three places, so about 19 of its 20 wakes find nothing to do: 733-977 SleepThread wakes a second on the iPhone (smash-r2), about 29 % of the process's. Each sleep's mov
# branches to a stub that builds the shipped 1,000,000 ns, then with the switch (a game switch at state +0x300 of the switch page, microseconds) w0 = the switch x 1000, and
# goes on at the bl. Only w0, x16 and x17 are written (the bl to SleepThread's PLT stub clobbers x16 / x17 anyway: no instruction of the loop reads them before writing them),
# the flags are kept (cbz, mul), and the stack is not touched. At 4 ms the thread still decodes up to five blocks per 20 ms against one consumed; a track's first fill takes about
# 16 ms instead of 4. The three branches into the loop's sleeps (main+0x39950c0, +0x399513c, +0x39951ec, +0x39954e0, +0x3995544, +0x39955ac) all land on a mov, none on its movk
opus_main = '21450c647b8c5940ed5b68218ea128fd'   # 13.0.5 (v2031616) main
sw_opus = 0x300   # switch page word: DM_SMASH_OPUS_POLL_US
opus_sleeps = (0x39950f4, 0x399524c, 0x39955cc)   # each: mov w0,#0x4240; movk w0,#0xf,lsl #16; bl SleepThread
opus_plt = 0x39c0d80   # nn::os::SleepThread's PLT stub (the three bl's target)
mov_1ms, movk_1ms = 0x52884800, 0x72a001e0   # mov w0,#0x4240; movk w0,#0xf,lsl #16: 1,000,000 ns


def opus_poll(ctx):
    for site in opus_sleeps:
        ctx.site(site, struct.pack('<2I', mov_1ms, movk_1ms).hex())
        if hasattr(ctx, 'orig_words'):
            bl = ctx.orig_words(site + 8, 1)[0]
            assert bl == BL(site + 8, opus_plt), f'main+{site + 8:#x}: {bl:08x}, not bl SleepThread after the nopus sleep\'s mov / movk'
        start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
        for w in (0xb9400211 | (sw_opus // 4) << 10,   # ldr w17,[x16,#0x300]   DM_SMASH_OPUS_POLL_US, microseconds (0 = as shipped)
                  mov_1ms, movk_1ms,                     # w0 = 1,000,000 ns      as shipped
                  0x34000071,                            # cbz w17,+12            0: the game's 1 ms
                  0x52807d10,                            # mov w16,#1000
                  0x1b107e20):                           # mul w0,w17,w16         microseconds in ns (at most 10 ms)
            ctx.emit(w)
        ctx.emit(B(ctx.here(), site + 8))                # b the bl
        ctx.put(site, [B(site, start)], f'nopus decode poll: its 1 ms sleep is DM_SMASH_OPUS_POLL_US us (state +{sw_opus:#x}; 0 or 1000 = as shipped)')


# Native camera aspect ratio (CAMERA_ASPECT), 13.0.5 main only: the 15 hardcoded 16:9 float loads (0x3fe38e39)
# across camera/projection setup (w8/w9/w15/w21/w22, x12 low-32, and x22 high-32 at 0x14e6014) read the host's
# screen aspect ratio at state +0x64 (falling back to 16:9 when 0) and acknowledge it at state +0x68 with `stlr`.
aspect_w_sites = (
    (0x4f08bc, 8), (0x4f09ac, 22), (0x4fe3bc, 8), (0x5050ec, 8),
    (0x5145cc, 9), (0x51465c, 9), (0x147f0e0, 8), (0x1493090, 8),
    (0x14e5efc, 9), (0x14e64d4, 8), (0x29fabfc, 15), (0x3158624, 21),
    (0x361d3a4, 8),
)
aspect_x_lo_site = (0x354e2bc, 12)   # mov x12, #0x8e39; movk x12, #0x3fe3, lsl #16
aspect_x_hi_site = (0x14e6014, 22)   # movk x22, #0x8e39, lsl #32; movk x22, #0x3fe3, lsl #48


def camera_aspect(ctx):
    def emit_w_stub(site, reg, orig0, orig1):
        ctx.site(site, struct.pack('<2I', orig0, orig1).hex())
        ctx.area(site)
        entry = ctx.here()
        for w in (
            0xa9bf47f0,                         # stp  x16, x17, [sp, #-0x10]!
            ADRP(16, entry + 4, ctx.state),     # adrp x16, state
            0xb9406611,                         # ldr  w17, [x16, #0x64]
            orig0, orig1,                       # original 16.0f / 9.0f load into reg
            0x34000040 | 17,                    # cbz  w17, +8
            0x2a1103e0 | reg,                   # mov  w<reg>, w17 (zero-extends x12 too)
            ADDI(16, 16, 0x68),                 # add  x16, x16, #0x68
            0x889ffe11,                         # stlr w17, [x16]
            0xa8c147f0,                         # ldp  x16, x17, [sp], #0x10
            B(entry + 10 * 4, site + 8),
        ):
            ctx.emit(w)
        ctx.put(site, [B(site, entry), NOP],
                f'camera aspect (w{reg}): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')

    for site, reg in aspect_w_sites:
        emit_w_stub(site, reg, 0x5291c720 | reg, 0x72a7fc60 | reg)
    site, reg = aspect_x_lo_site
    emit_w_stub(site, reg, 0xd291c720 | reg, 0xf2a7fc60 | reg)
    site, reg = aspect_x_hi_site
    orig0, orig1 = 0xf2d1c720 | reg, 0xf2e7fc60 | reg
    ctx.site(site, struct.pack('<2I', orig0, orig1).hex())
    ctx.area(site)
    entry = ctx.here()
    for w in (
        0xa9bf47f0,                             # stp  x16, x17, [sp, #-0x10]!
        ADRP(16, entry + 4, ctx.state),         # adrp x16, state
        0xb9406611,                             # ldr  w17, [x16, #0x64]
        orig0, orig1,                           # original movk x22, #0x8e39, lsl #32; movk x22, #0x3fe3, lsl #48
        0x34000040 | 17,                        # cbz  w17, +8
        0xb3607e20 | reg,                       # bfi  x<reg>, x17, #32, #32
        ADDI(16, 16, 0x68),                     # add  x16, x16, #0x68
        0x889ffe11,                             # stlr w17, [x16]
        0xa8c147f0,                             # ldp  x16, x17, [sp], #0x10
        B(entry + 10 * 4, site + 8),
    ):
        ctx.emit(w)
    ctx.put(site, [B(site, entry), NOP],
            f'camera aspect (x{reg} hi32): host screen ratio (state +0x64; 0 = 16:9), acknowledged at +0x68 (Picture -> Native)')
    if hasattr(ctx, 'capabilities'):
        ctx.capabilities.add('CAMERA_ASPECT')


def smash_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page: nothing written, a red line
        print('[RED] the nopus poll (DM_SMASH_OPUS_POLL_US): no switch page in this module; left out'); return
    getattr(ctx, 'env', lambda *a: None)('DM_SMASH_OPUS_POLL_US', sw_opus, 4000, 1000, 10000)   # 4 ms by default (the test policy: efficiency on); 0 or 1000 = as shipped
    opus_poll(ctx)
    camera_aspect(ctx)


smash_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {opus_main: smash_stubs}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md): what, its binding now, the loosest it could have (goal),
# purpose, why; blocked or kept: why the gap stays open (cannot close yet, or left open on purpose); checked: what was checked on game files (else a judgement)
BINDING = [
    {'what': region, 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'checked': '1.0.0 (main fd471eb4…) and 13.0.5 (main 21450c64…) verified offline with full rewrite parity on 13.0.5',
     'why': "structurally located across updates from nn::os::AllocateAddressRegion / AllocateMemoryPages callers; the region and its node pool are the nu:: engine's own"},
    {'what': "the nopus music decode thread's 1 ms polls as 4 ms (DM_SMASH_OPUS_POLL_US)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "the mov / movk of three sleeps in the game's own nus3 decode loop, at fixed sites of one build; the ring it fills is 80 ms deep",
     'kept': 'one build (13.0.5); convert to a function-matched site when an update appears',
     'checked': "13.0.5 main: the loop main+0x3994f00, its three sleeps' mov / movk / bl, the branches into them and its x16 / x17 use by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
    {'what': 'native camera aspect ratio float loads (CAMERA_ASPECT)', 'now': 'build', 'goal': 'game', 'purpose': 'rendering',
     'why': '15 hardcoded 16:9 float loads across camera and projection setup are fixed sites of the 13.0.5 main build',
     'kept': 'one build (13.0.5); convert to a function-matched stub if another update appears'},
]
