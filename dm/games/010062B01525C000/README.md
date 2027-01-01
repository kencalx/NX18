# Persona 4 Golden (`010062B01525C000`)

Update 1.0.2 (`v131072`), SDK 14.3.0. Atlus's own engine with CRI middleware
(CRIWARE), on NVN. Modules `main`, `subsdk0` (NintendoSDK_movie) and `sdk`. No
game-specific rewriter cuts or host rules: `main` has 5 rewrite sites and the
standard rewriter covers them.

On the Mac: the opening movie with sound, the title screen and its menu, a new
game through the first in-game notices, and the Velvet Room dialogue scene, at
60 fps (frame time p50 16.66 ms), drawing 243 render passes a frame in the
busiest scene. No `[RED]` line during a run of 9,900 frames. Not tested on the
iPhone: no IPA was built, and the touch layout is untested.

## What it needs

| Setting | Where | Why |
|---|---|---|
| `sys_resource 0x0` | [`game.tsv`](game.tsv) | the NPDM declares 0 MB of system resource: `IsVirtualAddressMemoryEnabled` is false, so `main` maps its own heap and no heap check runs |
| 3.5 GB layout: `mem_reserve 0xe0000000`, `mem_alias 0x10000000`, `mem_stack 0x10000000`, `app_pool 0xCD500000` | `game.tsv` | the provisional layout, which holds through boot and the first scene: `main` carries about 471 MB of bss, counted by the big-module rule |
| `modules main subsdk0 sdk` | `game.tsv` | `main` imports from all three; `subsdk0` is NintendoSDK_movie |
| `shader_groups /sysdat.cpk/=sysdat` | `game.tsv` | every shader is a BNSH entry under `sysdat.cpk` |
| `romfs_marker data.cpk` | `game.tsv` | the RomFS is a root of CPKs |
| `pad_layout full` | `game.tsv` | the game uses the full controller; the touch layout is untested |
| `present_trim 60` | `game.tsv` | on an iPhone 18 Pro Max (the 0.5 build, 60 fps, edge smoothing) a frame stood in the display link's queue for the whole session, so game enqueue to display was 45–49 ms; dropping one frame after 60 ticks in a row with two or more waiting brought it to 28–29.5 ms (4 frames dropped in 73 s, frame interval p99 unchanged at 17.5–21 ms, GPU 2–6 ms a frame, no audio underruns in play). The owner felt no difference in the controls. `DM_PRESENT_TRIM` in `env.txt` overrides it (0 for off). Checked only on iOS; the Mac uses it untested ([A frame that stands in the display link's queue](../../../docs/reference/frame-rate.md#a-frame-that-stands-in-the-display-links-queue)) |

## Files

- RomFS: 12 files, 9.04 GB — eleven `.cpk` at the root (`data.cpk` 7.2 GB,
  `data_movie.cpk` 1.4 GB, one per language, and the small `sysdat.cpk` that
  holds the shaders) plus `data_cri/sound/adx2/common.acf`. The packer extracts
  it as a `DMROMFS1` image (`RomFS.img`, 9.7 GB), which the host mounts
  directly.
- `main` is 5.2 MB of text with 471 MB of bss; `subsdk0` supplies the movie
  player and `sdk` the system services.
- The CPKs are decoded by `cpk.py` (CRILAYLA), so the shader split reads them
  like a folder tree.

## Shaders

- 26 shaders in total, 8 vertex and 18 pixel, all BNSH entries under
  `sysdat.cpk/shaders` (`P4G/`, `system/`, `system/posteffect/hdr/`). All
  translate and compile for Mac.
- No shader pairs and no compute shaders, so `shader_pairs.tsv`,
  `pso_pairs.tsv` and `shader_facts.tsv` hold only their headers.
- `pso_manifest.tsv` covers boot, the opening movie, the title screen and a new
  game into the first Velvet Room scene.
- **Upstream's seed rows (2026-11-28, second check):** [`pso_manifest.tsv`](pso_manifest.tsv) takes the 2 rows (0 `S`, 2 `R`, 0 `C`) of upstream NXNative's list at `53b6e312f` that it lacked (every row of upstream's list it lacked, not only the new ones: the owner confirmed owning the game on 2026-11-28; upstream's seed commits for it since `1a54371cf`: `53b6e312f`; inbox captures and recordings from upstream's players, not recorded on NX 18's devices), below its rows; the list is now 46 rows. Every row checks clean against this shader map; 5 of upstream's rows are refused by that check and left out (`--drop-invalid`), nearly all naming keys this map lacks (other game versions). 23 more have the key of a row the list already holds and are not repeated. None is a row NX 18 left out before (checked against every removal in the list's history). A first start with them on the iPhone (prepare time, footprint) is not measured.
- With no shader pair the app had no pipeline archive made offline. Since X1.0
  it gets one of [layout bases](../../../docs/reference/shaders.md#pipelines-with-a-vertex-layout-compiled-at-a-fresh-installs-prepare-step) alone: the list's 23 `R` rows give 9
  bases (`applegpu_g19p`, 2.4 s on an M4 Max); 5 rows share a base and 9 are left to
  the device (`stride`: an attribute larger than the stride of 4 `pso_desc` gives a
  constant stream, which `metal-tt` refuses). Not yet measured on a device.

## Memory

- Resident memory was 1370 MB with 1672 MB of Metal allocations at the end of a
  long run, after the game had loaded its opening scenes.

## Found on this game

- [Sticks past the Switch's circle](../../../docs/reference/services.md#sticks-past-the-switchs-circle):
  on a GameSir G8+ the character moved erratically at full stick tilt and fine
  at small tilts. Open until a device run confirms it with the clamp in place.
- [Titlekey NSP conversion fails with `invalid PFS0 magic` when a ticket leaves `+0x145` zero](../../../docs/reference/packing.md#titlekey-nsp-conversion-fails-with-invalid-pfs0-magic-when-a-ticket-leaves-0x145-zero):
  base v0 NSP's common ticket (`010062b01525c000000000000000000e.tik`) left
  `+0x145` zero with generation `0x0e` in `rights_id[15]` / `+0x146`, causing
  `nx18-fast` to unwrap the title key with `titlekek_00` until fixed to unwrap
  with the NCA header's key generation.

## Open


- The memory keys are the provisional ones; they hold through the tested route
  and were not measured further.
- Only the 1.0.2 build (`v131072`) is registered. The base 1.0.0 build and
  the 1.0.1 update are not.
- iPhone: not built, not installed, not tested.
