# Getting started

This guide takes you from a fresh Mac to playing your legally owned and acquired Switch and Switch 2 games on **Mac, iPhone, and iPad** using **NX 18 System X3.0**.

## 1. What you need

- **An Apple silicon Mac** (M1 or later) on macOS 27.2 or later with Metal 4. Building requires **Xcode 27.2 or 27.3**, [Homebrew](https://brew.sh), and Python 3.12+. (Virtual Macs lack Metal 4 and are not supported.)
- **An iPhone or iPad** (optional): iPhone 18 / iPhone Duo / iPad mini 8 (takes the iPhone build) or M3+ iPad (takes the iPad build), running iOS/iPadOS 27.2 or later.
- **Your own game dumps** and, for `.nsp`, `.xci`, `.nsz`, or `.xcz` files, the `prod.keys` dumped from your own Switch. `.nup`, `.nx`, and dump folders require no keys.

NX 18 includes no games, keys, firmware, or mods.

## 2. Set up NX 18 Beam on your Mac

1. **Download Beam.** Grab `NX18-Beam-<version>.dmg` from the [latest release](https://github.com/kencalx/NX18/releases/latest), drag **NX 18 Beam** to **Applications**, and open it.
2. **Install Xcode & Homebrew.** Install Xcode 27.2 (macOS 27.2) or 27.3 (macOS 27.3) from [Apple's downloads](https://developer.apple.com/download/all/?q=Xcode%2027), open it once, and install [Homebrew](https://brew.sh).
3. **Finish Setup.** Beam checks your Mac for NX 18, `xcodegen`, `zstd`, Rust/tooling, and Python packages. Click **Fix All** to install what's missing (no `sudo` required).
4. **Create your Profile & connect your NX 18 folder.** Choose an iCloud Drive folder to share saves, captures, your Profile, touch layouts, guides, and your Mii Studio database across devices.
5. **Choose `prod.keys`** (if using `.nsp`/`.xci`/`.nsz`/`.xcz`) in **Settings › Player** or **iOS & Signing**. Beam stores only the file location, never its contents.

## 3. Install NX 18 Beam on iPhone or iPad

In X3.0, **one app** — **NX 18 Beam for iOS** — hosts your entire game library, Friends Hub, Mii Studio, Amiibo Shelf, Home Screen widgets, and Live Activity inside a single app slot.

1. Add your Apple Developer account in **Xcode › Settings › Apple Accounts** (or import your `.p12` certificate and `.mobileprovision` profile in Mac Beam under **Settings › iOS & Signing**).
2. Connect your iPhone or iPad via USB-C, unlock it, and tap **Trust**.
3. On the device, enable **Settings › Privacy & Security › Developer Mode**, restart, and tap **Enable**.
4. In Mac Beam, open **Settings › iOS & Signing**, select your device, and click **Install / Update Beam for iOS**.

With a paid Apple Developer account, Beam signs the app with:
- **Full RAM** (`increased-memory-limit` + `extended-virtual-addressing`)
- **CloudKit** (`iCloud.org.nx18.beam`) for Friends, chat, and invites
- **App Group** (`group.org.nx18.<tag>`) for live widget sync (register it in Apple Developer and assign it to `.beam`, `.beam.widget`, and `.beam.activity` for live sync)
- **NFC Tag Reading** for physical Amiibo scanning on iPhone

Apple's restricted `com.apple.developer.networking.multicast` entitlement is automatically pre-checked and skipped unless Apple approved it for your team, so installs finish cleanly on the first pass.

> **Free Apple ID?** Export the unsigned IPA via **Export Beam for iOS IPA…**, sideload it with SideStore or AltStore Classic, and add **Increased Memory Limit** using GetMoreRam ([README](../README.md#increased-memory-limit)).

### Pair Mac and iPhone with Beam Link

1. On iPhone/iPad Beam, open **Settings › Multiplayer & LAN** (or Quick Hub) and tap **Scan QR**.
2. In Mac Beam, open **Settings › Multiplayer & LAN** and show the Beam Link QR code.
3. Pairing enables wireless **Beam Sync** (pushing `.nx` Virtual Carts, Miis, and 3D `MiiModel` assets) and **Beam Stream** (playing Mac games remotely over Wi-Fi or Tailscale for cellular access).

## 4. Without Beam: Terminal or NX Play

### Set up with the script

Download `nx18-setup.sh` and `nx18-build.sh` from the [latest release](https://github.com/kencalx/NX18/releases) (also in `scripts/release/`), then run:

```bash
bash ~/Downloads/nx18-setup.sh
```

`--check` audits without changing anything; `--yes` accepts all prompts.

### Build with the script

```bash
cp -n ~/Downloads/nx18-build.sh ~/nx18-build.sh
```

Edit `GAME`, `KEYS`, and `TARGET` (`iphone`, `ipad`, or `mac-app`) at the top, then run:

```bash
bash ~/nx18-build.sh
```

Full CLI flags and options: [Building](building.md).

### Build with NX Play instead

[NX Play](https://github.com/varyform/nx-native-wrapper) is an independent community Mac app. To point it at NX 18:

1. Run `nx18-setup.sh` (or `git clone https://github.com/kencalx/NX18.git ~/NX18`).
2. Open **NX Play › Settings › General**, set **nxnative repository** to `~/NX18`, then run **Install Missing** in Setup.
3. Select Xcode 27.2 or 27.3 (`sudo xcode-select -s /Applications/Xcode-27.3.app`) and leave **Allow a Metal compiler nxnative didn't test** off.
4. For M3+ iPads, pass `--device ipad` (or build via Beam / `nx18-build.sh` with `TARGET="ipad"`).

## 5. Add games and play

1. **Drop your game** onto Mac Beam (folder of NSP/XCI/NSZ/XCZ, dump folder, `.nup`, or `.nx`) or press **⌘O**.
2. **Build** for Mac or convert to a sealed **`.nx` Virtual Cart** (`N18C`) for iPhone/iPad ([Virtual Carts](virtual-carts.md)).
3. **Play on Mac** from the Library or **Beam Home** (`⌃⌘H`), or **push/import** the `.nx` cart into iOS Beam and tap **Play**.
4. **Optional extras:** set up **Friends & Multiplayer** ([multiplayer.md](multiplayer.md)), create your **Mii** and scan **Amiibos** ([mii-amiibo.md](mii-amiibo.md)), or add frame-rate/Ultrawide mods and guides ([playing.md](playing.md)).

## 6. Standalone IPAs & sideloading

If you export a standalone per-game IPA (from Beam's **Show IPA** or `nx18-build.sh`), install it with Xcode, AltStore Classic, SideStore, or LiveContainer. Remember:
- Use **AltStore Classic**, not AltStore PAL.
- **Sideloadly** rejects bundled Metal 4 `.mtl4a` archives; use another tool or rebuild with `--gpu none`.
- **Never delete an app before updating** — install the new IPA over it to keep saves.
- Verify **Increased Memory Limit** in the log (`room to the memory limit` ~7.9–8.0 GB on iPhone 18 Pro Max).

## 7. Reporting a problem

- **iPhone / iPad:** in-game menu › **Share log** (`log.txt` and `log.prev.txt`), or Beam **Settings › Stats & Diagnostics**.
- **Mac:** `python3 scripts/bug_report.py <title ID>`.
- Post on [GitHub Issues](https://github.com/kencalx/NX18/issues). Never attach game files, keys, or firmware.
