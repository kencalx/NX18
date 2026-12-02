# iOS layout and input harness (Duo harness)

This XCTest app compiles the production iOS gamepad, layout and hosting-controller code with inert host-runtime stubs, in Swift 6 mode as the app ships it (`SWIFT_VERSION` in `project.yml`, as `dm/ios/project.yml`). Its fixture `game_profile.h` supplies no game data, so the harness does not generate or require a game profile or extracted files.

The Simulator unit tests cover portrait and landscape layout, safe areas, valid and invalid division regions, 16:9 fitting and the Fill picture, touch hit ownership (the menu button against − / +), multitouch and video coordinates, pose-change input release, the in-game menu's layout pick and its live settings (picture, console mode, rumble, frame-rate counter) on the production root view controller, the in-game menu's Touch controls row (its summary of the three touch settings, an env file's value no option has among them, its page, a choice's options over it and B back a page at a time, and the same page as a submenu of the system menu; with the Controller rows in the list, one Controls row in its place: the Controller group, Motion sensitivity only while Motion controls is on, Use for all my games and Edit layout at the groups' feet), the menu button's showing and hiding (a double tap off the drawn controls and in Tap, not on a key; the start hint; VoiceOver or Switch Control turning on), touches while an offline HTML page is shown over the picture (a stub stands in for web_apple.m), the Picture row shown disabled at Stretch with its reason while Ultrawide holds Stretch (the saved choice kept), the home screen shortcuts (the start each gives against DM_LAUNCHER, the program record and the player's skip; a cold start's Guide opening the real settings screen with the manual, Launcher, Guide and Game on that screen, Guide while About this game or the iCloud Drive folder picker is up, driven by a hidden virtual controller, and Game, Launcher and Guide while the game runs, the in-game menu opening for them), the cloud-save check of a start that skips the settings screen (Skip this screen next time and a cold Game shortcut with cloud saves on: the screen shows, the check runs and the game starts by itself with nothing to ask, or *Which save do you want to play?* shows for a save changed on both sides; a Launcher or Guide shortcut while a slow check runs (a large sparse save to hash) stops it, the screen stays and Play checks again; a check ending while the app is reported not active (a faked `LauncherShortcuts.appActive`, the Simulator app staying in front) holds the game until the active notification, then starts it once, a Launcher shortcut handed over on the way back drops the held start, and a check Play started is held the same way; with cloud saves off the skip shows no screen; the real `save_sync.c` and `SaveSync.m` on a save and a cloud folder the test makes, not iCloud Drive), the controller hints' button glyphs (which glyph a Nintendo, Xbox-style or PlayStation pad shows for a Switch button, and each glyph drawn as a disc with its label cut out in the colour given) and the launchers' flowing rails (a Core Animation slide only in a window, none under Reduce Motion), the in-game menu's rows and their reasons (a launcher model, the running game's notes and options a rule greys), the drawable's pixel cap and its size at the picture's render size where MetalFX does not run, the screen's size, rate and brightness cached when the scene connects, controller-to-player slots, stale controller callbacks, a lone Joy-Con read from live input (its sideways mapping, its own player, press-to-join and the controller prompt; a synthetic live input, as GameController builds none), and preservation of a seeded controller-motion sample across layout changes. The optional virtual-controller case runs when Simulator exposes one. They use synthetic touches, controller snapshots, hinge statuses and division callbacks; they do not exercise UIKit's own hit-testing of real touches, the menu's presentation or system touch cancellation.

The harness uses synthetic host state and does not validate an installed game, physical hinge sensors or device motion.

From the repository root:

```sh
cd dm/ios/tests/duo
xcodegen generate --spec project.yml
xcodebuild test -project DuoHarness.xcodeproj -scheme DuoHarness \
  -destination 'platform=iOS Simulator,id=<simulator-udid>' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO
```

To build and install the harness app for a simulator:

```sh
DERIVED_DATA="$(mktemp -d "${TMPDIR:-/tmp}/duo-harness.XXXXXX")"
xcodebuild build-for-testing -project DuoHarness.xcodeproj -scheme DuoHarness \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO
DEVICE=<simulator-udid>
APP="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/DuoHarness.app"
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl launch "$DEVICE" org.nxnative.DuoHarness
```

## The settings screen

The harness compiles the real settings screen (Launcher.swift and its files). Without a launcher list it returns at once, as in an app without one, so the tests above start the game straight away. To show it, put a `launcher.json` (from `dm/games/settings.py`) in a folder, with an optional `art.jpg`, `logo.png` (shown in place of the name), `about.json` and `manual.pdf`, and launch with that folder as `DM_APP_DM`; `DM_HTML` points at a folder of offline guide pages:

```sh
SIMCTL_CHILD_DM_APP_DM=/path/to/sample SIMCTL_CHILD_DM_HTML=/path/to/html \
  xcrun simctl launch "$DEVICE" org.nxnative.DuoHarness
xcrun simctl io "$DEVICE" screenshot launcher.png
```

