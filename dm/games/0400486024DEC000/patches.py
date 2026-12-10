# The Legend of Zelda: Ocarina of Time (0400486024DEC000): the rewriter's patches of this game's own code. dm/tools/patch_nso.py loads every profile's patches.py;
# MATCH_FRAME_STEP as described there ("Registered patches"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct

from nso_asm import ADRP, B, LDP_POST, STP_PRE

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


# Crowd simulation throttlers (DM_OOT_CROWD, a live-switchable bitmask A/B experiment, off by default; state +0x2c0, decimal 0 or 1..63, refreshed ~1/s by dm_state_env_tick).
# Castle Town (Market_Child) loads dozens of Npc_Hylia_* actors (DisplayRadius=80m, CalcRadius=80m, IsAreaCullingDisable=true), driving BaseProcExecutor0/1 to ~248 ms/s and
# inflating dynamic draw calls from ~744 to ~2,665/frame (62.21 M replay instructions). Rather than hiding or popping out actors, these 7 stubs expose OOT's own built-in Owl /
# LODMgr (g_4c823a0, calc at main+0x3b54d30, child list at main+0x369b00) and LocalDepthShadowParam (main+0xadbe0) throttlers, keeping every actor 100% visible (zero pop-in) and
# keeping Link (Player) and active event/cutscene actors untouched:
#  - bit 0 (1): staggered 30 Hz CalcSkip + PhysicsSkip (CalcIntervalOnCalcSkipForce >= 2) at main+0x3b565f8 for mid/far crowd actors (w21 >= 2, mArea in 1..4) that already passed
#    LODMgr's (mStateFlags & 0x200000028f) == 0x80 gate (EnableCalcSkip=true, zero disable/player/event flags). AreaNear (mArea == 5, w21 == 1) and invalid (w21 == 0) stay 60 Hz
#    unless bit 5 is set. Uses the game's own (actor_id - frame_counter) % interval divider so half the crowd updates on even frames and half on odd frames, also triggering ClothSkip.
#  - bit 1 (2): Havok Cloth ClothSkipNearest cap (max 1 nearest slot per priority bucket instead of 6, across 3 buckets) at main+0x3b56a34 (main list, x25) and main+0x369d74
#    (child list, x21), ONLY for crowd actors passing (mStateFlags & 0x200000028f) == 0x80 with bit 38 (ClothSkipDisable) clear. Link's cloth is triple-protected (non-CalcSkip
#    gate, bit 38 ClothSkipDisable, and slot 0 nearest); skipped NPCs still receive ClothSkipRescue round-robin updates so garments never freeze solid.
#  - bit 2 (4): force LocalDepthShadowParam::IsHideShadowOnCalcSkip (offset +0x8f, default 0) to 1 at main+0xb0fa0 and main+0xb1218. With bit 4 off, this smoothly fades out
#    dynamic shadow-caster draws ONLY for actors that are already in CalcSkip (bit 4 of LODComponent+0xc4), off-camera (mViewState == 1), and unprotected (sub_ada80 == 0,
#    shadow_type != 8) -- zero on-screen visual change.
#  - bit 3 (8): raise the mid/far CalcSkip interval floor at main+0x3b565f8 from 2 (30 Hz) to 3 (20 Hz, 1-in-3 frames staggered by actor_id). AreaNear and Link stay 60 Hz
#    (or 30 Hz beyond 10 m when bit 5 is set; AreaNear never drops to 20 Hz).
#  - bit 4 (16): extend IsHideShadowOnCalcSkip smooth shadow fade-out (requires bit 2) at main+0xaf51c and main+0xafa78 to distant on-screen CalcSkipped actors (mArea in 1..3:
#    Far1/Far0/Mid1), keeping Near (5) and Mid0 (4) on-screen NPCs and Link with full dynamic shadows.
#  - bit 5 (32): extend staggered 30 Hz CalcSkip (interval = 2, never 20 Hz) at main+0x3b565f8 to distant AreaNear crowd actors (w21 == 1) whose mDistToCameraSq (w20, loaded at
#    main+0x3b56568 from [x25, #0x94]) exceeds 100.0f ((10.0 m)^2, IEEE-754 bits 0x42c80000, signed int compare w20 > 0x42c80000). All NPCs <= 10.0 m and AreaIn (w21 == 0) stay 60 Hz.
# Every stub executes the exact original load first, preserves x16/x17 via STP_PRE/LDP_POST, keeps NZCV untouched whenever its control bit is clear, and returns to a site where
# the immediately following instruction is a CMP that overwrites NZCV (0x3b565fc, 0x3b56a38, 0x369d78, 0xb0fa4, 0xb1220 after mov x27,x25, 0xaf520, 0xafa7c).
crowd_state = 0x2c0
crowd_calcskip_site, crowd_calcskip_back = 0x3b565f8, 0x3b565fc
crowd_calcskip_context = (
    (0x3b56568, 0xb9409734),            # ldr w20, [x25, #0x94]  LODComponent::mDistToCameraSq
    (0x3b565e4, 0xf9400f28),            # ldr x8, [x25, #0x18]
    (0x3b565ec, 0xf940a900),            # ldr x0, [x8, #0x150]
    (0x3b565f4, 0x9400082b),            # bl #0x3b586a0  (&CalcSkipParam->CalcIntervalOnCalcSkipForce)
    (crowd_calcskip_site, 0xb9400008),  # ldr w8, [x0]
    (crowd_calcskip_back, 0x7100091f),  # cmp w8, #2
    (0x3b56600, 0x5400054b),            # b.lt #0x3b566a8
)
crowd_cloth_sites = (
    (0x3b56a34, 0x3b56a38, 25, (
        (0x3b56a1c, 0x79418b28),        # ldrh w8, [x25, #0xc4]
        (0x3b56a20, 0x37200528),        # tbnz w8, #4, #0x3b56ac4
        (0x3b56a30, 0x9a9a3149),        # csel x9, x10, x26, lo
        (0x3b56a34, 0xb941792a),        # ldr w10, [x9, #0x178]   ClothSkipNearest count (main list)
        (0x3b56a38, 0x7100055f),        # cmp w10, #1
        (0x3b56a3c, 0x540003ab),        # b.lt #0x3b56ab0
    ), 'LODMgr::calc ClothSkipNearest count (main list)'),
    (0x369d74, 0x369d78, 21, (
        (0x369d58, 0x79418aa8),         # ldrh w8, [x21, #0xc4]
        (0x369d60, 0x9102c36a),         # add x10, x27, #0xb0
        (0x369d70, 0x9a8a3169),         # csel x9, x11, x10, lo
        (0x369d74, 0xb941792a),         # ldr w10, [x9, #0x178]   ClothSkipNearest count (child list)
        (0x369d78, 0x7100055f),         # cmp w10, #1
        (0x369d7c, 0x540000cb),         # b.lt #0x369d94
    ), 'LODMgr::calcLODList ClothSkipNearest count (child list)'),
)
crowd_shadow_hide_sites = (
    (0xb0fa0, 0xb0fa4, (
        (0xb0f98, 0xd63f0100),          # blr x8
        (0xb0f9c, 0xb5fffda0),          # cbnz x0, #0xb0f50
        (0xb0fa0, 0x39423e88),          # ldrb w8, [x20, #0x8f]   LocalDepthShadowParam::IsHideShadowOnCalcSkip
        (0xb0fa4, 0x7100051f),          # cmp w8, #1
        (0xb0fa8, 0x54fe6b01),          # b.ne #0xadd08
        (0xb0fb0, 0x17fff94a),          # b #0xaf4d8
    ), 'LocalDepthShadowParam::IsHideShadowOnCalcSkip (path 1)'),
    (0xb1218, 0xb121c, (
        (0xb120c, 0xd63f0100),          # blr x8
        (0xb1214, 0xb5fffd60),          # cbnz x0, #0xb11c0
        (0xb1218, 0x39423e88),          # ldrb w8, [x20, #0x8f]   LocalDepthShadowParam::IsHideShadowOnCalcSkip
        (0xb121c, 0xaa1903fb),          # mov x27, x25
        (0xb1220, 0x7100051f),          # cmp w8, #1
        (0xb1224, 0x54fe5e61),          # b.ne #0xaddf0
    ), 'LocalDepthShadowParam::IsHideShadowOnCalcSkip (path 2)'),
)
crowd_shadow_far_sites = (
    (0xaf51c, 0xaf520, (
        (0xaf504, 0x97fff95f),          # bl #0xada80
        (0xaf50c, 0x3942eaa8),          # ldrb w8, [x21, #0xba]
        (0xaf514, 0x79418aa8),          # ldrh w8, [x21, #0xc4]
        (0xaf518, 0x36205028),          # tbz w8, #4, #0xaff1c
        (0xaf51c, 0x3942d6a8),          # ldrb w8, [x21, #0xb5]   LODComponent::mViewState
        (0xaf520, 0x7100051f),          # cmp w8, #1
        (0xaf524, 0x54005001),          # b.ne #0xaff24
    ), 'shadow-on-CalcSkip mViewState check (path 1)'),
    (0xafa78, 0xafa7c, (
        (0xafa60, 0x97fff808),          # bl #0xada80
        (0xafa68, 0x3942eaa8),          # ldrb w8, [x21, #0xba]
        (0xafa70, 0x79418aa8),          # ldrh w8, [x21, #0xc4]
        (0xafa74, 0x36204548),          # tbz w8, #4, #0xb031c
        (0xafa78, 0x3942d6a8),          # ldrb w8, [x21, #0xb5]   LODComponent::mViewState
        (0xafa7c, 0x7100051f),          # cmp w8, #1
        (0xafa80, 0x54004521),          # b.ne #0xb0324
    ), 'shadow-on-CalcSkip mViewState check (path 2)'),
)


