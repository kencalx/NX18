# Super Mario Bros. Wonder – Nintendo Switch 2 Edition + Meetup in Bellabel Park

Program `040015100B514001`, build 1.2.1, the Switch 2 program (program 1) of an application whose
Switch 1 program is [`010015100B514000`](../010015100B514000/README.md). SDK 21.4.1 built for the
Switch 2 (`Ounce`), NVN2 shaders (`*.Nin_Ounce_NVN2`), Nintendo EPD's engine (sead, agl, gsys,
Havok). The loaded modules are `main`, `subsdk0` (NintendoSDK_movie) and `sdk`.

The profile and everything below except [On NX 18](#on-nx-18) are upstream's (NXNative `f35ebba74`,
PR #2957, by seedds with Josh Haines, made from a legally owned and acquired copy).

## On NX 18

- Build it from your legally owned and acquired NUP of this exact build (1.2.1, `main`
  `ec47e6f8…`); no other build is registered. It is program 1 of the application, which NX 18
  builds only with the development switch on (`NX18_DEV`, [docs/development.md](../../../docs/development.md));
  without it the build stops with `This program isn't supported yet`. With both programs in the NUP
  and both profiles in the repository, the build picks this one, the Switch 2 program; `--program 0`
  builds the Switch 1 game.
- NX 18 serves one RomFS for every index: this program's own. Upstream packed program 0's RomFS
  beside it (`romfs_programs/0.img`, not taken); the NUP the owner built from holds a merged RomFS in
  program 1 (37,221 entries), which the game booted from.
- Run once on an iPhone 18 Pro Max (2026-11-27, from build `96ed6c798` through NX Play, before this
  profile existed: the build's provisional profile, with the same memory values). It booted to the
  opening with the Switch 2's 9 GB pool in files (9.88 GB of guest files, heap 4.94 GB, footprint
  0.53 GB, 7.96 GB of room to the memory limit). Two problems, both general and fixed by upstream
  commits that are ported on their own:
  - 30 fps: about 13 s in, the game set the present interval 1 → 2 (`main+0x1bc1f0`, its interval
    controller) and stayed there. Upstream's fix is `c17a54984` (`nvnWindowAcquireTexture`'s waits
    moved to `nvnSyncWait`, see [Found on this game](#found-on-this-game)).
  - An abort at the opening movie: the game connected to `auddmg:u` itself, which the host does not
    serve, and aborted with `0xa99` (`sdk+0x22100c`). Upstream's fix is `037b869d6` (the virtual
    output device's properties and the output stream opened without flags).
- Run again on the iPhone 18 Pro Max (2026-11-27, build `53dd77a29` through NX Play, still from the
  provisional profile, with both fixes): it booted into the game and played at about 57 fps (57.6 to
  60.0 in its power ticks), memory pool 9.00 GB, heap 4.94 GB. Its one red graphics line was
  `SetRenderEnableConditional: the host draws anyway for now`, and the picture showed why: the
  draws the game makes only where an occlusion query passed (Mario's silhouette behind scenery, a
  slab under the fountain) were drawn every frame, so Mario's body was solid navy and the floor under
  the fountain a solid blue slab.
- `mem_map_limit on` and `render_cond on` are in [`game.tsv`](game.tsv): upstream's host has both
  for this game (the pool limit for every Switch 2 game, `a694f1799`; conditional rendering for
  every game) and was played so. NX 18's defaults are off, and the provisional profile had neither.
  `render_cond on` makes the host evaluate those conditions, which is what draws the silhouettes
  only where they belong; the red line goes with it. Resolved on the iPhone 18 Pro Max (2026-11-30,
  build `932c245fc`, Balanced, on battery): Mario's body and the floor under the fountain draw
  correctly, no red line, 59.4 fps mean (60 in 91% of seconds), 0.53 W of CPU.
- No shader tables are registered: `tables_from split` in [`game.tsv`](game.tsv) makes each build
  take them from its own `shader_split.py` run over the legally owned and acquired files it is built
  from, in a shader-only derived profile in the build folder (`<build folder>/profile/040015100B514001`,
  as for installed DLC: every registered key and fix applies, only the tables are the build's). The
  NX 18 build of a registered profile otherwise compares the split with the profile's tables byte for
  byte, and no one set fits this game: the merged 1.2.1 NUP the owner built from splits to 37,306 keys
  with NX 18's reader, while upstream registered 30,630, read from the two-program layout without the
  merged image's two `SecredUber` archives and with its newer BAHS reader (`5df3dbe88`, not in NX 18:
  the stray descriptor at `agl_technique_pfx.sharcb+0x10eda4` left out, and the duplicate shaders in
  `main` filed under other variations). Upstream's tables made a rebuild stop with
  `the split shader tables differ`, so they are not taken. The empty `shader_map.tsv.conflicts.tsv`
  (no key-conflict rulings) is kept.
- [`pso_manifest.tsv`](pso_manifest.tsv): 7,243 rows (6,990 S, 237 R, 1 C, 15 K) from the two iPhone
  runs' own `pso_user.tsv` (the second holds the first's 6,302 rows, then 941 more), in the order of
  first use. The phone recorded only keys of its build's split, and every row checks clean against
  upstream's map (`pso_seed.py`; all the keys lie in the 30,630 the two layouts share). With no
  committed map to check against, the build checks the list against its own split's map
  (`prewarm list: 7,243 rows, every one in this build's shader map`, or a red line naming what is not),
  and the app leaves out any row whose key its map lacks, as for every game. The K rows are one-draw
  passes the phone drew with no pass-as-compute kernel: the next shader build makes those kernels, as
  for Ocarina of Time's 2026-11-25 phone rows.
- **Upstream's seed rows (2026-11-28 check):** [`pso_manifest.tsv`](pso_manifest.tsv) takes the 591 rows (0 `S`, 578 `R`, 13 `C`) upstream NXNative added to its list since the last check (`1a54371cf` to `7bc66e5a3`: `7071a5ef2`, `39fdbff96`; inbox captures and recordings from upstream's players, not recorded on NX 18's devices) that it lacked, below its rows; the list is now 7,834 rows. Upstream no longer records `S` rows (`28d41fc9d`, not taken here), so every new row is a pipeline. 21 more have the key of a row the list already holds and are not repeated. With no shader map registered, the rows were checked against the map this list's own `S` and `C` rows give (as `test_pso_seed_wonder_s2.py` checks the list): 98 rows name shaders no `S` row of the list names and are left out; the build's own check against its split decides the rest. Only rows new since the last check: rows NX 18 left out on purpose stay out. A first start with them on the iPhone (prepare time, footprint) is not measured.
- Upstream's `validated.tsv` (a green run on upstream's chain) is not taken: it records a result
  of upstream's chain, not NX 18's.