`DuoGuideTests` shows the made-up guide in `dm/ios/tests/fixtures/guide` in the real guide viewer at the iPhone 18 Pro Max's size, landscape then portrait: the page laid out at 1280x720 and fitted whole under the header, the first-paint event the guide waits for, a tap on an item whose page cancels its touches opening it, the page's Back, L and R from the controller, a link to another page and back, and its end URL closing the viewer; then, with a made-up manual, ZR to the manual frees the guide's page (its web view) and ZL shows the guide again from its first page; with `DM_HTML` pointing at that folder the screen above shows it for trying by hand.

`SIMCTL_CHILD_DUO_PAD_SCRIPT=down,down,a,right` drives the screen with a hidden virtual controller (steps every 0.35 s after `DUO_PAD_DELAY` seconds, default 2: up, down, left, right, a, b, y, plus, l, r, wait; Switch buttons, so `a` is the pad's right button). The harness's app icon is the NX 18 icon (Resources, a link to docs/images/nx18), the screen's backdrop when there is no art.

## The settings screen's memory after Play

`DuoGateMemoryTests` shows the real settings screen through `dmShowLauncher`, with a placeholder 2732x2048 gradient JPEG as the art (about 21 MB decoded), a placeholder logo and About text it makes itself, then plays through the screen's own Play path (the Game shortcut on the screen, which calls the same `start()` as the Play button, A on Play and +), once from the screen and once with About this game open over it; a third test takes the screen away without Play (dismissed from the root view controller, `done` not called), which must free the same (the Play closure holds the hosting controller weakly, Launcher.swift `presentLauncher`). After the dismissal's completion has called `done` (a no-op that counts), or the dismissal without Play, and 5 s more, weak references and a count of live heap instances (`Tests/DuoLiveObjects.m`) check that the `DmHostingController`, the art and logo images, the controller poll (`LauncherGamepad`), the `LauncherScroller` and the flowing rails are gone, that the decoded art's CG Image region, seen there while the screen was up (the CG Image regions at least 20 MB larger than before it), is unmapped (the regions measured by virtual size, so pages compressed under memory pressure still count), and that the screen's `LauncherModel` is held only by the in-game menu (`gameMenuModel`, by design). The physical footprint (`TASK_VM_INFO` `phys_footprint`) before the screen, while it is up and 5 s after Play is logged on lines starting `duo-gate-memory:`; a CG Image region still mapped after Play is followed back to what holds it (heap blocks, data segments, framework regions). The calls go in an autorelease pool of their own, as UIKit's run loop gives them in the app: from the bare test method, what `preparingForDisplay` autoreleases would hold the decoded art until the test ends. `TEST_RUNNER_DUO_GATE_LEAKS_HOLD=<seconds>` makes the first test wait that long before the screen and after Play, with its pid in the log, for `footprint -p`, `vmmap -summary`, `heap -s` or `leaks` from the Mac.

## The in-game menu

`SIMCTL_CHILD_DUO_MENU_OPEN=<seconds>` opens the in-game menu that many seconds after the start, as a home screen shortcut does while the game runs: NX 18's panel (GameMenuPanel.swift), or the UIMenu with `SIMCTL_CHILD_DM_GAME_MENU=system`. With a launcher list and `SIMCTL_CHILD_DM_LAUNCHER=0` the game view starts at once and the panel has the live settings; a `DUO_PAD_SCRIPT` then drives the panel (it starts after `DUO_PAD_DELAY`, so give it a delay past the menu's), the virtual controller hiding the touch controls as a real one does.

For screenshots of the menu and its button over a picture: `SIMCTL_CHILD_DUO_BACKDROP=<file>` (placeholder art) or `=#RRGGBB` puts that picture over the empty game view, below the touch controls; `SIMCTL_CHILD_DUO_CHEATS=1` gives the harness a placeholder cheat file (made-up names in two sections, one that runs once, one that cannot run here, an always-on master), so the Cheats page shows; `SIMCTL_CHILD_DUO_PAD_KIND=nintendo` makes every controller present itself as a Switch Pro Controller, so the hints show a Nintendo pad's labels and the script's `a` / `b` / `x` / `y` are the pad's buttons of those names (without it the hidden virtual pad is an Xbox-style one).

## The Gate on a TV

`DuoTVGateTests` shows the real Gate, hands it a stand-in TV root (a plain view controller, as `DmTVSceneDelegate` hands it `DmTVVC`) and checks the TV's copy (Launcher.swift `LauncherTV`): none without a TV, one child of the TV's root once it connects, display only, laid out at 960 x 540 and scaled to the TV at its pixels, sharing the phone's `LauncherModel` and `LauncherShared` (focus, page, card), gone when the TV disconnects and back when it reconnects, and gone at Play before the game starts.

The iOS 27.3 Simulator offered the harness no external-display scene (`simctl io <device> screenConfig` adds screens, but no scene connected), so `SIMCTL_CHILD_DUO_TV_SHOTS=<folder>` gives the Gate a stand-in TV: a 1920 x 1080 point window behind the harness's own, drawn to `<folder>/tv-<seconds>.png` at each of `SIMCTL_CHILD_DUO_TV_TIMES` (seconds after the start, default `4,8,12`), to compare with `simctl io screenshot` of the phone while a `DUO_PAD_SCRIPT` moves the focus. With a scene from the Simulator (Device Hub's external displays), the harness's TV configuration (`project.yml`) gives it `DmTVSceneDelegate` as the app does.
