# Xenoblade Chronicles: Definitive Edition – Nintendo Switch 2 Edition (`0400FF500E34A001`)

Upstream NXNative's profile ([`2b5b41f82`](https://github.com/seedds/nxnative/commit/2b5b41f82)), ported for other players; NX 18 has since run it on the Mac and the iPhone (below). Build it only from your legally owned and acquired copy of the registered build.

Program ID `0400FF500E34A001`, display version 2.0.0 (`v0`), SDK 21.4.4 built for the Switch 2 (`Ounce`),
Monolith's engine, NVN2 with DLSS. Modules: `main`, `subsdk0` and `subsdk3` (two builds of the SDK's
movie module), `sdk`; `subsdk1` (`NintendoSDK_DLSS`) and `subsdk2` (the C library) are shipped but
`main` imports nothing from them the host does not supply. The `sdk` and `subsdk0` are
[Star Fox](../0400E88025B1A000/README.md)'s builds. The Switch 1 game is
[its own profile](../0100FF500E34A000/README.md).

## Current status

NX 18 (2026-12-19): iPhone19,3 gameplay tested (`x3-preview` `aa36d34115a2`, 8,142 frames; `454db329c63f`, 11,125 frames at 59.3–60 fps, 1.2–1.7 W CPU, 1.37 GB footprint, thermal 0, Switch 2 heap residency crash resolved; and `3ad2fa70fdae`, 7,418 frames at 59.1–59.9 fps, 1.4 W CPU, 1.38 GB footprint, thermal 0, `unheld shared textures 0`). `454db329c63f` hit [Shared textures released while the game still used them](../../../docs/reference/memory.md#shared-textures-released-while-the-game-still-used-them) (verified resolved on `3ad2fa70fdae`), while persistent electric-blue occluded crevices on `454db329c63f`, `3ad2fa70fdae` and `dacdcda03f5c` (with every non-blue colour going to a warm grey in the Outlook Park cutscene at the end of the `dacdcda03f5c` run) are open: see "Open" below. Clean R/C rows from `454db329c63f` and `3ad2fa70fdae` (+19 R rows, 1,800 total) added to [`pso_manifest.tsv`](pso_manifest.tsv) (new G/K rows deferred to next shader batch).

NX 18 (2026-12-13): iPhone tested (A20 Pro, an IPA from `x3-preview` at `0b970aa5e`): it boots, the
title and the game's 3D scenes draw, about 70 s of play: 58.5 fps at 70 s (p99 33 ms, thermal 0), no
`[RED]` line, 1.16 GB footprint. It needed the iPhone address-space cuts (`patches.py`) and
[DLSS evaluated only inside the input range it was given](../../../docs/reference/rendering.md#dlss-evaluated-only-inside-the-input-range-it-was-given).
DLSS runs with dynamic resolution, 708x400 to 848x480 into the 1397x786 handheld output; the
708x400 scaler was made twice in the run (NX 18 makes a scaler per content size: a possible hitch
at a resolution step, open in that entry). The Mac host showed the same title (docked, 1280x720 to
1920x1080). Story progression, saving and long play on the iPhone remain open.

Upstream's Mac gameplay test (2026-11-17, Apple M6, macOS 27.0.1, a Mac app from
`scripts/build_ipa_from_nsp.py --platform mac-app`): title screen and menu, New Game, the
prologue's real-time cutscenes and the Sword Valley battle as Dunban through its tutorials,
targeting, Monado arts and the first Mechon M63 defeated, with sound. About 12 minutes from
launch with no `[RED]` line and no crash. The title screen and the battle run at 60 fps
(frame time p50 16.62 ms); the cutscenes at about 29 fps (p50 35 ms), which looks like the
game's own cap (not checked). Memory was flat through the battle: 3.4 GB resident, 2.9 GB on
the GPU (upstream's host).

## What it needs

| Setting | Where | Why |
|---|---|---|
| `romfs_marker dummy.bin` | [`game.tsv`](game.tsv) | the Switch 2 program's own RomFS holds one 5-byte file, `dummy.bin`. The game reads its data from the Switch 1 program's RomFS (index 0) and the upgrade add-on (`0100FF500E34B001`), which the NSP script packs beside it (A Switch 2 Edition NUP). The provisional profile guessed `sound/jp.pck`, a file of the Switch 1 program's RomFS |
| `mem_reserve 0x428000000`, `mem_alias 0x400000000`, `mem_stack 0x10000000`, `app_pool 0x240000000`, `sys_resource 0x6000000`, `mem_map_limit on` | `game.tsv`, `patches.py` | the NPDM declares 96 MB of system resource (`sys_resource 0x6000000`), so virtual address memory is on, and `main` never sets a heap. `nninitStartup` reserves a 60 GB address region (returning to `main+0x969a64`), as Xenoblade Chronicles X's does; `patches.py` cuts it to 12 GB and the first arena to 512 MB + 128 KB so it fits inside a 16 GB iPhone alias region. `mem_map_limit on` enforces Horizon's 9 GB physical-pool limit so the engine's startup capacity probe stops below the pool |
| `pad_layout full` | `game.tsv` | a 3D game, as the Switch 1 profile |

Its 2.0.0 `main` carries six allocator alias cuts in [`patches.py`](patches.py) (`ALIAS_CUTS`,
shrinking the 60 GB outer region to 12 GB and the first arena to 512 MB + 128 KB for an iPhone's
alias region). The SDK takes the existing function-matched `AddressRegionManager` cut (`rewrite_sdk.log`).

## Files

- A NUP container of the Switch 2 Edition 2.0.0: the Switch 2 program (this profile, 0.07 GB),
  the Switch 1 program with the game data and the upgrade add-on (20 GB).
- The merged RomFS: 18,530 files, 13.61 GB, Monolith's loose HCPS / XBC1 / DRSM containers
  as on Switch 1 ([Monolith containers](../../../docs/reference/shaders.md#monolith-arh1-xbc1-and-hcpsslct-shader-containers)),
  and 18 `DMPA` model packages (`/chr/obj/oj*.wimdo`) with plain HCPS programs, the same
  files in the Switch 1 program and the add-on.

## Shaders

16,971 in [`shader_map.tsv`](shader_map.tsv): 11,417 pixel, 5,518 vertex, 33 compute, 3 geometry;
by source 8,933 map, 4,332 character, 2,826 `monolib`, 874 effect and 6 from `main`. All of them
translate; a Mac build takes 1 min 33 s on the M6. The split leaves out 6 control sections in
`main` (`@0xa0e928` to `@0xa0ed38`, 0xd0 apart) with no code area it can find; none was asked
for through the first battle.

Before `DMPA` was read the split found 16,506, and New Game logged 14 `is not in the shader map`
keys and `program has no vertex shader`. `DM_NVN_SHDUMP` showed all 14 code areas uncompressed in
the add-on's `oj300001.wimdo` and `oj300021.wimdo`. Resolved by the general fix in the split.

## Driving it on the Mac

The Mac app's first launch after each pack spends about 70 s in macOS's launch check before
the launcher writes anything; the log is `~/Library/Logs/nxnative/0400FF500E34A001.log`. Headless:
`<app>/Contents/MacOS/nxnative --no-launcher` with `DM_CTL=<file>`. The title screen is up
about 30 s after the host starts. Then `A` (the Switch 2 Edition's "News Update"), `A` (to the
menu), `A` (New Game). The prologue's cutscenes run about 6 minutes to "Battle Introduction 1"
with no input. In battle, `R` targets, the D-pad picks an art and `A` uses it (not `B`), and `A`
closes each tutorial page, of which several come up in the first fight.

A `shot` during the cutscenes was written several seconds late: the host's present runs far
less often than the game's frames there (an `on-screen` line counted 269 of 300 frames
dropped, 268 discarded), while the battle showed none dropped. Not looked into.

## Found on this game

- [DLSS evaluated only inside the input range it was given](../../../docs/reference/rendering.md#dlss-evaluated-only-inside-the-input-range-it-was-given):
  NX 18's first run (iPhone, then Mac) showed only the 2D layer: the game renders 1280x720 into its 1920x1080
  network and skipped DLSS against the one size the host reported. Resolved; the Mac title screen is back.

- [Monolith containers](../../../docs/reference/shaders.md#monolith-arh1-xbc1-and-hcpsslct-shader-containers):
  `DMPA` model packages hold the only copy of 14 shaders the prologue draws with.
- [An acquired image comes back once the present after it has run](../../../docs/reference/frame-rate.md#an-acquired-image-comes-back-once-the-present-after-it-has-run):
  two-image swapchain CPU-GPU race on alternating per-frame constants caused flat-colour frames and NaN exposure.
- [MetalFX temporal scaler async initialization aborts and dynamic-resolution texture switches](../../../docs/reference/rendering.md#metalfx-temporal-scaler-async-initialization-aborts-and-dynamic-resolution-texture-switches):
  synchronous scaler init avoids the M2 Pro async ANE swap abort and descriptor-keyed caching removes ~88 ms dynamic-resolution stalls.
- [Shared textures released while the game still used them](../../../docs/reference/memory.md#shared-textures-released-while-the-game-still-used-them):
  normal-headroom mode-2 `g_alias` eviction (`do_gentle`) and `treg_held_set()` skipping unviewed retired/deferred registrations (`r->view == NULL`) evicted 164 GPU-copied `CPU_NO_ACCESS` shared textures (`454db329c63f`, iPhone19,3). Verified resolved on `3ad2fa70fdae` (`unheld shared textures 0`).
- [Render targets sampled through another texture object at the same pool offset](../../../docs/reference/rendering.md#render-targets-sampled-through-another-texture-object-at-the-same-pool-offset):
  fixed-size `848x480` NVN2 DLSS render targets (`S_rt`) shared `(pool, offset)` with separately initialized swizzled pool descriptors (`S_samp != S_rt`), so `ls_in_pool(S_rt)` missed `g_treg_po` and `trt_pass_attach` aliased them onto `g_trt_heaps[0]` at offset 0, letting later `R32Float` depth/scratch passes overwrite `RG11B10Float` lighting. Resolved in host, but it was not the cause of the electric-blue crevices: the `dacdcda03f5c` iPhone retest (2026-12-20, 232 s, Colony 9 at night and the Outlook Park cutscene) still showed them, `(2-5, 4-6, 228-231)` in every shadowed crease of buildings, props and characters but not on the night sky or the HUD, and the cutscene's other colours went to a warm grey while the crevices stayed blue. Open. Every DLSS scaler on that run logged [`com.apple.appleneuralengine Code=2`](../../../docs/reference/rendering.md#comappleappleneuralengine-code2-on-metalfx-temporal-scaler-under-mach-real-time) on `'dm-encode'`, so the scaler ran without its network; that is fixed (`mfx_qos_run`; the 2026-12-21 run logged no `Code=2`). It was not the cause: with the network running the blue spread over the whole 3D picture, and with `DM_NVN_DLSS_BILINEAR=1` the picture came back with the blue crevices still in it. So the game's own passes write the blue before DLSS, on the iPhone only, most likely non-finite values in the blue channel of the RG11B10Float lighting target, which MetalFX's network then spreads. Next: `DM_NVN_MAGSCAN=28c0ebc02a8c1eec:30:1000000` (counted from the deferred lighting pass) to find the first pass that writes non-finite pixels.

## Open

- iPhone: `patches.py` now cuts the 60 GB address region to 12 GB and the first arena to 512 MB + 128 KB (as Xenoblade Chronicles X does) with `mem_alias 0x400000000` and `mem_map_limit on`; long-session story progression remains open.
- Story past the first battle, saving and reloading.
- The 6 control sections in `main` the split leaves out.
- The cutscenes' discarded presents (above).
- The Switch 1 profile's `shader_map.tsv` was made before `DMPA` was read: the same 18 files
  hold shaders it does not list.
