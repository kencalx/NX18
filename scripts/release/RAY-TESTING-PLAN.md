# NX18 Ray — System X3.0 Preview Testing Plan

Thank you for testing **NX18 Ray** (`x3-preview`) across **Windows (x64)**, **Linux (x64)**, **Android (arm64-v8a)**, **iPhone/iPad (`iOS 18.0+`)**, and **Apple TV (`tvOS 27.2+`)**. Pick the suites that match your hardware and share results in Discord using the template at the bottom.

---

## Priority Tiers

| Priority | Focus | Best Tester Setup |
|---|---|---|
| **P0** | Launch, checksums, codec probe, `.nx` Virtual Cart builder, Beam Stream playback | Any Windows / Linux PC, Android device, iPhone/iPad, or Apple TV |
| **P1** | Beam Link Server → Mac/iOS, WAN/Cellular streaming, HDR10/AV1, controllers/gyro/haptics, Mac profile sync | Ray + Mac **NX 18 Beam** |
| **P2** | Standalone E2EE Friends, deep links, Rust-GPU post-FX, Batch & FAT32 Split/Join polish | Two testers or two devices |

---

## Suite 1 — Launch, Checksums & Hardware Codec Probe (P0)

- [ ] **Checksum check:** Verify downloaded file hash matches `SHA256SUMS.txt`.
- [ ] **Windows launch:** Double-clicking `NX18-Ray-X3.0-preview-Windows-x64.exe` opens the GUI cleanly with no stray console window; running with `--help` prints CLI commands cleanly.
- [ ] **Linux launch:** `./install-local.sh` installs `~/.local/bin/nx18-ray` and the `.desktop` entry; GUI opens cleanly on X11 and/or Wayland.
- [ ] **Android install & codec badge:** APK installs cleanly on Android 10+ (`arm64-v8a`), launches without crashing, and displays `HW: AV1`, `HW: HEVC`, or `HW: H264` in the top bar.
- [ ] **iOS & tvOS launch:** `NX18-Ray-X3.0-preview-iOS-unsigned.ipa` (iOS 18.0+) and `NX18-Ray-X3.0-preview-tvOS-unsigned.ipa` (tvOS 27.2+) display the **NX18 Ray** icon/branding and launch cleanly without crashing.
- [ ] **Desktop decoder fallback:**
  - Without `ffmpeg` on `PATH`: Settings reports FFmpeg unavailable and Beam Stream automatically negotiates H.264 via built-in Cisco OpenH264.
  - With `ffmpeg` on `PATH`: Settings detects FFmpeg and unlocks AV1 / HEVC 10-bit decoding.

---

## Suite 2 — Sealed `.nx` (`N18C`) Virtual Cart Builder, Batch & Tools (P0 — Windows / Linux / Android)

- [ ] **Scan & Build:** Point Ray at a legally owned game folder + your `prod.keys`, scan detected titles, and build a sealed `.nx` (`N18C`) Virtual Cart.
- [ ] **Inspect & Verify Integrity:** Open the built `.nx` cart in **Inspect** and run **Verify Integrity**; confirm `N18C` header, title metadata, and seal verification pass cleanly.
- [ ] **Enrich metadata/artwork:** Run **Enrich** on a cart and verify metadata/art updates cleanly without breaking the `N18C` seal.
- [ ] **Batch queue:** Queue 2+ titles in **Batch** and verify per-item progress updates and completion status.
- [ ] **FAT32 Split / Join:** Split a large `.nx` cart into 4 GiB parts and re-join it; verify integrity passes on the re-joined file.
- [ ] **Portable PSO Seed tools:** Test **Embed PSO Seed (.tsv)** and **Extract PSO Seed (.tsv)** under `Carts → Tools` (and CLI `embed-pso` / `extract-pso`).
- [ ] **Switch 2 Edition & Multi-Program selector:** Inspect a multi-program `.nx` cart for the **Switch 2 Edition** badge & program list, and test choosing a Program index in **Build**.
- [ ] **Android Carts tab:** Pick a Switch package / `.nx` file and test cart building on Android (note: `.nx` inspection and live build-progress polling are currently desktop/CLI only).

