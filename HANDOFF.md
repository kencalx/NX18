# NX 18 Handoff (`x3-preview`)

> **Repo:** `https://github.com/kencalx/NX18.git`
> **Branch:** `x3-preview`
> **Commit identity:** plain `git commit` as `kenCalx <105067885+kencalx@users.noreply.github.com>` (never override author/committer).
> **Rules:** read [AGENTS.md](AGENTS.md) first (general fixes over per-game workarounds; root causes before edits; never commit game files, keys, firmware, or `.build/`).

---

## 1. Current State of `x3-preview`

System X3.0 has landed across Mac, iOS, iPadOS, tvOS, Windows, Linux, and Android:

- **NX 18 Beam Unified Console (Mac + iOS/iPadOS + tvOS):** single-slot multi-cartridge iOS console (`DM_GAME_DYNAMIC`, `libnx18_ios_host.a`, `libnx18_ios_core.a`), tvOS living-room dock (`beam/tvos/`, rebranded to **NX18 Ray** in `9aa46f1ad`), Console Deck, All-Games Grid, Quick Hub, unified 4-category Settings, Widgets & App Shortcuts, responsive iPad layout, dynamic connection indicator, home type-to-search, clean cart removal, and Switch 2 Edition program picker.
- **NX18 Ray Companion (`ray/`):** cross-platform Rust desktop (`nx18-ray` on Windows/Linux/macOS), standalone iOS (`ray/ios/`), and Android (`nx18-ray-jni` + Compose UI) companion sharing `nx18-ray-core` (sealed `N18C` Virtual Cart builder/inspector, Beam Link client & local LAN server, dual UDP/WAN-tunnel Beam Stream player with FFmpeg/OpenH264 + `cpal`/AAudio SPSC PCM ring, HW AV1 + 10-bit HEVC auto negotiation, HDR10 toggle, Android jitter pacer, focus-veil fix, always-hidden HUD across clients (`d02303908`), GameShare P1–P4 join, E2EE Social/Friends, and sanitized Discord tester reports).
- **ReShadeFX, Rust-GPU, Blaze & Nuitka (`506b11458`):** offline ReShade FX Metal 4 post-FX (`DM_POST_FX` / `DM_POST_FX_LIB`, `postfx.metal`), Rust-GPU Ray post-FX shaders (`ray/shaders/gen/`), Blaze Rust check helper (`dm/tools/rust_blaze.sh`), SHA-256-verified Nuitka Python extension loader (`dm/tools/nuitka_loader.py` / `nuitka_build.py`), and TypeScript + ArkType (`jitless`) social relay (`tools/nx18-social-relay/src/`).
- **Sealed `.nx` Virtual Carts (`N18C`):** exclusive encrypted format via `nx18-fast` (`NX18_MAGIC = "N18C"`, `NX18_SEAL_TAG = "NX18S001"`), on-device iOS builder + Live Activity, offline PSO seed staging/sync, multi-version `nx18/manifest.json` preservation, and SideStore 1-slot self-refresh.
- **Beam Link, Beam Sync & Beam Stream v1:** QR pairing over Wi-Fi / cellular / Tailscale / Cloudflare Durable Object bridge (`tools/nx18-social-relay/`), wireless `.nx` + save + Mii sync, VideoToolbox H.264/HEVC/AV1 remote gameplay streaming (`dm_stream.m`) with GameShare P1–P4, Cauchy RS-FEC, L4S/ECN congestion feedback, and STUN P2P UDP hole-punching.
- **Social, Friends, GameChat & Multiplayer:** CloudKit (`iCloud.org.nx18.beam`), AWDL/Bonjour P2P with Ed25519 key verification & pinning, deletion tombstones (`deletedFriends` / `deletedMessages`), optional Cloudflare Worker relay, embedded ZeroTier (`libzt`), E2EE chat, invites, voice parties, and `hle_friends.c` bridge.
- **Mii Studio & Amiibo NFC Shelf:** 88-byte `CharInfo` C/Swift engine, multi-format codecs, conflict-free `"NXM1"` `charinfo.db` sync, Rust `extract-mii-model` (`0100000000000802`) CLI & C-ABI, hybrid 2D/3D SceneKit renderer, `256×256` JPEG avatar export, native `front_mii_applet` overlays, and decoupled iPhone NFC Tag Reading (`Profile.nfc`).
- **Host & Metal 4 Optimizations:** Auto-HDR (`DM_AUTO_HDR=1/2`), MetalFX upscaling & frame interpolation, `DM_NVN_LINK_NOWAIT`, `RT_DEAD` tracking across `tex_upgrade`, volatile cache backoff, `frame_wg`, runtime-dispatched `FEAT_CSSC` kernels (`dm_cssc.c`), and sudoless IOReport energy telemetry (`dm_ioreport.c`).

## 2. Key Verification Suites

```bash
# Host C tests
make -C dm/host/tests GAME=010015100B514000 build/t_mii build/t_fs build/t_nfc build/t_friends build/t_account build/t_stream

# Rust core & NX18 Ray
cargo test --manifest-path dm/tools/nx18_fast/Cargo.toml
cargo check --manifest-path ray/Cargo.toml --workspace
cargo test --manifest-path ray/Cargo.toml --workspace --exclude nx18-ray-jni

# Cloudflare Worker relay typecheck & schema tests
npm --prefix tools/nx18-social-relay run typecheck && npm --prefix tools/nx18-social-relay test

# Python docs, toolchain & contracts
python3 dm/tools/docs_symptoms.py --check
python3 dm/tools/env_switches.py --check
python3 dm/gfx/tools/tool_lock.py --check-tools
python3 -m unittest dm/tools/tests/test_docs.py dm/tools/tests/test_virtual_cart_tool.py dm/tools/tests/test_nx18_fast_parity.py dm/tools/tests/test_native_tools.py dm/tools/tests/test_nsp_chain.py dm/tools/tests/test_launcher_settings.py

# Mac BeamTests (run via xctest inside NX 18 Beam.app/Contents/PlugIns/BeamTests.xctest)
xcodebuild -project beam/Beam.xcodeproj -scheme Beam -configuration Debug -derivedDataPath beam/.build build-for-testing

# iOS Release build
bash beam/ios/build_beam_ios.sh
```

## 3. Open Follow-Ups

1. Real-device validation of **Mii Studio** in-game `front_mii_applet` overlays, optional 3D `MiiModel` extraction, and Amiibo NFC scanning on iPhone 18 Pro Max.
2. On-device validation of **iOS App Group live widget sync** (`group.org.nx18.<tag>` once provisioned), **Beam Stream** + **GameShare** over cellular/Tailscale, and **NX18 Ray** Windows/Linux/Android preview builds.
3. Continue **Ocarina of Time** (`0400486024DEC000`) iPhone footprint/page-in measurements (`U0`/`U2` pool classes, `DM_NVN_MIP_DROP` flag masks).
4. Run 5-game `scripts/regress.py check --games` gate before merging `x3-preview` into `main`.
