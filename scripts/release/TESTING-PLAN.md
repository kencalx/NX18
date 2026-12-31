# NX 18 System X3.0 Preview — Testing Plan

Thank you for testing **NX 18 System X3.0 Preview** (`x3-preview`). You do **not** need to run every suite — pick the ones that match your hardware and share your results in Discord using the template at the bottom.

---

## Priority Tiers & Suggested Focus

| Priority | Focus | Best Tester Setup |
|---|---|---|
| **P0** | Install, `x3-preview` onboarding, `.nx` Virtual Carts, core gameplay | Any Apple Silicon Mac, iPhone 18+, or M3/M4/M5 iPad |
| **P1** | Controllers, iPad layout, Beam Link / cellular, Beam Stream, Multiplayer | Mac + iPhone/iPad pair, or two players |
| **P2** | Mii Studio, 3D in-game Miis, physical/virtual Amiibo, Widgets & Replay polish | iPhone (NFC), Mii-capable games, macOS/iOS desktop widgets |

---

## Suite 1 — Installation, Gatekeeper & `x3-preview` Onboarding (P0)

- [ ] **Checksum check:** `shasum -a 256 -c SHA256SUMS.txt` reports `OK` for every file.
- [ ] **Mac DMG Gatekeeper:** `NX18-Beam-X3.0-preview.dmg` mounts cleanly, drags to `/Applications`, and **NX 18 Beam** launches with no Gatekeeper block or "damaged app" warning.
- [ ] **What's New sheet:** First launch displays **NX 18 X3.0** features (`.nx` Virtual Carts, Beam for iOS/iPadOS & Beam Stream, Friends & Multiplayer, Mii Studio & Amiibo).
- [ ] **Beam Setup (`x3-preview`):**
  - Fresh Mac: Setup clones the `x3-preview` branch and installs tools/venv cleanly.
  - Existing checkout on `main` or `X2.0.2`: `nx18-setup.sh --check` flags that an update is available and offers to switch to `x3-preview`.
- [ ] **iOS / iPadOS install:** App installs via Mac Beam, SideStore/AltStore/Sideloadly, or Xcode and launches cleanly without crashing.
- [ ] **Widgets & Live Activity:** Home Screen widget appears and populates; a build or cart push displays a Live Activity (iOS) with live progress.
- [ ] **Offline Help & Manual:**
  - Mac: **Help → NX 18 Beam Help (`⌘?`)** searches topics (`N18C`, `MiiModel`, `Beam Stream`, `ZeroTier`, `Amiibo`) and **Open Manual (PDF)** opens the 22-page `NX18-Manual.pdf`.
  - iOS: **Settings → Stats & Diagnostics → NX 18 Help & Manual** opens searchable Help and the bundled PDF Manual offline.

---

## Suite 2 — Sealed `.nx` (`N18C`) Virtual Carts & Library Management (P0)

- [ ] **Convert to `.nx`:** Convert a legally owned game (`.nsp`, `.xci`, `.nsz`, or dump) into a sealed `.nx` Virtual Cart and confirm it appears with the **Playable Cart** badge and artwork.
- [ ] **Refresh Cart vs. Rebuild Cart:** Run **Refresh Cart** (fast engine/profile refresh) and verify it succeeds much faster than a full **Rebuild Cart**. Confirm **Rebuild Cart** also finishes cleanly.
- [ ] **Keychain `prod.keys` vault:** Confirm `prod.keys` persists securely across relaunches without needing to re-pick it for every game.
- [ ] **Type-to-search on Beam Home:** On Home (Mac or iOS with keyboard), start typing a game title directly without clicking a search bar; confirm search opens automatically and filters live.
- [ ] **Clean cart removal (no ghost placeholders):** Remove or offload a `.nx` cart and confirm **no blank/placeholder card remains** in the library or All Games view.
- [ ] **iOS 1-slot cart import & activation:** Import a `.nx` cart into iOS Beam, activate it, and launch it successfully.

---

## Suite 3 — Core Gameplay, Bowser Engine, Frame-Gen & Replay Clips (P0)

- [ ] **Launch & play:** Play at least one Switch 1 title (and a Switch 2 title if owned) for 15–20 minutes on Mac and/or iPhone/iPad.
- [ ] **Bowser Dynamic Fit / Auto-HDR / Display P3:** Toggle Auto-HDR and display scaling options; verify colors, contrast, and text legibility look accurate (no blown-out highlights or washed-out blacks).
- [ ] **Frame-Gen pacing:** Test Frame-Gen on/off in a demanding title; note smoothness, input feel, and any visual artifacts/ghosting.
- [ ] **Thermals & battery:** Note subjective heat, fan noise (Mac), or battery drain percentage over 15 minutes of continuous play.
- [ ] **Audio:** Verify music, SFX, and voice sync cleanly (with built-in speakers, headphones, and Spatial Audio if enabled).
- [ ] **30s Replay Clips & Album:** Trigger a screenshot and a 30-second Replay Clip; open **Album**, preview both, and trim/export a clip copy.

---

## Suite 4 — Controllers, Touch Layout & External Display (P1)

- [ ] **Controllers:** Pair and test at least one controller (DualSense, Xbox, Pro Controller, Joy-Con, or Switch 2 BLE controller). Verify sticks, triggers, rumble, and button prompts.
- [ ] **Motion / gyro:** Test gyro aiming or **Right-Stick Motion** in a supported game.
- [ ] **iOS Touch Layout Editor:** Move and resize touch buttons, verify midline snapping, save, and confirm the custom layout applies in-game.
- [ ] **iPad orientation polish:**
  - **Portrait:** Confirm the top status bar is **not** cut off.
  - **Landscape:** Confirm hero artwork is balanced (not oversized) and buttons/cards are comfortably sized and legible.
