# Technical: what makes NX 18 different

NX 18 turns your legally owned and acquired Switch and Switch 2 games into native apps for iPhone, iPad and Mac. This page explains how, for readers who want more than the feature list. The deep references are in [development.md](development.md) and [reference/](reference/).

## Why NX 18?

There are several good projects in this space, and NX 18 builds on one of them: it is a fork of NXNative, and its upstream contributors are credited for every fix it carries. What NX 18 adds is a particular set of priorities:

- **It feels like a console.** A Gate before every game, presets tested per game, Vitals, controller navigation everywhere, your Profile, a TV view, and NX 18 Beam on the Mac to build, install and play from your couch.
- **One ecosystem across your devices.** Your saves, Profile, controls and touch layouts follow you between iPhone, iPad and Mac through the NX 18 folder in iCloud Drive; your screenshots and recordings land in Beam's Album; Beam builds and installs for all of them; and the TV becomes part of it too. Pick up on the Mac where you left off on the phone.
- **Great on the big screen.** Connect your iPhone or iPad to a TV with an HDMI adapter or a dock, or use AirPlay (which adds some latency), and play with Bluetooth controllers or wired ones through a dock. The Gate draws in 16:9 on the TV while your phone keeps the touch Gate. See [the best big screen setup](playing.md#best-big-screen-setup).
- **It's tuned for the device in your hand.** Separate builds for the A20 iPhones, the M-series iPads and the Mac, each compiled for its own CPU and carrying its own GPU's pipelines.
- **Efficiency is a pillar, not an afterthought.** Dynamic Fit fits each game to the device's power, heat and memory, so a session lasts longer and runs cooler, and work that changes nothing is skipped.
- **Accuracy is checked, not assumed.** Shader translation is swept against NVIDIA's own tools, and every change runs through thousands of tests.
- **Your controls, your way.** Button layout, sticks, motion and a full touch layout editor, per game or for all your games, set up on the device or in Beam.
- **Few settings, sensible defaults.** Each game arrives set up the way it was tested; you change only what you want.
- **Open and on the right side of the line.** MIT-licensed, and built only for games you legally own and acquired: no games, keys or mods included.

If another project suits you better, that's fine too. NX 18 is for players who want these things together.

## Not an emulator

- **The game's own code runs natively.** Switch and Switch 2 games are ARM64 code, and so are Apple's chips. NX 18's rewriter (`dm/tools/patch_nso.py`) patches each game module once, at build time, where the console and an Apple device differ: system calls, memory ordering, the few instructions iOS does not allow. The result is linked into the app and runs directly on the Apple CPU. There is no instruction-by-instruction interpreter and no just-in-time compiler.
- **The console's system is replaced, not imitated cycle by cycle.** The host (`dm/host`) stands in for the Horizon kernel and the services games call: threads, memory, the file system with transactional saves, controllers, audio and movies.
- **The graphics API is translated to Metal 4.** Games draw with NVN, the console's graphics API. NX 18 records each frame's NVN commands and replays them through Metal 4: command queues, argument tables, residency sets, stage-scoped barriers and offline pipeline archives.

## Shaders, checked for accuracy

- **Translated ahead of time.** A game's GPU programs are Maxwell SM53 code (Switch) or Ampere SM86 code (Switch 2). NX 18 translates every one to the Metal Shading Language at build time and compiles them into Metal libraries for each target GPU, so nothing is compiled during play.
- **Ready-made pipelines.** Each build carries a pipeline archive made for the device's GPU, plus a prewarm list recorded from real play, so first starts and new areas hitch less.
- **Checked against NVIDIA's own tools.** The translator's decoding was swept against NVIDIA's disassembler (`nvdisasm`) for both architectures: every opcode, compared with NX 18's decoder tables, over the shaders of 28 games (about 666 million instruction words). No wrong decodes were found. Details: `reference/shaders.md`.

## Built for the A20

The iPhone build is compiled for the A20 itself (`-mcpu=apple-a20`), not for a generic ARM64 target. Measured in the host and graphics code:

| Feature | What it does | How NX 18 uses it |
|---|---|---|
| **CSSC** (common short sequence compression) | Single instructions for min, max, absolute value, population count and trailing-zero count | The compiler emits 1,648 of them in NX 18's host and graphics code. Of the chips NX 18 supports, only the A20 has them: the M4 does not |
| **LSE** atomics | Single-instruction atomic add, swap and compare-and-swap | 2,734 in the host, for the many counters and queues the replay threads share |
| **RCPC** | Release-consistent loads with cheaper ordering | 474 in the host, where threads hand work to each other |
| **WFET** | Wait for an event with a timeout | The short waits between NX 18's worker threads sleep the core instead of spinning |
| **SME2 / streaming SVE** | A wide matrix unit beside the CPU cores | Measured for large copies and built behind a switch (`DM_SSVE_COPY`); off by default, since `memcpy` was faster in real use |

The graphics side uses the newest Apple GPU family (Apple10, shared by the A19, A20 and M5):

- **Depth bounds test** for the games that ask for it.
- **Three-channel buffer texture formats**, read natively instead of as zeros.
- Mesh and object shaders for geometry shaders, `simdgroup_matrix` for the Switch 2's matrix instructions, MetalFX for upscaling and frame generation, lossless texture compression, and placement sparse heaps for streaming worlds.

The whole build is profile-guided (PGO): the compiler lays out the hottest code from a profile of real play, and a check in the test pass says when that profile needs retraining.

## Dynamic Fit

A Switch game was made for a fixed console with a fan and a power cable. **Dynamic Fit** is NX 18's engine for fitting it onto a phone, tablet or laptop:

- **Presets that were tested.** Battery Saver, Balanced and Quality are fixed per game, set from runs on real devices. Custom keeps your own settings.
- **Frame-rate fitting.** A game that can't hold 60 fps steps to a steady 40 or 30 instead of stuttering. It holds 30 in Low Power Mode and Battery Saver. Games with a frame step NX 18 controls keep their game speed exact at any rate.
- **The heat ladder.** As the device warms, Dynamic Fit steps the frame rate down (to 40, then 30, where the game can take it) before iOS has to slow the whole device, and steps back up when it cools. It watches the system's thermal state and the CPU and GPU clocks.
- **Memory care.** iOS ends apps that use too much memory. Dynamic Fit releases what nothing will read again (render targets drawn over, idle textures, staging blocks) when iOS asks, and marks packaged textures as purgeable in the background, so a game is far less likely to be closed.
- **Auto scaling.** Where a game supports it, the resolution follows the load, so the frame rate stays steady in heavy scenes.

## Under the hood

The parts of NX 18 that do the heavy lifting, for readers who want the details.

### The NVN-to-Metal 4 replay engine
- **Record and replay on dedicated threads.** The game's NVN command buffers are recorded into compact, cache-line-aligned 128-byte records (`rec_t`) and replayed on a submit thread, with Metal encoding split onto its own encode thread, so translation and encoding overlap with the game's CPU work.
- **Incremental argument encoding.** Argument tables and argument blocks carry generation counters, so a block is re-encoded only when a binding it holds actually changed.
- **Write-sequence dirty tracking.** CPU writes to the game's GPU memory pools are tracked by range with per-range write sequences. A texture whose backing range took no write since it was last seen is skipped outright, so the per-submission check reads a few thousand pages instead of scanning every bound texture.
- **Memoized raw-pointer discovery.** Guest GPU addresses are resolved against a small cache of the last pools found, validated by the pool generation, so nearly every lookup skips the lock and the hash.
- **Pass-as-compute.** Single-draw full-screen passes, the common post-processing case, are re-emitted as compute kernels (`dmsh_pcomp`), which skips render-pass setup and tile load/store traffic entirely.
- **Stage-scoped barriers.** Metal 4's per-stage barriers order only the stages that depend on each other; every all-stages barrier that remains is documented with the reason it must stay wide.
- **Same-pass feedback from the tile.** Draws that sample the attachment they render to read it from tile memory through framebuffer fetch instead of copying the attachment for every draw.

### Memory and residency
- **Residency sets with asynchronous commits**, so making resources resident never stalls the submit thread.
- **Placement sparse heaps** with 64 KB pages for the streaming worlds of open-world games.
- **Lossless texture compression** on by default, and lossy compression of selected colour targets in Balanced and Battery Saver.
- **Bandwidth trimmed at the tile:** dead depth/stencil stores dropped, don't-care loads where a pass clears, resolve-only MSAA attachments.
- **Zero-copy paths:** GPU deswizzle straight from no-copy buffers, VideoToolbox hardware video decode, and integer vertex inputs shadowed on the GPU, so the CPU rarely copies or converts in steady play.
- **Memory-pressure tiers:** render targets drawn over, idle live textures past a footprint cap, and upload staging blocks are released under pressure; packaged textures become purgeable in the background.

### Pipelines and shaders
- **Offline pipeline archives** built with `metal-tt` for each target GPU (`applegpu_g19p` for the A20 Pro, separate archives for M3/M4/M5 iPads and every Mac family), with a crash guard that falls back to on-device builds if an archive misbehaves.
- **Prewarm lists** recorded from real play, built in the background before they're needed.
- **Function specialization** through Metal 4's `MTL4Compiler`, MSL 4.1 at relaxed math, and NVIDIA `nvdisasm`-checked translation of every Maxwell SM53 and Ampere SM86 instruction the games use.

### Frame pacing and presentation
- **`CAMetalDisplayLink` pacing** on its own real-time thread, with ProMotion- and variable-refresh-aware link rates and display-mode matching in full screen.
- **Present snapshots and present repeat:** the screen never samples a texture the game is still writing, and a frame the game holds is shown again rather than dropped.
- **MetalFX:** temporal and spatial upscaling, and frame interpolation for 30 → 60 fps frame generation.
- **GPU clock care on the Mac:** a clock keeper that holds the GPU out of its lowest performance state when a light game would otherwise let it collapse.

### CPU, threads and the scheduler
- **Real-time scheduling done Apple's way:** the threads that drive a frame use time-constraint policies and join an audio workgroup (`os_workgroup`) with a per-frame deadline, so the CPU performance controller sees the frame's real deadline.
- **Futex-style waits** through `os_sync_wait_on_address`, parked yields, and WFET timed waits, instead of spinning.
- **Per-role P-core/E-core accounting** of time and energy for every host thread, which is what Vitals and the heat ladder read.
- **False-sharing elimination:** the hottest shared words and every hand-off record sit on their own 128-byte cache lines.
- **The rewriter's memory model:** the guest's exclusive load/store pairs are upgraded to acquire/release forms (`ldaxr`/`stlxr`) to match Apple's weaker memory ordering, and guest spin loops become spin gates.
- **Profile-guided optimization** across the whole host, retrained from real play, with a staleness check in the test suite.

## Efficiency is a pillar

- Work is skipped where nothing changed: unchanged textures aren't uploaded again, unchanged argument blocks aren't re-encoded, and checks that would scan memory every frame follow write counters instead.
- Threads that drive the frame declare their real-time needs to iOS through an audio workgroup, so the scheduler places them well without NX 18 pinning cores.
- Shared data the threads hand to each other sits on its own 128-byte cache line, so cores don't fight over it.
- The picture is drawn at the game's render size, and the display scales it to the screen.
- **Per-device builds:** the iPhone 18 family, the iPhone Duo and the iPad mini 8 get the A20 build; M3-and-later iPads their own; every Apple silicon Mac its own. Each carries only its own GPU's pipelines.

## On your Mac too

The Mac build runs the same code, with macOS Game Mode, ProMotion-aware display pacing, and NX 18 Beam to build, install and manage your games.

NX 18 includes no games, keys or mods. You bring your own legally owned and acquired games.
