<p align="center"><a href="https://github.com/kencalx/NX18/releases"><img src="docs/images/nx18/readme/nx18-readme-hero.png" alt="NX 18 System update X2.0 release. Play it your way, everywhere you play. Native apps for your legally owned and acquired games, now with a console-style Gate, controls that are yours, and NX 18 Beam for Mac. For the iPhone 18 and later, the iPhone Duo, iPads with M3 and later, and every Apple silicon Mac. Not an emulator. NX 18 includes no games, keys or mods." width="100%"></a></p>

<p align="center">
<a href="https://github.com/kencalx/NX18/releases"><img src="docs/images/nx18/readme/nx18-badge-x2-release.png" alt="X2.0 Release" width="132"></a>
<a href="#requirements"><img src="docs/images/nx18/readme/nx18-badge-metal4.png" alt="Metal 4" width="104"></a>
<a href="#what-you-need"><img src="docs/images/nx18/readme/nx18-badge-a20.png" alt="iPhone 18 · iPhone Duo · iPad M3+" width="257"></a>
<a href="#what-you-need"><img src="docs/images/nx18/readme/nx18-badge-mac.png" alt="Apple silicon Mac" width="172"></a>
<a href="LICENSE"><img src="docs/images/nx18/readme/nx18-badge-mit.png" alt="MIT License" width="116"></a>
</p>

<p align="center">
Your legally owned and acquired Switch and Switch 2 games, as native apps for your iPhone, iPad and Mac.<br>
Built on your Mac. Not an emulator. The game's code runs natively on the Apple chip, and Metal 4 draws every frame.<br>
<b>NX 18 includes no games, no keys and no mods, and is not affiliated with Nintendo.</b>
</p>

<p align="center">
<a href="docs/getting-started.md"><b>Getting started</b></a> · <a href="https://github.com/kencalx/NX18/releases"><b>Releases</b></a> · <a href="docs/settings.md"><b>Settings</b></a> · <a href="#reporting-a-problem"><b>Report a problem</b></a> · <a href="#acknowledgements"><b>Acknowledgements</b></a>
</p>

## System update X2.0

<p align="center"><a href="https://github.com/kencalx/NX18/releases"><img src="docs/images/nx18/readme/nx18-readme-features.png" alt="What's new in X2.0. The Gate: a console-style start for every game, with Vitals while you play, full controller navigation, and a 16:9 Gate on your TV. Controls that are yours: button layout, swapped sticks, inverted camera, dead zone and motion, per game or for all your games. Your touch layout: move, resize and hide every touch control, separately on iPhone and iPad, and add combo buttons. NX 18 Beam for Mac: build and install your games for iPhone, iPad and Mac. Dynamic Fit: tested presets, a steady 40 or 30 when 60 won't hold, a heat ladder and memory care. Checked shader accuracy: 0 wrong decodes in about 666 million instruction words from 28 games. No games, keys or mods included." width="900"></a></p>

- **The Gate.** A console-style start for every game, with presets tested per game, Vitals while you play, full controller navigation, and a 16:9 Gate on your TV.
- **Controls, your way.** Button layout, sticks, motion and a full touch layout editor, per game or for all your games.
- **NX 18 Beam for Mac.** Build, install and play your games from one app, with Beam Home for a controller and the Album for your captures.
- **Dynamic Fit.** Presets tested per game, a steady 40 or 30 when 60 won't hold, a heat ladder that steps down before the system throttles, and memory care that keeps games running.
- **Checked accuracy.** Shader translation swept against NVIDIA's own disassembler for both Switch architectures: no wrong decodes in about 666 million instruction words from 28 games.
- **One ecosystem.** Your saves, Profile, controls and captures follow you between iPhone, iPad and Mac through the NX 18 folder in iCloud Drive.
- **The NX 18 Manual.** In every game's Gate, in Beam's Help menu and in the docs.

