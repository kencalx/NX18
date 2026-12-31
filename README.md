<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/nx18/nx18-lockup-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/nx18/nx18-lockup-light.svg">
    <img alt="NX 18 System X3.0" src="docs/images/nx18/nx18-lockup-dark.svg" width="380">
  </picture>
</p>

<h3 align="center">System X3.0 — Play it your way, everywhere you play.</h3>

<p align="center">
Your legally owned and acquired Switch and Switch 2 games, running natively on iPhone, iPad and Mac.<br>
Sealed <b>.nx</b> Virtual Carts, unified <b>NX 18 Beam</b> console, live multiplayer, Mii Studio, and Metal 4 rendering.<br>
<b>NX 18 includes no games, no keys, no firmware and no mods, and is not affiliated with Nintendo.</b>
</p>

<p align="center">
<a href="docs/getting-started.md"><b>Getting started</b></a> ·
<a href="docs/beam.md"><b>NX 18 Beam</b></a> ·
<a href="docs/virtual-carts.md"><b>Virtual Carts</b></a> ·
<a href="docs/multiplayer.md"><b>Multiplayer &amp; Stream</b></a> ·
<a href="docs/mii-amiibo.md"><b>Mii &amp; Amiibo</b></a> ·
<a href="docs/settings.md"><b>Settings</b></a> ·
<a href="docs/manual/NX18-Manual.pdf"><b>Manual (PDF)</b></a>
</p>

---

## System X3.0

System X3.0 turns NX 18 into a unified console ecosystem across Apple silicon Macs, iPhone, and iPad. Instead of juggling separate per-game IPAs and manual file copies, one **NX 18 Beam** app runs your library on Mac and acts as a single-slot multi-cartridge console on iOS and iPadOS.

