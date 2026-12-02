# The Legend of Zelda: Ocarina of Time (0400486024DEC000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py;
# MATCH_FRAME_STEP as described there ("Registered patches"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct

from nso_asm import ADRP, B

# The game's frame ratio. Once a frame the function at main+0x6e6be0 (v131072) divides its base rate (60.0, or 30.0 while bit 0 of [x21+0x24f] is set) by the int frame rate at
# [x21+0x2c8] (fdiv s8,s1,s0 at +0xe4) and hands the result to the time object (main+0x3b4e300: ratio at +0x10, 1 / ratio at +0x14, round(60 / ratio) at +0x1c), which the game
# steps by; the frame's own time never enters it, so a frame that takes two vsyncs at rate 60 plays at half speed. The stub gives the ratio the host's step instead: step × base / unit,
# the unit the ticks a second the host counts the step in (state +0x38: 120, written by the loader for this stub, so 2 / 3 / 4 ticks are 60 / 40 / 30 fps; 0, a page nothing wrote
# there, divides by 60: the division's value when the host keeps frames 60 / rate vsyncs), and counts the units stepped (+0x30). The ratio is a float, so 3 ticks (25 ms, 40 fps on a
# 120 Hz screen) are a ratio of 1.5 at base 60 and 0.75 at base 30 (upstream NXNative 5fc927d5e, PR #2840). Until the host has decided a step, and at fps_target 0, the division runs.
# s0 and x16 / x17 are free there (s0 is written again on every path before it is read; the function uses neither x16 nor x17); s1 keeps the base rate.
# x21 is right for both fields (main.elf, 2026-11-28): x21 = [[x0+0xa8]+0x20], loaded at +0x24, and the loads ldr s0,[x21,#0x2c8] (+0xb8) and ldrb w8,[x21,#0x24f] (+0xc0) set up
# the division; x19 holds x0 itself, whose flag word +0xd38 the ldclr just before the site (+0xdc) clears. The Zelda Ghidra study's note that the site uses x19 took that ldclr for them
# Lichii (a GPL emulator; only the fact was taken) found the division (its notes: main+0x6E6CC4, 60 / [x21+0x2C8])
frame_ratio = (   # after the ADRP of the state page into x16; the ADRP into x17 after the first 7 words (the add has read x17 then), a B back to the site + 4 after words 14 and 15
    0xb9400211,   # ldr w17,[x16]          target fps (0 = off)
    0x340001f1,   # cbz w17,orig (+15)
    0xb9402211,   # ldr w17,[x16,#0x20]    step
    0x340001b1,   # cbz w17,orig (+13)     not decided yet
    0x1e230220,   # ucvtf s0,w17
    0xf9401a10,   # ldr x16,[x16,#0x30]
    0x8b110210,   # add x16,x16,x17
    0xf9001a30,   # str x16,[x17,#0x30]    units stepped
    0x1e210808,   # fmul s8,s0,s1          step × base rate
    0xb9403a30,   # ldr w16,[x17,#0x38]    the step's ticks a second (0 = 60)
    0x35000050,   # cbnz w16,+2
    0x52800790,   # mov w16,#60
    0x1e230200,   # ucvtf s0,w16
    0x1e201908,   # fdiv s8,s8,s0          / the unit
    0x1e201828)   # orig: fdiv s8,s1,s0


def frame_step_at(ctx, at):
    here, emit, fs_site, fs_put, FS_STATE_OFF, base = ctx.here, ctx.emit, ctx.site, ctx.put, ctx.state, ctx.base
    site = base + at
    fs_site(site, '2818201e')   # fdiv s8,s1,s0
    start = here(); emit(ADRP(16, here(), FS_STATE_OFF))
    for w in frame_ratio[:7]: emit(w)
    emit(ADRP(17, here(), FS_STATE_OFF))
    for w in frame_ratio[7:14]: emit(w)
    emit(B(here(), site + 4))
    emit(frame_ratio[14]); emit(B(here(), site + 4))   # orig: fdiv s8,s1,s0; back
    fs_put(site, [B(site, start)], 'frame ratio: the host\'s step × base rate / its unit (state +0x38: 120 = ticks of 1/120 s, else 60) instead of base rate / the game\'s frame rate (state page target fps; 0 = the game\'s ratio)')
    ctx.capabilities.add('FRAME_STEP_120')   # takes its step in ticks of 1/120 s: the loader writes 120 at +0x38, and 40 fps (3 ticks) is offered
    dynamic_resolution(ctx)
