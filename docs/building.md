# Building

This page covers every way to build NX 18 X3.0 games and Virtual Carts: **NX 18 Beam** (recommended), **`nx18-fast`**, the release scripts, and **`scripts/build_ipa_from_nsp.py`**.

> New to NX 18? Follow [Getting started](getting-started.md) first.

## Quick start with the release scripts

Download `nx18-setup.sh` and `nx18-build.sh` from the [latest release](https://github.com/kencalx/NX18/releases/latest) (also in `scripts/release/`):

```bash
bash ~/Downloads/nx18-setup.sh          # checks Mac, Xcode 27.2/27.3, Metal toolchain, tools, Python deps
cp -n ~/Downloads/nx18-build.sh ~/nx18-build.sh
# Edit GAME, KEYS, and TARGET ("iphone", "ipad", or "mac-app") at top of ~/nx18-build.sh
bash ~/nx18-build.sh
```

`nx18-setup.sh --check` reports missing dependencies without modifying your Mac.

## Build from the command line

Inside your NX 18 checkout (with `prod.keys` outside the repo):

```bash
# Mac app
python3 scripts/build_ipa_from_nsp.py "<game folder>" -k "<prod.keys>" --platform mac-app

# iPhone IPA (A20 / iPhone 18 / iPhone Duo / iPad mini 8)
python3 scripts/build_ipa_from_nsp.py "<game folder>" -k "<prod.keys>" --device iphone

# iPad IPA (M3 / M4 / M5 iPads)
python3 scripts/build_ipa_from_nsp.py "<game folder>" -k "<prod.keys>" --device ipad
```

### Options

| Option | Purpose |
| --- | --- |
| `--platform mac` | Build only what running on this Mac needs (no iOS shaders/IPA) |
| `--platform mac-app` | Produce a double-clickable Mac `.app` |
| `--device iphone \| ipad` | Select A20 iPhone or M3+ iPad target |
| `--gpu g15g\|g16g\|g17g\|none` | Build offline pipeline archive for specific iPad GPU(s), or skip |
| `-p, --package <ver>` | Choose a specific update version from a multi-version folder (e.g. `v327680`, `v0`) |
| `--language <code>` | Set default game language (`ja`, `en-US`, `fr`, `zh-Hans`, etc.) |
| `--mods <dir>` / `--no-mods` | Include switchable FPS/Ultrawide mods and cheats, or skip |
| `--art` / `--logo` / `--icon` / `--manual` | Embed custom artwork and PDF manual |
| `--romfs separate` | Keep large RomFS outside the IPA for oversized games |
| `--shader-files` | Keep shader archive split for tools with 2 GiB file limits |
| `--show-fps` | Enable Vitals by default |
| `--prepare-xcode` | Emit `NxNative.xcworkspace` instead of an IPA |
| `--allow-other-metal` | Bypass the Metal compiler version guard (untested shaders may render incorrectly) |

### Build time

A first build translates every shader ahead of time and builds the offline pipeline archive: typically **30–60 minutes** on M-series Macs, requiring roughly **2× the game's size + 10 GB** of free disk space. Rebuilds reuse extracted files and cached shaders and finish in minutes.

## Switch 2 games

Switch 2 titles build from key-free containers or dumps (no `prod.keys` needed):

### From a `.nup` file
Pass the `.nup` file (or its parent folder). `scripts/pack_nup.py` reads the container directly, verifies SHA-256 hashes, and extracts NACP/icon metadata. For multi-program containers (such as a Nintendo Switch 2 Edition), pass `--program 0` to build program 0 when another program is unsupported (`python3 scripts/pack_nup.py game.nup --list` lists the programs).

### From a `.nx` file
Pass a **`.nx` Virtual Cart**. Unsealed `NXAR` files are read strictly as inputs to convert into sealed **`N18C`** Virtual Carts ([Virtual Carts](virtual-carts.md)).

### From a folder of files
Pass a dump folder containing `base/` (with `exefs/` and `romfs/`), optional `updates/<version>/`, and `dlc/`. See `scripts/pack_dump.py`.

## Install

- **Recommended:** push or sync `.nx` Virtual Carts into **NX 18 Beam for iOS** ([Virtual Carts](virtual-carts.md)).
- **Standalone IPA:** install via Beam, Xcode (`--prepare-xcode`), AltStore Classic, SideStore, or LiveContainer. Remember to grant **Increased Memory Limit** ([README](../README.md#increased-memory-limit)).

## iPhone and iPad builds

| Build target | Supported chips | Notes |
| --- | --- | --- |
| `iphone` | A20 (iPhone 18 family, iPhone Duo, iPad mini 8) | Compiled with `-mcpu=apple-a20`; leaves out software `dav1d` AV1 |
| `ipad` | M3, M4, M5 iPads | Compiled for M-series iPads; Beam targets only the connected iPad's GPU (`g15g`/`g16g`/`g17g`) |

Both targets share extracted game files and translated shaders, while keeping their build directories and pipeline archives separate.

## Xcode and the Metal compiler

Accepted Metal compilers: **32023.922 and higher**:
- **[Xcode](https://developer.apple.com/download/all/?q=Xcode%2027) 27.2** (build 27B52, Metal Toolchain 27B47, compiler 32023.922.4) on macOS 27.2
- **Xcode 27.3** (compiler 32023.928.1 / 32023.925.10 beta) on macOS 27.3

Older compilers are refused unless `--allow-other-metal` is passed.

## A game without a profile

When no matching profile exists in `dm/games/`, the script generates a survey (`<title ID>_survey/survey.md`), guesses a provisional profile (`dm/games/profile_guess.py`), runs a short heap check on Mac when virtual address memory is used, and produces a best-effort build. See [Port another game](development.md#port-another-game).
