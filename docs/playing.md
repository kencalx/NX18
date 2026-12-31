# Playing

New to NX 18? Start with [Getting started](getting-started.md) or the 22-page [NX 18 Manual (PDF)](manual/NX18-Manual.pdf).

- **The Gate:** every game opens with its art, presets (**Battery Saver**, **Balanced**, **Quality**, **Custom**), **Play**, **Manual**, and **Invite**. Choices are remembered automatically.
- **Saves & logs:** on iOS/iPadOS, inside the app's Files folder (`save/`, `log.txt`, `log.prev.txt`); on Mac, `~/Library/Logs/nxnative/<title ID>.log`. Use **in-game menu › Share log** or `python3 scripts/bug_report.py <title ID>` when reporting issues.
- **Closed in busy scenes on iOS?** Verify **Increased Memory Limit** ([README](../README.md#increased-memory-limit)).

## Touch controls

Tap the eight-ray cyan/coral menu button at the top center (double-tap off the controls to reveal it; or press **Home**, or hold **−** + **+** for half a second). Switch between **2D**, **3D**, and **Tap** (all touches to the game in handheld mode). In 3D, swipe the right third of the screen for the camera. Connecting a physical controller hides touch controls except the menu button.

Adjust **Touch control size**, **Touch control opacity**, and **Touch feedback** in **Controls** or the in-game menu.

### Your own touch layout

Tap **Edit layout** under **Touch controls** (Gate or in-game menu) to drag, pinch/resize, hide, **Undo**, or **Reset** controls. Tap **Add button** to create combo buttons (**Hold**, **Toggle**, or **Turbo** at Slow/Normal/Fast, up to 8). **2D**, **3D**, and **Tap** each keep their own layout, separated for iPhone and iPad, and synced via the iCloud **NX 18 folder**.

In portrait (iPad, iPhone Duo inner screen) or half-folded Duo, the picture sits above the controls.

## Controllers

Face buttons default to **Switch** position (right = A, bottom = B); switch to **As printed** for Xbox-style labels. Use **Controls** for **Swap sticks**, **Invert camera**, **Stick dead zone**, **Motion controls**, **Motion sensitivity**, and **Use for all my games**.

### Remapping buttons

Use the system's per-app controller remapping:
- **iPhone & iPad:** Settings › General › Game Controller › select controller › **Add App** for the game.
- **Mac:** System Settings › Game Controllers.

Menus keep raw button positions so a remap never locks you out.

## On a TV

Connect a TV or monitor by cable or AirPlay Screen Mirroring. The Gate draws in **16:9** on the TV while the phone keeps touch controls. Launching a game switches it to **Docked** (up to 1080p) on the TV; disconnecting returns it to the device.

### Best big screen setup

<img src="images/nx18/tv-setup-best.svg" alt="Best big screen setup: iPhone or iPad on a clip-on cooler connected via USB-C to a powered HDMI dock with wired controller." width="100%">

1. USB-C from iPhone/iPad to a powered **Thunderbolt or USB-C dock** (`IN` port).
2. HDMI from dock to TV (16:9 Docked up to 1080p).
3. Clip-on cooler powered from a dock USB port to hold sustained clocks.
4. Wired controller (lowest latency) or Bluetooth controller.
5. Dock's own power adapter keeping the device charged.

### AirPlay setup

<img src="images/nx18/airplay-setup.svg" alt="AirPlay setup: wireless Screen Mirroring to Apple TV or AirPlay TV with a Bluetooth controller." width="100%">

1. Pair your controller over Bluetooth.
2. Start **Screen Mirroring** from Control Center to Apple TV / AirPlay TV.
3. Keep the device plugged in. Note that AirPlay adds wireless latency; HDMI is best for fast action games.

## Cheats

Place Atmosphère cheat files (`<16-hex build ID>.txt`) in the app's `cheats/` folder (or via Mac Beam's **Cheats** panel), then open **in-game menu › Cheats › Reload cheats**. Code-cave or executable-patching cheats cannot run inside signed iOS code and are greyed out with the reason. Set `DM_CHEATS=` in `env.txt` to disable all cheats.

## Manual & documents

Open **in-game menu › Manual & documents** while playing to read the game's manual, built-in guide, and your own PDFs/images/Markdown/HTML guides synced from **My files** in the iCloud **NX 18 folder**. The game continues running behind the viewer.

- **Controller:** D-pad/stick scrolls, **L/R** turns PDF pages, **X/Y** zooms, **A** fits, **ZL/ZR** switches documents, **B** goes back, **+/Home** closes.
- **Mac keyboard:** **Escape** back, **- / U** zoom, **[ / ]** previous/next document.

## Mods and patches

Place switchable **frame-rate** (`60FPS`) and **Ultrawide** (`Ultrawide`, `21.9`) code patches (`.ips`, `.ips32`, `.pchtxt`) in a `mods/` folder beside the game or add them via Mac Beam ([Mod sources](beam-sources.md)). Patches toggle cleanly via the Gate's **High frame rate** and **Ultrawide** switches. Code caves and arbitrary jumps unsupported by signed iOS binaries are skipped with a `[RED]` build log line.

## Screenshots

Press a controller's **Capture** button (or **in-game menu › More › Take Screenshot**, or **⌘⇧S** on Mac) to save clean **HEIC** pictures without overlays or touch controls (`DM_CAPTURE_FORMAT=png` for PNG).

- **iPhone / iPad:** `Captures/` in the app's Files folder, or `<NX 18 folder>/<title ID>/Captures/` when cloud captures are enabled.
- **Mac:** `~/Library/Application Support/nxnative/<title ID>/Captures/`.

### Recordings & 30-second Replay Clips
- **Full Recording (iOS/iPadOS):** hold **Capture** for half a second (or **More › Start Recording**) to record HEVC `.mov` video + game audio (~75 MB/min).
- **Instant Replay Clips (X3.0):** save the last **30 seconds** of gameplay from the in-game menu (`replay_clip.m`) straight to your Album.

## Frame generation

Switch 2 titles can double 30 fps to **60 pictures per second** via MetalFX frame interpolation (**Customize › Frame generation**). Pauses automatically when warm, in Low Power Mode, or in **Battery Saver**. Fast camera turns may show slight ghosting on games without native motion vectors — toggle it off instantly in the in-game menu.

## Rumble

Uses the iPhone haptic engine or connected controller haptics (with separate left/right channels when supported). Tuned via **Game rumble**, **Rumble strength**, and **Rumble cutoff**.

## Motion (gyro)

Supports DualSense, DualShock 4, Switch 2 Bluetooth LE pads, and the iPhone's own gyro when mounted in handheld controllers (Backbone One, Razer Kishi). Shake the phone for shake-based moves (e.g. Odyssey's cap throw). On Mac without a gyro controller, toggle **Controls › Right Stick Motion** (`⌘⇧G`).