## What it needs

| Setting | Where | Why |
|---|---|---|
| `mem_reserve 0x278000000`, `mem_alias 0x118000000`, `mem_stack 0x10000000`, `app_pool 0x240000000` | [`game.tsv`](game.tsv) | the Switch 2's 9 GB pool; the heap check (2026-11-14) found the first request did not fit and then a 4.94 GB heap, so `mem_reserve` holds it. These are the values the game was played with |
| `sys_resource 0x1000000` | `game.tsv` | the NPDM declares 16 MB of system resource |
| `modules main subsdk0 sdk` | `game.tsv` | the Switch 1 program has no `subsdk0` |
| `romfs_marker System/RegionLangMask.txt` | `game.tsv` | a file in Program 1's stub and merged RomFS layouts. The packer checks the marker in that program's image |

| `fps_target 60`, `interval_floor ec47e6f8…:0x1bbf54:29402e88` | `game.tsv` | Battery Saver's 30 fps and the heat / Low Power Mode hold reach the game through its own interval controller ([Frame rate: the interval floor](#frame-rate-the-interval-floor)) |

No game-specific executable cuts and no `patches.py`: the rewriter rewrites `main`, `subsdk0` and
`sdk` (`ec47e6f8846d2a7b6892e2682845c725`, `3fddebac0ad5c3f9e018dcadca9e55ed`,
`31945f745022d0232d2562252641b3d3`), and the heap check found no address regions to handle. Its one
change of the game's code is the profile's interval floor (below). No `pad_layout`, so the virtual
gamepad starts in the 2D layout.

### Frame rate: the interval floor

- **What the game does:** `sead::GameFrameworkNx`'s interval controller (`main+0x1bbee0`, 0x2ac
  bytes, called only from `main+0x1bb9cc`) picks the present interval each frame from its CPU time
  (`floor(offset + cpu_s × 60) + 1`), clamped to the `[min, max]` pair the `ldp w8, w11, [x20]` at
  `main+0x1bbf54` loads (word `29402e88`), with hysteresis, and the game steps 60 / fps a frame (its
  step float `main+0x3aac460`, written at `main+0x1bb9f0`). The host has nothing to cap: no frame
  step, no engine limit it can write, and a present cap alone would play the game in slow motion.
  So before this change Battery Saver's 30 fps, the heat hold and Low Power Mode at 30 fps held
  nothing here (`engine_hold_applies` was false; Ghidra study 2026-11-28, E1).
