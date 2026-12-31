#!/usr/bin/env python3
# Writes docs/agents/game-patches.md, the index of game-specific code: per game, the rewriter's patches of its builds (CUTS, OBS, FRAME_STEP and STUBS sites, X18_RENAME functions, MATCH_CUTS and CAPABILITIES of its
# dm/games/<id>/patches.py, with each patch's reason), the host's rows keyed by its build IDs (32-hex string literals in dm/host and dm/gfx), and each patch's binding (below); then the SDK
# cuts of dm/tools/sdk_patches.py by sdk build and the games that ship it, the SDK-wide function-matched rules, translator rules keyed by a shader's code hash, and the profile keys that switch
# host behaviour away from their default, with the games that set them. The gaps (patches bound tighter than they could be) are listed first: the work list. Frame-step sites are found by running each
# FRAME_STEP function against a recording context (no game files). Run it after changing a patch file, a build-keyed host table or a profile key; --check only reports whether the page is
# current (dm/tools/tests/test_docs.py runs it).
# Usage: docs_patches.py [--check]
import importlib.util, re, subprocess, sys, pathlib, types

REPO = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / 'dm/tools')); sys.path.insert(0, str(REPO / 'dm/games'))
import game   # noqa: E402

OUT = REPO / 'docs' / 'agents' / 'game-patches.md'
SDK = REPO / 'dm/tools/sdk_patches.py'
HOST = ['dm/host', 'dm/gfx', 'dm/ios']   # tracked files only: dm/host/gen and other build output are git-ignored
HOST_EXT = ('.c', '.m', '.mm', '.h', '.inc', '.swift')
# What a build-keyed host table does (the table's name in the source; a row of another table is listed under its own name)
TABLES = {'k_locks': 'engine frame limit set to fps_target', 'k_ue': "Unreal's allocator on a host malloc zone", 'k_nier_dr': 'frame interval and dynamic-resolution floor'}
# Profile keys that are not behaviour switches: per-game data or controls, not something the host does differently
NOT_SWITCHES = {'pad_layout', 'depth_mode', 'mem_used', 'sys_resource', 'app_cores', 'pso_mtl4'}   # pso_mtl4: retired, read and ignored (game.py): it changes nothing

# ---- Binding: what a patch's correctness is anchored to, from the loosest (GitHub issue #635). A patch is at its goal when its binding is the loosest it could have; the gap between the two
# is the work list. A patch file's BINDING is a list of {'what', 'now', 'goal', 'purpose', 'why'} with an optional 'blocked' (why the gap cannot close yet) or 'kept' (why it stays
# open on purpose: a decision, not an oversight), and an optional 'checked' (what was checked on game files, and when; without it the goal is a judgement); the host's build-keyed rows,
# translator rules and profile switches have their entries below, since they have no patch file. Every one must be classified: the page is not written otherwise. A bring-up need not guess
# the goal: a game's own build-bound patch may say goal 'unreviewed' (listed under Gaps, after the reviewed ones); nothing shared (sdk_patches.py, host rows, translator rules, switches) may
BINDINGS = {   # binding: (anchored to, found by, survives)
    'host': ('Horizon / NVN / Vulkan semantics', 'nothing in the binary', 'every game and update'),
    'sdk': ('Nintendo SDK code (the `sdk` module)', 'a symbol, or a fingerprint of a reviewed SDK implementation', 'any game shipping that implementation'),
    'engine': ('middleware code: Unreal, Unity, Snowdrop, KTGL, sead, PhysX', 'a registered name, a string, or a fingerprint per engine version', 'any game on that engine version'),
    'game': ("the game's own code, or its profile's data", 'a function fingerprint (`MATCH_CUTS`), or a profile key', "the game's updates that keep the function"),
    'build': ('fixed offsets', 'the NSO build ID', 'nothing: redone for every update'),
}
RANK = {b: i for i, b in enumerate(BINDINGS)}
PURPOSES = ('address space', 'memory', 'race', 'frame rate', 'power', 'rendering', 'shaders', 'runtime')
UNREVIEWED = 'unreviewed'   # a goal nobody has judged yet


def binding_error(e, own=False):   # what is wrong with a BINDING entry (own: in a game's own patches.py), or None
    if not isinstance(e, dict) or set(e) - {'what', 'now', 'goal', 'purpose', 'why', 'blocked', 'kept', 'checked'} or \
            not all(isinstance(e.get(k), str) and e[k] for k in ('what', 'now', 'goal', 'purpose', 'why')) or not all(isinstance(e[k], str) and e[k] for k in ('blocked', 'kept', 'checked') if k in e):
        return f'not {{what, now, goal, purpose, why[, blocked or kept][, checked]}} strings: {e!r}'
    if e['goal'] == UNREVIEWED:
        if not own or e['now'] != 'build': return f'{e["what"]}: only a game\'s own build-bound patch may leave its goal unreviewed'
        if 'blocked' in e or 'kept' in e: return f'{e["what"]}: an unreviewed goal has no gap to block or keep'
    elif e['now'] not in RANK or e['goal'] not in RANK: return f'{e["what"]}: bindings are {", ".join(BINDINGS)}'
    elif RANK[e['goal']] > RANK[e['now']]: return f'{e["what"]}: the goal {e["goal"]} is tighter than the binding now, {e["now"]}'
    if e['purpose'] not in PURPOSES: return f'{e["what"]}: purposes are {", ".join(PURPOSES)}'
    if ('blocked' in e or 'kept' in e) and e['now'] == e['goal']: return f'{e["what"]}: blocked and kept are reasons a gap stays open; this patch is at its goal'
    if 'blocked' in e and 'kept' in e: return f'{e["what"]}: a gap is blocked or kept, not both'
    return None


def same(e): return (e['what'], e['now'], e['goal'], e['purpose'])   # one patch, wherever it is listed (several games, or a cut and its host row)
def status(e):
    if e['goal'] == UNREVIEWED: return UNREVIEWED
    return 'at goal' if e['now'] == e['goal'] else f'blocked: {e["blocked"]}' if 'blocked' in e else f'kept: {e["kept"]}' if 'kept' in e else 'gap'
def checked(e): return f'checked: {e["checked"]}' if 'checked' in e else 'judgement'
def reason(e): return e["why"][:1].upper() + e["why"][1:]
def arrow(e): return f'`{e["now"]}`' if e['now'] == e['goal'] else f'`{e["now"]}` → {UNREVIEWED}' if e['goal'] == UNREVIEWED else f'`{e["now"]}` → `{e["goal"]}`'
def payoff(gap):   # the Gaps order: open gaps, then blocked, kept and unreviewed ones; in each, the most games reached first, then the farthest from the goal
    e, _, ids = gap
    group = 3 if e['goal'] == UNREVIEWED else 1 if 'blocked' in e else 2 if 'kept' in e else 0
    return group, -max(1, len(ids)), RANK.get(e['goal'], 0) - RANK[e['now']], e['what'].casefold()