# The division's place in each build's function: +0xe4 on v131072; +0x108 on v0 (1.0.0, main+0x6b5900, 0x9a8 bytes), whose function loads three more globals into x21, x23 and x24
# before it and saves x23 to x25 for them. The rest is the same: s1 the base rate, s0 written again on every path before it is read, neither x16 nor x17 used
def frame_step(ctx): frame_step_at(ctx, 0xe4)
def frame_step_v0(ctx): frame_step_at(ctx, 0x108)

# The game's dynamic resolution (game__gfx__DynamicResolutionParam: LoadThreshold, ReduceCounterMax, IncreaseCounterMax and a list of levels, each a ResolutionReduceScale and a
# Priority; on v131072 levels 0..9 at 0.75..0.333 of 2048x1152, 1536x864 to 683x384). Its update (main+0x805aa0) reads the frame's GPU load (about 0.2 ms a unit) into +0x8, subtracts
# its small model of the fixed costs and divides the rest by the square of the current scale: it takes the rest of the frame's cost to grow with the pixel count, as on the Switch 2
# its constants were tuned for. The level function (main+0x8065e0) adds that back times each level's scale squared and returns the best level under the threshold (+0x10, 83 = about
# 16.4 ms). On Apple GPUs this game's cost hardly depends on the resolution (mesh, compute and the upscaler's fixed 2048x1152 dominate): 683x384 cost 14.3 ms and 1536x864 14.7 ms on
# an M4 Pro, yet at 683x384 the extrapolation put 1536x864 at about 300 units against the 83 it allows, so the controller sat at its floor for good (game note, Dynamic resolution).
# The stub replaces the level function. With DM_DYNAMIC_RESOLUTION 0 (the default; state +0x40 0) it returns 0: full resolution. With 1 it climbs on what was measured at each
# level, with no model of how the cost grows: one level down when the load (+0x8) has been over the threshold for 8 calls in a row, and that level is marked as not fitting; one level
# up when the load fits and the level above was never measured, fitted when it was last measured, or was measured more than 600 calls (about 10 s) ago; else the current level
# (+0x174). Nothing is decided or recorded until a level has held 8 calls: the load is read a few frames late, so before that it may be the previous level's. The 8 calls over in a
# row keep a single slow frame, or the first frames at a new size (its render targets), from marking a level that fits (on the full library at level 1: one burst to 90 against loads
# of 77-80 at levels 2 and 1). The game's counters still pace the steps (down after ReduceCounterMax frames, up after IncreaseCounterMax); its level count (+0x1a0) is the floor.
# The memory is in the state page: +0x200 calls, +0x204 the last call's level, +0x208 calls at it, +0x20c calls over in a row, +0x210 the load measured at each level (16 floats),
# +0x250 the call it was measured at (0 = never). Every level it returns goes through a last clamp: it writes the game's level count at +0x294 and returns no level above the
# host's floor at +0x290 (hle_nvn.c drs_gpu_tick, nvn_drs_gpu.h: GPU headroom, DM_DRS_GPU_TARGET; 0 = no floor), at most the lowest level; the off path returns 0 before it. Run against a model of the update (a level moves after the stub asked 5 times up or 2 times down; the load two frames late): a load
# of 70 at every level climbs from the floor to full size in 9 steps, as does Ocarina's measured 72-80 with a spike every 37 frames and a burst after each change; a load that grows
# with the pixel count settles at the highest level that fits and tries the one above once per 600 calls; a scene that gets lighter climbs again, a heavier one steps down.
# The function is a leaf: x2..x11, x16, x17 and s0..s2 are free, w0 its only result (the original also stores its predicted cost at +0x18, which only it and the update's own
# decision read). The update's fingerprint is required too: +0x8 and +0x174 are its fields
drs_controller = (   # drs_stub.s, assembled with clang; x0 the controller, x16 the state page (the ADRP before it)
    0xb9404211, 0x35000071, 0x2a1f03e0, 0xd65f03c0,                                                   # off (state +0x40 0): level 0
    0xbd400800, 0xbd401001, 0xb9417402, 0xb941a003, 0x7100005f, 0x1a9fa042, 0x528001e9, 0x6b09005f,   # load, threshold, level (0..15), count
    0x1a89d042, 0xb9420204, 0x11000484, 0xb9020204, 0xb9420605, 0xb9420a06, 0x6b0200bf, 0x1a8617e6,   # calls + 1; calls at this level
    0xb9020602, 0xb9020a06, 0x35000046, 0xb9020e1f, 0x91084207, 0x91094208, 0x710020df, 0x5400040b,   # a new level: none over; under 8 calls: stay
    0x1e212000, 0x540001ad, 0xb9420e0b, 0x1100056b, 0xb9020e0b, 0x7100217f, 0x5400032b,               # over: under 8 in a row, stay
    0xbc2258e0, 0xb8225904, 0x51000469, 0x1100044a, 0x6b09015f, 0x1a89d140, 0x14000013,               # 8 in a row: record it, down one (to the floor)
    0xb9020e1f, 0xbc2258e0, 0xb8225904, 0x34000182, 0x51000449, 0xb869590a, 0x340000ea, 0x4b0a008a,   # fits: record it; at 0 stay; the level above's record
    0x7109615f, 0x54000088, 0xbc6958e2, 0x1e212040, 0x540000aa, 0x2a0903e0, 0x14000004,               # never, stale or fitting: up one
    0x2a1f03e0, 0x14000002, 0x2a0203e0,                                                               # 0; or stay
    0xb9029603, 0xb9429209, 0x5100046a, 0x6b0a013f, 0x1a8ad129, 0x6b09001f, 0x1a89a000, 0xd65f03c0)  # the count to +0x294; no level above the host's floor at +0x290 (to the lowest)
