#!/usr/bin/env python3
"""Build-time RomFS overlay layering and Mods.bundle staging (--romfs-overlay, upstream 4130f469f9).

Supports repeatable or colon-separated --romfs-overlay folders in first-wins priority order:
  - resolve_overlays(cli_dirs): validate and resolve overlay directories in priority order
  - layer_tree(base_dir, overlay_dirs): compute first-wins relative-path -> source-file map
  - stage_mods_bundle(overlay_dirs, dst): pack overlays as 000, 001, ... (Mods.bundle/mods/<NNN> layout)
  - materialize_overlay(base_dir, overlay_dirs, dst_dir, pack_dst=...): merge base + overlays with
    first-wins precedence and optionally pack with dm/tools/romfs_image.py (compatible with w65_phase1's
    romfs_image.pack(src, dst, reuse=False, zstd=False, level=3, lz4=False) signature)."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import romfs_image


class Error(ValueError):
    pass


def resolve_overlays(cli_dirs: list[Path | str] | tuple[Path | str, ...] | str | None) -> list[Path]:
    """Validate and resolve --romfs-overlay directories in first-wins priority order.

    Accepts a single colon-separated string or a sequence of strings/Paths (repeatable or :-separated).
    Raises Error if any specified directory does not exist."""
    if not cli_dirs:
        return []
    raw_items = [cli_dirs] if isinstance(cli_dirs, (str, Path)) else list(cli_dirs)
    resolved: list[Path] = []
    for item in raw_items:
        for part in str(item).split(':'):
            if not part:
                continue
            p = Path(part).expanduser().resolve()
            if not p.is_dir():
                raise Error(f'no such RomFS overlay folder: {part}')
            resolved.append(p)
    return resolved


def _walk_visible_files(root: Path) -> list[tuple[str, Path]]:
    out: list[tuple[str, Path]] = []
    for cur, subdirs, filenames in os.walk(root):
        subdirs[:] = sorted(n for n in subdirs if not n.startswith('.'))
        for name in sorted(n for n in filenames if not n.startswith('.')):
            src = Path(cur) / name
            if src.is_file():
                rel = src.relative_to(root).as_posix()
                out.append((rel, src))
    return out


def layer_tree(base_dir: Path | str | None, overlay_dirs: list[Path | str] | tuple[Path | str, ...] | str | None) -> dict[str, Path]:
    """Return {relative_posix_path: source_path} with first-wins overlay precedence over base_dir."""
    overlays = resolve_overlays(overlay_dirs)
    merged: dict[str, Path] = {}
    for ov in overlays:
        for rel, src in _walk_visible_files(ov):
            merged.setdefault(rel, src)
    if base_dir is not None:
        base = Path(base_dir).expanduser().resolve()
        if not base.is_dir():
            raise Error(f'no such base RomFS folder: {base_dir}')
        for rel, src in _walk_visible_files(base):
            merged.setdefault(rel, src)
    return dict(sorted(merged.items()))


def stage_mods_bundle(overlay_dirs: list[Path | str] | tuple[Path | str, ...] | str | None, dst: Path | str) -> list[Path]:
    """Copy resolved overlay folders into dst/000, dst/001, ... preserving first-wins order."""
    overlays = resolve_overlays(overlay_dirs)
    out = Path(dst)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)
    staged: list[Path] = []
    for idx, src in enumerate(overlays):
        slot = out / f'{idx:03d}'
        slot.mkdir(parents=True, exist_ok=True)
        for rel, fpath in _walk_visible_files(src):
            target = slot / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(fpath, target)
        staged.append(slot)
    return staged


def materialize_overlay(
    base_dir: Path | str | None,
    overlay_dirs: list[Path | str] | tuple[Path | str, ...] | str | None,
    dst_dir: Path | str,
    *,
    pack_dst: Path | str | None = None,
    reuse: bool = False,
    zstd: bool = False,
    level: int = 3,
    lz4: bool = False,
) -> dict[str, Path]:
    """Write the layered base + overlay tree into dst_dir (first overlay wins) and optionally pack a RomFS image."""
    mapping = layer_tree(base_dir, overlay_dirs)
    out = Path(dst_dir)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)
    for rel, src in mapping.items():
        target = out / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, target)
    if pack_dst is not None:
        romfs_image.pack(str(out), str(pack_dst), reuse=reuse, zstd=zstd, level=level, lz4=lz4)
    return mapping


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description='Layer --romfs-overlay mod folders (first wins) at build time')
    ap.add_argument('--base', help='base RomFS root folder')
    ap.add_argument('--romfs-overlay', action='append', default=[], help='overlay RomFS root folder(s), repeatable or :-separated (first wins)')
    ap.add_argument('--out', help='destination folder for materialized layered RomFS tree')
    ap.add_argument('--mods-bundle', help='destination mods/ folder to stage numbered 000, 001, ... overlay slots')
    ap.add_argument('--pack-image', help='optional output .img path packed via dm/tools/romfs_image.py')
    ap.add_argument('--zstd', action='store_true', help='pack image with Zstd compression')
    ap.add_argument('--lz4', action='store_true', help='pack image with LZ4 compression')
    ap.add_argument('--level', type=int, default=3, help='Zstd compression level (default: 3)')
    a = ap.parse_args(argv)
    try:
        if a.mods_bundle:
            stage_mods_bundle(a.romfs_overlay, a.mods_bundle)
        if a.out:
            materialize_overlay(a.base, a.romfs_overlay, a.out, pack_dst=a.pack_image, zstd=a.zstd, level=a.level, lz4=a.lz4)
        elif a.pack_image:
            raise Error('--pack-image requires --out')
    except Error as e:
        print(f'[RED] romfs_overlay: {e}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
