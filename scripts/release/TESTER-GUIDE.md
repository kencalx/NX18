# NX 18 System X3.0 Preview — Tester Guide

Welcome to the **NX 18 System X3.0 Preview** tester package (`x3-preview`). This bundle includes everything needed to install and test **NX 18 Beam** on Apple Silicon Macs, iPhone, and iPad.

> **Legal reminder:** NX 18 includes **no games, no `prod.keys`, and no system firmware**. Use only your own legally owned and dumped game files and keys. Never share keys, ROMs, NSPs, XCIs, Virtual Carts, or personal saves in Discord.

---

## What's Included

| File | Purpose |
|---|---|
| `NX18-Beam-X3.0-preview.dmg` | Signed, notarized **NX 18 Beam** app for Apple Silicon macOS (drag to `/Applications`). |
| `NX18-Beam-X3.0-preview-iOS-unsigned.ipa` | Universal unsigned **NX 18 Beam** app for iPhone & iPad (includes Home Screen Widgets, Live Activity, offline shader engine, and bundled Manual). |
| `NX18-Beam-X3.0-preview-tvOS-unsigned.ipa` | Unsigned **NX18 Ray** app for Apple TV (`tvOS 27.2+`) — wireless living-room dock with HW AV1 / 10-bit HEVC HDR10 streaming and up to 4 Bluetooth controllers. |
| `NX18-Manual.pdf` | 22-page A5 illustrated System X3.0 user manual (also viewable offline inside both Mac and iOS Beam). |
| `TESTING-PLAN.md` | Structured 9-suite testing checklist and copy-paste Discord bug report template. |
| `nx18-setup.sh` | Standalone terminal setup script defaulting to the `x3-preview` branch. |
| `nx18-build.sh` | Standalone terminal build script for building games from your own files. |
| `SHA256SUMS.txt` | SHA-256 checksums for verifying every file in this archive. |

*(Windows, Linux, and Android **NX18 Ray** apps are distributed in a separate package.)*

---

## Requirements

- **Mac:** Apple Silicon (M1 or newer) running **macOS 27.2+**. Building games or `.nx` Virtual Carts requires **Xcode 27.2 or 27.3** with the **Metal Toolchain** (Beam's built-in setup guides you through everything except downloading Xcode).
- **iPhone / iPad:** **iPhone 18 or newer** (A20), iPhone Duo, iPad mini 8, or **M3 / M4 / M5 iPad** running **iOS / iPadOS 27.2+**.
- **Apple TV (optional):** **Apple TV 4K** running **tvOS 27.2+** (streams games from Mac Beam via `NX18-Beam-X3.0-preview-tvOS-unsigned.ipa`).
- **Optional:** Physical game controller (DualSense, Xbox, Pro Controller, Joy-Con, or Switch 2 BLE controller), physical Amiibo figures (for iPhone NFC testing), and a second device for multiplayer / Beam Stream testing.

---

## Verify Checksums (Optional)

From the unpacked folder in Terminal:

```bash
shasum -a 256 -c SHA256SUMS.txt
```

Every line should print `OK`.

---

## Quick Start — macOS

1. Open `NX18-Beam-X3.0-preview.dmg` and drag **NX 18 Beam** into **Applications**.
2. Launch **NX 18 Beam** from `/Applications`. Because the DMG is Developer ID signed and notarized, it opens cleanly without Gatekeeper warnings.
3. On first launch, follow **Beam Setup** — it checks Xcode, Homebrew tools (`xcodegen`, `zstd`), Python dependencies, and automatically clones (or switches your existing clean clone to) the `x3-preview` branch.
   - Prefer Terminal? Run:
     ```bash
     bash nx18-setup.sh
     ```
     Use `bash nx18-setup.sh --check` for a read-only check first.
4. Add your own game folder (`.nsp`, `.xci`, `.nsz`, `.xcz`, `.nup`, or dump) to start building or converting to a sealed `.nx` Virtual Cart.
5. Open **Help > NX 18 Beam Help** (`⌘?`) at any time for offline searchable docs and the **Open Manual (PDF)** button.

---

## Quick Start — iPhone & iPad

Choose whichever install method fits your setup:

### Option 1: Install from Mac Beam (Recommended for Mac + iOS testers)
1. Connect your iPhone or iPad to your Mac via USB (trust the computer on-device).
2. In Mac Beam, open **Settings → iOS & Signing**.
3. Pick your connected device and click **Install / Update Beam for iOS**.
   - Mac Beam signs the app, widgets, and Live Activity with your Apple account and enables **Increased Memory Limit** automatically.

### Option 2: SideStore / AltStore / Sideloadly (1 App Slot)
1. Sideload `NX18-Beam-X3.0-preview-iOS-unsigned.ipa` directly with SideStore, AltStore, or Sideloadly.
2. Import your own `.nx` Virtual Carts in-app, **or** pair with Mac Beam via **Beam Link** (Wi-Fi QR code, Bonjour, or cellular) to push carts and stream games.
   - **Tip:** Free/sideloaded accounts automatically fall back to Cloudflare Social Relay + local storage when CloudKit or App Group entitlements are unavailable.

### Option 3: Manual Xcode Signing
- If you hold a paid Apple Developer account and want full **iCloud CloudKit**, **App Group**, and **LAN Multicast** capabilities, sign with your Team ID and ensure **Increased Memory Limit** is enabled on the App ID and provisioning profile.

### Apple TV (tvOS 27.2+) — Wireless Living-Room Dock
1. Sideload `NX18-Beam-X3.0-preview-tvOS-unsigned.ipa` via Xcode (Devices & Simulators) or a tvOS sideloader.
2. Pair with Mac Beam over your local network (auto-discovered via `_nx18beam._tcp` or manual host/port/PIN) or enter a **6-char GameShare Join Code**.
3. Pair up to 4 Bluetooth controllers directly to your Apple TV for living-room `P1–P4` HDR streaming.

---

## Reporting Bugs & Test Results in Discord

See [TESTING-PLAN.md](TESTING-PLAN.md) for the full 9-suite test checklist and copy-paste report template.

### One-Tap Sanitized Report (Recommended)
- Both **Mac Beam** (**Settings → Stats & Diagnostics**) and **iOS Beam** (**Settings → Stats & Diagnostics** / Game Diagnostics) include a **Copy Discord Tester Report** button that strips local usernames, IPs, emails, keys, and tokens automatically and copies a ready-to-paste Discord summary.

### Where to Find Logs
- **macOS:** Open **Settings → Stats & Diagnostics** in Beam, or inspect the game's build/run log path shown in any error banner. For deeper diagnostics from a checkout, run:
  ```bash
  python3 scripts/bug_report.py
  ```
- **iPhone / iPad:** Open the **Files** app → **On My iPhone (or iPad) → NX 18 Beam → `log.txt`**, or view diagnostics in **Settings → Stats & Diagnostics**.

### What NOT to Attach
- Never upload `prod.keys`, `title.keys`, game files (`.nsp`/`.xci`/`.nsz`/`.nx`), firmware dumps, or personal save files.
- Redact personal hostnames, emails, or IP addresses before posting publicly.
