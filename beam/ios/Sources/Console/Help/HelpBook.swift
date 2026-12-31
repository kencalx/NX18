// NX 18 Beam Help (System X3.0): shared offline searchable help book compiled into both Mac Beam
// (via beam/project.yml) and iOS/iPadOS Beam (beam/ios/Sources/Console/Help/), excluded from widget extensions.
// Links between topics use "help:<topic id>" (HelpBookTests checks every link).
import Foundation

enum HelpBlock: Sendable {
    case p(String)
    case list([String])
    case steps([String])
    case keys([(String, String)])
    case note(String)
    case heading(String)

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

    var searchText: String {
        let all = ([title, summary] + blocks.map(\.text)).joined(separator: " ")
        return all.replacingOccurrences(of: #"\]\(help:[a-z0-9-]+\)"#, with: "]", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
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

    static func search(_ query: String) -> [HelpTopic] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return topics }
        func has(_ s: String, _ w: String) -> Bool {
            s.range(of: w, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let hits = topics.filter { t in words.allSatisfy { has(t.searchText, $0) } }
        return hits.filter { t in words.allSatisfy { has(t.title, $0) } }
            + hits.filter { t in !words.allSatisfy { has(t.title, $0) } }
    }

    static let groups: [HelpGroup] = [
        HelpGroup(id: "start", title: "Start Here", topics: [about, setup, addGames]),
        HelpGroup(id: "carts", title: "Virtual Carts & Building", topics: [virtualCarts, building, rebuild]),
        HelpGroup(id: "ios", title: "Beam for iPhone & iPad", topics: [beamIOS, installing, signing, otherTools, beamSync]),
        HelpGroup(id: "play", title: "Playing, Controls & Visuals", topics: [playMac, gameSettings, controls, home, homeTouches, widgetsShortcuts]),
        HelpGroup(id: "social", title: "Multiplayer, Friends & Stream", topics: [friendsMultiplayer, beamStream]),
        HelpGroup(id: "identity", title: "Profile, Mii Studio & Media", topics: [miiStudio, amiibo, album, replayClips]),
        HelpGroup(id: "extras", title: "Extras, Storage & Support", topics: [mods, cheats, art, manuals, saves, storage, updates, troubleshooting, shortcuts]),
    ]

    // MARK: Start Here

    static let about = HelpTopic(id: "about", title: "What Is NX 18 Beam?", symbol: "sparkles", summary: "One console ecosystem for your legally owned and acquired games on Mac, iPhone, and iPad.", blocks: [
        .p("NX 18 Beam builds and plays your **legally owned and acquired** Switch and Switch 2 games natively on Mac, iPhone, and iPad using Metal 4 — not an emulator."),
        .note("Beam includes no games, keys or firmware. You bring your own game dumps and your own keys dumped from your own console. NX 18 hosts no mods or cheats."),
        .heading("Highlights in System X3.0"),
        .list([
            "**Single-slot iOS console:** install NX 18 Beam once on iPhone or iPad to host every game. [Beam for iPhone & iPad](help:beam-ios)",
            "**Sealed `.nx` Virtual Carts (`N18C`):** one portable archive per game with fast Refresh and Rebuild. [Virtual Carts](help:virtual-carts)",
            "**Beam Link, Sync & Stream:** sync carts and Miis over Wi-Fi or Tailscale, or stream Mac games live to iOS. [Beam Stream](help:beam-stream)",
            "**Friends, E2EE Chat, GameChat & ZeroTier LAN:** play together locally or online. [Friends & Multiplayer](help:friends-multiplayer)",
            "**Mii Studio & Amiibo NFC Shelf:** 100 Miis, optional 3D `MiiModel`, and physical iPhone NFC scanning. [Mii Studio](help:mii-studio)",
        ]),
        .heading("Privacy"),
        .list([
            "Beam goes online only when you ask (mod sources, art, CloudKit/Relay social when enabled, Tailscale/Beam Sync, or optional update checks).",
            "Keys (`prod.keys`), `.p12` passwords, and SteamGridDB tokens stay in the Keychain or path-only references — never logged or passed into games.",
        ]),
    ])

    static let setup = HelpTopic(id: "setup", title: "First Setup", symbol: "checklist", summary: "Prepare Mac Beam, Xcode, your NX 18 folder, and your Profile.", blocks: [
        .p("Open **NX 18 Beam** on your Mac and follow the Welcome screen. Everything can be adjusted later in **Settings** (`⌘,`)."),
        .steps([
            "**NX 18 folder:** Beam finds `~/NX18` by default (choose another if you keep your checkout elsewhere).",
            "**Build tools:** Beam checks Xcode 27.2 or 27.3, Homebrew tools (`xcodegen`, `zstd`), and Python modules. Click **Fix All** (no `sudo` required).",
            "**Profile & iCloud NX 18 folder:** pick your name and avatar, and optionally connect an iCloud Drive folder to share saves, Miis, touch layouts, guides, and captures.",
            "**Keys (optional):** for `.nsp`, `.xci`, `.nsz`, or `.xcz` dumps, choose your `prod.keys` file. `.nup`, `.nx`, and dump folders need no keys.",
        ]),
        .note("All settings across Mac and iOS Beam live in four unified categories: **Player**, **Multiplayer & LAN**, **Storage & Amiibo**, and **Stats & Diagnostics** (plus Mac's **Games & Controls** and **iOS & Signing**)."),
    ])

    static let addGames = HelpTopic(id: "add-games", title: "Adding Games", symbol: "plus.rectangle.on.folder", summary: "Drop game folders, .nup, or .nx Virtual Carts into Beam.", blocks: [
        .p("Your original files stay where they are — Beam never moves, copies, or modifies source dumps."),
        .list([
            "On **Mac**: drop a game folder (`.nsp`/`.xci`/`.nsz`/`.xcz`), dump folder, `.nup`, or `.nx` onto Beam or press **`⌘O`**.",
            "On **iPhone / iPad**: tap **`+`** in the top bar to import a `.nx` from Files, AirDrop, or a USB-C SSD, or open **On-Device Builder**.",
            "**Coming from NX Play?** Choose **File › Bring Your NX Play Library…** to import existing titles in place.",
        ]),
        .p("Use **Read Again** after adding an update or DLC, **Rename…** to customize display titles, or **Remove from Library** (never deletes your source files)."),
    ])

    // MARK: Virtual Carts & Building

    static let virtualCarts = HelpTopic(id: "virtual-carts", title: "Virtual Carts (.nx)", symbol: "opticaldisc.fill", summary: "Sealed N18C game cartridges for Mac and iOS Beam.", blocks: [
        .p("A **Virtual Cart (`.nx`)** bundles a game's RomFS, patched ARM64 modules, shaders, art, and metadata into a single portable archive."),
        .note("NX 18 emits sealed **`N18C`** Virtual Carts exclusively (`NX18S001`, XOR-sealed header CRC, AES-128-CTR payload). Plain upstream `NXAR` files are accepted read-only for conversion into `N18C`."),
        .heading("Actions"),
        .list([
            "**Refresh Cart:** fast metadata, icon, logo, profile, and signature update without re-extracting RomFS.",
            "**Rebuild Cart:** re-runs module rewriting and shader/pipeline preparation after an NX 18 update.",
            "**Offload Cart:** frees multi-GB RomFS space on iOS while keeping saves, playtime, and snapshots.",
            "**Remove Cartridge:** deletes the cartridge cleanly with **no leftover placeholder tile**.",
        ]),
    ])

    static let building = HelpTopic(id: "building", title: "Building & On-Device Builder", symbol: "hammer", summary: "Build on Mac or convert dumps directly on iPhone and iPad.", blocks: [
        .p("On Mac, select **Build for Mac**, **Convert to Virtual Cart**, or build standalone **iPhone** (A20 / iPad mini 8) / **iPad** (M3+) IPAs."),
        .list([
            "**Disk space:** allow about **2× the game's size + 10 GB** free for a first build.",
            "**First build time:** typically 30–60 minutes (translating all shaders ahead of time); rebuilds finish in minutes.",
            "**On-Device iOS Builder:** import `prod.keys`, `.p12`, and `.mobileprovision` into **Settings › Player › Keys Vault**, then tap **`+` › On-Device Builder** to convert right on iPhone/iPad with a Lock Screen **Live Activity**.",
        ]),
    ])

    static let rebuild = HelpTopic(id: "rebuild", title: "Rebuilding Updated Games", symbol: "arrow.triangle.2.circlepath", summary: "Keep games matched to the latest NX 18 shader chain.", blocks: [
        .p("When an NX 18 update changes shaders or host code for a game, Beam marks it **Update available: rebuild**."),
        .list([
            "**Rebuild Updated Games** builds affected games three at a time while keeping the Mac awake.",
            "**File › Rebuild Updated Games Tonight** schedules the batch once at 1 AM.",
            "On Virtual Carts, choose **Rebuild Cart** to update modules and shaders without touching saves.",
        ]),
    ])

    // MARK: Beam for iPhone & iPad

    static let beamIOS = HelpTopic(id: "beam-ios", title: "Beam for iPhone & iPad", symbol: "iphone.gen3", summary: "The unified single-slot console deck, Grid, and Quick Hub.", blocks: [
        .p("In System X3.0, **NX 18 Beam for iOS** holds all of your games inside **one app slot**."),
        .list([
            "**Console Deck:** swipable full-bleed hero pages with **Play**, **Invite**, **Manual**, and standalone **Beam Stream** button.",
            "**Top bar:** live **connection indicator** (Wi-Fi / Cellular / LAN / offline), Profile, All-Games Grid, **`+`** Add Cart, **Friends**, **Stream**, **Album**, **Settings**, and Search.",
            "**Quick Hub:** fuzzy jump to any game, friend chat, Mii Studio, Keys Vault, Amiibo Shelf, Beam Sync, Beam Stream, or Help.",
            "**iPad tuned:** clean portrait safe-area spacing and balanced landscape hero art with larger interactive controls.",
        ]),
    ])

    static let installing = HelpTopic(id: "installing", title: "Installing Beam on iPhone & iPad", symbol: "square.and.arrow.down.on.square", summary: "Install once with full RAM, CloudKit, App Group, and Amiibo NFC.", blocks: [
        .steps([
            "Sign in with your paid Apple Developer account in **Xcode › Settings › Apple Accounts** (or import a `.p12` + `.mobileprovision` in Mac Beam).",
            "Connect your iPhone or iPad via USB-C, unlock it, and tap **Trust**.",
            "Turn on **Settings › Privacy & Security › Developer Mode** on the device and restart.",
            "In Mac Beam **Settings › iOS & Signing**, select your device and click **Install / Update Beam for iOS**.",
        ]),
        .heading("Entitlements"),
        .list([
            "**Increased Memory Limit + EVA:** automatic on paid teams (~7.9–8.0 GB on iPhone 18 Pro Max).",
            "**CloudKit (`iCloud.org.nx18.beam`):** enables Friends, chat, and invites.",
            "**App Group (`group.org.nx18.<tag>`):** enables live Home Screen widget updates (assign to `.beam`, `.beam.widget`, and `.beam.activity`).",
            "**NFC Tag Reading:** decoupled from multicast in X3.0 — physical Amiibo scanning works out of the box on paid installs.",
            "**LAN multicast:** automatically pre-checked and skipped unless Apple approved it for your team, preventing wasted retries.",
        ]),
    ])

    static let signing = HelpTopic(id: "signing", title: "Signing and Renewals", symbol: "signature", summary: "Certificates, profiles, expiry alerts, and Renew All.", blocks: [
        .p("Manage your Xcode Team or imported `.p12` + `.mobileprovision` files under **Settings › iOS & Signing** (Mac) or **Settings › Player › Keys Vault** (iOS)."),
        .list([
            "**Renew All** renews every game about to expire across connected devices (also **`X`** in Beam Home).",
            "Beam warns starting 2 days before expiry and schedules one reminder notification the day before.",
            "An expired app stops opening until renewed, but your saves remain untouched on the device.",
        ]),
    ])

    static let otherTools = HelpTopic(id: "other-tools", title: "SideStore, AltStore & Other Tools", symbol: "arrow.down.app", summary: "Export unsigned IPAs and use 1-slot self-refresh.", blocks: [
        .p("On a free Apple ID, click **Export Beam for iOS IPA…** (or **Show IPA** for standalone games) and sideload with **SideStore** or **AltStore Classic** (not AltStore PAL)."),
        .list([
            "Add **Increased Memory Limit** to the App ID using **GetMoreRam**, then reinstall once.",
            "**1-Slot Self-Refresh:** store your `.p12`, `.mobileprovision`, and `prod.keys` in iOS **Keys Vault** to serve a slim frameworks-only IPA directly to SideStore without re-packing RomFS.",
            "**Never delete an app before updating** — install the new IPA over it to preserve saves.",
        ]),
    ])

    static let beamSync = HelpTopic(id: "beam-sync", title: "Beam Link & Beam Sync", symbol: "arrow.triangle.2.circlepath.circle", summary: "Pair Mac and iPhone over Wi-Fi, Cellular, or Tailscale.", blocks: [
        .steps([
            "Open **Settings › Multiplayer & LAN** on Mac Beam and show your Beam Link QR code.",
            "On iPhone/iPad Beam, tap **Scan QR** (or enter your Mac's IP / Tailscale hostname and port `41818`).",
            "Toggle **Beam Sync** on and tap **Test Connection**.",
        ]),
        .note("If your home ISP uses Double/Carrier NAT, install **Tailscale** or **ZeroTier** on both Mac and iPhone so Beam Sync reaches your Mac over cellular."),
        .p("Beam Sync transfers `.nx` Virtual Carts, your Mii Studio database, and optional 3D `MiiModel` assets wirelessly."),
    ])

    // MARK: Playing, Controls & Visuals

    static let playMac = HelpTopic(id: "play-mac", title: "Playing on This Mac", symbol: "play.fill", summary: "Start Mac builds directly and return cleanly to Beam.", blocks: [
        .p("Press **Play** on any Mac-built game (or **`A`** in Beam Home). While you play, background builds yield priority so your game gets the Mac."),
        .list([
            "Open the in-game menu with **Home**, **Escape**, or **`⌘,`**. Choose **More › Exit and return to Beam** to come back.",
            "Press **`⌘⇧S`** for a clean HEIC screenshot or **`⌘⇧C`** for the floating Cheats window.",
        ]),
    ])

    static let gameSettings = HelpTopic(id: "game-settings", title: "Game Settings, Presets & Bowser", symbol: "slider.horizontal.3", summary: "Battery Saver, Balanced, Quality, Custom, Auto-HDR, and Frame Gen.", blocks: [
        .p("Every game opens through the **Gate** with tested presets:"),
        .list([
            "**Battery Saver:** 30 fps, lighter resolution, and power-saving cuts.",
            "**Balanced:** tested default tuned from real device runs.",
            "**Quality:** highest fidelity with MetalFX upscaling and CMAA2.",
            "**Custom:** unlocks every row individually while remembering your base preset.",
        ]),
        .heading("Bowser Visuals"),
        .list([
            "**Auto-HDR & Display P3:** curve (`DM_AUTO_HDR=1`) or neural (`2`) HDR expansion on EDR displays.",
            "**MetalFX & Frame Generation:** spatial/temporal upscaling and 30→60 fps interpolation on Switch 2 titles.",
            "**Dynamic Fit & Vitals:** steady 40/30 fps step-down, heat ladder, memory care, and live FPS/power overlay.",
        ]),
    ])

    static let controls = HelpTopic(id: "controls", title: "Controls, Touch Layout & Switch 2 Pads", symbol: "gamecontroller.fill", summary: "Button layout, dead zone, turbo combo buttons, and Joy-Con 2 BLE.", blocks: [
        .p("Connect any Xbox, PlayStation, MFi, or Nintendo controller (up to 8 players). Configure options in **Controls**:"),
        .list([
            "**Button layout:** **Switch** (right = A) or **As printed**.",
            "**Swap sticks**, **Invert camera**, **Stick dead zone**, **Motion controls**, and **Use for all my games**.",
            "**Touch Layout Editor (`Edit layout`):** drag, resize/pinch, hide, Undo/Reset, and add up to 8 **Hold / Toggle / Turbo** combo buttons. Saved per 2D/3D/Tap and per iPhone/iPad, synced via iCloud.",
            "**Switch 2 BLE controllers:** enable **Switch 2 controllers** for Joy-Con 2 and Pro Controller 2 (Mac pairs once via Sync; iOS connects via Sync per launch; hold **SL+SR** to split, **L+R** to re-pair).",
        ]),
    ])

    static let home = HelpTopic(id: "home", title: "Beam Home (Mac)", symbol: "tv", summary: "Full-screen controller interface with automatic type-to-search.", blocks: [
        .p("Open **Beam Home** with **View › Beam Home (`⌃⌘H`)**. It adapts to Light and Dark Liquid Glass appearances."),
        .list([
            "**Type to search:** just start typing on Home to filter your games instantly.",
            "**Actions:** **Play**, **Settings (`Y`)**, **Manual & documents**, **Captures**, and **Save folder**.",
            "**Quick Jump (`⌘K`):** jump to games, friends, Mii Studio, settings, or actions from anywhere.",
        ]),
    ])

    static let homeTouches = HelpTopic(id: "home-touches", title: "Console Touches & Rest Screen", symbol: "sparkles.tv", summary: "Menu sounds, greetings, idle rest screen, and ready cards.", blocks: [
        .list([
            "**Menu sounds:** subtle NX 18 cues (respects macOS interface sound preference).",
            "**REST screen:** after 3 minutes idle, Beam Home cross-fades your recently played games' key art, then dims to a clock after 10 more minutes. Any input wakes it cleanly.",
            "**Ready cards:** toast banners announce finished builds and installs without interrupting play.",
        ]),
    ])

    static let widgetsShortcuts = HelpTopic(id: "widgets-shortcuts", title: "Widgets & App Shortcuts", symbol: "square.grid.2x2.fill", summary: "Home Screen widgets and quick launch shortcuts.", blocks: [
        .list([
            "**Games Widget:** shows recently played cartridges (live-synced via App Group `group.org.nx18.<tag>`).",
            "**Friends Widget:** shows online friends with one-tap jump into chat or invites.",
            "**App Shortcuts:** launch your **last 3 played games** or **Friends** straight from Spotlight, Siri, or the Action Button.",
        ]),
    ])

    // MARK: Multiplayer, Friends & Stream

    static let friendsMultiplayer = HelpTopic(id: "friends-multiplayer", title: "Friends, Chat & Multiplayer", symbol: "person.2.fill", summary: "Friend Codes, E2EE chat, GameChat voice, AWDL, Relay & ZeroTier.", blocks: [
        .p("Open **Friends** from the top bar on iPhone/iPad, Mac Beam, or the **Friends Widget**."),
        .list([
            "**Friend Codes & QR:** add friends by code or QR scan.",
            "**E2EE Chat & Game Invites:** send encrypted messages and playable game invites straight from any game page.",
            "**GameChat Voice:** encrypted peer-to-peer voice parties.",
            "**Multiplayer Transports:** automatic **CloudKit** (`iCloud.org.nx18.beam`), **AWDL/Bonjour P2P** (`_nx18ldn._tcp`), optional **Cloudflare Worker Relay**, and built-in **ZeroTier** (`libzt`) virtual LAN.",
        ]),
        .tip("Run **Settings › Multiplayer & LAN › Test Connection** to inspect CloudKit, P2P, ZeroTier, and Relay status live."),
    ])

    static let beamStream = HelpTopic(id: "beam-stream", title: "Beam Stream (Remote Play)", symbol: "play.display", summary: "Stream Mac games live to iPhone or iPad.", blocks: [
        .p("**Beam Stream** runs demanding titles on your Apple silicon Mac and streams live H.264/HEVC video, audio, haptics, and controller input to your iPhone or iPad."),
        .list([
            "On iOS, **Beam Stream** sits as its own dedicated top-level button (outside **`+`**).",
            "Works over home Wi-Fi or remotely over **Tailscale / ZeroTier** once paired with Beam Link.",
            "Mac host also supports `DM_STREAM_HEADLESS=1` for headless streaming sessions.",
        ]),
    ])

    // MARK: Profile, Mii Studio & Media

    static let miiStudio = HelpTopic(id: "mii-studio", title: "Mii Studio & 3D MiiModel", symbol: "person.crop.rectangle.stack.fill", summary: "Create up to 100 Miis, import codes, and unlock 3D MiiModel.", blocks: [
        .p("Open **Mii Studio & 3D Assets** inside **Settings › Player**, from your **Profile Card**, or by searching `mii` in Quick Jump / Quick Hub."),
        .list([
            "**Zero firmware required:** create up to **100 Miis** using the 9-category editor (Profile, Face, Hair, Eyes, Brows, Nose, Mouth, Facial Hair, Glasses & Mole) + **Randomize**.",
            "**Key-free imports:** `.charinfo` (88 B), Switch `CoreData`/`StoreData`, 3DS/Wii U `.mii`/`.cfsd`, and 92/94-hex **Mii Studio codes**.",
            "**Optional 3D `MiiModel` (`0100000000000802`):** import a pre-extracted 6 `.dat` folder (no keys needed), `.nca`, `.nsp`, firmware folder, or `.zip` to enable live 3D SceneKit previews and 3D Mii heads in games.",
            "**Primary Mii & Avatar:** export a `256×256` baseline JPEG avatar and automatically sign scanned Amiibos.",
            "**Sync & In-Game Applet:** syncs via iCloud (`Miis/`) and Beam Sync; games invoke native Mii picker/creator overlays.",
        ]),
    ])

    static let amiibo = HelpTopic(id: "amiibo", title: "Amiibo NFC Shelf", symbol: "wave.3.right", summary: "Physical iPhone NFC scanning and .bin shelf management.", blocks: [
        .p("Manage Amiibos in **Settings › Storage & Amiibo**."),
        .list([
            "**Physical NFC (iPhone):** tap **Scan Amiibo** and hold your figure near the top of the phone. NFC Tag Reading (`TAG`) is decoupled from multicast in X3.0.",
            "**`.bin` Library:** import your own legally dumped NTAG215 `.bin` files (520–572 bytes).",
            "**In-game reader:** place or remove figures from **in-game menu › Amiibo**. Your Primary Mii signs owner info.",
        ]),
    ])

    static let album = HelpTopic(id: "album", title: "Captures & Album", symbol: "photo.on.rectangle.angled", summary: "HEIC screenshots, HEVC recordings, and non-destructive Trim.", blocks: [
        .p("Press **Capture** (or **`⌘⇧S`** on Mac) for clean **HEIC** screenshots without overlays (`DM_CAPTURE_FORMAT=png` for PNG). Hold **Capture** for 0.5 s on iOS to record HEVC `.mov` video with game audio."),
        .p("The **Album** groups captures by game or date, supports non-destructive **Trim**, and syncs via the iCloud **NX 18 folder**."),
    ])

    static let replayClips = HelpTopic(id: "replay-clips", title: "30-Second Replay Clips", symbol: "video.badge.waveform", summary: "Save the last 30 seconds of gameplay instantly.", blocks: [
        .p("Open the **in-game menu** right after a great moment and tap **Save 30s Replay Clip** to save the rolling buffer straight into your **Album** — no need to start recording ahead of time."),
    ])

    // MARK: Extras, Storage & Support

    static let mods = HelpTopic(id: "mods", title: "Mods & Mod Sources", symbol: "puzzlepiece.extension", summary: "Switchable FPS and Ultrawide code patches.", blocks: [
        .p("Beam accepts **frame-rate** and **Ultrawide** code patches (`.ips`, `.ips32`, `.pchtxt`) from HTTPS mod sources or local files. Patches are verified by build ID and SHA-256 and toggled live in the Gate without rebuilding."),
        .note("Beam ships with no mod sources, and NX 18 hosts no mods."),
    ])

    static let cheats = HelpTopic(id: "cheats", title: "Cheats", symbol: "terminal", summary: "Atmosphère cheat files per build ID.", blocks: [
        .p("Drop `<16-hex build ID>.txt` into `cheats/` (or use Mac Beam's **Cheats** panel), then open **in-game menu › Cheats › Reload cheats** (or **`⌘⇧C`** on Mac). Code-cave cheats are greyed out on signed iOS builds."),
    ])

    static let art = HelpTopic(id: "art", title: "Art & Framing", symbol: "photo.artframe", summary: "Key art, logos, icons, and Gate crop framing.", blocks: [
        .p("Add your own SteamGridDB API key in Settings (stored in Keychain only) to pick key art, logos, and icons. Use **Adjust Framing…** to align crops across iPhone, iPad, and Mac."),
    ])

    static let manuals = HelpTopic(id: "manuals", title: "Manual & My Files", symbol: "book.closed", summary: "Read manuals, guides, and maps right inside games.", blocks: [
        .p("Attach a game PDF manual and your own guides/maps in Beam. Turn on **Keep My files in the NX 18 folder** to read them on any connected device via **in-game menu › Manual & documents** while the game keeps running."),
    ])

    static let saves = HelpTopic(id: "saves", title: "Saves, NX 18 Folder & Snapshots", symbol: "icloud", summary: "Sync progress across Mac, iPhone, and iPad safely.", blocks: [
        .p("Connect the same **NX 18 folder** in iCloud Drive across all devices to sync saves, Profile, Mii Studio database, touch layouts, guides, and captures."),
        .list([
            "If two devices changed a save offline, **Play** asks which to keep and backs up the other.",
            "Use **Save Snapshots** inside iOS Beam for manual restore points.",
        ]),
    ])

    static let storage = HelpTopic(id: "storage", title: "Storage & Cleanup", symbol: "internaldrive", summary: "Disk breakdown, cache cleanup, and cart offloading.", blocks: [
        .p("Check **Settings › Storage & Amiibo** (iOS) or **Window › Storage** (Mac) to see space per game, clear temporary caches, offload large RomFS payloads without losing saves, or remove build folders to the Trash."),
    ])

    static let updates = HelpTopic(id: "updates", title: "Updates", symbol: "arrow.down.circle", summary: "Keep Beam and NX 18 up to date.", blocks: [
        .p("Daily update checks are optional and off until enabled. When a new Beam release is ready, click **Install and Relaunch**; games affected by an NX 18 change display **Update available: rebuild**."),
    ])

    static let troubleshooting = HelpTopic(id: "troubleshooting", title: "Troubleshooting & Logs", symbol: "wrench.and.screwdriver", summary: "Quick fixes for memory limits, CloudKit, Beam Sync, and logs.", blocks: [
        .list([
            "**Game closes in busy scenes:** check **Share log** for `[mem] guest memory` (`room to the memory limit` ≈ 7.9–8.0 GB on iPhone 18 Pro Max). Missing? Re-check **Increased Memory Limit**.",
            "**Beam Sync unreachable on cellular:** ISP uses Double/Carrier NAT — turn on **Tailscale** or **ZeroTier** on both Mac and iPhone.",
            "**CloudKit “Not entitled”:** enable iCloud / CloudKit (`iCloud.org.nx18.beam`) on your App ID in Apple Developer and reinstall Beam.",
            "**Widgets don't live-sync:** assign `group.org.nx18.<tag>` to `.beam`, `.beam.widget`, and `.beam.activity` and reinstall.",
            "**Sharing logs:** iOS **in-game menu › Share log**, or Mac `python3 scripts/bug_report.py <title ID>`.",
        ]),
    ])

    static let shortcuts = HelpTopic(id: "shortcuts", title: "Keyboard & Controller Shortcuts", symbol: "command", summary: "Move fast across Mac Beam, iOS Beam, and games.", blocks: [
        .keys([
            ("⌘O", "Add a game or Virtual Cart (Mac)"),
            ("⌃⌘H", "Toggle Beam Home (Mac)"),
            ("⌘K", "Quick Jump search (Mac)"),
            ("⌘,", "Settings / In-game Menu"),
            ("⌘?", "Open NX 18 Beam Help (Mac)"),
            ("⌘⇧S", "Take clean HEIC screenshot (Mac)"),
            ("⌘⇧C", "Open floating Cheats window (Mac)"),
            ("⌘⇧G", "Toggle Right Stick Motion (Mac)"),
            ("Home / − + +", "Open in-game menu"),
            ("Hold Capture", "Start/stop recording (iOS)"),
            ("A / B / Y / X", "Select / Back / Settings / Renew All (Beam Home)"),
        ]),
    ])
}

extension HelpBlock {
    fileprivate static func tip(_ s: String) -> HelpBlock { .note(s) }
}