def dynamic_resolution(ctx):
    here, emit, fs_site, fs_put, FS_STATE_OFF = ctx.here, ctx.emit, ctx.site, ctx.put, ctx.state
    site = ctx.others.get('dynamic resolution')
    if site is None or ctx.others.get('dynamic resolution update') is None: return   # not both found in this build (a red line from the locator): the game's own dynamic resolution
    fs_site(site, '017c40bd')   # ldr s1,[x0,#0x7c]
    start = here(); emit(ADRP(16, here(), FS_STATE_OFF))
    for w in drs_controller: emit(w)
    fs_put(site, [B(site, start)], 'dynamic resolution level: 0 (full resolution), or with state +0x40 (DM_DYNAMIC_RESOLUTION) a climb on the load measured at each level')
    ctx.capabilities.add('DYNAMIC_RESOLUTION')

MATCH_FRAME_STEP = {'main': [
    {'name': 'frame ratio from the host\'s step', 'size': 0x9b4, 'fingerprints': ['6ae2aff5344d14568e4dbaf93455e2d8278384bf892ed6c6eca87fef98fbcd1d'], 'stub': frame_step,   # v131072 main+0x6e6be0
     'others': {'dynamic resolution': {'size': 0x294, 'fingerprints': ['7af6ceb0aedf8e0c17dc08ce17fcd6a7cba6d394a0d09e3b504c6d668dc418e7']},   # v131072 main+0x8065e0
                'dynamic resolution update': {'size': 0xb24, 'fingerprints': ['5a423697838976baf286cffa5e2ceef0d4e037abbcd9d371e90e9e702d61b3d4']}}},   # main+0x805aa0
    # Upstream NXNative's rule for v0 (50b9b6615, PR #3319), for players with 1.0.0; NX 18 has no v0 main, so it was not rewritten here (the v131072 rewrite is unchanged by it)
    # v0 (1.0.0): the same frame ratio and dynamic resolution, their data addresses moved (the level function's blocks laid out differently, the same fields and constants, a leaf,
    # called twice from the update; the update stores the load at +0x8 and keeps the level at +0x174). Without this the game's own dynamic resolution runs and drops the 3D views toward its floor (game note, Dynamic resolution)
    {'name': 'frame ratio from the host\'s step', 'size': 0x9a8, 'fingerprints': ['777177e79e876b03bb01e602619c9fbde6b80741d9a256fca0dddb3cabb760d8'], 'stub': frame_step_v0,   # v0 main+0x6b5900
     'others': {'dynamic resolution': {'size': 0x2a8, 'fingerprints': ['92b72f56e192953782067be61941ecccc148cdc86b5775cc568c3f999877d478']},   # v0 main+0x7e8920
                'dynamic resolution update': {'size': 0xb30, 'fingerprints': ['07ef7eb8ba36414cd381174d378c640288e3b82b81fe58ca230f5889556f933b']}}},   # v0 main+0x7e7de0
]}


