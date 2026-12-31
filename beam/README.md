# NX 18 Beam (Developer Guide)

**NX 18 Beam** is NX 18 System X3.0's unified macOS, iOS, and iPadOS front end — built on the contracts in [docs/frontends.md](../docs/frontends.md). Player documentation lives in [docs/beam.md](../docs/beam.md).

## Architecture Overview

| Component | Path | Purpose |
| --- | --- | --- |
| **Mac Beam app** | `beam/Sources/`, `beam/project.yml` | Library, Beam Home, Album, Virtual Cart manager, Xcode/cert signing, `BeamLinkServer`, `BeamStream`, unified Settings, Help |
| **iOS/iPadOS Beam app** | `beam/ios/Sources/`, `beam/ios/project.yml` | Single-slot multi-cartridge console, Console Deck, All-Games Grid, Quick Hub, On-Device Builder, Keychain Vault, Friends/GameChat, Amiibo NFC Shelf |
| **Shared Mii Studio** | `beam/ios/Sources/Console/MiiStudio/` | `NX18Mii`, `NX18MiiStore`, `NX18MiiRenderer2D`, `NX18MiiModel3D`, `NX18MiiStudioView` (synced into Mac `Beam` via `beam/project.yml`, never extensions/`DmIOS`) |
| **Shared Help Book** | `beam/ios/Sources/Console/Help/` | `HelpBook.swift` (synced into Mac `Beam` + compiled into `NX18BeamIOS`, never extensions) and iOS `ConsoleHelpView.swift` |
| **Widgets & Live Activity** | `beam/Widget/`, `beam/ios/Extensions/` | Mac & iOS recently-played/Friends widgets + iOS Build Live Activity |
| **Rust Core (`nx18-fast`)** | `dm/tools/nx18_fast/` → `libnx18_ios_core.a` | Sealed `N18C` Virtual Carts, CMS signing, IPA packing, `extract-mii-model` CLI & `nx18_extract_mii_model` C-ABI |
| **Universal iOS Host** | `dm/tools/build_ios_host.py` → `libnx18_ios_host.a` | `DM_GAME_DYNAMIC` Metal 4 host linked once into `NX18BeamIOS`, loading `Game_<TID>.framework` per cartridge |

## Building & Running Tests

### Mac Beam (XcodeGen + Release Build)
```bash
cd beam
xcodegen generate
xcodebuild -project Beam.xcodeproj -scheme Beam -configuration Release -derivedDataPath .build build
```

### Mac Beam Tests (`BeamTests.xctest`)
```bash
xcodebuild -project beam/Beam.xcodeproj -scheme Beam -configuration Debug -derivedDataPath beam/.build build-for-testing
DYLD_FRAMEWORK_PATH="beam/.build/Build/Products/Debug:/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks" \
DYLD_LIBRARY_PATH="beam/.build/Build/Products/Debug:beam/.build/Build/Products/Debug/NX 18 Beam.app/Contents/MacOS:/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib" \
/Applications/Xcode.app/Contents/Developer/usr/bin/xctest "beam/.build/Build/Products/Debug/NX 18 Beam.app/Contents/PlugIns/BeamTests.xctest"
```

### iOS Beam Release Build
```bash
bash beam/ios/build_beam_ios.sh
```
Builds `libnx18_ios_host.a`, regenerates `beam/ios/NX18BeamIOS.xcodeproj`, links `libnx18_ios_core.a`, `libzt.a`, SPIRV-Cross, NativeAOT `dmsh_xlate`, CPython 3.13, and Capstone 5.0.9, and produces `/Volumes/LaCie/tools/dd-beam-ios/NX18BeamIOS-unsigned.ipa` (plus `NX18IOSWidget.appex` and `NX18BuildActivity.appex`).

### Rust Core (`nx18-fast` & `libnx18_ios_core.a`)
```bash
bash dm/tools/build_ios_core.sh
cargo test --manifest-path dm/tools/nx18_fast/Cargo.toml
```

## iOS Signing & Entitlements Policy (`IOSWidgetInstaller.swift`)

- **Route A1 (Xcode paid team):** automatic signing passing `DEVELOPMENT_TEAM` and `NX18_TEAM_ID`. Requests:
  - `increased-memory-limit` + `extended-virtual-addressing` (mandatory for full RAM)
  - `com.apple.developer.icloud-services = ["CloudKit"]` (`iCloud.org.nx18.beam`, normalized from Apple's wildcard `"*"`)
  - `com.apple.security.application-groups = ["group.org.nx18.<tag>"]` (for live widget sync)
  - `com.apple.developer.nfc.readersession.formats = ["TAG"]` (decoupled from multicast!)
  - `com.apple.developer.networking.multicast` **only** when `IOSWidgetInstaller.teamGrantsMulticast(...)` finds a non-expired matching provisioning profile granting it.
- **Route A2 (Imported `.p12` + `.mobileprovision`):** signs nested frameworks first, `.appex` extensions without memory/CloudKit/NFC/multicast entitlements, and main app honoring `Profile.memory`, `Profile.cloudKit`, `Profile.nfc`, and `Profile.multicast`.
- **Route B (Unsigned IPA export):** strips all privileged entitlements for SideStore/AltStore/GetMoreRam.

## Virtual Cart Sealing Rule (`N18C`)

Every `.nx` archive emitted or enriched by NX 18 (`nx18-fast`, `virtual_cart_tool.py`, Mac/iOS Beam) uses sealed `N18C` format (`NX18_MAGIC = "N18C"`, `NX18_SEAL_TAG = "NX18S001"`, XOR-sealed header CRC, AES-128-CTR sealed payload over `[8192..EOF)`). Plain `NXAR` files are read-only inputs for conversion only.

## Privacy & Key Handling

- `prod.keys`, `.p12` passwords, and SteamGridDB keys stay in the Keychain (or path reference only) and are never logged or forwarded to builds.
- Temporary Keychain staging (e.g. `nx18_mii_vault_keys.tmp` for on-device `nx18_extract_mii_model`) is written with `.completeFileProtection` and deleted in `defer`.
- Never place Nintendo firmware assets, `MiiModel` `.dat` files, keys, or game dumps inside this repository or app bundles.
