# Pokémon Pokopia (0400A3A01EE4C000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS as described there ("Stubs").
# Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B

# KTGL's entry barriers (Ghidra study 2026-11-28, E2; DM_POKOPIA_BARRIER_CUT, off by default until a Mac A/B and a picture check). The draw-state flush (main+0x17b69e0, 0x1168 bytes,
# 10 draw-function callers) calls nvnCommandBufferBarrier(cmd, 3) (ORDER_PRIMITIVES | ORDER_FRAGMENTS; the GOT entry main+0x34a65e0, by the study's name-to-GOT map) just before
# its render-target bind helper (bl main+0x1144ba0 at main+0x17b6b70), and once more at main+0x17b6ba0; both are gated by a config byte (main+0x34ca2f4) that is 1 and never written,
# and the same byte gates the 0x10 invalidations at main+0x17b2f0c / +0x17b2f88. So every pass is ordered behind all earlier work even with the profile's draw_barriers game,
# whose relaxed order keeps the overlap only for a barrier without ORDER_PRIMITIVES (nvn_mtl.m GAME_BARRIER_FULL). With the switch the two barriers order fragments only
# (mov w1,#2 for mov w1,#3); the byte and the invalidations are left alone. A pass whose vertex stage reads an earlier pass's output with no barrier of its own would read it out
# of order (flicker, not a crash): DM_NVN_BARRIER=full puts every pass behind the full barrier again. The switch matters only with draw_barriers game (or DM_NVN_BARRIER=game);
# under full every pass waits anyway. Each site's words around it are checked against the file's text (the adrp of the GOT page may be a rewrite site of its own)
pk_main = '76a489f3bd3642fa5e18bd83d32c98ba'
sw_barrier = 0x300   # switch page word: DM_POKOPIA_BARRIER_CUT
barrier_sites = (   # (the mov w1,#3, the words before and after it as the file has them)
    (0x17b6b54, ((0x17b6b40, 0x39400288),    # ldrb w8,[x20]            the config byte
                 (0x17b6b44, 0x340000e8),    # cbz w8,main+0x17b6b60    0: no barrier
                 (0x17b6b48, 0x9000e788),    # adrp x8,main+0x34a6000
                 (0x17b6b4c, 0xaa1603e0),    # mov x0,x22               the command buffer
                 (0x17b6b50, 0xf942f108),    # ldr x8,[x8,#0x5e0]       nvnCommandBufferBarrier's slot
                 (0x17b6b58, 0xf9400108),    # ldr x8,[x8]
                 (0x17b6b5c, 0xd63f0100),    # blr x8
                 (0x17b6b70, 0x97e6380c))),  # bl main+0x1144ba0        the bind helper after it
    (0x17b6ba0, ((0x17b6b94, 0x9000e788),    # adrp x8,main+0x34a6000
                 (0x17b6b98, 0xaa1603e0),    # mov x0,x22
                 (0x17b6b9c, 0xf942f108),    # ldr x8,[x8,#0x5e0]
                 (0x17b6ba4, 0xf9400108),    # ldr x8,[x8]
                 (0x17b6ba8, 0xd63f0100))))  # blr x8
mov_w1_3, mov_w1_2 = 0x52800061, 0x52800041