def find_crowd_throttlers(img, text_end, ro_off, data_off):
    """Build-ID-free structural locator for all seven DM_OOT_CROWD sites via dm/tools/phive_crowd.py."""
    import phive_crowd
    return phive_crowd.find_crowd_sites(img, text_end, ro_off, data_off)


def crowd_throttlers(ctx):
    if not getattr(ctx, 'state', 0):
        print('[RED] crowd throttlers (DM_OOT_CROWD): no frame step state page in this main (its frame-ratio function was not placed); left out'); return
    found = getattr(ctx, 'found', None)
    if isinstance(found, dict) and 'calcskip' in found and 'cloth_main' in found and 'shadow_hide' in found and 'shadow_far' in found:
        cs = found['calcskip']
        cs_site, cs_back, cs_orig = cs['site'], cs['back'], cs['orig_word']
        cs_dst, cs_zone, cs_dist = cs['regs']['dst'], cs['regs']['zone'], cs['regs'].get('dist')
        ctx.site(cs_site, struct.pack('<I', cs_orig).hex())
        cloth_specs = (
            (found['cloth_main']['site'], found['cloth_main']['back'], found['cloth_main']['orig_word'],
             found['cloth_main']['regs']['dst'], found['cloth_main']['regs']['lod'],
             found['cloth_main']['lod_state_flags_off'], 'LODMgr::calc ClothSkipNearest count (main list)'),
            (found['cloth_child']['site'], found['cloth_child']['back'], found['cloth_child']['orig_word'],
             found['cloth_child']['regs']['dst'], found['cloth_child']['regs']['lod'],
             found['cloth_child']['lod_state_flags_off'], 'LODMgr::calcLODList ClothSkipNearest count (child list)'),
        )
        for site, _, orig, _, _, _, _ in cloth_specs:
            ctx.site(site, struct.pack('<I', orig).hex())
        hide_specs = tuple(
            (h['site'], h['back'], h['orig_word'], h['regs']['dst'],
             f'LocalDepthShadowParam::IsHideShadowOnCalcSkip (path {i})')
            for i, h in enumerate(found['shadow_hide'], 1)
        )
        for site, _, orig, _, _ in hide_specs:
            ctx.site(site, struct.pack('<I', orig).hex())
        far_specs = tuple(
            (f['site'], f['back'], f['orig_word'], f['regs']['dst'], f['regs']['lod'], f['area_off'],
             f'shadow-on-CalcSkip mViewState check (path {i})')
            for i, f in enumerate(found['shadow_far'], 1)
        )
        for site, _, orig, _, _, _, _ in far_specs:
            ctx.site(site, struct.pack('<I', orig).hex())
    else:
        # Assert all 7 v131072 sites and their surrounding context words before emitting or patching anything.
        for at, w in crowd_calcskip_context: ctx.site(at, struct.pack('<I', w).hex())
        for _, _, _, around, _ in crowd_cloth_sites:
            for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        for _, _, around, _ in crowd_shadow_hide_sites:
            for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        for _, _, around, _ in crowd_shadow_far_sites:
            for at, w in around: ctx.site(at, struct.pack('<I', w).hex())
        cs_site, cs_back, cs_orig, cs_dst, cs_zone, cs_dist = crowd_calcskip_site, crowd_calcskip_back, 0xb9400008, 8, 21, 20
        cloth_specs = tuple((site, back, 0xb941792a, 10, lod_reg, 0xb8, what) for site, back, lod_reg, _, what in crowd_cloth_sites)
        hide_specs = tuple((site, back, 0x39423e88, 8, what) for site, back, _, what in crowd_shadow_hide_sites)
        far_specs = tuple((site, back, 0x3942d6a8, 8, 21, 0xb4, what) for site, back, _, what in crowd_shadow_far_sites)

    crowd_hi = 63 if cs_dist is not None else 31
    crowd_def = 55 if cs_dist is not None else 23
    getattr(ctx, 'env', lambda *a: None)('DM_OOT_CROWD', crowd_state, crowd_def, 1, crowd_hi)   # bitmask: default 55 (or 23 without dist_reg), 0 = stock, 1..63
    ldr_crowd = 0xb9400210 | ((crowd_state // 4) << 10)   # ldr w16, [x16, #0x2c0]
    ldr_crowd_w17 = 0xb9400211 | ((crowd_state // 4) << 10)   # ldr w17, [x16, #0x2c0]

    # 1. Staggered CalcSkip interval (bit 0 = 30 Hz mid/far; bit 3 = 20 Hz mid/far; bit 5 = 30 Hz AreaNear > 10.0 m when cs_dist is available).
    start = ctx.here()
    ctx.emit(cs_orig)                                      # ldr w<dst>, [x0]        (orig)
    ctx.emit(STP_PRE(16, 17, 31, -16))                     # stp x16, x17, [sp, #-16]!
    ctx.emit(ADRP(16, ctx.here(), ctx.state))
    if cs_dist is not None:
        for w in (ldr_crowd_w17,                           # ldr w17, [x16, #0x2c0]  DM_OOT_CROWD
                  0x34000251,                              # cbz w17, done (+18)     off: NZCV untouched
                  0x52800530,                              # mov w16, #0x29          bits 0 | 3 | 5
                  0x0a100230,                              # and w16, w17, w16
                  0x340001f0,                              # cbz w16, done (+15)     no calcskip bit set: NZCV untouched
                  0x7100081f | (cs_zone << 5),             # cmp w<zone>, #2         0=invalid, 1=AreaNear, >=2=Mid/Far
                  0x540000a3,                              # b.lo near (+5)
                  0x52800070,                              # mov w16, #3             tentative 20 Hz (bit 3)
                  0x37180131,                              # tbnz w17, #3, apply (+9)
                  0x36000151,                              # tbz w17, #0, done (+10) neither bit 0 nor 3 set
                  0x14000006,                              # b floor2 (+6)           bit 0: 30 Hz
                  0x34000100 | cs_zone,                    # near: cbz w<zone>, done (+8) zone == 0: always 60 Hz
                  0x362800f1,                              # tbz w17, #5, done (+7)  zone == 1 requires bit 5 (32)
                  0x52a85910,                              # movz w16, #0x42c8, lsl #16 (100.0f = (10.0 m)^2)
                  0x6b10001f | (cs_dist << 5),             # cmp w<dist>, w16        signed > 0x42c80000 iff float > 100.0f
                  0x5400008d,                              # b.le done (+4)          <= 10.0 m: keep 60 Hz
                  0x52800050,                              # floor2: mov w16, #2     30 Hz (never 20 Hz for AreaNear)
                  0x6b10001f | (cs_dst << 5),              # apply: cmp w<dst>, w16
                  0x1a80b200 | (cs_dst << 16) | cs_dst,    # csel w<dst>, w16, w<dst>, lt
                  LDP_POST(16, 17, 31, 16)):               # done: ldp x16, x17, [sp], #16
            ctx.emit(w)
        cs_why = (
            'LODMgr::calc CalcIntervalOnCalcSkipForce: state +0x2c0 (DM_OOT_CROWD) '
            'bit 0 = 2 (30 Hz) / bit 3 = 3 (20 Hz) for mid/far (zone >= 2), '
            'bit 5 = 2 (30 Hz) for AreaNear (zone == 1) with dist > 10 m; 0 = as shipped'
        )
    else:
        for w in (ldr_crowd,                               # ldr w16, [x16, #0x2c0]  DM_OOT_CROWD
                  0x34000170,                              # cbz w16, done (+11)     off: NZCV untouched
                  0x52800131,                              # mov w17, #9             bits 0 | 3
                  0x0a110211,                              # and w17, w16, w17
                  0x34000111,                              # cbz w17, done (+8)      neither bit set: NZCV untouched
                  0x7100081f | (cs_zone << 5),             # cmp w<zone>, #2         0=invalid, 1=AreaNear -> keep 60 Hz
                  0x540000c3,                              # b.lo done (+6)
                  0x52800051,                              # mov w17, #2             bit 0: 30 Hz (1-in-2)
                  0x36180050,                              # tbz w16, #3, +2
                  0x52800071,                              # mov w17, #3             bit 3: 20 Hz (1-in-3)
                  0x6b11001f | (cs_dst << 5),              # cmp w<dst>, w17
                  0x1a80b220 | (cs_dst << 16) | cs_dst,    # csel w<dst>, w17, w<dst>, lt
                  LDP_POST(16, 17, 31, 16)):               # done: ldp x16, x17, [sp], #16
            ctx.emit(w)
        cs_why = 'LODMgr::calc CalcIntervalOnCalcSkipForce: state +0x2c0 (DM_OOT_CROWD) bit 0 = 2 (30 Hz) / bit 3 = 3 (20 Hz) for mid/far crowd (w21 >= 2); 0 = as shipped'
    ctx.emit(B(ctx.here(), cs_back))
    ctx.put(cs_site, [B(cs_site, start)], cs_why)

    # 2. Crowd Havok Cloth ClothSkipNearest cap (bit 1: max 1 nearest slot per priority bucket for crowd actors; Link / bit 38 / non-CalcSkip untouched).
    for site, back, orig, dst, lod_reg, sf_off, what in cloth_specs:
        start = ctx.here()
        ctx.emit(orig)                                     # ldr w<dst>, [x<bucket>, #off] (orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))                 # stp x16, x17, [sp, #-16]!
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (ldr_crowd,                               # ldr w16, [x16, #0x2c0]  DM_OOT_CROWD
                  0x36080170,                              # tbz w16, #1, done (+11) bit 1 clear: NZCV untouched
                  0xf9400010 | ((sf_off // 8) << 10) | (lod_reg << 5),  # ldr x16, [x<lod>, #sf_off] LODComponent::mStateFlags
                  0xb7300130,                              # tbnz x16, #38, done (+9) bit 38 ClothSkipDisable: protected
                  0xb7280110,                              # tbnz x16, #37, done (+8) bit 37 disable: protected
                  0x528051f1,                              # mov w17, #0x28f
                  0x0a110211,                              # and w17, w16, w17
                  0x7102023f,                              # cmp w17, #0x80          only crowd actors (EnableCalcSkip, no disable flags)
                  0x54000081,                              # b.ne done (+4)          Link / event / cutscene: protected
                  0x52800031,                              # mov w17, #1
                  0x7100041f | (dst << 5),                 # cmp w<dst>, #1
                  0x1a80c220 | (dst << 16) | dst,          # csel w<dst>, w17, w<dst>, gt
                  LDP_POST(16, 17, 31, 16)):               # done: ldp x16, x17, [sp], #16
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(site, [B(site, start)],
                f'{what}: state +0x2c0 (DM_OOT_CROWD) bit 1 caps crowd nearest cloth slots to 1 (Link/protected untouched); 0 = as shipped')

    # 3. LocalDepthShadowParam::IsHideShadowOnCalcSkip = 1 (bit 2: smoothly fades shadows of off-camera CalcSkipped actors).
    for site, back, orig, dst, what in hide_specs:
        start = ctx.here()
        ctx.emit(orig)                                     # ldrb w<dst>, [x<param>, #off] (orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))                 # stp x16, x17, [sp, #-16]!
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (ldr_crowd,                               # ldr w16, [x16, #0x2c0]  DM_OOT_CROWD
                  0x36100050,                              # tbz w16, #2, done (+2)  bit 2 clear: NZCV untouched
                  0x52800020 | dst,                        # mov w<dst>, #1          IsHideShadowOnCalcSkip = 1
                  LDP_POST(16, 17, 31, 16)):               # done: ldp x16, x17, [sp], #16
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(site, [B(site, start)],
                f'{what}: state +0x2c0 (DM_OOT_CROWD) bit 2 forces 1 to smoothly fade off-camera CalcSkipped shadows; 0 = as shipped')

    # 4. Distant on-screen shadow fade on CalcSkip (bit 4, with bit 2: mArea in 1..3 treated as mViewState == 1; Near 5 and Mid0 4 keep shadows).
    for site, back, orig, dst, lod_reg, area_off, what in far_specs:
        start = ctx.here()
        ctx.emit(orig)                                     # ldrb w<dst>, [x<lod>, #vs_off] (orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))                 # stp x16, x17, [sp, #-16]!
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (ldr_crowd,                               # ldr w16, [x16, #0x2c0]  DM_OOT_CROWD
                  0x362000d0,                              # tbz w16, #4, done (+6)  bit 4 clear: NZCV untouched
                  0x39400011 | (area_off << 10) | (lod_reg << 5),  # ldrb w17, [x<lod>, #area_off] LODComponent::mArea
                  0x34000091,                              # cbz w17, done (+4)      invalid area 0: untouched
                  0x71000e3f,                              # cmp w17, #3
                  0x54000048,                              # b.hi done (+2)          Near (5) / Mid0 (4): keep shadow
                  0x52800020 | dst,                        # mov w<dst>, #1          fade out distant CalcSkipped shadow
                  LDP_POST(16, 17, 31, 16)):               # done: ldp x16, x17, [sp], #16
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(site, [B(site, start)],
                f'{what}: state +0x2c0 (DM_OOT_CROWD) bit 4 extends smooth CalcSkip shadow fade to distant on-screen areas (mArea <= 3); 0 = as shipped')


def v131072_stubs(ctx):
    water_substeps(ctx); present_nowait(ctx); ratio_carries(ctx); crowd_throttlers(ctx)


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
    (0x3a61ca0, 0x3a63fe8, 'sha256:8fdc87b6f5fa419220dd8f981d9e5c05dfb9bdc9acb8a8f35efad9dcdefae5cb', 'codec_dsp_3a61ca0_free'),
    (0x177140, 0x178f50, 'sha256:4920536646d809d04ae99d525a56512e49c9370a51525968a655dff3b6435965', 'actor_logic_177140_free'),
    (0x3729d10, 0x372a718, 'sha256:1602cb7a8d0b1f199ae38bb8d68b6cc12db96adf010d116b11bc026029d55a77', 'aal_dsp_3729d10_free'),
    (0x372a720, 0x372b0b4, 'sha256:9632742c2e650152d9927960936a82f6d7a4235d366be98af3202735c41d2e55', 'aal_dsp_372a720_free'),
    (0x20584e0, 0x2058e0c, 'sha256:7fb2e258532c8aaec997e360ddc19f0dbf6ff8f7c370ae8ca320ebb205ba6ec1', 'main_20584e0_x29_fp2sp'),
    (0x2297b80, 0x229816c, 'sha256:e222d82a74227517fab0d4cf1537de4d4ddb2d2f02dc007d28374929a17e2189', 'havok_crypto_2297b80_free'),
    (0x36c0860, 0x36c1620, 'sha256:b24feaa12c1131c885276ee2758a49d605662d78df95aeaaa9433e77a98bf460', 'aal_dsp_36c0860_free'),
    (0x1840ce0, 0x184101c, 'sha256:e3bd211e23398a0daf5a1a91ad575ed201231511ac1be2ce39d7d24a95ec863b', 'havok_1840ce0_free'),
    (0x6e2fe0, 0x6e3c2c, 'sha256:ff7601f0a77b6d69fef464b7618e3d8633a107da3f7cd298843bb7dcb33f2a98', 'main_6e2fe0_free'),
    (0x32c860, 0x32cea0, 'sha256:5821feace25946dae8d19f9816ea5240162466e2163c72488faa9a267afebbe1', 'main_32c860_free'),
    (0x3a5e150, 0x3a5f844, 'sha256:90ba7c795be849217efe86c01dae8b0125902d001e9eceff3e34237d4475ea1f', 'codec_dsp_3a5e150_free'),
    (0xf3080, 0xf3868, 'sha256:ddf33910aca83f4ba157575a3e0417345299dabc8064b31edf1c91b41c3b6ca9', 'zstd_f3080_free'),
    (0x2c2220, 0x2c2be8, 'sha256:a913229ef9f5dc27d4ca37c769c7afe3874176a01be71c0067c47bff71b32628', 'main_2c2220_free'),
    (0x1519300, 0x1519e0c, 'sha256:663cc5a8d9f65efccbfbb05268078ec36d3c5ca054a64a641b634b4dec962a40', 'main_1519300_x29_fp2sp'),
    (0x22e5600, 0x22e59d0, 'sha256:43a037a2a3de221fdf05ab5c37ff03d903e0a5f2ff54c01fad2f7d72a5934634', 'havok_crypto_22e5600_free'),
    (0x3a63ff0, 0x3a66e1c, 'sha256:df6976b5f85aa05b0cab305b3a1b6634a1de639f5599fc5e2573e6146dc18d0c', 'codec_dsp_3a63ff0_x29_fp2sp'),
    (0x15a56e0, 0x15a5998, 'sha256:ab2b4fdbc8996371034031f07d976c5e547bf2af5bc59d84a1b823404a19cf61', 'main_15a56e0_free'),
    (0x12d4d40, 0x12d5324, 'sha256:194ffa8a7a8a121889fbea901c9172495cf9a44158ff723f693e54618f3dad4d', 'main_12d4d40_free'),
    (0x21d3ee0, 0x21d4220, 'sha256:0dd51bba66942349f6ac43df986b77af90b022b75ddc192167e8e71858861db9', 'main_21d3ee0_free'),
    (0x2c3a60, 0x2c4354, 'sha256:0d86434961fc84021a5f074778a29ac8e03f396eb4917be4ac7ae09a41d11163', 'main_2c3a60_free'),
    (0x3885980, 0x3885cac, 'sha256:0b9921864e190eb2299cd7ebfb989b910c035f4405915becaccf074ae20c1486', 'main_3885980_free'),
    (0x3a95aa0, 0x3a95d58, 'sha256:ec09db91ab0a93a6dbfb18f7aa9eba5ec37af0b93658a5a06b96c19d450446d1', 'codec_dsp_3a95aa0_free'),
    (0x1a83840, 0x1a83bd8, 'sha256:be8933d3c61c1f0de33f5c0e9f9d9d1fd2c658de92b14c4a18277b72d1b4c9ed', 'havok_1a83840_free'),
    (0x21e02c0, 0x21e12d0, 'sha256:3649af76a79da85923d0684446d732f2d2aa0928a8cca628e33b62296571c236', 'main_21e02c0_free'),
    (0x3a5d150, 0x3a5db68, 'sha256:8866a39ad64b02205582c02711096e72326a4f75fca7130b734e2acdbdcb874a', 'codec_dsp_3a5d150_x29_fp2sp'),
    (0x83ee90, 0x83f2fc, 'sha256:9919f95ae023e59d67a7531f81b05925d262fc217bb19a70ee34599ee2a30ada', 'main_83ee90_free'),
    (0x726d00, 0x727628, 'sha256:5b1d1d06f57304a850a0a2a74e93fe9ebd0bd1e68f3133f155f779f44d90d8f6', 'main_726d00_free'),
    (0x12241c0, 0x1224ae8, 'sha256:7193e8e4b513edb9bd82ed4b0c5afdf4e637a6cea4aa30197c3a8dd79a978d9b', 'main_12241c0_free'),
    (0x3a6e790, 0x3a700f0, 'sha256:d78843b124030fa19c833853504211639482cac6727ccc7c52013b233da4e705', 'codec_dsp_3a6e790_x29_fp2sp'),
    (0x15c8ec0, 0x15c91c4, 'sha256:0fcb9d42a0e3e3f52b33be155738b8cb44ca0551ef798413aaf2c37a562f90c1', 'main_15c8ec0_free'),
    (0x15d14e0, 0x15d17e4, 'sha256:f38ce7728cf31486994b59ce7898d652fad8c7c27bbb6e40e91ec8f5041cab72', 'main_15d14e0_free'),
    (0x15d1960, 0x15d1c64, 'sha256:416af7b74834ee6f4381d7480e1bdf8650a24e2cdc50da8859e733c948178344', 'main_15d1960_free'),
    (0x165b320, 0x165bbd4, 'sha256:05433406e1754f9b7a14d68c873b212d1a828f3feb99c0d5ee8f27975cbd1e28', 'havok_165b320_free'),
    (0x3a6d540, 0x3a6e790, 'sha256:a5383a773a0925a9f21ce2d8a5a7b6cd1f3bce319d94cc1c1a1baff808a4c528', 'codec_dsp_3a6d540_x29_fp2sp'),
    (0x301e60, 0x3026a4, 'sha256:21c7e167e33ff842eede36e7511488bef13650d1dea0c13ba0e8c296ff786582', 'main_301e60_free'),
    (0x22e5220, 0x22e55f8, 'sha256:8f0a520b77d0fa8ce0e2fd28dd1afa26df64f48b9f30df3e7529dbd7f5865847', 'havok_crypto_22e5220_free'),
    (0x19ec6c0, 0x19ecf60, 'sha256:5c36c4f05e65536f47b24710b1db2cc13de0c50f17fe3172b2c53d4131cf31ac', 'havok_19ec6c0_free'),
    (0x408e00, 0x409508, 'sha256:3f72d6b4c7c253f9c9a11c3ef2a11177e0863d13532e4b7b920027ed766e63bb', 'main_408e00_free'),
    (0x9c86a0, 0x9c8dfc, 'sha256:9a9de55e4e374d17f87a2f04db4e99b1dc497a40d3dc61520582d76142a65d76', 'main_9c86a0_free'),
    (0x347a230, 0x347a480, 'sha256:c31d11bafc10a8dcbc5f27b7c7a46c6426f159e81c8254c14f966f64ba8c0e87', 'main_347a230_free'),
    (0x6e0060, 0x6e0ba8, 'sha256:de3ac4d6b64f85730a33f317be5a3b3efdd4bbc216bd7b1015fec7ca8f4dad30', 'main_6e0060_free'),
    (0x3a5f850, 0x3a611e8, 'sha256:f55243233981664b89a9178ae66595db69bcdab3ba952fb1a176ee72d6f5103e', 'codec_dsp_3a5f850_x29_fp2sp'),
    (0x7b8040, 0x7b82d0, 'sha256:84c2bdef15a9db8068125073c5fed77f815dbb991e83d267c076db982b2233b2', 'main_7b8040_free'),
    (0x1283f40, 0x128440c, 'sha256:f4499dc0a16cdcdafa47be8a61761fde353b192cdf523da42b4f3451b5f4e370', 'main_1283f40_free'),
    (0x1542100, 0x1542644, 'sha256:d688958e260f87798e144784f1ef2922865911db0480c25b012b61640588611f', 'main_1542100_free'),
    (0x165ebe0, 0x165f158, 'sha256:4b99fd377531e009cbffcd6045e771a01f6fe761cd6fd1430545a0f83f399468', 'havok_165ebe0_x29_fr'),
    (0x22a31c0, 0x22a359c, 'sha256:fd80d0d668ee8bda69f5227689b3f0d8f0a0866a90ea31416b444f54a7b69df4', 'havok_crypto_22a31c0_free'),
    (0x3ada0b0, 0x3ada870, 'sha256:3714dde414801fef9f88c31e2050dc61e56ffb1f52556464b3235f58b9df705a', 'main_3ada0b0_free'),
    (0x3ba2a30, 0x3ba3118, 'sha256:5b25d709021c5744bec82db03aedafced7673a1622612f82fa731259806ffa24', 'main_3ba2a30_free'),
    (0x1d40c0, 0x1d4490, 'sha256:b225bb4003ba1730a0bd34b266558ba31a8f119f0d37c5bd13c8036fc4d566eb', 'main_1d40c0_free'),
    (0x212bde0, 0x212c138, 'sha256:6fba60a3abb03b2b5c4580d41962a56df47c3cca3bf2acb0af0886c6c6380579', 'main_212bde0_free'),
    (0x22d4240, 0x22d4894, 'sha256:1ad57217bb7ae2d5a11511e18f81f23f75ff3d749d8479c847d0e7035b71e5fa', 'havok_crypto_22d4240_free'),
    (0x1778720, 0x1778874, 'sha256:6d049ffb5f3e52dfb7690fbdb7b4a1226a93ac7533e52a689daadd1af44a40a0', 'havok_1778720_free'),
    (0x1778fc0, 0x177912c, 'sha256:ca91823f4d484fa916164e4b42867f420d984793f0e08d0fa0bb3d2c3739cea4', 'havok_1778fc0_free'),
    (0x22a1b80, 0x22a262c, 'sha256:44c71504426d1b0ae4fbfe4765465979971f1c4b866dc23e531c24b6c51b66aa', 'havok_crypto_22a1b80_free'),
    (0x36c3080, 0x36c3940, 'sha256:77bd909edbbad6eb77125813e9d5694fe1d1800921c798b6f5d217368aad2245', 'aal_dsp_36c3080_free'),
    (0xf0860, 0xf1788, 'sha256:c6b299e85507c0a210e4941005b016171cf86a0d545b21bbcbc569bd7ee3e2de', 'zstd_f0860_free'),
    (0x14e1180, 0x14e13f0, 'sha256:7f588f0c52ccf0fc35074377bf6d5c1f55439b5c1f70f8cb1da4f133cab64810', 'main_14e1180_free'),
    (0x16034e0, 0x1603758, 'sha256:eed1173191e060229a82b5f9eb1567d47c4da913c7cd5dbbe5276c1936f49091', 'main_16034e0_free'),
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
    {'what': 'crowd CalcSkip interval, Havok Cloth ClothSkipNearest cap, and IsHideShadowOnCalcSkip shadow fade (a live-switchable bitmask, DM_OOT_CROWD, default 55 in Balanced, 63 in Battery Saver, 0 in Quality)', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "seven fixed sites in v131072 main (LODMgr::calc main+0x3b565f8 / +0x3b56a34, LODMgr::calcLODList main+0x369d74, and shadow update main+0xb0fa0 / +0xb1218 / +0xaf51c / +0xafa78) exposing the game's built-in CalcSkip interval, ClothSkip nearest-actor cap, and shadow fade for Castle Town crowd CPU/draw relief",
     'kept': 'on a build that may not be updated (v131072), six to seven words asserted around every site; structural locator dm/tools/phive_crowd.py (find_crowd_sites + emit_crowd_throttlers) is ready for any other build',
     'checked': 'v131072 main: all seven sites and their callers decompiled via zword and verified word-for-word against stock_main.elf (2026-12-09); dm/tools/phive_crowd.py structurally recovers all 7/7 sites with 0 hardcoded offsets and 0 false positives across 32 Switch 1 binaries (dm/tools/tests/test_w13_phive_havok_match.py); every stub executed on ARM64 via Unicorn 2.1.4 across off, single-bit, combined, and Link-protection cases (dm/tools/tests/test_w12_oot_crowd_stubs.py); verified on iPhone 18 Pro Max (U55M-749Q, 6,000 frames)'},
    {'what': 'x18 renamed to a free or scavenged register in hot v131072 main loops (zstd, aal audio DSP, Havok, and codec kernels; DM_X18_RENAME, on by default)', 'now': 'build', 'goal': 'game', 'purpose': 'power',
     'why': "61 verified loop-heavy functions of the v131072 main by offset and SHA-256 (2 existing + 59 top loops >= 25 loop x18 sites, 3,076 loop x18 sites total); the rewriter proves each one on the bytes it rewrites (including W12-1 tpidr_el0 and frame-record x29 scavenging)",
     'kept': 'a build that may not be updated (v131072); a function fingerprint (as MATCH_CUTS has) would carry the rows to another build',
     'checked': 'v131072 main: real patch_nso.py rewrite accepts all 61 rows with 0 refusals (main+0x690e80 still refused for stack arguments); main+0x3a61ca0 and Havok main+0x165ebe0 verified bit-exact via Unicorn 2.1.4 (dm/tools/tests/test_w12_x18_havok.py, 2026-12-09)'},
    {'what': 'dynamic resolution: full size, or a climb on the load measured at each level under the host\'s GPU headroom floor', 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "the game's own dynamic-resolution level function and update, found by their functions' fingerprints on any build that keeps both; switchable (DM_DYNAMIC_RESOLUTION)",
     'checked': 'v131072 main: one function with each fingerprint (the level function a leaf, x2..x11 / x16 / x17 / s0..s2 free), its callers, the update and the controller fields read by disassembly, the fields read in play (2026-11-08); the climb run natively against a model of the update and in play to full size (2026-11-09); the floor clamp run natively on a Mac (dm/gfx/tests t_drs_gpu, 2026-11-21)'},
]
