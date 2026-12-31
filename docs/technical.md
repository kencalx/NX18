# Technical: NX 18 System X3.0 Architecture

NX 18 turns legally owned and acquired Switch and Switch 2 games into native apps for iPhone, iPad, and Mac. For deep engineering logs and subsystem rules, see [development.md](development.md) and [docs/reference/](reference/README.md).

## Core Principles

1. **Not an emulator.** Switch and Switch 2 binaries are ARM64. `dm/tools/patch_nso.py` rewrites each module once at build time (SVCs, exclusive memory ordering, iOS-restricted instructions). The game executes directly on Apple silicon CPUs — no interpreter, no JIT.
2. **Horizon HLE host (`dm/host`).** Replaces the kernel and system services directly: threads, virtual memory, transactional saves, audio, movies, input, accounts, friends, LDN/LAN, ZeroTier, Mii database, and Amiibo NFC.
3. **NVN → Metal 4 replay (`dm/gfx/nvn`).** Records NVN commands into cache-line-aligned 128-byte records (`rec_t`) and replays them through Metal 4 command queues, argument tables, residency sets, stage-scoped barriers, and offline pipeline archives (`*.mtl4a`).
4. **Ahead-of-time shader translation.** Maxwell SM53 (Switch) and Ampere SM86 (Switch 2) shaders are translated to MSL 4.1 at build time via `dmsh_xlate` + SPIRV-Cross, validated against NVIDIA's `nvdisasm` (~666 million instruction words across 28 games, zero wrong decodes).

## What's New in System X3.0

### Universal Single-Slot iOS Host (`DM_GAME_DYNAMIC`)
- One **NX 18 Beam for iOS** binary links `libnx18_ios_host.a` (universal dynamic host), `libnx18_ios_core.a` (Rust `nx18-fast` C-ABI), and embedded offline shader/rewriter libraries (`dmsh_xlate`, SPIRV-Cross, CPython 3.13, Capstone 5.0.9).
- Per-game code ships inside signed `Game_<TITLE_ID>.framework` bundles loaded dynamically from `Documents/Games/<TITLE_ID>/`.

### Sealed `.nx` Virtual Carts (`N18C`)
- Rust `nx18-fast` packs, inspects, and stages NX 18-exclusive sealed Virtual Carts:
  - Magic `"N18C"`, seal tag `"NX18S001"`, header CRC XOR `0x4E583138`, AES-128-CTR sealed payload over `[8192..EOF)`.
  - Upstream `NXAR` containers are accepted read-only for conversion into `N18C`.

### Bowser Engine & Dynamic Fit
- **Visual offloads:** MetalFX spatial/temporal upscaling, MetalFX 30→60 fps frame interpolation, **Auto-HDR** (`DM_AUTO_HDR=1` curve / `2` neural) with Display P3 (`BGR10A2Unorm`) output, CMAA2 anti-aliasing, RCAS sharpening, and ANE/MPP neural offload paths (`nvn_ane.m`, `ndve_engine.metal`).
- **Thermal & memory governors (`dm_gov`):** tested presets (**Battery Saver**, **Balanced**, **Quality**), 60→40→30 fps heat ladder, memory-pressure tiers releasing dead render targets and idle textures, and `DM_NVN_LINK_NOWAIT` display-link deadline protection.

### Social, Multiplayer & Remote Streaming
- **Friends & chat (`hle_friends.c`, `social_bridge.h`):** CloudKit (`iCloud.org.nx18.beam`) + Bonjour/AWDL P2P + optional Cloudflare Worker relay with E2EE chat, invites, and GameChat voice.
- **LAN / LDN & ZeroTier (`hle_ldn.c`, `hle_zt.c`):** peer-to-peer `_nx18ldn._tcp` discovery and embedded `libzt` virtual LAN.
- **Beam Link / Sync & Beam Stream (`BeamLinkServer.swift`, `dm_stream.m`):** LAN/Tailscale HTTP+QR pairing for cart/Mii sync, plus low-latency VideoToolbox H.264/HEVC remote gameplay streaming.

### Mii Studio & 3D `MiiModel` Pipeline
- Canonical 88-byte `nn::mii::CharInfo` engine & `CharInfoRaw::Verify` sanitizer shared between C (`hle_mii.c`, `mii_db.h`) and Swift (`NX18Mii.swift`).
- Atomic `"NXM1"` `charinfo.db` (up to 100 Miis + 6 defaults) + tombstone-backed `database.json` synced via iCloud & Beam Sync.
- Key-free/keyed `MiiModel` (`0100000000000802`) extractor in Rust (`mii_model.rs` CLI + `nx18_extract_mii_model` C-ABI), validated `DM_MII_MODEL_DIR` mounting in `hle_fs.c`, hybrid 2D CoreGraphics + 3D SceneKit (`ShapeHigh.dat` + zlib/Tegra X1 GOB-deswizzled `NXTextureMid*.dat`) renderers, and native `front_mii_applet` overlays on Mac & iOS.

## Apple Silicon & Metal 4 Optimizations

- **A20 & M3+ CPU tuning:** `-mcpu=apple-a20` emits CSSC, LSE atomics, RCPC loads, and WFET timed waits.
- **Replay efficiency:** incremental argument-table encoding, write-sequence dirty tracking, memoized raw-pointer pool discovery, pass-as-compute (`dmsh_pcomp`), stage-scoped barriers, same-pass tile feedback (framebuffer fetch), placement sparse heaps, lossless texture compression, and zero-copy GPU deswizzle.
- **Scheduling & PGO:** `os_workgroup` real-time deadlines, `os_sync_wait_on_address` futex waits, 128-byte cache-line isolation of shared counters, P-core/E-core accounting, and profile-guided optimization across the host.

## Big Screen TV

External HDMI or AirPlay displays run in 16:9 Docked mode at up to 1080p while the iPhone/iPad serves as the touch Gate and controller ([TV setup](playing.md#best-big-screen-setup)).
