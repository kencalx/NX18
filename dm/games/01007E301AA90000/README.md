# Professor Layton and the New World of Steam (`01007E301AA90000`)

Update 1.0.1 (`v65536`), Unreal Engine 5 (`L5LT_UE`, desktop renderer `SF_GLSL_SWITCH`), Nintendo SDK 21.4.2, NVN, CRIWARE audio and movies. The host loads `main`, `subsdk0` (`NintendoSDK_movie`) and `sdk`, plus five RomFS NROs. Build only from a legally owned and acquired copy of the registered build.

On 2026-12-10, iPhone 18 Pro Max (`Apple A20 Pro`, developer build `RE26-K385`, shader chain `565e6016660a`) reached the opening airship cutscene and Steam Bison station gameplay at 30.0 fps (`0.1 W` CPU HUD, ~3.2 GB resident footprint, 5.0–5.2 GB headroom, 0 crashes).

## What it needs

| Setting | Why |
|---|---|
| `mem_reserve 0x140000000`, `mem_alias 0x118000000`, `app_pool 0xCD500000` | The NPDM declares 20 MiB of system resource memory and `main` never calls `SetHeapSize`; the existing Unreal engine-region and allocator gates fit its 62 GiB reservation request into the 4.375 GiB alias layout. |
| `sys_resource 0x1400000` | The NPDM declares 20 MiB of system resource memory. |
| `depth_mode zero` | Matches the depth convention Unreal Engine 5 selects at startup for offline pipeline bases. |
| `ghost_table 4096` | On iPhone 18 Pro Max with the default 512-entry finalized-texture table, Steam Bison station gameplay evicted 17,960 of 18,308 finalized-texture puts within 4 frames (`59.87/frame`). With `ghost_table 4096` (`DM_NVN_GHOST=4096`), 4-frame evictions dropped to `0.00/frame` across frames 300–2,100. |
| `tables_from split` | No shader tables are committed; each build's own split generates them. |

The values and exact build IDs are in [game.tsv](game.tsv).

## Found on this game

- Unreal Engine 5.5+ registers `nvn.NumBufferedFrames` (`2`) with `adrp + add x2` for the name and `adrp + add x3` for the integer (`main+0x34c99ac`), rather than `(x1, x2)`. `dm/tools/ue_ring.py` now recognizes both register pairs so `rewrite_main` reports `no ring of 3` without a false `[RED]` line.
- Nineteen compute shaders spilled their `c[2]` `imageBuffer` descriptor words to thread-local memory (`22` accesses total), and `dmsh_xlate` previously classified `c[2]` image offsets `0x120..0x158` as texture slots `32..39` instead of image slots `0..7` (producing 68,031 unanswered `Texture2D` fallback notes). `BindlessLocalMemory.cs` and `dmsh_xlate/Program.cs` now recover all 22 `imageBuffer` accesses and resolve `c[2]` image-handle type queries from the shader's image instructions.

## Open

- Finite black-pixel shader artifacts (`(0, 0, 0)`) appear on character faces and roofs in the airship cutscene and station (`0` non-finite pixels verified across frames 1,200–2,280 via `DM_NVN_MAGSCAN=none:60:100000`, and unaffected by runtime TBDR/depth/compression/barrier switches); active shader pass-dump capture (`DM_NVN_PASSDUMP=every:400`) is underway to pinpoint the exact fragment/compute shader keys.
