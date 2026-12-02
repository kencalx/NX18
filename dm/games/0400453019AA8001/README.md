# Xenoblade Chronicles X: Definitive Edition – Nintendo Switch 2 Edition

Program `0400453019AA8001`, version 2.0.0 (`v0` in the supplied NUP), SDK
20.5.14 for Switch 2 (Ounce), NVN2 API 231.30, Monolith's engine and Wwise
audio. The loaded modules are `main` and `sdk`. The host supplies the imports
from the shipped NintendoSDK_movie module (`subsdk0`).

**Crashed at boot on the iPhone** (NX 18 `904d2c01a`, two runs on an iPhone 18 Pro Max, 2026-11-27);
the profile now cuts the allocator sizes that caused it, for this build (2026-11-28,
[On the iPhone](#on-the-iphone)); not yet run with them on a device or on NX 18's Mac.
The profile and everything below except this paragraph, [On NX 18](#on-nx-18) and
[On the iPhone](#on-the-iphone) are upstream's (NXNative `0834cb6ae`, by seedds, made from a
legally owned and acquired copy).

## On NX 18

- Build it from your legally owned and acquired NUP of this exact build (2.0.0, `main`
  `cecd4049…`); no other version is registered. The NUP holds this Switch 2 program
  alone (program 1 of the application), which NX 18 builds only with the development
  switch on (`NX18_DEV`, [docs/development.md](../../../docs/development.md)); without
  it the build stops with `This program isn't supported yet`.
- Monolith's 60 GiB reservation fits the Mac's 64 GB alias region, not an iPhone's. The
  rewrite cuts it to 12 GB and its first arena to 512 MB + 128 KB on every platform, the
  Mac included: see [On the iPhone](#on-the-iphone).
- `mem_map_limit on` is in [`game.tsv`](game.tsv): upstream's host turns the pool
  limit on for every Switch 2 game (NXNative `a694f1799`), and it ran this game so.
- Upstream's `geo_pairs.tsv` (four vertex/geometry pairs, for its mesh libraries of
  every variation's geometry pair) is not taken: NX 18 builds mesh libraries only for
  lean pairs a recording met (`G` rows) or `geo_mesh.tsv` names, and draws the
  others through the compute path, which records them for the next build.
- `MountRom` with this program's own index (1, `romo:`) mounts its RomFS without
  the red line ([Mounting the current program's RomFS by index](../../../docs/reference/services.md#mounting-the-current-programs-romfs-by-index)).
- The shader split reads this game's shaders (2026-11-27). Before, it stopped with
  `[RED] main#SLCT@0x18a01a0 HCPS: truncated control`: `main`'s shader programs have NVN2
  (Switch 2) control sections, which are shorter than the Maxwell ones NX 18's Monolith
  reader expected, and the reader did not open the RomFS's ARH2 archive indexes
  (`sts.arh`, `stso.arh`), whose shaders would have been left out. Both are read now, as
  upstream reads them (NXNative `b32d0bf3b`; [Monolith's shader containers](../../../docs/reference/shaders.md#monolith-arh1-xbc1-and-hcpsslct-shader-containers)).
  The other Monolith games' splits are unchanged. Not yet checked against the game's files:
  the next build's split should find upstream's 24,815 keys (this profile's `shader_map.tsv`).
  The `skipped` lines in `rewrite_sdk.log` are function patches that do not apply to this
  build and are expected. `rewrite_main.log` has none: this build's `main` cuts are registered.

## On the iPhone

Both runs of NX 18 `904d2c01a` on the owner's iPhone 18 Pro Max (5 GB block, 4.375 GB alias
region) stopped right after `>>> nninitStartup` with `CRASH sig=11 addr=0 pc=sdk+0x6d6448
lr=main+0xae38d0`: `memset` (the PLT target in `x16`) of `0x20000` bytes to null, from the
function that clears the first arena's 128 KB of bookkeeping. That is the stop upstream's Mac
run with the iPhone's alias region reached (below), so the cause is the 60 GiB reservation
the alias region cannot hold: the SDK refuses it, Monolith does not check, and its first
arena comes from a region that does not exist. The Switch 1 program had the same stop, and
upstream fixed it there in Monolith's own code (`0100453019AA8000`, NXNative `b32d0bf3b`):
the SDK's StandardAllocator gate cannot size a region the game asks for with
`nn::os::AllocateAddressRegion` itself.

The upstream Switch 1 rule this profile tried first (2026-11-27) never matched this program:
its two functions here are other code (PAC, the first-arena function 92 bytes shorter, the
same five arena words at other offsets), so the rewrite skipped it and the game still stopped.
What the profile does now (2026-11-28, read on this build's decompressed `main`; static, not
yet run):

- [`patches.py`](patches.py) registers six cuts for this `main` (`cecd4049…`), each original
  word asserted when the build is rewritten (a mismatch stops it):

  | Offset | Original → new | What |
  |---|---|---|
  | `main+0xadbb84` | `e001c0d2` → `6000c0d2` | outer region 60 GB → 12 GB (`mov x0`, passed to `AllocateAddressRegion` through `main+0xae29e0` and `main+0xae54a0`) |
  | `main+0xae37b0` | `e98340b2` → `e9ff9fd2` | first arena bump size, low part |
  | `main+0xae37bc` | `4900a0f2` → `4900a4f2` | first arena bump size: 512 MB + 128 KB + 64 KB - 1 |
  | `main+0xae37f8` | `ea7b5fb2` → `ea8361b2` | first arena subtraction, sign extension |
  | `main+0xae3804` | `caffbff2` → `caffbbf2` | first arena subtraction: -(512 MB + 128 KB) |
  | `main+0xae3814` | `2800c0f2` → `4800a4f2` | first arena stored capacity: 512 MB + 128 KB |

  The replacement words are upstream's for the Switch 1 program (NXNative `b32d0bf3b`); the
  arena still starts at the region's base, and its small-object allocator checks the stored
  capacity before each commit. The same cuts by function (16 and 604 bytes, `MATCH_CUTS`)
  carry over to a later build whose two functions are the same code; upstream's Switch 1 rule
  is retired. A build where neither applies gets the red `function patch 'Monolith malloc
  region and first arena' skipped: …` line in `rewrite_main.log` and the survey lines after it
  (`function survey 'Monolith malloc region size (60 GB)': …`), which name its candidates. On
  this build the 60 GB pattern finds three functions; only `main+0xadbb84` is the region size.
- Why 12 GB and not upstream's 4 GB: at startup, before carving the first arena, `main+0xae54a0`
  maps pages in 1 MB steps from the region's base up to its size and keeps the size it reached
  only when a map fails; if every map up to the region's size succeeds, the whole region stays
  mapped and the probed size reads 0. With `mem_map_limit on` and the 9 GiB `app_pool`, a 12 GB
  region is larger than the pool's room (about 8.8 GiB at boot), so the probe stops at the pool
  and frees everything, as on a Switch 2; a region of 9 GiB or less would not. Keep the outer
  region above the pool's room if `app_pool` or `mem_map_limit` change.
- [`game.tsv`](game.tsv) gives the iPhone a 16 GB alias region (`mem_alias 0x400000000`,
  `mem_reserve 0x428000000`), Fire Emblem Fortune's Weave's, which plays on this phone: it holds
  the SDK's node area, the 12 GB region and the game's separate 64 MB region (`main+0xae5d40`,
  main's only other `AllocateAddressRegion` caller). The heap and stack regions are as before,
  and the Mac's block is unchanged.
- The first arena's 512 MB is upstream's tested Switch 1 choice (95 MB committed at the Switch 1
  opening field); this game's later-game peak is not measured. If it fills, the small-object
  allocator returns null and a later crash follows. Larger variants keep the first, fourth and
  fifth replacements: 1 GB + 128 KB with `main+0xae37bc` → `4900a8f2`, `main+0xae3804` →
  `caffb7f2`, `main+0xae3814` → `4800a8f2`; 2 GB + 128 KB with `4900b0f2`, `caffaff2`,
  `4800b0f2`. Either fits the 12 GB region. Or only the outer cut, keeping the 4 GB arena and
  leaving about 8 GB for the large-block heap.
- What a boot with the cuts should log: `rewrite_main.log` ends `main {…} cuts 6 …` with no
  `function patch` or `function survey` line, and `main.cuts.tsv` lists the six rows. On the
  device, no `[RED] [mem] address region of 60.000 GB asked` line; instead `[mem] address region
  12.00 GB at alias +… GB, returning to main+0xae54c4`, then up to eight `[mem]
  MapPhysicalMemory +0x… refused: … GB mapped, the application pool is full` lines from the
  probe, and the game goes on past `>>> nninitStartup` to `nnMain` instead of
  `CRASH … lr=main+0xae38d0`.
- To measure how far the game really reaches (as upstream did for the Switch 1 program), read the
  outer bump at `main+0x486aa60` and the first arena's committed bytes at `main+0x486aaa8` after
  field loads.
- The run's log names a refused reservation in every game:
  `[RED] [mem] address region of 60.000 GB asked, returning to main+0x…: the alias region (…) has
  … GB free in all, so it cannot hold it`, and, at a crash before any address was given,
  `[RED] [mem] the last address region asked, … got no address before the crash`.
- Leads, not changed: the probe's result (about 8.8 GiB) is above the iPhone's memory room
  (7.96 GB in an earlier NX 18 log of another game); if the game sizes caches from it, an
  iOS-only smaller `app_pool` near 7 GiB may help long sessions (the reader of the probed size
  is not traced). When the pool is full, the page-commit helper (`main+0xae55a0`) frees its
  caches, then retries with 1 ms sleeps: a hang with that frame on the stack is a full pool,
  not a deadlock.

## Current status

On an Apple M6 Mac mini (16 GiB, macOS 27.2.1, Xcode 27.2), a fresh game
rendered the title, opening movie, avatar creation, name entry and the first
field in Starfall Basin with Elma. The 3840×2160 swapchain had a 16.63 ms
median frame over the last 300 frames of that run. The host reported 3,294 MB
resident and 2,363 MB allocated by Metal at the end. The host reported both
add-on licenses, opened stereo output and logged two slow residency commits
(205.5 ms and 116.9 ms). No shaders were missing. Combat, later areas,
save/reload and iOS devices remain untested.

The 17.2 GiB Mac app passed signature verification. Its first launch reached
the 2.0.0 title in about 2 minutes 20 seconds and used the bundled pipeline
archive.

## Running on the Mac

Build it from the NUP with `scripts/build_ipa_from_nsp.py <folder> --platform mac-app`
(with `NX18_DEV=1` on NX 18).
Choose New Game, create an avatar and follow the opening prompts. `Plus`
then `A` skips a scene after the confirmation appears.

## Address space

Monolith reserves 60 GiB from `main+0xae54c4` before `nnMain`. In the first 15
seconds of `nnMain`, the reservation had 3.11 GiB mapped and had opened pages
up to 8.01 GiB within it. (NX 18, 2026-11-28: the 8.01 GiB is very likely the
startup probe in `main+0xae54a0`, which maps the region up to the 9 GiB pool's
room and frees it, not the game's use; [On the iPhone](#on-the-iphone).) A separate 64 MiB region brings total reservation
reach to alias +60.13 GiB. Upstream's Mac gives a Switch 2 game a 128 GiB alias
region; NX 18's Mac gives every game 64 GiB, which also holds both.
The NPDM declares 96 MiB of system resource and the SDK identifies the 9 GiB
Switch 2 application pool. The existing SDK rewriter matches the address
region node-area implementation. There are no game executable cuts (upstream;
NX 18 cuts the region and first arena for every platform: [On the iPhone](#on-the-iphone)).

The version's 60 GiB request exceeds the current 4.375 GiB iPhone and iPad
layout. A Mac run forced to that layout stopped in `nninitStartup` before
`nnMain`, at `memset` (`sdk+0x6d6448`, called from `main+0xae38d0`) with a
null destination. Device bring-up is open.

## Files and shaders

- The NUP has one program with its full RomFS and two license-only add-ons.
  The RomFS contains `sts.ard` and `stso.ard` with ARH2 indexes, two sets of
  46 WebM movies and five Wwise sound packs.
- The shared Monolith reader found 24,815 shader keys, 19,058 vertex/pixel
  variation pairs and four vertex/geometry pairs. The map covers all 749
  keys requested during the first 15 seconds of boot. The split reported six
  control sections in `main` for which it found no code area.
- All 24,815 Mac shader libraries built on chain `343aa69bfb7a`. The Mac host
  prebuilt all 19,058 variation bases without a failure. The Mac app bundles
  an `applegpu_g18g` archive with 19,058 render bases and 36 compute pipelines.
- [`pso_manifest.tsv`](pso_manifest.tsv), the prewarm list the app ships, held no rows until
  2026-11-27. It now holds upstream's list (NXNative `a2412f2a8`): 5,353 rows, 4,801 shaders
  (`S`) and 552 render pipelines (`R`), captured by upstream's players on game 2.0.0, not on
  NX 18's devices. Every row checks clean against this shader map (`pso_seed.py check`). Its
  effect on a first start's prepare step on the iPhone is not measured yet: the 552 `R` rows
  give the next build's archive its layout bases, and most `S` rows load after the first frame.
- **Upstream's seed rows (2026-11-28 check):** [`pso_manifest.tsv`](pso_manifest.tsv) takes the 246 rows (0 `S`, 245 `R`, 1 `C`) upstream NXNative added to its list since the last check (`1a54371cf` to `7bc66e5a3`: `eaa89abcf`, `69721307a`; inbox captures and recordings from upstream's players, not recorded on NX 18's devices) that it lacked, below its rows; the list is now 5,599 rows. Upstream no longer records `S` rows (`28d41fc9d`, not taken here), so every new row is a pipeline. Every row checks clean against this shader map. The base program `0100453019AA8000`'s rows upstream added in the same commits (about 28,600, no key shared with this Switch 2 Edition) are not taken. Only rows new since the last check: rows NX 18 left out on purpose stay out. A first start with them on the iPhone (prepare time, footprint) is not measured.
- **Upstream's seed rows (2026-11-28, second check):** [`pso_manifest.tsv`](pso_manifest.tsv) takes the 385 rows (0 `S`, 385 `R`, 0 `C`) upstream NXNative's list gained from `7bc66e5a3` to `53b6e312f` (`ab2712dfc`, `53b6e312f`; inbox captures and recordings from upstream's players, not recorded on NX 18's devices) that it lacked, below its rows; the list is now 5,984 rows. Every row checks clean against this shader map, none refused. None is a row NX 18 left out before (checked against every removal in the list's history). A first start with them on the iPhone (prepare time, footprint) is not measured.

## Found on this game

- 2026-11-30, iPhone (13c62f60c): the title screen drew with blocky, wrongly coloured textures everywhere; the log showed a large pool's chunk `0x71300e0000..0x7132000000` refused as a zero-copy buffer and a vertex stream skipped as in no pool. A chunk now falls back to a remapped view of the same pages as the small pools do, and logs the VM regions under it (`nvn_mtl.m` `big_new`). Whether that was the whole glitch: open until the next iPhone run.
- [Indexed RomFS mounts](../../../docs/reference/services.md#mounting-the-current-programs-romfs-by-index)
  of the running program's own index (`romo:`, index 1) are its RomFS, with no red line.
- [The Mac's console-sized alias region](../../../docs/reference/memory.md#the-macs-alias-region-is-the-switchs-64-gb)
  holds Monolith's startup reservation.
- [Monolith's shader containers](../../../docs/reference/shaders.md#monolith-arh1-xbc1-and-hcpsslct-shader-containers)
  cover both archive indexes.
- 2026-11-30, Mac (e30d61169): the same blocks and colours on the Mac title screen, so the chunk fallback was not the cause. The game's NVN2 device sets flag bit 16, which asks for the Tegra X1's order inside a GOB; the host used the Switch 2's order for every texture the game tiled itself, scrambling its grading LUTs and fonts. `nvnDeviceInitialize` now honours the flag (ported from NXNative a3e5ec1e3, kept as NX 18's one order per process). Mac title screen clean after it. 2026-12-01, iPhone (218b52603 or later): the owner reports the glitch gone.
- 2026-12-01, iPhone (9cd8b0c84, Balanced, handheld, MetalFX): about 33 min, 114,358 frames, 2,507 dropped (2.2%), thermal 0 throughout, battery 100% to 90% on battery. Most of the run holds 60 (GPU p50 about 3 to 7 ms); the drops sit in a few GPU-bound stretches (GPU p50 16 to 19 ms, 45 to 50 fps): frames 12,300 to 14,100 (about 3.5 to 4 min in), 48,600 to 50,100, and 94,800 to 98,100 (about 27 to 28 min in). Pipelines were not the cause (no builds in those windows). Seed list grew by 1,005 `R` rows from this run.
- 2026-12-01, iPhone (ed1ca5156, Balanced, handheld, MetalFX; the clock kick and present repeat on by profile): about 14 min, 50,352 frames, 148 dropped (0.3%, most in the first 5 s), thermal 0, battery 95% flat on battery, CPU 1.6 W on average. GPU p50 at most 14.6 ms in any 300-frame window; the GPU probe read 2.3x or more in 53 of 167 readings but the frames fit, so the kick never fired. Whether this run passed the first run's slow cutscene is not known. Seed list grew by 102 `R` rows.
