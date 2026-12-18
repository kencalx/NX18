# Resident Evil 7 Biohazard Gold Edition (`0400101024F7A000`)

Switch 2, Capcom's RE Engine, Havok and Wwise. SDK 20.5.15 (`Ounce`), NVN2 API 231.30. The tested NUP is named `v131072` and stores the complete build as `v0` with no display version metadata. The profile registers the main build ID in that container.

## What it needs

| Setting | Why |
|---|---|
| `modules main sdk` | These modules and the host's hooks supply the game's imports. The two other subsdks are unused. |
| `mem_reserve 0x140000000`, `mem_alias 0x118000000`, `mem_stack 0x10000000` | Unpatched startup reservations reach 38.79 GiB into the alias region (32 GiB at `main+0x5ff74d4` and 6.64 GiB at `main+0x72ba25c`). The engine-wide `OBS_RE_ENGINE_REGION` observation gate (`dm/tools/re_engine_region.py`, `dm/host/hle_svc.c`; [RE Engine's 32 GiB virtual allocator and 6.9 GiB GPU pool on Switch 2](../../../docs/reference/memory.md#re-engines-32-gib-virtual-allocator-and-69-gib-gpu-pool-on-switch-2)) adapts both at run time to `alias_room()`: native 32 GiB / 6.64 GiB on Mac, ~8.34 GiB VA / 7.32 GiB GPU cap on entitled 16 GiB iOS, and 1.25 GiB / 2.75 GiB (`+4.14 GiB` reach) on unentitled 4.375 GiB iOS or `DM_KEEP_ALIAS_CUTS=1`. The heap check reported 0.12 GiB. |
| `app_pool 0x240000000`, `sys_resource 0x1400000` | The Switch 2 application pool is 9 GiB. The NPDM declares 20 MiB of system resource, enabling virtual address memory. |
| `romfs_marker re_chunk_000.pak`, `zip_store .pak:.metallib`, `shader_groups re_chunk=sdf` | The three RE Engine PAKs contain [SDF shader definitions](../../../docs/reference/shaders.md#sdf-definitions-in-re-engine-paks). |
| `depth_mode zero` | The game selects near = 0 at NVN device initialization. |

The profile uses the shared host and rewriter. [Game profile](game.tsv)

## Mac validation

The development build ran from an empty save through first-start setup, the opening videos and the first controllable outdoor scene. The camera responded to the right-stick prompt. Peak startup reservations still reached only 38.79 GiB with the 40 GiB alias override. The run took about five minutes with the Metal HUD enabled.

On an Apple M6 Mac mini with 16 GB, macOS 27.2.1 and Xcode 27.2, the 1280×720 drawable reached **59.9 fps** in a 10-second standing sample outdoors after the camera check. The opening video reached **60.0 fps** over 10 seconds. These use display-link present targets. Median game frame time was 16.67 ms outdoors. Pipeline prebuild was off, and first-use compilation caused a 1.35 s hitch at a scene transition.

## Shaders

The split found 43,590 shaders and 81,173 variation pairs. On chain `14a172aebdec`, the gameplay build translated 43,572 shaders. The 18 rejected pixel shaders all came from `FowardVisibility` or `FowardVisibility2`, and the tested opening requested none of them. All 18 compiled into Mac Metal libraries in a focused build on chain `6cd714702b19` after the shared decoder gained support for the uniform bitmask instruction. [UBMSK](../../../docs/reference/shaders.md#ampere-bmsk-and-the-read-of-a-covered-pixel)

## Open

- Later gameplay and iOS validation remain open.
- Eight compute shaders report unresolved image handles in push constants (`c[24]`). They are FSR3's luma pyramid, local exposure, four depth downsamplers and two inpainting passes. The opening run reported no such binding error, and their behavior in later scenes or other graphics modes is unverified.
- The game enables [float blend clamp](../../../docs/reference/nvn-objects.md#float-blend-clamp-nvncommandbuffersetfloatblendclamp), which Metal cannot reproduce on floating-point overflow. The opening showed no visible artifact from it.