def barrier_cut(ctx):
    for site, around in barrier_sites:
        ctx.site(site, struct.pack('<I', mov_w1_3).hex())
        if hasattr(ctx, 'orig_words'):
            for at, w in around:
                got = ctx.orig_words(at, 1)[0]
                assert got == w, f'main+{at:#x}: {got:08x}, not {w:08x} beside the barrier at main+{site:#x}'
        start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
        for w in (0xb9400211 | (sw_barrier // 4) << 10,   # ldr w17,[x16,#0x300]   DM_POKOPIA_BARRIER_CUT
                  mov_w1_3,                               # mov w1,#3              ORDER_PRIMITIVES | ORDER_FRAGMENTS, as shipped
                  0x34000051,                             # cbz w17,+2
                  mov_w1_2):                              # mov w1,#2              ORDER_FRAGMENTS only
            ctx.emit(w)
        ctx.emit(B(ctx.here(), site + 4))
        ctx.put(site, [B(site, start)], f'KTGL entry barrier: ORDER_FRAGMENTS only with DM_POKOPIA_BARRIER_CUT (state +{sw_barrier:#x}; 0 = ORDER_PRIMITIVES | ORDER_FRAGMENTS as shipped)')


# The allocator's retries, a red line (Ghidra study 2026-11-28, 2; now the profile's alloc_retry_lr, hle_thread.c alloc_retry_note, DM_ALLOC_RETRY_LOG, on unless 0): six allocator
# front-ends (main+0x13c240 .. +0x13c600) take a lock, call the allocator and, when it gives null, sleep 1 ms (SleepThread(1,000,000 ns): mov / movk w0, bl main+0x2746010) and
# retry, up to 5,000 times, so a full heap shows as a freeze of up to 5 s with nothing in the log. game.tsv's alloc_retry_lr names each sleep by its return address (the bl's + 4),
# and the host's SleepThread makes such a sleep a red line at most once a second. Observation gates on each sleep's mov (OBS_ALLOC_RETRY, 2026-11-28) did this first; the profile
# key is the same for every game and costs no code. Each sleep's words and its counter's add are still checked against the file's text with the barrier stubs (pk_stubs), so the
# return addresses the profile names are the retries' (test_sf_pokopia_switches.py checks the two lists agree)
alloc_retries = (   # (the function, the sleep's mov w0,#0x4240, the retry count's register)
    (0x13c240, 0x13c2bc, 23), (0x13c300, 0x13c37c, 23), (0x13c3c0, 0x13c440, 24), (0x13c480, 0x13c500, 24), (0x13c540, 0x13c5c0, 24), (0x13c600, 0x13c684, 25))
sleep_plt = 0x2746010   # nn::os::SleepThread's PLT stub


def alloc_retry_words(ctx):
    if not hasattr(ctx, 'orig_words'): return
    for fn, at, reg in alloc_retries:
        mov, movk, bl, add = ctx.orig_words(at, 4)
        want = (0x52884800, 0x72a001e0, 0x94000000 | ((sleep_plt - (at + 8)) >> 2 & 0x3ffffff), 0x11000400 | reg << 5 | reg)   # mov w0,#0x4240; movk w0,#0xf,lsl#16; bl SleepThread; add wN,wN,#1
        assert (mov, movk, bl, add) == want, f'main+{at:#x}: {mov:08x} {movk:08x} {bl:08x} {add:08x}, not the 1 ms retry sleep of main+{fn:#x} counting in w{reg}'


def pk_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page (patch_nso.py SW_WANT makes one for this build's main): nothing written, a red line
        print('[RED] the barrier cut (DM_POKOPIA_BARRIER_CUT): no switch page in this module; left out'); return
    env = getattr(ctx, 'env', lambda *a: None)   # docs_patches.py's dry run has none
    env('DM_POKOPIA_BARRIER_CUT', sw_barrier, 0, 1, 1)   # off until the Mac A/B and picture check
    barrier_cut(ctx); alloc_retry_words(ctx)


pk_stubs.switches = True   # its game switch needs a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {pk_main: pk_stubs}   # v655360 main

BINDING = [
    {'what': "the allocator front-ends' 1 ms retries after a null allocation, a red line (alloc_retry_lr, DM_ALLOC_RETRY_LOG)", 'now': 'build', 'goal': 'game', 'purpose': 'memory',
     'why': "the return addresses of six retry sleeps of the game's allocator front-ends in one build, which the profile key names; their words are checked when the main is rewritten",
     'kept': 'a diagnostic on one build (v655360)',
     'checked': "v655360 main: the six front-ends main+0x13c240..+0x13c600, each sleep's words and its counter by disassembly of main.elf (radare2 / llvm-objdump, 2026-11-28); the real main rewritten (2026-11-29)"},
    {'what': "KTGL's two draw-time entry barriers ordering fragments only (DM_POKOPIA_BARRIER_CUT, off by default)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "two mov w1,#3 before nvnCommandBufferBarrier in the engine's draw-state flush, at fixed sites of one build; other KTGL games may share the flush (Age of Calamity, Three Houses)",
     'kept': 'off until a Mac A/B (DM_NVN_BARRIER=ab with draw_barriers game) and a picture check; one build (v655360)',
     'checked': "v655360 main: both sites, the words around them and the GOT slot's name (nvn_slots_ok.txt) by disassembly of main.elf (radare2, 2026-11-28); the real main rewritten"},
]
