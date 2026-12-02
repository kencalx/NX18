// NX 18 Beam Help: the help book's text, opened from Help › NX 18 Beam Help (HelpView.swift). It is part of the app, so it works offline and always matches
// this Beam. Short, plain sentences for players; NX 18's names (Gate, Vitals, Battery Saver, Auto scaling). Links between topics are "help:<topic id>"
// (HelpBookTests checks every one). Keep it in step with the code: a change a player sees in Beam changes its topic here
import Foundation

/// One piece of a topic: a paragraph, a list, numbered steps, a table of keys or a note set apart. Text takes inline Markdown (**bold**, [links](help:id))
enum HelpBlock: Sendable {
    case p(String)
    case list([String])
    case steps([String])
    case keys([(String, String)])   // the key or button, what it does
    case note(String)
    case heading(String)

    /// The block's words, for search
    var text: String {
        switch self {
        case .p(let s), .note(let s), .heading(let s): s
        case .list(let l), .steps(let l): l.joined(separator: " ")
        case .keys(let k): k.map { "\($0.0) \($0.1)" }.joined(separator: " ")
        }
    }
}

struct HelpTopic: Identifiable, Sendable {
    let id: String
    let title: String
    let symbol: String
    let summary: String
    let blocks: [HelpBlock]

    /// Plain words of the whole topic, for search: Markdown's marks and link targets left out
    var searchText: String {
        let all = ([title, summary] + blocks.map(\.text)).joined(separator: " ")
        return all.replacingOccurrences(of: #"\]\(help:[a-z-]+\)"#, with: "]", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
    }
}

struct HelpGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let topics: [HelpTopic]
}

enum HelpBook {
    static var topics: [HelpTopic] { groups.flatMap(\.topics) }
    static func topic(_ id: String) -> HelpTopic? { topics.first { $0.id == id } }

