# NX 18 Beam (Mac, iPhone & iPad)

**NX 18 Beam** is NX 18's unified console app across macOS, iOS, and iPadOS. It builds your legally owned and acquired games, manages sealed `.nx` Virtual Carts, syncs saves/Miis/profiles/captures, connects friends, and streams games between your Mac and mobile devices.

Beam includes no games, keys, firmware, or mods. Developer architecture lives in [beam/README.md](../beam/README.md).

## Mac Beam

### Library & Game Pages
- Drop a game folder (`.nsp`/`.xci`/`.nsz`/`.xcz`), dump folder, `.nup`, or `.nx` Virtual Cart onto the window or Dock icon (**⌘O**). Your original files stay in place.
- Each game page shows title ID, system (**Switch** or **Switch 2**), versions & build IDs, DLC, compatibility status, `.nx` Virtual Cart badge, **Refresh Cart** / **Rebuild Cart**, **Play**, **Settings** (Gate panel), **Controls** (touch layout & controller editor), **Mods**, **Cheats**, **Art & Framing**, **Manual & My Files**, and **Captures**.
- **Rebuild Updated Games** rebuilds games impacted by an NX 18 update three at a time (or schedule **File › Rebuild Updated Games Tonight** at 1 AM).
- **Quick Jump (`⌘K`)** searches games, settings, friends, Mii Studio, and Beam actions instantly.

### Beam Home (`⌃⌘H`)
A full-screen, controller-first console interface supporting Dark and Light Liquid Glass appearances:
- **Start typing to search:** on the Home view, typing any letter opens instant game filtering automatically.
- Selected game panel shows key art (framed with **Adjust Framing…**), logo, last-played time, active preset, status badges, and actions: **Play** (or **Open Game Page**), **Settings**, **Manual and documents**, **Captures**, and **Save folder**.
- Bottom game row sorted by most recently played, plus top bar access to **Library**, **Album**, **Friends**, **Renew All**, your **Profile**, and the clock.
- Optional **Menu Sounds**, idle **Rest Screen** with key-art crossfades, and toast cards when builds or installs finish.

### Album & Replay Clips
View screenshots (`.heic` and `.png`), full recordings (`.mov`), and **30-second Replay Clips** grouped by game or date. Supports **Trim** (non-destructive copy), Quick Look for guides/maps, iCloud placeholder downloads, Share, Show in Finder, and Move to Trash.

## iPhone & iPad Beam

In X3.0, **NX 18 Beam for iOS** is a **single-slot multi-cartridge console**. Install it once and load any number of games inside it without burning extra Apple ID app slots.

### Console Deck & All-Games Grid
- **Swipable Console Deck:** full-bleed hero art pages for every loaded `.nx` cartridge with **Play**, **Invite**, **Manual**, and **Beam Stream** buttons (Stream sits as its own top-level button for one-tap remote play).
- **Top Status & Quick Hub:** live **connection indicator** reflecting your actual transport (Wi-Fi, cellular, LAN/AWDL, or offline), Profile chip, All-Games Grid, **`+` Add Cart**, **Friends**, **Beam Stream**, **Album**, **Settings**, and **Search**.
- **Responsive iPad Layout:** tuned portrait safe-area top bar (no cutoff) and landscape layout balancing hero art with larger interactive controls.
- **Clean Cartridge Removal:** removing a cartridge immediately clears it from the Console Deck and Grid with **no leftover placeholder tile**.
- **Quick Hub:** instant fuzzy jump to any game, friend chat, Mii Studio, Keys Vault, Amiibo Shelf, Beam Sync, Beam Stream, or **NX 18 Help & Manual**.

### Keychain Vault & On-Device Building
Store `.p12`, `.mobileprovision`, and `prod.keys` encrypted in the iOS Keychain under **Settings › Player**. With these imported (or with pre-converted `.nx` carts), Beam can sign cartridges on-device and even build `.nsp`/`.xci`/`.nup` games directly on iOS using its bundled offline shader/Python toolchain and Build **Live Activity**. See [Virtual Carts](virtual-carts.md#on-device-ios-building).

### Home Screen Widgets & App Shortcuts
- **Games Widget:** displays your recently played cartridges with live sync through the App Group (`group.org.nx18.<tag>`).
- **Friends Widget:** shows online friends and quick access to chat or invites.
- **App Shortcuts:** jump straight into your **last 3 played games** or **Friends** from Spotlight, Siri, or the Action Button.

## Unified 4-Category Settings

Both Mac and iOS Beam share the same Liquid Glass Settings structure with live search:

1. **Player** — Profile name & avatar, Discord import, **Mii Studio & 3D Assets**, Appearance, iCloud **NX 18 folder**, Keys Vault (iOS), TV mode, and Widgets/Shortcuts.
2. **Multiplayer & LAN** — **Beam Sync** toggle + **Test Connection**, Beam Link pairing (QR / Wi-Fi / Tailscale), Local Wireless / AWDL / ZeroTier modes, and Friends/Transports.
3. **Storage & Amiibo** — Disk usage breakdown, cache cleanup, per-game offload, and the **Amiibo NFC Shelf**.
4. **Stats & Diagnostics** — Playtime & library stats, network/LAN/bridge latency diagnostics, engine/core versions, crash notices, and **Help & Manual**.

Mac Beam adds two platform-specific categories: **Games & Controls** (global defaults, controllers, mods, build location) and **iOS & Signing** (Apple Developer Team / `.p12` profiles, device manager, **Install / Update Beam for iOS**, **Export Beam for iOS IPA…**, **Renew All**).

## Offline Help & Manual

Both Mac Beam (**Help › NX 18 Beam Help**, **`⌘?`**, or the title-bar **`?`**) and iOS Beam (**Settings › Stats & Diagnostics** or **Quick Hub**) include the **same searchable offline X3 Help Book** plus the full 22-page **[NX 18 Manual (PDF)](manual/NX18-Manual.pdf)**.

## Privacy

- Beam goes online only when you ask (mod sources, SteamGridDB art, CloudKit/Relay social features when enabled, Tailscale/Beam Sync, or update checks if enabled).
- `prod.keys`, `.p12` passwords, and SteamGridDB keys are stored in the Keychain or referenced by path only, and never logged or passed into game builds.
- Profile name, avatar, saves, Miis, touch layouts, and captures sync only to your own devices and your chosen iCloud **NX 18 folder**.