## Game language

Pick a supported game language in the Gate (or via `--language` / `-l` when building).

## Settings in a file

Lines in `Documents/env.txt` (iOS) or `~/Library/Application Support/nxnative/<title ID>/env.txt` (Mac) override the UI and grey out matching rows. See [Settings in a file](settings.md#settings-in-a-file).

## On the Mac

- Raw HID gamepads (e.g., 8BitDo Ultimate 2C Wireless) are supported with analog sticks (`DM_HID_MAP`, `DM_HID_LOG`, `DM_HID_PADS=0`).
- Identical USB controllers (e.g., two Switch Pro Controllers) register as separate players automatically (`DM_PAD_IDENTICAL=0` disables).
- **Press a button to join** (`DM_PAD_PRESS_TO_JOIN=1`) lets players pick slots in order.
- Hold **Home** for 2 seconds to quit with confirmation (`DM_HOME_QUIT=0` disables).

### Switch 2 controllers (Mac)

Enable **Switch 2 controllers** in Settings to connect **Joy-Con 2** and **Pro Controller 2** directly over Nintendo's Bluetooth LE protocol:
1. While a game runs, hold the controller's **Sync** button until player lights sweep. It pairs once (forgetting the console until re-paired there).
2. Thereafter, press any button while a game is running to wake and connect.
3. Hold **SL + SR** for 3 s to split a Joy-Con 2 pair into sideways singles; hold **L + R** for 3 s to re-pair them. Third-party pads (e.g. NYXI Hyperion 3) switch to the console command channel automatically.

### Switch 2 controllers (iPhone and iPad)

Enable **Switch 2 controllers** in Settings. Because iOS hides the device Bluetooth address, controllers connect without pairing: **hold Sync after each game launch** until the lights sweep.

## Shaders on first sight

Brief hitches the first time a new scene renders are normal — pipelines are compiled once and cached for subsequent launches behind **Preparing shaders**.
