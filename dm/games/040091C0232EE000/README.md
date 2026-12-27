# Persona 3 Reload (`040091C0232EE000`)

Switch 2 release: update `v262144` (1.03, packed in a `.nup` container holding a 0.06 GB base, a 21.59 GB update and 14 license-only DLCs `040091C0232EF001..008`, `00A..00D`, `064`, `06E`). SDK 19.3.5 (`Ounce`), Unreal Engine 4.27 (project `xrd777`, IoStore `.utoc`/`.ucas`), CRIWARE and `subsdk0` (`NintendoSDK_movie`) on NVN2.

Tested on the Mac (title, save load and Tartarus 2F exploration and camera sweeps across 138 verification frames) and played for 87 minutes (`5,227 s`, `295,368` frames) on an iPhone 18 Pro Max (`iPhone19,3`, iOS `24D5036l`, commit `eaa9987a60a6`, chain `c5a3d6303f60`, Docked 1920×1080, Picture Native, Balanced, GameSir-G8+ MFi controller) at ~59 fps with 0 shader or rendering `[RED]` lines (`3.35 GB` peak memory footprint, thermal state 0–1).

## What it needs

| Setting | Why |
|---|---|
| `modules main subsdk0 sdk` | `subsdk0` is `NintendoSDK_movie`; with the host's hooks these modules supply all imports. |
| `mem_reserve 0x140000000`, `mem_alias 0x118000000`, `mem_stack 0x10000000`, `app_pool 0x240000000`, `sys_resource 0x5000000` | Switch 2's 9 GiB application pool and the NPDM's 80 MiB system resource. Shared Unreal rewriter matchers cap the 62.00 GiB startup reservation (`main+0x1825f00` / `0x1825efc`), route `FMallocBinned3` (`main+0x1889b60`, vtable `0x726b460`) to the host's `malloc`, give dynamic NVN buffers 4 copies (`main+0x40174c8` for `nvn.NumBufferedFrames` `0x78dc2a4`), and hook camera aspect (`main+0x34cea30` via `ue_aspect.py`) so **Match screen** (`DM_PICTURE_FIT=native`) adapts cleanly without stretching. |
| `romfs_marker xrd777/Content/Paks/pakchunk1-Sage.pak`, `zip_store .pak:.png:.ucas:.utoc:.metallib` | IoStore `.utoc`/`.ucas` containers and paks are stored uncompressed inside the app bundle. |
| `shader_groups ShaderArchive-Global-=global ShaderArchive-=game`, `shader_note 040091C0232EE000 shaders` | Groups the split outputs and preserves the `8e825250cfe9` shader-input digest matching `shader_map.tsv`. |
| `depth_mode zero` | The game calls `nvnDeviceSetDepthMode` with `near = 0`. |
| `pad_layout full` | Full dual-stick 3D RPG controls. |

The profile uses the shared host and rewriter with no game-specific `patches.py`. [Game profile](game.tsv) · [`pso_manifest.tsv`](pso_manifest.tsv)

## Shaders

- `32,285` unique shaders (`4,373` vertex, `26,580` pixel, `1,261` compute, `71` geometry) and `1,720` shader pairs extracted from `SF_GLSL_SAGE` `LSLG` records with NVN2 (`0xc9`) control sections.
- On chain `c5a3d6303f60`, `32,284` of `32,285` shaders translate and compile cleanly for macOS and iOS. The single remaining unreferenced compute shader fails on a non-static Metal image atomic handle and was never requested during Mac runs or 87 minutes of iPhone 18 Pro Max gameplay.
- [`pso_manifest.tsv`](pso_manifest.tsv) seeds `1,585` pipelines (`1,537` render, `48` compute) recorded during the 87-minute iPhone 18 Pro Max run (which also covers all `523` rows recorded across the Mac Tartarus 2F runs).

## Frame rate

- No `fps_target` override is needed. In Docked mode (`DM_OPMODE=1`, the Mac default and tested on iPhone 18 Pro Max), the game switches its NVN present interval from `2` to `1` (`main+0x401ac70`) entering 3D gameplay and runs natively at 60 fps, dropping back to `present interval 2` (30 fps) on the title and loading screens.
- Over 87 minutes of Docked iPhone 18 Pro Max play (`295,368` frames), 3D gameplay held `58.8–59.4 fps` with a steady memory footprint around `2.95–3.09 GB` (`3.35 GB` peak, `6.00 GB` headroom under the Increased Memory Limit) and thermal state `0–1`, with only two transient `slow residency commit` lines (`621.5 ms` and `339.7 ms`).
- Shared Unreal CVar addresses located by the rewriter on `v262144`: `t.MaxFPS` (`0x85f8878`), `rhi.SyncInterval` (`0x84a8088`), `r.Streaming.PoolSize` (`0x85f65d0`), `r.DynamicRes.FrameTimeBudget` (`0x85cab68`), `r.DynamicRes.MinScreenPercentage` (`0x85cab38`), and `UEngine::FixedFrameRate` (`[0x85f7f68]+0x7a8`).