- **The change:** the profile's `interval_floor` row has the rewriter keep that `ldp` and raise the
  minimum to a word the host writes in the main's switch page (state +0xf8; x16 / x17 only, the
  flags kept; the function never reads x16 or x17): 2 at the 30 fps target (Battery Saver's Frame
  rate) and while the heat or Low Power Mode hold is in force, 1 otherwise. The game then runs its
  own 30 fps path, speed and all; its present interval stays its own. `fps_target 60` is the Frame
  rate row's default, so the row and the Low Power Mode row are offered. The VRR controller
  (`main+0x22718b0`) is not covered; the host answers VRR unsupported, so it never runs.
- **Switch:** `DM_INTERVAL_FLOOR=0` (also from `Documents/env.txt`) leaves the word at 0 and the
  game's own range, the off side of an A/B. Efficiency only, no picture change: halves the CPU and
  GPU frames while held (an estimate of 35-45% less SoC power then, not measured).
- **Checked:** `main+0x1bbf54`'s word and the function's registers by disassembly of main.elf
  (radare2, 2026-11-28); the real 1.2.1 main rewritten with the row: `main.fixups.tsv` has
  `SWITCH_STATE_OFF` and `INTERVAL_FLOOR 0xf8` and no `FPS_STATE_OFF`, `main.cuts.tsv` lists
  `0x1bbf54 882e4029 … interval floor: …`, and the stub after the `ldp` is the seven words
  [`test_switch_page.py`](../../tools/tests/test_switch_page.py) runs natively. Not run on a device.
- **Phone check** (Battery Saver, then Balanced with Low Power Mode on): the log has
  `[nvn] interval floor 2 vsyncs at present 1 (… 30 fps target): the hold is not needed` in Battery
  Saver, and in Balanced `[nvn] interval floor 1 vsync at present 1 (… target 60): the hold raises
  it to 2 while heat or Low Power Mode lasts`, then `[nvn] interval floor's hold 60 → 30 fps at
  present … (Low Power Mode)` once Low Power Mode is on (with the setting on). Vitals shows 30 fps
  while held and 60 after; Mario runs and jumps at normal speed at 30 (no slow motion), and menus
  and the opening movie play at the right speed.

## Files

- Upstream packed it from `Super Mario Bros Wonder - Nintendo Switch 2 Edition.nup` (8.84 GB): this
  program, program 0's RomFS beside it and the upgrade add-on `010015100B515001` (5.26 GB) as DLC.
