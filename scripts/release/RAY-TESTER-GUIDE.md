# NX18 Ray — System X3.0 Preview Tester Guide

Welcome to the **NX18 Ray** tester package (`x3-preview`). **NX18 Ray** is the cross-platform companion app suite for **Windows (x64)**, **Linux (x64)**, **Android (arm64-v8a)**, **iPhone & iPad (`iOS/iPadOS 18.0+`)**, and **Apple TV (`tvOS 27.2+`)**.

> **What Ray does (and doesn't do):** Ray lets you pair with a Mac running **NX 18 Beam** for **Beam Stream** gameplay (HW **AV1** / **10-bit HEVC** / **HEVC** / **H.264** over LAN or WAN/Cellular tunnel, with an **HDR10 toggle**, **Rust-GPU post-FX filters** on desktop, **GameShare P2–P4** couch co-op, and an **always-hidden HUD** revealed by double-tap or controller); build, inspect, enrich, verify, split, and serve sealed `.nx` (`N18C`) Virtual Carts (Windows, Linux, Android); and sync your **NX 18 Profile & E2EE Friends**. Ray does **not** run Switch games natively on non-A20/non-Mac devices — native Metal 4 execution lives in **NX 18 Beam** (Mac, iPhone 18+, M3/M4/M5 iPad).

> **Legal reminder:** NX18 Ray includes **no games, no `prod.keys`, and no system firmware**. Use only your own legally owned and dumped game files and keys. Never share keys, ROMs, NSPs, XCIs, Virtual Carts, or personal saves in Discord.

---

## What's Included

| File | Platform | Purpose |
|---|---|---|
| `NX18-Ray-X3.0-preview-Windows-x64.exe` | Windows 10/11 (x64) | Single portable executable (double-click for GUI, pass flags for CLI). |
| `NX18-Ray-X3.0-preview-Linux-x64.tar.gz` | Linux (x86_64) | `nx18-ray` binary + `.desktop` entry + icon + `install-local.sh`. |
| `NX18-Ray-X3.0-preview-Android-arm64.apk` | Android 10+ (`arm64-v8a`) | Sideloadable APK with `libnx18_ray_jni.so` (hardware `MediaCodec` + low-latency `AAudio` with `AudioTrack` fallback). |
| `NX18-Ray-X3.0-preview-iOS-unsigned.ipa` | iPhone & iPad (`iOS/iPadOS 18.0+`) | Standalone **NX18 Ray** companion app for non-A20 iPhones & iPads (HW AV1 / 10-bit HEVC HDR10 streaming, E2EE Friends, GameShare). |
| `NX18-Ray-X3.0-preview-tvOS-unsigned.ipa` | Apple TV 4K (`tvOS 27.2+`) | Wireless living-room **NX18 Ray** dock with HW AV1 / 10-bit HEVC HDR10 streaming and up to 4 Bluetooth controllers (`P1–P4`). |
| `NX18-Manual.pdf` | All | 22-page A5 illustrated NX 18 System X3.0 manual. |
| `RAY-TESTING-PLAN.md` | All | 8-suite Ray testing checklist and copy-paste Discord report template. |
| `SHA256SUMS.txt` | All | SHA-256 checksums for verifying every file in this archive. |

*(Mac and A20/M-series iOS/iPadOS **NX 18 Beam** native apps are distributed in the separate `NX18-Beam-X3.0-Preview-Testers.zip` package.)*

---

## Verify Checksums (Optional)

- **macOS / Linux:**
  ```bash
  shasum -a 256 -c SHA256SUMS.txt
  ```
- **Windows (PowerShell):**
  ```powershell
  Get-FileHash .\NX18-Ray-X3.0-preview-Windows-x64.exe -Algorithm SHA256
  ```

---

## Quick Start by Platform

### Windows 10 / 11 (x64)
1. Save `NX18-Ray-X3.0-preview-Windows-x64.exe` anywhere convenient and double-click to launch the GUI (no installer needed; no stray console window).
   - Running from Command Prompt / PowerShell with arguments (e.g. `.\NX18-Ray-X3.0-preview-Windows-x64.exe --help`) runs CLI mode.
2. *(Optional, recommended for Beam Stream):* Install **FFmpeg** on `PATH` (for example `winget install Gyan.FFmpeg`) to enable hardware-accelerated **AV1** and **HEVC 10-bit** decoding. Without FFmpeg, Ray automatically falls back to its built-in **Cisco OpenH264** decoder with zero extra setup.
3. If Windows SmartScreen prompts on an unsigned preview build, choose **More info → Run anyway**.

### Linux (x86_64, X11 or Wayland)
1. Extract and install locally:
   ```bash
   tar -xzf NX18-Ray-X3.0-preview-Linux-x64.tar.gz
   cd nx18-ray-linux-x64
   ./install-local.sh
   ```
   This installs `~/.local/bin/nx18-ray`, the application icon, and the desktop launcher entry. (You can also run `./nx18-ray` straight from the extracted folder.)
2. *(Optional, recommended for Beam Stream):* Install your distro's `ffmpeg` package to enable **AV1** and **HEVC 10-bit** decoding; otherwise built-in **OpenH264** works automatically.

### Android 10+ (`arm64-v8a`)
1. Copy `NX18-Ray-X3.0-preview-Android-arm64.apk` to your device and tap to install (enable **Install unknown apps** for your file manager/browser if prompted), **or** install via ADB:
   ```bash
   adb install -r NX18-Ray-X3.0-preview-Android-arm64.apk
   ```
   - **Signing & upgrades:** CI builds signed with the persistent release keystore support in-place `adb install -r` upgrades. If a preview build was built without CI keystore secrets (falling back to an ephemeral debug keystore), upgrading from a build with a different signing certificate fails with `INSTALL_FAILED_UPDATE_INCOMPATIBLE` — run `adb uninstall org.nx18.ray` first (this clears app-private data), then install the new APK.
2. Launch **NX18 Ray**. The top bar shows your device's auto-detected hardware decoder (`HW: AV1`, `HW: HEVC`, or `HW: H264`).
3. Supports on-screen touch controls, Bluetooth gamepads, accelerometer/gyro motion forwarding, haptic rumble, and `nx18beam://friend` deep links.

### iPhone & iPad (`iOS / iPadOS 18.0+`)
1. Sideload `NX18-Ray-X3.0-preview-iOS-unsigned.ipa` with **SideStore**, **AltStore**, **Sideloadly**, or **Xcode** (works on any iPhone or iPad running iOS/iPadOS 18.0+, including devices that do not run native Metal 4 NX 18 Beam).
2. Pair with your Mac running **NX 18 Beam** over LAN or WAN/Cellular, choose your codec (`Auto` / `AV1` / `HEVC` / `H.264`) and optional **HDR10**, and stream with touch controls or a paired Bluetooth/USB-C controller.
3. During gameplay the HUD stays hidden by default; double-tap the top edge or press your controller HUD combo to toggle the overlay.

### Apple TV 4K (`tvOS 27.2+`)
1. Sideload `NX18-Ray-X3.0-preview-tvOS-unsigned.ipa` via **Xcode** (Devices & Simulators) or a tvOS sideloader.
2. Pair with Mac **NX 18 Beam** over your local network (auto-discovered via `_nx18beam._tcp` or manual host/port/PIN) or enter a **6-char GameShare Join Code**.
3. Pair up to 4 Bluetooth controllers directly to your Apple TV for living-room `P1–P4` HW AV1 / 10-bit HEVC HDR10 streaming.

---

## Reporting Bugs & Test Results in Discord

Follow [RAY-TESTING-PLAN.md](RAY-TESTING-PLAN.md) and paste the report template into Discord.

### One-Tap Sanitized Report (Recommended)
- In **Settings**, click **Copy Discord Tester Report** (Windows, Linux, Android, and iOS) to automatically strip usernames, IPs, emails, keys, and tokens and copy a Discord-ready summary.

### Where Ray Stores Settings & Data
- **Windows:** `%APPDATA%\NX18\Ray`
- **Linux:** `~/.config/NX18/Ray` (or `$XDG_CONFIG_HOME/NX18/Ray`)
- **Android:** App-private storage (`files/nx18_ray`)
- **iOS / tvOS:** App sandbox (`Application Support` / `UserDefaults` + Keychain)

### What NOT to Attach
- Never upload `prod.keys`, `title.keys`, game files (`.nsp`/`.xci`/`.nsz`/`.nx`), firmware dumps, or personal save files.
- Redact personal IPs, emails, or hostnames before posting publicly.