---

## Suite 3 — Beam Link Server: Serve `.nx` Carts to Mac / iPhone / iPad (P1 — Windows / Linux / Android)

- [ ] **Start server:** In Ray's **Server** tab (Windows/Linux) or **Carts** tab (Android), point the local Beam Link server at a folder containing `.nx` carts and start listening.
- [ ] **Connect from Apple Beam:** Connect from Mac **NX 18 Beam** or iOS **NX 18 Beam** over LAN, browse the served `.nx` catalog, and pull/import a cart cleanly.
- [ ] **Stop cleanly:** Stop the server and confirm the port is released with no hang or error.

---

## Suite 4 — Pair with Mac Beam & Beam Stream Gameplay (P0/P1 — All Platforms)

- [ ] **Pair with Mac Beam:** Pair Ray with a Mac running **NX 18 Beam** (using host IP/port/code) over LAN — and over Tailscale/cellular/WAN tunnel if available.
- [ ] **Game shelf & artwork:** Refresh the Mac library in Ray's **Stream** tab and confirm titles + cover artwork load promptly.
- [ ] **Start 1080p60 / 4K60 Beam Stream:** Launch a Mac game via Beam Stream and play for 5–10 minutes:
  - Test `Auto` (HW AV1 / 10-bit HEVC), `AV1`, `HEVC`, and `H.264` plus the **HDR10** toggle.
  - Check visual sharpness, jitter pacing, and live stats HUD (FPS, bitrate, decode ms).
- [ ] **Always-hidden HUD & Rust-GPU Post-FX:**
  - Verify the HUD stays hidden by default during gameplay, toggles on top-edge double-tap/double-click or controller shortcut (L3+R3 / Select+Start / `Esc`), and keeps **Stats** independent when toggled.
  - On Windows/Linux Desktop, test switching **Filter (Rust-GPU)** presets (**CRT Aperture**, **Vibrance**, **Deband**, **Cinema Warm**, **Off**) live during a stream with zero visual glitches or frame drops.
- [ ] **Audio:** Verify clean 48 kHz stereo audio (`AAudio` with `AudioTrack` fallback on Android; CoreAudio/CPAL on Desktop/Apple) with minimal crackle or drift, and test `muteMac` so the Mac stays quiet while streaming.
- [ ] **Stop cleanly (stress exit):** Exit and re-enter a stream 3+ times from Ray (and separately from Mac) and confirm both sides return cleanly with no crash or stuck session.
- [ ] **Beam GameShare guest join (P2–P4):** Enter a Mac Beam 6-char **Join Code** in **Join GameShare Party (P2–P4)**; verify the `P2`–`P4` HUD badge, independent controller input, per-player haptics, and clean slot release on exit.
- [ ] **One-tap Sanitized Discord Tester Report:** Click **Copy Discord Tester Report** in **Settings** and confirm paths, IPs, emails, and key strings are redacted.

---

## Suite 5 — Gamepad, Keyboard, Touch, Gyro & Haptics Input (P1)

- [ ] **Desktop gamepad (`gilrs`):** Test a physical controller (Xbox, DualSense, Pro Controller, etc.) during Beam Stream; verify sticks, D-pad, triggers, and physical Switch face-button layout.
- [ ] **Desktop keyboard & touch mode:** Toggle touch mode / keyboard controls and verify input reaches the game accurately.
- [ ] **Android & iOS touch controls:** Test on-screen controls during Beam Stream, including multi-touch and confirming touches do not leak through while the HUD is open.
- [ ] **Bluetooth controllers (Android / iOS / tvOS):** Pair a Switch Pro Controller and an Xbox or DualSense controller; verify Nintendo pads match printed labels while Xbox/DualSense map by physical Switch position.
- [ ] **Android gyro & haptics:** In a motion-enabled game, confirm accelerometer/gyro tilts register smoothly and in-game rumble triggers device vibration.