# The water surface's substeps (MacNativeGames c13d32f2, Takagivegeta). The water simulation's dispatcher (main+0x472e0, v131072) truncates the frame ratio to an int (fcvtzs w9,s0
# at main+0x475f8) and multiplies the base substeps per 60 Hz frame (6, w8) by it (mul w8,w8,w9 at main+0x4760c). A ratio under 1 truncates to 0 and the loop at main+0x47618 skips
# the compute simulation, so the ripples froze in the ping-pong heightfields: above 60 fps, or at a fractional ratio (upstream's measured VFR ratio jitters around 1 at 60). The
# multiply goes to a stub that scales in float: round-to-nearest-even(w8 x s0), at least 1 when the product is positive, 0 when it is not (pause, a ratio of 0 or below, NaN).
# The host's ratio here is step x base / 60 (frame_step above), a whole number at base 60 up to NX 18's 60 fps (fps_max 60), where the stub gives what the game did; it differs at a
# fractional ratio (base 30 at one vsync: 3 substeps where the game ran none) and above 60. s16 and w9 are not read after the site, s0 is kept, and main+0x47614 (cmp w8,#1) sets
# the flags again. A STUBS entry of the v131072 main (no state page of its own: the frame step's pacing is unchanged), its words around the site asserted first
water_site, water_back = 0x4760c, 0x47610
water_context = ((0x475f4, 0xb9404e68),     # ldr w8,[x19,#0x4c]      base substeps (6)
                 (0x475f8, 0x1e380009),     # fcvtzs w9,s0            the ratio, truncated
                 (0x47604, 0xf946b37b),     # ldr x27,[x27,#0xd60]
                 (0x47608, 0xf9455718),     # ldr x24,[x24,#0xaa8]
                 (water_site, 0x1b097d08),  # mul w8,w8,w9            the site
                 (water_back, 0xb90037e8),  # str w8,[sp,#0x34]
                 (0x47614, 0x7100051f),     # cmp w8,#1               flags set again
                 (0x47618, 0x5400f94b))     # b.lt                    no substep: the loop skipped
water_stub = (0x1e220110,   # scvtf s16,w8
              0x1e200a10,   # fmul s16,s16,s0          base x ratio
              0x1e200208,   # fcvtns w8,s16            rounded to nearest, ties to even (NaN: 0)
              0x1e202208,   # fcmp s16,#0.0
              0x1a9fd7e9,   # cset w9,gt               1 when the product is positive
              0x6b09011f,   # cmp w8,w9
              0x1a89c108)   # csel w8,w8,w9,gt         at least that


def water_substeps(ctx):
    for at, w in water_context: ctx.site(at, struct.pack('<I', w).hex())
    start = ctx.here()
    for w in water_stub: ctx.emit(w)
    ctx.emit(B(ctx.here(), water_back))
    ctx.put(water_site, [B(water_site, start)], 'water surface: substeps = round(base x frame ratio), at least 1 when positive, instead of base x the ratio truncated (frozen ripples under a ratio of 1)')


