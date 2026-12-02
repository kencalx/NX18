# Fire Emblem Fortune's Weave (04007EF01F8AE000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py; STUBS as described
# there ("Stubs"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADRP, B

# Fixed steps (Ghidra study 2026-11-28, C2; DM_FE_FIXED_STEP). The game's own clock follows the frame target T, an int32 at [main+0x21e60d8]+0x1dc (the field the host writes
# fps_target into: fps_target.py, hle_fpslock.c), but several systems step a constant a frame that is the Switch's 30 fps frame: PhysX's asynchronous and synchronous scene step
# (1/30, main+0xda1f44 and main+0x14cfdb4, multiplied by the scene's time scales), an animated material's shader time (1/29.97 added to [x19+0x4ec] at main+0xab2488), the
# dither-alpha fade timer (16.667 ms a frame at main+0x16665d8) and the clock's fallback step (1/29.97, main+0x107ead4). At the host's 60 (the menus' own 60 too) they ran at
# twice the Switch's speed, four times at the Mac's 120. Each constant is built by a mov / movk pair into a w register that an fmov then moves to a float register; the stub
# takes the movk's place, runs it, and divides the constant by T / 30 when T is 30 × 2^k (30, 60, 120, 240: the frame targets there are), by taking k from the float's exponent:
# exact, no float register, no compare (the flags kept), x16 / x17 and the site's own register only. Any other T, no clock yet, or the switch at 0 leave the shipped constant.
# PhysX's substep count (2 or 4 at main+0x14cf5d4 / +0x14cf5d8) is left as it is: it divides the stepped time, which now follows T. The two PhysX sites read T each, in the same frame.
# The community 60 fps mod for this build named these sites among about 50 more of the kind (read for leads only, no code taken); the others are not located here
fe_main = 'db93b0125f4850601d61c3edde012f8e'
clock_ptr, clock_target = 0x21e60d8, 0x1dc   # the graphics object (a global pointer) and its frame target T (int32)
frame_counter = 0x22a5d28   # a u32 the main loop adds one to each frame (main+0x181419c; the loading loop's at main+0x65766c)
sw_fixed, sw_cloth = 0x300, 0x304   # switch page words: DM_FE_FIXED_STEP, DM_FE_CLOTH_30HZ
fixed_sites = (   # (the movk the stub replaces, its word, the register, (address, word) around it that must match, what)
    (0xda1f48, 0x72a7a109, 9, ((0xda1f44, 0x52911129), (0xda1f4c, 0x1e270121)), 'PhysX asynchronous step 1/30'),          # mov w9,#0x8889; movk w9,#0x3d08,lsl#16; fmov s1,w9
    (0x14cfdbc, 0x72a7a108, 8, ((0x14cfdb4, 0x52911128), (0x14cfdb8, 0xbd403800), (0x14cfdc0, 0x1e270101)), 'PhysX synchronous step 1/30'),   # mov w8; ldr s0,[x0,#0x38]; movk; fmov s1,w8
    (0xab248c, 0x72a7a108, 8, ((0xab2484, 0xbd44ee60), (0xab2488, 0x529570a8), (0xab2490, 0x1e270101)), 'shader time 1/29.97 a frame'),       # ldr s0,[x19,#0x4ec]; mov w8,#0xab85
    (0x16665e8, 0x72a830a8, 8, ((0x16665d8, 0x528aaaa8), (0x16665ec, 0x1e270101)), 'dither-alpha timer 16.667 ms a frame'),  # mov w8,#0x5555; movk w8,#0x4185,lsl#16 (16.6667)
    (0x107ead8, 0x72a7a109, 9, ((0x107ead4, 0x529570c9), (0x107eadc, 0x1e270120)), 'clock fallback step 1/29.97'),          # mov w9,#0xab86; fmov s0,w9
)
# Cloth option A (DM_FE_CLOTH_30HZ, off by default until a Mac capture of a cape at 30 and at 60): the cloth job (main+0xa6d430) loads its argument and tail-calls the cloth step
# (b main+0xa6bc20 at main+0xa6d458), a step of the Switch's 30 Hz; with the switch, at T = 30 × 2^k it calls it only on frames whose number (frame_counter) is a multiple of 2^k,
# the 30 Hz step the Switch runs, and returns as the job's not-enabled path does (main+0xa6d45c ret) on the others. Halves cloth CPU on the workers at 60. Option B (its step
# scaled) is not taken: the cloth's own sub-steps are not mapped
cloth_site, cloth_step = 0xa6d458, 0xa6bc20
cloth_context = ((0xa6d434, 0x39404109),   # ldrb w9,[x8,#0x10]    the job's enable byte
                 (0xa6d454, 0xbd409d20),   # ldr s0,[x9,#0x9c]     the step's argument
                 (cloth_site, 0x17fff9f2),  # b main+0xa6bc20       the cloth step, a tail call
                 (0xa6d45c, 0xd65f03c0))   # ret                   the not-enabled path


