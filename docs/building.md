# Building

Every command and option for building a game on the command line. New to NX 18? Start with [Getting started](getting-started.md): it goes one step at a time, from a new Mac to playing.

NX 18 builds only from what you dump from your own Switch or Switch 2: your legally owned and acquired games, with their updates and DLC, and your own `prod.keys`. NX 18 includes no game files, keys or firmware.

- [Quick start with the release scripts](#quick-start-with-the-release-scripts)
- [Build from the command line](#build-from-the-command-line)
- [Switch 2 games](#switch-2-games)
- [Install](#install)
- [iPhone and iPad builds](#iphone-and-ipad-builds)
- [Xcode and the Metal compiler](#xcode-and-the-metal-compiler)
- [A game without a profile](#a-game-without-a-profile)

## Quick start with the release scripts

Each [release](https://github.com/kencalx/NX18/releases) comes with two scripts. They are also in [`scripts/release`](../scripts/release). Together they run the steps of [Build from the command line](#build-from-the-command-line) for you.

**`nx18-setup.sh` readies your Mac.**

- It checks macOS, Xcode 27.2 or 27.3 and its Metal toolchain. You download Xcode from Apple yourself; the script names the build and says how to select it.
- It installs xcodegen, zstd and the Python modules. The modules go into a virtualenv, `.venv` in the NX 18 folder.
- It clones NX 18 into `~/NX18`, or updates it.
- It asks before every install or download, and never runs `sudo`. A folder with your own changes in it is left alone.
- `--check` only reports what is missing. `--yes` answers yes to every question. `--dir <folder>` picks another folder, and `--ref <tag>` a given release.

**`nx18-build.sh` builds a game.**

- Set three things at its top: your game, your `prod.keys` and the target (`iphone`, `ipad` or `mac-app`). Then run it.
- `iphone` builds for the iPhone 18 and later, the iPhone Duo and the iPad mini 8. `ipad` builds for iPads with an M3 chip or later ([iPhone and iPad builds](#iphone-and-ipad-builds)).
- The game is your legally owned and acquired game files: a folder of NSPs, a dump folder, or a `.nup` or `.nx` file.
- The keys are the ones dumped from your own Switch. Only NSPs and XCIs need them.
- It checks the settings, selects Xcode 27.2 or 27.3 by itself, builds, and says where the IPA or app is. It never prints or copies your keys.

```
bash ~/Downloads/nx18-setup.sh
cp -n ~/Downloads/nx18-build.sh ~/nx18-build.sh   # -n keeps a copy you already edited; then edit the settings at its top
bash ~/nx18-build.sh
```

Every setting also works as an environment variable (`NX18_GAME`, `NX18_KEYS`, `NX18_TARGET`, ...): the comment beside each setting names its variable. Other options of the packing script go after the script's name, as in `bash ~/nx18-build.sh --language ja`.

Keep your copy of `nx18-build.sh` outside the NX 18 folder. `nx18-setup.sh` won't update a folder that has changed files in it.

## Build from the command line

**You need:**

- your legally owned and acquired game files;
- an Apple silicon Mac on macOS 27.2 or later;
- [Xcode](https://developer.apple.com/download/all/?q=Xcode%2027) 27.2 or 27.3 ([which build](#xcode-and-the-metal-compiler); Xcode 27.3 needs macOS 27.3, Xcode 27.2 runs on macOS 27.2), with its iOS platform for an iPhone or iPad build (Xcode → Settings → Components);
- [Homebrew](https://brew.sh), and an arm64 Python, 3.12 or later (not one from an Intel Homebrew).

The shaders need the Metal compiler of Xcode 27.2 or Xcode 27.3, so select that Xcode first: `sudo xcode-select -s /Applications/Xcode.app`. If you keep several Xcodes, give this one the name `Xcode-27.2.app` or `Xcode-27.3.app`, then run `sudo xcode-select -s /Applications/Xcode-27.2.app` (or `Xcode-27.3.app`).

**1. Install the tools.** Once, in Terminal:

```
xcodebuild -downloadComponent MetalToolchain   # required: the build stops with an error without it
git clone https://github.com/kencalx/NX18.git && cd NX18   # NX 18's tree; NXNative's pins a different Xcode and Metal compiler
brew install xcodegen zstd
python3 -m pip install lz4 "capstone>=5,<6" fonttools nsz zbic "backports.zstd; python_version < '3.14'"
```

**2. Gather your game.** Make one folder for it, with your dump of the game and, if you own them, its update and DLC. `.nsp`, `.xci`, `.nsz` and `.xcz` files all work:

```
~/Games/MarioWonder/
  Super Mario Bros. Wonder [010015100B514000][v0].nsp
  Super Mario Bros. Wonder [010015100B514800][v327680].nsp
```

**3. Build.** Give it the game folder and the `prod.keys` dumped from your own Switch:

```
python3 scripts/build_ipa_from_nsp.py ~/Games/MarioWonder -k ~/keys/prod.keys
```

The result is an unsigned IPA, in the game's folder, ready to [sideload](#install).

- Expect 15–60 minutes for a first build, depending on the game and your Mac. Later builds are much faster. [Build time](#build-time)
- Keep about twice the game's size free on disk, plus 10 GB.
- For the Mac, add `--platform mac-app`. You then get the game as a Mac app: open it from Finder.

### Options

- **Mods and cheats.** Make a folder named `mods` in the game's folder, laid out as Atmosphère lays them out on your Switch's SD card. Cheats (`cheats` folders) are packed into the app. A High frame rate or Ultrawide mod (`.ips` or `.pchtxt` files, in a folder named for it, such as `60FPS` or `Ultrawide`) becomes an option in the launcher. Other code patches and replacement files (`romfs` folders) stay out. [Mods and patches](playing.md#mods-and-patches)
- **Launcher art.** The build fetches the game's key art for the screen before the game. Set the `STEAMGRIDDB_KEY` environment variable to your SteamGridDB API key, and art can also come from SteamGridDB: its textless art, with the game's logo in place of the name. `--art <image>` uses your own art, and `--logo <image>` your own logo (a PNG or WebP with transparency). `--manual <file.pdf>` adds the game's manual. `--no-art-online` keeps the build off the network. [Launcher art](development.md#launcher-art-about-this-game-and-the-manual)
- **UI font.** `--ui-font <file.ttf>` puts one font of your own (a TTF, OTF or TTC) into the app, for all of NX 18's own text: the launcher, the in-game prompts and progress screens, and the Mac banner and Cheats window. The file goes only into the app built on your Mac, never into the repository, so keep that app to your own devices. Without it, the system font is used. [UI font](development.md#ui-font)
- **Spyder.** `build_ipa_from_nsp.py` also runs in Spyder: set the settings block at its top and press F5. Command-line options override those settings.
- **Everything else.** `-h` lists every option. [The packing script in detail](development.md#the-packing-script-in-detail) explains them.

### Build time

Most of a first build is your Mac compiling the game's shaders for the iPhone (every core busy), then the pipeline archive that spares the iPhone that work at the first start. Packing the IPA takes a minute or less. A later build reuses every step whose inputs did not change, so a build after an NX 18 update usually only builds the app and packs the IPA again, in a few minutes.

On an M4 Max (16 cores, 48 GB), the build folder and the IPA on an external SSD:

| Game | Step | Before | Now |
| --- | --- | --- | --- |
| Donkey Kong Bananza (10.3 GB IPA), first build | iOS shaders (23,638) | 7:36 | 7:56 (not changed) |
| | app build (pipeline archive, Xcode) | 5:41 | 4:52 |
| | IPA pack | 4:51 | 0:28 |
| | whole build | 19:16 | 14:12 |
| Ocarina of Time (29.6 GB IPA), first build | iOS shaders (42,848) | 24:03 | 24:03 (not changed) |
| | app build (pipeline archive, Xcode) | 15:37 | 14:36 |
| | IPA pack | 10:31 | 0:59 |
| | whole build | 53:59 | about 43 min (from the steps; not run end to end) |
| Ocarina of Time, nothing changed, to a new IPA | whole build | 12:39 (pack 11:08) | 1:33 (pack 0:59) |

What changed: the IPA pack deflates big files on all cores ([The IPA pack deflated its big files on one core](reference/packing.md#the-ipa-pack-deflated-its-big-files-on-one-core)), the pipeline archive compiles several groups at once where the Mac has the memory ([Bounded groups for the offline pipeline compiler](reference/shaders.md#bounded-groups-for-the-offline-pipeline-compiler)), and the RomFS checks no longer resolve every file again ([Every build spends half a minute walking the RomFS image](reference/packing.md#every-build-spends-half-a-minute-walking-the-romfs-image)).

## Switch 2 games

Switch 2 games don't use NSPs. Build one from your legally owned and acquired game files, in one of three forms:

- a [NUP](https://github.com/a55uka/nup) container, by a55uka (a `.nup` file);
- an [NX](https://github.com/fab918/nxformat) archive (a `.nx` file);
- a folder of the game's files.

None of them needs `prod.keys`. A Switch 2 game dumped from your own console is already unpacked to its files.

- You get an IPA, or a Mac app with `--platform mac-app`. For an iPad with an M3 or later, add `--device ipad` ([iPhone and iPad builds](#iphone-and-ipad-builds)). iPad builds are untested.
- On iPhone and iPad the game starts in Handheld, its lighter mode. On the Mac it starts in Docked. **Console mode** in the settings switches it ([Console mode](settings.md#console-mode)).
- A game without an NX 18 profile gets a survey and a provisional profile, the same as with NSPs. It may not boot ([A game without a profile](#a-game-without-a-profile)).

### From a `.nup` file

A `.nup` is one file holding the base game plus its updates and DLC. Give the script that file, or the folder it's in:

```
python3 scripts/build_ipa_from_nsp.py ~/Games/DonkeyKongBananza.nup --platform mac-app
```

[Hyrule Warriors: Age of Imprisonment](../dm/games/04003F40232DE000/README.md) is played from a NUP, and all 47 GB take less than five minutes to unpack.

- **Name and icon.** If the NUP has the game's NACP and icon, the app takes the game's name and icon from it. If not, the app is named from the game's NX 18 profile, and its icon is the one [NX Play](https://github.com/varyform/nx-native-wrapper) saved for the game (`~/Library/Caches/com.varyform.nxplay/Banners/icons`, `NXPLAY_ICONS` in Spyder), if there is one, else the NX 18 icon (`docs/images/nx18/nx18-icon-square-1024.png`). `--icon <image>` sets your own: a JPEG or PNG, any size (`ICON` in Spyder).
- **Newer `nup` files.** Since 2026-11-04 (its PR #20), the `nup` tool numbers a NUP's metadata one too low. The script still reads such a NUP right, and says so.
- **No base game.** Some NUPs have an empty base package, or none, and mark their updates `standalone_update`. The script then builds the update as the full game and tells you so. If the game halts because files are missing, the update only holds what changed: pack a NUP that includes the base game.
- **Versions.** The script builds the newest update unless `--package v<N>` names another. A container with no base game has no `v0`.
- **Nintendo Switch 2 Edition.** A NUP of a game with its Switch 2 Edition can hold two programs: the Switch 1 game (program 0) and the Switch 2 one (program 1). NX 18 doesn't support the Switch 2 program yet. The script stops with a red line that says so, and names the Switch 1 game when the NUP holds it: `--program 0` builds that one (`PROGRAM_INDEX = 0` in Spyder). A NUP, `.nx` file or dump folder that holds only the Switch 2 program (Xenoblade Chronicles X: Definitive Edition's NUP), or any other program than program 0 packed alone, stops the same way. `python3 scripts/pack_nup.py game.nup --list` shows what a NUP holds.

### From a `.nx` file

An NX archive ([NXFormat](https://github.com/fab918/nxformat) 1.0.x, by fab918) also packs the base game, updates and DLC together, for Switch and Switch 2 games alike. NXFormat's NXConvert makes one from a NUP (`nxconvert pack-nup game.nup game.nx --platform switch2`) or from extracted folders (`nxconvert pack-tree`). Give the script that file, or the folder it's in:

```
python3 scripts/build_ipa_from_nsp.py ~/Games/DonkeyKongBananza.nx --platform mac-app
```

- **Versions.** Each version in an NX is the complete game, so a newer update needs no base game beside it. `--package v<N>` picks one. The newest is the default.
- **Name and icon.** Each version brings its own NACP and icon when the archive has them. DLC converted from a NUP or from folders comes along. A version without a NACP is named after the archive's title (the one given to `nxconvert --fallback-title` or typed in NXConvert's sidebar), else the profile's. An icon set in NXConvert's sidebar becomes the app's icon, also for an NX made from NSPs or XCIs. An NX without an icon gets NX Play's saved icon for the game, if there is one, else the NX 18 icon. `--icon <image>` sets another.
- **Checked as it unpacks.** Each file is checked against its SHA-256. A damaged archive stops the build and names the file it failed on. `python3 scripts/pack_nx.py game.nx --list` shows what an archive holds, and `--verify` checks all of it.
- **Several games.** An NX holding more than one game needs `--title-id`.
- **From your decrypted NSPs or XCIs.** An NX made from your NSPs or XCIs after you decrypted them with your own console's keys (`nxconvert pack game.dnsp`, Switch games) holds the decrypted NCA files, so it builds without giving `prod.keys` again. The repository's `nx_extract` reads them and lays an update over its base game, as it does for NSPs.
  - It needs temporary space for the NCA files of the version it extracts: an update's base and patch NCAs together, deleted after each.
  - A repeat build reuses the extraction and stages nothing again.
  - A sparse base game (the decrypting tool left out data its update carries) can't be packed alone: pack the update version.
- **Format versions.** NX 18 reads NX format 0.2 and 0.3. A newer format is refused, with a line saying a newer NX 18 is needed.
- Keep one `.nup` or `.nx` per folder.

### From a folder of files

Lay the folder out like this. You can leave out `updates` and `dlc`:

```
~/Games/DonkeyKongBananza/
  base/exefs/                     main, main.npdm, sdk, rtld
  base/romfs/
  updates/458752/exefs/           update version, in decimal
  updates/458752/romfs/           the full patched RomFS (not a delta)
  dlc/040074a01bf13001/0/romfs/   the DLC's title ID
```

```
python3 scripts/build_ipa_from_nsp.py ~/Games/DonkeyKongBananza --platform mac-app
```

- No `base/`? An update's folder builds by itself.
- `exefs/` and `romfs/` at the top of the folder, the way `nup extract` leaves them, are taken as `base/`.
- A folder holds no icon. The app gets NX Play's saved icon for the game, if there is one, else the NX 18 icon. `--icon <image>` (`ICON` in Spyder) sets your own.
- `nup pack ~/Games/DonkeyKongBananza game.nup` packs the folder into a NUP.

## Install

Sideload the IPA with a tool such as AltStore, SideStore, Sideloadly or LiveContainer. Then make sure the game gets the [Increased Memory Limit](../README.md#increased-memory-limit). Which tool and which Apple account suit you: [Choose how to install](getting-started.md#5-install-an-ipa-yourself).

**Too big to install?** Build it again with `--romfs separate`. At the end the script prints a command. Run it once, and it copies the game files straight to your phone ([Quick reinstalls](development.md#quick-reinstalls)). Installing with AltServer? Add `--shader-files` too: AltServer can't install any single file of 2 GiB or larger.

**Installing with Sideloadly?** Sideloadly tries to code-sign the bundled Metal 4 pipeline archive (`pso/*.mtl4a`, whose header starts with the Mach-O magic) and fails with `macho sign/edit failed (-42)`. Use Xcode, AltStore, SideStore or LiveContainer instead, or build with `--gpu none` (`DM_PSO_GPUS=none`) so the device compiles its pipelines on its first start.

Controls and saves: [Playing](playing.md). Every setting: [Settings](settings.md).

## iPhone and iPad builds

NX 18 builds its iOS app for one chip at a time, so there are two builds. `--device` picks one (the `DEVICE` setting; `dm/ios/tools/devices.py` holds both):

| | iPhone build (`--device iphone`, the default) | iPad build (`--device ipad`) |
|---|---|---|
| **Runs on** | iPhone 18 and later, iPhone Duo, iPad mini 8 (the A20) | iPads with an M3 chip or later (M3, M4, M5) |
| **Compiled for** | `-mcpu=apple-a20` | `-mcpu=apple-m3` |
| **Device family** | iPhone and iPad (`1,2`) | iPad only (`2`) |
| **Pipeline archive** | the A20's GPU (`g19p`), or the profile's `pso_gpu` | the M3's, M4's and M5's GPUs (`g15g`, `g16g`, `g17g`); Beam's installs: the connected iPad's alone |
| **IPA** | `<name>.ipa` | `<name>-iPad.ipa` |
| **Xcode project** (`--prepare-xcode`) | `<build folder>/xcode` | `<build folder>/xcode-ipad` |
| **Xcode scheme** | **Game name (title ID)** | **Game name (title ID) for iPad** |

- **Why two.** The A20 target lets the compiler use instructions the M3 and M4 don't have: CSSC's `smax`, `smin`, `umax`, `umin`, `abs`, `cnt` and `ctz` on general registers. The iPhone build has about 3,000 of them, and an M3 or M4 iPad stops with SIGILL at the first one. The M3 target has none, and every later chip runs its code.
- **The check.** The project's **Check the CPU target** phase scans the iPad build's linked app with `dm/ios/tools/cpu_scan.py` and stops the build if any instruction needs more than the M3. It runs for the IPA, for a prepared Xcode project, and for Beam's installs. `build_smoke.py --device ipad` runs it without game files. dav1d's SVE kernels are listed but not counted: no Apple target turns them on.
- **The same iPhone build.** `--device iphone` compiles with exactly the flags it had before the iPad build existed. The app binary's code sections are the same for the same inputs (`cpu_scan.py --sections` lists each section's digest).
- **Shaders.** The shader libraries are the same for both builds: an iOS library is GPU-independent until the device compiles it. Only the pipeline archive is per GPU. An iPad never opens the A20's archive (the host takes only the file named after its own GPU), so the iPad build carries the iPad GPUs' archives instead. The iPad mini 8 (A20 Pro) takes the iPhone build and its A20 archive. `--gpu` still picks others.
- **One iPad's archive.** Each GPU's archive adds about 650 MB to the app (Breath of the Wild), so `--gpu g16g` builds the M4's alone. Beam does this by itself when it installs on a connected iPad: it reads the iPad's model identifier (`iPad16,3` for an 11-inch iPad Pro with M4) and passes that iPad's GPU. The table follows Xcode's device list (`device_traits.db`): M3 `iPad15,3`–`15,6` → `g15g`; M4 `iPad16,3`–`16,6` and `16,8`–`16,11` → `g16g`; M5 `iPad17,1`–`17,4` → `g17g`. An iPad not in the table gets the full list. The iPad mini 8 (A20 Pro, `iPad19,1`–`19,2`) is not in it: Beam installs the iPhone build on it. **For iPad (M3 or later)** in Beam's build menu, with no device, builds the full list too.
- **Another iPad later.** The build folder keeps one iPad archive folder (`pso/bundle-ipad`). A build for another GPU list removes the archives it didn't ask for and builds the missing ones, so the app always holds exactly the GPUs asked for. In Xcode's project the app's `pso/` folder is synced with `--delete`, so no earlier GPU's archive stays in its derived data. A Beam install signed with your own certificate writes its IPA as `<build folder>/ipad-<GPU>.ipa`, never over the full `<name>-iPad.ipa` that other sideloading tools get.
- **A GPU the build doesn't know.** A later iPad (an M6, say) still runs the iPad build. With no archive for its GPU, its log says `pipeline archive bundled with the app: none for this GPU (applegpu_g18g; … has applegpu_g15g.mtl4a, …): the bases are built on the device`, and the game builds its pipelines on its first start, as a build with `--gpu none` does. Nothing fails; the first start is just longer. `--gpu` with the name from that line builds its archive.
- **Both at once.** The two builds share the build folder's extracted files and shaders. Each keeps its own app build, pipeline archive and Xcode project, so building one never rebuilds the other.
- **Front ends.** Without `--device`, the script builds for the iPhone as it always has, so NX Play and other front ends keep working. To build for an iPad with an M3 or later from NX Play or another front end, add `--device ipad` to the build script's options; the iPad mini 8 (A20 Pro) takes the iPhone build, with no `--device`. Beam picks the build for the device you install on.

## Xcode and the Metal compiler

- **The devices.** Supported: an iPhone 18 or later, the iPhone Duo and the iPad mini 8 (the iPhone build), an iPad with an M3 chip or later (the iPad build), and every M-series Mac (M1 on) on macOS 27.2 or later (the Mac build).
- **The chip.** NX 18's iOS app is built for one chip per build, on iOS 27.2: `dm/ios/project.yml` sets deployment target 27.2 and `-mcpu=$(DM_CPU)`, which the device's settings fill in: `apple-a20` for the iPhone build, `apple-m3` for the iPad build ([iPhone and iPad builds](#iphone-and-ipad-builds)).
- **The system.** An IPA from this tree needs iOS or iPadOS 27.2 or later. A Mac app needs macOS 27.2 or later. Neither runs on older systems. The iPhone build doesn't run on chips before the A20, or on an M3 or M4 iPad; the iPad build doesn't run on chips before the M3. Each app checks the hardware when a game starts and refuses anything else, whatever CPU it was compiled for: the iPhone build needs the A20's GPU family (Apple10) and its CSSC instructions, the iPad build an M3-class chip (the Apple9 GPU family with 3 or more performance cores). The Gate says which devices the build is for (`dm/ios/Sources/main.m` `front_ios_device_check`).
- **AV1 movies.** Every supported iPhone and iPad decodes AV1 in hardware (VideoToolbox), so the iOS build leaves dav1d out: `gen_build.py` and `compile_check.py` take `dm/host/Makefile`'s commands with `NO_DAV1D=1` (`-DDM_NO_DAV1D`). That makes the app's executable about 1 MB smaller (the Release build: 16.7 to 15.7 MB; zipped, 4.44 to 4.06 MB). Every Mac build (the per-game host, the Mac app) keeps dav1d for the M1 and M2, which have no AV1 decoder ([movies](reference/movies.md#av1-movies-through-sdk-22s-decoder)).
- **Textures.** Switch games use BC-compressed textures, and older iPhones can't read them.
- **The compilers.** `dm/gfx/tools/dmsh_chain.lock` records the baseline Metal compilers for Xcode 27.2 and Xcode 27.3, and Metal compiler `32023.922` and higher is accepted without `--allow-other-metal`. Xcode 27.3 needs macOS 27.3; on macOS 27.2, take Xcode 27.2.
- **The exact builds.** Xcode 27.2: build 27B52, Metal Toolchain 27B47, compiler 32023.922.4. Xcode 27.3: compiler 32023.928.1 (beta: 32023.925.10). Each compiler's shaders get their own cache entries, so switching Xcodes rebuilds the shaders once and doesn't mix them.
- **Older compilers.** An Xcode whose Metal compiler is older than `32023.922` is refused by the build check. `--allow-other-metal` builds anyway, but untested shaders can render wrong pictures.
- **Shader language.** The game shaders are MSL 4.1 on both platforms (`-std=metal4.1`).

## A game without a profile

No NX 18 profile for your game yet? The script surveys the game and makes a first try at a build, with settings it guesses. That first try may well not start. To bring the game up properly: [Port another game](development.md#port-another-game).
