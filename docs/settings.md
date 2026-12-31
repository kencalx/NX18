# Settings

System X3.0 unifies settings across **Mac Beam**, **iOS/iPadOS Beam**, the **Gate**, and the **in-game menu**.

## Unified X3 Beam Settings

Both Mac and iOS Beam organize app settings into 4 core searchable categories (plus 2 Mac-only categories):

| Category | What lives here |
| --- | --- |
| **Player** | Profile name & avatar, Discord import, **Mii Studio & 3D Assets**, Appearance (Light/Dark/System), iCloud **NX 18 folder**, iOS Keychain Vault (`.p12`, `.mobileprovision`, `prod.keys`), TV mode, Widgets & Shortcuts |
| **Multiplayer & LAN** | **Beam Sync** toggle + **Test Connection**, Beam Link pairing (QR / Wi-Fi / Tailscale), Local Wireless / AWDL / ZeroTier modes, Friends & Transports (CloudKit / P2P / Relay) |
| **Storage & Amiibo** | Visual storage breakdown, cache cleanup, per-game offload, and the **Amiibo NFC Shelf** |
| **Stats & Diagnostics** | Playtime & library statistics, network/LAN/bridge latency diagnostics, engine/core versions, crash notices, and **Help & Manual** |
| **Games & Controls** *(Mac)* | Global controller defaults, Touch Layout defaults, build folder & cache location, mod sources, and SteamGridDB art key |
| **iOS & Signing** *(Mac)* | Xcode Team / `.p12` certificates, device list, **Install / Update Beam for iOS**, **Export Beam for iOS IPA…**, and **Renew All** |

---

## Tested defaults

Every game ships with **Battery Saver**, **Balanced**, and **Quality** presets tuned from real device tests. **Balanced** is the default. Changing any setting flips the game to **Custom**.

## Greyed-out settings

A row is dimmed when an `env.txt` override controls it, when the game doesn't support it, or when another active option overrides it (for example, **Match screen** disables MetalFX scaling on taller displays, or **Battery Saver** pauses Frame Generation).

## Game

### Frame rate
Target cap (`30`, `40`, `60`, or unlocked/120 fps on supported Mac/ProMotion displays). **Dynamic Fit** steps cleanly to 40 or 30 fps when a scene cannot sustain 60.