The full release notes are on the [Releases](https://github.com/kencalx/NX18/releases) page. How it all works: [Technical](docs/technical.md).

## What you need

- **Your legally owned and acquired games**, dumped from your own Switch or Switch 2, and your own `prod.keys` for `.nsp` and `.xci` games. NX 18 includes no games, keys or firmware.
- **A Mac** with Apple silicon (M-series) and Metal 4, on macOS 27.2 or later. To build: Xcode 27.2 or 27.3, [Homebrew](https://brew.sh) and Python 3.12 or newer.
- **To play on iPhone or iPad:** an iPhone 18 or later, the iPhone Duo, or an iPad with an M3 chip or later, on iOS or iPadOS 27.2 or later. iPads with an M3 or later get their own build, the iPad build; the iPad mini 8 takes the iPhone build. NX 18 is tested on the iPhone 18 Pro Max. The iPhone 18 Pro, iPhone Duo, iPad mini 8 and iPads with an M3 or later should work too, but aren't tested yet.
- **A sideloading tool** for iPhone and iPad, such as AltStore, SideStore, Sideloadly or LiveContainer. A paid Apple Developer account is recommended, not required.

Every detail, down to the Metal compiler: [Requirements](#requirements).

## Get started

1. **Get your Mac ready.** Download `nx18-setup.sh` and `nx18-build.sh` from the [latest release](https://github.com/kencalx/NX18/releases/latest) and run `bash ~/Downloads/nx18-setup.sh`. It asks before every install or download.
2. **Build your game.** Copy `nx18-build.sh` to your home folder, set your game, your keys and the target (`iphone`, `ipad` or `mac-app`) at its top, and run it. It says where the IPA or Mac app is. Your keys stay on your Mac.
3. **Play.** On the Mac, open the app. On iPhone or iPad, sideload the IPA, then make sure the game gets the [Increased Memory Limit](#increased-memory-limit).

New to this? [Getting started](docs/getting-started.md) goes one step at a time, from a new Mac to playing, with **NX 18 Beam**, NX 18's Mac app, which builds and installs your games. Rather use Terminal, or NX Play? [Without Beam](docs/getting-started.md#4-without-beam-terminal-or-nx-play). Every command and option: [Building](docs/building.md).

<p align="center"><img src="docs/images/nx18/readme/nx18-readme-divider.png" alt="" width="100%"></p>

## About NX 18

NX 18 is built on [NXNative](https://github.com/seedds/nxnative) by seedds and its contributors. It aims NXNative at the newest Apple hardware: the iPhone 18 and later and the iPhone Duo, iPads with an M3 chip or later, and M-series Macs, drawing through Metal 4 only. NX 18 adds its own in-game menu, a refreshed launcher, ready-made pipelines and release scripts, and keeps taking in NXNative's fixes ([Acknowledgements](#acknowledgements)).

This repository holds no game code, art or files. NX 18 is an unofficial fan project, not affiliated with Nintendo, Apple or any game publisher.

## Games

Each game has its own note, with the devices it was tested on, its frame rate and what still goes wrong. For original Switch games, see the [tested games table](dm/games/README.md#games): each row gives the build, the engine and the graphics API.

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

- **Switch 2 games** build from your legally owned and acquired game files: a `.nup` or `.nx` file, or a dump folder ([Switch 2 games](docs/building.md#switch-2-games)).
- **NVN games.** NX 18 runs games that draw with NVN, the Switch's own graphics API. Games that draw with OpenGL or Vulkan were set aside in the 0.5 pre-release. They are planned to return in X2.0 with a Metal 4 port ([What's next](#whats-next)).
- **A new game?** One without a profile gets a survey and a provisional build, which may not start ([Port another game](docs/development.md#port-another-game)).

## Settings and the console feel

Every game app opens like a console game: its art, its settings, then **Play**.

- **Launcher.** The game's art and logo, when you last played, and three presets: **Battery**, **Balanced** and **Quality**. **Game guide**, the manual and **About this game** are read from the app, never from the internet. Touch or a controller both work: **+** starts the game, **Y** opens the guide. Home Screen shortcuts (**Game**, **Launcher**, **Guide**) and **Skip this screen next time** get you in faster. The Mac shows the same screen as a settings window. [Presets, the guide and a controller](docs/settings.md#presets-the-guide-and-a-controller)
- **In-game menu.** Tap the ring button at the top centre (double-tap to show it), or press a controller's **Home** button. A wide, low panel opens over the game, and the game keeps running. It works with touch, a controller or VoiceOver, and holds **Cheats** and **Share log**. [In-game menu](docs/settings.md#in-game-menu)
- **Console mode.** **Handheld** is lighter on the device. **Docked** renders at the Switch's TV resolution. A Switch 2 game starts in Handheld on iPhone and iPad, and in Docked on the Mac. A Switch game starts in Docked. On a TV, the game stays Docked. [Console mode](docs/settings.md#console-mode)
- **TV.** Connect a cable or start Screen Mirroring. The game fills the TV in 16:9, at up to 1080p, and the device keeps the controls. [TV](docs/settings.md#tv)
- **Picture.** **Fit**, **Fill** or **Stretch**, and **Match screen** for a taller picture in games that support it. [Picture](docs/settings.md#picture)
- **Your mods and cheats, as options.** Your own High frame rate or Ultrawide mod becomes an option in the launcher. Your own cheats turn on and off in the in-game menu, or in the Cheats window on the Mac. NX 18 includes no mods or cheats. [Mods and patches](docs/playing.md#mods-and-patches) · [Cheats](docs/playing.md#cheats)
- **Cloud saves.** One save, shared by your iPhone, iPad and Mac through iCloud Drive. When both changed, **Play** asks which to keep, and the other is kept as a backup. [Cloud saves](docs/settings.md#cloud-saves)
- **Acknowledgements.** Every game app lists the code and art it is built with, and their licenses. On iPhone and iPad it's at the bottom of the settings. On the Mac it's the settings window's last row, and in the app menu.

Every setting: [Settings](docs/settings.md). Controls and saves: [Playing](docs/playing.md).

## Requirements

- **Mac:** Apple silicon with Metal 4, macOS 27.2 or later (NX 18 draws through Metal 4 only; a virtual Mac, whose GPU has no Metal 4, is not supported). Building games requires Xcode 27.2 or 27.3.
- **iPhone:** iPhone 18 or later (the A20 chip: the iPhone 18 family and the iPhone Duo), with iOS 27.2 or later. The iPhone build.
- **iPad:** an iPad with an M3 chip or later, with iPadOS 27.2 or later. The iPad build: the target `ipad` in `nx18-build.sh`, `--device ipad` for the build script, and Beam picks it for an iPad. The iPad mini 8, with an A20, takes the iPhone build.

NX 18 makes two builds for iOS. The iPhone build is made for the Apple A20 chip. The iPad build is made for the M3, and runs on every later iPad chip. The iPhone build doesn't run on an iPad with an M3 or M4: it uses instructions those chips lack. Neither runs on older chips or on systems before iOS and iPadOS 27.2. Every supported iPhone and iPad decodes AV1 video in hardware, which the games' AV1 movies use, so the iPhone and iPad builds are smaller: they leave out the software AV1 decoder (dav1d) that the Mac app keeps for the M1 and M2.

- **Tested** on the iPhone 18 Pro Max.
- **Should work, not tested yet:** the iPhone 18 Pro, iPhone Duo, iPad mini 8 and iPads with an M3 chip or later.
- **Switch 2 games:** all were tested on the Mac, and six were also played on the iPhone 18 Pro Max. iPad builds are untested. Each game's note lists the devices it was tested on.
- **To build:** [Xcode](https://developer.apple.com/download/all/?q=Xcode%2027) 27.2 or 27.3 (or later): Xcode 27.2 (build 27B52, Metal Toolchain 27B47, Metal compiler 32023.922.4), which runs on macOS 27.2, or Xcode 27.3 (Metal compiler 32023.928.1 / 32023.925.10 beta), which needs macOS 27.3. Metal compiler 32023.922 and higher is accepted; older compilers are refused unless you allow them: [Xcode and the Metal compiler](docs/building.md#xcode-and-the-metal-compiler).

## Increased Memory Limit

The bigger games need more memory than iOS gives an app by default. Without the **Increased Memory Limit**, iOS may close the game in busy scenes.

Every app NX 18 builds asks for it, and for Extended Virtual Addressing. Whether iOS grants it depends on your sideloading tool and your Apple account:

- **Xcode, with a paid Apple Developer account** (or a tool that builds through Xcode, such as NX Play): nothing to do. Xcode adds the capability to the app's App ID as it signs the app. A free account's Personal Team can't get it this way, so those builds go without it: use one of the ways below.
- **AltStore 2.2 or later, and Sideloadly:** when the tool offers the choice, keep the entitlement. If the check below shows clearly less room, add it with GetMoreRam, as for SideStore.
- **SideStore with a free Apple ID:** add the entitlement to the game's App ID, once. GetMoreRam does it: a small app by [hugeBlack](https://github.com/hugeBlack/GetMoreRam), a LiveContainer developer. [ClientQUI's fork](https://github.com/ClientQUI/GetMoreRam/releases) uses SideStore's local anisette server, and it's the version tested with NX 18.
  1. Install the game with SideStore (or AltStore). Sideload GetMoreRam the same way.
  2. In GetMoreRam's settings, sign in with the Apple ID that signed the game.
  3. Open **App IDs** and tap **Refresh**. Pick the game's App ID and tap **Add Increased Memory Limit**.
  4. Reinstall the game from SideStore or AltStore. A plain refresh may not pick it up. After that, it stays through the weekly refreshes.
  5. GetMoreRam takes one of a free Apple ID's three app slots. Delete it afterwards to free the slot, and install it again for the next game.

  No GetMoreRam? Open Xcode, signed in with the same Apple ID. Add the **Increased Memory Limit** capability to the game's App ID, then do step 4.
- **LiveContainer:** your game runs inside LiveContainer, so LiveContainer is the app that needs the entitlement. Install LiveContainer with Impactor, and it's added for you. With SideStore, add it to LiveContainer's App ID as above. Install any helper app the same way as LiveContainer, or the entitlement won't apply.

These steps come from the tools' own docs and community guides. New versions of the tools or of iOS can change them.

**Check that it worked.** Start a game and share its log: in-game menu › **Share log**. Near the start, find the `[mem] guest memory` line. Its `room to the memory limit` is how much the game can use. On an iPhone 18 Pro Max with the entitlement, that's about 7.9–8.0 GB. A clearly lower number most likely means the entitlement wasn't granted.

## Community front ends

Prefer an app to Terminal? These community Mac apps build your legally owned and acquired games with NX 18, and some keep a game library too. Each is its own project, so ask its makers on its page. NX 18's own Mac app is planned for X2.0.

- [NX2Apple](https://github.com/LNPANDY/NX2Apple): builds on the Mac, with one game library for iPhone and iPad.
- [NX Play](https://github.com/varyform/nx-native-wrapper), by varyform: a Mac game library that installs to your devices and syncs saves. It points at NXNative by default, so choose your NX 18 folder in its settings ([steps](docs/getting-started.md#build-with-nx-play-instead)).
- [LumaNX](https://github.com/Xc1Ym/LumaNX): builds games on the Mac and exports IPAs.
- [GameCase](https://github.com/Tiaoge-tou/GameCase): a game library on iOS that runs your games through LiveContainer.

## Reporting a problem

Open an issue in NX 18's [Issues](https://github.com/kencalx/NX18/issues), with the game's log attached. Questions and ideas are welcome there too.

- **iPhone or iPad:** in-game menu › **Share log**. It sends `log.txt` and `log.prev.txt`: this run's log and the one before.
- **Mac:** `python3 scripts/bug_report.py <title ID>` gathers the logs, versions and settings into one file to attach. Or attach `~/Library/Logs/nxnative/<title ID>.log` yourself.

Never attach game files, keys or anything extracted from a game. Logs never contain keys or game files. A Mac log can show your folder names; `bug_report.py` replaces your home folder with `~`.

How each game runs on NX 18 (frame rate, resolution, devices tested) is in its [game note](dm/games/README.md#games).

## What's next

Plans, not promises. Nothing here has a date. X3.0 is planned with:

- **Smoother frames.** Frame generation from 60 to 120 fps on ProMotion screens.
- **A better picture per game.** Quality patches tuned for each game, and richer presets.
- **More mods built in.** More code and RomFS mods, and built-in Ultrawide for more games, among them Super Mario Odyssey, Luigi's Mansion 3, Xenoblade Chronicles 3, Unicorn Overlord and 13 Sentinels.
- **Nintendo Switch 2 Editions.** A Switch 2 mode for games whose files include the Edition's upgrade.
- **Games and fixes.** More tested games, and the NXNative fixes held back for the X2.0 release.

## For developers

How NX 18 works, every build option, and how to bring up a game:

[Manual (PDF)](docs/manual/NX18-Manual.pdf) · [Building](docs/building.md) · [Technical](docs/technical.md) · [How it works](docs/development.md) · [Game notes](dm/games/README.md#games) · [Bring-up and debugging](docs/agents/README.md) · [Front ends](docs/frontends.md) · [Contributing](CONTRIBUTING.md)

## Acknowledgements

NX 18 stands on other people's work. Their licenses: [dm/third_party](dm/third_party/README.md).

- **[NXNative](https://github.com/seedds/nxnative)** by seedds and its contributors (MIT): the project NX 18 is built on. The changes NX 18 ported, with their authors, are in [Changes ported from upstream](docs/development.md#changes-ported-from-upstream).
- **[d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile)** (MIT): it worked out this way of running a game natively, for Diablo II: Resurrected. NXNative grew from the parts of it that suit any game: its iOS app shell, NSO rewriter, NVN-on-Metal layer and Horizon stand-in host. The two projects still trade fixes.
- **Ryujinx** (MIT): its shader translator brings the games' shaders to SPIR-V. NX 18 keeps a lightly patched copy (`Ryujinx.Graphics.Shader`, `Ryujinx.Common`, `Spv.Generator` 1.3.2) in `dm/third_party/ryujinx`; [its README](dm/third_party/ryujinx/README.md) lists the patches. When it's unclear how the host should behave, NX 18 also looks at how Ryujinx emulates the kernel and system services.
- **[Atmosphère](https://github.com/Atmosphere-NX/Atmosphere)**: NX 18 follows mesosphère, its kernel, for how Horizon synchronizes threads (address arbiter, condition variables), and dmnt, its cheat VM, for the cheat engine in `dm/host/hle_cheats.c`.
- **[LibHac 0.19.0](https://www.nuget.org/packages/LibHac/0.19.0)** by Alex Barney (MIT): `dm/tools/nx_extract` uses it to read NSPs and lay updates over the base game.
- **[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)** (Apache-2.0): turns SPIR-V into Metal Shading Language.
- **[MacNativeGames](https://github.com/ly05010419/MacNativeGames)** (MIT): in `dm/gfx/nvn/nvn_mtl.m`, 8-bit indices widened on the GPU, clears inside a pass and the upload slot count for Breath of the Wild (its `6ecb27c1`); in the shader translator, the visibility-counter lowering; and, in `dm/gfx/nvn/nvn_ndve.inc`, the idea of skipping the movie network for a MetalFX scale on the iPhone; and, in `scripts/build_ipa_from_nsp.py`, the idea of reading and hashing a build's input files on all cores (its `f0bb4fd5394`) (none of its code).
- **[kid-with-sword-remake](https://github.com/cheemu21/kid-with-sword-remake)** (MIT), an NXNative fork for The Legend of Zelda: Ocarina of Time: in `dm/gfx/nvn/nvn_mtl.m` and `dm/gfx/nvn/hle_nvn.c`, the read-ahead of pools, buffers and textures at setup (`DM_NVN_PREREAD`, its L7.7) and the addressed pools made resident a few at a time ahead of the raw memory table (`DM_NVN_RES_TRICKLE_MB`, its L7.8), adapted to NX 18's residency ([frame rate](docs/reference/frame-rate.md#area-loads-waited-on-the-replays-own-page-faults)); and from its L8.2, a critical memory trim at a GPU out-of-memory failure (`DM_MEMORY_OOM_TRIM`) and malloc's free pages given back at a critical trim (`DM_MEMORY_RELIEF`) ([memory](docs/reference/memory.md#a-gpu-out-of-memory-failure-released-nothing-before-the-32-failures-stop)).
- **[S2Arm](https://github.com/jhaizhou-ops/S2Arm)** (Apache-2.0), which shares this NVN-on-Metal layer's ancestry: its reports and fixes, re-written by hand against NX 18's code (none of its code copied): a present interval past the hardware's maximum, polygons drawn as triangle fans, RGB9E5 render targets written through R32UI views, a cap on nested command list calls, compute dispatches ordered by the memory they touch and then by the game's barriers, same-pass tile reads for pixel shaders that turn the clip position into their screen UV themselves, with up to 8 outputs (Xenoblade), and earlier the swap chain's active texture count and vertex streams in no memory pool. Each is credited where it is described ([rendering](docs/reference/rendering.md), [frame rate](docs/reference/frame-rate.md), [NVN objects](docs/reference/nvn-objects.md)).
- **Switch Button Icons and Controls** by Zacksly: Button Icons and Controls by Zacksly (CC BY 3.0 Licensed | zacksly.itch.io), modified: recoloured. The button glyphs of the iPhone and iPad app's controller hints (the settings screen's "Press A to play", the guide's Y, B to close, the in-game menu's A and B), in [`dm/ios/Resources/ButtonIcons`](dm/ios/Resources/ButtonIcons/README.md) with the licence.
- **[CMAA2](https://github.com/GameTechDev/CMAA2)** (Intel, Apache-2.0): the edge smoothing behind the Anti-aliasing setting, ported to Metal in `dm/gfx/msl/cmaa2.metal`. **[FidelityFX FSR 1](https://github.com/GPUOpen-Effects/FidelityFX-FSR)** (AMD, MIT): the RCAS sharpening behind the Sharpening setting, in `dm/gfx/msl/present.metal`.
- **[FPSLocker-Warehouse](https://github.com/masagrator/FPSLocker-Warehouse)** by masagrator: the frame-rate addresses and patch sites behind 60 fps in Monster Hunter Rise, Need for Speed: Hot Pursuit Remastered (one instruction found by theboy181), NieR:Automata and Tears of the Kingdom. NX 18 re-implements them in `dm/host/hle_fpslock.c` and the games' `patches.py`.
- **[AstralChain-Dynamic-FPS](https://github.com/yogesh1239/AstralChain-Dynamic-FPS)** v1.1.1 by yogesh1239 (MIT): the timer and camera helpers in `dm/games/01007300020FA000/patches.py`.
- **[TypeTreeDumps](https://github.com/AssetRipper/TypeTreeDumps)** by AssetRipper: the layouts of Unity's `Shader` and `ComputeShader` objects in `dm/gfx/tools/unityfs.py`.
- **[NUP](https://github.com/a55uka/nup)** by a55uka and **[NXFormat](https://github.com/fab918/nxformat)** by fab918: the container formats that `scripts/pack_nup.py` and `scripts/pack_nx.py` read, with their own code. NXFormat's conformance fixtures are test data in `dm/tools/tests/fixtures/nx`.
- Other included code, each part with its license listed in [dm/third_party](dm/third_party/README.md): dav1d, libvpx, stb_vorbis, deko3d's texture layout (fincs), `nvn.h` (h1k421) and MiniEngine's pixel packing.

## License

NX 18 is MIT licensed, as NXNative is ([LICENSE](LICENSE), copyright seedds). Code from other projects keeps the license it came with ([dm/third_party](dm/third_party/README.md)).
