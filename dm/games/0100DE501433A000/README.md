# Tetris Effect: Connected (`0100DE501433A000`)

Upstream NXNative's profile ([`beb6fa387`](https://github.com/seedds/nxnative/commit/beb6fa387)), ported for other players. Not run on NX 18: what follows is upstream's note and upstream's results. Build it only from your legally owned and acquired copy of the registered build.

The [game profile](game.tsv) registers Switch base 1.0.0 (`v0`, Unreal Engine 4.26.2, Nintendo SDK 10.4.0, NVN 53.313) and update 2.0.2.2 (`v1310720`, Unreal Engine 4.27, Nintendo SDK 13.3.2, NVN 55.15). Both use Wwise. The host loads `main`, `subsdk0` (NintendoSDK_movie) and `sdk`.

## Offline startup

The host declines to load `nro/EOSSDK-Switch-Shipping.nro` ([Online SDK handling](../../../docs/reference/services.md#online-sdks-in-nros-are-never-loaded)). The game mode looks up the `RedpointEOS` online subsystem and dereferences its null result to register a delegate. The [rewriter stub](patches.py) checks the result before allocating the delegate and takes the original epilogue when the subsystem is absent, while preserving the registration path when present. (Upstream NXNative [`2a00fe3850`](https://github.com/seedds/nxnative/commit/2a00fe3850) retired the stub after enabling EOS NRO loading; NX 18 keeps the stub while EOS NROs remain refused.)

## Memory and shaders

The NPDM declares 80 MiB of system resources. Unreal requests a 62 GiB address region at startup. The shared region gate grants 4.0625 GiB with the profile's 4.375 GiB alias region, and the shared FMallocBinned3 replacement uses a host malloc zone. [Unreal's engine address region](../../../docs/reference/memory.md#unreals-engine-address-region-and-its-options) · [Unreal's allocator](../../../docs/reference/memory.md#unreals-fmallocbinned3-replaced-by-the-host-allocator)

`TetrisEffect/Content/Paks/` holds a version 11 pak and version 2 IoStore containers. The existing shader split extracted 12,162 unique stages from the game's files (2,160 vertex, 9,280 pixel, 683 compute and 39 geometry). All 12,162 passed the Mac shader build, with zero undecoded binding slots. The game sets NVN near depth to zero.

## Update 2.0.2.2

Update 2.0.2.2 (`v1310720`) moves to Unreal Engine 4.27, Nintendo SDK 13.3.2 and NVN 55.15 while keeping `sys_resource` at 80 MiB, `depth_mode zero` and `subsdk0` (`NintendoSDK_movie`). The shared SDK-wide `AddressRegionManager` node-area and 2 MiB large-region alignment patches apply automatically to `sdk`. Upstream verified 11,923 unique stages (2,402 vertex, 8,782 pixel, 704 compute, 35 geometry) and 60.0 fps gameplay in **The Deep** (frame time p50 16.65–16.68 ms, p95 16.92–17.01 ms; GPU p50 2.42–2.91 ms) with zero `[RED]` lines.

## On the Mac (1.0.0)

Tested on Apple M6 with macOS 27.2.1 (26B131), Xcode 27.2 (27B52) and shader chain `4ba3fa0aeef6`, using the 4.375 GiB alias region. The development build booted with the Metal HUD and audio enabled. Journey Mode on Normal reached **The Deep**. The board, falling and preview pieces, timer and score rendered, and a hard drop scored 20 points. During the final 300 frames in the stage, median frame time was 16.63 ms and p95 was 17.84 ms. The run exited normally with no runtime red lines or recorded audio underruns.

After reviewing the first-run agreement, use J (Switch A) to select **Journey Mode** → **Play** → **Normal** → **The Deep**. Left and Right move the piece, and Up performs a hard drop.

## Open

- On 1.0.0, the translator reports unhandled sample-mask operations in global pixel shader `9317b163ba8bb276` (absent in 2.0.2.2); it built successfully and did not appear in the recorded pipeline list.
- Later gameplay, multiplayer, and iOS are unverified. Final Mac app and iOS IPA builds were skipped.