- Shaders: upstream's two-program split had 30,629 rows (compute 338, pixel 18,718, vertex 11,573),
  from `Shader/` (11,431, filed as `other`), `Effect/` (10,184), `Lib/` (8,703), `Layout/` (271) and
  40 in `main`; NX 18 registers none (see [On NX 18](#on-nx-18)).
- A merged 1.2.1 NUP tested upstream on 2026-11-19 has the same three program modules and puts
  `System/AddressTable` in Program 1's own RomFS. Two `SecredUber` archives in that image add 6,676
  shader keys, so its 37,305-shader split failed upstream's strict comparison against its registered
  tables. A read-only split omitting those two archives recovered all 30,630 keys.

## Tested and open

- Upstream ([PR #2957](https://github.com/seedds/nxnative/pull/2957)) reports 50–60 fps on an M3
  Pro (macOS 27.2.1, 2026-11-14 to 2026-11-17): the first levels and local co-op courses in Meetup
  in Bellabel Park, save and reload, sound and movies. A merged NUP on an M4 Pro reached the title
  menu and committed its first save.
- Route: [`smoke.tsv`](smoke.tsv) plays a `DM_REC` recording from an empty save: the first-boot
  screens (including the online tutorial) to the opening scene of the Flower Kingdom's castle,
  where the screenshot at 100 s is taken; it does not reach a level. The steps are frame numbers,
  so load time does not move them, and the last hold is stretched to 20,000 frames because a host
  whose scripted input ends exits by itself.
- Tested on NX 18: an iPhone 18 Pro Max (2026-11-27, build `53dd77a29` through NX Play,
  provisional profile) booted into the game at about 57 fps, with the silhouette faults above.
- Open on NX 18: a build from this registered profile (`render_cond on`) with the silhouettes right,
  60 fps in play, Bellabel Park, save and reload, power and heat on the iPhone.
- **Graphics scale and operation mode (2026-11-28, read from 1.2.1's `main`; not measured).** The
  host already answers both calls, each with its switch: `oe::GetCurrentGraphicsScale` from
  `DM_GFX_SCALE` (0, 1 or 2; unset, 0 on the Mac and on the iPhone and iPad 1 docked, 0 handheld:
  [The graphics scale does not follow the operation mode](../../../docs/reference/services.md#the-graphics-scale-does-not-follow-the-operation-mode))
  and `oe::GetOperationMode` from `DM_OPMODE` (the Console mode setting). The game's system-state
  object (constructor `main+0xb4adb0`, kept at `main+0x3b9c488`) holds the operation mode,
  performance mode, focus and graphics scale at +0x20, +0x24, +0x28 and +0x2c (the scale's call at
  `main+0xb4adec`, word `947efdc9`), and `main+0xb4b290` turns on the operation mode and graphics
  scale notifications (`main+0xb4b2a8`, `main+0xb4b2c0`). Its notification poll
  (`main+0x1bb790`, 0x1b4 bytes) asks again only on notification 30 (operation mode, `main+0x1bb91c`,
  `94a53975`) or 300 (graphics scale, `main+0x1bb934`, `94a53af7`). On its first pass it writes two
  bytes of gsys's system (`[[main+0x3b74d80]+0xd8]`): +0x546 = handheld (the operation mode is not 1;
  `main+0x1bb860`, `39151909`) and +0x549 = the tier, 0, 1 or 2 (`main+0x1bb894`, `39152548`; any
  other answer gives 0). Later passes write each byte again only after its own notification (flag
  bits 0x1 and 0x100 of +0x30): notification 30 rewrites +0x546 alone, 300 rewrites +0x549 alone.
  The host never posts notification 300, so the game keeps the tier it took at start: a Console mode
  change in play changes the handheld byte, but not the tier, even on the iPhone and iPad with no
  switch, where the host's own answer follows the operation mode.
  - Who reads the two bytes is not found. The byte reads at those offsets that the 2026-11-28 Ghidra
    study took for the model calculation (`main+0x219794` and `main+0x21b254`, and the +0x546 reads
    in the same two functions) read a stack record that `main+0x2170c0` fills for a pair of objects,
    not gsys's system, and no read of the system through +0xd8 reaches +0x540 to +0x54f. So what
    tiers 1 and 2 change (target sizes, LOD, draw counts), and what they save, is unknown.
  - No preset sets the tier. The owner's rule: a tier goes into Balanced (1) or Battery Saver (2) only
    if a measurement shows it holds 60 with a real saving. No Mac run was made for this note: the
    owner's build folder has only iOS shaders (a Mac run needs a Mac shader build of the 37,306 keys),
    the smoke route stops before a course, and the Mac was loaded far past its 16 cores.
  - Phone check (the current install already has both switches): in one course, play a minute with
    no switch, a minute with `DM_GFX_SCALE=2`, then a minute with `DM_GFX_SCALE=1`, restarting the
    game after each change. Compare Vitals' fps and GPU time, and look for a smaller or softer
    picture or fewer details; the log's first `graphics scale: tier N (DM_GFX_SCALE=N)` line confirms
    each run. If a tier holds 60 with a clearly lower GPU time, it can go into that preset
    (`DM_GFX_SCALE` is not yet a switch presets may set, `PRESET_ENV` in `dm/games/settings.py`).

## Found on this game

- [A game that picks its own present interval: an interval floor](../../../docs/reference/frame-rate.md#a-game-that-picks-its-own-present-interval-an-interval-floor):
  Battery Saver's 30 fps and the heat / Low Power Mode hold reached nothing here until the profile's
  `interval_floor` raised the controller's minimum (2026-11-28).

- Blocking inside `nvnWindowAcquireTexture` inflates a game's measured CPU frame time (upstream
  `c17a54984`): `sead::GameFrameworkNx` (`main+0x1bba10`, interval controller `main+0x1bbee0`,
  `waitDrawDone_` `main+0x184660`) calls `nvnWindowAcquireTexture` before recording draw work and
  measures its CPU frame time before calling `nvnSyncWait(acquire_sync, -1)`, while a presentation
  thread (`main+0xc5900`) submits and presents in parallel. A vsync wait inside the acquire counts
  as CPU time, so the game never steps back from interval 2 (30 fps) to 1 (60 fps).
- [How many window textures a game keeps active as it runs](../../../docs/reference/frame-rate.md#how-many-window-textures-a-game-keeps-active-as-it-runs): it sets 2 of its 3; `DM_NVN_WIN_ACTIVE_LOG=1` shows whether that ever changes. Not run yet.
- [Which game code makes a thread's yields and short sleeps](../../../docs/reference/threads.md#which-game-code-makes-a-threads-yields-and-short-sleeps): `DM_YIELD_SITES=1` says whether the calc barriers' yields and 20 µs sleeps (driver `main+0xc3c30`) carry the main or calc thread's counts. Not run yet.

## Switch 2 scheduling rollout

- `replay_rt on` and `frame_wg on` (`DM_FRAME_WG`): enabled as part of the Switch 2 flagship rollout following iPhone 18 Pro Max verification (`U55M-749Q`), giving the NVN queue replay and encode threads a Mach time-constraint policy and joining the `os_workgroup` frame deadline interval (`DM_REPLAY_RT=0` / `DM_FRAME_WG=0` override).
