# Splatoon 2

Base title ID `01003BC0000A0000`, American release 5.5.2 (`v3342336`), SDK 3.4.1, Nintendo EPD's sead / agl / gsys engine, NVN 53.313. The application loads `main` and `sdk`. [Build IDs and profile settings](game.tsv). A provisional profile from upstream NXNative (`d83dfa646`, 2026-11-27), taken for other players before the X2.0 release; the owner has not got this game.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build (update 5.5.2, `v3342336`, `main` `592c7051…`); no other version is registered. The packages upstream used also held DLC indices 1, 2, 5, 100 and 101; at start the game mounts index 101's content.
- Not run on NX 18, on the Mac or the iPhone. Everything under [Upstream's results](#upstreams-results) is upstream's.
- The shader tables are upstream's, made by its splitter. NX 18's splitter reads the same archives (the SARC byte order and agl's fallback archives, [below](#found-on-this-game)), but its tables for this game have not been compared with these; a build that finds a difference stops with a red line.
- iPhone and iPad: untested anywhere. The heap the game asks for is large (`0xC9400000` bytes, about 3.1 GB, in a 4 GiB guest reservation): check the log's `[mem] guest memory` line and the footprint first.
- The prewarm list (`pso_manifest.tsv`) holds 364 of upstream's inbox captures of 1.0.0, the ones whose shaders 5.5.2 has; the other 125 are left out.

## Upstream's results

On an Apple M6 Mac mini (16 GB, macOS 27.2.1) the game rendered character creation and the opening tutorial and played audio. With only part of its shaders compiled, the tutorial's 3D scene was black behind the instructions; with all 74,547 the alley, the Inkling, the reticle and the balloon drew. A tilt of the virtual controller raised the view and the tutorial went on to the ZR shooting prompt. Standing at the aiming prompt, frames took 16.67 ms at p50 and 16.73 ms at p95 over 300 frames.

The host logs one same-pass feedback warning for `Blitz_Proc`'s shader `0be625d3c994c796`, which binds a 2D texture to an array input while it draws to it; the aiming scene still draws. Its effect on ink, the later single-player areas, DLC, multiplayer and the iPhone is open.

## Profile and controls

The NPDM declares no system resource. The full virtual gamepad (`pad_layout full`) gives iPhone players a right stick for aiming. The Mac tutorial uses gyro input: on a keyboard, turn on **Controls → Right Stick Motion** (⌘⇧G) and tilt the virtual controller with Shift and the arrow keys; WASD moves, J confirms, C fires.

## Files and shaders

- The merged RomFS has 10,141 files, about 5.43 GiB.
- The shader split finds 74,547 keys and 51,475 variation pairs, among them 19 compute and 15 geometry shaders. agl's three fallback archives give no Switch shaders.

## Found on this game

- [System gameplay recording with a work buffer](../../../docs/reference/services.md#system-gameplay-recording-with-a-work-buffer): the start stopped until the recording hook took the older SDK entry point (in NX 18 since upstream `a383253ae`).
- [SARC byte order and agl fallback archives](../../../docs/reference/shaders.md#sarc-byte-order-and-agl-fallback-archives): the split stopped on the big-endian SARCs and the `.sharcfb` members; the fix changes no table or package.