def cbz(rt, frm, to, x=False, nz=False):   # cbz / cbnz wt (xt with x), to
    off = to - frm; assert -(1 << 20) <= off < (1 << 20) and off % 4 == 0
    return (0xb4000000 if x else 0x34000000) | (1 << 24 if nz else 0) | (((off >> 2) & 0x7ffff) << 5) | rt


def step_k(ctx, ship):
    """Words that leave k = log2(T / 30) in w16 (and 31 in w17) when T is 30 × 2^k, or branch to ship (no clock yet, another T); x16 / x17 only, no flags"""
    start = ctx.here()
    ctx.emit(ADRP(16, ctx.here(), clock_ptr)); ctx.emit(0xf9400210 | ((clock_ptr & 0xfff) // 8) << 10)   # ldr x16,[x16,#0xd8]   the graphics object
    ctx.emit(cbz(16, ctx.here(), ship, x=True))                                                          # cbz x16,ship          not made yet
    for w in (0xb9400210 | (clock_target // 4) << 10,   # ldr w16,[x16,#0x1dc]   T
              0x528003d1,                               # mov w17,#30
              0x1ad10a11):                              # udiv w17,w16,w17       q = T / 30
        ctx.emit(w)
    ctx.emit(cbz(17, ctx.here(), ship))                                       # cbz w17,ship    T < 30
    ctx.emit(0x4b111610); ctx.emit(0x0b110610)                                # sub w16,w16,w17,lsl#5; add w16,w16,w17,lsl#1: T - 30 q
    ctx.emit(cbz(16, ctx.here(), ship, nz=True))                              # cbnz w16,ship   not a multiple of 30
    ctx.emit(0x51000630); ctx.emit(0x0a110210)                                # sub w16,w17,#1; and w16,w16,w17
    ctx.emit(cbz(16, ctx.here(), ship, nz=True))                              # cbnz w16,ship   q not a power of two
    ctx.emit(0x5ac01230); ctx.emit(0x528003f1); ctx.emit(0x4b100230)          # clz w16,w17; mov w17,#31; sub w16,w17,w16: k (w17 = 31 now)
    assert ctx.here() == start + 4 * step_k_len


step_k_len = 16   # step_k's words


def fixed_step(ctx):
    for site, word, rd, around, what in fixed_sites:
        ctx.site(site, struct.pack('<I', word).hex())
        for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        start = ctx.here()
        n = 3 + step_k_len + 3   # adrp, ldr, cbz; step_k's words; movk, sub, b
        ship = start + 4 * n
        ctx.emit(ADRP(16, start, ctx.state)); ctx.emit(0xb9400211 | (sw_fixed // 4) << 10)   # ldr w17,[x16,#0x300]   DM_FE_FIXED_STEP
        ctx.emit(cbz(17, ctx.here(), ship))                                                  # cbz w17,ship           0: as shipped
        step_k(ctx, ship)
        ctx.emit(word)                                                                       # the game's movk: the constant
        ctx.emit(0x4b105c00 | rd << 5 | rd)                                                  # sub wD,wD,w16,lsl#23   divided by 2^k
        ctx.emit(B(ctx.here(), site + 4))
        assert ctx.here() == ship, f'fixed step stub at main+{site:#x}: {(ctx.here() - start) // 4} words, not {n}'
        ctx.emit(word); ctx.emit(B(ctx.here(), site + 4))                                    # ship: the game's movk; back
        ctx.put(site, [B(site, start)], f'{what}: the constant divided by T / 30 when the frame target T is 30 x 2^k (DM_FE_FIXED_STEP, state +{sw_fixed:#x}; 0 = as shipped)')


def cloth_30hz(ctx):
    for at, w in cloth_context: ctx.site(at, struct.pack('<I', w).hex())
    start = ctx.here()
    n = 3 + step_k_len + 3 + 1 + 2 + 2   # adrp, ldr, cbz; step_k; the mask; cbz; the counter; and, cbnz
    step, skip = start + 4 * n, start + 4 * (n + 1)
    ctx.emit(ADRP(16, start, ctx.state)); ctx.emit(0xb9400211 | (sw_cloth // 4) << 10)   # ldr w17,[x16,#0x304]   DM_FE_CLOTH_30HZ
    ctx.emit(cbz(17, ctx.here(), step))                                                  # cbz w17,step           0: every frame, as shipped
    step_k(ctx, step)
    # step_k leaves k in w16 and 31 in w17: the mask is 2^k - 1
    ctx.emit(0x52800031); ctx.emit(0x1ad02231); ctx.emit(0x51000631)   # mov w17,#1; lsl w17,w17,w16; sub w17,w17,#1   mask (0 at T = 30)
    ctx.emit(cbz(17, ctx.here(), step))                                 # cbz w17,step   T = 30: every frame
    ctx.emit(ADRP(16, ctx.here(), frame_counter)); ctx.emit(0xb9400210 | ((frame_counter & 0xfff) // 4) << 10)   # ldr w16,[x16,#0xd28]   the frame's number
    assert ctx.here() == step - 8, f'cloth stub: {(ctx.here() - start) // 4} words before the test'
    ctx.emit(0x0a110210)                                                # and w16,w16,w17
    ctx.emit(cbz(16, ctx.here(), skip, nz=True))                        # cbnz w16,skip  not a 30 Hz frame
    assert ctx.here() == step
    ctx.emit(B(ctx.here(), cloth_step))                                 # step: b main+0xa6bc20, the tail call as shipped
    ctx.emit(0xd65f03c0)                                                # skip: ret, as the job's not-enabled path
    ctx.put(cloth_site, [B(cloth_site, start)], f'cloth job: the cloth step only on frames a 30 Hz step is due when T is 30 x 2^k (DM_FE_CLOTH_30HZ, state +{sw_cloth:#x}; 0 = every frame)')


# Balanced's picture (DM_FE_DLSS_3X; s2-ghidra-2026-11-28.md P1, the owner's "720p class with MetalFX output ~1080p"): the game renders 640x360 and its DLSS (MetalFX's temporal
# scaler, nvn_mtl.m dlss_scaler_for) outputs 1920x1080, ratio 3, which the game's DLSS setup (main+0x1913b40) takes as its method 1. The game picks one of six render-and-output
# pairs (shared objects in a table at main+0x223e0b0) when it starts (main+0x1818350) and again when the display buffer tier, the performance mode or the graphics scale changes
# (main+0x1818600, its two paths), and copies the pair's input size, then its output size, to the graphics object's pending sizes (+0x3408 / +0x340c, +0x3410 / +0x3414), which
# main+0x64a660 takes to make the targets and the network again. Each of the three copies starts with ldp w9,w10,[x8,#8] (the pair in x8): the stub replays it and, with the
# switch on, gives the pair 960x540 → 1920x1080 (tier 1's: the handheld answer, and a 1080p display's) the input 640x360; any other pair, or the switch at 0, as shipped. x16 / x17
# only, no flags, no memory written. The game compares the display buffer tier it just asked for with the stored one in two places: the start-up loop (main+0x18140e0, which returns
# once the game runs; its compare main+0x18141fc) and, in play, a task of the frame's scheduler (main+0x1818560, called through its vtable from main+0x180ae8c, as is the pick
# main+0x1818600; its compare main+0x18185d0); each sets the flag main+0x22ab001 on a change, which the pick reads. A stub at each compare also counts a change of the switch as
# a change: it keeps the value the last pick saw at state +0x30c (a word of its own; the host writes only the switches' words) and, when the switch differs from it with the tier
# unchanged, stores it and takes the tier-change path (the tier stored again and the flag set), so the pick runs that frame and an in-game preset change between Balanced and
# Quality (both tier 1) resizes as a dock change does. The flags on the paths back are the game's own (the cmp's, or eq where nothing reads them)
sw_dlss3x, sw_dlss3x_seen = 0x308, 0x30c   # DM_FE_DLSS_3X; the value the last pick saw (the stubs' own word)
dlss_pick_sites = (   # (the ldp the stub replaces, (address, word) around it that must match)
    (0x1818530, ((0x181852c, 0x9a880128), (0x1818534, 0xb9340a89), (0x181853c, 0x29402109))),   # the start's pick: csel x8,x9,x8,eq; str w9,[x20,#0x3408]; ldp w9,w8,[x8]
    (0x1818820, ((0x181881c, 0x9a880128), (0x1818824, 0xb9340ae9), (0x181882c, 0x29402109))),   # the per-frame pick, tier or performance mode: str w9,[x23,#0x3408]
    (0x1818954, ((0x1818950, 0x9a880128), (0x1818958, 0xb9340ac9), (0x1818960, 0x29402109))),   # the per-frame pick, its second path: str w9,[x22,#0x3408]
)
dlss_pick_word = 0x29412909   # ldp w9,w10,[x8,#8]
dlss_in, dlss_out, dlss_in3 = (960, 540), (1920, 1080), (640, 360)
dlss_stub_len = 16
tier_sites = (   # (the cmp the stub replaces, its word, the tier-change path, the path when the tier is the same, (address, word) around it that must match)
    (0x18141fc, 0x6b08013f, 0x1814204, 0x1814214,   # the start-up loop: cmp w9,w8
     ((0x18141f8, 0xb9435129), (0x1814200, 0x540000a0), (0x1814204, 0xd0005489), (0x1814208, 0xb9035128), (0x181420c, 0xf00054a8), (0x1814210, 0x39000513))),
     # ldr w9,[x9,#0x350] the stored tier; b.eq +0x18; adrp x9; str w8,[x9,#0x350]; adrp x8; strb w19,[x8,#1] (w19 = 1 in that loop)
    (0x18185d0, 0x6b08015f, 0x18185d8, 0x18185e8,   # the frame's task: cmp w10,w8
     ((0x18185cc, 0xb943512a), (0x18185d4, 0x540000a0), (0x18185d8, 0xb9035128), (0x18185dc, 0xf0005488), (0x18185e0, 0x52800029), (0x18185e4, 0x39000509))),
     # ldr w10,[x9,#0x350]; b.eq +0x14; str w8,[x9,#0x350]; adrp x8; mov w9,#1; strb w9,[x8,#1]
)
tier_stub_len = 12


def subw(rd, rn, imm): return 0x51000000 | imm << 10 | rn << 5 | rd   # sub wd,wn,#imm
def movw(rd, imm): return 0x52800000 | imm << 5 | rd                  # mov wd,#imm (movz)


def dlss_3x(ctx):
    for site, around in dlss_pick_sites:
        ctx.site(site, struct.pack('<I', dlss_pick_word).hex())
        for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        start = ctx.here()
        back = start + 4 * (dlss_stub_len - 1)
        ctx.emit(dlss_pick_word)                                                                 # ldp w9,w10,[x8,#8]    the game's: the pair's input size
        ctx.emit(ADRP(16, ctx.here(), ctx.state)); ctx.emit(0xb9400211 | (sw_dlss3x // 4) << 10)   # ldr w17,[x16,#0x308]  DM_FE_DLSS_3X
        ctx.emit(cbz(17, ctx.here(), back))                                                      # cbz w17,back          0: as shipped
        ctx.emit(subw(16, 9, dlss_in[0])); ctx.emit(cbz(16, ctx.here(), back, nz=True))            # input 960 wide
        ctx.emit(subw(16, 10, dlss_in[1])); ctx.emit(cbz(16, ctx.here(), back, nz=True))           # and 540 high
        ctx.emit(0x29404510)                                                                     # ldp w16,w17,[x8]      the pair's output size
        ctx.emit(subw(16, 16, dlss_out[0])); ctx.emit(cbz(16, ctx.here(), back, nz=True))          # 1920 wide
        ctx.emit(subw(17, 17, dlss_out[1])); ctx.emit(cbz(17, ctx.here(), back, nz=True))          # and 1080 high
        ctx.emit(movw(9, dlss_in3[0])); ctx.emit(movw(10, dlss_in3[1]))                          # the input 640x360
        assert ctx.here() == back, f'DLSS pick stub at main+{site:#x}: {(ctx.here() - start) // 4} words, not {dlss_stub_len - 1}'
        ctx.emit(B(ctx.here(), site + 4))                                                        # back
        ctx.put(site, [B(site, start)], f'DLSS pick: the pair 960x540 → 1920x1080 renders 640x360, ratio 3 (DM_FE_DLSS_3X, state +{sw_dlss3x:#x}; 0 = as shipped)')
    # The tier compares: a change of the switch counts as a change of the tier
    for cmp_site, cmp_word, changed, same, around in tier_sites:
        ctx.site(cmp_site, struct.pack('<I', cmp_word).hex())
        for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        start = ctx.here()
        ctx.emit(cmp_word)                                                   # cmp                  the game's
        ctx.emit(0x54000040)                                                 # b.eq .+8
        ctx.emit(B(ctx.here(), changed))                                     # b                    the tier changed: as shipped
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        ctx.emit(0xb9400211 | (sw_dlss3x // 4) << 10)                        # ldr w17,[x16,#0x308] the switch
        ctx.emit(0xb9400210 | (sw_dlss3x_seen // 4) << 10)                   # ldr w16,[x16,#0x30c] what the last pick saw
        ctx.emit(0x4a110210)                                                 # eor w16,w16,w17
        ctx.emit(cbz(16, ctx.here(), ctx.here() + 8, nz=True))               # cbnz w16,.+8
        ctx.emit(B(ctx.here(), same))                                        # b                    the same: as shipped
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        ctx.emit(0xb9000211 | (sw_dlss3x_seen // 4) << 10)                   # str w17,[x16,#0x30c]
        ctx.emit(B(ctx.here(), changed))                                     # b                    as at a tier change: the flag set, the pick this frame
        assert ctx.here() == start + 4 * tier_stub_len
        ctx.put(cmp_site, [B(cmp_site, start)], f'display buffer tier compare: a change of DM_FE_DLSS_3X (state +{sw_dlss3x:#x}) counts as a change, so the game picks its pair again')


def fe_stubs(ctx):
    if not getattr(ctx, 'state', 0):   # no switch page (patch_nso.py SW_WANT makes one for this build's main): nothing written, a red line
        print('[RED] the fixed steps, the cloth and the DLSS pick (DM_FE_FIXED_STEP, DM_FE_CLOTH_30HZ, DM_FE_DLSS_3X): no switch page in this module; left out'); return
    env = getattr(ctx, 'env', lambda *a: None)   # docs_patches.py's dry run has none
    env('DM_FE_FIXED_STEP', sw_fixed, 1, 1, 1)   # on by default (the test policy: efficiency and correctness on); 0 = as shipped
    env('DM_FE_CLOTH_30HZ', sw_cloth, 0, 1, 1)   # off by default until the Mac capture
    env('DM_FE_DLSS_3X', sw_dlss3x, 1, 1, 1)     # on: Balanced (the Mac run of 2026-11-29); Quality's preset line sets 0
    fixed_step(ctx); cloth_30hz(ctx); dlss_3x(ctx)


fe_stubs.switches = True   # its game switches need a switch page (patch_nso.py SW_WANT): this main has no frame step
STUBS = {fe_main: fe_stubs}   # v131072 main

BINDING = [
    {'what': "fixed 30 fps steps scaled by the frame target: PhysX's two scene steps, a shader time, the dither-alpha timer and the clock's fallback (DM_FE_FIXED_STEP)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "five mov / movk constants in the game's own systems, each with the instructions around it asserted; a fingerprint of each function would carry them to an update",
     'kept': 'one build (v131072) of a game that may not be updated; convert to function-matched sites when an update appears',
     'checked': "v131072 main: the five sites, the words around them and the target's int32 read (main+0x180eefc scvtf) by disassembly of main.elf (radare2, 2026-11-28); run on the Mac (2026-11-29): the synchronous PhysX step once a frame, 1/60 a call at 60 (1/30 with the switch at 0) and 1/30 at 30"},
    {'what': "the cloth step on 30 Hz frames only at a 60 or 120 target (DM_FE_CLOTH_30HZ, off by default)", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the cloth job's tail call and the main loop's frame counter at fixed addresses of one build",
     'kept': 'off: the Mac capture (2026-11-29) shows the cape hem jagged and noisy on consecutive frames with it at 60, worst at 640x360 into 1080p; one build (v131072)',
     'checked': "v131072 main: the job main+0xa6d430, its tail call and ret, the counter's increment at main+0x181419c by disassembly of main.elf (radare2, 2026-11-28); run on the Mac (2026-11-29): a cape on the first map, 8 consecutive frames at 60 with it off and on"},
    {'what': "the render-and-output pair 960x540 → 1920x1080 renders 640x360 (ratio 3 into the game's DLSS), and a change of the switch counts as a display tier change (DM_FE_DLSS_3X)", 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "the three copies of a pair's input size (ldp w9,w10,[x8,#8]) and the main loop's tier compare at fixed addresses of one build, each with the instructions around it asserted",
     'kept': 'one build (v131072) of a game that may not be updated; convert to function-matched sites when an update appears',
     'checked': "v131072 main: the three copies main+0x1818530, +0x1818820, +0x1818954 (the README named two), the pending-size stores after them, the two tier compares main+0x18141fc and +0x18185d0 and their flag stores by disassembly of main.elf (llvm-objdump, 2026-11-29); run on the Mac (M4 Max, handheld, the first map, 2026-11-29): `DLSS: MetalFX temporal scaler 640x360 → 1920x1080`, method 1, the interface whole, the switch alone and with the tier changes resizing each way"},
]
