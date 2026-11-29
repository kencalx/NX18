# Minecraft: Nintendo Switch Edition (`01006BD001E06000`)

4J Studios' edition for the original Switch, update 1.0.17 (`v1114112`) over the base NSP. Nintendo SDK 4.4.1 and NVN. A profile from upstream NXNative (`49998bfe2`; MIT): on upstream's M4 Pro Mac (macOS 27.2.1) the game booted with sound, took a custom world name, generated an offline Survival world, saved it and loaded it again; at the spawn point the 1920×1080 picture ran at about 60 fps and the footprint settled near 1.08 GiB. Not run on NX 18 yet.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build (update 1.0.17, `v1114112`, `main` `5176e298…`); the standalone base version is not registered.
- iPhone and iPad: untested anywhere. The heap layout asks for a 3.25 GiB heap region (`app_pool 0xCD500000`); check the log's `[mem] guest memory` line and the footprint first.

## What it needs

- The NPDM declares no system resource, so the profile reports virtual address memory disabled (`sys_resource 0x0`). The game's 3.14 GiB heap request fits the 3.25 GiB heap region of the 4 GiB guest block.
- Upstream's `shader_split.py` found 12 vertex and 18 pixel shaders in `main`; its chain built all 30 for the Mac and iOS. NX 18's split has not run on this game yet, so the profile has no shader tables of its own: each build takes them from its own split (`tables_from split`).
- The SDK's older VammManager functions match the shared SDK rewrite rules; the game has no rewriter patches of its own.
- Upstream packed it with 38 add-ons, and its Mac boot log shows their RomFS images opening.

## Found on this game

- Naming a world uses the SDK 4 software keyboard argument, whose work buffer pointer is at `+0x400`. [The software keyboard reads the SDK's work buffer](../../../docs/reference/services.md#the-software-keyboard-reads-the-sdks-work-buffer)

## Mac route

Choose **Play Game**, then **Continue playing offline**. Press B to dismiss the newer-edition notice if it appears. In the **Create** tab, choose **Create New World** and select the name field to open the keyboard (`DM_KBD=<name>` types it for an unattended run). Leave **Online Game** unchecked.

## Open

- Any run on NX 18 (Mac or phone).
- Upstream's open items: opening the world list logs an unbound vertex uniform slot (`cb4` in `a07ba81da2a7501a`), with no defect seen ([An unbound uniform slot reads the zero bank](../../../docs/reference/rendering.md#an-unbound-uniform-slot-reads-the-zero-bank)); online play and local multiplayer are untested.
