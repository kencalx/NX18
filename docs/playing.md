# Playing

New to NX 18? [Getting started](getting-started.md) takes you from a new Mac and iPhone to playing, one step at a time. How to build a game from your legally owned and acquired game files and install it, in more detail: [Building](building.md).

- **Settings:** a screen before the game starts sets frame rate, resolution, docked or handheld mode, language, rumble and more. Tap **Play**; your choices are remembered. What each one does: [Settings](settings.md).
- **Saves and logs** are in the Files app, under the game's name: `save/` and `log.txt` (the previous run is `log.prev.txt`). When something goes wrong, report it in NX 18's [Issues](https://github.com/kencalx/NX18/issues) with the log attached: the in-game menu › **Share log** sends `log.txt` and `log.prev.txt` in one share sheet. Logs never contain keys or game files. Never attach game files, keys or anything extracted from a game ([Reporting a problem](../README.md#reporting-a-problem)). A `glslc_play/` folder there holds shaders the game made while you played that your build does not have (things drawn without them are missing): copy it into the folder of the game's NSPs, and the next build adds them ([development.md](development.md)).
- **The game closes in busy scenes** (on an iPhone or iPad, with no crash message): check that it has the Increased Memory Limit. How to get it with each sideloading tool, and how to check it in the log: [Increased Memory Limit](../README.md#increased-memory-limit).
- **Reinstalling:** some sideloading tools give a reinstalled app a new data folder. Copy `save/` and `pso_user.tsv` over from the old one to keep your progress.


New to NX 18? The [NX 18 Manual](manual/NX18-Manual.pdf) covers the basics in 13 pages, like a console's booklet. It's also on the NX 18 card in the Gate and in Beam's Help menu.
## Touch controls

The button with eight rays at the top centre (cyan and coral) opens the in-game menu (double-tap off the controls to show it; it hides again after 5 seconds; a controller's **Home** button opens it too, and so does holding **−** and **+** together for half a second, on any controller, for pads whose Home button iOS keeps for Control Center): **Controller layout** switches between **2D** and **3D** (and **Tap**, every touch to the game, in handheld mode), and the settings that take effect at once are there too, such as **Picture**, **Console mode** and **Game rumble** ([In-game menu](settings.md#in-game-menu)). The app remembers your choices. Wonder, Engage, Dread, 13 Sentinels, Link's Awakening, Ace Attorney Investigations Collection, Unicorn Overlord, Rhythm Heaven Groove, Octopath Traveler 0, Pokémon Legends: Z-A, Cuphead, Absolum, Blasphemous 2, Brain Memory Training Academy, The Great Ace Attorney Chronicles, STEINS;GATE RE:BOOT, Big Brain Academy: Brain vs. Brain, Patrick's Parabox, Celeste, Raging Loop and Mario vs. Donkey Kong start in 2D, the other games in 3D (STEINS;GATE RE:BOOT's quick save is R3, in the 3D layout).

In 3D, the right stick (the camera in most games) is not drawn: swipe on the right third of the screen, starting anywhere off the buttons. In Super Mario Galaxy and Super Mario Galaxy 2, other touches outside the controls move the pointer; in Captain Toad: Treasure Tracker they touch the game's screen (touch blocks, stun enemies), and in Big Brain Academy: Brain vs. Brain too (its menus and activities).

A connected game controller hides the touch controls, all but the menu button, and keeps every button.

**Touch control size** (Large, Medium, Small) and **Touch control opacity** (Faint, Light, Normal, Strong), on the settings screen's **Controls** page and in the in-game menu (› **Controls**, with **Touch feedback**), make the controls smaller or more see-through, at once ([Settings](settings.md#touch-control-size)).

### Your own touch layout

**Edit layout**, under **Touch controls** on the Gate's **Controls** page and in the in-game menu › **Controls**, opens the touch layout editor, with the game paused behind it. Drag a control to move it, pinch it or drag a corner to resize it, hide the ones you never use, and **Undo** or **Reset** to the game's own layout. **Add button** makes a combo button that presses several buttons at once, such as **L + R**, held while you touch it, toggled on and off, or as **Turbo** (Slow, Normal or Fast). The menu button stays where it is. A controller's B closes the editor, as Done, on the Gate and over the game; the game does not get that press, nor any other while the editor is up. 2D, 3D and Tap each keep a layout of their own, and an iPad keeps its own; with the NX 18 folder connected, your other devices get it too ([Edit layout](settings.md#edit-layout)).

In portrait (an iPad, an iPhone Duo's inner screen) the picture sits above the controls; so it does on a Duo half folded, the picture on the upper half. An iPad game also runs in a window of any size (Stage Manager).

## Controllers

Most controllers work as they are: the face buttons go by place, as on a Switch controller (the right button is A, the bottom one B), so the game's prompts point at the right button. The **Controls** page (the Gate's **Controls** tile on the iPhone and iPad, **Customize** › **Controls** on the Mac, and **Controls** in the in-game menu) changes the rest for each game: **Button layout** (Switch, or As printed to follow the letters on an Xbox pad), **Swap sticks**, **Invert camera**, a **Stick dead zone** for a stick that drifts, and **Motion controls** with its sensitivity ([Settings](settings.md#controls)). **Use for all my games** at the foot of the page makes them what every game starts with, except where you chose otherwise in a game ([Settings](settings.md#use-for-all-my-games)).

### Remapping buttons

To put any button on any other, use the system's own controller settings, which remap a controller for one app, so for one game:

- **iPhone and iPad:** Settings › General › Game Controller, choose the controller, then its controls, and **Add App** for the game. Each NX 18 game is an app of its own, so each game can have its own remap.
- **Mac:** System Settings › Game Controllers, choose the controller. Whether a per-app remap there reaches the game is not checked yet; a remap for every app does.

The game gets the remapped buttons, and the Gate's **Controls** page says *This controller is customized in Settings.* NX 18's own **Button layout**, **Swap sticks** and the others apply on top of the system's remap. The menus (the Gate and the in-game menu) keep reading the controller's own buttons, so a remap can never lock you out of them.

## On a TV

Connect a TV or monitor by cable, or start Screen Mirroring to an Apple TV or AirPlay TV, from the Gate or while you play. The Gate shows on the TV in 16:9, laid out for the TV as a console's home screen is, not the phone's wider screen squeezed onto it; the iPhone or iPad keeps its own touch Gate. Both show the same page and the same focus ring: a controller moves them together, and so does a tap on the phone. What opens over the Gate on the phone (the game guide or manual, **About this game**, a question, a folder picker, **Edit layout**) stays on the phone, and the TV shows the Gate dimmed with a short line saying where it is. Press **Play** and the game fills the TV in 16:9 at up to 1080p, switched to **Docked**, while the phone becomes the controls ([TV](settings.md#tv)). Disconnect at any time: the Gate stays on the phone as it was, and a running game comes back to the device in its earlier mode. Nothing is drawn for the TV while none is connected, and there is no setting for any of this.

### Best big screen setup

<img src="images/nx18/tv-setup-best.svg" alt="Best big screen setup: the iPhone or iPad on a clip-on cooler connects by one USB-C cable to the dock's computer (IN) port; the dock sends HDMI to the TV, powers the cooler from a USB port, takes a wired controller on another USB port (or use Bluetooth), and is powered by its own adapter, which also charges the phone." width="100%">

The smoothest way to play on a TV or monitor is a **Thunderbolt or USB-C dock** with HDMI out and its own power adapter:

1. **One USB-C cable from the phone to the dock's computer port** (often marked **IN**, or with a laptop icon). That one cable carries the picture, the controllers and the charge.
2. **HDMI from the dock to the TV.** The game switches to **Docked** and fills the TV in 16:9 at up to 1080p.
3. **A clip-on phone cooler, powered from one of the dock's USB ports.** A cool phone holds its clocks, so Dynamic Fit has no reason to step the frame rate down, even in long sessions.
4. **A controller,** wired into another of the dock's USB ports for the lowest latency, or paired over Bluetooth.
5. **The dock's own power adapter,** which also keeps the phone charged while you play.

Without a dock, a USB-C to HDMI adapter works too.

### AirPlay setup

<img src="images/nx18/airplay-setup.svg" alt="AirPlay setup: the iPhone or iPad sends the picture over Wi-Fi to an Apple TV or AirPlay TV, and the controller pairs with the iPhone or iPad over Bluetooth. AirPlay adds wireless latency." width="100%">

No cables to the TV:

1. **Pair your controller** with the iPhone or iPad over Bluetooth.
2. **Start Screen Mirroring** from Control Center and pick your Apple TV or AirPlay TV, from the Gate or while you play. The Gate and the game draw in 16:9 on the TV.
3. **Keep the phone plugged in** for long sessions.

AirPlay sends the picture over Wi-Fi, which adds wireless latency between the game and the TV; how much depends on your network and TV. It suits slower-paced games best. For the most responsive play, use the [best big screen setup](#best-big-screen-setup) with HDMI.

## Cheats

Put an Atmosphère cheat file for the game in the Files app, under the app's name, in the `cheats` folder: named after the game's build ID (`0123456789ABCDEF.txt`), or a Switch SD card's `atmosphere/contents/<title ID>/cheats/` folder. Then open the in-game menu (the button with eight rays at the top centre) › **Cheats** › **Reload cheats**. The same submenu shows the build ID the game looks for, turns each cheat on or off (remembered for the next start) and turns all of them off at once (**Cheats on**). Cheats that rewrite the game's code cannot run on an iPhone or iPad, whose app code is signed; the submenu shows them greyed out with the reason. Pack such patches into the app instead (below). A cheat file packed from the game's mods folder comes back at the next start if you delete it: to stop its cheats, turn off **Cheats on** in the submenu, or set `DM_CHEATS=` (nothing after the `=`, every cheat off) in `Documents/env.txt`.

## Manual & documents

Open the in-game menu › **Manual & documents** to read while you play: the game's manual, its own guide, and your own guides and maps (PDF, pictures, text or Markdown, web pages) for that game. The row is there when the game has a manual or a guide, or when you have documents for it: the ones Beam's **Send My Files** put on the device, and, with **Keep My files in the NX 18 folder** on in Beam, the ones in the game's **Documents** folder in the NX 18 folder ([Beam](beam.md)). The manual shows once, as **Manual**: Beam's copy of it among your files is left out when it's the same file as the one in the app (an app built before it had the manual shows the copy instead). A document still in iCloud downloads when you open it. The game keeps running behind the page and gets no input until you close it.

With a controller: the D-pad or left stick scrolls (a zoomed picture moves), **L** / **R** and left / right turn a PDF's pages, **X** / **Y** zoom in and out, **A** fits the page again, **ZL** / **ZR** go to the previous or next document, **B** goes back to the list, **+** or **Home** closes the menu. In the game's guide its own buttons work as before play, and **B** goes back a page first. On an iPhone or iPad, pinch to zoom and double-tap to fit; on a Mac, use the mouse or trackpad, **Escape** goes back, **-** zooms out (**U** zooms in) and **[** / **]** go to the previous or next document. Before play, the settings screen's **Game guide** (or **Manual**) button shows your documents too, under **My files**; on the Mac they are on the **Manual** button.

Only use guides, maps and manuals for games you legally own and acquired.

## Mods and patches

A folder named `mods` beside the game's NSPs gives the build two things: cheat files (folders named `cheats`), packed into the app, which copies them into its `cheats` folder at each start when that folder does not have them (a file already there is kept); and a frame-rate or ultrawide mod (code patches, `.ips`, `.ips32` or `.pchtxt` for the version you pack), named so by its folder (`60FPS`, `Ultrawide`, `21.9`), which is never written in for good: the launcher's [High frame rate and Ultrawide](settings.md#high-frame-rate-and-ultrawide) turn it on and off. Other code patches and replacement game files (folders named `romfs`) are left out, each with a line in the build's console. Copy them in as Atmosphère lays them out, or your Switch SD card's whole `atmosphere` folder: only this game's are used. Rename a mod's folder to start with `-` to leave it out. `--mods <folder>` names another folder, `--no-mods` packs without them; the build's console lists what it took ([the packing script](development.md#the-packing-script-in-detail)). A patch made for emulators alone, which puts code of its own past the game's code and data (a code cave) or jumps out of the game's code, would end the game on an iPhone, whose app runs only signed code: the build leaves that patch out whole (one `@enabled` block of a `.pchtxt`, or one `.ips` file; of a block that holds the cave and the jump into it beside other changes, only those two) and names it in a red line, and the mod's other patches go in.

## Screenshots

Press a controller's **Capture** button (Share on a non-Nintendo pad, or the screenshot button of a phone-clip controller), or open the in-game menu › **More** › **Take Screenshot**. NX 18 saves the game's own picture at the size it fills on the screen, without the touch controls, Vitals or menus. A small *Screenshot saved* notice shows at the top left for two seconds, and VoiceOver reads it.

- **On the iPhone and iPad** the screenshot goes in the app's `Captures` folder, which you can see in the Files app under the app's name. With **This game's captures** set to **NX 18 folder** on the NX 18 card ([Profile and NX 18 folder](settings.md)), it goes to `<NX 18 folder>/<title ID>/Captures/` in iCloud Drive instead, and the notice says so; if the folder can't be reached, it stays in the app's folder.
- **On the Mac** it goes in `~/Library/Application Support/nxnative/<title ID>/Captures`. The app menu also has **Take Screenshot** (⇧⌘S).

Each file is named by the date and time it was taken (`2026-11-25 21.04.17.heic`). Screenshots are HEIC pictures: they look the same as a PNG on the screen (near-lossless) at a fifth to a twentieth of the size, and they open in Photos, Files, Preview and Beam. Older screenshots stay as `.png` and still show everywhere; nothing converts them. For PNG files again, set `DM_CAPTURE_FORMAT=png` in `Documents/env.txt`. The game never sees the Capture button, as on a Switch. Some controllers' Share button stays with iOS whatever NX 18 asks (the GameSir G8+ does): iOS then takes its own screenshot to Photos. With **Save screenshots to Captures** on (in the settings and the in-game menu; on by default), every screenshot iOS takes during play, with a controller or the side and volume buttons, also saves NX 18's clean picture to `Captures`. `log.txt` names the button it uses for each controller (`capture button: ...`). The system's own screenshots (side button and volume up) still work as before and go to Photos, with everything on the screen.

### Recordings (iPhone and iPad)

Hold a controller's **Capture** button for half a second, or open the in-game menu › **More** › **Start Recording**. iOS shows its screen recording sheet once to confirm, then NX 18 records the game and its sound (never the microphone) until you hold Capture again or choose **Stop Recording** (the row shows how long it has run). Nothing is drawn over the game while it records; iOS shows its own recording indicator. Leaving the app stops the recording and saves it. A recording is an HEVC `.mov` in the same `Captures` folder as screenshots, or the NX 18 folder with **This game's captures** set to it: about 75 MB a minute. A controller whose Share button iOS keeps for itself (the GameSir G8+) records from the menu.

## Frame generation

A game that runs at 30 fps can show 60 pictures a second: turn on **Frame generation** on the Gate (Customize › Other choices) or in the in-game menu (Customize). Between every two pictures of the game it shows one it works out from them, so motion looks smoother; the game itself still runs at 30. It adds a little input delay and uses more battery, and it pauses by itself when the phone is warm, in Low Power Mode and in Battery Saver. It has not been checked on most games yet, and fast camera turns can leave ghosts (doubled edges, a smear at the screen's side) in a game that reports no movement of its own: the row says so under its name. It is there in Switch 2 games only: a Switch 1 game gives it no movement to work from, so the row is not shown. If you see ghosts, turn it off in the in-game menu; that takes a second. The menu also says what it is doing right now (*On: 60 pictures a second*, *Waiting: the game is at 60 fps*, *Paused: the phone is warm*). More: [Frame generation](settings.md#frame-generation).

## Rumble

Game vibration uses the iPhone's haptic engine or a compatible connected controller. Controllers with separate left/right haptic outputs keep those effects separate. The settings screen's **Game rumble** and **Rumble strength** control it independently of **Touch feedback**. Phone rumble approximates the Switch's effects; physical feel and controller compatibility still need device testing.

## Motion (gyro)

A controller that supplies gyro data through Apple's controller support (DualSense, DualShock 4) drives the game's motion controls, on the Mac and the iPhone: aiming and tilt puzzles in games that read the controller's motion, such as Breath of the Wild with its Motion Controls option on. A controller without one (Backbone One, Razer Kishi and other controllers the phone mounts in) uses the iPhone's own gyro, as a Switch in handheld. Motion follows the controller in docked mode (the default for Switch 1 games; Switch 2 games start in handheld on the iPhone and iPad).

**Motion controls** and **Motion sensitivity** on the **Controls** page ([Settings](settings.md#motion-controls)) turn motion off or make it more or less sensitive, also from the in-game menu. `DM_PHONE_MOTION=0` in `Documents/env.txt` stops the phone's gyro, `DM_MOTION=0` all motion. If motion misbehaves, pack with `--no-motion` (`MOTION = False` in Spyder) for an app without it; `DM_MOTION=1` in `Documents/env.txt` turns it back on.

Joy-Con 2 and Pro Controller 2 gyro come over Bluetooth LE ([Switch 2 controllers](#switch-2-controllers-mac)). Switch Pro Controller gyro on the Mac still needs the HID support being developed in [PR #296](https://github.com/seedds/nxnative/pull/296).

**Shaking.** Shake the iPhone to shake the controller, in games that read its motion: Super Mario Odyssey's motion moves (such as the cap throw on a shake) need it, and Odyssey only takes them in its default docked mode. A light bump does not count; a sharp flick of the phone does.

**Controllers without a gyro (Mac).** In the game window, choose **Controls → Right Stick Motion** or press **⌘⇧G**. With the mode on, player 1's right stick turns the virtual controller. A small push turns it slowly, a full push can flip a maze over, and releasing the stick holds the angle. Turn the mode off to use the right stick for the camera again. The mode is off at launch unless `DM_STICK_MOTION=1` is set.

## Game language

English by default. Pick another when packing with `--language` (`-l`), by code or by name: `-l ja`, `-l zh-Hans`, `-l French` (`LANGUAGE` in Spyder). It must be one the game has; the script prints the game's languages and stops on one it lacks. To change it without rebuilding, pick another on the settings screen.

## Settings in a file

Lines like `DM_OPMODE=0` (handheld mode: lower resolution, higher frame rate) in `Documents/env.txt` win over the settings screen, which then shows them greyed out ([the full list](settings.md#settings-in-a-file)). `DM_FPS_TARGET=30` keeps Breath of the Wild, Tears of the Kingdom, Octopath Traveler 0 and Octopath Traveler II at their original 30 fps, which saves battery; `DM_PRESENT_INTERVAL=game` does the same for Monster Train 2. `DM_SHOW_FPS=1` shows the frame rate at the top left (`--show-fps` when packing turns it on from the start). `DM_LAUNCHER=0` skips the settings screen. Touching and holding the app's icon offers **Game** (start at once), **Launcher** (the settings screen) and **Guide** (the game's guide) for one start ([Home screen shortcuts](settings.md#home-screen-shortcuts)).

## On the Mac

A Mac app shows the game's settings in a window before the game starts ([The Mac settings window](settings.md#the-mac-settings-window)). Its `env.txt` is `~/Library/Application Support/nxnative/<title ID>/env.txt`, and its log is `~/Library/Logs/nxnative/<title ID>.log`. To report a problem, `python3 scripts/bug_report.py <title ID>` collects the logs, versions and settings into one file to attach to an [issue](https://github.com/kencalx/NX18/issues); it replaces your home folder with `~`. [NX2Apple](https://github.com/LNPANDY/NX2Apple)'s library can also start it with the settings you pick there.

A controller macOS pairs but Apple's controller support does not list, such as an 8BitDo in its own mode (Ultimate 2C Wireless over Bluetooth), is read as a raw HID gamepad, with full analog sticks: it becomes a player at its first button press (a device that only declares a gamepad, such as a keyboard receiver, never presses one and so takes no player), and the log says `controller '<name>' (HID) connected: press a button to play`, then `a button pressed: player N`. The press that joins also reaches the game. A pad Apple's support says it will list gets two seconds to appear there first, so it is never read twice (an Xbox, PlayStation or Nintendo controller is always left to Apple's support); if it never appears, it is read as HID after that wait, and the log says so. Its buttons follow 8BitDo's numbering by default; another maker's pad may number them differently, and the log then says so. `DM_HID_MAP=A=1,B=2,X=4,Y=5` in `env.txt` moves them (here: the printed letters instead of the positions), `DM_HID_LOG=1` logs the number of each button pressed, and `DM_HID_PADS=0` turns this off.

Two identical controllers that Apple's controller support lists as one, such as two Pro Controllers over USB, are each a player of their own: after 3 seconds the log says `GameController lists 1 of 2`, and each takes a player, by USB port. They have no vibration, player lights or Home button to quit. `DM_PAD_IDENTICAL=0` in `env.txt` turns this off.

A controller with player lights (a Switch Pro Controller, a DualSense) shows its player number on the Mac and on iOS: players 1 to 4 light their own, and the log says `controller '<name>': player lights N`. Apple's controller support has player indices only for players 1 to 4, so players 5 to 8 and controllers with no player have their player index cleared (checked on the Mac with a Switch Pro Controller; iOS device confirmation still open).

With [Press a button to join](settings.md#press-a-button-to-join) on in the settings (`DM_PAD_PRESS_TO_JOIN=1` in `env.txt`), on the Mac and on iOS, a controller becomes a player only when one of its buttons is pressed, as the lowest player free: the players choose their order and how many play, over Bluetooth or USB, identical pads included, and a controller connected while the game runs joins at its first press. The log says `press a button to play`, then `a button pressed: player N`. The press that joins also reaches the game. When a game asks for more players than it sees, a prompt over the game says how many are wanted and joined and waits for the others: a controller that presses a button (or connects, with the setting off) joins, A finishes once enough are in, and B or Escape closes it, as on a Switch.

Press the controller's Home button (the logo button on an Xbox or PlayStation controller) briefly, or **Escape**, or choose **Game Menu…** (⌘,) for the in-game menu: the settings that take effect at once, the presets, Cheats, a screenshot, the log and Quit ([In-game menu on the Mac](settings.md#in-game-menu-on-the-mac)). To quit with a controller, hold its Home button for 2 seconds, then press A to quit or B to go back to the game. Quitting this way is the same as ⌘Q: progress the game has not saved is lost. If holding Home opens the Games app instead, macOS keeps the Home button for itself: its controller settings for the Home button decide whether apps may use it. `DM_HOME_QUIT=0` in `env.txt` turns the hold off (a press still opens the menu).

### Switch 2 controllers (Mac)

Joy-Con 2 and the Pro Controller 2 do not appear in macOS's Bluetooth settings: they speak Nintendo's own Bluetooth LE protocol. Turn on **Switch 2 controllers** in the game's settings window ([Switch 2 controllers](settings.md#switch-2-controllers)), then:

1. **Pair a controller once, in the game.** While the game runs, hold the controller's small Sync button until its player lights sweep. The game pairs it and it plays; the log says `paired with this Mac`. A controller paired this way forgets the console it was paired with: pair it there again to use it with one.
2. **From then on, press any button on it** while a game with the setting on is running: it wakes and connects, no Sync needed. A controller woken for a Switch 2 nearby is left alone.

**Third-party Joy-Con 2s.** Some replacements that advertise as Joy-Con 2s take commands only the way the console sends them (a NYXI Hyperion 3). The game notices within about two seconds of the connection and talks to them that way: buttons, sticks, motion, rumble and pairing all work, and the log says `commands go to the vibration + command channel`. Their stick uses typical calibration ([details](reference/services.md#a-third-party-joy-con-2-that-answers-only-on-the-consoles-command-channel)).

**Pairs and singles.** A left and a right Joy-Con 2 that connect play together as one pair. To make one of a pair a player of its own, held sideways, hold its **SL and SR** (the small rail buttons) for three seconds; to pair two single Joy-Cons again, hold **L** on the left one and **R** on the right one together for three seconds. The player lights show the new player numbers. A game that asks for more players than there are controllers splits a pair itself, as on a Switch (Super Mario Bros. Wonder's two-player screen). The game sees Joy-Cons as Joy-Cons: a pair is a dual controller with a sensor in each Joy-Con, a single one a sideways Joy-Con with its own sensor and rail buttons; a game that knows no Joy-Cons reads them as a Pro Controller. The gyro works, and so does rumble: each Joy-Con of a pair plays its side, a Joy-Con alone plays both, and **Game rumble**, **Rumble strength** and **Rumble cutoff** apply. Hold **Home** for two seconds for the quit prompt, as on other controllers. Each game app asks for Bluetooth access once. An app packed again asks again: macOS ties the answer to the app's signature, and the NSP script signs each build anew, so the same bundle ID does not carry it over. Not yet: the Joy-Con 2's mouse sensor. On a Pro Controller 2, pairing, every button, the sticks and Home are checked; its rumble is untested, and its gyro scale and axes are borrowed from the Joy-Con 2 and the Pro Controller, not measured on it.

The mouse pointer hides when you press a key or a controller button, or move a stick, while it is over the game picture. Moving the mouse shows it again, as does switching to another window or app.

### Switch 2 controllers (iPhone and iPad)

The same setting, **Switch 2 controllers**, plays Joy-Con 2 and the Pro Controller 2 on iPhone and iPad. iOS does not give an app the device's own Bluetooth address, which a controller needs to wake toward it, so a controller is used without pairing: **hold its Sync button after each start of the game**, until its player lights sweep. A press of a button alone does not connect it. The rest (pairs and singles, rumble, motion) is the Mac's code, and the touch controls hide while a controller is connected.

## Shaders on first sight

Short stutters the first time a new scene appears are normal: the app compiles graphics for it once and remembers them for the next launch. What it remembered, and what the game's list names, is built before the game starts, behind "Preparing shaders" and a progress bar when that takes more than half a second.