## Found on this game

- Resolved: [Switch 2 Unreal shaders in LSLG records (`SF_GLSL_SAGE`)](../../../docs/reference/shaders.md#switch-2-unreal-shaders-in-lslg-records-sf_glsl_sage) — `uepak.lslg` decoded Maxwell-only control sections and missed NVN2 (`0xc9`) `LSLG` records.
- Resolved: [Bindless Ampere surface instructions (`0x998`, `0x99c`, `0xf9b`, `0x394`, `0x3a0`) and `c[1]`-offset uniform image handles](../../../docs/reference/shaders.md#bindless-ampere-surface-instructions-0x998-0x99c-0xf9b-0x394-0x3a0-and-c1-offset-uniform-image-handles) — missing Ampere surface opcodes and `c[1]`-offset handle resolution dropped 1,254 compute shaders (795 used at run time).
- Resolved: [Composite program taken again after a replay state restore](../../../docs/reference/rendering.md#composite-program-taken-again-after-a-replay-state-restore) — `geo_run_walk` and `geo_draw_compute` (`nvn_geometry.inc`, upstream `cc2f8af48`) restored `S` across Tartarus 2F's point-light cube-shadow geometry draws without re-resolving `S.prog` after its 64-entry composite ring slot had been reused, producing intermittent dark-blue silhouettes or full-screen dark-blue frames when Makoto's camera-fade dither material (`85321291d4481a55` + `ca9e822489e09343` + `8081be7554e34a06`) drew. After the fix, `prog_resolve` fired 32+ times during the 87-minute iPhone 18 Pro Max run with zero corruptions.
- Resolved: [Overhanging 2D-row buffer-texture aliases accumulated per offset and leaked on eviction](../../../docs/reference/memory.md#overhanging-2d-row-buffer-texture-aliases-accumulated-per-offset-and-leaked-on-eviction) — commit `6da653563115` hit `kIOGPUCommandBufferCallbackErrorOutOfMemory` (`GPU allocated 8807–8839 MB`, `1,080–1,138` shared buffers / `6,988–7,180 MB`) after entering a scene around frame 9,300 when `tbuf_as_2d` created unretired per-offset `nvn_rows_alias` buffers and thrashed `g_tb2_gone` / `treg_t.tb2`. Fixed via per-16 MB-window `g_tb2_pads`, 4-way `g_tb2_gone` with `gvf` hashing, and 2-slot `treg_t.tb2`; verified on iPhone 18 Pro Max (`W7AS-B592`) across `76,351` frames (`1,405 s` / 23.4 min, `thermal 0`, `0` crashes, `0` `[RED]` lines, `2.83–3.06 GB` steady footprint / `3.30 GB` peak, `1.44–1.55 GB` external mapped file pages vs. `7.28 GB` before).
- Resolved: [Stuck GPU clock recovery blocked by nominal-thermal shield flags and wrong 30 fps target](../../../docs/reference/frame-rate.md#stuck-gpu-clock-recovery-blocked-by-nominal-thermal-shield-flags-and-wrong-30-fps-target) — during the 76,351-frame iPhone 18 Pro Max run, `[bowser-win]` caught AGX GPU clock droops (`2.41x–3.23x`, `90–100%` busy at `thermal 0`, `26.4–47.5 fps`) that `clock_kick_tick` missed because `NX_GOV_SHIELD_DEFER_SWEEPS` and nominal-thermal `precool` held it off, while `present interval 2` (`30 fps`) boot/movie scenes tripped a false `250 ms` kick #1 and three false `slowdown episode` runs against `60 fps`.
- Resolved: [Periodic `dtt=9` pool-table rebuilds (`trans_ovf`) and `SHADER_CODE` pool churn](../../../docs/reference/frame-rate.md#periodic-dtt9-pool-table-rebuilds-trans_ovf-and-shader_code-pool-churn) — all 20 `slow pool_walk` spikes (`10.37–16.25 ms`, every `256` submissions / `51` frames) were `dtt=9` `np=trans_ovf` rebuilds of `4,088–5,435` retired `g_alias` buffer views, and Unreal initialized/finalized `131,072` `SHADER_CODE` pools (`247,270 MB`, ~100/s) flushing `DM_NVN_ARGS_REGCHK` via `REG_POOL` and scanning `g_treg` on Finalize.

## Driving it on the Mac

Headless runs (without `DM_WINDOW`) advance from boot into a Tartarus save using `DM_KEYS` (`A` presses across the network warning, title prompt and save slot 1 load, followed by `RS_LEFT` / `RS_RIGHT` camera sweeps and `LS_UP` movement inside Tartarus).

## Open

- Handheld mode (`DM_OPMODE=0`, the Switch 2 default on iOS unless switched to Docked in the launcher) frame rate and resolution scaling have not yet been measured on iPhone or iPad.
- iPad build is untested; later Tartarus blocks and story chapters beyond the 87-minute iPhone 18 Pro Max session remain to be tested.