    /// The topics that hold every word typed (any order, case and accents ignored), the title's matches first
    static func search(_ query: String) -> [HelpTopic] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return topics }
        func has(_ s: String, _ w: String) -> Bool { s.range(of: w, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        let hits = topics.filter { t in words.allSatisfy { has(t.searchText, $0) } }
        return hits.filter { t in words.allSatisfy { has(t.title, $0) } } + hits.filter { t in !words.allSatisfy { has(t.title, $0) } }
    }

    static let groups: [HelpGroup] = [
        HelpGroup(id: "start", title: "Start Here", topics: [about, setup, addGames]),
        HelpGroup(id: "build", title: "Build and Play", topics: [building, installing, signing, otherTools, playMac, gameSettings, controls]),
        HelpGroup(id: "home", title: "Beam Home", topics: [home, album, homeTouches]),
        HelpGroup(id: "extras", title: "Your Game's Extras", topics: [mods, cheats, art, manuals, saves]),
        HelpGroup(id: "upkeep", title: "Keeping Up to Date", topics: [rebuild, storage, updates]),
        HelpGroup(id: "help", title: "When You Need Help", topics: [troubleshooting, shortcuts]),
    ]

    // MARK: Start Here

    static let about = HelpTopic(id: "about", title: "What Is Beam?", symbol: "sparkles", summary: "Beam builds your legally owned and acquired games into apps.", blocks: [
        .p("NX 18 Beam builds your **legally owned and acquired** games into apps for your iPhone, iPad and Mac. It installs them on your devices and plays them on this Mac."),
        .note("Beam includes no games, keys or firmware. You bring your own game files, and your own keys dumped from your own console. NX 18 hosts no mods or cheats."),
        .p("Beam runs NX 18's own build script. The NX 18 folder on this Mac (`~/NX18` unless you chose another) is the copy of NX 18 it builds with."),
        .heading("What you can do"),
        .list([
            "Add your games and see what NX 18 knows about each one. [Adding games](help:add-games)",
            "Build each game for Mac, iPhone or iPad. [Building](help:building)",
            "Install on your iPhone and iPad, and renew installs before they run out. [Installing](help:installing)",
            "Play on this Mac, from the library or from **Beam Home**, your games full screen for a controller. [Beam Home](help:home)",
            "Add frame-rate and Ultrawide mods, your own cheats, art, the manual and your own guides. [Mods](help:mods)",
        ]),
        .heading("Privacy"),
        .list([
            "Beam goes online only when you ask: to read a mod source, get a mod, choose art or install on a device. The one exception is the daily update check, and only if you turn it on.",
            "Requests carry a generic name and nothing about you or your Mac.",
            "Your library is kept in `~/Library/Application Support/NX 18 Beam/`. Secrets go to the Keychain. Your game files stay where they always were.",
            "Your profile's name and picture go only to your own devices and your iCloud Drive.",
        ]),
    ])

    static let setup = HelpTopic(id: "setup", title: "First Setup", symbol: "checklist", summary: "The welcome screen, the NX 18 folder, this Mac's tools and your profile.", blocks: [
        .p("The first time Beam opens, the welcome screen sets things up. Each part can be changed later in **Settings** (⌘,)."),
        .steps([
            "**The NX 18 folder.** Beam shows where NX 18 is (`~/NX18` by default). **NX 18 found** means it is ready. Use **Choose…** if yours is elsewhere.",
            "**This Mac.** NX 18's setup checks this Mac and lists anything missing, such as Python modules. Each install is named before it runs and needs your click; **Fix All** does them all. Nothing asks for an administrator password. When all is well it says **Ready to build**.",
            "**Xcode.** Xcode 27.2 or 27.3 is your own download from Apple, free with an Apple Account. Xcode 27.3 needs macOS 27.3. Install it, open it once, then press **Check Again**.",
            "**Your profile.** Create the name and picture your games show, or use the profile in your NX 18 folder in iCloud Drive, or choose **Later**.",
            "**Updates.** Choose whether Beam may check for its own updates once a day. It is off unless you turn it on.",
            "Press **Get Started**.",
        ]),
        .heading("Your profile and the NX 18 folder"),
        .p("Your profile is the name and picture your games show. Beam keeps it on this Mac, and every NX 18 game on this Mac reads it. Every game Beam installs on your iPhone or iPad carries it too."),
        .p("The **NX 18 folder** is a folder in iCloud Drive that your devices share. Connect it in **Settings › Profile**. It carries your profile, your cloud saves and your captures. Change your profile on one device and the others pick it up. Each game on an iPhone or iPad asks for the folder once. [Saves and the NX 18 folder](help:saves)"),
        .p("**Disconnect** stops this Mac using the folder. Nothing in the folder is removed."),
        .heading("Keys"),
        .p("Games in NSP or XCI form need keys. Choose your keys file under **Settings › Keys**. Use the keys dumped from your own console. Beam keeps only the file's location, never its contents."),
        .p("After the welcome, **What's new in Beam** shows once for each new version."),
    ])

    static let addGames = HelpTopic(id: "add-games", title: "Adding Games", symbol: "plus.rectangle.on.folder", summary: "Drop or choose your game files, or bring your NX Play library.", blocks: [
        .p("Add a game from your legally owned and acquired game files. Your files stay where they are: Beam never moves, copies or changes them."),
        .list([
            "Drop a folder of your game's files, a `.nup` or an `.nx` on Beam's window or its Dock icon.",
            "Or choose **File › Add a Game…** (⌘O), or the **+** in the library's toolbar.",
        ]),
        .p("NX 18 then reads the game. Its page shows the name, the system (Switch or Switch 2), the title ID, its versions with their build IDs, any DLC, and whether NX 18 has tested it."),
        .list([
            "**Not tested:** NX 18 has no profile for the game yet. It may not start, but you can still build it.",
            "**Versions:** the game's page lists each version you have. Pick one before building; the version the build would use is chosen for you. **Tested** marks a version NX 18 has been tested with.",
            "**Read Again** (in the toolbar or the game's right-click menu) reads the game once more, for example after you add an update.",
            "**Rename…** gives the game another name. The app gets the name at its next build. Leave it empty to use the game's own name.",
            "**Remove from Library** takes the game off Beam's list. Its files are not touched, and you can add it again.",
        ]),
        .heading("Coming from NX Play"),
        .p("**File › Bring Your NX Play Library…** (also on the welcome screen) adds NX Play's games where they are. Nothing is moved, copied or deleted, and NX Play keeps working. Beam uses NX Play's keys file if you have not chosen one. A game NX Play installed on a device keeps its identity, so installing it from Beam replaces that app and keeps its save."),
    ])

    // MARK: Build and Play

    static let building = HelpTopic(id: "building", title: "Building for Mac, iPhone and iPad", symbol: "hammer", summary: "Build each game for the device you play it on.", blocks: [
        .p("On a game's page, choose where to build it:"),
        .list([
            "**Build for Mac** makes an app that plays on this Mac.",
            "**Build for iPhone or iPad › For iPhone** makes the iPhone app.",
            "**Build for iPhone or iPad › For iPad (M3 or later)** makes the iPad app, for iPads with an M3 chip or later. The iPhone app does not run on an M3 or M4 iPad, so each needs its own build.",
        ]),
        .p("Installing on a device builds the right version for you. [Installing](help:installing)"),
        .heading("Before the build"),
        .list([
            "Beam checks the disk. A build needs about twice the game's size plus 10 GB free where its build folder goes. [Storage](help:storage)",
            "On battery, a first build asks: **Build Now**, or **When Plugged In**. A first build takes 30 to 60 minutes and uses a lot of power.",
        ]),
        .heading("While it builds"),
        .list([
            "The game's page shows each step, a progress bar and the time left. The Dock icon shows the progress too.",
            "**Messages** shows what the build script says. Red lines are problems. [Troubleshooting](help:troubleshooting)",
            "**Show Details** opens the build folder's `logs`, with each tool's full output.",
            "**Stop** stops the build. Building again carries on from what is done.",
            "A notification says when the build ends. In Beam Home, a card shows the game when it is ready. [Console touches](help:home-touches)",
        ]),
        .p("**Last build** on the game's page says when and for what the game was last built. **Show in Finder** shows the app or IPA."),
    ])

    static let installing = HelpTopic(id: "installing", title: "Installing on iPhone and iPad", symbol: "iphone", summary: "Install with your Apple Developer account; each device gets its own build.", blocks: [
        .p("Beam installs games on your iPhone and iPad itself, signed with your Apple Developer account."),
        .steps([
            "Add your Apple Developer account in **Xcode › Settings › Apple Accounts**. Beam never asks for your password, and never shows your team ID.",
            "Connect your iPhone or iPad with a cable and trust this Mac. Turn on **Developer Mode** on the device (Settings › Privacy & Security › Developer Mode).",
            "On the game's page, under **iPhone and iPad**, pick the device and press **Install**. Press the refresh button if your device is not listed.",
        ]),
        .p("Beam builds the right version, signs it and installs it. A game installed before keeps its save."),
        .heading("A paid account is needed"),
        .p("Every NX 18 game needs the **Increased Memory Limit** and **Extended Virtual Addressing**. Beam installs a game only when its signature carries both."),
        .list([
            "**A paid Apple Developer account** can have them. Installs from Beam work.",
            "**A free Apple account (Personal Team)** cannot have them, so Beam does not install with it. Use another sideloading tool and add the limit with GetMoreRam instead. [Other tools](help:other-tools)",
        ]),
        .p("You can also sign with your own certificate. [Signing and renewals](help:signing)"),
        .heading("Each device gets its build"),
        .list([
            "An iPhone and the iPad mini 8 get the iPhone version, other iPads the iPad version. Both share the game's extracted files and shaders, so switching devices does not start over.",
            "On an iPad Beam knows (M3, M4 or M5 iPad Air or iPad Pro), the shaders are made for that iPad's chip only. The app is smaller and builds faster.",
            "A newer iPad gets every chip's shaders. If none fits, the game makes its shaders the first time it starts, which takes longer.",
        ]),
        .heading("Your profile goes along"),
        .p("Every install carries your profile, so the game starts with your name and picture. Installing again after you change your profile brings the new one. A change made on the device since is kept."),
        .p("**Open on Device** starts the installed game on your iPhone or iPad."),
    ])

    static let signing = HelpTopic(id: "signing", title: "Signing and Renewals", symbol: "signature", summary: "Your own certificate, when installs run out, and Renew All.", blocks: [
        .heading("Your own certificate"),
        .p("Instead of the account in Xcode, you can sign with your own Apple Developer certificate. In **Settings › Signing for iPhone and iPad**:"),
        .steps([
            "**Add Certificate…** and choose your certificate (`.p12`). macOS asks for its password in its own window. Beam never sees the password.",
            "**Add Profile…** and choose a provisioning profile made for that certificate.",
            "Under **Sign with**, choose the certificate and profile.",
        ]),
        .p("Beam keeps the certificate in its own keychain, not your login keychain. It reads each profile and says plainly when it has expired, was made for another certificate, does not list your device, or lacks the memory entitlements. A profile without them is shown in coral."),
        .heading("When an install runs out"),
        .p("An install works until its signing profile expires. The game's page shows the days left for each install."),
        .list([
            "From 2 days before, Beam warns you: a clock on the game's icon in Beam Home, words under its logo, and its row in the library (\"Expires tomorrow on iPhone\").",
            "One notification comes at 10:00 the day before.",
            "An expired game stops opening, but its save stays on the device.",
        ]),
        .heading("Renew and Renew All"),
        .list([
            "**Renew** on the game's page signs and installs the game again on that device. Connect the device first. It is quick: only what changed is sent.",
            "**Renew All** renews every game about to expire on the devices connected now, one after another. It is in the library's toolbar, in **View › Renew All**, and in Beam Home (press X). It then names any device that was not connected.",
            "A renewal carries your profile as it is now.",
        ]),
    ])

    static let otherTools = HelpTopic(id: "other-tools", title: "Other Sideloading Tools", symbol: "arrow.down.app", summary: "Use the IPA with SideStore, AltStore Classic or Sideloadly.", blocks: [
        .p("After an iPhone or iPad build, the game's page offers the IPA for other tools. It says which device the IPA is for."),
        .list([
            "**Show IPA** shows it in Finder.",
            "**AirDrop** sends it to your iPhone or iPad.",
            "**Step by Step** walks you through SideStore, AltStore Classic or Sideloadly.",
        ]),
        .heading("Things to know"),
        .list([
            "Keep the app's entitlements when your tool asks.",
            "With a free Apple ID, add the Increased Memory Limit with GetMoreRam, then reinstall the game once.",
            "On a free Apple ID, refresh the game every 7 days in your tool.",
            "To update a game, install the new IPA over it. **Never delete the game first:** deleting it deletes its saves.",
            "The IPA carries your profile, like Beam's own installs.",
        ]),
    ])

    static let playMac = HelpTopic(id: "play-mac", title: "Playing on This Mac", symbol: "play.fill", summary: "Play starts a Mac build at once; Exit and return to Beam brings you back.", blocks: [
        .p("Once a game is built for Mac, press **Play** on its page, choose **Play on This Mac** from its right-click menu, or press A on **Play** in Beam Home."),
        .list([
            "The game starts at once with its saved settings. Its settings window is skipped. To change settings first, use **Settings**. [Game settings](help:game-settings)",
            "Beam's dashes sweep across the screen as the game comes up. With Reduce Motion on, the screen just fades.",
            "While you play, builds and installs move to the background, so the game gets the Mac. They speed up again when it ends.",
        ]),
        .heading("In the game"),
        .list([
            "Open the game's menu with the controller's **Home** button, **Escape**, or **Game Menu…** (⌘,).",
            "**More › Exit and return to Beam** quits the game and brings Beam back.",
        ]),
        .heading("If a game ends by itself"),
        .list([
            "*macOS took the graphics processor away from the game*: this can happen after the Mac sleeps or a display changes. Start it again.",
            "*The game stopped unexpectedly*: share its log so the problem can be looked at. [Troubleshooting](help:troubleshooting)",
        ]),
        .p("The first time a game syncs through the NX 18 folder, Play may show *Checking iCloud for this game's save…* for a moment. [Saves](help:saves)"),
    ])

    static let gameSettings = HelpTopic(id: "game-settings", title: "Game Settings and Presets", symbol: "slider.horizontal.3", summary: "Battery Saver, Balanced and Quality are fixed; Custom is yours.", blocks: [
        .p("A game built for Mac shows its settings in Beam: **Settings** on its page, **Game Settings…** in its right-click menu, or Y in Beam Home. It is the same panel as the game's own **Gate**, with the same rules. The game starts with these settings from Beam or from Finder."),
        .p("For an iPhone or iPad game, change settings in the game's Gate on the device."),
        .heading("The presets"),
        .p("The chips at the top set many settings at once:"),
        .list([
            "**Battery Saver:** 30 fps, a lower resolution that adapts to the scene, edge smoothing, and cuts that save power.",
            "**Balanced:** the settings NX 18 tested the game with. This is where every game starts.",
            "**Quality:** the best picture, with MetalFX upscaling, full resolution and edge smoothing.",
            "**Custom:** the fourth chip. Your own settings for this game.",
        ]),
        .p("Battery Saver, Balanced and Quality are fixed. While one is chosen, its settings are greyed with *Set by Balanced* (or the preset's name) under *Change these in Custom*. **Custom** is the only place those settings change. The first time you choose Custom it starts from the preset you were on, and a dot marks each setting you change. Custom keeps your choices for this game, so you can try Battery Saver for a while and come back."),
        .p("A preset shows only in games where it changes something, and the line under the presets says what it changes in this game. Settings no preset touches, such as touch controls, rumble and language, stay yours in every preset."),
        .note("Each preset change shows **Undo** for a few seconds. **Reset all settings** at the end of Customize goes back to Balanced and keeps Custom's values for later."),
        .heading("Other settings"),
        .list([
            "**Vitals** is the bar that shows the frame rate and other performance numbers while you play.",
            "**Auto scaling** lets the game lower its resolution when a scene is heavy and raise it again when it fits.",
            "**Cloud saves** says where the game's save is kept. [Saves](help:saves)",
        ]),
        .p("Escape goes back a page, then closes. **Done** keeps your changes."),
    ])

    static let controls = HelpTopic(id: "controls", title: "Controls and Touch Layout", symbol: "gamecontroller.fill", summary: "Button layout, sticks and motion, and where each touch control sits.", blocks: [
        .p("Each game has a **Controls** page for how you play it: your controller's button layout, sticks and motion, and on iPhone and iPad the touch controls on the screen."),
        .heading("Where to find it"),
        .list([
            "**On iPhone and iPad:** the **Controls** tile in the game's Gate, or **Controls** in the game's menu while you play. Changes there apply at once.",
            "**On this Mac:** **Controls** in Customize, in the game's settings or its menu.",
            "**In Beam, before you build:** **Controls** on a game's page sets up its iPhone and iPad app, so it arrives the way you play it.",
            "**For every game:** Settings › **Controls** in Beam, or **Use for all my games** on any game's Controls page.",
        ]),
        .heading("Your controller"),
        .list([
            "**Button layout:** **Switch** puts A on the right, as on a Switch controller. **As printed** uses the letters on your controller, so an Xbox controller's A is A. A Nintendo controller already matches, so the row is greyed while only Nintendo controllers are connected.",
            "**Swap sticks:** the left stick works as the right one and back, their presses too.",
            "**Invert camera:** the right stick's up and down are swapped.",
            "**Stick dead zone:** **Small** or **Large** for a stick that drifts when you let go. **Off** is the default.",
            "**Motion controls** and **Motion sensitivity** (50 to 200%): turn aiming with motion off, or make it gentler or quicker. Sensitivity shows while motion is on.",
        ]),
        .note("The menus always use your controller as it is, whatever you choose here, so a choice can never lock you out of the game's menu or the Gate. A small stick tester on the page shows the dead zone working."),
        .p("To move one button to another, use the system's own remapping, per game: on iPhone and iPad, Settings › General › Game Controller, then your controller and **Add App**. The Controls page then says *This controller is customized in Settings*."),
        .heading("Your controls for all games"),
        .p("**Use for all my games** saves the six controller choices as the start for every game. A choice you make in one game still wins in that game. On this Mac every game takes it at once. Each iPhone or iPad game Beam builds or installs from then on carries it, and with the NX 18 folder connected, the games already installed take it at their next start. [Saves and the NX 18 Folder](help:saves)"),
        .heading("Touch layout"),
        .p("On iPhone and iPad, **Edit layout** at the end of Touch controls opens the touch layout editor over the game, paused. In Beam, **Touch Layout** in a game's Controls shows the same editor on a picture of the screen: pick **iPhone Pro Max**, **iPhone Pro**, **iPad 11-inch**, **iPad 13-inch** or **iPad mini**, and a device you have connected is marked *(connected)*."),
        .list([
            "**Move** a control by dragging it; it snaps into line with the others and the middle.",
            "**Resize** with a corner handle, a pinch, or **Size** (50 to 160%).",
            "**Hide** or **Show** a control, **Undo** a step, or **Reset** to the game's own layout. The menu button stays where it is.",
            "**Add Button** makes a combo button that presses one or more buttons at once: **Hold**, **Toggle**, or **Turbo** at **Slow**, **Normal** or **Fast**. Up to 8 a layout.",
            "**2D**, **3D** and **Tap** each have their own layout, and iPhone and iPad layouts are kept apart.",
        ]),
        .p("On iPhone and iPad, **Done** or B on a controller closes the editor. In Beam, **Done** keeps it: every iPhone or iPad build and install from then on carries the layout, and with the NX 18 folder connected an installed game takes it at its next start. The newest change wins, so a layout you change on the device stays until you change it in Beam again."),
        .p("With the keyboard in Beam, Tab to a control, then the arrow keys move it (Shift for larger steps), **+** and **−** resize it, **H** hides or shows it, and Delete removes a combo button. [Shortcuts](help:shortcuts)"),
    ])

    // MARK: Beam Home

    static let home = HelpTopic(id: "home", title: "Beam Home", symbol: "gamecontroller", summary: "Your games full screen, like a console's home, for a controller.", blocks: [
        .p("Beam Home is your library full screen, like a console's home. Open it with **View › Beam Home** (⌃⌘H) or the controller button in the library's toolbar. The same command takes you back to the library."),
        .p("It works with a controller, the keyboard or the mouse. It follows your Mac's Light or Dark appearance."),
        .heading("What's on the screen"),
        .list([
            "**The top bar:** Library, Album, the Beam title, System X2.0, **Renew All** when an install is about to expire, your profile chip and the clock.",
            "**The selected game:** its key art on the left; on the right its logo, when you last played it and its preset, anything it needs you to know, and five actions.",
            "**Your games** in a row along the bottom, the one you played last first. The selected one has a ring. Small marks show a game that is playing, building, about to expire or has an update.",
        ]),
        .heading("The five actions"),
        .list([
            "**Play** starts the game on this Mac. A game not built for this Mac shows **Open Game Page** instead, where Build and Install are.",
            "**Settings** opens the game's settings. [Game settings](help:game-settings)",
            "**Manual and documents** shows the manual and your own guides. [Manuals](help:manuals)",
            "**Captures** opens the Album with this game's screenshots and recordings. [Album](help:album)",
            "**Save folder** shows in Finder the folder that holds the game's save. Beam never opens or changes the save.",
        ]),
        .heading("Moving around"),
        .keys([
            ("Left, Right", "Move along the row of games"),
            ("Up", "Go to Play, then up through the actions"),
            ("Down", "Down through the actions, then back to the row"),
            ("A, Return or Space", "Choose"),
            ("B or Escape", "Back to the row, then to the library"),
            ("Y", "The game's settings"),
            ("X", "Renew All"),
            ("−", "Your profile (B closes it)"),
            ("Capture button", "The Album"),
        ]),
        .p("Without a controller, the letter keys A, B, X, Y and − do what the controller's buttons do. The bar at the bottom shows only the buttons that do something on the screen you are on, drawn as your controller's own buttons."),
        .p("With a mouse, click a game to select it, double-click to play, and right-click for its menu. Right-click the key art for **Adjust Framing…**. The arrows at the ends of the row move a page of games."),
    ])

    static let album = HelpTopic(id: "album", title: "The Album", symbol: "photo.on.rectangle", summary: "Your screenshots and recordings, a viewer, and trimming.", blocks: [
        .p("The Album shows the screenshots and recordings you take in your games."),
        .list([
            "**In Beam Home:** the Album button at the top, or your controller's capture button. It shows every game, grouped by game, newest first.",
            "**On a game's page:** the Album section shows that game's captures by day, with your own guides and maps (**Add Files…**) below them.",
        ]),
        .p("Captures from the Mac app come straight in. Captures from an iPhone or iPad come in through the NX 18 folder once **This game's captures** is set to **NX 18 folder** on the game's NX 18 card (tap the NX 18 mark on the Gate)."),
        .heading("The viewer"),
        .keys([
            ("Left, Right", "The previous or next capture"),
            ("A, Return or Space", "Play or pause a recording"),
            ("Y", "The buttons: Share, Show in Finder, Trim, Move to Trash"),
            ("B or Escape", "Back"),
        ]),
        .list([
            "**Move to Trash** asks first. You can put it back from the Trash. A capture in iCloud Drive leaves your other devices too.",
            "**Trim** keeps the part of a recording between two handles and saves it as a new recording beside the original (\"… trimmed.mov\"). Left and right move a handle by half a second; up and down switch handles. The original is never changed.",
            "A capture still in iCloud shows a cloud and downloads when you open it.",
        ]),
        .p("Beam reads the folders when you open the Album and when you come back to Beam, so it does no work while you play."),
    ])

    static let homeTouches = HelpTopic(id: "home-touches", title: "Sounds, Greeting and Rest Screen", symbol: "speaker.wave.2", summary: "Menu sounds, the greeting, the rest screen and the ready card.", blocks: [
        .p("Beam Home has a few touches that make it feel like a console."),
        .heading("Menu sounds"),
        .p("NX 18's own sounds play as you move, choose and go back, with rising notes when a game starts and a chime when a game is ready. Turn them off in **Settings › Menu sounds in Beam Home**. They also stay quiet while the Mac's **Play user interface sound effects** is off (System Settings › Sound)."),
        .heading("The greeting"),
        .p("As Beam Home opens it greets you by the time of day, with your profile's name: *Good morning*, *Good afternoon*, *Good evening* or *Welcome back*."),
        .heading("The rest screen"),
        .p("After 3 minutes with no input, Beam Home rests. Your recently played games' key art fills the screen with the time, changing every 15 seconds. After 10 more minutes it goes dark and shows just the time. Any button, key, click or mouse move wakes it, and that press does nothing else."),
        .p("With Reduce Motion on, the art does not change while resting."),
        .heading("The ready card"),
        .p("When a build or install finishes while Beam is in front, a card with the game's icon slides in at the top of Beam Home for six seconds: *Ready to play*, *Ready to install*, or *Installed on* your device."),
    ])

    // MARK: Your Game's Extras

    static let mods = HelpTopic(id: "mods", title: "Mods", symbol: "speedometer", summary: "Frame-rate and Ultrawide patches from sources you trust.", blocks: [
        .p("Beam takes only **frame-rate** and **Ultrawide** code patches. Beam ships no mods: they come from sources you add, or a mod file you got yourself."),
        .heading("Mod sources"),
        .p("Add a source in **Settings › Mod sources**: type its address and press **Read**. Beam shows who runs it before you add it. Sources are run by mod authors, not by NX 18, so add only sources you trust."),
        .heading("On a game's page"),
        .list([
            "Under **Mods**, the sources' mods for this game show with their author and licence. **Get** adds one. A mod for another version of the game is greyed.",
            "**Add a Mod File…** adds one of your own. Choose its kind, its frame rate and whose it is, for the credit.",
            "**Check for Mod Updates** reads your sources again.",
            "**Remove** takes a mod away.",
        ]),
        .p("Beam checks every mod before it keeps it: it must be for your game's exact build, match the checksum its source gives, and hold only patches."),
        .note("Mods apply at the next build: the page says **Rebuild to apply the change**. In the game, the **High frame rate** and **Ultrawide** switches turn a mod on and off. A higher frame rate uses more battery and heat on iPhone."),
        .p("Before a Mac game first starts after a mod change, Beam copies its save."),
    ])

    static let cheats = HelpTopic(id: "cheats", title: "Cheats", symbol: "wand.and.stars", summary: "Your own cheat file, with a switch for each cheat.", blocks: [
        .p("Beam takes your own Atmosphère cheat file. It never downloads cheats."),
        .list([
            "On the game's page, under **Cheats**, press **Import Cheat File…**. The file must be named after the game's build ID, which the Cheats section shows (`<build ID>.txt`). A file for another build is refused, and Beam names both versions.",
            "For the Mac app, **Cheats on** and a switch for each cheat choose which ones run. The game reads them when it starts.",
            "An iPhone or iPad build packs the file. Turn cheats on in the game's in-game menu there.",
            "**Replace…** and **Remove** change or take away the file.",
        ]),
    ])

    static let art = HelpTopic(id: "art", title: "Art and Adjust Framing", symbol: "photo.artframe", summary: "Key art, logos and icons from SteamGridDB, and the part of the art the Gate shows.", blocks: [
        .p("Without your picks, a build finds the game's banner itself. To choose your own key art, logo and icon:"),
        .steps([
            "Get a SteamGridDB key (steamgriddb.com, Preferences, API) and save it in **Settings › Art**. It is kept in the Keychain on this Mac only and never given to the build.",
            "On the game's page, under **Art**, press **Choose…** under key art, logo or icon.",
            "Pick a picture. **Reset** goes back to the build's own.",
        ]),
        .p("Picks show in Beam at once and reach the app at its next build."),
        .heading("Adjust Framing"),
        .p("Key art is often wider than the space the Gate gives it. **Adjust Framing…** chooses the part that shows. It is under the key art on the game's page, and in the key art's right-click menu in Beam Home. Choosing new key art opens it for you."),
        .keys([
            ("Drag, or arrow keys", "Move the picture"),
            ("Pinch, or + and −", "Zoom"),
            ("Reset", "Back to the middle"),
            ("Return", "Done"),
            ("Escape", "Cancel"),
        ]),
        .p("The sheet frames it on the iPhone's shape and shows the other shapes beside it. Beam Home and the game's page use it at once, a Mac app at its next start, and an iPhone or iPad from its next build. A framing made in the game's own Gate comes first there."),
        .p("Framing is offered once there is key art the game will be built with: your pick, or the art its last build used."),
    ])

    static let manuals = HelpTopic(id: "manuals", title: "Manuals and My Files", symbol: "book.closed", summary: "The game's manual, your own guides and maps, and sending them to a device.", blocks: [
        .heading("The manual"),
        .p("Add the game's manual (a PDF) under **Mods** on the game's page with **Add Manual…**. It goes into the app at the next build, where the game shows it as **Manual**."),
        .list([
            "Beam keeps its own copy among the game's My files, so the manual stays even if you delete the file you picked.",
            "**Replace…** and **Remove** move Beam's copy to the Trash.",
            "If a manual added with an older Beam is gone, the page says so and you can add it again.",
        ]),
        .note("Keep apps that carry a manual to your own devices."),
        .heading("My files"),
        .p("My files are your own guides and maps for a game. Add them with **Add Files…** in the game's Album section. They are never packed into the app. Click one to see it in Quick Look."),
        .list([
            "**Send My Files to** a device sends them to a game Beam installed there. Beam leaves out the manual when the app already carries it. A file still downloading from iCloud waits, and Beam says how many.",
            "**Keep My files in the NX 18 folder** (Settings › Profile) puts each game's files in the NX 18 folder, so your games on every connected device can show them while you play, with no need to send them. [Saves and the NX 18 folder](help:saves)",
        ]),
        .p("In Beam Home, **Manual and documents** shows the manual and your files."),
    ])

    static let saves = HelpTopic(id: "saves", title: "Saves and the NX 18 Folder", symbol: "icloud", summary: "Where saves live, cloud saves, and what the NX 18 folder shares.", blocks: [
        .p("The **NX 18 folder** is a folder in iCloud Drive that your devices share. Connect it in **Settings › Profile**. Each game on an iPhone or iPad asks for it once."),
        .heading("What it shares"),
        .list([
            "**Your profile**, the name and picture your games show.",
            "**Cloud saves.** A Mac game with no cloud folder of its own keeps its save in the NX 18 folder, the same file your iPhone or iPad uses.",
            "**Captures**, for the Album. [Album](help:album)",
            "**My files**, when **Keep My files in the NX 18 folder** is on. [Manuals and My files](help:manuals)",
        ]),
        .heading("Where a game's save is"),
        .list([
            "The game's page has a **Cloud saves** line that says where its save lives.",
            "In the game's settings, the **Cloud saves** door says **NX 18 folder** when its saves go there. You can choose another folder or turn cloud saves off. Turning them off keeps this Mac's own save; nothing is deleted.",
            "To move a game between the NX 18 folder and its own folder, use **This game's saves** on the NX 18 card in the game's own window. It moves the save first.",
            "**Save folder** in Beam Home shows the folder in Finder. Beam never opens or changes a save.",
        ]),
        .p("A game syncs its save when it starts and soon after it saves. The first time a game syncs through a folder on this Mac, it waits a moment for iCloud to bring the save from your other devices. If it cannot, it starts with this Mac's save and syncs later."),
        .heading("Keep My files in the NX 18 folder"),
        .p("Off until you turn it on. On, Beam moves each game's My files into the game's folder in the NX 18 folder, under **Documents**, beside its **Captures**. Off, Beam brings back only the files it put there. Files you or another Mac added stay for your other devices. Beam never replaces a file: a name already taken gets \" 2\"."),
    ])

    // MARK: Keeping Up to Date

    static let rebuild = HelpTopic(id: "rebuild", title: "Rebuild Updated Games", symbol: "arrow.triangle.2.circlepath", summary: "Rebuild only the games an NX 18 update changed, now or tonight.", blocks: [
        .p("When NX 18 changes, games built with the older NX 18 show **Update available: rebuild**: in the library, on the game's page, and under its logo in Beam Home, with a mark on its icon."),
        .p("Beam marks only the games the update changes: every game when NX 18's shaders changed, the games whose own NX 18 settings changed, or every game when code that goes into each app changed. An update to the docs or to Beam marks none."),
        .heading("Rebuilding"),
        .list([
            "**Rebuild Updated Games** (below the games in the library, or in the **File** menu) builds the marked games three at a time, each for the same device and version as before. The Mac stays awake until they are done. **Stop** stops it.",
            "**Rebuild Updated Games Tonight** (File menu) does it once at 1 AM. Until then the Mac does not go to sleep on its own; its display still does. On battery the builds wait for the power adapter. **Cancel Tonight's Rebuild** calls it off.",
            "**Rebuild** on a game's page rebuilds just that game.",
        ]),
        .p("Games you installed on an iPhone or iPad from Beam are not marked: **Renew** rebuilds them. [Signing and renewals](help:signing)"),
        .p("Beam checks when it comes to the front, at most once a minute, and after each build."),
    ])

    static let storage = HelpTopic(id: "storage", title: "Storage and Build Space", symbol: "internaldrive", summary: "See the space each game uses and where builds go.", blocks: [
        .p("**Window › Storage** shows each game's files, its build folder and its app, with the space each takes and what is free."),
        .list([
            "The folder button shows a build folder in Finder.",
            "The trash button moves a build folder to the Trash, after asking. The game's own files and its app stay. Its next build starts over and takes longer.",
        ]),
        .heading("Build space"),
        .p("Builds take several gigabytes per game. By default each game's build folder is a **build** folder beside its files. To put builds on another disk, choose **Settings › Build space**. **Reset** goes back to beside each game's files."),
        .p("Beam checks the space before each build: about twice the game plus 10 GB. Beam never uses NX Play's build folders."),
    ])

    static let updates = HelpTopic(id: "updates", title: "Beam Updates", symbol: "arrow.down.circle", summary: "The daily update check and Install and Relaunch.", blocks: [
        .p("Beam can check for its own updates once a day. Turn it on or off in **Settings › Beam**. It is off unless you turn it on. It reads NX 18's releases and sends nothing about you."),
        .p("When an update is out, a bar at the top of the window says so."),
        .list([
            "**Install and Relaunch** downloads it, checks that it is the real, notarized NX 18 Beam, swaps it in and opens it again. It waits while a build or install is running.",
            "**See the release** opens its page. **Later** hides the bar.",
        ]),
        .p("After an update, **What's new in Beam** shows once."),
        .p("Updating NX 18 itself (the NX 18 folder) is separate. After it, Beam marks the games that need a rebuild. [Rebuild Updated Games](help:rebuild)"),
    ])

    // MARK: When You Need Help

    static let troubleshooting = HelpTopic(id: "troubleshooting", title: "Troubleshooting", symbol: "stethoscope", summary: "Common problems, what red lines mean, and where the logs are.", blocks: [
        .p("When a build stops, the game's page says why in plain words where Beam knows the reason. Otherwise it shows the build script's own message; the reason is often in the red lines just above it, under **Messages**."),
        .heading("Common messages"),
        .list([
            "**This Mac's Xcode is not the one NX 18's shaders were tested with.** Install the Xcode version NX 18 names, then build again.",
            "**Your keys cannot open this game.** Dump the keys again from your own console, updated to the game's firmware, and choose them in Settings.",
            "**The disk ran out of space.** Free some space, or choose a build space on another disk. [Storage](help:storage)",
            "**The Python NX 18 uses is missing the build's modules.** Open Settings and use the **This Mac** checks to install them.",
            "**This game is 32-bit ARM code.** Apple silicon cannot run it, so NX 18 cannot build it.",
            "**Built without part of what it makes.** The build finished but left something out. See the messages.",
        ]),
        .heading("Installing"),
        .list([
            "**No paired iPhone or iPad:** connect it with a cable, trust this Mac, then press the refresh button.",
            "**Developer Mode is off:** turn it on in the device's Settings › Privacy & Security › Developer Mode.",
            "**A free Apple account cannot have the Increased Memory Limit:** use a paid account, or another tool with GetMoreRam. [Other tools](help:other-tools)",
            "**The signed game has no Increased Memory Limit:** check that the account in Xcode is a paid one, then install again.",
            "A device that is not connected cannot be renewed. Renew All names it.",
        ]),
        .heading("Where the logs are"),
        .list([
            "**A build:** **Show Details** on the game's page opens the build folder's `logs`. Installs with Xcode write `xcodebuild.log` there, without your team or account details.",
            "**A Mac game:** `~/Library/Logs/nxnative/<title ID>.log`. The title ID is on the game's page.",
            "**On iPhone or iPad:** the game's in-game menu › **Share log**.",
        ]),
        .heading("Reporting a problem"),
        .p("Open an issue in NX 18's Issues on GitHub and attach the game's log. On the Mac, `python3 scripts/bug_report.py <title ID>` in the NX 18 folder gathers the logs, versions and settings into one file."),
        .note("Never attach game files, keys or anything taken from a game. Logs never contain them."),
    ])

    static let shortcuts = HelpTopic(id: "shortcuts", title: "Keyboard and Controller Shortcuts", symbol: "keyboard", summary: "Every shortcut in one place.", blocks: [
        .heading("Anywhere in Beam"),
        .keys([
            ("⌘O", "Add a Game"),
            ("⌘,", "Settings"),
            ("⌃⌘H", "Beam Home, or back to the library"),
            ("⌘?", "NX 18 Beam Help"),
        ]),
        .heading("Beam Home"),
        .keys([
            ("Arrows, D-pad or left stick", "Move"),
            ("A, Return or Space", "Choose"),
            ("B or Escape", "Back"),
            ("Y", "The game's settings"),
            ("X", "Renew All"),
            ("−", "Your profile"),
            ("Capture button", "Open or close the Album"),
        ]),
        .p("Without a controller, the letter keys A, B, X, Y and − stand in for the buttons."),
        .heading("The Album viewer"),
        .keys([
            ("Left, Right", "Previous or next"),
            ("A, Return or Space", "Play or pause a recording"),
            ("Y", "The buttons below the capture"),
            ("B or Escape", "Back"),
        ]),
        .heading("Game settings and Adjust Framing"),
        .keys([
            ("Escape", "Back a page, then close"),
            ("Return", "Done"),
            ("Arrow keys", "Move the key art (Adjust Framing)"),
            ("+ and −", "Zoom the key art (Adjust Framing)"),
        ]),
        .heading("Touch Layout in a game's Controls"),
        .keys([
            ("Tab", "Next control"),
            ("Arrow keys (Shift: larger steps)", "Move it"),
            ("+ and −", "Larger or smaller"),
            ("H", "Hide or show it"),
            ("Delete", "Remove a combo button"),
            ("⌘Z", "Undo"),
        ]),
        .heading("In a Mac game"),
        .keys([
            ("Home button, Escape or ⌘,", "The game's menu"),
            ("Hold the Home button 2 seconds", "Ask to quit"),
            ("Option while the app opens", "Show its settings window (when started from Finder)"),
        ]),
    ])
}
