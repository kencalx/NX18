# Virtual Carts (`.nx`)

**NX 18 Virtual Carts (`.nx`)** are NX 18's exclusive sealed game archives (`N18C` format). One `.nx` file packages a game's RomFS, patched/rewritten code modules, shaders, icons, key art, metadata, and optional signatures into a single portable cartridge ready for Mac play or instant push to **NX 18 Beam for iOS**.

## Why Virtual Carts?

- **One file per game:** easy to store on an external SSD, share between your own Mac and iPhone/iPad, or back up.
- **Single-slot iOS console:** load dozens of games into **NX 18 Beam for iOS** without installing a separate app for each title.
- **Fast delta updates:** **Refresh Cart** updates metadata, art, and profiles without re-extracting gigabytes of RomFS; **Rebuild Cart** regenerates modules and shaders when NX 18 updates.
- **NX 18 sealed format (`N18C`):** all Virtual Carts created, converted, or enriched by `nx18-fast` and Beam are emitted exclusively in sealed `N18C` format (magic `N18C`, seal tag `NX18S001`, XOR-sealed header CRC, and AES-128-CTR sealed payload). Unsealed upstream `NXAR` files are accepted strictly as read-only inputs to convert/upgrade into `N18C`.

## Creating a Virtual Cart on Mac

1. Open **NX 18 Beam** and drop a game folder (`.nsp`/`.xci`/`.nsz`/`.xcz`), dump folder, `.nup`, or legacy `.nx` archive onto the window.
2. Open the game's page and click **Convert to Virtual Cart** (or build via the game page actions).
3. Beam runs `nx18-fast` to extract, rewrite, compile shaders (when needed), embed artwork and metadata, and seal the output as `<Title>.nx`.

### Refresh vs. Rebuild
- **Refresh Cart:** fast update of manifest metadata, icons, banners, logos, and profile/signature attachments.
- **Rebuild Cart:** re-runs NSO rewriting and shader/pipeline preparation against the latest NX 18 release.

## Pushing Carts to iPhone & iPad

There are three ways to get a `.nx` cart onto **NX 18 Beam for iOS**:

1. **USB-C / Wi-Fi Direct Push (Mac Beam):** on the game's page (or **Settings › iOS & Signing**), select your connected device and push. Beam stages `Game_<TITLE_ID>.framework`, signs it with your active Team/certificate if needed, and transfers the `.nx` archive via `devicectl`.
2. **Beam Sync (Wi-Fi, Cellular & Tailscale):** pair Mac and iPhone via QR code (**Settings › Multiplayer & LAN**), then pull/sync carts wirelessly right from iOS Beam — even away from home over cellular via Tailscale/ZeroTier.
3. **Manual Import on iOS:** tap **`+`** in iOS Beam's top bar and import a `.nx` file from Files, AirDrop, or a USB-C SSD plugged straight into your iPhone/iPad.

## On-Device iOS Building

You don't need a Mac nearby to convert a dump on iOS:

1. Store `prod.keys` (for `.nsp`/`.xci`/`.nsz`/`.xcz`), `.p12`, and `.mobileprovision` in **Settings › Player › Signing & Keys Vault**.
2. Tap **`+` › On-Device Builder** in iOS Beam and select your game files.
3. Beam uses the bundled Rust `nx18-fast` core (`libnx18_ios_core.a`), embedded Python 3.13 + Capstone rewriter, and offline `dmsh_xlate` / SPIRV-Cross shader translator to build a sealed `N18C` cart right on the phone, tracking progress in a **Live Activity** on the Lock Screen and Dynamic Island.

### SideStore 1-Slot Self-Refresh
When using a free Apple ID via SideStore/AltStore, Beam can stage a slim IPA containing `NX 18 Beam.app` plus all loaded `Game_<TITLE_ID>.framework` binaries (leaving multi-GB RomFS in place) and serve it over a local HTTP listener to `sidestore://install?url=...`, refreshing every game in one slot.

## Offloading & Removing Carts

Manage space under **Settings › Storage & Amiibo**:
- **Offload Cart:** removes heavy RomFS payloads while keeping your saves, playtime, and snapshots intact.
- **Remove Cartridge:** removes the game from iOS Beam cleanly — in X3.0, **no leftover placeholder tile remains** in the Console Deck or All-Games Grid.

## CLI Reference (`nx18-fast`)

For scripting or advanced workflows, `dm/tools/nx18_fast_bin/nx18-fast` handles inspection, sealing, cartridge staging, and `MiiModel` extraction:

```bash
# Inspect a Virtual Cart (.nx)
dm/tools/nx18_fast_bin/nx18-fast inspect-nx <path-to.nx>

# Convert/pack via spec JSON
dm/tools/nx18_fast_bin/nx18-fast build-cartridge --spec build_spec.json

# Extract & validate 3D MiiModel assets (0100000000000802)
dm/tools/nx18_fast_bin/nx18-fast extract-mii-model --source <dir|nca|nsp|fw.zip> --out-dir <dest> [--keys prod.keys]
```

See [Building](building.md) for the full NSP script reference and [docs/reference/packing.md](reference/packing.md) for `N18C` container internals.
