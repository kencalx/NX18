# WarioWare: Move It! (`010045B018EC2000`)

Upstream NXNative's profile ([`e5b4feb4d`](https://github.com/seedds/nxnative/commit/e5b4feb4d)), ported for other players. Not run on NX 18: what follows under "Upstream's results" is upstream's.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build: the base game 1.0.0 (`v0`, `main` `79649021…`); no other version is registered.
- No shader tables are committed: each build takes them from its own shader split (`tables_from split`) and checks the prewarm list against that map.
- iPhone and iPad: untested on NX 18. Check the log's `[mem] guest memory` line and the footprint first.
- The game is played with motion: on the Mac, pair a left and a right Joy-Con over Bluetooth ([An original Joy-Con's sensors are read by the host](../../../docs/reference/services.md#an-original-joy-cons-sensors-are-read-by-the-host)). Microgames that use the right Joy-Con's IR camera cannot work: the host reports it unconnected ([IR camera reported unconnected](../../../docs/reference/services.md#ir-camera-reported-unconnected)).

## What it needs

| Setting | Why |
|---|---|
| `sys_resource 0x1000000`, `mem_alias 0x118000000` | The NPDM declares 16 MiB of system resource. Startup calls `StandardAllocator::Initialize` (return address `main+0x10c358c`) to reserve 60 GiB and maps 1.87 GiB in its first 15 seconds; the host's allocator handling gives it 4.06 GiB of address space on the iPhone layout ([StandardAllocators over 12 to 62 GB of address space](../../../docs/reference/memory.md#standardallocators-over-12-to-62-gb-of-address-space)). The `sdk` is Batman: Arkham Knight's build, under the shared [address-region rules](../../../docs/reference/memory.md#the-sdks-address-region-node-area) |
| `depth_mode zero` | The game sets the near plane to zero and the window origin to upper left: prebuilt pipelines use the `main0_z` vertex entry, as live rendering does |

## Upstream's results

- Bezel Engine archives and the module and movie scans: 27,773 shader stages (5,383 vertex, 22,359 pixel, 12 geometry, 19 compute) ([BNSH in Bezel Engine archives](../../../docs/reference/shaders.md#bnsh-in-bezel-engine-archives)). Xcode 27.2 compiled all of them for macOS and iOS; the Mac host built all 75,408 pipeline bases (3 min 47 s on an M4 Pro).
- On an Apple M4 Pro (macOS 27.2.1): a fresh save played the VP9 opening movie, reached the title and the mode menu, made a save and reached Wario's Choo Choo stage on the one-player Story map; the title held 16.67 ms median frame time (60 fps) at 1600 × 900, no audio underrun, no red line. The standalone Mac app drew its opening safety screen; the unsigned IPA passed its archive and bundle checks. No device run.
- In the Mac window J sends A and K sends B.

## Open

- Joy-Con motion in the Choo Choo tutorial, later microgames, Party mode, and any iPhone or iPad run.
