# Super Smash Bros. Ultimate (01006A800016E000): the rewriter's patches of this game's own builds. dm/tools/patch_nso.py loads every profile's patches.py and applies those of a module's NSO build ID;
# CUTS, OBS, FRAME_STEP and STUBS as described there ("Registered patches", "Stubs"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B, BL
CUTS = {
  # Super Smash Bros. Ultimate 13.0.5 (v2031616) main: the engine's memory (the nu:: allocator, set up by a static constructor at main+0x37c9a20) reserves 62 GB of address space with
  # nn::os::AllocateAddressRegion(0xf80000000) and hands it out in 64 KB units: a number line of free ranges, first [0, 0xf7f20) units from the region's start (main+0x37c9b98, given to
  # main+0x37c9c00), and the top 14 MB (region + 0xf7f200000) as the pool of its range nodes, committed 64 KB at a time up to the region's end (the bound checks at main+0x37c9a9c, +0x37c9c50,
  # +0x37ca3cc and +0x37caf68). The Switch's 64 GB alias region holds it; an iPhone's single 6 GB reservation cannot, and the abort at main+0x37c9bd0 followed. Booted on the Mac with a
  # 64 GB alias region, the game commits from the region's start upward (1.73 GB contiguous from it at the title, 75 s in) and the node pool's first 64 KB at the top, so the region is
  # cut to 4 GB (the application pool, 3.2 GB, bounds what it can commit), every constant derived from its size with it: the node pool at 4 GB − 14 MB, the first free range 0xff20 units
  '21450c647b8c5940ed5b68218ea128fd': [
    (0x37c9a5c, 'e11361b2', '2100c0d2', 'AllocateAddressRegion size mov x1,#0xf80000000 → mov x1,#0x100000000 (62 GB → 4 GB)'),
    (0x37c9a6c, 'e97f7cb2', '09fe9fd2', 'node pool top check, low part mov x9,#0xffffffff0 → mov x9,#0xfff0'),
    (0x37c9a70, '0be4afd2', '0be4bfd2', 'node pool start mov x11,#0x7f200000 → mov x11,#0xff200000'),
    (0x37c9a74, '09e4aff2', '09e4bff2', 'node pool top check movk x9,#0x7f20,lsl #16 → movk x9,#0xff20,lsl #16 (0xff20fff0)'),
    (0x37c9a78, 'eb01c0f2', '0b00c0f2', 'node pool start movk x11,#0xf,lsl #32 → movk x11,#0,lsl #32 (0xff200000 = 4 GB − 14 MB)'),
    (0x37c9a9c, 'e91361b2', '2900c0d2', 'node pool bound: region end mov x9,#0xf80000000 → mov x9,#0x100000000'),
    (0x37c9b98, '01e48f52', '01e49f52', 'first free range in 64 KB units mov w1,#0x7f20 → mov w1,#0xff20'),
    (0x37c9b9c, 'e101a072', '0100a072', 'first free range movk w1,#0xf,lsl #16 → movk w1,#0,lsl #16 (0xff20 units = 4 GB − 14 MB)'),
    (0x37c9c50, 'e91361b2', '2900c0d2', 'node pool bound: region end mov x9,#0xf80000000 → mov x9,#0x100000000'),
    (0x37ca3cc, 'e81361b2', '2800c0d2', 'node pool bound: region end mov x8,#0xf80000000 → mov x8,#0x100000000'),
    (0x37caf68, 'e91361b2', '2900c0d2', 'node pool bound: region end mov x9,#0xf80000000 → mov x9,#0x100000000'),
  ],
}
# The same 11 cuts for builds without registered CUTS (dm/tools/nso_match.py), as one patch of the four functions they lie in, which applies whole or not at all: a region cut in
# some of them and not the others would put the node pool outside the region or let the bound checks pass it. Each function is found by its fingerprint and its direct callees':
# the constructor (main+0x37c9a20, 472 bytes: the size, the node pool's place and top check, the first bound and the first free range) and the three functions with a region-end
# bound (main+0x37c9c00, 536 bytes; main+0x37ca180, 1,328 bytes; main+0x37caf10, 788 bytes). The base game 1.0.0 (v0, main fd471eb4…) has the same allocator, its 62 GB constant
# at five of these sites (main+0x27f869c, +0x27f86d4, +0x27f8868, +0x27f9108, +0x27f9c80), but none of the four functions is the same code (GitHub issue #375: 13.0.1 not checked)
region = 'engine region 62 GB → 4 GB (11 instructions in four functions)'
def _function(start, size, fingerprint):
    return {'size': size, 'fingerprints': [fingerprint], 'cuts': [(off - start, old, new, f'{why} (as 13.0.5 main+{off:#x})')
                                                                  for off, old, new, why in CUTS['21450c647b8c5940ed5b68218ea128fd'] if start <= off < start + size]}
MATCH_CUTS = {'main': [{'name': region, 'functions': [
    _function(0x37c9a20, 472, '96d9585e1be0b5ad1a975ae94df0b9e5540467bbd4f646fe7b4eb7abb6ba89fc'),
    _function(0x37c9c00, 536, '6a1ad9e4dcca89cdb736dddc23b8cb7640ce06dce95ce497362749cb75b43e61'),
    _function(0x37ca180, 1328, '6248aa2f59006b37f9af1690691000914210a3482e3a0defef56460c042cc43f'),
    _function(0x37caf10, 788, '846ba936f6b9870853808ed82d482ce0e104aa7ef300c692d79ca7d4837dd07b'),
]}]}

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


def smash_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page: nothing written, a red line
        print('[RED] the nopus poll (DM_SMASH_OPUS_POLL_US): no switch page in this module; left out'); return
    getattr(ctx, 'env', lambda *a: None)('DM_SMASH_OPUS_POLL_US', sw_opus, 4000, 1000, 10000)   # 4 ms by default (the test policy: efficiency on); 0 or 1000 = as shipped
    opus_poll(ctx)


smash_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {opus_main: smash_stubs}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md): what, its binding now, the loosest it could have (goal),
# purpose, why; blocked or kept: why the gap stays open (cannot close yet, or left open on purpose); checked: what was checked on game files (else a judgement)
BINDING = [
    {'what': 'engine region 62 GB → 4 GB (11 cuts in four functions)', 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'checked': 'MATCH_CUTS enrolled on its builds',
     'why': "function-matched for builds of the same code (MATCH_CUTS); the region and its node pool are the nu:: engine's own"},
    {'what': "the nopus music decode thread's 1 ms polls as 4 ms (DM_SMASH_OPUS_POLL_US)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "the mov / movk of three sleeps in the game's own nus3 decode loop, at fixed sites of one build; the ring it fills is 80 ms deep",
     'kept': 'one build (13.0.5); convert to a function-matched site when an update appears',
     'checked': "13.0.5 main: the loop main+0x3994f00, its three sleeps' mov / movk / bl, the branches into them and its x16 / x17 use by disassembly of main.elf (radare2, 2026-11-29); the real main rewritten"},
]
