# NX18 Ray — System X3.0 Preview Testing Plan

Thank you for testing **NX18 Ray** (`x3-preview`) on **Windows (x64)**, **Linux (x64)**, and **Android (arm64-v8a)**. Pick the suites that match your hardware and share results in Discord using the template at the bottom.

---

## Priority Tiers

| Priority | Focus | Best Tester Setup |
|---|---|---|
| **P0** | Launch, checksums, codec probe, `.nx` Virtual Cart builder, Beam Stream playback | Any Windows / Linux PC or Android phone/tablet |
| **P1** | Beam Link Server → Mac/iOS, WAN/Cellular streaming, controllers/gyro/haptics, Mac profile sync | Ray + Mac **NX 18 Beam** (and/or iPhone/iPad) |
| **P2** | Standalone E2EE Friends, `nx18beam://friend` deep links, Batch & FAT32 Split/Join polish | Two testers or two devices |

---

## Suite 1 — Launch, Checksums & Hardware Codec Probe (P0)

- [ ] **Checksum check:** Verify downloaded file hash matches `SHA256SUMS.txt`.
- [ ] **Windows launch:** Double-clicking `NX18-Ray-X3.0-preview-Windows-x64.exe` opens the GUI cleanly with no stray console window; running with `--help` prints CLI commands cleanly.
- [ ] **Linux launch:** `./install-local.sh` installs `~/.local/bin/nx18-ray` and the `.desktop` entry; GUI opens cleanly on X11 and/or Wayland.
- [ ] **Android install & codec badge:** APK installs cleanly on Android 10+ (`arm64-v8a`), launches without crashing, and displays `HW: AV1`, `HW: HEVC`, or `HW: H264` in the top bar.
- [ ] **Desktop decoder fallback:**
  - Without `ffmpeg` on `PATH`: Settings reports FFmpeg unavailable and Beam Stream automatically negotiates H.264 via built-in Cisco OpenH264.
  - With `ffmpeg` on `PATH`: Settings detects FFmpeg and unlocks AV1 / HEVC 10-bit decoding.

---

## Suite 2 — Sealed `.nx` (`N18C`) Virtual Cart Builder, Batch & Tools (P0)

- [ ] **Scan & Build:** Point Ray at a legally owned game folder + your `prod.keys`, scan detected titles, and build a sealed `.nx` (`N18C`) Virtual Cart.
- [ ] **Inspect & Verify Integrity:** Open the built `.nx` cart in **Inspect** and run **Verify Integrity**; confirm `N18C` header, title metadata, and seal verification pass cleanly.
- [ ] **Enrich metadata/artwork:** Run **Enrich** on a cart and verify metadata/art updates cleanly without breaking the `N18C` seal.
- [ ] **Batch queue:** Queue 2+ titles in **Batch** and verify per-item progress updates and completion status.
- [ ] **FAT32 Split / Join:** Split a large `.nx` cart into 4 GiB parts and re-join it; verify integrity passes on the re-joined file.
- [ ] **Portable PSO Seed tools:** Test **Embed PSO Seed (.tsv)** and **Extract PSO Seed (.tsv)** under `Carts → Tools` (and CLI `embed-pso` / `extract-pso`).
- [ ] **Switch 2 Edition & Multi-Program selector:** Inspect a multi-program `.nx` cart for the **Switch 2 Edition** badge & program list, and test choosing a Program index in **Build**.
- [ ] **Android Carts tab:** Pick a Switch package / `.nx` file and test cart building on Android (note: `.nx` inspection and live build-progress polling are currently desktop/CLI only).

---

## Suite 3 — Beam Link Server: Serve `.nx` Carts to Mac / iPhone / iPad (P1)

- [ ] **Start server:** In Ray's **Server** tab (Windows/Linux) or **Carts** tab (Android), point the local Beam Link server at a folder containing `.nx` carts and start listening.
- [ ] **Connect from Apple Beam:** Connect from Mac **NX 18 Beam** or iOS **NX 18 Beam** over LAN, browse the served `.nx` catalog, and pull/import a cart cleanly.
- [ ] **Stop cleanly:** Stop the server and confirm the port is released with no hang or error.

