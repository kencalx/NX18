# Hogwarts Legacy (`0100F7E00C70E000`)

Upstream NXNative's profile ([`fb7c1a308`](https://github.com/seedds/nxnative/commit/fb7c1a308), 60 fps target from [`600fefedf`](https://github.com/seedds/nxnative/commit/600fefedf)), ported for other players. Not run on NX 18: what follows under "Upstream's results" is upstream's.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build: the original Switch release with update 1.0.5 (`v327680`, in-game build 1396612, `main` `0c00fc37…`); no other version is registered. The host loads `main`, `subsdk0` (NintendoSDK_movie) and `sdk` and mounts the five add-on packages.
- No shader tables are committed: each build takes them from its own shader split (`tables_from split`) and checks the prewarm list against that map. The global shader archive and the three Phoenix material archives decode through the game's Oodle.
- iPhone and iPad: untested on NX 18. Check the log's `[mem] guest memory` line and the footprint first.
- The full touchscreen controller (`pad_layout full`): movement and the camera each have a stick.

## What it needs

| Setting | Why |
|---|---|
| `sys_resource 0x1000000`, `mem_alias 0x118000000` | The NPDM declares 16 MiB of system resource. The game asks for a 62 GiB engine region, in which Unreal's allocator reserves 37 GiB; the host's allocator takes its place ([Unreal's FMallocBinned3 replaced by the host allocator](../../../docs/reference/memory.md#unreals-fmallocbinned3-replaced-by-the-host-allocator): UTF-8 name, UE 4.27 with async trim, getter slot 23), and the engine gets 4.06 GiB on the iPhone layout. Without it the Mac boot crashed before `nnMain` |
| `depth_mode zero` | The game selects near-zero depth and an upper-left origin |
| `fps_target 60` | The game's own present interval is two refreshes on a 60 Hz display. At 60 the shared Unreal controls set `t.MaxFPS` and both copies of `rhi.SyncInterval` (one refresh), found by name in the game's variable registrations ([Unreal's frame limit and present interval, found by name](../../../docs/reference/frame-rate.md#unreals-frame-limit-and-present-interval-found-by-name)). The launcher keeps 30 fps |

## Memory and graphics

- The split deduplicates 81,072 records to 65,047 shaders (upstream).
- The translator restores 55 buffer-texture fetches from spilled handles across seven compute shaders (`36d87a5a42ce2919`, `3db1a2ead62c880c`, `4ee4eac24c282bfc`, `68a7fd62118b23dd`, `76df6b03f49b4a63`, `993402ed7006564c`, `e23438faa27dc186`); none of them was in upstream's pipeline record from setup through the first gameplay check. [Buffer-texture handles spilled to thread-local memory](../../../docs/reference/shaders.md#buffer-texture-handles-spilled-to-thread-local-memory).
- Compute shader `329b62f64273d64b` had an unresolved storage binding, `cp_s4`, from literals at `c[1]+0x48`. The translation now keeps its driver storage bindings and looks the other addresses up in the GPU memory pool table; upstream's host accepted the rebuilt shader and Metal made its pipeline on an M4 Pro. [Embedded shader constants treated as storage-buffer addresses](../../../docs/reference/shaders.md#embedded-shader-constants-treated-as-storage-buffer-addresses).
- All 2,440 `SAM`/`RAM` regions in the shader archives are zero-gradient cube shadow comparisons, in 97 pixel and 77 compute shaders. In upstream's Maxwell test with a depth cubemap and lane zero of each quad disabled, the old translation gave zero for all 24 lanes that should pass on an M4 Pro, the new one the expected result for all 32. [Zero-gradient cube comparisons between SAM and RAM](../../../docs/reference/shaders.md#zero-gradient-cube-comparisons-between-sam-and-ram).
- The game also asks for its server environment without `nsd` ([Server environment queries without nsd](../../../docs/reference/services.md#server-environment-queries-without-nsd)).

## Upstream's results

- On an Apple M4 Pro (macOS 27.2.1, Xcode 27.2): the full shader library reached the WB Games license screen through the display language, audio language and accessibility options (left stick moves the cursor, A selects, Y continues), at 30 fps (33.34 ms p99), about 2.5 GiB footprint, no audio underrun. The player then completed setup and reached the first controllable gameplay with saves committed and no red line, at about 24 fps and 3.2–3.6 GiB in steady samples of that run.
- 60 fps target: the opening sequence from the same copied save went from 30 fps at the original interval to 59.8–60.0 fps (p99 33.34 → 16.67 ms); the camera tutorial in the first playable scene held 60.0 fps for two consecutive 300-frame samples with no dropped frames, and the game saved its next checkpoint.
- A stall on the language screen came with the window losing focus: presents resumed when it returned (the game's focus pause).
- After the storage and cube comparison fixes the Mac host produced 882 frames without a red line on a test save. An unsigned arm64 IPA for iOS 26.0 or later built; no device run.

## Open

- Any NX 18 run; iPhone and iPad gameplay, later areas and a base-game-only start. Upstream's first gameplay check reached neither the storage-binding shader nor the cube shadow comparisons.