# Present without waiting for the GPU (DM_OOT_PRESENT_NOWAIT, an A/B experiment, off by default; Zelda Ghidra study 2026-11-28, E9). The Presentation Thread's present (main+0x5702c0,
# 0x29c bytes, v131072) reads a gate byte of the framework object (ldrb w8,[x19,#0x228] at main+0x570478). At 1 it polls the frame's GPU event: nvnEventGetValue at main+0x57049c,
# then SleepThread(1 ms) at main+0x57051c and the value again until the GPU is done (the loop main+0x570500..+0x570538); only then does it present (the virtual call at main+0x5704b4)
# and signal the main thread's next frame (SignalEvent, main+0x5704dc). With the switch the stub reads the byte as 0, so the present goes ahead at once and the next frame's draw
# overlaps the GPU's work on this one: one more frame in flight (a frame more input latency), and a picture fault if the game reuses per-frame data the GPU still reads (the code
# that guards that reuse was not found). State +0x2a0 (u32, a game switch the stub declares with ctx.env: the loader writes DM_OOT_PRESENT_NOWAIT there, 0 or 1, 0 by default): 0 runs the original load. x16 / x17 are free
# there: the function never reads them (bl / blr calls are all that follow). The site is a branch target (main+0x570450, +0x570460): both land on the stub's branch
nowait_site, nowait_back, nowait_state = 0x570478, 0x57047c, 0x2a0
nowait_context = ((0x570474, 0x39032109),    # strb w9,[x8,#0xc8]
                  (nowait_site, 0x3948a268),  # ldrb w8,[x19,#0x228]   the site: the gate byte
                  (nowait_back, 0x7100051f),  # cmp w8,#1
                  (0x570480, 0x54000141),     # b.ne main+0x5704a8     no poll: to the present
                  (0x57049c, 0xd63f0100),     # blr x8                 nvnEventGetValue (GOT main+0x4c8e9f8)
                  (0x57051c, 0x94db4a31))     # bl SleepThread         the 1 ms poll
nowait_stub = (0xb942a211,   # ldr w17,[x16,#0x2a0]   DM_OOT_PRESENT_NOWAIT (0 = the game's gate)
               0x34000071,   # cbz w17,orig (+3)
               0x52800008)   # mov w8,#0              the gate read as 0: present at once


def present_nowait(ctx):
    # No state page (the frame step was not placed: a rewrite without DM_GAME, or its frame-ratio function not matched): the experiment is left out with a red line, and the rest of
    # the rewrite (the water stub, the spin gates) goes on as before it existed; with no switch declared the loader writes nothing at +0x2a0
    if not getattr(ctx, 'state', 0):
        print('[RED] present without the GPU wait (DM_OOT_PRESENT_NOWAIT): no frame step state page in this main (its frame-ratio function was not placed); left out'); return
    for at, w in nowait_context: ctx.site(at, struct.pack('<I', w).hex())
    getattr(ctx, 'env', lambda *a: None)('DM_OOT_PRESENT_NOWAIT', nowait_state, 0, 1, 1)   # the loader's ENV row (patch_nso.py ctx.env): 0 or 1, 0 by default
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
    for w in nowait_stub: ctx.emit(w)
    ctx.emit(B(ctx.here(), nowait_back))
    ctx.emit(0x3948a268); ctx.emit(B(ctx.here(), nowait_back))   # orig: ldrb w8,[x19,#0x228]; back
    ctx.put(nowait_site, [B(nowait_site, start)], 'Presentation Thread: its GPU-completion gate read as 0 with state +0x2a0 (DM_OOT_PRESENT_NOWAIT), so it presents without polling the frame\'s GPU event; 0 = the game\'s gate')


