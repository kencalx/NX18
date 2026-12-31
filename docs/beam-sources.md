# Beam mod sources

**NX 18 Beam** can download switchable mods from **sources** — HTTPS JSON manifests published by mod authors or maintainers.

- Beam ships with **no built-in sources**. NX 18 hosts no mods.
- Beam accepts only **frame-rate** and **Ultrawide** code patches (`.ips`, `.ips32`, `.pchtxt`) — never RomFS assets, textures, audio, or executables.
- Mods are strictly for games you legally own and acquired.

## Format (version 1)

```json
{
  "beam_source": 1,
  "name": "Example Patches",
  "maintainer": "Author name",
  "homepage": "https://example.org/patches",
  "mods": [
    {
      "id": "example.game.60fps",
      "title_id": "0100000000010000",
      "build_ids": ["0123456789ABCDEF"],
      "kind": "framerate",
      "variant": "60 fps",
      "version": "1.3",
      "author": "Author name",
      "license": "MIT",
      "homepage": "https://example.org/patches/game",
      "download": "https://example.org/patches/game-60fps-1.3.zip",
      "sha256": "<64 hex digits of the download>",
      "size": 4096,
      "notes": "Needs version 1.2.0"
    }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `beam_source` | Format version (`1`). Newer unsupported versions are rejected. |
| `name`, `maintainer`, `homepage` | Displayed before the user saves the source. |
| `mods[].id` | Unique ID within the source. |
| `mods[].title_id` | 16-hex-digit Switch/Switch 2 title ID. |
| `mods[].build_ids` | Matching 16-hex-digit `main` build IDs (same prefix cheat files use). |
| `mods[].kind` | `framerate` or `ultrawide` only. |
| `mods[].variant` | Human-readable label (e.g. `60 fps`). |
| `mods[].author`, `license`, `homepage`, `version` | Attribution shown alongside the mod. |
| `mods[].download` | HTTPS URL to a `.zip` or single patch file. |
| `mods[].sha256` | Required SHA-256 digest checked before keeping the download. |
| `mods[].size`, `notes` | Optional metadata shown in Beam. |

## Verification & Safety

1. **Build ID match:** only offered for the exact game version being built.
2. **Download check:** HTTPS only with strict SHA-256 verification.
3. **Contents filter:** accepts only `.ips`, `.ips32`, `.pchtxt`, and `.txt`/`.md` readme/license files; rejects `romfs/`, executables, symlinks, path traversal, and oversized archives.
4. **Packer enforcement:** code caves and iOS-unsafe jumps are stripped during build; conflicts with NX 18's own patches are refused and reported.

## Storage & Usage

- Stored in `~/Library/Application Support/NX 18 Beam/Mods/<title ID>/` (never inside your game dump folder) with `beam-mod.json` attribution.
- Named `60 FPS - <author>` or `Ultrawide - <author>` so the packer exposes them as **High frame rate** and **Ultrawide** Gate toggles (passed via `--mods`).
- Mac Beam automatically backs up your save before the first launch after a mod change.
- In X3.0, mods applied during Mac or on-device `.nx` Virtual Cart builds carry straight into the cart's switchable variants.

## Privacy

Beam fetches a source only when you add it, open a game's **Mods** panel, or click **Check for Mod Updates**. Requests use the generic user agent `NX18-Beam` with no identifying headers.