---

## Suite 6 — NX 18 Profile Sync & E2EE Friends / Chat (P1/P2)

- [ ] **Linked Mac Sync (`/api/v1/social/sync`):** With Ray paired to Mac **NX 18 Beam**, sync your profile and verify Ray pulls your Mac's display name, avatar, Friend Code, and Friends list (pull-only in this preview).
- [ ] **Standalone identity:** Reset to Standalone Identity on a second test device/profile and confirm a fresh Friend Code is generated.
- [ ] **Add friend & deep link:** Add a friend via Friend Code — and test opening an `nx18ray://` (iOS) or `nx18beam://friend?...` (Android) link into the **Friends** tab.
- [ ] **Presence & E2EE chat:** Confirm friend online/playing presence updates via Cloudflare Social Relay and send/receive encrypted chat messages between Ray ↔ Mac Beam or Ray ↔ iOS Beam.

---

## Suite 7 — iPhone & iPad (`iOS / iPadOS 18.0+`) Companion App (P0/P1)

- [ ] **Install & pair:** Sideload `NX18-Ray-X3.0-preview-iOS-unsigned.ipa`, confirm **NX18 Ray** branding/icon and that the `nx18ray://` URL scheme does not collide with `NX 18 Beam`.
- [ ] **Hardware decode & HDR10:** Stream from Mac Beam with `Auto` (HW AV1 on A17 Pro+/M3+ or HW 10-bit HEVC), check the top codec badge, toggle **HDR10**, and confirm smooth playback.
- [ ] **Clean audio & exit stability:** Confirm crisp stereo audio, no input leakage when HUD is open, and clean repeated stream exits back to the shelf with zero crash.

---

## Suite 8 — Apple TV (`tvOS 27.2+`) Wireless Living-Room Dock (P0/P1)

- [ ] **Install & pair:** Sideload `NX18-Ray-X3.0-preview-tvOS-unsigned.ipa`, confirm **NX18 Ray** branding/icon/Top Shelf, discover your Mac via `_nx18beam._tcp` (or manual IP/port/PIN), and load the paired Mac game shelf with artwork.
- [ ] **10-foot HDR10 / AV1 playback:** Launch a game at 1080p/4K 60 fps (`Auto` / `AV1` / `HEVC10` HDR10); verify zero focus-veil tint on game art, crisp picture, audio sync, and hidden-by-default overlay (FPS, RTT, Codec, Join Code).
- [ ] **Multi-controller `P1–P4` & GameShare:** Connect 2+ Bluetooth controllers directly to Apple TV and verify independent player inputs + rumble (and that one player's HUD combo never clears another player's buttons); test joining a Mac GameShare room with a 6-char Join Code.
- [ ] **Clean disconnect / stop:** Verify **Disconnect** leaves the Mac game running while **Stop Game on Mac** returns Mac Beam to idle.

---

## Copy-Paste Discord Test Report Template

```text
**NX18 Ray — System X3.0 Preview Test Report**
- **Build / Commit / Run ID:** (copy from START-HERE.md)
- **Platform / Hardware / OS:** e.g., Windows 11 x64 / Ubuntu 24.04 / Pixel 9 Pro / iPhone 16 Pro (iOS 18) / Apple TV 4K (tvOS 27.2)
- **Video Decoder:** OpenH264 / FFmpeg (AV1 / HEVC10 / H.264) / Android HW MediaCodec / Apple VideoToolbox (AV1 / HEVC10)
- **Paired Mac:** (e.g., M4 Max, macOS 27.3 — LAN or WAN/Cellular)
- **Suites Run:** e.g., S1, S2, S4, S5, S7, S8

**Results**
- Passed: ...
- Failed / Issues: ...
- Stream Quality / Latency / Audio Notes: ...

**Issue Details (if any)**
- Steps to reproduce:
  1. ...
  2. ...
- Expected vs. Actual: ...
- Notes: (NO keys, ROMs, .nx carts, or personal saves!)
```