# The host's build-keyed rows: (table, the start of the row's label ('' = any), main build ('' = any), entry); the first that fits classifies a row
HOST_BINDING = [
    ('', '', 'cd57b23fa4bbad65803d9788c01821ee', {'what': "Ultrawide's camera: the builds whose camera stubs read and acknowledge the host's ratio (loader.c)", 'now': 'build', 'goal': 'host', 'purpose': 'rendering',
     'why': "the fixups table's CAMERA_ASPECT could say it alone; the build check keeps an older rewrite or another build from being handed a ratio",
     'kept': 'only the builds whose camera stubs were checked publish the ratio', 'checked': 't_aspect (loader): key, build gate, Ultrawide and screen conditions, acknowledgement, bounds'}),
    ('', '', '277178b7dba1b6d4949a84778d4abc58', {'what': "Ultrawide's camera: the builds whose camera stubs read and acknowledge the host's ratio (loader.c)", 'now': 'build', 'goal': 'host', 'purpose': 'rendering',
     'why': "the fixups table's CAMERA_ASPECT could say it alone; the build check keeps an older rewrite or another build from being handed a ratio",
     'kept': 'only the builds whose camera stubs were checked publish the ratio', 'checked': 't_aspect (loader): key, build gate, Ultrawide and screen conditions, acknowledgement, bounds'}),
    ('k_locks', 'RE Engine', '', {'what': "RE Engine's frame limit at a fixed pointer", 'now': 'build', 'goal': 'engine', 'purpose': 'frame rate',
     'why': 'engine code other RE Engine games ship', 'blocked': 'Rise has not been verified with the engine matcher that finds Apollo Justice'}),
    ('k_locks', 'NLG', '', {'what': "Next Level Games' frame limiter target at a fixed address", 'now': 'build', 'goal': 'engine', 'purpose': 'frame rate',
     'why': "the studio's engine, which its other games ship", 'blocked': 'one game on that engine here'}),
    ('k_locks', 'Criterion', '', {'what': "Criterion's 60 fps mode, frame ticks and game step at fixed addresses", 'now': 'build', 'goal': 'engine', 'purpose': 'frame rate',
     'why': "the studio's engine, which its other games ship", 'blocked': 'one game on that engine here'}),
    ('k_locks', 'FIFA', '', {'what': "Frostbite's frame regulator at a fixed pointer", 'now': 'build', 'goal': 'engine', 'purpose': 'frame rate',
     'why': "engine code other Frostbite games ship (the simulation's own rate is already set by name)", 'blocked': 'one Frostbite game here'}),
    ('k_ue', '', 'feae83dc9e9fb34c77d0a62f1fa9ae9f', {'what': "UE3's GMalloc setup skipped, the host allocator in (hle_uemalloc.c)", 'now': 'build', 'goal': 'game', 'purpose': 'address space',
     'why': "UE3 inlines the allocator's constructor into the GMalloc setup and has its own vtable layout (25 slots, 32-bit sizes), so the Unreal 4/5 discovery does not apply"}),
    ('k_nier_dr', '', '', {'what': "NieR's frame interval and dynamic-resolution floor at fixed addresses", 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'checked': "both releases' mains, where these rows were found; the global main's sites mapped into ASTRAL CHAIN and Bayonetta 1-3 (2026-11-09)",
     'why': "the game's own display object; the Asian release's function is the global one's 0x13c0 further on, so the rewriter's function match could give the host both releases' "
            "addresses. No PlatinumGames sibling shares the code: none of its sites has an exact match in ASTRAL CHAIN or Bayonetta 1-3 (nso_fnmap, 2026-11-09)",
     'kept': "1.0.3 (v131072) is the newest update of both releases and likely their last: a function match would serve no other build; the rewriter would also need matched rules that write fixups and declare capabilities, a new mechanism (2026-11-09)"}),
]
# Translator rules keyed by one shader's code hash: (the start of the rule's comment, entry)
SHADER_BINDING = [
    ('Tears of the Kingdom 1.4.3 visibility counter', {'what': 'one vertex shader\'s visibility counter (VertexCounterLowering)', 'now': 'game', 'goal': 'host', 'purpose': 'shaders',
     'why': 'a general lowering of subgroup ballots in vertex shaders (subgroups of one invocation: ballots, votes, lane ids and counts, refusing shuffles that exchange '
            'data between lanes) would cover any shader that counts that way',
     'checked': 'the shader-build logs of the 51 game builds on the game drive: no shader failed to translate or compile, none mentions a subgroup operation (2026-11-09)',
     'kept': 'one shader in one game, already handled; a general lowering is a chain change (every game\'s shaders rebuilt) for no measured gain: revisit when a vertex shader '
             'with subgroup operations fails in another game'}),
]
# Profile switches: (key, the start of its value ('' = any), entry). A key is per-game data, so `game`; its goal is `host` where it is the semantics every game should get
DEFAULT_SOON = 'a default for every game after `regress.py check` on the games'
SWITCH_BINDING = [
    ('mem_39bit', '', {'what': "guest block kept below 2^39 on Mac", 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'why': "the game tags pointer bits 39 and above (`pointer & 0x7fffffffff`); macOS 27's VM layout cannot fit a 64 GB alias region below 2^39, so affected profiles opt into the largest alias region that fits there"}),
    ('render_cond', '', {'what': 'NVN conditional rendering', 'now': 'game', 'goal': 'host', 'purpose': 'rendering',
     'why': f'what the GPU does; off by default only because other games drew everything before: {DEFAULT_SOON}'}),
    ('heat_gpu_stretch', '', {'what': "the heat ladder's resolution rungs and the GPU clock rescue through the GPU time the game's own dynamic resolution reads, stretched",
     'now': 'game', 'goal': 'game', 'purpose': 'power',
     'why': "only a game whose dynamic resolution steers by the GPU time between its counter reports (agl's: the Mario Kart World family) lowers its resolution for it; "
            "in another game the stretch would change what else reads those times (Breath of the Wild's interval controller, Ocarina of Time's load reading), so never host-wide (NX18-X2.0 heat-ladder.md §6)"}),
    ('drs_gpu_scale', '', {'what': "the GPU headroom controller (a resolution floor while the GPU time per frame stays over 75% of the target's frame time, each step checked for a gain) through the game's live render scale lever: the stretched GPU time its dynamic resolution reads, or the +0x14 stubs' factor",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "needs a live lever (heat_gpu_stretch, or a patches.py with ctx.live_scale = 1); on in every game with one (Donkey Kong Bananza, Mario Kart World, Splatoon Raiders, Breath of the Wild, Tears of the Kingdom), off in Quality (DM_DRS_GPU_SCALE=0)"}),
    ('gpu_time_scale', '', {'what': "the GPU time between the game's counter reports read at a factor of its length (Donkey Kong Bananza: 0.6144, as before NVN2 timestamps were nanoseconds)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the owner's choice for one game after its iPhone run with true report times (60 fps 59% of the time against 83-93% before); every other game reads the GPU's true times"}),
    ('pass_lr_skip', '', {'what': "the engine's bind wrappers (main offset ranges of one main build) a render pass's call site is named past, up the guest's frame chain (Pokémon Pokopia's two KTGL layers, Fortune's Weave's gxc wrappers, Fast Fusion's FrameBuffer and gfx binds)",
     'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "which functions are wrappers is the engine's own, and an address range is one build's code, so the key names the main build and the host takes it for that main only; a diagnostic of the pass tags (DM_NVN_PASS_LR), it changes no picture (S2 Ghidra study 2026-11-28, E7)"}),
    ('alloc_retry_lr', '', {'what': "the return addresses of a game's allocator's retry sleeps after a failed allocation (one main build), each such sleep a red line at most once a second naming the heap (Monster Hunter Rise, Xenoblade Chronicles 3, Pokémon Pokopia)",
     'now': 'game', 'goal': 'game', 'purpose': 'memory',
     'why': "which sleeps are an allocator's retries is the engine's own, and a return address is one build's code, so the key names the main build and the host takes it for that main only; a diagnostic (DM_ALLOC_RETRY_LOG), it changes no timing (S1 Ghidra study 2026-11-29, C4)"}),
    ('alloc_wait_lr', '', {'what': "the return addresses of an allocator's sleeps on its own lock word (one main build), counted on the threads line (Xenoblade Chronicles 3's new / delete)",
     'now': 'game', 'goal': 'game', 'purpose': 'memory',
     'why': "the same as alloc_retry_lr: one build's return addresses; counted only, never a red line (S1 Ghidra study 2026-11-29, C4)"}),
    ('interval_floor', '', {'what': "the game's own interval controller's minimum raised to the host's floor after the ldp that loads it (one main build's site), so the 30 fps target and the heat / Low Power Mode hold make the game take its own 30 fps path (Super Mario Bros. Wonder – Nintendo Switch 2 Edition)",
     'now': 'game', 'goal': 'game', 'purpose': 'power',
     'why': "the game picks and steps by its own interval, so a present cap alone plays it in slow motion; the key names the main build and its original word, the rewriter asserts the word and refuses another form; other EPD sead GameFrameworkNx games can name their own ldp (Ghidra study 2026-11-28, E1)"}),
    # before pass_alternate: a row's key matches as a prefix (classify)
    ('pass_alternate_sites', '', {'what': "passes by the game's call site of their SetRenderTargets or its caller (return addresses in one main build), drawn every other frame like pass_alternate's shapes (Ocarina of Time: the callers in bloom, depth of field, skin blur, blur pyramid and SSAO)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "a return address is one build's code, so the key names the main build and the host takes it for that main only; which passes can wait a frame is the game's own; off until a preset sets DM_NVN_PASS_ALT_LR=1, none does until the pass tags (DM_NVN_PASS_LR) price each group (Zelda Ghidra study 2026-11-28, P5)"}),
    ('pass_alternate', '', {'what': "passes by shape (a size and formats, or any cube target of a format), drawn every other frame, keeping the previous frame's picture in between (Donkey Kong Bananza's 128x128 view and environment cube)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "a picture trade the owner chose for Balanced and Battery Saver (Quality turns it off with DM_NVN_PASS_ALT=0 and DM_NVN_CUBE_ALT=0); which pass can wait a frame is the game's own (NX18-X2.0 gpu-clock-collapse.md, bananza-alldata-analysis.md)"}),
    ('upscaler_bilinear', '', {'what': "the game's own upscaler, where MetalFX would draw it, drawn as a bilinear stretch instead (Donkey Kong Bananza)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "a picture trade the owner chose for Balanced and Battery Saver (Quality turns it off with DM_NVN_UP_BILINEAR=0); a softer picture is the game's own call (NX18-X2.0 bananza-alldata-analysis.md)"}),
    ('upscaler_rcas', '', {'what': "the game's own upscaler, where MetalFX would draw it, drawn as a single-pass HDR-safe 5-tap RCAS render pass instead of 4-pass MetalFX spatial scaling (Ocarina of Time, Mario Kart World, Star Fox)",
     'now': 'game', 'goal': 'game', 'purpose': 'power',
     'why': "replaces 4 GPU passes and ~45 MB/frame of RGBA16F scratch traffic with one sub-rectangle-clamped RCAS render pass in Balanced and Battery Saver (Quality turns it off with DM_NVN_UP_RCAS=0)"}),
    ('clock_kick', '', {'what': "a hold of the game at one present once the GPU clock is stuck low, so the GPU idles and iOS raises its clock (Donkey Kong Bananza: 120 ms)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the owner's choice after Bananza's run 13 (four kicks, then 60 fps to 13 minutes where earlier runs sat near 40); DM_CLOCK_KICK=0 turns it off (NX18-X2.0 gpu-clock-collapse.md)"}),
    ('fps_fixed_at_start', '', {'what': "the game's frame rate taken once at start, so no cap lowers it mid-game and the Low Power Mode row is left out (Catherine: Full Body)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "Catherine's 60 fps mode (upstream 8d44bd6ac) is chosen when it starts; a mid-game cap would play it at half speed; the owner's choice: it is light enough to run without the heat hold"}),
    ('cvar_file', '', {'what': "the game's own cvar file served with the profile's variables for the preset's set (cvar rows, DM_GAME_CVAR_SET; Star Fox's rom:/veclipse_build.cvar)",
     'now': 'game', 'goal': 'game', 'purpose': 'power',
     'why': "which variables a game reads, and which of them its presets trade, are the game's own; the serving (hle_fs.c game_cvar_mount) is host code any profile can name"}),
    ('present_repeat', '', {'what': "the display link presents on every tick, the last frame again when there is no new one (Donkey Kong Bananza, with its clock kick)",
     'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "Bananza's clock kick lifted the stuck GPU clock with it (run 13) and not without it (run 14); DM_PRESENT_REPEAT=0 turns it off (NX18-X2.0 gpu-clock-collapse.md)"}),
    ('pass_compute', '', {'what': "one-draw colour passes kept as render passes instead of compute dispatches of their shader pairs' kernels (pass_compute off)", 'now': 'game', 'goal': 'host', 'purpose': 'correctness',
     'why': "on for every game while each is tested with it (a render pass costs Apple GPUs a fixed 15-40 us; Breath of the Wild's Mac A/B: 145 -> 92 passes, GPU 10.9 -> 9.8 ms a frame); a game whose picture shows a fault sets off until the kernel path is fixed for it"}),
    ('draw_barriers', '', {'what': 'draw passes ordered by the game\'s own barriers', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate', 'why': f'what NVN specifies: {DEFAULT_SOON}'}),
    ('signal_events', '', {'what': 'GPU event signals end their command node (split; node, one Metal submission per node, is the default)', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'a fallback for a game that needs an event published as soon as the work before it completes; no game sets it: the key could go'}),
    ('mem_map_limit', '', {'what': 'MapPhysicalMemory limited to the application pool', 'now': 'game', 'goal': 'host', 'purpose': 'memory',
     'why': "Horizon's limit; off by default because Ace Attorney Investigations Collection maps a little more than its profile's 1 GB pool, which is the thing to fix"}),
    ('alloc_big_align', '', {'what': "StandardAllocator blocks of 64 KB and more aligned to 64 KB", 'now': 'game', 'goal': 'host', 'purpose': 'memory',
     'why': "the cause is a memory pool's GPU address, big-page aligned on hardware and the CPU address here: pool GPU addresses aligned as hardware does, or this alignment for every game"}),
    ('replay_rt', '', {'what': "a time-constraint policy for the NVN queue replay and encode threads, sized to their CPU time per frame", 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'what the host should give its own threads in every game if it holds the clock up without starving guest threads; per game (Ocarina of Time) in X1.0 only for the frozen release',
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone A/B on Ocarina of Time and a GPU-bound game with it'}),
    ('frame_wg', '', {'what': 'frame start and deadline told through an os_workgroup interval (AudioWorkIntervalCreate) joined by the acquiring and replay threads', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'off-label audio work interval that holds and recovers iPhone P-core clocks past CLPC dips without thermal or audio regressions on Ocarina of Time; per game until verified across other iOS titles',
     'blocked': 'needs iPhone A/B on other CPU- and GPU-bound titles before turning on for every game'}),
    ('replay_spares', '', {'what': 'spare command copies 4 -> 32 and spare pool tables 16 -> 64, the newest table dropped when all are in flight', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'free lists sized for a frame of many submissions, which costs a game of few nothing but up to about 36 MB held; per game (Ocarina of Time) in X1.0 only for the frozen release',
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone A/B on Ocarina of Time and a memory check on a game near its limit'}),
    ('depth_zero_copy', '', {'what': 'new single-sample Depth16 / Depth32F textures zeroed by copies from the zero buffer, not a clear pass', 'now': 'game', 'goal': 'host', 'purpose': 'memory',
     'why': "upstream's default for every game (NXNative 4cdd5577): a clear pass on a large depth attachment fails with a GPU out-of-memory error on an M3 Pro; per game (Ocarina of Time) only for the frozen release",
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone A/B on Ocarina of Time and regress.py on games with depth targets'}),
    ('depth_lazy', '', {'what': 'single-sample 2D Depth16 / Depth32F textures of 64 MB or more made placement sparse, their tiles mapped and zeroed only where the GPU writes', 'now': 'game', 'goal': 'host', 'purpose': 'memory',
     'why': "game-agnostic in itself: a large depth texture the game draws into only in part, or only samples while it holds its zeros, takes memory only where it is drawn, and one it clears whole to a non-zero depth is made a normal texture at that clear (Ocarina of Time's save load); a key so a game can have it by default on the Mac once an A/B says so",
     'blocked': 'on by default on the iPhone and iPad since the X2.0 test round; no game sets it for the Mac: a Mac A/B on a game with large shadow maps first'}),
    ('pool_ids_8k', '', {'what': "a pool table's lists of IDs to take again hold 8,192 instead of 1,024, past which a change builds the table whole", 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': "upstream's limit for every game (NXNative 034e91a8): one patch takes 8,192 IDs, and with 1,024 a table was built whole at nearly every submission while Ocarina of Time streamed an area behind its menu; per game (Ocarina of Time) only for the frozen release",
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone log of Ocarina of Time that reaches the old limit and regress.py on games with large pools'}),
    ('ghost_table', '', {'what': 'the finalized-texture table holds up to 4,096 instead of 512', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'a table sized to what a game replays of its finalized textures; a larger one for every game holds more of those textures alive, so the size stays per game until a memory check on games near their limit',
     'blocked': 'an iPhone A/B on Ocarina of Time first, then a memory check of a larger default on games near their limit'}),
    ('upload_slots', '', {'what': 'upload batches rotate over 8 slots instead of 3', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "a game that makes about 20 new textures a frame in several batches (Breath of the Wild) waited about 6 ms a frame for a slot while the GPU idled with 3 (MacNativeGames 6ecb27c1, a Mac); a game that makes few uploads gains nothing (Tears of the Kingdom did not) and its slots would only hold more staging, so it stays per game; NX 18's own iPhone A/B (DM_NVN_WAITS=1, DM_NVN_UP_SLOTS=3 against the profile) is still to come"}),
    ('yield_storm', '', {'what': 'a yield storm (a tight run of yields past 500 µs with no other work) sleeps the yielding worker up to 50 µs instead of only being counted', 'now': 'game', 'goal': 'host', 'purpose': 'power',
     'why': 'cuts the CPU a game burns spinning on yields once its clock drops; per game (Ocarina of Time, test 3 on battery) in X1.0 only for the frozen release',
     'blocked': 'iPhone runs on battery of other games that spin on yields, then a default for every game'}),
    ('movie_restart', '', {'what': 'a VideoToolbox movie session iOS invalidated in the background restarted at the next key frame', 'now': 'game', 'goal': 'host', 'purpose': 'runtime',
     'why': 'what every game with VideoToolbox movies should get: it acts only on kVTInvalidSessionErr, where the decoder failed every later picture before; per game (Ocarina of Time) in X1.0 only for the frozen release',
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after a device run of a game with H.264 movies'}),
    ('vconv_range', '', {'what': 'CPU vertex conversion over the vertices a draw reads', 'now': 'game', 'goal': 'host', 'purpose': 'power',
     'why': f'the same vertices as the whole range, for less work; DM_NVN_VCONV_CHECK checks it: {DEFAULT_SOON}'}),
    ('tex_flush_upload', '', {'what': 'CPU-written textures uploaded after a flush', 'now': 'game', 'goal': 'host', 'purpose': 'rendering',
     'why': 'unified memory semantics; off by default because a flushed range could cover an image a shader writes: tracking GPU writes would make it safe for every game'}),
    ('tex_dirty_upload', '', {'what': 'CPU-written textures uploaded without a flush', 'now': 'game', 'goal': 'host', 'purpose': 'rendering',
     'why': 'as tex_flush_upload, for pools the CPU writes without a flush'}),
    ('invalidate_wait', '', {'what': 'InvalidateMappedRange waits for overlapping queued GPU writes', 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': 'in NVN InvalidateMappedRange is a non-blocking CPU cache invalidate; waiting globally stalls games that invalidate GPU-written ranges inside graphics submissions (Tears of the Kingdom #4146, Ocarina of Time), so the wait is opt-in for games whose unsynchronized readbacks race nq_worker translation (Donkey Kong Bananza #4049)'}),
    ('tex_dyn_slots', '', {'what': "buffer-texture handles indexed through c2's tables", 'now': 'game', 'goal': 'host', 'purpose': 'shaders',
     'why': "right only where the handle comes from c2's tables: the translator could prove that per shader"}),
    ('feedback_snap', '', {'what': 'draws that sample their own colour attachment read a snapshot', 'now': 'game', 'goal': 'host', 'purpose': 'rendering',
     'why': 'the replay could find such draws itself, at the cost of a pass split each'}),
    ('enc_thread', '', {'what': 'Metal encoding on its own thread on the Mac', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': f'what iOS does for every game: {DEFAULT_SOON}'}),
    ('present_trim', '', {'what': "a frame standing in the display link's queue dropped after K ticks", 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': "what the display link should do for any game whose frames land two to a refresh: on iOS the host's default for every game without the key (60 ticks) since seven games measured "
            'with it on an iPhone (Ocarina of Time, 13 Sentinels, Mario Kart 8 Deluxe, NieR:Automata, Persona 4 Golden, Persona 5 Royal, Super Mario Odyssey) all improved; on the Mac still the game\'s, '
            "so the six profiles that set 60 keep it, with each game's measurement",
     'blocked': 'no game has been run on the Mac with it'}),
    ('present_snap', '', {'what': 'present snapshots', 'now': 'game', 'goal': 'host', 'purpose': 'rendering', 'why': f'a setting the game was tested with: {DEFAULT_SOON}'}),
    ('screen_aspect', '', {'what': 'a picture of a taller screen\'s own shape (DM_SCREEN_ASPECT)', 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "the output size is the host's, but the stubs that follow it (projections, layout panes, screen copies) are this build's code"}),
    ('game_env', 'DOTNET_GCRegionRange=', {'what': ".NET's garbage-collector region range", 'now': 'game', 'goal': 'game', 'purpose': 'address space', 'why': "measured for the game's regions"}),
    ('game_args', '+set r_swapInterval ', {'what': 'native id Tech gameplay rate', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': 'the profile selects the swap interval and adaptive tick ceiling by engine console variable name across builds'}),
    ('game_args', '-setvar r_rhirenderfamily nvn', {'what': 'KEX renderer selection', 'now': 'game', 'goal': 'host', 'purpose': 'rendering',
     'why': "the game's NVN renderer runs the level geometry shader that the host's Vulkan layer cannot translate",
     'checked': 'PowerSlave Exhumed 1.0.1624 on Mac, same Tomb entrance with Vulkan and NVN (2026-12-18)',
     'kept': 'KEX ships both renderers. The NVN path already supports the triangle culling and vertex transforms that would need a new Vulkan geometry path'}),
    ('game_args', '-SwitchVirtualAddressSpaceSize=', {'what': "Unreal's engine address space", 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'why': 'the profile uses the Unreal startup option to leave room for later reservations measured for this game in the smaller alias layout'}),
    ('game_args', '-nothreadtimeout', {'what': "Unreal's thread watchdog disabled", 'now': 'game', 'goal': 'game', 'purpose': 'runtime',
     'why': "this game's startup sequence can exceed the heartbeat deadline while loading continues"}),
    ('stdalloc_cap', '', {'what': "StandardAllocator's address space", 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'why': "what the regions after it need, measured by the NSP script's region check; the host's cap is the default"}),
    ('tex_copy_staging', '', {'what': "the bytes of one verified CPU staging upload call site taken when the copy is recorded", 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "names one game build's upload routine by its return address; NVN also copies from buffers the GPU writes, which must be read in command order"}),
    ('shader_key_skip', '', {'what': 'control-section bytes left out of shader keys', 'now': 'game', 'goal': 'game', 'purpose': 'shaders',
     'why': "the engine shares one control section among shaders; leaving GLSLC's compile information out of every game's keys would change every shader key"}),
    ('ue_texture_pool', '', {'what': "Unreal's texture streaming pool", 'now': 'game', 'goal': 'game', 'purpose': 'memory', 'why': "the game's own budget, raised to its Windows value"}),
    ('ue_fence_block_ms', '', {'what': "Unreal's render fence wait passes (g.TimeToBlockOnRenderFence)", 'now': 'game', 'goal': 'game', 'purpose': 'power', 'why': "the engine's own wait slice, found by its registered name, longer so fewer passes time out"}),
    ('snowdrop_pools', '', {'what': "Snowdrop's three page pools' address ranges", 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'why': "the rewriter finds the allocator in any build (snowdrop_pools.py); the sizes are measured against each game's regions, and the cause, an iPhone's address space, is a platform limit"}),
    ('present_interval_choice', '', {'what': 'the launcher offers Frame rate 30 / 60 (DM_PRESENT_INTERVAL game / display)', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "offered only for a game whose logic runs on its own clock, checked at both rates"}),   # before present_interval: classify matches a key by its start
    ('present_interval', '', {'what': 'one frame per display tick', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate', 'why': 'right only for games whose logic does not count frames'}),
    ('fps_hold_backoff', '', {'what': "a short burst on the CPU side at hold 1 paid back without a step up", 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'what any game under the frame step whose bursts are on the CPU side should get: the GPU-bound back-off is unchanged; per game (Ocarina of Time) in X1.0 only for the frozen release',
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone A/B on Ocarina of Time and a run of Breath of the Wild or Tears of the Kingdom with it'}),   # before fps_hold: classify matches a key by its start
    ('fps_resume', '', {'what': 'the frame across a stay in the background on time and owing nothing, the 30 after it not stepping the hold up', 'now': 'game', 'goal': 'host', 'purpose': 'frame rate',
     'why': 'what every game under the frame step should get: the guest clock is frozen while the app is away, so the stay is no time the game lost; per game (Ocarina of Time) in X1.0 only for the frozen release',
     'blocked': 'X1.0 is frozen: the default for every game is X2.0 work, after an iPhone A/B with a trip out of the app'}),
    ('fps_40', '', {'what': 'the game checked at 40 fps: the heat ladder\'s 40 fps rung and DM_FPS_40', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "only for a game whose frame step stub counts ticks of 1/120 s and whose speed holds at a ratio of 1.5 (Ocarina of Time: FRAME_STEP_120)"}),
    ('fps_hold', '', {'what': 'no frame held past the cap', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate', 'why': "the game's pacing"}),
    ('clock_poll', '', {'what': 'gate dm_clock_poll tight-loop back-off', 'now': 'game', 'goal': 'game', 'purpose': 'timing', 'why': 'avoids tight-loop CPU spin on games that poll the clock (Transistor)'}),
    ('fps_target', '', {'what': 'frame rate target', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate', 'why': 'a choice per game'}),
    ('fps_max', '', {'what': 'a frame rate of 120 allowed (fps_target and the launcher\'s Frame rate)', 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "only for a game checked at that speed: its logic must keep time at 120 frames a second (hle_nvn.c fps_high)"}),
    ('aspect_ui_prefixes', '', {'what': "Ultrawide's camera: the vertex shaders that draw the HUD onto a floating-point final picture, squeezed so Stretch gives it back its shape", 'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "the game's own HUD shaders, named by their keys; a packed final picture (Breath of the Wild's) needs no list",
     'checked': "12 of the 13 keys are in this game's shader map; ComicBit/nxnative's Mac play (the opening cave); not run in NX 18"}),
    ('ultrawide_cost', '', {'what': "the launcher's Ultrawide row says an Ultrawide mod drops the game below 60 fps on an iPhone", 'now': 'game', 'goal': 'game', 'purpose': 'frame rate',
     'why': "a measurement of the game with its mod on a device: the same route with and without it"}),
    ('ue_fps_cvar', '', {'what': "the game's own Unreal frame-limit variable", 'now': 'game', 'goal': 'game', 'purpose': 'frame rate', 'why': "the game's own variable, which its settings apply to t.MaxFPS; the rewriter finds it by name (ue_cvar.py)"}),
    ('perf_mode', '', {'what': 'Boost whatever the operation mode', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': 'a combination a Switch 1 never reports: a choice per game'}),
    ('sw2_mode', '', {'what': 'report Switch 2 (nn::pl::IsRunningOnOunce = true) by default for Switch 1 games with Switch 2 enhancement updates (DM_GAME_SW2_MODE, hle_sdk16.c)',
     'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': 'opt-in per game: other Switch 1 games taking Switch 2 branches may require Switch 2 SDK functions or upgrade packs the host lacks; DM_SW2_MODE=0 / =1 overrides'}),
    ('launch_param', '', {'what': 'the launch parameter its launcher program passes', 'now': 'game', 'goal': 'game', 'purpose': 'runtime',
     'why': "what another program of the application hands over with oe::ExecuteProgram, for one run alone"}),
    ('programs', '', {'what': 'the other programs of a game of several programs', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': 'which programs a game has that this host can run: a fact of its files, the profiles that exist for them'}),
    ('program_of', '', {'what': 'the first program of the game this one belongs to', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': 'as programs'}),
    ('jit_key_data', '', {'what': 'the bytes of a nn::jit request that make the request', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': "the layout of the game's own request struct, for the image an iPhone serves"}),
    ('jit_route', '', {'what': 'a route for the nn::jit capture', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': "the game's own menus, for the image an iPhone serves"}),
    ('jit_out_code', '', {'what': 'where a nn::jit output lists the code it made', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': "the layout of the game's own output buffer, for the image an iPhone serves"}),
    ('op_mode', '', {'what': 'the operation mode at start', 'now': 'game', 'goal': 'game', 'purpose': 'runtime', 'why': "the game's controls (handheld: the touch screen instead of a gyro pointer)"}),
    ('vi_bufmax', '', {'what': "the display buffer tier the host answers, capped per mode (a profile's Balanced; Fire Emblem Fortune's Weave's Battery Saver sets DM_VI_BUFMAX=720 instead: it renders 640x360 and its DLSS outputs 1280x720)",
     'now': 'game', 'goal': 'game', 'purpose': 'power',
     'why': "a picture trade for a game that sizes its frame from the answer (s2-ghidra-2026-11-28.md P1); no profile sets it since Fortune's Weave's Balanced became 640x360 into 1920x1080 (DM_FE_DLSS_3X, 2026-11-29)"}),
    ('present_upscale', '', {'what': "the present's Upscaling by default, MetalFX's spatial scaler where the picture is shown larger than the game renders it (Fire Emblem Fortune's Weave's Balanced: its 1920x1080 picture to the screen)",
     'now': 'game', 'goal': 'game', 'purpose': 'rendering',
     'why': "the launcher's Upscaling defaults to it, so it is the game's Balanced; it pays where the picture is shown larger than the game draws it, not for every game"}),
]


def classify(table, *keys):   # the entry of the first row whose keys each match (equal, or a prefix of the value, or '' for any)
    for r in table:
        if all(k == '' or (v or '').startswith(k) for k, v in zip(r[:-1], keys)): return r[-1]
    return None


def rel(p): return p.relative_to(REPO).as_posix()
def link(p, line=None): return f'[{p.name}{f":{line}" if line else ""}](../../{rel(p)}{f"#L{line}" if line else ""})'
def short(bid): return f'`{bid[:8]}…`'
def lineno(text, needle): i = text.find(needle); return text.count('\n', 0, i) + 1 if i >= 0 else None


def load(path, n):
    spec = importlib.util.spec_from_file_location(f'patches_doc_{n}', path)
    if spec is None or spec.loader is None: raise ImportError(f'cannot load {path}')
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    return m


def games():
    return [game.Game(d) for d in sorted((REPO / 'dm/games').iterdir()) if (d / 'game.tsv').is_file()]


def build_rows(gs):   # {build ID: [(game, display version, module)]}
    out = {}
    for g in gs:
        for b in g.builds().values():
            for mod, bid in b.items():
                if mod != 'display': out.setdefault(bid, []).append((g, b['display'], mod))
    return out


OTHER_BASE = 0x8000000   # where the dry run puts a MATCH_FRAME_STEP rule's other functions, 16 MB apart, so their sites read as offsets in them; its patch area starts at 0x6000000,
                          # within a b's reach (128 MB) of a main's sites below it and of up to six other functions above


def frame_step_sites(fn, base=0, others=(), found=None):   # (offset, reason) of each site a FRAME_STEP function (or a MATCH_FRAME_STEP stub, its function at base) writes, whether it marks a
    pos, puts = [0x6000000], []                    # render-scale stub, the sites in each of the rule's other functions ({label: [(offset, reason)]}) and the capabilities it declares
    def emit(w): pos[0] += 4
    at = {label: OTHER_BASE + i * 0x1000000 for i, label in enumerate(others)}
    ctx = types.SimpleNamespace(here=lambda: pos[0], emit=emit, site=lambda off, orig: None, area=lambda off: None, put=lambda off, words, why: puts.append((off, why)), state=0x9000000, render_scale=0, step_max=0, base=base,
                                others=at, found=found, capabilities=set(), address=lambda off, lo_off=None: 0, unity_target=0x100000)
    fn(ctx)
    in_others = {label: sorted((off - a, why) for off, why in puts if a <= off < a + 0x1000000) for label, a in at.items()}
    return sorted((off, why) for off, why in puts if off < OTHER_BASE), ctx.render_scale, in_others, sorted(ctx.capabilities)


def host_files():   # the host's tracked sources without its tests: what the build-ID scan below and the title-ID check (test_architecture.py) read
    tracked = subprocess.run(['git', 'ls-files', *HOST], cwd=REPO, capture_output=True, text=True, check=True).stdout.split('\n')
    files = sorted(REPO / f for f in set(tracked) if f)   # a set: ls-files lists a file in a merge conflict once per stage
    return [p for p in files if p.suffix in HOST_EXT and 'tests' not in p.relative_to(REPO).parts[2:]]


def host_rows(builds):   # {build ID: [(file, line, what)]}: rows and checks of the host keyed by a main build ID
    out = {}
    for p in host_files():
        table = None
        for n, line in enumerate(p.read_text(errors='replace').split('\n'), 1):
            m = re.search(r'\b(k_\w+)\s*\[\]\s*=', line)
            if m: table = m.group(1)
            if line.lstrip().startswith('}'): table = None
            for m in re.finditer(r'"([0-9a-f]{32})"', line):
                strings = re.findall(r'"([^"]*)"', line)
                what = TABLES.get(table, table) if table else 'build check'
                label = strings[1] if table == 'k_locks' and len(strings) > 1 else ''
                if label: what = f'{what}: {label}'
                e = classify(HOST_BINDING, table or '', label, m.group(1))
                if e is None: raise SystemExit(f'{rel(p)}:{n}: a build-keyed host row docs_patches.py HOST_BINDING does not classify')
                out.setdefault(m.group(1), []).append((p, n, what if m.group(1) in builds else f'{what} (a build no profile registers)', e))
    return out


def shader_rules():   # (file, line, comment) of translator rules keyed by a shader's code hash (64-hex literals in the C# tools)
    out = []
    for p in sorted((REPO / 'dm/gfx/tools').rglob('*.cs')):
        lines = p.read_text(errors='replace').split('\n')
        for n, line in enumerate(lines, 1):
            if not re.search(r'"[0-9A-Fa-f]{64}"', line): continue
            k = n - 1
            while k > 0 and not lines[k - 1].lstrip().startswith('//'): k -= 1
            j = k
            while j > 1 and lines[j - 2].lstrip().startswith('//'): j -= 1
            comment = ' '.join(l.strip().lstrip('/').strip() for l in lines[j - 1:k])
            c = re.split(r'(?<=[^.]\.) |: ', comment)[0] if comment else ''
            e = classify(SHADER_BINDING, c)
            if e is None: raise SystemExit(f'{rel(p)}:{n}: a translator rule docs_patches.py SHADER_BINDING does not classify')
            out.append((p, n, c, e))
    return out


def header_src():   # the source of the functions that write the host's header, from def header( to the end of header_one: header() has only dispatched to header_multi or header_one since the multi-program profiles (commit 0b8e0dc1), and every key with a default is read in header_one, so a slice that stopped at header()'s own body found one key (programs) and the switch table lost every other row
    src = (REPO / 'dm/games/game.py').read_text(); a, b = src.find('def header('), src.find('def header_one(')
    if a < 0 or b < a: raise SystemExit('dm/games/game.py: no def header( followed by def header_one(: docs_patches.py switches() reads the profile keys from them')
    return src[a:b] + re.split(r'\n(?=\S)', src[b:])[0]   # header_one runs to the next top-level line


def switches(gs):   # [(key, value, [games])] of every profile key set away from its default in game.py
    src = header_src()
    defaults = {}
    for k, d in re.findall(r'g\.(?:get|words)\(\s*[\'"](\w+)[\'"]\s*,\s*[\'"]([^\'"]*)[\'"]\s*\)', src): defaults.setdefault(k, d)
    out = {}
    for g in gs:
        for k, d in defaults.items():
            if k in NOT_SWITCHES or not g.values(k): continue
            v = ' '.join(g.values(k)[0])
            if v == d: continue
            out.setdefault((k, v), []).append(g)
    return sorted(((k, v, gl) for (k, v), gl in out.items()), key=lambda r: (len(r[2]), r[0], r[1]))


DUP = set()
def name(g): return g.get('name', g.id) + (f' ({g.id})' if g.id in DUP else '')
def note(g): return f'[{name(g)}](../../dm/games/{g.id}/README.md)'


def version(builds, bid, owner=None):   # "1.4.3 main" from the build rows (of the owning profile first)
    rows = [r for r in builds.get(bid, []) if owner is None or r[0].id == owner.id] or builds.get(bid, [])
    return f'{rows[0][1]} `{rows[0][2]}`' if rows else 'unregistered build'


def page():
    gs = games(); names = [g.get('name', g.id) for g in gs]; DUP.update(g.id for g in gs if names.count(g.get('name', g.id)) > 1)
    gs.sort(key=lambda g: name(g).casefold()); builds = build_rows(gs); host = host_rows(builds)
    files = {p.parent.name: p for p in sorted((REPO / 'dm/games').glob('*/patches.py'))}
    mods = {gid: load(p, n) for n, (gid, p) in enumerate(files.items())}
    sdk = load(SDK, 'sdk'); sdk_text = SDK.read_text()
    host_games = {}
    for bid, rows in host.items():
        for g, _, _ in builds.get(bid, []): host_games.setdefault(g.id, set()).add(bid)
    gaps = []   # (entry, where, the IDs of the games it reaches)
    def gap(e):
        x = next((t for t in gaps if same(t[0]) == same(e)), None)
        if x is None: x = (e, [], set()); gaps.append(x)
        return x
    def bound(m, where, own=False):
        es = getattr(m, 'BINDING', None)
        if not es: raise SystemExit(f'{where}: no BINDING')
        for e in es:
            err = binding_error(e, own)
            if err: raise SystemExit(f'{where}: BINDING {err}')
        return es

    summary, sections = [], []
    for g in gs:
        m = mods.get(g.id)
        if not m and g.id not in host_games: continue
        text = files[g.id].read_text() if m else ''
        cuts, obs, fs, st, mc, mfs, mob, caps, ren = (getattr(m, k, {}) for k in ('CUTS', 'OBS', 'FRAME_STEP', 'STUBS', 'MATCH_CUTS', 'MATCH_FRAME_STEP', 'MATCH_OBS', 'CAPABILITIES', 'X18_RENAME'))
        mst = getattr(m, 'MATCH_STUBS', {})
        bids = list(dict.fromkeys([*cuts, *obs, *fs, *st, *caps, *ren, *sorted(host_games.get(g.id, ()))]))
        n_fs = 0; lines = [f'### {name(g)}', '', f'{note(g)}, `{g.id}`' + (f', {link(files[g.id])}' if m else '') + '.', '']
        es = list(bound(m, rel(files[g.id]), own=True)) if m else []
        for b in sorted(host_games.get(g.id, ())):
            for _, _, _, e in host.get(b, []):
                if not any(same(x) == same(e) for x in es): es.append(e)
        for e in es:
            lines.append(f'- **{arrow(e)}**, {e["purpose"]}, {status(e)}, {checked(e)}: {e["what"]}. {reason(e)}')
            if e['now'] != e['goal']:
                _, where, ids = gap(e); ids.add(g.id)
                if note(g) not in where: where.append(note(g))
        if es: lines.append('')
        for bid in bids:
            lines.append(f'- **{version(builds, bid, g)}** {short(bid)}' + (f' ({link(files[g.id], lineno(text, repr(bid)))})' if bid in text else ''))
            for off, ob, nb, why in cuts.get(bid, []): lines.append(f'  - cut `+{off:#x}`: {why}')
            for off, gate, word, why in obs.get(bid, []): lines.append(f'  - gate {gate} at `+{off:#x}`: {why}')
            if bid in fs:
                sites, scale, _, fs_caps = frame_step_sites(fs[bid]); n_fs += len(sites)
                fold = len(sites) > 12   # a long list (ASTRAL CHAIN's) folds
                if fold: lines += [f'  <details><summary>{len(sites)} frame-step sites</summary>', '']
                for off, why in sites: lines.append(f'  - frame step `+{off:#x}`: {why}')
                if fold: lines += ['', '  </details>', '']
                if scale: lines.append('  - render scale stub (the launcher offers DM_RENDER_SCALE)')
            if bid in st:
                st_sites = frame_step_sites(st[bid])[0]; n_fs += len(st_sites)
                for off, why in st_sites: lines.append(f'  - stub `+{off:#x}`: {why}')
            for start, end, _, why in ren.get(bid, []): lines.append(f'  - x18 rename `+{start:#x}..+{end:#x}`: {why} (DM_X18_RENAME)')
            if caps.get(bid) or (bid in fs and fs_caps): lines.append(f'  - launcher capabilities: {", ".join(sorted(set(caps.get(bid, ())) | set(fs_caps if bid in fs else ())))}')
            for p, n, what, _ in host.get(bid, []): lines.append(f'  - host {link(p, n)}: {what}')
        for module, rules in mc.items():
            for r in rules:
                if 'calls' in r or 'locate' in r:
                    desc = f'calls `{r["calls"]}`' if 'calls' in r else 'structural locator'
                    lines.append(f'- **anchored cut** (`{module}` of builds without CUTS): {r["name"]}: {desc}')
                    continue
                fns = r.get('functions', [r]); ncut = sum(len(f['cuts']) for f in fns)
                lines.append(f'- **function-matched** (`{module}` of builds without CUTS): {r["name"]}: {len(fns)} function{"s" * (len(fns) > 1)}, {ncut} cut{"s" * (ncut > 1)}')
        for module, rules in mob.items():
            for r in rules:
                fns = r.get('functions', [r])
                lines.append(f'- **function-matched gates** (`{module}` of builds without OBS): {r["name"]}: ' + '; '.join(
                    f'a function of {f["size"]:#x} bytes, ' + ', '.join(f'gate {n} at `+{d:#x}`' for d, n, _, _ in f['gates']) + ' in it' for f in fns))
        for module, rules in mfs.items():
            for i, r in enumerate(rules):
                if 'calls' in r:   # anchored: its sites on the reviewed builds
                    got = [frame_step_sites(r['stub'], others=r.get('others', ()), found=f) for f in r['reviewed']]
                    n_fs += (len(got[0][0]) + sum(map(len, got[0][2].values()))) * (i == 0); caps_a = got[0][3]
                    def _fmt_anchored(g):
                        head = ', '.join(f'`+{off:#x}`' for off, _ in g[0]) + ' in it'
                        tail = '; '.join(f'{label}: ' + ', '.join(f'`+{off:#x}`' for off, _ in sites) for label, sites in g[2].items() if sites)
                        return f'{head} ({tail})' if tail else head
                    shown = list(dict.fromkeys(_fmt_anchored(g) for g in got))
                    lines.append(f'- **anchored frame step** (`{module}` of builds without FRAME_STEP): {r["name"]}: the one function that calls `{r["calls"]}`, its sites checked in each build\'s code; '
                                 + 'on the reviewed builds ' + '; '.join(shown)
                                 + (f'; launcher capabilities: {", ".join(caps_a)}' if caps_a else ''))
                    continue
                sites, _, in_others, fs_caps = frame_step_sites(r['stub'], others=r.get('others', {})); n_fs += (len(sites) + sum(map(len, in_others.values()))) * (i == 0)
                lines.append(f'- **function-matched frame step** (`{module}` of builds without FRAME_STEP): {r["name"]}: a function of {r["size"]:#x} bytes, '
                             + ', '.join(f'`+{off:#x}`' for off, _ in sites) + ' in it'
                             + ''.join(f'; {label}, a function of {r["others"][label]["size"]:#x} bytes, ' + ', '.join(f'`+{off:#x}`' for off, _ in got) + ' in it'
                                       for label, got in in_others.items())
                             + (f'; launcher capabilities: {", ".join(fs_caps)}' if fs_caps else ''))
        for module, rules in mst.items():   # stubs placed by their function, with no state page (patch_nso.py MATCH_STUBS)
            rule_list = [r for grp in rules.values() for r in grp] if isinstance(rules, dict) else rules
            for i, r in enumerate(rule_list):
                if 'calls' in r or 'locate' in r:
                    detail = f'calls `{r["calls"]}`' if 'calls' in r else 'structural locator'
                    lines.append(f'- **anchored stub** (`{module}` of builds without STUBS): {r["name"]}: {detail}')
                    continue
                sites, _, in_others, _ = frame_step_sites(r['stub'], others=r.get('others', {}))
                n_fs += (len(sites) + sum(map(len, in_others.values()))) * (i == 0)
                lines.append(f'- **function-matched stub** (`{module}` of builds without STUBS): {r["name"]}: a function of {r["size"]:#x} bytes, '
                             + ', '.join(f'`+{off:#x}`' for off, _ in sites) + ' in it')
        sections += lines + ['']
        n_host = sum(len(host.get(b, [])) for b in bids)
        kinds = {}
        for e in es: kinds[arrow(e)] = kinds.get(arrow(e), 0) + 1
        summary.append(f'| [{name(g)}](#{slug(name(g))}) | {sum(map(len, cuts.values()))} | {sum(map(len, obs.values()))} | {n_fs} | '
                       f'{sum(len(v) for v in mc.values())} | {n_host} | {", ".join(k + (f" ×{n}" if n > 1 else "") for k, n in kinds.items())} |')

    orphans = [f'- {short(bid)}: {link(p, n)}: {what}' for bid, rows in host.items() if bid not in builds for p, n, what, _ in rows]
    sdk_bind = bound(sdk, rel(SDK))
    for e in sdk_bind:   # the games that ship the builds an entry names (by their first 8 hex digits)
        if e['now'] == e['goal']: continue
        _, where, ids = gap(e); where.append(link(SDK))
        for b in re.findall(r'\b[0-9a-f]{8}\b', e['what']): ids.update(g.id for bid, rows in builds.items() if bid.startswith(b) for g, _, mod in rows if mod == 'sdk')
    shaders = shader_rules()
    for p, n, c, e in shaders:
        if e['now'] != e['goal']: gap(e)[1].append(link(p, n))
    sw = []
    for k, v, gl in switches(gs):
        e = classify(SWITCH_BINDING, k, v)
        if e is None: raise SystemExit(f'profile key {k} {v}: a switch docs_patches.py SWITCH_BINDING does not classify')
        sw.append((k, v, gl, e))
        if e['now'] != e['goal']:
            _, where, ids = gap(e); ids.update(g.id for g in gl)
            where.append(f'`{k}`: ' + ', '.join(note(g) for g in gl))
    gaps.sort(key=payoff)
    n_unreviewed = sum(e['goal'] == UNREVIEWED for e, _, _ in gaps)

    sdk_lines = []
    for bid, cuts in getattr(sdk, 'CUTS', {}).items():
        shipped = sorted({f'{name(g)} {disp}' for g, disp, mod in builds.get(bid, []) if mod == 'sdk'})
        sdk_lines.append(f'- **sdk** {short(bid)} ({link(SDK, lineno(sdk_text, repr(bid)))}): ' + (', '.join(shipped) if shipped else 'no profile registers this build: see the comment above it'))
        for off, ob, nb, why in cuts: sdk_lines.append(f'  - cut `+{off:#x}`: {why}')
    rule_lines, comment = [], ''
    block = sdk_text[sdk_text.find("MATCH_CUTS = {'sdk'"):]
    for line in block.split('\n')[1:]:
        s = line.strip()
        if s.startswith('#'): comment = (comment + ' ' if comment else '') + s.lstrip('# ')
        elif s.startswith(('node(', 'align(')):
            rule_lines.append(f'- {"node area 1 GB → 62 MB" if s.startswith("node(") else "regions of 4 MB and more aligned to 2 MB, as SDK 20"}: {comment}'); comment = ''
        elif s.startswith(']}'): break
    n_rules = sum(len(v) for v in getattr(sdk, 'MATCH_CUTS', {}).values())
    assert len(rule_lines) == n_rules, f'sdk_patches.py MATCH_CUTS: {len(rule_lines)} commented rules of {n_rules}'

    L = ['# Game-specific patches', '',
         'Every piece of code that runs for one game and not the others: the rewriter\'s patches of a game\'s builds (`dm/games/<id>/patches.py`, keyed by NSO build ID: '
         '[rewriter](../reference/rewriter.md)), the host\'s rows keyed by a game\'s build ID, the SDK cuts of the Nintendo SDK builds the games ship, translator rules keyed by one '
         'shader\'s code, and the profile keys that switch host behaviour. Each patch\'s reason is the one in its source; why it is needed, and what was measured, is in the game\'s note. '
         'Each patch states its binding: what it depends on now, the loosest it could depend on (its goal), its purpose and why ([Binding](#binding)); the [gaps](#gaps) are the work list. '
         'Offsets are from the module\'s start. Generated by `dm/tools/docs_patches.py` from those sources (a patch file\'s `BINDING`; the host rows\', translator rules\' and profile '
         'switches\' entries in `docs_patches.py`): change the source, then run it.', '',
         '## Binding', '',
         'A patch\'s binding is what its correctness is anchored to, from the loosest. A patch is good design when its binding is the loosest that is correct (AGENTS.md prefers general '
         'fixes); the rules are in GitHub issue #635.', '',
         '| Binding | Anchored to | Found by | Survives |', '|---|---|---|---|',
         *[f'| `{b}` | {a} | {f} | {s} |' for b, (a, f, s) in BINDINGS.items()], '',
         '- Status: **at goal** (the binding now is the goal), **gap** (it could be looser: the work list), **blocked** (a gap with the reason it cannot close yet), **kept** (a gap left '
         'open on purpose, with the decision) or **unreviewed** (a game\'s own build-bound patch whose goal nobody has judged yet, which a bring-up may leave rather than guess).',
         '- Locators fail closed: a patch that finds its place in the binary (a function fingerprint, a registered name, a string) applies only where it finds exactly one match with '
         'its assumptions checked, and changes nothing otherwise, with a red line where it was expected to match (a profile\'s own `MATCH_CUTS`, a host search) and a plain one where a '
         'module may not need it (an SDK-wide rule). That is what makes a looser binding safe on builds nobody has seen ([function-matched cuts](../reference/rewriter.md#function-matched-cuts-for-unregistered-builds)).',
         '- Evidence: **checked** (what was checked on game files, and when) or **judgement** (the goal is reasoned from the code and notes, not checked on game files).',
         f'- Purposes: {", ".join(PURPOSES)}.', '',
         '## Gaps', '',
         'Every patch bound tighter than it could be: the open gaps, then the blocked, kept and unreviewed ones; in each, those reaching the most games first (the games whose profiles '
         'register the builds it touches), then those farthest from their goal.' + (f' {n_unreviewed} patch{"es have" if n_unreviewed > 1 else " has"} no reviewed goal yet.' if n_unreviewed else ''), '',
         '| Now → goal | Patch | Purpose | Status | Evidence | Games | Where | Why |', '|---|---|---|---|---|---|---|---|',
         *[f'| {arrow(e)} | {e["what"]} | {e["purpose"]} | {status(e)} | {checked(e)} | {len(ids) or "—"} | {"; ".join(w)} | {e["why"]} |' for e, w, ids in gaps], '',
         '## Summary', '',
         '| Game | Cuts | Gates | Frame-step and stub sites | Function-matched rules | Host rows | Binding |', '|---|---|---|---|---|---|---|',
         *summary, '',
         '## Games', '', *sections,
         '## SDK cuts', '',
         f'Cuts of Nintendo SDK `sdk` builds ({link(SDK)}), applied to every game that ships the build. They fit the SDK\'s address-space layout into an iPhone\'s guest block. The '
         'games listed are those whose profile registers the build.', '',
         *[f'- **{arrow(e)}**, {e["purpose"]}, {status(e)}, {checked(e)}: {e["what"]}. {reason(e)}' for e in sdk_bind], '',
         *sdk_lines, '',
         '### SDK-wide function-matched rules', '',
         'Applied to the `sdk` of any build without CUTS, found by function fingerprint ([function-matched cuts](../reference/rewriter.md#function-matched-cuts-for-unregistered-builds)):', '',
         *rule_lines, '',
         *(['## Host rows of builds no profile registers', '', 'Dead code unless such a build is run; a candidate for removal, or for a build row in its profile.', '', *orphans, ''] if orphans else []),
         '## Translator rules keyed by a shader\'s code', '',
         *[f'- {link(p, n)}: {c} (**{arrow(e)}**, {status(e)}: {e["why"]})' for p, n, c, e in shaders], '',
         '## Profile switches', '',
         'Profile keys (`game.tsv`) whose value changes what the host does, set away from their default ([keys](../../dm/games/README.md)); the rarest first. Sizes, layouts and the '
         'controller layout are left out.', '',
         '| Key and value | Games | Binding | Why |', '|---|---|---|---|',
         *[f'| `{k} {v}` | {", ".join(note(g) for g in gl)} | {arrow(e)}, {status(e)} | {e["why"]} |' for k, v, gl, e in sw], '']
    return '\n'.join(L).rstrip() + '\n'


def slug(h):
    from docs_symptoms import slug as s
    return s(h)


if __name__ == '__main__':
    text = page()
    if '--check' in sys.argv[1:]:
        if OUT.read_text() != text: sys.exit(f'{rel(OUT)} is out of date: run dm/tools/docs_patches.py')
        print(f'{rel(OUT)} is current')
    else:
        OUT.write_text(text)
        print(f'{rel(OUT)}: {text.count("### ")} games')