### High frame rate and Ultrawide
Turns switchable frame-rate (`60FPS`) and Ultrawide (`21.9`) mods on or off without rebuilding ([Mods and patches](playing.md#mods-and-patches)).

### Dynamic resolution
Lets supported games lower internal resolution during heavy scenes to maintain frame rate.

### Render scale
Scales internal rendering resolution (`0.5×`–`2.0×`) where supported.

### Console mode
- **Handheld:** lighter GPU load and lower resolution (default for Switch 2 games on iPhone/iPad).
- **Docked:** full Switch TV resolution (default for Switch 1 games and Mac; forced while connected to a TV).

### Upscaling
Choose between **Off**, **MetalFX Spatial**, **MetalFX Temporal**, or **Bowser Neural Super-Resolution (ANE)** on supported chips.

### Sharpening
AMD FidelityFX **RCAS** sharpening strength (`0`–`100%`) applied in `present.metal`.

### Anti-aliasing
Intel **CMAA2** edge smoothing (`cmaa2.metal`) for crisp geometry without heavy blur.

### Visual filter
Optional **ReShade FX** post-processing filter (`DM_POST_FX`: **CRT Scanlines**, **Vibrance**, **Deband**, or **Cinema Warm**) compiled offline to Metal 4 (`postfx.metal`) and applied before touch controls. Power users can also compile custom `.fx` shaders with `dm/gfx/tools/reshade_fx.py` and load them via `DM_POST_FX_LIB`.

### Game's upscaler
Controls whether the game's own internal upscaler runs or yields to NX 18's MetalFX pass.

### Frame generation
Doubles **30 fps** Switch 2 gameplay to **60 pictures per second** via MetalFX frame interpolation. Shows live status (*On*, *Waiting*, *Paused: phone is warm*) and pauses automatically in Low Power Mode, Battery Saver, or thermal throttling.

### HDR & Display P3
Enables **Auto-HDR** (`DM_AUTO_HDR=1` curve or `DM_AUTO_HDR=2` neural) and wide-gamut **Display P3** (`BGR10A2Unorm`) output on EDR-capable displays.

### Spatial Audio
Enables head-tracked / virtualized Spatial Audio (`DM_SPATIAL_AUDIO`) for supported games and headphones.

### Game language
Selects any language bundled with the game without rebuilding.

### Picture
**Fit** (letterboxed, full frame), **Fill** (cropped to edge), or **Stretch** (fills display).

### Picture shape
**Match screen** adjusts supported games' camera aspect ratio to fill wider or taller screens cleanly.

### Vitals
Top overlay showing **Off (0)**, **Standard (1)**, or **Detailed (2)**: live FPS, CPU/GPU power, thermal state, battery, and clock.

## Controls

### Use for all my games
Copies your current controller and motion settings as the default for every game (per-game choices still win).

### Button layout
**Switch** (positional: right = A, bottom = B) or **As printed** (matches Xbox/PlayStation labels).

### Swap sticks
Swaps left and right analog sticks.

### Invert camera
Inverts right-stick X/Y camera axes.

### Stick dead zone
Filters stick drift (`0%`–`30%`).

### Motion controls
Enables or disables gyro input from controllers or the iPhone's internal sensor.

### Motion sensitivity
Adjusts gyro aiming/tilt gain.

### Touch control size
**Large**, **Medium**, or **Small** on-screen controls.

### Touch control opacity
**Faint**, **Light**, **Normal**, or **Strong**.

### Touch feedback
Toggles haptic clicks on virtual buttons (independent of **Game rumble**).

### Edit layout
Interactive touch layout editor: drag, resize/pinch, hide, **Undo**, **Reset**, and **Add button** for up to 8 **Hold / Toggle / Turbo** combo buttons. Stored separately for **2D / 3D / Tap** and for **iPhone vs. iPad**, synced via the iCloud **NX 18 folder**.

### Game rumble
Master switch for in-game vibration.

### Rumble strength
Scales haptic intensity.

### Rumble cutoff
Mutes tiny background rumble impulses to save battery.

### Press a button to join
Assigns player numbers in the order controllers press a button (`DM_PAD_PRESS_TO_JOIN=1`).

### Switch 2 controllers
Enables direct Bluetooth LE support for **Joy-Con 2** and **Pro Controller 2** ([Mac](playing.md#switch-2-controllers-mac) · [iPhone/iPad](playing.md#switch-2-controllers-iphone-and-ipad)).

## Troubleshooting

### Frame buffering
Double vs. triple buffering trade-off between input latency and pacing smoothness.

### How pipelines are built
Selects between offline pipeline archive (`pso/*.mtl4a`), hybrid, and on-device `MTL4Compiler` builds.

### Pipeline prebuild
Precompiles known pipelines before play behind **Preparing shaders**.

### Encode thread
Runs Metal command encoding on its own dedicated thread overlapping submission.

### Hold frames when late
Controls `DM_PRESENT_REPEAT` / `DM_NVN_LINK_NOWAIT` behavior when a frame misses its display-link deadline.

### Low Power Mode at 30 fps
Caps games to a steady 30 fps when iOS/macOS Low Power Mode is active.

### Performance HUD
Toggles Apple's built-in Metal Performance HUD (FPS, GPU time, memory).

### Reset all settings
Clears all per-game overrides back to **Balanced**.

## Presets, the guide and a controller

Full controller navigation works across the Gate: D-pad moves, **A** selects, **B** goes back, **+** starts, **Y** opens the Guide/Manual.

### The NX 18 card and Appearance
Tap the **NX 18** mark for your Profile, **Mii Studio…**, **NX 18 folder**, **Appearance** (Dark / Light / System), **This game's saves**, **This game's captures**, and the **NX 18 Manual**.

### Adjust art
Frames key art for iPhone, iPad, and Mac Gate proportions (synced via `artFocus`).

### The welcome
One-time setup introducing the Profile, NX 18 folder, and optional daily update checks.

### About this game
Shows title ID, version, build ID, license acknowledgements, and bundled documents.

### The first-start note
Brief reminder on first launch covering Increased Memory Limit, controls, and shader warm-up.

### Skip this screen next time
Starts the game directly without showing the Gate (hold **Y** or use the Home Screen shortcut to return).

### Home screen shortcuts
Touch and hold a game or **NX 18 Beam** on iOS for quick shortcuts (**Game**, **Launcher**, **Guide** — plus **last 3 played games** and **Friends** on Beam).

## The Mac settings window

Standalone Mac builds display the same Gate settings panel in a macOS window; Beam opens it directly from the game page or Beam Home (**Y**).

### Display mode
Windowed, borderless, or fullscreen (with display refresh matching).

### Cloud saves folder
Shows whether the game uses the shared **NX 18 folder**, its own cloud folder, or local storage.

## Cloud saves

Connect the same **NX 18 folder** in iCloud Drive across Mac, iPhone, and iPad to sync saves automatically. If both sides change offline, **Play** asks which save to keep and backs up the other.

## In-game menu

Tap the top-center eight-ray button (or press **Home** / hold **− + +**) to open the live overlay while the game keeps running: presets, live visual toggles, **Controls**, **Cheats**, **Amiibo**, **Manual & documents**, **Friends & Invite**, **30s Replay Clip**, **Take Screenshot**, **Start Recording**, and **Share log**.

### In-game menu on the Mac
Press **Home**, **Escape**, or **`⌘,`** (`Game Menu…`). Adds **Show log**, **Exit and return to Beam**, and **Quit**.

## TV

Connect HDMI or start AirPlay Screen Mirroring for 16:9 Docked output at up to 1080p while controls stay on your phone/iPad ([On a TV](playing.md#on-a-tv)).

## Settings in a file

Override any setting with `KEY=VALUE` lines in `Documents/env.txt` (iOS) or `~/Library/Application Support/nxnative/<title ID>/env.txt` (Mac). Common keys:

| Key | Effect |
| --- | --- |
| `DM_OPMODE=0` / `1` | Handheld (`0`) or Docked (`1`) |
| `DM_FPS_TARGET=30` / `40` / `60` | Frame rate target |
| `DM_SHOW_FPS=0` / `1` / `2` | Vitals level |
| `DM_AUTO_HDR=0` / `1` / `2` | Auto-HDR off / curve / neural |
| `DM_POST_FX=off` / `crt` / `vibrance` / `deband` / `cinema` / `custom` | ReShade FX visual filter preset |
| `DM_POST_FX_LIB=<path>` | Precompiled custom `.fx` `.metallib` (`fs_postfx_custom`) |
| `DM_CAPTURE_FORMAT=heic` / `png` | Screenshot format |
| `DM_MII_DB=<path>` | Shared `"NXM1"` `charinfo.db` path |
| `DM_MII_MODEL_DIR=<dir>` | Validated `0100000000000802` 3D MiiModel folder |
| `DM_STREAM_HEADLESS=1` | Headless Beam Stream session on Mac |
| `DM_CHEATS=` | Disable all cheats |
| `DM_LAUNCHER=0` | Skip the Gate at launch |

Full registry: [`docs/env_switches.tsv`](env_switches.tsv).

### Switch 2 mode (experimental)
Switches titles that bundle both Switch 1 and Switch 2 Editions inside one container into their Switch 2 mode when supported by the game profile.