# Two readers of the frame ratio that truncate it (the time object's ratio, +0x10 of [[main+0x4c7e890]]; read for 40 fps, 2026-11-30, radare2 / capstone on main.elf, NX18-X2.0
# fps40-2026-11-30.md). At 60 and 30 fps the ratio is a whole number (1 or 2, and 2 or 3 on a paid-back frame), so truncating it lost nothing; at 40 fps it is 1.5 (2.5 paid back):
#  - the item pickup window's number count-up (function main+0xa67e50; LayoutMsg/PickUpWin_00, T_Num_00, mc_CountUpEnd): each frame the shown value moves toward the target by
#    (int)(ratio × n) (fcvtzs w12,s0 at main+0xa68300; n = max(1, |target − shown| / 50), so 1 below a gap of 100), up (main+0xa6830c) or down (main+0xa686b8): at 1.5 it moved 1 a
#    frame, 40 a second where 60 counts 60, and the window stays 1.5 times as long;
#  - a recorded input stream's tick counter near the Ocarina code (function main+0x32932b0; Ocarina, OcarinaCreationMgr): (unsigned)ratio is added each frame to a count of 60 Hz
#    ticks (fcvtzu w8,s0 at main+0x3293410) that entries' durations are compared with, so at 1.5 the replay ran at 2/3 of its tempo.
# Each conversion goes to a stub that carries the fraction in a state-page float of its own (+0x2b0 the count-up's, +0x2b4 the tick counter's): floor(carry + value), the rest kept,
# so 1.5 gives 1, 2, 1, 2 … and the count moves at real speed. At a whole value the carry stays exactly 0 and the result is the truncation's, so 60 and 30 fps are unchanged. Both
# functions read neither x16 / x17 nor s16 / s17; s0 is kept (the tick counter's passes it on to main+0x3294df0). The flags are set again after each site (cmp at main+0xa68304; the
# add at main+0x3293414 sets none). Without a frame step state page (no frame-ratio stub placed) both are left out: the ratio is then the game's own, a whole number at 30 and 60
ratio_carry = {   # site: (back, original word, state offset, the words around it asserted, what)
    0xa68300: (0xa68304, 0x1e38000c, 0x2b0, ((0xa682ec, 0xbd4011a0), (0xa682f8, 0x1e230181), (0xa682fc, 0x1e210800), (0xa68304, 0x6b09011f), (0xa6830c, 0x8b2cc169), (0xa686b8, 0xcb2cc169)),
               "item pickup window's count-up step (int)(frame ratio × n)"),
    0x3293410: (0x3293414, 0x1e390008, 0x2b4, ((0x329340c, 0xbd401100), (0x3293414, 0x0b080128), (0x3293418, 0xb8346a68), (0x329342c, 0x94000671)),
                "recorded input stream's 60 Hz tick count (unsigned)(frame ratio)"),
}


def ratio_carry_words(off, signed, reg):   # ldr s16,[x16,#off]; fadd s16,s16,s0; fcvtms / fcvtmu wR,s16; scvtf / ucvtf s17,wR; fsub s16,s16,s17; str s16,[x16,#off]
    imm = (off // 4) << 10
    return (0xbd400210 | imm, 0x1e202a10, (0x1e30020c if signed else 0x1e310208) & ~0x1f | reg, (0x1e220011 if signed else 0x1e230011) | reg << 5, 0x1e313a10, 0xbd000210 | imm)


def ratio_carries(ctx):
    if not getattr(ctx, 'state', 0):
        print('[RED] frame ratio carries (item pickup count-up, recorded input ticks): no frame step state page in this main; left out (exact at 30 and 60 fps without them)'); return
    for site, (back, orig, off, around, what) in ratio_carry.items():
        ctx.site(site, struct.pack('<I', orig).hex())
        for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        signed = orig == 0x1e38000c; reg = orig & 0x1f
        start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state))
        for w in ratio_carry_words(off, signed, reg): ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(site, [B(site, start)], f'{what}: floor of it plus the fraction carried in state +{off:#x}, instead of truncated (40 fps: a ratio of 1.5)')


def v131072_stubs(ctx):
    water_substeps(ctx); present_nowait(ctx); ratio_carries(ctx)


STUBS = {'e0f3ccfaf50065ae4ea01eb5aeb13b1a': v131072_stubs}   # v131072 main


# x18 rename (patch_nso.py "x18 rename", dm/tools/x18_rename.py; NX18-X2.0 recomp-feasibility-2026-11-29.md): these functions run as a copy with x18 renamed to a register they never
# touch, instead of a patch block per x18 use; DM_X18_RENAME=0 runs their x18 blocks. The rewrite log names the register and the proof (or the reason it refused).
# main+0xf02e0 is the zstd 1.3.x sequence decoder of the loading and decompression threads (ARes Loading, ParallelDecompThread): 12 x18 sites, the table entry it loads for
# every sequence, as x29 (it uses x19..x28 and never x29); renamed in place on the Mac it made the game's whole zstd decoder 1.45x faster, every output byte the same.
# main+0x370a5a0 is the hot loop of aal::LowPrioWorkerThread (an audio effect: 6 channels x 240 samples a call, ~200 calls a second): 84 x18 sites, as x20. Renamed it ran
# 12.6x faster on P-cores and 4.9x on E-cores, the same work (call counts and arguments equal on and off), every result the same on 200 real states replayed in place
# and 4,000 mutated ones (NX18-X2.0 x18-370a-check-2026-11-29.md); its x18 blocks sat on every sample's critical path.
# Not listed: main+0x690e80 (ModuleSystemWorker / BaseProcExecutor) uses x19..x29, so no register is free
X18_RENAME = {'e0f3ccfaf50065ae4ea01eb5aeb13b1a': [   # v131072 main
    (0xf02e0, 0xf0844, 'sha256:52dbb652fcd0a4a77e42dd215335a6d001ec2e6732f51b324738f5bfefe75632', 'zstd sequence decode'),
    (0x370a5a0, 0x370af28, 'sha256:44b09269f74a2c95b92f6a93debe7dd44a1da870af8a418c2a147f132785209c', 'aal::LowPrioWorkerThread loop'),
]}