---

## Suite 4 — Pair with Mac Beam & Beam Stream Gameplay (P0/P1)

- [ ] **Pair with Mac Beam:** Pair Ray with a Mac running **NX 18 Beam** (using host IP/port/code) over LAN — and over Tailscale/cellular/WAN tunnel if available.
- [ ] **Game shelf & artwork:** Refresh the Mac library in Ray's **Stream** tab and confirm titles + cover artwork load promptly.
- [ ] **Start 1080p60 Beam Stream:** Launch a Mac game via Beam Stream and play for 5–10 minutes:
  - Test `auto` (AV1 when available), `hevc10`/`hevc`, and `h264`.
  - Check visual sharpness, frame pacing, and live stats HUD (FPS, bitrate, decode ms).
- [ ] **Audio:** Verify clean 48 kHz stereo audio (Opus/PCM cushion) with minimal crackle or drift, and test `muteMac` so the Mac stays quiet while streaming.
- [ ] **Stop cleanly:** Exit the stream from Ray (and separately from Mac) and confirm both sides return to an idle state with no stuck session.
- [ ] **Beam GameShare guest join (P2–P4):** Enter a Mac Beam 6-char **Join Code** in **Join GameShare Party (P2–P4)** on desktop and/or Android; verify the `P2`–`P4` HUD badge, independent controller input, per-player haptics, and clean slot release on exit.
- [ ] **One-tap Sanitized Discord Tester Report:** Click **Copy Discord Tester Report** in **Settings** and confirm paths, IPs, emails, and key strings are redacted.

---

## Suite 5 — Gamepad, Keyboard, Touch, Gyro & Haptics Input (P1)

- [ ] **Desktop gamepad (`gilrs`):** Test a physical controller (Xbox, DualSense, Pro Controller, etc.) during Beam Stream; verify sticks, D-pad, triggers, and face buttons.
- [ ] **Desktop keyboard & touch mode:** Toggle touch mode / keyboard controls and verify input reaches the game accurately.
- [ ] **Android touch controls:** Test the on-screen virtual D-pad and action buttons during Beam Stream, including multi-touch (on-screen analog stick overlay is planned).
- [ ] **Android Bluetooth controller:** Pair a Bluetooth controller to Android and verify analog sticks + buttons work in-stream.
- [ ] **Android gyro & haptics:** In a motion-enabled game, confirm accelerometer/gyro tilts register smoothly and in-game rumble triggers device vibration.

---

## Suite 6 — NX 18 Profile Sync & E2EE Friends / Chat (P1/P2)

- [ ] **Linked Mac Sync (`/api/v1/social/sync`):** With Ray paired to Mac **NX 18 Beam**, sync your profile and verify Ray pulls your Mac's display name, avatar, Friend Code, and Friends list (pull-only in this preview; pushing profile edits back to Mac is planned).
- [ ] **Standalone identity:** Reset to Standalone Identity on a second test device/profile and confirm a fresh Friend Code is generated.
- [ ] **Add friend & deep link:** Add a friend via Friend Code — and on Android test opening an `nx18beam://friend?...` link directly into the **Friends** tab.
- [ ] **Presence & E2EE chat:** Confirm friend online/playing presence updates via Cloudflare Social Relay and send/receive encrypted chat messages between Ray ↔ Mac Beam or Ray ↔ iOS Beam.

---

## Copy-Paste Discord Test Report Template

```text
**NX18 Ray — System X3.0 Preview Test Report**
- **Build / Commit / Run ID:** (copy from START-HERE.md)
- **Platform / Hardware / OS:** e.g., Windows 11 x64 (RTX 4070) / Ubuntu 24.04 Wayland / Pixel 9 Pro (Android 16)
- **Video Decoder:** OpenH264 / FFmpeg (AV1 / HEVC10 / H.264) / Android HW MediaCodec
- **Paired Mac:** (e.g., M4 Max, macOS 27.3 — LAN or WAN/Cellular)
- **Suites Run:** e.g., S1, S2, S4, S5, S6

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
