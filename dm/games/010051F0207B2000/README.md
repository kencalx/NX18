# Tomodachi Life: Living the Dream (`010051F0207B2000`)

Upstream NXNative's profile ([`cec5ff248`](https://github.com/seedds/nxnative/commit/cec5ff248)), ported for other players. Not run on NX 18: what follows under "Upstream's results" is upstream's.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build: update 1.0.2 (`v131072`, `main` `a1efe1b6…`) over the base game; no other version is registered.
- No shader tables are committed: each build takes them from its own shader split (`tables_from split`) and checks the prewarm list against that map. `main`'s compute shaders need the [control-first descriptor reader](../../../docs/reference/shaders.md#control-first-shader-descriptors-in-main), which this port brings.
- iPhone and iPad: untested on NX 18. Check the log's `[mem] guest memory` line and the footprint first. The touch controller starts on the full layout: the island tutorial uses both sticks.

## Upstream's results

- Original Switch release with update 1.0.2 (`v131072`), Nintendo SDK 20.5.3, Nintendo EPD's sead, agl and gsys, NintendoWare G3d2, Ui2d and Vfx2. The host loads `main` and `sdk`.
- The NPDM declares no system resource. The game asks for a 3.14 GB heap at startup, within the profile's 3.25 GB heap region.
- NVN 55.15, an upper-left origin and GL depth (`near = -w`); a 1920 × 1080 swap chain, presenting every second refresh at 60 Hz (30 fps).
- Most shaders come from the compressed `Shader`, `Lib`, `Effect` and `Layout` resources. `main` carries more programs, among them compute shaders whose code areas relocated descriptors name. With the descriptor reader fixed, upstream's full Mac and iOS builds each translated 14,469 shaders with no failure.
- On an Apple M4 Pro (macOS 27.2.1, Xcode 27.2): the first-run clock and region screens and the interactive island tutorial; settled 300-frame samples on the island held 30 fps (33.33 ms p99) at about 2.4 GiB footprint. The ad-hoc-signed Mac app reached the island in the same route. The unsigned IPA passed its ZIP check; no device run.
- On the Mac keyboard J confirms and K goes back; WASD moves the cursor and Shift with the arrow keys the camera (the left and right sticks).

## Frame rate (upstream 8a40b9685)

The profile targets 60 fps (upstream's change and upstream's measurements; not run on NX 18). The game normally asks NVN to present every two refreshes, and its update clock advances by the same two ticks. Forcing one refresh only at NVN doubled game speed. Lowering the game's own minimum gave 60 fps at normal speed on the test Mac, but the native controller kept advancing one tick under injected present delays because it measured CPU time before present.

The game's interval controller now takes the [host's frame step](../../../docs/reference/frame-rate.md#a-fixed-frame-step-plays-in-slow-motion-on-a-slow-mac) and applies it through its existing interval store. The same value reaches the game's update clock, including when the host falls back to longer intervals. `DM_FPS_TARGET=0` selects the game's original controller. The rewrite finds the same function in 1.0.0 and 1.0.2 without a build ID or fixed module offset. Builds without a match keep the original pacing.

On the M4 Pro, version 1.0.2 held 59.7 fps over ten settled seconds on the island tutorial, up from 30.0 fps at the stock cap. Median on-screen intervals went from 33.33 to 16.67 ms. The signed Mac app advanced 30.00 s of game time in 30.00 s of wall time over 1,800 settled frames. An injected 25 ms delay before each present brought the output to 30.0 fps and the update clock took two ticks per frame, keeping pace with wall time. The 1.0.0 match was verified offline.

## Found on this game

- [Control-first shader descriptors in main](../../../docs/reference/shaders.md#control-first-shader-descriptors-in-main).
- Upstream's earlier bring-up of 1.0.0 found a [jump-table register tracking error](../../../docs/reference/rewriter.md#vector-registers-read-as-writes-of-the-jump-table-index) and an [adjustable clock snapshot crash](../../../docs/reference/services.md#steady-clock-clock-snapshots-and-user-clocks); NX 18 has both fixes.
- The island tutorial reaches the [Metal texture mip limit](../../../docs/reference/rendering.md#texture-fields-metal-refuses): a 128 × 256 texture asks for 15 levels and the host keeps the nine Metal supports. Not compared with the console.

## Open

- The standalone 1.0.0, Mii creation, later play, and any iPhone or iPad run.