- **NX 18 Beam for Mac, iPhone & iPad.** One console app on iOS/iPadOS hosts all your games inside a single app slot, paired with Mac Beam's Library, **Beam Home** (with automatic type-to-search), Album, and unified 4-category Settings (**Player**, **Multiplayer & LAN**, **Storage & Amiibo**, **Stats & Diagnostics**). [Beam guide](docs/beam.md)
- **Sealed `.nx` Virtual Carts (`N18C`).** Package your game dumps, updates, DLC, shaders, and metadata into a single encrypted NX 18 Virtual Cart (`nx18-fast`) — refresh, rebuild, push over USB or wireless, or offload large carts cleanly with zero leftover placeholders. [Virtual Carts](docs/virtual-carts.md)
- **On-Device iOS Building.** Build and convert games right on your iPhone or iPad with the bundled Metal/Python toolchain and Keychain vault for `.p12`, `.mobileprovision`, and `prod.keys`. [Virtual Carts](docs/virtual-carts.md#on-device-ios-building)
- **Beam Link, Beam Sync & Beam Stream.** Pair iPhone/iPad with your Mac via QR code over Wi-Fi, cellular, or Tailscale to sync Virtual Carts and Mii assets, or stream Mac games live to your phone with low-latency H.264/HEVC video, Opus audio, haptics, and controller forwarding. [Multiplayer & Stream](docs/multiplayer.md)
- **Friends, E2EE Chat, GameChat & Multiplayer.** Friend Codes, QR invites, end-to-end encrypted messaging, game invites, voice parties, CloudKit + AWDL P2P + Cloudflare Relay + ZeroTier transports, and LAN/LDN rooms. [Multiplayer & Stream](docs/multiplayer.md)
- **Mii Studio & 3D `MiiModel`.** Create and edit up to 100 Miis with zero firmware, import `.charinfo` / `.mii` / `.cfsd` / Switch CoreData / Mii Studio codes, optionally extract Nintendo's `0100000000000802` 3D `MiiModel` assets, sync across devices, export Profile avatars, and use in-game Mii editor overlays. [Mii Studio & Amiibo](docs/mii-amiibo.md)
- **Amiibo NFC Shelf.** Scan physical Amiibo figures with iPhone NFC Tag Reading (independent of restricted multicast entitlements) or import `.bin` backups, signed with your Primary Mii as owner. [Mii Studio & Amiibo](docs/mii-amiibo.md#amiibo-nfc-shelf)
- **Bowser Visuals & Dynamic Fit.** Native ARM64 execution on Metal 4, tested presets (**Battery Saver**, **Balanced**, **Quality**, **Custom**), Auto-HDR & Display P3, MetalFX upscaling and 30→60 fps frame generation, thermal/memory governors, and 30-second instant Replay Clips. [Technical](docs/technical.md)
- **Widgets, App Shortcuts & Offline Help.** Home Screen widgets for recently played games and Friends, iOS App Shortcuts, a redesigned 22-page A5 PDF Manual, and searchable offline Help inside both Mac and iOS Beam. [Manual (PDF)](docs/manual/NX18-Manual.pdf)

## What you need

- **Your legally owned and acquired games**, dumped from your own Switch or Switch 2, and your own `prod.keys` for `.nsp`, `.xci`, `.nsz`, or `.xcz` files. NX 18 includes no games, keys, or firmware.
- **A Mac** with Apple silicon (M-series) and Metal 4, on macOS 27.2 or later. Building requires Xcode 27.2 or 27.3, [Homebrew](https://brew.sh), and Python 3.12 or newer.
- **To play on iPhone or iPad:** an iPhone 18 or later (including iPhone Duo), an iPad mini 8 (takes the iPhone build), or an iPad with an M3 chip or later (takes the iPad build), on iOS or iPadOS 27.2 or later.
- **Signing for iPhone and iPad:** a paid Apple Developer account (recommended for Full RAM, CloudKit, App Group live widget sync, and physical Amiibo NFC scanning inside **NX 18 Beam**), or a sideloading tool such as SideStore, AltStore Classic, or LiveContainer for standalone IPAs.

Full toolchain details: [Requirements](#requirements).

## Get started

1. **Install NX 18 Beam on your Mac.** Download `NX18-Beam-<version>.dmg` from the [latest release](https://github.com/kencalx/NX18/releases/latest), drag it to **Applications**, open it, and let Setup verify Xcode, Homebrew, and tools.
2. **Install NX 18 Beam on iPhone or iPad.** Connect your device, enable **Developer Mode**, and click **Install / Update Beam for iOS** in Mac Beam (or export the unsigned IPA for SideStore/AltStore).
3. **Add & sync your games.** Drop a game folder, `.nup`, or `.nx` onto Mac Beam, create a sealed `.nx` Virtual Cart, and push it to your device over USB, Wi-Fi, or Beam Sync — or build directly on iOS.

Step-by-step walkthrough: [Getting started](docs/getting-started.md). Prefer Terminal or NX Play? See [Without Beam](docs/getting-started.md#4-without-beam-terminal-or-nx-play) and [Building](docs/building.md).

## Games

Each game has its own note detailing tested devices, frame rate, resolution, and open issues. For original Switch titles, see the [tested games table](dm/games/README.md#games).

These Switch 2 games were tested by playing them on the Mac. Six were also played on an iPhone 18 Pro Max.

| Switch 2 game | Played on |
| --- | --- |
| [Assassin's Creed Shadows](dm/games/04008150213A2000/README.md) | Mac |
| [Back to the Dawn](dm/games/040055202608A000/README.md) | Mac |
| [Cronos: The New Dawn](dm/games/040023502410A000/README.md) | Mac |
| [DAVE THE DIVER – Nintendo Switch 2 Edition](dm/games/040097F018538001/README.md) | Mac |
| [Donkey Kong Bananza](dm/games/040074A01BF12000/README.md) | Mac · iPhone 18 Pro Max |
| [DYNASTY WARRIORS: ORIGINS](dm/games/0400617024E42000/README.md) | Mac |
| [EA SPORTS FC 27](dm/games/0400CE0025D42000/README.md) | Mac |
| [Fallout 4 Anniversary Edition](dm/games/0400B7A02454A000/README.md) | Mac |
| [FATAL FRAME II: Crimson Butterfly REMAKE](dm/games/04005550254B8000/README.md) | Mac |
| [Fire Emblem Fortune's Weave](dm/games/04007EF01F8AE000/README.md) | Mac, up to 120 fps · iPhone 18 Pro Max |
| [High On Life 2](dm/games/0400410024C4E000/README.md) | Mac |
| [Hyrule Warriors: Age of Imprisonment](dm/games/04003F40232DE000/README.md) | Mac |
| [Kirby Air Riders](dm/games/040077201BE50000/README.md) | Mac |
| [Mario Kart World](dm/games/0400C3F00006E000/README.md) | Mac · iPhone 18 Pro Max |
| [Mario Tennis Fever](dm/games/0400D4201C6EA000/README.md) | Mac |
| [MOUSE: P.I. For Hire](dm/games/040094B02455C000/README.md) | Mac |
| [Persona 3 Reload](dm/games/040091C0232EE000/README.md) | Mac · iPhone 18 Pro Max |
| [Pokémon Pokopia](dm/games/0400A3A01EE4C000/README.md) | Mac |
| [PRAGMATA](dm/games/0400C76024710000/README.md) | Mac |
| [RAIDOU Remastered: The Mystery of the Soulless Army](dm/games/04003FB022F4E000/README.md) | Mac |
| [Sonic Racing: CrossWorlds Nintendo Switch 2 Edition](dm/games/04006E001823C001/README.md) | Mac |
| [Splatoon Raiders](dm/games/0400380020056000/README.md) | Mac |
| [Star Fox](dm/games/0400E88025B1A000/README.md) | Mac · iPhone 18 Pro Max |
| [Starsand Island](dm/games/0400C3F0272EE000/README.md) | Mac |
| [Super Meat Boy 3D](dm/games/040062C02722A000/README.md) | Mac |
| [The Legend of Zelda: Breath of the Wild – Nintendo Switch 2 Edition](dm/games/04007EF00011E001/README.md) | Mac |
| [The Legend of Zelda: Ocarina of Time](dm/games/0400486024DEC000/README.md) | Mac · iPhone 18 Pro Max |
| [Wo Long Fallen Dynasty Complete Edition](dm/games/04009360204A8000/README.md) | Mac |
| [Yakuza Kiwami](dm/games/0400F65024266000/README.md) | Mac |
| [Yoshi and the Mysterious Book](dm/games/0400245021D2C000/README.md) | Mac |

- **Switch 2 games** build from your legally owned `.nup`, `.nx`, or dump folder ([Switch 2 games](docs/building.md#switch-2-games)).
- **NVN games:** NX 18 runs titles that render with NVN (Switch's native graphics API) translated to Metal 4. OpenGL and Vulkan titles were set aside in 0.5.
- **Unprofiled games** receive an automatic survey and provisional build ([Port another game](docs/development.md#port-another-game)).

## Requirements

- **Mac:** Apple silicon (M1 or later) with Metal 4 on macOS 27.2 or later. Virtual Macs lack Metal 4 and are not supported.
- **iPhone:** iPhone 18 or later (A20 chip, including iPhone Duo) on iOS 27.2 or later (`iphone` target).
- **iPad:** M3 chip or later on iPadOS 27.2 or later (`ipad` target). The iPad mini 8 (A20) takes the `iphone` target.
- **Xcode & Metal compiler:** [Xcode](https://developer.apple.com/download/all/?q=Xcode%2027) 27.2 (build 27B52, Metal compiler 32023.922.4) on macOS 27.2, or Xcode 27.3 (Metal compiler 32023.928.1 / 32023.925.10 beta) on macOS 27.3. Metal compiler 32023.922 and higher is accepted ([details](docs/building.md#xcode-and-the-metal-compiler)).

iPhone and iPad builds target their native chips and omit the software AV1 decoder (`dav1d`) that Mac retains for M1/M2, because A20 and M3+ decode AV1 in hardware.

## Increased Memory Limit

Large games need more RAM than default iOS limits allow. Every app NX 18 builds requests **Increased Memory Limit** and **Extended Virtual Addressing**:

- **NX 18 Beam / Xcode with a paid Apple Developer account:** enabled automatically (along with CloudKit, App Group live widget sync, and physical Amiibo NFC Tag Reading when provisioned; restricted `LAN multicast` is pre-checked and skipped cleanly unless Apple approved it for your team).
- **AltStore Classic 2.2+ and Sideloadly:** keep the entitlement when prompted. (Note: Sideloadly cannot sign bundled Metal 4 `.mtl4a` archives; use Beam, Xcode, SideStore, AltStore Classic, or `--gpu none`.)
- **SideStore with a free Apple ID:** add **Increased Memory Limit** to the app's App ID using [GetMoreRam](https://github.com/hugeBlack/GetMoreRam) ([ClientQUI's fork](https://github.com/ClientQUI/GetMoreRam/releases) uses SideStore's local anisette), then reinstall once.
- **LiveContainer:** grant the entitlement to LiveContainer itself (Impactor adds it automatically).

**Verify it worked:** in the game's **in-game menu › Share log**, check the `[mem] guest memory` line near the top. On an iPhone 18 Pro Max, `room to the memory limit` should be ~7.9–8.0 GB.

## Community front ends

Community Mac apps that also build or launch NX 18 games (each maintained independently):

- [NX2Apple](https://github.com/LNPANDY/NX2Apple) — Mac builder and game library.
- [NX Play](https://github.com/varyform/nx-native-wrapper) — Mac game library and installer (point it at your NX 18 folder: [steps](docs/getting-started.md#build-with-nx-play-instead)).
- [LumaNX](https://github.com/Xc1Ym/LumaNX) — Mac builder and IPA exporter.
- [GameCase](https://github.com/Tiaoge-tou/GameCase) — iOS LiveContainer library.

## Reporting a problem

Open an issue on [GitHub Issues](https://github.com/kencalx/NX18/issues) with logs attached:

- **iPhone or iPad:** in-game menu › **Share log** (`log.txt` and `log.prev.txt`), or Beam Settings › **Stats & Diagnostics**.
- **Mac:** run `python3 scripts/bug_report.py <title ID>` (redacts home paths to `~`) or attach `~/Library/Logs/nxnative/<title ID>.log`.

Never attach game files, keys, firmware, or extracted assets.

## Documentation

**Players:** [Getting started](docs/getting-started.md) · [NX 18 Beam](docs/beam.md) · [Virtual Carts](docs/virtual-carts.md) · [Multiplayer & Stream](docs/multiplayer.md) · [Mii Studio & Amiibo](docs/mii-amiibo.md) · [Playing](docs/playing.md) · [Settings](docs/settings.md) · [Building](docs/building.md) · [Manual (PDF)](docs/manual/NX18-Manual.pdf)

**Developers:** [Technical](docs/technical.md) · [How it works](docs/development.md) · [Beam internals](beam/README.md) · [Front ends](docs/frontends.md) · [Mod sources](docs/beam-sources.md) · [Game notes](dm/games/README.md#games) · [Bring-up & debugging](docs/agents/README.md) · [Subsystem references](docs/reference/README.md) · [Contributing](CONTRIBUTING.md)

## Acknowledgements

NX 18 is built on other people's work. Their licenses live in [dm/third_party](dm/third_party/README.md).

- **[NXNative](https://github.com/seedds/nxnative)** by seedds and its contributors (MIT): the foundation NX 18 builds on. Ported fixes are listed in [Changes ported from upstream](docs/development.md#changes-ported-from-upstream).
- **[d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile)** (MIT): pioneered native Switch execution on Apple platforms (NSO rewriter, NVN-on-Metal layer, Horizon stand-in host).
- **Ryujinx** (MIT): shader translator (`Ryujinx.Graphics.Shader`, `Ryujinx.Common`, `Spv.Generator` 1.3.2) in `dm/third_party/ryujinx` ([patches](dm/third_party/ryujinx/README.md)).
- **[Atmosphère](https://github.com/Atmosphere-NX/Atmosphere)**: mesosphère kernel synchronization and dmnt cheat VM semantics (`dm/host/hle_cheats.c`).
- **[LibHac 0.19.0](https://www.nuget.org/packages/LibHac/0.19.0)** by Alex Barney (MIT): NSP extraction and update layering in `dm/tools/nx_extract`.
- **[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)** (Apache-2.0): SPIR-V to Metal Shading Language conversion.
- **[MacNativeGames](https://github.com/ly05010419/MacNativeGames)** (MIT) · **[kid-with-sword-remake](https://github.com/cheemu21/kid-with-sword-remake)** (MIT) · **[S2Arm](https://github.com/jhaizhou-ops/S2Arm)** (Apache-2.0): ideas and independently re-written fixes credited in [rendering](docs/reference/rendering.md), [frame rate](docs/reference/frame-rate.md), [memory](docs/reference/memory.md), and [NVN objects](docs/reference/nvn-objects.md).
- **Switch Button Icons and Controls** by Zacksly: Button Icons and Controls by Zacksly (CC BY 3.0 Licensed | zacksly.itch.io), modified: recoloured — in [`dm/ios/Resources/ButtonIcons`](dm/ios/Resources/ButtonIcons/README.md).
- **[CMAA2](https://github.com/GameTechDev/CMAA2)** (Intel, Apache-2.0) in `dm/gfx/msl/cmaa2.metal` and **[FidelityFX FSR 1](https://github.com/GPUOpen-Effects/FidelityFX-FSR)** (AMD, MIT) in `dm/gfx/msl/present.metal`.
- **[FPSLocker-Warehouse](https://github.com/masagrator/FPSLocker-Warehouse)** by masagrator and **[AstralChain-Dynamic-FPS](https://github.com/yogesh1239/AstralChain-Dynamic-FPS)** (MIT): frame-rate addresses and helpers.
- **[TypeTreeDumps](https://github.com/AssetRipper/TypeTreeDumps)** · **[NUP](https://github.com/a55uka/nup)** · **[NXFormat](https://github.com/fab918/nxformat)**: container/asset layout specifications.
- **Included libraries:** dav1d, libvpx, stb_vorbis, deko3d texture layout (fincs), `nvn.h` (h1k421), and MiniEngine pixel packing ([dm/third_party](dm/third_party/README.md)).

## License

NX 18 is MIT licensed ([LICENSE](LICENSE), copyright seedds). Third-party code keeps its original license ([dm/third_party](dm/third_party/README.md)).
