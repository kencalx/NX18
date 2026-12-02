# MARVEL vs. CAPCOM Fighting Collection: Arcade Classics (`010069301E220000`)

The Japanese Switch release, update 1.0.4 (v262144) over the base game (v0), SDK 16.2.4, Capcom's MT Framework, NVN. Modules `main` and `sdk`. RomFS is 904 files, 3.19 GB, all under `nativeNXx64/`: 619 MT Framework `.arc` archives (2.94 GB) and 277 `.opus` sound files. The standard host and rewriter run this build with no game-specific fix: no shader overrides, rewriter cuts or host changes. The profile is the NSP script's provisional one with `depth_mode zero` added ([What it needs](#what-it-needs)). Its sister collection on the same engine and SDK is [CAPCOM FIGHTING COLLECTION](../01002DD016E50000/README.md).

Only this build is registered: `main` `971cb339cd6c461bde83a2eeba8ec9ae` of the Japanese 1.0.4. The base game alone, another update, or another region's files under this title ID (other build IDs) are built by the NSP script from a derived profile, with that version's build row and its own split's shader tables; files under another title ID get a provisional profile of their own. None of those was run. Every build reads the game from the player's own legally owned and acquired game files.

On an iPhone 18 Pro Max (owner, 2026-12-02, build 378c06140, chain d3bd483e954f, built through NX Play from the provisional profile, Quality preset, MetalFX upscaling and CMAA2 edge smoothing on, an OhSnap MCON controller, plugged in): about 11 minutes (663 s of log, 36,743 frames) of play, which "ran very well". 60.0 fps on 533 of the 605 one-second power ticks and 59.x on 53; frame time p50 16.54 to 16.96 ms over the 300-frame windows, GPU p50 3.0 to 13.5 ms (median 9.0) for the game's 1920×1080 picture; 220 of 36,520 frames dropped on screen, 80 of them discarded. CPU about half of one core, all of it on efficiency cores; thermal state 0 throughout. Sound played with 0 underruns; 12 save commits, sent to the NX 18 folder. Footprint 577 MiB at the start, 1,124 MiB at its highest. The six frames longer than a second (1.9 to 7.1 s) are the app out of focus, not the game. The log's red lines are under [Open](#open). Not run on the Mac.

## What it needs

| Setting | Where | Why |
|---|---|---|
| 3.25 GB layout: `mem_reserve 0x100000000`, `mem_alias 0x10000000`, `mem_stack 0x10000000`, `app_pool 0xCD500000` | [`game.tsv`](game.tsv) | the provisional layout, which holds: `main` sets a heap of at most the pool − 64 MB, and the game asks for 3.13 GB of the 3.25 GB heap region |
| `sys_resource 0x0` | `game.tsv` | the NPDM declares 0 MB of system resource: `IsVirtualAddressMemoryEnabled` is false, as on Horizon |
| `mem_used 0x5000000` | `game.tsv` | the rewritten modules exceed the default 64 MB (the NSP script's value after the rewrite) |
| `shader_groups /nativeNXx64/=nativenxx64` | `game.tsv` | every shader is in the one SPK package of `nativeNXx64/sa/NX_64/root.arc` |
| `depth_mode zero` | `game.tsv` | the one key the provisional profile lacked: the game calls `nvnDeviceSetDepthMode` with near = 0 (the run's log: `depth mode: near=0, vertex shaders use the main0_z entry`), so the pipeline bases made before it runs are made for that mode, as CAPCOM FIGHTING COLLECTION's are |

`name`, `ipa` (`MarvelVsCapcomFightingCollectionArcadeClassics.ipa`), `romfs_marker` and `zip_store` are the provisional profile's. No `patches.py`, no `post_aa`, no `pad_layout` (the 2D default).

## Shaders

- 216 shaders (108 vertex, 108 pixel), the [MT Framework shader package](../../../docs/reference/shaders.md#spk-shader-package-in-an-mt-framework-arc) of `root.arc`, 108 vertex / pixel pairs, no compute shader, no key conflict. The tables are the split of the owner's build (chain d3bd483e954f); the run asked for no shader the package lacked.
- The [prewarm seed](pso_manifest.tsv) holds the 73 render pipelines the owner's run built in play (`pso_user.tsv`, 2026-12-02; `dm/tools/tests/test_pso_seed_mvc.py`). That run started with an empty list and spent about 1.4 s in all making pipelines on the submit thread, 28 long frames of 25 to 114 ms; a build with the seed has them before the first frame. The run's 5 `K` rows (one-draw pass pairs without a pass-as-compute kernel) are set aside, as in NX 18's other phone imports.

## Found on this game

Nothing new. It is the first device log with the first-victim report of [Innocent-victim GPU errors said nothing of what ran beside them](../../../docs/reference/rendering.md#innocent-victim-gpu-errors-said-nothing-of-what-ran-beside-them) ([Open](#open)).

## Settings

- **Anti-aliasing off in every preset** (`preset battery DM_POST_AA=off`, `preset quality DM_POST_AA=off`; owner, 2026-12-02): the picture is pixel art, and edge smoothing found an edge at nearly every pixel while adding 2.3 to 7.6 ms of GPU time a present. A player can still turn it on in Custom.

## Open

- **Innocent-victim GPU errors, 72 in 11 minutes.** From 126 s on, 72 submissions came back `Discarded (victim of GPU error/recovery) (00000005:kIOGPUCommandBufferCallbackErrorInnocentVictim)`, and at least 8 segment command buffers with them (that line is logged 8 times at most): none in the first 125 s, 39 between 125 and 245 s, then 33 more, about one every 12 s, to the end. What the log says of them:
  - Nothing in it points at NX 18's own work as the faulting command buffer. Every one of the host's command buffers reports its error (submission, segment, upload batch, one-off, offscreen present, display), and a submission that is not a victim also logs its details and `state of the failed submission`: there is no such line, no hang, timeout or page-fault error, no `Ignored` error (the system's answer to a queue that keeps causing errors), no stall dump and no GPU-lost stop. No display, upload or one-off command buffer was ever a victim.
  - The first-victim report (fence 6083): 1 fence behind, 1 main command buffer in flight, no upload batch pending, 1 present on the GPU, the residency commit worker idle, no movie and no video decoder, thermal state nominal, no render target released. The victim's own GPU span was 12 ms. That frame (6081) made one new pipeline on the submit thread (28.6 ms); only one other of the 72 fell beside a long frame.
  - Frame pacing does not show them: 60 of the 62 one-second ticks with an error ran at 60.0 fps, and the GPU probe's fixed job stayed at its usual times. They came in Picture Fit, Fill and Stretch alike, with MetalFX running and after its scaler was released, before and after CMAA2's lists grew. The seconds with an error had somewhat more GPU work (584 against 532 ms/s).
  - The cost is the discarded frame's picture: 80 frames discarded on screen in the run. The owner saw nothing wrong.
  - So it reads as another GPU client's fault (another process, or system work in this one that NX 18 does not commit), which the log cannot name. Two things stay unexplained: that rate is far above the few of [Fire Emblem Fortune's Weave and Ocarina of Time](../../../docs/reference/rendering.md#innocent-victim-gpu-errors-said-nothing-of-what-ran-beside-them), and it began two minutes in. Next: whether a second run has them at all, and the phone's own records of that time (Settings, Privacy & Security, Analytics & Improvements, Analytics Data: a GPU event or restart report of 2026-12-02 08:35 to 08:44, if one was written, names the process at fault). One log gap seen on the way: the indirect-count wait's command buffer (`nvn_mtl.m`) reports no error; this game's log gives no sign it was used.
- **Audio device silent for 258 and 336 ms (two red lines).** Both fall on `oe focus state → 2`, the app going out of focus (471 s, 660 s); the AudioUnit restarted at once both times, and every callback window of the run has 0 underruns. The watchdog did its work; nothing to fix. The red line for a stall that begins with a focus loss could be a plain one.
- **CMAA2's lists ran full once (one red line, 177 s).** The lists start sized for blend items on 25 % of the pixels; one present wanted 1,806,925 items (87 % of 1920×1080), was left partly unsmoothed, and the lists were made for 100 % from the next present on (20.8 → 32.7 MB): it cannot happen twice in a run. Nothing to fix. It showed that edge smoothing finds an edge at nearly every pixel of this picture, so Anti-aliasing is now off in every preset ([Settings](#settings)); with it off by default, this cannot recur unless a player turns it on in Custom.
- The Mac: not run. Balanced and Battery Saver: not run.
- Which of the collection's seven games were played is not in the log; online play, local wireless, the museum and the other languages are untested.
- Footprint rose from 577 to 1,124 MiB over the run (444 shared textures at the end); whether it levels off was not seen in 11 minutes.