- [ ] **TV / External display:** Test AirPlay or USB-C HDMI output from iPhone/iPad (or full-screen on an external monitor on Mac).

---

## Suite 5 — Beam Link, Beam Sync & Cellular Remote Access (P1)

- [ ] **Wi-Fi pairing:** Pair iPhone/iPad with Mac Beam via QR code or nearby Bonjour discovery (`_nx18beam._tcp`). Confirm library refreshes promptly.
- [ ] **Cart push over USB & Wi-Fi:** Push a `.nx` cart from Mac Beam to iPhone/iPad; verify progress updates accurately and the cart plays after transfer.
- [ ] **Wi-Fi OFF cellular test:** Disable Wi-Fi on iPhone/iPad (cellular only) and reconnect to your home Mac:
  - Note whether your home ISP is Direct/UPnP or Carrier/Double-NAT (Cloud Bridge).
  - Verify library refresh succeeds and note latency/time to connect.
- [ ] **Live connection status icon:** Confirm the status icon next to the clock changes dynamically to reflect the actual connection type (Wi-Fi, AWDL/P2P, Cellular, Offline) instead of staying static.
- [ ] **Unified 4-category Settings:** Confirm Settings is cleanly organized into **Player**, **Multiplayer & LAN**, **Storage & Amiibo**, and **Stats & Diagnostics** (plus Mac-only **Games & Controls** and **iOS & Signing**).

---

## Suite 6 — Beam Stream: Mac Host → iPhone / iPad Client (P1)

- [ ] **Dedicated Beam Stream button:** Confirm Beam Stream has its own button outside the `+` menu on iOS Home.
- [ ] **Start & stop session:** Launch a Mac game via Beam Stream to iPhone/iPad, play for 5–10 minutes, and stop cleanly from either side (verify Mac returns to Beam cleanly).
- [ ] **Video quality & HDR:** Test default `auto`, `hevc10` (10-bit HDR), and `av1` (if supported); note sharpness, frame pacing, and stalls/artifacting.
- [ ] **Audio routing:** Confirm clean stereo audio arrives on the client and Mac local audio mutes when requested (`DM_STREAM_MUTE_LOCAL`).
- [ ] **Input latency:** Test both touch controls and a physical controller paired to the iPhone/iPad; note responsiveness on LAN vs. cellular/Tailscale.

---

## Suite 7 — Friends, Invites, E2EE Chat, Multiplayer & GameChat (P1/P2)

- [ ] **Add friends:** Exchange Friend Codes or scan QR codes between two devices/testers; confirm friend appears in the Friends list.
- [ ] **Live status & transports:** Check **Settings → Multiplayer & LAN → Transports** and run **Test Connection**; verify Cloudflare Social Relay and P2P (LAN/AWDL) statuses read accurately (CloudKit green only when entitled).
- [ ] **E2EE chat & 1-tap invites:** Send encrypted text messages and a game invite; confirm the recipient receives the toast/notification and can jump in with one tap.
- [ ] **Local / WAN multiplayer (`ldn`):** Start a multiplayer room across two devices on LAN/AWDL, and if possible over ZeroTier WAN (`DM_NET_MODE=zerotier`); verify lobby discovery and match stability.
- [ ] **GameChat voice:** Join a voice party between two devices, test mic mute/unmute, and check audio clarity/echo cancellation.

---

## Suite 8 — Mii Studio, 3D In-Game Miis & Amiibo NFC Shelf (P2)

- [ ] **Zero-firmware Mii creation:** Open **Mii Studio** with no firmware files, create and customize a Mii (face, hair, colors, favorite color), save, edit, duplicate, and delete.
- [ ] **QR / Studio code import & export:** Export a Mii code/QR and re-import it on the same or another device; confirm attributes match.
- [ ] **Profile avatar sync:** Set a Mii as your NX 18 Profile picture; confirm it renders cleanly on Home, Settings, and Friends.
- [ ] **In-game Miis:** Test a game using the Mii applet (`front_mii_applet`) and, if you have your own optional `0100000000000802` `MiiModel` archive extracted, verify 3D Mii rendering in-game.
- [ ] **Amiibo NFC Shelf:**
  - Physical figure (iPhone): Tap a real Amiibo via NFC and confirm the game detects it.
  - Virtual `.bin` Amiibo: Load a virtual Amiibo, write game save data (e.g., gear/fighter data), relaunch, and confirm persistence.

---

## Copy-Paste Discord Test Report Template

```text
**NX 18 System X3.0 Preview — Test Report**
- **Build / Commit:** (copy from START-HERE.md)
- **Devices / Chip / OS:** e.g., MacBook Pro M4 Max (macOS 27.3), iPhone 18 Pro (iOS 27.3)
- **Install Method:** DMG / Mac Beam -> iOS / SideStore / Xcode
- **Suites Run:** e.g., S1, S2, S3, S5, S6
- **Games Tested (Title + Version):** e.g., Game Name v1.2.0 (.nx)

**Results**
- Passed: ...
- Failed / Issues: ...
- Performance / Thermals / Battery: ...

**Issue Details (if any)**
- Steps to reproduce:
  1. ...
  2. ...
- Expected vs. Actual: ...
- Logs attached: `log.txt` (NO keys, ROMs, .nx carts, or personal saves!)
```
