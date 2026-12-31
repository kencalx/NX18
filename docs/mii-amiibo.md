# Mii Studio & Amiibo NFC Shelf

System X3.0 adds a complete cross-platform **Mii Studio** (no firmware required to start, optional 3D `MiiModel` upgrade) and a built-in **Amiibo NFC Shelf** with physical iPhone scanning.

## Mii Studio

Find **Mii Studio & 3D Assets** in **Settings › Player** (Mac and iOS), via the **Profile Card**, or by searching `mii`, `avatar`, or `miimodel` in Quick Jump (`⌘K`) / iOS Quick Hub.

### Creating & Editing Miis (Zero Firmware Required)
- Create up to **100 Miis** per database alongside the 6 built-in Switch defaults.
- Full **9-category split-stage editor**: **Profile**, **Face**, **Hair**, **Eyes**, **Brows**, **Nose**, **Mouth**, **Facial Hair**, and **Glasses & Mole** — with instant **Randomize** and automatic `CharInfoRaw::Verify` sanitization matching Switch hardware rules.
- Mark any Mii as your **Primary Mii**: it is used as the default player Mii in games and automatically signs scanned Amiibos as their owner.
- **Use as Avatar:** exports a compliant `256×256` baseline JPEG (`<= 128 KiB`) straight to your NX 18 Profile picture.

### Importing Existing Miis
Import directly from files or paste codes — all key-free:

| Format | Size / Form | Notes |
| --- | --- | --- |
| Switch `CharInfo` | `.charinfo` (`88 B`) | Canonical Switch format |
| Switch `CoreData` / `StoreData` | `48 B` / `68 B` | Automatically expanded & sanitized |
| 3DS / Wii U Mii | `.mii` / `.cfsd` (`92 B` / `96 B`, LE & BE) | Mapped via `Ver3CommonColorTable` |
| Mii Studio Code | `92`-hex raw / `94`-hex obfuscated | Paste straight into **Import Code / File…** |

### Optional 3D `MiiModel` Assets (`0100000000000802`)
Out of the box, NX 18 uses its crisp **2D vector portrait renderer** in Beam and safe stand-in shapes in games. To unlock live **3D SceneKit previews** and full **3D Mii heads inside games**:

1. Dump your own Switch firmware's `MiiModel` System Data (`0100000000000802`) — NX 18 never bundles Nintendo firmware assets.
2. In **Mii Studio & 3D Assets**, import **any** of these sources:
   - A pre-extracted folder containing the 6 `.dat` files (`NXTextureLowLinear.dat`, `NXTextureLowSRGB.dat`, `NXTextureMidLinear.dat`, `NXTextureMidSRGB.dat`, `ShapeMid.dat`, `ShapeHigh.dat`) — **no keys needed**
   - A single `.nca` or `.nsp`
   - A firmware folder (including `<id>.nca/00`)
   - A firmware `.zip` archive (ZIP32 or ZIP64, Stored or Deflate)
3. On Mac Beam, `nx18-fast extract-mii-model` validates and installs the 6 files (rejecting stand-ins). On iOS Beam, the Rust C-ABI (`nx18_extract_mii_model`) extracts them directly using `prod.keys` from your Keychain Vault (automatically cleaned from temp storage immediately after extraction), **or** pull them over Wi-Fi from your paired Mac with one tap.

### Cross-Device Sync & In-Game Applet Overlays
- **Storage & Sync:** Miis are stored in `Miis/database.json` (tombstone-backed conflict-free ledger) and atomic `"NXM1"` `Miis/charinfo.db`. Syncs automatically through your iCloud **NX 18 folder** (`Miis/`) and **Beam Sync** (`GET/POST /api/v1/miis`). Standalone IPA exports embed `NX18MiiSeed`.
- **In-Game Mii Applet:** when a game calls `nn::mii::AppendMii`, `EditAndUpdateMii`, or `ShowMiiEdit`, the host opens a native in-game Mii Studio overlay (AppKit modal on Mac; UIKit/SwiftUI sheet on iOS while keeping the guest clock running).

## Amiibo NFC Shelf

Open **Settings › Storage & Amiibo** on Mac or iOS to manage your Amiibo collection:

- **Physical NFC Tag Scanning (iPhone):** tap **Scan Amiibo** and hold any physical Amiibo figure near the top of your iPhone. In X3.0, `com.apple.developer.nfc.readersession.formats` (`["TAG"]`) is decoupled from Apple's restricted `LAN multicast` entitlement, so NFC scanning works cleanly on paid Apple Developer installs.
- **`.bin` Library:** import your own legally dumped `.bin` Amiibo files onto your shelf.
- **Primary Mii Ownership:** when a game writes or reads Amiibo registration data, NX 18 supplies your **Primary Mii** from `dm_mii_default_charinfo`.
- **In-Game Switching:** tap an Amiibo from the in-game menu during play to place or remove it from the virtual NFC reader.