BINDING = [
    {'what': 'frame ratio from the host\'s step', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's own frame-ratio division, found by its function's fingerprint on any build that keeps the function",
     'checked': 'v131072 main: one function with this fingerprint, the site and its free registers read by disassembly (2026-11-08); the stub in ticks of 1/120 s (state +0x38, upstream 5fc927d5e) run natively at 2 / 3 / 4 ticks and without a unit (test_frame_ratio_stub.py, 2026-11-30)'},
    {'what': 'frame ratio readers that truncate it (the item pickup window\'s count-up, a recorded input stream\'s tick counter): the fraction carried in the state page', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "two conversions at fixed sites in the v131072 main that only matter at a fractional ratio (40 fps); exact at 30 and 60, where the ratio is whole",
     'kept': 'a build that may not be updated (v131072), the words around each site asserted; convert with the frame step when a new build appears',
     'checked': 'v131072 main: both sites, their functions, the free x16 / x17 / s16 / s17 and every load of the time object\'s ratio read by disassembly of main.elf (radare2 and capstone, 2026-11-30); the stub words run natively (test_frame_ratio_stub.py)'},
    {'what': 'water surface substeps rounded from base × frame ratio instead of truncated (the water simulation dispatcher)', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's water dispatcher at a fixed site in the v131072 main, ported from MacNativeGames c13d32f2; it only matters at a fractional frame ratio or above 60 fps",
     'kept': 'one site in a build that may not be updated (v131072), eight words asserted around it; convert with the frame step when a new build appears'},
    {'what': 'present without waiting for the GPU: the Presentation Thread\'s GPU-completion gate read as 0 (an A/B experiment, DM_OOT_PRESENT_NOWAIT, off by default)', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's present function at a fixed site in the v131072 main (Zelda Ghidra study 2026-11-28, E9); a fingerprint of the present function would carry it to another build",
     'kept': 'an experiment on a build that may not be updated (v131072), six words asserted around the site; convert if it is ever turned on by default',
     'checked': 'v131072 main: the gate load, the poll loop, the SleepThread call and the free x16 / x17 read by disassembly of main.elf (radare2, 2026-11-28); the rewrite of the real main writes the site'},
    {'what': 'x18 renamed to a free register in the zstd sequence decoder and the audio worker loop (DM_X18_RENAME, on by default)', 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "two functions of the v131072 main by offset and SHA-256; the rewriter proves each one (a free register, no reference into it, every call and exit) on the bytes it rewrites",
     'kept': 'a build that may not be updated (v131072); a function fingerprint (as MATCH_CUTS has) would carry the rows to another build',
     'checked': 'v131072 main: the rewrite of the real main accepts both, the proof refuses main+0x690e80 (no free register); the copy of main+0xf02e0 run in place on 3,000 of the game\'s .zs files with the same output and x18 slot as the base rewrite; the 12 re-encoded words of main+0xf02e0 equal the feasibility test\'s, which llvm-objdump checked (2026-11-29)'},
    {'what': 'dynamic resolution: full size, or a climb on the load measured at each level under the host\'s GPU headroom floor', 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "the game's own dynamic-resolution level function and update, found by their functions' fingerprints on any build that keeps both; switchable (DM_DYNAMIC_RESOLUTION)",
     'checked': 'v131072 main: one function with each fingerprint (the level function a leaf, x2..x11 / x16 / x17 / s0..s2 free), its callers, the update and the controller fields read by disassembly, the fields read in play (2026-11-08); the climb run natively against a model of the update and in play to full size (2026-11-09); the floor clamp run natively on a Mac (dm/gfx/tests t_drs_gpu, 2026-11-21)'},
]
