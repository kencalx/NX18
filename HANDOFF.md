# NX 18 Handoff (`x3-preview`)

> **Repo:** `https://github.com/kencalx/NX18.git`
> **Branch:** `x3-preview`
> **Commit identity:** plain `git commit` as `kenCalx <105067885+kencalx@users.noreply.github.com>` (never override author/committer).
> **Rules:** read [AGENTS.md](AGENTS.md) first (general fixes over per-game workarounds; root causes before edits; never commit game files, keys, firmware, or `.build/`).

---

## 1. Current State of `x3-preview`

System X3.0 has landed across Mac, iOS, and iPadOS:

- **NX 18 Beam Unified Console (Mac + iOS/iPadOS):** single-slot multi-cartridge iOS console (`DM_GAME_DYNAMIC`, `libnx18_ios_host.a`, `libnx18_ios_core.a`), Console Deck, All-Games Grid, Quick Hub, unified 4-category Settings, Widgets & App Shortcuts, responsive iPad layout, dynamic connection indicator, home type-to-search, clean cart removal.
- **Sealed `.nx` Virtual Carts (`N18C`):** exclusive encrypted format via `nx18-fast` (`NX18_MAGIC = "N18C"`, `NX18_SEAL_TAG = "NX18S001"`), on-device iOS builder + Live Activity, SideStore 1-slot self-refresh.
- **Beam Link, Beam Sync & Beam Stream:** QR pairing over Wi-Fi / cellular / Tailscale, wireless `.nx` + Mii sync, and VideoToolbox H.264/HEVC remote gameplay streaming (`dm_stream.m`).
- **Social, Friends, GameChat & Multiplayer:** CloudKit (`iCloud.org.nx18.beam`), AWDL/Bonjour P2P, optional Cloudflare Worker relay, embedded ZeroTier (`libzt`), E2EE chat, invites, voice parties, and `hle_friends.c` bridge.
- **Mii Studio & Amiibo NFC Shelf:** 88-byte `CharInfo` C/Swift engine, multi-format codecs, conflict-free `"NXM1"` `charinfo.db` sync, Rust `extract-mii-model` (`0100000000000802`) CLI & C-ABI, hybrid 2D/3D SceneKit renderer, `256×256` JPEG avatar export, native `front_mii_applet` overlays, and decoupled iPhone NFC Tag Reading (`Profile.nfc`).
- **iOS Signing Fixes:** `Profile.nfc` decoupled from `LAN multicast`, upfront `teamGrantsMulticast` pre-check preventing wasted retry loops, and `NX18_TEAM_ID` passed to `xcodebuild`.
- **Bowser Visuals & Dynamic Fit:** Auto-HDR (`DM_AUTO_HDR=1/2`), MetalFX upscaling & frame interpolation, `DM_NVN_LINK_NOWAIT`, `RT_DEAD` tracking across `tex_upgrade`, volatile cache backoff, and `frame_wg`.

## 2. Key Verification Suites

```bash
# Host C tests
make -C dm/host/tests GAME=010015100B514000 build/t_mii build/t_fs build/t_nfc build/t_friends build/t_account build/t_stream

# Rust core
cargo test --manifest-path dm/tools/nx18_fast/Cargo.toml

# Python docs & contracts
python3 dm/tools/docs_symptoms.py --check
python3 dm/tools/env_switches.py --check
python3 -m unittest dm/tools/tests/test_docs.py dm/tools/tests/test_nx18_dev.py dm/tools/tests/test_launcher_settings.py dm/ios/tests/test_button_icons.py dm/tools/tests/test_env_switches.py

# Mac BeamTests (run via xctest inside NX 18 Beam.app/Contents/PlugIns/BeamTests.xctest)
xcodebuild -project beam/Beam.xcodeproj -scheme Beam -configuration Debug -derivedDataPath beam/.build build-for-testing

# iOS Release build
bash beam/ios/build_beam_ios.sh
```

## 3. Open Follow-Ups

1. Real-device validation of **Mii Studio** in-game `front_mii_applet` overlays, optional 3D `MiiModel` extraction, and Amiibo NFC scanning on iPhone 18 Pro Max.
2. On-device validation of **iOS App Group live widget sync** (`group.org.nx18.<tag>` once provisioned) and **Beam Stream** over cellular/Tailscale.
3. Continue **Ocarina of Time** (`0400486024DEC000`) iPhone footprint/page-in measurements (`U0`/`U2` pool classes, `DM_NVN_MIP_DROP` flag masks).
4. Run 5-game `scripts/regress.py check --games` gate before merging `x3-preview` into `main`.
