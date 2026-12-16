# Settings

The screen before the game starts shows the settings the game supports. A setting that only matters while another is on appears under it and disappears when that one is turned off. Tap **Play** to start; the app remembers your choices for the next start. All settings are on one scrollable screen, under **Game**, **Controls** and **Performance**. Tap a menu or move a slider there; no settings page needs opening. **Upscaling**, **Sharpening** and **Anti-aliasing** are in **Game**, beside **Console mode**. A Mac app shows the same settings in a [window of its own](#the-mac-settings-window).

- [Tested defaults](#tested-defaults)
- [Greyed-out settings](#greyed-out-settings)
- [Game](#game): [Frame rate](#frame-rate), [High frame rate and Ultrawide](#high-frame-rate-and-ultrawide), [Render scale](#render-scale), [Console mode](#console-mode), [Upscaling](#upscaling), [Sharpening](#sharpening), [Anti-aliasing](#anti-aliasing), [Game's upscaler](#games-upscaler), [Frame generation](#frame-generation), [HDR & Display P3](#hdr--display-p3), [Game language](#game-language), [Picture](#picture), [Vitals](#vitals)
- [Controls](#controls): [Use for all my games](#use-for-all-my-games), [Button layout](#button-layout), [Swap sticks](#swap-sticks), [Invert camera](#invert-camera), [Stick dead zone](#stick-dead-zone), [Motion controls](#motion-controls), [Motion sensitivity](#motion-sensitivity), [Touch control size](#touch-control-size), [Touch control opacity](#touch-control-opacity), [Touch feedback](#touch-feedback), [Game rumble](#game-rumble), [Rumble strength](#rumble-strength), [Rumble cutoff](#rumble-cutoff), [Press a button to join](#press-a-button-to-join)
- [Troubleshooting](#troubleshooting): [Frame buffering](#frame-buffering), [How pipelines are built](#how-pipelines-are-built), [Pipeline prebuild](#pipeline-prebuild), [Encode thread](#encode-thread), [Hold frames when late](#hold-frames-when-late), [Low Power Mode at 30 fps](#low-power-mode-at-30-fps), [Performance HUD](#performance-hud), [Reset all settings](#reset-all-settings)
- [Presets, the guide and a controller](#presets-the-guide-and-a-controller): [Skip this screen next time](#skip-this-screen-next-time)
- [The Mac settings window](#the-mac-settings-window): [Display mode](#display-mode)
- [In-game menu](#in-game-menu)
- [TV](#tv)
- [Settings in a file](#settings-in-a-file)

## Tested defaults

Each game comes with the settings it was tested with: its profile in this repository says, for example, that Breath of the Wild runs with Frame buffering on, because that held a steady 60 fps on an iPhone 17 Pro Max. Those are the defaults the settings screen shows the first time.

When you change a setting and tap **Play**, the app keeps your choice, also when a later build of the app ships other defaults. A setting you leave at its default is not stored: it follows the defaults of the build you have, so a newer build's tested settings reach you without doing anything. **Reset all settings** at the bottom (**Reset to tested defaults** on the Mac) sets every setting back to its default, and **Play** then forgets your choices, so the game's defaults apply again. For testing, a line in `Documents/env.txt` overrides any setting ([Settings in a file](#settings-in-a-file)).

A Mac app carries the same list (`Contents/Resources/dm/launcher.json`), without the iPhone's own Vitals, Touch control size and opacity and Touch feedback, for a front end that starts the app with the chosen values ([Front ends](frontends.md)).

## Greyed-out settings

A setting that another setting or the device makes do nothing is shown greyed, with the reason under its name, and comes back as soon as the reason goes. A single choice in a menu can be greyed the same way, with its reason beside it; the others stay selectable. A setting that can never do anything on the device is not shown at all: **Ultrawide** on an iPad, and **Touch feedback** on a device without a vibration motor (an iPad). Greying and hiding never change your choice: it is kept, used again when the reason goes, and **Reset all settings** resets it as any other. A greyed setting that the game is held at another value shows that value while it is greyed (Picture shows Stretch under Ultrawide), and your own choice again when the reason goes.

| Setting | Greyed while | Reason shown |
|---|---|---|
| Upscaling: MetalFX | the device has no MetalFX scaler | This device has no MetalFX scaler |
| Upscaling: MetalFX | [Picture](#picture) is Stretch where it changes the picture's shape: no TV connected, and the app's window not within 1 % of the picture's shape (16:9; with [Picture shape](#picture-shape), the shape chosen, where Match screen is the window's own on a screen taller than 16:9). Fit or Fill brings MetalFX back | Not with Stretch: pick Fit or Fill |
| Picture | Ultrawide is on, on a screen wider than 16:9; it shows Stretch, the picture the game has then | Ultrawide always stretches the picture |
| Picture shape | Ultrawide is on, on a screen wider than 16:9; it shows 16:9 (Switch), the shape the game has then | Ultrawide keeps the 16:9 picture |
| Ultrawide | the iPhone's screen is not wider than 16:9 | This screen isn't wider than 16:9 |
| Frame rate: 120 fps (Mac) | no connected screen shows 120 Hz | This display can't show 120 Hz |
| Hold frames when late | Frame rate is 30 fps | Only matters at 60 fps |
| Low Power Mode at 30 fps | Frame rate is 30 fps, as in Battery Saver; it shows On | Automatic: the game already runs at 30 fps |
| Rumble cutoff | Rumble strength is 0 % | Rumble strength is 0 % |
| Press a button to join | `DM_PAD_MERGE=1` in `env.txt` | All controllers are player 1 (env.txt) |
| Button layout | every controller connected is a Nintendo one (a Pro Controller, Joy-Con), whose buttons already match | Nintendo controller: buttons match |
| Pipeline prebuild | `DM_GPU_CAPTURE` is set, Metal's capture layer is loaded (`MTL_CAPTURE_ENABLED=1` on the Mac), or the app was built for capture | Off while GPU capture is on |

Some settings work only in some situations. They stay selectable, and the reason is added under the name:

| Setting | When | Reason shown |
|---|---|---|
| Upscaling: MetalFX | Ultrawide is on, on a screen wider than 16:9 (no TV connected). MetalFX then runs only while the game shows a picture smaller than its frame, such as Breath of the Wild's handheld 1280x720; the [in-game menu](#in-game-menu) says whether it does | With Ultrawide, only when the game draws a smaller picture |
| Sharpening | Game's upscaler is MetalFX | Off while MetalFX runs the game's upscaler |
| Picture shape: Match screen | the window is 16:9 or wider (an iPhone in landscape) | 16:9 on this screen |
| Vitals | Performance HUD is on | The Performance HUD shows the frame rate too |
| Ultrawide | on an iPhone, for a game measured to drop below 60 fps with its Ultrawide mod (Luigi's Mansion 3) | Can drop below 60 fps in busy scenes on iPhone |
| Game rumble, Rumble strength | no controller is connected to a device without a vibration motor (an iPad, a Mac) | Rumble needs a controller on this device |
| Button layout, Swap sticks, Invert camera, Stick dead zone | no controller is connected; you can set them up before it is | Connect a controller to use these |
| Motion controls, Motion sensitivity | no controller is connected to a Mac (on iPhone and iPad the device's own motion plays without one) | Connect a controller to use these |

While the game runs, the [in-game menu](#in-game-menu) adds what only the running game knows: *Not upscaling: picture is stretched*, *Not upscaling: picture isn't shown larger* or *Not upscaling: MetalFX can't take this size* under **Upscaling**; *Off while MetalFX upscales* under **Sharpening**; *Not supported for this game's picture* under **Sharpening** or **Anti-aliasing**, and *Couldn't start: see Share log* when one failed to start; *Applies in landscape only* or *The TV shows the whole picture* under **Picture**; *Held at Docked while a TV is connected* under **Console mode**; *Touch controls are hidden* under the touch control rows, and *Only sizes the menu button now* under **Touch control size**, while a controller or the Tap layout hides the controls; *Turns on at the next start* under **Motion controls** turned on in a game that started with motion off.

## Game

### Frame rate

Games whose speed the app controls (Breath of the Wild, Tears of the Kingdom and a few others) offer **30 fps** or **60 fps**. 60 is smoother; 30 is what the Switch ran and uses less power, so the phone stays cooler and the battery lasts longer. The game runs at real speed either way. On an iPhone or iPad, a game at 60 fps holds 30 fps while the device is hot (iOS's thermal state serious or critical), and goes back to your choice after 30 s cool: the games whose frame rate the app steps (Breath of the Wild, Tears of the Kingdom, Age of Calamity, Paper Mario: The Thousand-Year Door, Astral Chain) and, since X2.0, the games whose own frame limiter the app sets (Luigi's Mansion 3, NieR:Automata, Fire Emblem Fortune's Weave and the others with this row: their Unity, Unreal and Frostbite engines, and the builds the app knows the limiter of). The game runs at real speed at 30 there too, as when you pick 30. In iOS Low Power Mode the same games do the same only when [Low Power Mode at 30 fps](#low-power-mode-at-30-fps) is on. Games that pace themselves (Persona 5 Royal) keep the rate you chose.

Some games choose their own frame rate and time their gameplay by the clock (Persona 5 Royal). Their **Frame rate** offers **30 fps**, the game's own pace, or **60 fps**, where a new frame is shown on every refresh whatever the game asks for. The game runs at the same speed either way; 60 uses more power and heat.

On a Mac, a game checked at that speed (Fire Emblem Fortune's Weave, Mario & Luigi: Brothership) also offers **120 fps**. It needs a screen that shows 120 Hz, and uses more GPU and power. When frames do not fit, during movies, or on a slower screen, the game drops to 60 for a while, so it keeps its real speed. If you see the frame rate move between 60 and 120 and would rather it stayed still, choose 60.

### High frame rate and Ultrawide

Shown only for a game packed with such a mod in its [mods folder](playing.md#mods-and-patches), and **Ultrawide** also for a game whose own camera can widen (below). A mod whose folder name says it changes the frame rate (`60FPS`, `60 fps`, `Frame rate`) or the picture's shape (`Ultrawide`, `21.9`, `21:9`) is packed so you can turn it on and off here, without repacking: **High frame rate** and **Ultrawide**. Both are off by default, and a change applies at the next start. Of several mods of one kind in the folder, the packing script takes one: 60 fps, and the ultrawide shape nearest the iPhone's screen; its report names the others it left out. A game with its own **Frame rate** setting takes no frame-rate mod.

**Ultrawide** is for the iPhone, whose screen is wider than 16:9. It renders a wider view, sets the mod's shape to the iPhone's screen where the build finds it in the mod (a ratio such as 2.33, a scale of the 16:9 view such as 0.744, or a width and height in pixels such as 3440×1440; the build's console says which it set, or that it found none and the picture keeps the mod's shape, slightly squeezed), and shows the picture as [Stretch](#picture) does, filling the screen. While it does, the settings screen and the [in-game menu](#in-game-menu) show **Picture** greyed at Stretch, with the reason: the picture stays at Stretch until Ultrawide is turned off at the next start, and your Picture choice (Fit or Fill) is kept for then, shown again once Ultrawide is off. It also keeps the game's 16:9 picture: a taller **Picture shape** (such as the iPhone Duo one) is set back to 16:9 for that start. On an iPad, whose screen is taller than 16:9, it stays off. A wider view draws more of the world, so it can run slower and warmer: where a game was measured to drop below 60 fps with it (Luigi's Mansion 3, in busy rooms, even on an iPhone 18 Pro Max), the row says so; a frame-rate mod doubles the work per second, so it uses more power and heat.

**Ultrawide without a mod**: Breath of the Wild 1.9.0 and Tears of the Kingdom 1.4.3 offer **Ultrawide** with no mod packed. Their own camera then draws the screen's ratio, and the picture is stretched as above; the HUD and menus are drawn narrower to match, so they keep their shape in the middle of the screen. The game still renders the same 16:9 picture, so the wider view is a little less sharp across and can cost some frame rate (not measured yet on the iPhone). [Breath of the Wild](../dm/games/01007EF00011E000/README.md#ultrawides-camera-dm_mod_ultrawide-current), [Tears of the Kingdom](../dm/games/0100F2C0115B6000/README.md#ultrawides-camera-dm_mod_ultrawide-current).

A mod that changes code the app's own fixes for the game also change can't be switched. The packing script then leaves it out and says why. A mod with a patch only an emulator runs ([Mods and patches](playing.md#mods-and-patches)) is offered without that patch, with a red line in the report; with nothing else left to write, it is not offered.

### Dynamic resolution

On, the default in Balanced and Battery Saver, lets the game lower its resolution when frames run heavy and raise it again when they fit, as on the Switch: steadier frame rate, at times a softer picture. Off, the default in Quality, keeps the 3D picture at full size. Only games whose resolution control the app can hold offer it (NieR:Automata, Ocarina of Time).

### Render scale

The size of the 3D picture, from 50 to 100 %. Below 100 % the size is fixed there and the game's own dynamic resolution is off; 100 % keeps the game's own. Lower can be lighter on the GPU but is blurrier; the HUD and text keep their sharpness. Only games the app can scale offer it. A value an env file or the launch sets outside the game's range (or one that is not a number) is shown as it is written, with no pips beside it.

Hades II goes up to 300 %: it renders its whole picture, the HUD and text included, at 1280x720 docked and handheld, and above 100 % it renders larger instead of being scaled up: 150 % is 1920x1080, 200 % 2560x1440, 300 % 3840x2160. Sharper on a large screen or window, at more GPU time (about 2.5 times the GPU time at 200 % on an Apple M6); on a small screen the difference is slight. [Its note](../dm/games/0100A00019DE0000/README.md#rendering) has the measurements.

### Console mode

**Docked** renders at the Switch's TV resolution, **Handheld** at its lower handheld resolution, which is lighter on the phone and can give a higher frame rate.

On the iPhone and iPad a Switch 2 game starts in **Handheld**, on the Mac in **Docked**; a Switch game starts in **Docked** on both. In Super Smash Bros. Ultimate, Mario Kart 8 Deluxe, Xenoblade Chronicles 3, SHIN MEGAMI TENSEI V: Vengeance and Monster Hunter Rise the **Battery Saver** preset sets **Handheld** (each renders at its handheld size, such as 1280x720, for less power and heat) and **Balanced** and **Quality** set **Docked** again; picked in the in-game menu it changes as on a Switch taken out of its dock (Mario Kart 8 Deluxe may keep its size until the next start). A controller still plays player 1 in **Handheld**, and touches on the screen reach the game, as on a Switch in your hands. A game tested in the other mode starts in that one (Super Mario Galaxy in **Handheld**, as its pointer is the touch screen). A mode you changed is kept; one you left at its default follows the defaults of the build you have, as every setting does ([Tested defaults](#tested-defaults)).

On the iPhone and iPad, a Switch 2 game that reads the console's graphics scale renders docked at its reduced docked size, to keep the phone cooler: Ocarina of Time at 2048x1152 rather than 2560x1440, Star Fox's scene at 768x432 rather than 960x540. `DM_GFX_SCALE=0` in `Documents/env.txt` gives the full docked picture, at more heat and battery. The Mac renders the full picture unless `DM_GFX_SCALE` says otherwise.

### Upscaling

A game that renders below the screen's resolution is scaled up to the screen. **Standard**, the default, scales smoothly; **MetalFX** uses Apple's MetalFX upscaler, which sharpens edges and text as it scales.

```mermaid
flowchart LR
    G["Game's picture<br/>handheld 1280x720<br/>docked 1920x1080"] --> S{Upscaling}
    S -->|Standard| B["Smooth scaling"]
    S -->|MetalFX| M["MetalFX: sharper edges and text"]
    B --> D["Screen<br/>2868x1320 on an iPhone 17 Pro Max"]
    M --> D
```

Breath of the Wild renders 1280x720 in handheld mode. Docked it renders its world at 900p and scales that to 1080p itself, before the app sees the picture. MetalFX works in either mode: handheld saves the most GPU time and heat, docked looks sharper than smooth scaling. Rendering at the screen's resolution stays the sharpest picture, where the GPU can afford it.

- **When to change it:** turn it on if the picture looks soft and the device has GPU time to spare: on a Mac, or on an iPhone in handheld mode at 30 fps. For long sessions at 60 fps on an iPhone leave it at Standard.
- **Cost:** more GPU time each frame, which can increase heat on an iPhone. [Breath of the Wild's measurements](../dm/games/01007EF00011E000/README.md#upscaling-current) cover Mac and iPhone; the matching iPhone Standard run and MetalFX's share of the thermal cost remain unmeasured. Nothing changes while the game's picture is as large as the screen. Unsupported devices and sizes use Standard scaling.
- **On the Mac:** choose **MetalFX** under **Upscaling** on the [Gate](#the-mac-settings-window)'s Customize page, or set `DM_PRESENT_UPSCALE=metalfx` in its `env.txt` (off by default; on by default in Fire Emblem Fortune's Weave, whose Balanced draws a 1920x1080 picture from 640x360). It helps in a large window or on a 4K screen.
- **While you play** (iPhone, iPad and Mac): the [in-game menu](#in-game-menu) has **Upscaling** too, and a pick takes effect at the next frame. Switching back to MetalFX keeps its setup, so it does not pause again for the same picture size.

### Sharpening

Sharpens the edges and text of the game's picture as the app draws it, for almost no GPU time. **Off**, the default, draws the picture as before; **Low**, **Medium** and **High** sharpen more each step. It uses AMD's FidelityFX sharpening (RCAS), and works for every game and with every **Picture** mode, Stretch and Ultrawide included, where MetalFX usually does not run. MetalFX still runs there while the game shows a picture smaller than its frame: Breath of the Wild in handheld mode (1280x720 in a 1920x1080 frame), or a game whose own dynamic resolution shrinks the whole picture, as Super Mario Odyssey's does. [Render scale](#render-scale) and [Dynamic resolution](#dynamic-resolution) do not count: they shrink only the 3D view inside the game's full-size picture. A game whose settings were tested with it sharpened starts with that level instead of Off.

```mermaid
flowchart LR
    G["Game's picture"] --> U{Upscaling}
    U -->|Standard| S{Sharpening}
    S -->|Off| D["Screen"]
    S -->|Low / Medium / High| R["Sharper edges and text"] --> D
    U -->|MetalFX| M["MetalFX sharpens already;<br/>Sharpening is not applied"] --> D
```

- **When to change it:** a soft picture: Breath of the Wild in handheld mode (1280x720), or a game shown much larger than it renders. Try **Low** first. Leave it **Off** for games that already sharpen their own picture, and for pixel-art games, whose hard edges get thin light rims.
- **Cost:** a little more work in the frame's last draw: about 0.01 ms on a Mac; estimated at under 0.1 ms on an iPhone 18 Pro Max, not yet measured there. No memory.
- **Text and HUD:** in a synthetic test the brightest 1 % of halo around white text was about 0.2-0.7/255 at Low and 2/255 at Medium, both when the game's picture is drawn at its own size and when it is scaled up first (Breath of the Wild handheld, a game lowering its resolution). High reaches 4-5/255, with single pixels up to 14-28/255: light rims on text can show ([measurements](reference/rendering.md#sharpening-in-the-present)).
- **With MetalFX:** not applied while MetalFX upscales the picture (**Upscaling** MetalFX) or replaces the game's own upscaler (**Game's upscaler** MetalFX): MetalFX sharpens already, and sharpening on top of it makes text look crunchy.
- **On the Mac:** under **Sharpening** on the [Gate](#the-mac-settings-window)'s Customize page, or `DM_PRESENT_SHARPEN=1` (Low), `2` (Medium) or `3` (High) in its `env.txt`.
- **While you play** (iPhone, iPad and Mac): the [in-game menu](#in-game-menu) has **Sharpening** too, and a pick takes effect at the next frame.

### Anti-aliasing

Smooths the jagged, stair-stepped edges of games that draw without anti-aliasing of their own. **Off**, the default for every game, draws the picture as before. **Edge smoothing** finds the hard edges in the game's picture and blends the pixels along them (Intel's CMAA2, a conservative edge filter), before the picture is scaled to the screen, so MetalFX and Sharpening work on the smoothed picture. **Edge smoothing (sharp)** holds back on small shapes, keeping text crisper at the cost of less smoothing.

```mermaid
flowchart LR
    G["Game's picture,<br/>HUD and text included"] --> A{Anti-aliasing}
    A -->|Off| U["Upscaling<br/>and Sharpening"]
    A -->|Edge smoothing| E["Jagged edges blended"] --> U
    U --> D["Screen"]
```

- **When to change it:** a game whose edges crawl and stair-step, such as a game rendering at native resolution with no anti-aliasing. Leave it **Off** for games that smooth their edges already (Breath of the Wild is believed to), where a second pass only blurs.
- **Text and HUD:** the game's HUD and text are part of the picture the app gets, so they are smoothed too. On thin white strokes in a synthetic test, Edge smoothing changed about 45 % of the strokes' pixels by 10/255 on average, the sharp setting by 5/255. If text looks soft, use the sharp setting or turn it off. Shimmering foliage and fences flicker from frame to frame; this setting works on one frame at a time and does not calm that.
- **Cost:** the 5-pass CMAA2 pipeline runs by default (~0.07–0.17 ms at 1080p on M4 Max, ~1 ms at 2880×1620 on iPhone, ~33 MB with 1920×1080 window textures), scaling with actual edge pixels. An opt-in single-pass inline Metal 4.1 `MPPTensorOpsConvolution2d` neural kernel (`DM_POST_AA_MPP=1`, `cmaa2_mpp_aa`, 0 MB CMAA2 list buffers) is also available, though it is significantly heavier on dense 3D scenes at high resolutions.
- **On the Mac:** under **Anti-aliasing** on the [Gate](#the-mac-settings-window)'s Customize page, or `DM_POST_AA=edge` or `edge-sharp` in its `env.txt`.
- **While you play** (iPhone, iPad and Mac): the [in-game menu](#in-game-menu) has **Anti-aliasing** too, and a pick takes effect at the next frame. The first time it is turned on in a run, its shaders are prepared in the background first, so smoothing starts a moment later, without a pause.

### Game's upscaler

Shown only for games that upscale their own picture with a network of their own before the app sees it: agl's NDSR network, in Donkey Kong Bananza, Super Mario Bros. Wonder, Mario Kart World, Star Fox, Ocarina of Time (Switch 2) and Splatoon Raiders. **MetalFX**, the default on iPhone, iPad and Mac, replaces it with Apple's MetalFX spatial scaler: the same input and output sizes, at a fraction of the GPU time, but Apple's scaler's picture rather than the game's. **Game's own** stays selectable to run the game's original upscaler shader instead.

```mermaid
flowchart LR
    R["Game's render<br/>e.g. 960x540"] --> U{Game's upscaler}
    U -->|Game's own| N["The game's network<br/>3.5-5 ms on an M1"]
    U -->|MetalFX| M["MetalFX spatial scaler<br/>about 1 ms on an M1"]
    N --> O["Game's output, e.g. 1920x1080<br/>then the game draws its HUD"]
    M --> O
```

- **Why MetalFX by default:** on an iPhone 18 Pro Max, Donkey Kong Bananza's GPU time a frame went from 13.5-15.5 ms to about 10.7 ms with it, and its drops to 30 fps came less often and ended sooner. Star Fox, Wonder, Mario Kart World, Ocarina of Time and Bananza were checked with it, and Wave 48 extended coverage to every NDSR colour variant and unmapped updates (`DM_UPSCALER=metalfx` is now the default across all platforms).
- **When to change it:** pick **Game's own** (`DM_UPSCALER=game`) to compare or keep the game's own network's picture (Donkey Kong Bananza's upscaler is the largest single piece of a heavy frame on an M1: 3.5-5 ms of about 24 in handheld mode).
- **Cost:** none in GPU time (it saves 2.5-4 ms a frame in that case); the picture is Apple's scaler's rather than the game's. Frames where the game renders at its output size are not upscaled and keep the game's shader either way. Devices without MetalFX keep the game's upscaler.
- **Not the same as [Upscaling](#upscaling):** that one scales the finished picture, HUD included, to the screen; this one replaces the game's own step inside the frame. Both can be on.

### Frame generation

Switch 2 games, off by default, under **Customize › Other choices** on the Gate and in the in-game menu. When the game runs at 30 fps, it shows a made-up picture between every two of the game's own, so the screen shows 60 pictures a second: motion looks smoother, though the game itself still runs at 30. *Shows 60 pictures a second when the game runs at 30. Adds a little input delay and uses more battery.* is said under its name.

- **Which games have it.** It needs the depth and movement a game's own upscaler works from, which only Switch 2 games have: those with DLSS (Star Fox, Fortune's Weave) and those with an NDSR network (Ocarina of Time, Mario Kart World and others). A Switch 1 game gives it nothing to work from, so the row is not shown there. A Switch 2 game whose upscaler gives no depth and movement, or before its first 3D scene, shows its own pictures, and the in-game menu says *This game gives no motion data yet*.
- **Not tested on most games yet.** Each made-up picture is worked out from the pictures either side of it and the movement the game reports. Where a game reports no movement (Ocarina of Time, Mario Kart World and the other games whose own upscaler is an NDSR network), it is a blend of the two, and fast camera turns can leave ghosts: doubled edges or a smear at the side of the screen. So the row says *Not tested on this game yet: moving scenes may ghost.* until a game has been checked on a real screen. No game has been yet; Fire Emblem Fortune's Weave and Star Fox, which report their own movement, are the first to try. Turn it off again if a game ghosts: in the in-game menu that takes a second.
- **Only at 30 fps.** At 60 fps there is nothing to fill in, so it waits: with **Frame rate** at 60 the row says *Works at 30 fps: set Frame rate to 30*. Battery Saver's 30 fps is the exception below.
- **It steps aside for power.** When the phone is hot, in Low Power Mode, in the Battery Saver preset and while NX 18 is easing the game's load for heat, the game's own pictures are shown only, and the display goes back to its 30 Hz power saving; it comes back by itself 30 seconds after the heat or Low Power Mode has gone, at once when you leave Battery Saver. The Mac does the same when it is hot or in Low Power Mode.
- **In menus and movies** (the game's own pause menus and loading screens, its videos, NX 18's in-game menu) the game's own pictures are shown.
- **What it costs:** each real picture reaches the screen up to one display refresh later (about 17 ms), a little input delay; the made-up pictures take GPU time, about 1-2 ms each in Ocarina of Time on a Mac, so the device runs warmer and the battery lasts less. Off, it costs nothing.
- **What the in-game menu says.** Under **Frame generation** the menu says what it is doing right now: *On: 60 pictures a second*, or why not: *Waiting: the game is at 60 fps*, *Paused: the phone is warm*, *Paused: Low Power Mode*, *Paused: Battery Saver*, *Off in menus and movies*, *This game gives no motion data yet* (a game whose upscaler gives no depth and movement, or before its first 3D scene), *Waiting: the game isn't steady at 30 fps*, *Waiting: needs a 60 Hz screen* (a Mac's fullscreen on a screen with no 60 Hz mode) or *Not supported on this device*. [Vitals](#vitals) then reads `60 fps, 30 rendered`: the pictures on screen and the game's own. Turned off in the menu, the game's own pictures come back within a second; turned on when the game started with it off, it starts at the next start (*Turns on at the next start*).
- Donkey Kong Bananza, Mario Kart World and Star Fox present a picture on every refresh to keep the phone's GPU clock up. With the row on, the made-up pictures take the refreshes between the game's own, and whenever it pauses (heat, Battery Saver, menus, a game frame that comes late) the game's last picture is shown again as before, so every refresh still gets a picture.
- No preset changes it, and **Reset all settings** turns it off. With `DM_FRAMEGEN=1` in `Documents/env.txt` (a test build) the row shows *Set by an env file*.

### HDR & Display P3

NVN games (`DM_AUTO_HDR`). Switches the display layer to 16-bit floating-point Extended Dynamic Range with Display P3 colour (`RGBA16Float`, `ExtendedLinearDisplayP3`, `wantsExtendedDynamicRangeContent`) and negotiates native HDR10 support (`nn::vi::QueryDisplayHdrStatus`, paper white 203 nits) with Switch 2 games when the display has HDR/EDR capability. Choose from three modes:

- **Off** (`0` / `off`, default): 10-bit Display P3 SDR output (`BGR10A2Unorm` on both iOS and macOS; `DM_SDR_8BIT=1` falls back to 8-bit `BGRA8Unorm` sRGB).
- **Neural** (`2` / `neural`): expands SDR highlights into Apple EDR with Neural Auto HDR running on Apple Silicon's dedicated Apple Neural Engine (`DM_AUTOHDR_ANE=1` by default on iPhone A20 Pro, async `t-1` offload at 0% GPU CNN load with current-frame anti-blotch protection and instant scene-cut fallback) or inline GPU Neural Accelerators (`MPPTensorOpsConvolution2d` / Core AI fallback), preserving HUD and text at paper white, smoothing gain temporally with scene-cut resets, skipping dark frames early, reusing gain maps on Frame Generation midpoints, and stepping aside automatically when the device is hot.
- **Curve** (`1` / `curve`): expands SDR highlights into Apple EDR using the lightweight analytic curve in the present pass (`present.metal`), with minimal GPU cost.

Switch 2 games that output native HDR10 or scRGB bypass SDR Auto-HDR in both **Neural** and **Curve** modes and display their native HDR output directly. Screenshots captured while HDR/EDR is active are automatically tonemapped to SDR (`fs_hdr_to_sdr`).

### Spatial Audio

All games (`DM_SPATIAL_AUDIO`). Reports a discrete 5.1 surround route (`FL, FR, C, LFE, BL, BR`) to the game and spatializes all six channels in real time through Apple's `AUSpatialMixer` (`Personalized Spatial Audio` HRTF on headphones; optional crosstalk-cancelled virtual surround on built-in speakers), while passing 6-channel HDMI or multichannel audio interfaces straight through (`MPEG_5_1_A`). Choose from four modes (also changeable live in the in-game menu):

- **Automatic** (`auto`, default): enables 5.1 Personalized Spatial Audio with head tracking on headphones when the system Spatial Audio toggle is active (on macOS, whenever headphones are connected), and stays zero-cost stereo on built-in speakers.
- **Fixed** (`fixed`): enables 5.1 Spatial Audio without head tracking on headphones, and crosstalk-cancelled 5.1 virtual surround on built-in speakers.
- **Head Tracked** (`tracked`): enables 5.1 Spatial Audio with dynamic head tracking on headphones, and crosstalk-cancelled 5.1 virtual surround on built-in speakers.
- **Off** (`off` / `0`): disables Spatial Audio DSP (`0 µs` overhead) and uses stereo fold on 2-channel devices; 6-channel HDMI / multichannel interfaces still play discrete 5.1.

Bowser steps Spatial Audio aside automatically via a click-free 0.67 ms crossfade to the NEON 6-to-2 stereo fold under serious heat, Low Power Mode, Battery Saver (`DM_PRESET=battery`), or brief audio underruns while keeping the game's 5.1 channel layout intact, and bypasses DSP automatically whenever surround channels are silent.

### Game language

The game's own languages. The app was packed with one of them; pick another here without repacking. A game packed from a dump, a NUP or an NX may come without its list: every language is offered then, with a note, and a game that lacks the one you pick may show another.

### Picture

iPhone and iPad. **Fit**, the default, shows the game's picture (16:9, or the taller one of [Picture shape](#picture-shape)) as large as it fits, with black bars where the screen has another shape. **Fill** enlarges it until it covers the whole screen and crops what lies outside; nothing is stretched. An iPhone loses some of the top and bottom, an iPad some of each side, so health bars, subtitles or maps near the edges can be cut off. **Stretch** covers the whole screen without cropping anything: the picture is stretched to the screen's shape, so on an iPhone (about 19.5:9) everything looks about a fifth wider, and on a 4:3 iPad a third taller; the whole HUD stays on screen. A picture that fills the screen without cropping or stretching needs a patch for each game that renders a wider view. Fill and Stretch apply in landscape; in portrait the picture stays fitted above the controls, and on a TV it is always fitted.

```mermaid
flowchart LR
    G["Game's picture, 16:9"] --> P{Picture}
    P -->|Fit| F["Whole picture, its shape kept<br/>black bars at the sides"]
    P -->|Fill| C["Whole screen, its shape kept<br/>top and bottom cropped"]
    P -->|Stretch| S["Whole screen, whole picture<br/>stretched wider"]
```

Touches on the game's touch screen follow the picture in all three. With Stretch (and with [Ultrawide](#high-frame-rate-and-ultrawide), which stretches the picture) the app draws the picture at the size the game renders it, and the system stretches that over the screen. **Upscaling**'s MetalFX keeps a picture's shape, so it is greyed out under Stretch (*Not with Stretch: pick Fit or Fill*) and the stretch is a smooth scale (Standard); picking Fit or Fill brings it back, and a MetalFX you chose before stays chosen. That choice still does what it did: a game that shows a picture smaller than its frame (Breath of the Wild's 1280x720 handheld picture, or Super Mario Odyssey while its dynamic resolution lowers it; not [Render scale](#render-scale) or [Dynamic resolution](#dynamic-resolution), which shrink only the 3D view inside a full-size picture) has that picture scaled up to the frame by MetalFX first, and the system stretches the result. Where Stretch changes nothing (a TV, or [Picture shape](#picture-shape) Match screen on a screen taller than 16:9, whose picture already has the screen's shape), MetalFX is not greyed and works as with Fit. In portrait, where Stretch does not apply, it stays greyed, as the next turn to landscape stretches the picture again.

### Picture shape

Games whose profile supports it (Breath of the Wild, Animal Crossing: New Horizons). **iPhone Duo screen (1.43:1)** renders a taller picture of the Duo's own shape: the sides of 16:9 with more above and below, and the HUD at the screen's edges. **16:9** is the Switch's picture. A taller picture has more pixels (about a quarter more at the Duo's 1.43:1, a third more with **Match screen** on a 4:3 iPad), so it runs a little slower and warmer.

### Vitals

Two small bars in the top row of the touch controls, either side of the − and + buttons: the frame rate and CPU power on the left, heat, battery and the time on the right (for example `60 fps · CPU 2.1 W` and `🌡 Warm · ▮82% · 9:41`). They take no touch: a tap there reaches the controls and the game as if they were not there.

- **Frame rate** is the frames that reached the screen in the last second. `30 fps cap` means NX 18 holds the game below its own target: for heat, for Low Power Mode, or because 60 did not hold. A game that runs at 30 by its own design never shows it.
- **CPU power** is iOS's own estimate of what NX 18's CPU work draws, in watts: not the GPU, the screen or the whole phone.
- **Heat** is Apple's thermal level as a word (Cool, Warm, Hot, Too hot): iOS gives apps no temperature in degrees. Warm is normal while playing.
- When a bar has no room, it leaves out the word "CPU", then the watts; the right one the time, then the heat word. The frame rate and the battery always stay.
- The in-game menu hides them and shows the same figures in its header, with Vitals on or off.
- `DM_SHOW_FPS=2` in `Documents/env.txt` adds a second line for A/B runs: GPU busy time, the longest frame and the share of CPU time on the performance cores.

## Controls

The **Controls** page holds two groups. **Controller** changes how the game reads a physical controller: its buttons, its sticks and its motion. **Touch controls** (iPhone and iPad) sizes the on-screen controls, and its **Edit layout** button places them as you like them ([Edit layout](#edit-layout)). On the iPhone and iPad the **Controls** tile on the Gate's main page opens it; on the Mac, **Customize** › **Controls**. The tile says **Switch layout** while every Controller setting is at its default, and **Customized** once one is changed or the system remaps the controller. The same page is in the [in-game menu](#in-game-menu) under **Controls**, and every Controller setting there applies at once, while you play. The menus themselves always read the controller as it is, so a choice here can never lock you out of them.

To move any button to any other button, use the system's own controller settings ([Remapping buttons](playing.md#remapping-buttons)). When the system remaps a connected controller for the game, the page says *This controller is customized in Settings.* The settings here apply on top of it.

While a controller is connected, a small ring on the page shows its left stick as the game gets it, through the stick dead zone, on the Gate and in the in-game menu (at the foot of the **Controller** group).

### Use for all my games

The button at the foot of the **Controller** group makes this game's Controller settings the ones every game starts with: your other games take them at their next start, unless you chose otherwise in that game, which always wins. So a game's value comes from, in order: an `env.txt` line, your own choice in that game, your choice for all games, the setting the game was tested with. Picking in a game the same value as your choice for all games makes it follow that choice again, and **Reset all settings** brings it back.

They go where your [profile](#the-nx-18-card-and-appearance) goes, and follow its switch: with **Profile and NX 18 folder** off for a game, that game ignores them, and the button is not there.

- **iPhone and iPad:** through the NX 18 folder, so the button needs it connected (greyed until then: connect it on the NX 18 card). Each game looks at the folder when its Gate opens, together with the profile; a game started without the Gate uses the copy from its last look.
- **Mac:** every Mac game shares this Mac's copy (`~/Library/Application Support/nxnative/Controls/`, as the profile), with or without the NX 18 folder; with one connected, the settings window's opening brings in a newer copy from your other devices and sends this Mac's on.
- **NX 18 Beam:** Settings › **Controls** edits them directly, and Beam puts them in every iPhone or iPad game it installs, beside your profile ([Beam](beam.md#iphone-and-ipad)).

The file is `Controls/controls.txt` in the NX 18 folder: one `KEY=value` line per setting and a stamp line, as the profile's. The change with the higher stamp wins, never the newer date. In the in-game menu the button is under **Controls** too, and a game that is running keeps what it started with.

### Button layout

**Switch**, the default, matches the buttons by place, as on a Switch controller: the right face button is A, the bottom one B, the top one X and the left one Y, whatever their letters, so the game's prompts point at the right place. **As printed** follows the letters on the controller instead: on an Xbox pad the bottom button, printed A, is the game's A. A Nintendo controller (a Pro Controller, Joy-Con, Switch 2 controllers) already has the Switch's letters in the Switch's places, so the row does nothing for it and is greyed while only Nintendo controllers are connected. On the Mac a controller read from its HID reports (an 8BitDo in its own mode) follows the row too. In an `env.txt`: `DM_PAD_LAYOUT=printed`.

### Swap sticks

The left stick does what the right one does and the other way round, pressing them too. For a game whose camera you would rather move with the left hand. In an `env.txt`: `DM_STICK_SWAP=1`.

### Invert camera

Pushing the right stick up looks down, as in a flight game. It inverts the camera's up and down, the game's right stick, so with **Swap sticks** on it is the stick on the left. To invert other directions, an `env.txt` line takes any of the four: `DM_STICK_INVERT=lx,ly,rx,ry` (`DM_STICK_INVERT=ry` is this row).

### Stick dead zone

For a stick that drifts: **Off** (default), **Small** (8 % of the stick's travel) or **Large** (15 %). Inside the dead zone the stick reads as centred; past it the game gets a smooth movement from zero, so there is no jump at its edge and full tilt is still full. A controller the game reads around the system (a Pro Controller, Joy-Con or Switch 2 controller over Bluetooth on the Mac, a raw HID pad) already has a small dead zone of its own; the larger of the two is used, not both. In an `env.txt`: `DM_STICK_DEAD=0.08` (any share up to 0.5).

### Motion controls

**On** by default: in a game that uses motion (aiming in Breath of the Wild and Tears of the Kingdom, steering, puzzles), moving a controller with a gyro, or the iPhone or iPad itself, moves the game. **Off** keeps the game's motion sensor still, lying flat; on iPhone and iPad the device's motion sensors stop too, which saves a little battery. Turned off in the in-game menu it applies at once; turned on in a game that started with it off, it applies from the next start, as the menu says. In an `env.txt`: `DM_MOTION=0`.

### Motion sensitivity

Shown while **Motion controls** is on. How far the game turns for each move: **100 %** (default) is the controller's own; **50 %** and **75 %** for steadier aim, **125 %** to **200 %** to turn further with a smaller move. In an `env.txt`: `DM_MOTION_SCALE=1.5` (any value from 0.25 to 4).

### Touch control size

iPhone and iPad. **Large**, the default, is the size the touch controls always had; **Medium** and **Small** draw them smaller and closer to the edges and corners, leaving more of the picture free. What a touch takes shrinks with them, the left stick's ring too, so its full tilt is a shorter swipe; the right stick, which is not drawn, keeps its swipe length. On an iPad the controls are already about one and a half times as large as on an iPhone, so **Small** there is about an iPhone's **Large**. It also changes in the [in-game menu](#in-game-menu) › **Controls**, at once.

### Touch control opacity

iPhone and iPad. **Normal**, the default, is the look the controls always had; **Faint** and **Light** make them see-through, **Strong** easier to see over a bright picture. The menu button keeps its normal look, so the menu stays easy to find. It also changes in the [in-game menu](#in-game-menu) › **Controls**, at once.

### Touch feedback

A light tap from the phone when you press an on-screen button. It also changes in the [in-game menu](#in-game-menu) › **Controls**, at once.

### Edit layout

iPhone and iPad. The button at the foot of the **Touch controls** group opens the touch layout editor: on the Gate before the game starts, and in the [in-game menu](#in-game-menu) › **Controls**, where the game is paused behind it (it loses focus, as under the Switch's HOME menu; a game that keeps running then gets no input meanwhile). Each control shows where it is:

- **Move:** drag it. It snaps into line with another control or the middle of the screen, and a line shows it. A control stays inside the safe area.
- **Resize:** pinch it, drag a corner handle, or use the **Size** slider under the selected control (50 % to 160 %).
- **Hide** and **Show:** a hidden control is not drawn and takes no touch; in the editor it stays as an outline so you can show it again.
- **Undo** steps back one change at a time; **Reset** brings back the game's own layout for the kind you are editing.
- **Add button** makes a combo button: pick one or more Switch buttons it presses together, and what a touch does: **Hold** (pressed while you touch it), **Toggle** (a tap turns it on, the next tap off) or **Turbo** (pressed over and over while you touch it: **Slow** 5, **Normal** 8 or **Fast** 12 times a second). Select a combo button to **Edit** or **Remove** it; a layout holds up to 8. A combo sends exactly the buttons it names: your [Button layout](#button-layout) and the other Controller settings, which are for a physical controller, do not change them.
- **Done** saves and closes. A controller's **B** does the same (with **Add button** open, it cancels that first), on the Gate and over the game; while the editor is up over the game, the game gets nothing from the controllers.

The menu button stays where it is and cannot be moved or hidden. Each touch layout kind the game has, **2D**, **3D** and **Tap** (switch between them at the bottom of the editor, or under the top bar where a control lies at the bottom, as on an iPhone Duo's outer screen; **Tap** where the console mode is Handheld), has a layout of its own, and an iPad has its own apart from an iPhone's. Positions are kept as a share of the screen's safe area, so a layout fits any iPhone of the same kind. A layout you never edit is the game's own, exactly as before. In an iPhone Duo's split (portrait or tabletop) the controls keep the game's own layout.

The layouts are the game's own file, `touch_layout.txt` in the app's `Library/Application Support/Controls/`. With **Profile and NX 18 folder** on for the game and the folder connected, **Done** also puts it in the NX 18 folder at `<title ID>/Controls/touch_layout.txt`, and the Gate's look at the folder brings in a newer copy from your other devices: the higher stamp wins, as for [Use for all my games](#use-for-all-my-games). The file is plain text, so it can be edited by hand or by another tool:

```
stamp=3 6f1c2a9b0d4e
[iphone 3d]
abxy 0.8712 0.7302 1.10
dpad - - 1.00 hidden
combo zl+zr turbo-normal 0.6600 0.6200 1.00
```

**In NX 18 Beam:** **Controls** on a game's page edits the same layouts on a picture of the device's screen, before the game is built, and every iPhone or iPad build carries them (`<App>.app/NX18GameControlsSeed/touch_layout.txt`). The app takes Beam's file when it has none or Beam's stamp is higher, so a change made on the device since is never overwritten by a rebuild. With the NX 18 folder connected in Beam, Beam reads and writes the folder's copy too, by the same stamp rule. See [Beam](beam.md#iphone-and-ipad).

`stamp=` is the generation and the device that wrote it. A section `[iphone 2d]` names the device class (`iphone`, `ipad`) and the kind (`2d`, `3d`, `tap`). A control's line is its name (`zl`, `l`, `zr`, `r`, `minus`, `plus`, `l3`, `r3`, `abxy`, `dpad`, `lstick`), its centre as shares of the safe area from the left and from the top (`- -` for its usual place), its size (0.5 to 1.6) and `hidden` when it is. A `combo` line lists the buttons it presses joined by `+` (`a`, `b`, `x`, `y`, `l`, `r`, `zl`, `zr`, `l3`, `r3`, `plus`, `minus`, `up`, `down`, `left`, `right`), its mode (`hold`, `toggle`, `turbo-slow`, `turbo-normal`, `turbo-fast`), centre and size. A control not listed keeps its usual place and size; lines NX 18 does not know are skipped.

### Game rumble

The game's vibration, on the phone or on a connected controller.

### Rumble strength

How strong the game's vibration is, from 0 to 300 %.

### Rumble cutoff

A controller's vibration weaker than this stays off, and the rest is spread over the full range. Off (0 %) by default. A controller with rotating motors can rumble all the time in a game that sends a quiet texture: Mario Kart 8 Deluxe needs about 45 % to rumble only on crashes and drifts. The phone's own vibration is not affected.

### Press a button to join

Off by default: each controller is a player as soon as it connects, in the order the system lists them. On: a controller becomes a player only when you press one of its buttons, as the lowest player free, so the players choose their order and how many play. That press also reaches the game. When a game asks for more players than have joined, a prompt over the game waits for the others to press a button; B closes it.

### Switch 2 controllers

**Off** by default. On, the game takes Joy-Con 2 and Pro Controller 2 over Bluetooth: hold the small Sync button on one during the game, until its player lights sweep, to pair it. On the Mac it pairs with this Mac, and after that a press of any of its buttons connects it ([Switch 2 controllers](playing.md#switch-2-controllers-mac)); macOS asks for Bluetooth access the first time, and again after the app is packed again. On iPhone and iPad it is used without pairing, so hold Sync again after each start of the game ([on iPhone and iPad](playing.md#switch-2-controllers-iphone-and-ipad)); iOS asks for Bluetooth access the first time. In an `env.txt`: `DM_SW2=1`.

## Troubleshooting

These settings are for getting past a problem. On the Gate they show under **Customize** only while one of them differs from its default, so a workaround you set stays visible and can be undone; a normal start never shows them. (Earlier builds called this section Performance.)

These settings change how the app hands frames to the screen and how it prepares the GPU's work. The game's tested defaults are a good start; change them when a game stutters, runs hot, or you want less latency.

### Frame buffering

Each finished frame is copied into a buffer of two images that the screen shows from, so the game can start its next frame at once instead of waiting for the screen to give its image back.

```mermaid
sequenceDiagram
    participant Game as Game (CPU)
    participant GPU
    participant Screen
    Note over Game,Screen: Frame buffering off
    Game->>GPU: frame 1
    GPU->>Screen: frame 1, shown at the next refresh
    Note over GPU: idle until the screen gives the image back
    Screen-->>Game: image free again
    Game->>GPU: frame 2
    Note over Game,Screen: Frame buffering on
    Game->>GPU: frame 1, then a copy into the buffer
    Note over Game: image free once copied
    Game->>GPU: frame 2
    GPU->>Screen: frame 1 from the buffer, at the next refresh
    Note over GPU: keeps working: frame 2 while frame 1 is on screen
```

Without it the GPU idles between frames, and iOS reads that idle time as room to spare: it lowers the GPU's clock, and the frames take longer still. On an iPhone 17 Pro Max, Breath of the Wild fell to 30 fps without frame buffering and held 60 with it.

- **When to change it:** turn it off if you notice the controls lag behind and the game holds its frame rate without it.
- **Cost:** up to one frame more latency between your input and the screen (about 28 ms more on an iPhone 17 Pro Max), and two more frame-sized images in memory.

### How pipelines are built

This is not a setting: it explains what [Pipeline prebuild](#pipeline-prebuild) and the **Preparing pipelines** screen are for. Before the GPU can draw something, the app has to build a *pipeline* for it: the game's shaders compiled for the iPhone's GPU, with the drawing settings. Building one takes tens of milliseconds, so a scene full of new ones stutters. The app builds every pipeline through Metal 4's compiler, keeps what it built in a pipeline archive on the phone, and builds most pipelines in a few microseconds from a shared base. There is no option to turn this off: the older way of building pipelines, and the devices that only had that way, are gone. An iPhone 15 Pro or newer, an iPad with M1 or later, or an Apple silicon Mac on macOS 27.2 or later is needed.

```mermaid
flowchart TD
    start([Game starts]) --> prepare["Prepare, before the first frame:<br/>build what the archive<br/>and the prewarm lists name"]
    prepare --> pre{"Prebuild done for<br/>this game version?"}
    pre -->|no: first start, game,<br/>app or major OS update| prebuild["Pipeline prebuild:<br/>a stand-in for every shader pair<br/>(Preparing pipelines, a few minutes, once)"]
    prebuild --> archive
    pre -->|yes| draw
    draw{"A draw needs<br/>a pipeline"}
    draw -->|built already| ok[Draw]
    draw -->|never seen| stand{"Stand-in for its<br/>shader pair?"}
    stand -->|yes| hybrid["Draw with the stand-in<br/>(hybrid pipeline)"]
    hybrid --> bg[Build the real pipeline<br/>in the background]
    stand -->|no| wait["Build it now:<br/>the game waits, a stutter"]
    bg --> archive[(Pipeline archive<br/>and prewarm list)]
    wait --> archive
    archive -.->|next start| prepare
```

At start, before the game's first frame, the app prepares what it already knows: the pipelines in the archive and those the prewarm lists name (one comes with the game, one grows on the phone as you play); with a warm archive that takes well under a second. A pipeline never seen before is drawn meanwhile with a stand-in for its pair of shaders, a *hybrid* pipeline that reads the draw's vertices in a general way and draws the same picture, while the real pipeline is built in the background and archived for the next start.

- **Memory:** on an iPhone 18 Pro Max, Persona 5 Royal used about 1.9 GB of memory and Super Mario Odyssey at most 2.87 GB, both at 60 fps.
- **Cost:** memory for the archive while the game runs, and storage on the phone.
- **GPU capture:** a run that may record a frame for Xcode (`DM_GPU_CAPTURE`, `MTL_CAPTURE_ENABLED`, or an app built for capture) opens and writes no pipeline archive, because Metal's capture does not work with one. It starts slower, since it compiles every pipeline it needs, and it skips the prebuild.

### Pipeline prebuild

Builds a stand-in for every pair of shaders the game has (15,767 for Breath of the Wild) and puts them into the pipeline archive, so that a scene you have never seen has a stand-in for each of its draws instead of a stutter. It runs before the game's first frame, behind a **Preparing pipelines** screen: the first start waits a few minutes for it, once, and so does the first start after a game update or an app update that brings new shaders, and the first start after a major iOS or macOS update (iOS 28, macOS 28), whose pipeline archive files the new system cannot open: the app removes them and builds them again. Every other start skips it.

Built in the background while playing instead, the stand-ins took an iPhone 17 Pro Max's GPU from about 13 to 15–18 ms a frame in Breath of the Wild, so the app does the work up front.

- **When to change it:** turn it off if you don't want to wait at that first start.
- **Cost:** on, a wait of a few minutes once. Off, no wait, but a pipeline seen for the first time makes the game stall briefly while it is built, until the archive holds it.

### Encode thread

The app turns the game's graphics commands into Metal commands on a thread of its own instead of the game's submitting thread, so the game's thread can go on sooner (in Breath of the Wild about 4 ms per frame instead of 8). Frame buffering needs it for games that present their frames from another thread than the one that draws them. It is on by default on the iPhone; on the Mac it is off, where it lowered the typical frame time but made the slowest frames slower.

- **When to change it:** leave it on; turn it off only if a game stops with a deferred-encoding error (`FATAL deferred encoding: …` in `log.txt`, a Metal command the encode thread has no stand-in for yet). Off, the game's own thread does the encoding again, so frames can take a little longer; report the line so the stand-in can be added. On the Mac the setting is off for most games already, and its note there says so instead; the same advice holds where a game turns it on.

### Hold frames when late

For games whose frame rate the app controls ([Frame rate](#frame-rate)). With 60 fps chosen, each frame is meant to stay on screen for one refresh. When a frame comes late, the app can either slow the game down to 30 fps for a while, or keep 60 and show late frames as they come.

```mermaid
flowchart LR
    subgraph on["Hold frames when late: on"]
        direction LR
        a60["60 fps:<br/>each frame shown<br/>for 1 refresh"] -->|3 late frames in a row| a30["30 fps:<br/>each frame shown<br/>for 2 refreshes"]
        a30 -->|frames fit again| a60
    end
    subgraph off["Hold frames when late: off"]
        direction LR
        b60["60 fps:<br/>each frame shown<br/>for 1 refresh"] -->|a late frame| late["shown one<br/>refresh later"]
        late --> b60
    end
```

- **On** (the default for most games): an even 30 fps (or 20) in heavy scenes instead of a mix of 30 and 60.
- **Off:** the game keeps aiming at the chosen rate (60 or 120); a late frame is shown at the next refresh and the next one goes on as usual, so heavy scenes look less even but stay closer to the target on average. At 120 fps, games that step by their target frame rate run in slow motion when frames come late, so leave this **On** there if you notice slowdowns.
- **When to change it:** turn it off if the game often falls to 30 fps although it is only slightly late.

### Low Power Mode at 30 fps

iPhone and iPad, for games whose frame rate the app sets ([Frame rate](#frame-rate)). On, the game runs at 30 fps while iOS Low Power Mode is on, and goes back to your frame rate 30 s after Low Power Mode is turned off. Half the frames use less battery, Low Power Mode already lowers the processor's speed, and the game keeps its real speed. Off (the default), Low Power Mode leaves the frame rate alone. The **Battery** preset turns it on. The [in-game menu](#in-game-menu) changes it while the game runs: on, the game goes to 30 within a second if Low Power Mode is on; off, it goes back to your frame rate at once.

- **When to change it:** turn it on to make the battery last longer when you turn on Low Power Mode. At 30 fps already it changes nothing.
- **In Battery Saver:** automatic. Battery Saver runs the game at 30 fps all the time, so the row is greyed and shows On there (as at any 30 fps). In **Custom** at 60 fps your own choice here applies again. To keep 60 fps and drop to 30 only in Low Power Mode, pick 60 fps and turn this on.
- **Before X2.0:** Low Power Mode always held the stepped games (Breath of the Wild, Tears of the Kingdom and the others under [Frame rate](#frame-rate)) at 30 fps. It is now your choice at 60 fps, off unless you turn it on; at 30 fps (Battery Saver) it is automatic. Heat still holds 30 fps whatever this setting.

### Performance HUD

Apple's performance overlay over the game: frame rate, frame and GPU times, memory. Useful to see what a setting changes; leave it off for play. On iPhone and iPad, switch it on, press **Play** to save the choice, then quit and reopen NX 18: the saved choice turns the HUD on at launch. Switching it off before **Play** hides it for that session and saves the off choice.

### Reset all settings

Sets every setting back to the game's tested default; **Play** then forgets your choices, so those defaults apply, and those of later builds too ([Tested defaults](#tested-defaults)). Settings fixed by `Documents/env.txt` stay as the file says.

## Presets, the guide and a controller

On the iPhone and iPad the game's art fills the left of the screen (the app icon when the app has no art; you choose which part shows: [Adjust art](#adjust-art)), with the game's logo in place of its name when the app has one (from SteamGridDB, when the build has a SteamGridDB key, or your own with `--logo`; [Development](development.md)), else its name, a line saying whether it is a Switch 1 or Switch 2 game and which preset it uses (`Switch 1 · Balanced`, `Switch 2 · Custom`), and **Play**. **Game guide** opens the game's own guide or its manual, and **About this game** its description, when the app has them; the close button or a controller's B closes them. The guide is read from the app's own files and never goes to the internet. Its pages are shown whole, at the Switch's 16:9, and work by touch as on the Switch: tap an item to open it; the back button at the top left, or a swipe from the left edge, goes back (to the guide's previous page or menu, and closes the guide from its first page), and **L** and **R** at the top, or a swipe across the page, turn its pages when it has any. With a controller the D-pad moves through the guide, A opens, B goes back, L and R turn the pages (LB and RB on an Xbox pad, L1 and R1 on a PlayStation pad, as the buttons at the top then read), and ZL and ZR switch between the guide and the manual. In a narrow or portrait window the art is on top. The [Mac settings window](#the-mac-settings-window) has the same art, buttons and presets.

On the iPhone, iPad and Mac, above the settings, the presets **Battery Saver**, **Balanced** and **Quality** set several settings at once: **Battery Saver** 30 fps, dynamic resolution, a lower render scale, edge smoothing (cheap at its lower resolution), no MetalFX upscaling or sharpening (so [Low Power Mode at 30 fps](#low-power-mode-at-30-fps) is automatic there); **Quality** MetalFX upscaling, full render scale and edge smoothing; **Balanced** the tested defaults of those settings. Battery Saver and Balanced also let the GPU store the game's large colour images in a lossy compressed form, which saves memory and power and can soften very fine detail slightly; **Quality** keeps them exact. A preset changed during the game applies to these images as the game makes them again. A preset shows only in a game where it changes something, and the line under the presets says what it changes in this game. The quick tiles (Console mode, Game language, Picture, Vitals, Game rumble, Touch controls, and a packed mod) are never changed by a preset, with one exception: in Super Smash Bros. Ultimate, Mario Kart 8 Deluxe, Xenoblade Chronicles 3, SHIN MEGAMI TENSEI V: Vengeance and Monster Hunter Rise, **Battery Saver** also sets [Console mode](#console-mode) to **Handheld**, the game's own lighter picture; **Balanced** and **Quality** keep it **Docked**. Where a preset's value is greyed on this device (MetalFX without the scaler, under Stretch), it takes the next one down that works.

After them comes **Custom**, your own settings. The three presets are fixed: under **Customize** their settings show the preset's values, greyed with *Set by Balanced* under the heading *Change these in Custom*, and a tap on one offers **Change in Custom**. In **Custom** every setting can change, and Custom keeps your choices for this game, so you can switch to Battery Saver for a while and come back to them. The first time you choose Custom it starts from the preset you were on; the settings you change from it have a dot. Custom has only what its settings show: none of the presets' extra measures (Battery Saver's resolution cap or a game's own cuts) come with it. An install from before Custom that had settings changed by hand opens in Custom with those settings. The settings the presets never touch (touch controls, rumble, language and the other quick tiles) stay yours in every preset. **L** and **R** on a controller step through the chips, Custom included, from anywhere on the Gate. Each preset change shows a short note with **Undo** for about five seconds (X on a controller), so a chip brushed by mistake costs nothing. The line under the game's name says the console and the preset (`Switch 1 · Balanced`). When a later build retunes a preset, its new values apply at the next start; Custom stays as you left it. **Reset all settings** (end of Customize) puts back Balanced too. A preset leaves alone what `Documents/env.txt` fixes.

On the iPhone and iPad the settings are NX 18's own panel, the **Gate**. Under the presets, tiles hold the most used settings: **Console mode**, **Game language** and **Picture**, then **Vitals** (the frame-rate counter), **Game rumble** and **Controls** (your controller's buttons, sticks and motion, and the touch controls), and **High frame rate** or **Ultrawide** when the app was packed with that mod (Ultrawide also for a game whose own camera widens). A tap does what A does: a setting with two values flips, one with more opens its list, and a sideways swipe on a tile steps it. Between the two rows of tiles, **Customize** opens every other setting (the ones the presets set first, then **Other choices** and **Troubleshooting**), with ‹ and › to step a value, and ends with **Gate at start** and **Reset all settings**; **Cloud saves** opens the [cloud saves](#cloud-saves) folder. The ‹ at the top, a swipe from the panel's left edge or B goes back. The line at the foot of the panel says what the setting under your finger or the controller's outline does. The Mac keeps its settings window, with **Advanced settings**, for now. Once you have set a name or picture in your NX 18 Profile, they show at the top right of the panel, above the presets; tap them to open the NX 18 card.

At the end of **Customize** (on the Mac, below the settings), the footer gives the game's version and, under it, NX 18's own: its release and the build it was made from, as `NX 18 X2.0 · build 18be2887` (`dm/RELEASE` and the commit, stamped into the app as `DMRelease` and `DMCommit`; `log.txt`'s `build: commit` line names the same build). The Mac shows the same after the game's version in the banner.

On the iPhone and iPad a game controller works on the screen: the D-pad or left stick moves the outline, left and right change the outlined setting on a Customize row, A presses, B goes back a page (or to **Play**), L and R step through the presets, X goes back to **Balanced**, + starts the game, Y opens the guide and B closes the iCloud Drive folder picker. **Acknowledgements**, in **Customize** › **Other choices**, lists the code and art the app is built with and their licenses.

### The NX 18 card and Appearance

On the iPhone and iPad a tap on the **NX 18** mark above **Play** (or A with the controller's outline on it: up from **Play**) opens the NX 18 card: NX 18's release and build, the game's version, and **Appearance**: **Match device** (the default), **Light** or **Dark**. ‹ and › (or left and right with a controller, or a sideways swipe) step it, and the screen changes at once. It covers the settings panel and its pages, **About this game**, **Acknowledgements**, the first-start note and the in-game menu (a dimmer light set there, so it is never a flash of white over the game). The game's art side (its art, name, **Play**, **Guide** and **About**), **Vitals**, the touch controls and the game guide stay dark. It is kept per app and survives **Reset all settings**. The card closes with ✕, B, Escape or a tap outside. Its first line under the version says who built the app, fixed at build: "Built by Player 1 · build 482b7210" (the builder's Profile name on the build Mac), or "Build ID 7K4Q-92XD · build 482b7210" without one; the same stamp is in **About this game**'s footer and on the log's `build: built by` line.

Under **Appearance** is the **Profile**: a picture and a name (up to 10 letters, digits, spaces and `- ' . _`) that the games see as the player's account name and picture, in place of `Player` and the built-in picture. Tap the picture to choose one from Photos (no photo library permission is asked) and place it in the circle, or the name to type one. **Profile and NX 18 folder** turns it on or off for this game only (off: the games see `Player` again; nothing is deleted). With it on, **NX 18 folder** picks one folder in iCloud Drive (say `iCloud Drive › NX 18`) that keeps the Profile, and the Appearance choice, for every NX 18 game app that uses it, on every device; and **This game's saves** chooses whether this game's cloud saves go there (`<NX 18>/<title ID>/`) or in its own folder: the save is copied and checked before the folder changes, and the old copy stays. **This game's captures** chooses where its [screenshots](playing.md#screenshots) go: **Own folder** (the default, the app's `Captures` folder in the Files app) or **NX 18 folder** (`<NX 18>/<title ID>/Captures/`), where iCloud Drive brings them to your Mac and NX 18 Beam shows them on the game's page. Screenshots already taken stay where they are. Each iPhone or iPad game app asks for the folder once, and again if it is re-signed. The name and picture stay on the device and in your own iCloud Drive and never go in the log. On the Mac the Profile is shared by every NX 18 app (`~/Library/Application Support/nxnative/Profile`); a picture is taken from an image file's centre. [NX 18 Beam](beam.md) creates and changes it too, connects the NX 18 folder for the Mac, and puts the Profile into every iPhone or iPad game it installs: the app takes it on its first start, or when Beam's is newer, and a change made on the device since is kept. That copy is not the folder: the app still asks for the folder once.

### Adjust art

Key art is usually wider than the space the Gate gives it, so the Gate shows only part of it: the middle, at first. To show another part, open the NX 18 card and choose **Key art** › **Adjust**, or touch and hold the art. The settings dim and the art shows as it will look: drag it to move it, pinch to zoom in (up to 3 times), then **Done**. **Cancel** leaves it as it was, **Reset** goes back to the middle. With a controller: the left stick or D-pad moves it, L and R zoom, A is Done, B is Cancel and X is Reset. VoiceOver reads the art as **Key art framing**: swipe up or down to move it left or right, and its actions move it up or down, zoom and reset.

The choice is kept for that game app, and every layout uses it: landscape and portrait, iPad, the welcome and **About this game**. Each shape keeps the same part of the picture in view as far as the picture allows, and never shows an empty edge. The colours behind the settings still come from the whole picture. A game built by NX 18 Beam starts with the framing chosen there (Adjust Framing on the game's page); a framing you make in the game comes first. The [Mac settings window](#the-mac-settings-window) has the same: **Key art** on the NX 18 card, or right-click the banner › **Adjust Art…**; drag with the mouse or trackpad, the arrow keys move it, a trackpad's pinch zooms, Return is Done and Escape is Cancel.

### The welcome

On the first settings screen of each game app (after the first-start note) NX 18 offers **Connect to my NX 18 folder** (find a Profile and cloud saves made in another game app), **Create a profile** (a name and a picture, then the folder), or **Not now**. A game app that already has a Profile (the one NX 18 Beam put in it) offers **Keep my profile** in place of **Create a profile**. Any choice is final for that app; everything stays on the NX 18 card. It waits when the settings screen is skipped. `DM_WELCOME=0` skips it, `=1` shows it again.

### About this game

**About this game** is always on the hero. It has three parts: **About** (the game's description, publisher, release date, version, the add-ons the app was built with and its languages), **On NX 18** (what this app offers: 60 fps, MetalFX, Auto scaling, Rumble, Touch controls, Cloud saves, the guide and manual) and **Your play** (when you last played, cloud saves, and how much space the game, its saves and its caches take). Tap a part's name to jump there, or use L and R with a controller. The card at the end says the app is a personal build made from your own legally owned and acquired game and keys, gives NX 18's release and build, and opens **Acknowledgements**. Everything comes from the app and this device; nothing is fetched.

### The first-start note

Before a game app's first start NX 18 shows one line, "You built this app yourself, from your own legally owned and acquired game and keys. It's for your own use only; please don't share it.", and **I understand**. It shows once per app, also when the settings screen is skipped, and **Reset all settings** keeps the answer. `DM_TEST_ACK=1` (launch environment only) shows it again, `=0` skips it.

### Skip this screen next time

On the iPhone and iPad this is **Gate at start** turned off, at the end of **Customize** › **Other choices** (the same choice turned around). On, the game starts at once with your choices the next time the app opens. With [cloud saves](#cloud-saves) on, the screen still shows for a moment while it checks the save in iCloud Drive, as **Play** does: when there is nothing to ask, the game starts by itself; when both saves changed, or the one in iCloud Drive did not come, it asks there, by touch or controller. While it checks, **Play Without It** (or the controller's B, shown by the button as the controller labels it: A on an Xbox pad) goes on at once without the cloud's save; the questions name the controller's buttons the same way. In *Which save do you want to play?* the shoulder buttons choose (LB and RB on an Xbox pad, L1 and R1 on a PlayStation pad), not the triggers. If you open the guide, About this game, Acknowledgements or the folder picker while it checks, or choose the **Launcher** or **Guide** shortcut, the game does not start by itself: you stay on the screen, and **Play** checks again. If you switch to another app while it checks, the game does not start in the background: it starts when you come back to it (unless you come back through the **Launcher** or **Guide** shortcut, which keeps you on the screen). The same goes for **Play**: a check that ends while you are away starts the game when you return. To see the screen again, choose **Exit and return to Gate** in the [in-game menu](#in-game-menu) (it shows the Gate at the next start, once), or turn **Gate at start** back on there. Holding a button of a controller that is already connected while the app opens usually shows the screen too: the app watches for one for a moment (a third of a second) before it starts the game, but a controller that takes longer to wake up is missed, so the in-game menu is the sure way. `DM_LAUNCHER` in `Documents/env.txt` wins both ways: `0` skips the screen, any other value shows it, and the switch is then greyed out (the in-game menu's **Exit and return to Gate** still shows the screen once). `DM_LAUNCHER=0` skips the cloud-save check too (a developer's switch): `log.txt` says `the cloud save was not checked`, and the newer save wins. A game of several programs that hands over to another one starts it without the screen, whatever the switch says.

### Home screen shortcuts

On the iPhone and iPad, touching and holding the app's icon on the Home Screen offers three shortcuts, each for this one time: your choices, **Skip this screen next time** included, stay as they are.

- **Game** starts the game at once with your saved choices, without the settings screen, as **Play** would. With [cloud saves](#cloud-saves) on, the screen shows while the save in iCloud Drive is checked, as with **Skip this screen next time**, and the game starts by itself when there is nothing to ask.
- **Launcher** shows the settings screen, even with **Skip this screen next time** on.
- **Guide** shows the settings screen with the game's guide open, or its manual when the app has one instead, or **About this game** when it has neither. Closing it leaves you on the settings screen. An app with none of the three has no Guide shortcut.

On the settings screen, **Game** starts the game, **Launcher** closes the guide or About and stays, and **Guide** opens the guide, closing About or the iCloud Drive folder picker first. Once the game is running the app cannot go back to the settings screen without being closed and opened again, so **Game** just returns to the game, and **Launcher** and **Guide** open the [in-game menu](#in-game-menu) over it: its **Settings screen at start** brings the screen back at the next start, where the guide is. The guide does not open over a running game, as the in-game menu does not pause the game and the guide would add its memory beside the game's. `DM_LAUNCHER` in `Documents/env.txt` wins over a shortcut (`0` starts the game, any other value shows the screen, with the guide open for Guide), and a game of several programs handing over to another starts it without the screen, whatever the shortcut; `log.txt` says so on a line starting with `launcher: shortcut`.

## The Mac settings window

A Mac app ([A Mac app](development.md#a-mac-app)) shows its settings in a window before the game starts. They are the same settings as on the iPhone, with the same defaults, except **Console mode** for a Switch 2 game, which starts in Docked on the Mac. Below the banner sits the same **Gate** panel as on the iPhone (see above): the presets, then tiles for **Console mode**, **Game language** and **Display mode**, the **Customize** and **Cloud saves** pages, then **Game rumble** and **Switch 2 controllers**; **Customize** › **Controls** holds the [Controller](#controls) settings. Click a tile or row, or use the arrow keys (Return or Space presses, Escape goes back a page). The window follows **Appearance** on the NX 18 card (click the NX 18 mark on the banner): Match device follows System Settings › Appearance; the banner stays dark.

A banner across the top shows the game's art (the app icon, blurred, when the app has none) with the game's logo in place of its name when the app has one, as on the iPhone, a line with the version, whether it is a Switch 1 or Switch 2 game, when you last played and whether cloud saves are on, and the coral **Play** button. Beside it, when the app has them: **Game guide**, which opens the game's own guide in a window of its own, read from the app's files and never going to the internet, as on the iPhone, its pages fitted whole to the window with Back, L and R in the title bar (or its PDF manual when it has no guide), **Manual**, the PDF manual beside the guide, and **About this game**, its description, publisher and release date. Under the banner the **Battery**, **Balanced** and **Quality** presets work as on the iPhone ([Presets, the guide and a controller](#presets-the-guide-and-a-controller)). In a narrow window the buttons shorten their names, then show icons only. **Acknowledgements**, the last row of the settings and also in the app menu, lists the code and art the app is built with and their licenses.

Click **Play** (or press Return) to start the game. **Quit**, ⌘Q or closing the window ends the app without the game. The app remembers your choices for that game, and a game started without the window, from a front end or with the window turned off, uses them too ([Saved choices](frontends.md#saved-choices)). A setting fixed by an `env.txt` or by the program that started the app is shown greyed out.

Turn off **Gate at start** (Customize › Other choices) to start the game at once with your choices. Hold Option while the app opens to see the window again. `DM_LAUNCHER=0` in the app's `env.txt` (`~/Library/Application Support/nxnative/<title ID>/env.txt`) or in its environment, or opening it with `open <app> --args --no-launcher`, also skips the window; your choices still apply. `DM_SAVED_CHOICES=0` starts with the tested defaults instead.

### Display mode

**Window** or **Fullscreen**: how the game's window opens. ⌃⌘F or the green button changes it while you play. In an `env.txt`: `DM_FULLSCREEN=1` or `0`.

### Cloud saves folder

**Choose a folder…** picks the iCloud Drive folder the game's save is synced through, the one the iPhone or iPad app chose in its launcher's **Cloud saves**, or the game's own folder inside it, named after its title ID ([Cloud saves](#cloud-saves)); **Turn off** stops it. Off by default. macOS may ask once whether the app may open iCloud Drive; if the game log says `this app may not open iCloud Drive`, allow it in System Settings › Privacy & Security › Files and Folders. In an `env.txt`: `DM_SAVE_SYNC=<folder>`, or `DM_SAVE_SYNC=icloud` for iCloud Drive › nxnative Saves; the window then shows it fixed.

**The NX 18 folder.** With an NX 18 folder connected on the Mac (the NX 18 card, or NX 18 Beam's Settings › **Profile**), a Mac game whose saves have no folder of their own uses it, as the iPhone and iPad games do: its save is `<NX 18>/<title ID>/save.dmsync`, the same file the iPhone's **This game's saves** › **NX 18 folder** uses, so the save follows you. The **Cloud saves** door says **NX 18 folder**. On the NX 18 card, **This game's saves** switches between **NX 18 folder** and **Own folder**: the save is copied and checked before the folder changes, the old copy stays, and a different save already there is never replaced without asking (the replaced one is kept as a backup). A game that already had its own folder keeps it until you switch. The first time a game syncs through a folder on this Mac, it first waits for iCloud to bring the save your other devices put there (*Checking iCloud for this game's save…*; usually a moment, at most half a minute). If iCloud cannot be reached, or the save is still downloading, the game starts with your save on this Mac and sends nothing that time (*iCloud hasn't finished bringing this game's save from your other devices*), and the next start checks again; **Play Anyway** does the same without waiting. Later starts do not wait. Choosing a folder on the **Cloud saves** page while the saves are in the NX 18 folder makes it the game's own and moves the save there; **Turn off** stops cloud saves for the game (nothing is deleted). Turning off **Profile and NX 18 folder** for the game sends its saves back to its own folder, or makes the NX 18 folder its own. A `DM_SAVE_SYNC` in an `env.txt` or the launch still wins over all of this.

## Cloud saves

The iPhone, iPad and Mac apps of one game can share a save through iCloud Drive. Choose the same iCloud Drive folder on each: **Cloud saves** › **Choose a folder…** in the Mac settings window, and **Cloud saves** in the iPhone or iPad launcher (any folder, for instance one named **nxnative Saves**). Each game keeps one file there, `<title ID>/save.dmsync`, which holds the whole save.

When the game starts, it brings the save from iCloud Drive in if only that one changed since the last sync; a few seconds after the game saves, it sends its save if only this one changed, and while you play at most once every 3 minutes. It sends at once when you open the in-game menu, when you leave the game (on the iPhone and iPad the app switcher or the Home Screen, on the Mac another window or the Dock), and when the game quits; the Mac app also sends once the game has quit. Your save on the device is written in full each time the game saves, whatever iCloud Drive is doing. If you played on both without the save getting across in between, **Play** asks which save to keep: each with its date and size, since the newer one is not always the one with more progress (a new game saved a minute later is newer). The one you don't pick is kept, as below. The check runs also when you skip the screen: on the iPhone and iPad, **Skip this screen next time** and the **Game** shortcut show the screen while it checks, and the game starts by itself when there is nothing to ask; on the Mac, with the settings window off, it asks in an alert. With `DM_LAUNCHER=0`, the newer save wins (the iPhone's `log.txt` says `the cloud save was not checked`).

After you choose another folder, the next start treats it as a first sync: if the folder has no save of the game yet, this device's goes there at once; if it has one that differs, **Play** asks which to keep, as above (with `DM_LAUNCHER=0` the newer one wins), and the other is kept (below). The same start sends the save again if its file was removed from iCloud Drive. A game that has not synced since you updated the app is the exception: the first time, a save it finds in the new folder still comes in over its own unchanged one, which is kept (below).

A save that is replaced, on the device or in iCloud Drive, is kept first, beside the save in a folder named after it with `-backups` (on the iPhone `save-backups` in the Files app, under the app's name; on the Mac `~/Library/Application Support/nxnative/<title ID>/save-backups`): `<date> local` holds this device's save, `<date> cloud` the one that was in iCloud Drive. The newest 10 of each kind stay, and older ones are removed; other folders you put there are left alone.

iCloud Drive takes a moment to carry a file from one device to the other. Quit the game on one device and give it a few seconds before you start it on the other. **Play** waits for the save in iCloud Drive to download, with **Play Without It** to go on at once; without a connection, or when it has not come in a minute, it says so and offers this device's save or another try. The game then plays on with the save it has and sends it later. If the save in iCloud Drive changed meanwhile, the game sends nothing that session, and the next start decides between the two as above. The game log says what came in and what went out (lines starting with `save sync:`).

## In-game menu

On the iPhone and iPad the menu button at the top centre of the touch controls (a ring with eight rays, cyan blending into coral) opens a menu while the game runs; it stays when a controller hides the other controls. The button is hidden while you play: **double-tap** anywhere except on a button, the D-pad or the left stick to show it. It fades out again after 5 seconds if you don't touch it, and stays while its menu is open. It also shows when the game starts, until 5 seconds after its first picture (and after the **Preparing shaders** or **Preparing pipelines** screen of a first start); it stays while VoiceOver or Switch Control is on (turning either on shows it), and while the game shows an offline web page. The menu is the Gate's panel over the game: a glass rim around a solid fill (solid under Reduce Transparency, Increase Contrast, Low Power Mode or heat), with its header *Menu · Game Title · Saved 2 min ago* and the compact Vitals line, and the game keeps running behind it. In landscape its first page has two parts side by side. On the left, the **presets** (**Battery Saver**, **Balanced**, **Quality**, **Custom**) as on the [Gate](#presets-the-guide-and-a-controller): a chip changes the preset at once, and *Frame rate and resolution change at next start* under them says which part waits. Upscaling, Sharpening and Anti-aliasing change on the next frame; the frame rate, dynamic resolution and render scale apply when the game starts again, and the line then reads *At next start: 30 fps* until it does. A short toast says what changed, with **Undo** for 5 seconds. A preset's settings change by hand in **Custom** only, as on the Gate. The choice is saved at once, so the Gate shows it next time. On the right, the quick tiles that take effect at once: **Picture** (greyed at Stretch while [Ultrawide](#high-frame-rate-and-ultrawide) stretches the picture), **Console mode**, **Vitals**, **Game rumble**, **Controls** and **Controller layout** (**2D**, **3D**, and **Tap**, no controls and every touch to the game, in handheld mode); then the doors **Customize** (Upscaling, Sharpening, Anti-aliasing and the other live settings, such as **Low Power Mode at 30 fps** and [Frame generation](#frame-generation) with what it is doing right now), **Cheats** ([Playing](playing.md#cheats), when the app has a cheats folder) and **More** (**Take Screenshot**, see [Screenshots](playing.md#screenshots); **Exit and return to Gate**, which asks *Exit the game?* first (**Keep Playing** has the focus; **B** goes back) and, after **Exit to Gate**, ends the game the way a game of several programs ends to start the next one, so its saving finishes: progress since the game's last save is lost. iOS cannot start the app again by itself, so the Gate shows the next time you open it, once, even with [Skip this screen next time](#skip-this-screen-next-time) or the Game shortcut. With notifications already allowed for the app, a *Tap to return to the Gate* notification opens it; otherwise a line asks you to open the app again. **Gate at start** itself stays on the Gate, at the end of Customize; and **Share log**, which sends `log.txt` and the previous run's `log.prev.txt` in one share sheet). In portrait and at the largest text sizes it is one column across the bottom. **Controls** is the Gate's [Controls](#controls) page: the **Controller** group (**Button layout**, **Swap sticks**, **Invert camera**, **Stick dead zone**, **Motion controls** and **Motion sensitivity**, each applied at once) and the **Touch controls** group (**Touch control size**, **Touch control opacity**, **Touch feedback** where the device has haptics, and [Edit layout](#edit-layout), which closes the menu and opens the touch layout editor over the paused game); its tile reads *Switch layout* or *Customized*. The menu reads the controller as it is, so a Controller choice never changes its own buttons. A tap on a switch tile turns it on or off, a choice opens its options, the current one ticked; a door opens its page, and **‹**, a swipe from the panel's left edge or **B** goes back. Tap outside the panel, the menu button or the **×**, or swipe the panel toward the edge it came from, to close it. With a controller, its **Home** button opens and closes the menu, the D-pad or the left stick moves the ring, **A** picks, **B** goes back a page or closes, **+** closes, **L** and **R** step the presets and **X** undoes a preset change; the strip at the foot shows the focused item's note and the buttons (at the largest text sizes, fewer of them and then their glyphs alone, so none wraps). While the menu is open the game gets nothing from the controllers, and a button you hold to close it reaches the game only once you let go. When the game asks which controllers to use, the menu closes so its prompt has the controllers. The panel follows the Appearance choice on the NX 18 card (a dimmer light look, so it never flashes white over a dark game) and the system text size, works with VoiceOver (the escape gesture goes back or closes) and uses the UI font when the app has one ([UI font](development.md#ui-font)). `DM_GAME_MENU=system` in `Documents/env.txt` shows the system's menu instead, with the same rows, as before; it keeps one text size whatever the system text size and takes no controller. A change is remembered as on the settings screen, which shows it at the next start; a setting `Documents/env.txt` fixes is shown, not changed. A setting that does nothing at the moment says why under its name, from what the game is doing right now: **Upscaling** greys out MetalFX as soon as you pick Stretch under **Picture** where it changes the picture's shape (*Not with Stretch: pick Fit or Fill*, also under a MetalFX chosen before), and gives it back when you pick Fit or Fill; it says *Not upscaling: picture is stretched* when MetalFX is chosen but the picture is stretched (Ultrawide, unless the game shows a picture smaller than its frame), or *Not upscaling: picture isn't shown larger* when it is shown at the size the game renders it or smaller (in portrait on an iPhone, or on a TV at 1080p), and leaves out the settings screen's Ultrawide hint while MetalFX upscales; **Sharpening** says it is off while MetalFX upscales; **Picture** says Fill and Stretch apply in landscape only, or that the TV shows the whole picture; **Console mode** that a TV holds it at Docked; the touch control rows on the **Controls** page that a controller (or the Tap layout) hides the controls; **Motion controls** that motion turned on waits for the next start in a game that started with it off. Such a row stays selectable, as your choice can apply again a moment later. A row greyed out cannot be changed while the reason holds (Picture under Ultrawide), nor can a greyed option be picked (MetalFX under Stretch). Either way your choice is kept. The other settings need the game to start again, so they are only on the settings screen: close the app fully and open it again.

Console mode changes as on a Switch put in or taken out of its dock. While a TV shows the game it stays **Docked**, and the mode you pick applies when the TV is disconnected. **Docked** removes the Tap layout, as a docked Switch reads no touch screen.

### In-game menu on the Mac

A Mac game app has the same menu over the game window, whether it was opened from Finder or started from Beam: press the controller's **Home** button briefly (holding it for 2 seconds still asks to quit), press **Escape**, or choose **Game Menu…** (⌘,) in the app menu. It is the same panel, sized to the window: the presets, then the tiles **Console mode**, **Display mode** (Window or Fullscreen, switched at once) and **Game rumble**, and the doors **Customize** (**Controls**, the [Controller](#controls) settings applied at once, then Upscaling, Sharpening, Anti-aliasing, [Frame generation](#frame-generation)), **Cheats** and **More** (**Take Screenshot**; **Exit and return to Gate**, asked first as on the iPhone, which quits the game as **Quit** does and opens the app again at its settings window, or, for a game started from Beam, reads **Exit and return to Beam** and brings Beam to the front; **Show log**, the log in Finder for a bug report; and **Quit**). The game keeps running and gets no input while it is up. With a controller it works as on the iPhone (the D-pad or left stick, **A**, **B**, **+**, **L** / **R** for the presets, **X** to undo); with the keyboard the arrow keys or WASD move, **Return**, **Space** or **J** pick, **Escape**, **Delete** or **K** go back and close, **Q** / **E** step the presets and **U** undoes; the mouse clicks rows, and a click beside the panel closes it. VoiceOver reads it. A change is saved as in the settings window, which shows it next time (and so does Beam); the other settings wait for the next start.

## TV

Connect a TV or monitor by cable, or start Screen Mirroring to an Apple TV or AirPlay TV. The game fills it in 16:9 at up to 1080p and switches to **Docked**; the iPhone or iPad keeps the controls. Connected at the Gate, the TV shows the Gate in 16:9 too, following the phone's page and focus ([On a TV](playing.md#on-a-tv)). Disconnect to bring the game back to the device in its earlier mode. AirPlay adds some delay; a cable has almost none.

## Settings in a file

A line like `DM_PRESENT_SNAP=0` in `Documents/env.txt` (in the Files app, under the app's name) sets a setting from the file: the settings screen shows it greyed out, and the file wins over your choice and the game's default. Fully close and reopen the app after editing the file. The variables:

| Setting | Variable | Values |
|---|---|---|
| Frame rate (games whose speed the app controls) | `DM_FPS_TARGET` | `30`, `60`, `120` (Mac, games with `fps_max 120`) |
| Frame rate (games that keep their own pace, such as Persona 5 Royal) | `DM_PRESENT_INTERVAL` | `game` 30 fps, the game's own interval; `display` 60 fps, a new frame on every refresh |
| High frame rate | `DM_MOD_FPS` | `1`, `0` |
| Ultrawide (iPhone) | `DM_MOD_ULTRAWIDE` | `1`, `0` |
| Render scale | `DM_RENDER_SCALE` | `0.5` to `1.0` (Hades II: to `3.0`) |
| Console mode | `DM_OPMODE` | `1` docked, `0` handheld |
| Game language | `DM_LANG` | a language code, such as `ja` |
| Display mode (Mac) | `DM_FULLSCREEN` | `1` fullscreen, `0` a window |
| Cloud saves folder (Mac) | `DM_SAVE_SYNC` | a folder; `icloud`: iCloud Drive › nxnative Saves; `0`: off |
| Picture (iPhone and iPad) | `DM_PICTURE_FIT` | `fit` 16:9 with black bars, `fill` covers the screen, cropped, `stretch` covers the screen, stretched |
| Picture shape | `DM_SCREEN_ASPECT` | `auto` the app window's own shape where it is taller than 16:9 (iPad 4:3, iPhone Duo 1.43:1), else 16:9 (iOS only); `1.43` the iPhone Duo's shape, `0` 16:9 |
| Vitals | `DM_SHOW_FPS` | `1`, `0` (`2` from `Documents/env.txt`: Detailed) |
| Button layout | `DM_PAD_LAYOUT` | `switch` (default, by place), `printed` |
| Swap sticks | `DM_STICK_SWAP` | `1`, `0` |
| Invert camera | `DM_STICK_INVERT` | `ry` the camera's up and down, `none`; from the file also any of `lx,ly,rx,ry` |
| Stick dead zone | `DM_STICK_DEAD` | `0` Off, `0.08` Small, `0.15` Large (`0` to `0.5`) |
| Motion controls | `DM_MOTION` | `1`, `0` |
| Motion sensitivity | `DM_MOTION_SCALE` | `1` 100 %, `0.5` to `2` (`0.25` to `4` from the file) |
| Touch control size | `DM_TOUCH_SIZE` | `1` Large, `0.85` Medium, `0.7` Small (`0.5` to `1`) |
| Touch control opacity | `DM_TOUCH_OPACITY` | `1` Normal, `0.4` Faint, `0.7` Light, `1.5` Strong (`0.1` to `2`) |
| Touch feedback | `DM_TOUCH_HAPTICS` | `1`, `0` |
| Game rumble | `DM_RUMBLE` | `1`, `0` |
| Rumble strength | `DM_RUMBLE_GAIN` | `0` to `3` |
| Rumble cutoff | `DM_RUMBLE_MIN` | `0` to `0.9` |
| Press a button to join | `DM_PAD_PRESS_TO_JOIN` | `1`, `0` |
| Upscaling | `DM_PRESENT_UPSCALE` | `off`, `metalfx` |
| Sharpening | `DM_PRESENT_SHARPEN` | `0` Off, `1` Low, `2` Medium, `3` High (default: the game's `present_sharpen`, Off without it) |
| Anti-aliasing | `DM_POST_AA` | `off`, `edge`, `edge-sharp` (default: the game's `post_aa`, Off without it); `ab` with `DM_AB` alternates `off` and `edge` for a measurement |
| Game's upscaler | `DM_UPSCALER` | `metalfx` (default), `game`; `ab` with `DM_AB` alternates both |
| HDR & Display P3 | `DM_AUTO_HDR` | `0` / `off` Off (default), `2` / `neural` Neural, `1` / `curve` Curve |
| Spatial Audio | `DM_SPATIAL_AUDIO` | `auto` Automatic (default), `fixed` Fixed, `tracked` Head Tracked, `off` / `0` Off |
| Frame buffering | `DM_PRESENT_SNAP` | `1`, `0` |
| Pipeline prebuild | `DM_PSO_PREBUILD` | `1`, `0` |
| Encode thread | `DM_NVN_ENC_THREAD` | `1`, `0` |
| Hold frames when late | `DM_FPS_HOLD` | `on`, `off` |
| Low Power Mode at 30 fps (iPhone and iPad) | `DM_LOW_POWER_CAP` | `1`, `0` (default) |
| Performance HUD | `DM_METAL_HUD` | `1`, `0` |

`DM_LAUNCHER=0` skips the settings screen; the choices you saved there still apply. `DM_SAVED_CHOICES=0` starts with the tested defaults and keeps your saved choices for later. How the settings are listed for each game: [dm/games/settings.tsv](../dm/games/settings.tsv).

### Switch 2 mode (experimental)

Some Switch 1 games ask the console whether it is a Switch 2. The app answers as a Switch 1. `DM_SW2_MODE=1` in `Documents/env.txt` (or a Mac app's `env.txt`) answers as a Switch 2 instead. It is off by default and experimental: the game may then use parts of the Switch 2 the app does not have, and stop or misbehave.

It does not turn a game into its Nintendo Switch 2 Edition. An Edition is a separate program in the game's files (program 1, an ID starting `04` and ending `1`), which NX 18 does not build yet; the Switch 1 program keeps its own graphics and resolution whatever the answer. Super Mario Bros. Wonder, for example, uses the answer only to offer the upgrade on its title screen when the upgrade pack is missing; with the pack present it plays exactly as on a Switch 1 (tested on an iPhone 18 Pro Max, 2026-11-14: 720p handheld, 1080p docked). `log.txt` says `pl::IsRunningOnOunce: yes, a Switch 2` when the game asks with it on. Remove the line, or set `DM_SW2_MODE=0`, to go back. It is not the setting for Switch 2 controllers on the Mac (`DM_SW2`, [Switch 2 controllers](#switch-2-controllers)).
