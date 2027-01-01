#!/usr/bin/env python3
"""Virtual Carts 2.0 orchestrator for NX 18.

Builds, enriches, and fast-loads playable `.nx` archives carrying an embedded
`nx18/` tree (manifest, media, cheats, and per-version rewritten modules,
profile tables, optional JIT captures, and precompiled Mac/iOS Metal shader
library images).

Subcommands:
  build-playable-cart   Pack source packages (if needed), build Mac/iOS artifacts
                        with scripts/build_ipa_from_nsp.py, stage nx18/, and seal
                        it into the .nx via `nx18-fast enrich-nx`.
  enrich-cart           Overlay updated media/cheats (and optional updates/DLCs)
                        onto an existing .nx without rebuilding shaders.
  load-mac              Open an .nx with pack_nx.Nx, materialize virtual
                        (DMROMFSN) or unpacked RomFS, and pack <Game>.app on the
                        fast path when nx18/manifest.json matches DMSH_CHAIN;
                        otherwise self-heal via build_ipa_from_nsp.py.
"""
from __future__ import annotations

import argparse
import datetime as dt
import fnmatch
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Callable

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SCRIPTS_DIR = REPO / "scripts"
GAMES_DIR = REPO / "dm" / "games"

if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
if str(GAMES_DIR) not in sys.path:
    sys.path.insert(0, str(GAMES_DIR))

MANIFEST_SCHEMA = 1
CHAIN_HEADER_REL = Path("dm/gfx/nvn/dmsh_chain.h")
CHAIN_RE = re.compile(r'^\s*#\s*define\s+DMSH_CHAIN\s+"([0-9a-fA-F]+)"', re.M)

EXCLUDED_PROFILE_TSVS = frozenset({
    "smoke.tsv",
    "bench.tsv",
    "validated.tsv",
    "usage.tsv",
    "shader_seen.tsv",
    "gl_capture.tsv",
    "vk_capture.tsv",
})


def is_runtime_profile_file(name: str) -> bool:
    """Return True for profile files that affect runtime or shader compilation."""
    if is_detritus(name) or name == "README.md" or name in EXCLUDED_PROFILE_TSVS:
        return False
    if name in ("game.tsv", "patches.py", "profile.json", "runtime_profile.json", "launcher.json"):
        return True
    return name.endswith((".tsv", ".tsv.gz"))

PATCHED_PATTERNS = (
    "*.patched.bin",
    "*.fixups.tsv",
    "*.gates.*",
    "*.cuts.tsv",
    "*.obs.tsv",
    "*.changed.tsv",
    "*.variants",
    "nro.tsv",
    "mods.tsv",
)

MEDIA_SETTLED_FILES = (
    "art.jpg",
    "art.png",
    "hero.jpg",
    "hero.png",
    "art_video.mp4",
    "art_video.mov",
    "art_focus.json",
    "logo.png",
    "icon.png",
    "icon.jpg",
    "icon.jpeg",
    "about.json",
    "facts.json",
    "manual.pdf",
    "cart_design.json",
    "cart_label.jpg",
    "cart_banner.png",
)

DETRITUS_NAMES = frozenset({".DS_Store"})


class ToolError(RuntimeError):
    """Expected operational error reported cleanly to CLI callers."""


def is_detritus(name: str) -> bool:
    """Return True for macOS Finder / AppleDouble metadata files to skip."""
    return name in DETRITUS_NAMES or name.startswith("._")


def utc_now_iso() -> str:
    """Return current UTC timestamp in ISO-8601 format."""
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


class Reporter:
    """Emits Mac Beam BuildEvent-compatible JSON lines or plain text logs."""

    def __init__(self, mode: str = "text", stream: Any = None) -> None:
        if mode not in ("json", "text"):
            raise ValueError(f"unsupported progress mode: {mode!r}")
        self.mode = mode
        self.stream = stream if stream is not None else sys.stdout

    def _emit(self, payload: dict[str, Any]) -> None:
        self.stream.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.stream.flush()

    def stage(self, k: int, n: int, name: str, step: str = "") -> None:
        if self.mode == "json":
            self._emit({"ev": "stage", "k": int(k), "n": int(n), "name": name, "step": step})
        else:
            suffix = f" · {step}" if step else ""
            self.stream.write(f"[{k}/{n}] {name}{suffix}\n")
            self.stream.flush()

    def progress(
        self,
        k: int,
        name: str,
        step: str,
        frac: float | None,
        *,
        done: float | None = None,
        total: float | None = None,
        unit: str | None = None,
        est: bool | None = None,
        note: str | None = None,
        eta: float | None = None,
        elapsed: float | None = None,
        rate_bps: float | None = None,
        blocks: int | None = None,
        dedup_saved_bytes: int | None = None,
    ) -> None:
        clamped = None if frac is None else max(0.0, min(1.0, float(frac)))
        if self.mode == "json":
            payload: dict[str, Any] = {"ev": "progress", "k": int(k), "name": name, "step": step, "frac": clamped}
            if done is not None:
                payload["done"] = done
            if total is not None:
                payload["total"] = total
            if unit is not None:
                payload["unit"] = unit
            if est is not None:
                payload["est"] = bool(est)
            if note is not None:
                payload["note"] = note
            if eta is not None:
                payload["eta"] = eta
            if elapsed is not None:
                payload["elapsed"] = elapsed
            if rate_bps is not None:
                payload["rate_bps"] = rate_bps
            if blocks is not None:
                payload["blocks"] = int(blocks)
            if dedup_saved_bytes is not None:
                payload["dedup_saved_bytes"] = int(dedup_saved_bytes)
            self._emit(payload)
        else:
            pct = f" ({clamped * 100:.0f}%)" if clamped is not None else ""
            self.stream.write(f"  [{k}] {name} · {step}{pct}\n")
            self.stream.flush()

    def say(self, msg: str) -> None:
        if self.mode == "json":
            self._emit({"ev": "say", "msg": msg})
        else:
            self.stream.write(f"{msg}\n")
            self.stream.flush()

    def game(
        self,
        *,
        title_id: str,
        name: str,
        version: str,
        bundle_id: str,
        out: str | None,
        icon: str | None,
        build: str | None = None,
    ) -> None:
        if self.mode == "json":
            self._emit(
                {
                    "ev": "game",
                    "title_id": title_id,
                    "name": name,
                    "version": version,
                    "bundle_id": bundle_id,
                    "out": out,
                    "icon": icon,
                    "build": build,
                }
            )
        else:
            out_s = f" -> {out}" if out else ""
            self.stream.write(f"game: {title_id} {name} {version} ({bundle_id}){out_s}\n")
            self.stream.flush()


# ---- Pure / unit-testable contract helpers ----

def read_dmsh_chain(repo: Path) -> str:
    """Parse DMSH_CHAIN from dm/gfx/nvn/dmsh_chain.h."""
    header = Path(repo) / CHAIN_HEADER_REL
    if not header.is_file():
        raise FileNotFoundError(f"shader chain header not found: {header}")
    text = header.read_text(encoding="utf-8")
    m = CHAIN_RE.search(text)
    if not m:
        raise ValueError(f"DMSH_CHAIN macro not found in {header}")
    return m.group(1)


def build_runtime_profile_json(profile_dir: Path, title_id: str) -> dict[str, Any]:
    """Read game.tsv key-value rows into a structured runtime_profile.json dict."""
    tsv = Path(profile_dir) / "game.tsv"
    if not tsv.is_file():
        raise FileNotFoundError(f"game.tsv not found in profile directory: {profile_dir}")
    norm_tid = title_id.strip().upper()
    keys: dict[str, str] = {}
    rows: dict[str, list[list[str]]] = {}
    builds: dict[str, dict[str, str]] = {}

    for raw_line in tsv.read_text(encoding="utf-8").splitlines():
        if not raw_line.strip() or raw_line.lstrip().startswith("#"):
            continue
        parts = [c.strip() for c in raw_line.split("\t")]
        key = parts[0]
        vals = parts[1:]
        rows.setdefault(key, []).append(vals)
        if key not in keys:
            keys[key] = "\t".join(vals)
        if key == "build" and len(vals) >= 2:
            ver, disp, *mod_pairs = vals
            entry: dict[str, str] = {"display": disp}
            for item in mod_pairs:
                if "=" in item:
                    mod_name, bid = item.split("=", 1)
                    entry[mod_name.strip()] = bid.strip()
            builds[ver] = entry

    return {
        "schema": MANIFEST_SCHEMA,
        "title_id": norm_tid or keys.get("title_id", "").upper(),
        "name": keys.get("name", ""),
        "graphics_api": "nvn",
        "depth_mode": keys.get("depth_mode", ""),
        "romfs_marker": keys.get("romfs_marker", ""),
        "modules": keys.get("modules", "").split() if keys.get("modules") else [],
        "builds": builds,
        "keys": keys,
        "rows": rows,
    }


def build_canonical_profile_json(profile_dir: Path, title_id: str) -> dict[str, Any] | None:
    """Build canonical dm/profile.json matching dm/host/runtime_profile.c via game.runtime_dict(g)."""
    pdir = Path(profile_dir)
    if not (pdir / "game.tsv").is_file():
        return None
    tid = title_id.strip().upper()
    if not tid or len(tid) != 16:
        return None
    try:
        import game as gamemod
        with tempfile.TemporaryDirectory(prefix="nx18_prof_") as td:
            tmp_tid = Path(td) / tid
            _copy_tree_filtered(pdir, tmp_tid)
            g = gamemod.Game(tmp_tid)
            return gamemod.runtime_dict(g)
    except (OSError, ValueError, KeyError, SystemExit):
        return None


def build_playable_manifest(
    chain: str,
    default_version: str,
    versions: dict[str, dict[str, Any]],
    media_files: list[str],
    cheat_files: list[str],
    *,
    built_at: str | None = None,
) -> dict[str, Any]:
    """Construct an NxPlayableManifest (schema 1) dictionary."""
    return {
        "schema": MANIFEST_SCHEMA,
        "dmsh_chain": str(chain),
        "built_at": built_at or utc_now_iso(),
        "default_version": default_version,
        "versions": versions,
        "media_files": sorted(set(media_files)),
        "cheat_files": sorted(set(cheat_files)),
    }


def can_use_fast_path(
    manifest: dict[str, Any] | None,
    current_chain: str,
    version_tag: str,
    need_mac_shaders: bool = True,
) -> bool:
    """Return True iff manifest allows skipping shader/patch rebuild for version_tag."""
    if not isinstance(manifest, dict):
        return False
    if manifest.get("schema") != MANIFEST_SCHEMA:
        return False
    if not current_chain or manifest.get("dmsh_chain") != current_chain:
        return False
    versions = manifest.get("versions")
    if not isinstance(versions, dict):
        return False
    entry = versions.get(version_tag)
    if not isinstance(entry, dict):
        return False
    if not entry.get("has_patched") or not entry.get("has_profile"):
        return False
    if need_mac_shaders and not entry.get("has_mac_shaders"):
        return False
    return True


def _copy_file_data(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


def _copy_tree_filtered(
    src_dir: Path,
    dst_dir: Path,
    *,
    file_predicate: Callable[[Path], bool] | None = None,
) -> list[str]:
    copied: list[str] = []
    if not src_dir.is_dir():
        return copied
    for root, dirs, files in os.walk(src_dir):
        dirs[:] = sorted(d for d in dirs if not is_detritus(d))
        root_p = Path(root)
        for fname in sorted(files):
            if is_detritus(fname):
                continue
            src = root_p / fname
            if not src.is_file():
                continue
            rel = src.relative_to(src_dir).as_posix()
            if file_predicate is not None and not file_predicate(src):
                continue
            _copy_file_data(src, dst_dir / rel)
            copied.append(rel)
    return copied


def _collect_rel_files(root_dir: Path) -> list[str]:
    out: list[str] = []
    if not root_dir.is_dir():
        return out
    for root, dirs, files in os.walk(root_dir):
        dirs[:] = sorted(d for d in dirs if not is_detritus(d))
        root_p = Path(root)
        for fname in sorted(files):
            if is_detritus(fname):
                continue
            p = root_p / fname
            if p.is_file():
                out.append(p.relative_to(root_dir).as_posix())
    return sorted(out)


def _matches_patched(name: str) -> bool:
    return any(fnmatch.fnmatch(name, pat) for pat in PATCHED_PATTERNS)


def _canonical_exefs_sort_key(mod: str) -> tuple[int, int, str]:
    if mod == "rtld":
        return (0, 0, mod)
    if mod == "main":
        return (1, 0, mod)
    if mod.startswith("subsdk"):
        suffix = mod[len("subsdk"):]
        if suffix.isdigit():
            return (2, int(suffix), mod)
        return (3, 0, mod)
    if mod == "sdk":
        return (4, 0, mod)
    return (5, 0, mod)


def _resolve_canonical_modules(
    candidates: list[str],
    *,
    profile_dir: Path | None = None,
    patched_dir: Path | None = None,
) -> list[str]:
    """Derive canonical ExeFS module list, preferring game.tsv and excluding nro.tsv NRO stems."""
    cand_set = set(candidates)
    if not cand_set:
        return []
    # 1. Prefer ordered `modules` row in game.tsv when present
    if profile_dir is not None and (profile_dir / "game.tsv").is_file():
        try:
            for raw in (profile_dir / "game.tsv").read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                parts = [c.strip() for c in line.split("\t")]
                if parts[0] == "modules" and len(parts) >= 2:
                    ordered = [m for m in " ".join(parts[1:]).split() if m in cand_set]
                    if ordered:
                        return ordered
        except OSError:
            pass
    # 2. Exclude NRO stems listed in nro.tsv (dynamic libraries are NOT main ExeFS modules)
    nro_stems: set[str] = set()
    if patched_dir is not None and (patched_dir / "nro.tsv").is_file():
        try:
            for raw in (patched_dir / "nro.tsv").read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                stem = line.split("\t", 1)[0].strip()
                if stem:
                    nro_stems.add(stem)
        except OSError:
            pass
    filtered = [m for m in cand_set if m not in nro_stems]
    return sorted(filtered, key=_canonical_exefs_sort_key)


def _write_cartridge_framework_plist(fw_dir: Path, title_id: str, version_str: str) -> None:
    tid = title_id.strip().upper()
    fw_name = f"Game_{tid}"
    plist = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0">\n'
        "<dict>\n"
        f"  <key>CFBundleExecutable</key><string>{fw_name}</string>\n"
        f"  <key>CFBundleIdentifier</key><string>com.nx18.cartridge.{tid}</string>\n"
        f"  <key>CFBundleName</key><string>{fw_name}</string>\n"
        "  <key>CFBundlePackageType</key><string>FMWK</string>\n"
        f"  <key>CFBundleShortVersionString</key><string>{version_str or '1.0.0'}</string>\n"
        "  <key>CFBundleVersion</key><string>1</string>\n"
        "  <key>MinimumOSVersion</key><string>27.2</string>\n"
        "</dict>\n"
        "</plist>\n"
    )
    (fw_dir / "Info.plist").write_text(plist, encoding="utf-8")


def stamp_ios_team_signature(
    nx18_fast: Path,
    patched_dir: Path,
    modules: list[str],
    title_id: str,
    version_str: str,
    out_sigs_dir: Path,
    *,
    identity: str,
    team_id: str = "",
    signed_mode: str = "xcode-team",
    keychain: Path | None = None,
    jit_dir: Path | None = None,
) -> dict[str, Any]:
    """Emit deterministic iOS cartridge dylib from staged patched/, sign via /usr/bin/codesign
    in /tmp, and encode a public NXCSPAT2 detached signature delta (<TEAM_ID>.nxcs)."""
    tid = title_id.strip().upper()
    if not tid or not modules:
        raise ToolError("cannot stamp iOS signature without title_id and modules")
    ident = identity.strip()
    if not ident:
        raise ToolError("empty --ios-sign-identity")

    jit_file: str | None = None
    if jit_dir is not None and Path(jit_dir).is_dir():
        jfiles = sorted(p for p in Path(jit_dir).iterdir() if p.is_file() and not is_detritus(p.name))
        if jfiles:
            jit_file = str(jfiles[0])

    fw_name = f"Game_{tid}"
    bundle_id = f"com.nx18.cartridge.{tid}"
    with tempfile.TemporaryDirectory(prefix="nx18_sign_") as td:
        tmp_root = Path(td)
        fw_dir = tmp_root / f"{fw_name}.framework"
        fw_dir.mkdir(parents=True, exist_ok=True)
        fw_bin = fw_dir / fw_name

        spec_path = tmp_root / "cart_spec.json"
        spec_path.write_text(
            json.dumps(
                {
                    "patched_dir": str(Path(patched_dir).resolve()),
                    "modules": list(modules),
                    "tag": "",
                    "jit_path": jit_file,
                    "install_name": f"@rpath/{fw_name}.framework/{fw_name}",
                    "out_dylib_path": str(fw_bin),
                    "min_ios": "27.2",
                }
            )
            + "\n",
            encoding="utf-8",
        )
        r_emit = subprocess.run(
            [str(nx18_fast), "cartridge-dylib", "--spec", str(spec_path)],
            capture_output=True,
            text=True,
            errors="replace",
        )
        if r_emit.returncode != 0 or not fw_bin.is_file():
            raise ToolError(
                f"nx18-fast cartridge-dylib failed ({r_emit.returncode}): "
                f"{(r_emit.stderr or r_emit.stdout).strip()}"
            )
        _write_cartridge_framework_plist(fw_dir, tid, version_str)

        cs_cmd = [
            "/usr/bin/codesign",
            "--force",
            "--sign",
            ident,
            "--identifier",
            bundle_id,
            "--timestamp=none",
        ]
        if keychain is not None:
            cs_cmd += ["--keychain", str(Path(keychain).resolve())]
        cs_cmd.append(str(fw_dir))
        r_cs = subprocess.run(cs_cmd, capture_output=True, text=True, errors="replace")
        if r_cs.returncode != 0:
            raise ToolError(
                f"codesign failed ({r_cs.returncode}): {(r_cs.stderr or r_cs.stdout).strip()}"
            )

        r_ver = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", str(fw_dir)],
            capture_output=True,
            text=True,
            errors="replace",
        )
        if r_ver.returncode != 0:
            raise ToolError(
                f"codesign --verify failed ({r_ver.returncode}): "
                f"{(r_ver.stderr or r_ver.stdout).strip()}"
            )

        tmp_nxcs = tmp_root / "delta.nxcs"
        tmp_meta = tmp_root / "meta.json"
        r_enc = subprocess.run(
            [
                str(nx18_fast),
                "encode-nxcs",
                "--framework",
                str(fw_dir),
                "--signed-mode",
                signed_mode or "xcode-team",
                "--out",
                str(tmp_nxcs),
                "--meta-out",
                str(tmp_meta),
            ],
            capture_output=True,
            text=True,
            errors="replace",
        )
        if r_enc.returncode != 0 or not tmp_nxcs.is_file() or not tmp_meta.is_file():
            raise ToolError(
                f"nx18-fast encode-nxcs failed ({r_enc.returncode}): "
                f"{(r_enc.stderr or r_enc.stdout).strip()}"
            )
        meta = json.loads(tmp_meta.read_text(encoding="utf-8"))
        resolved_team = (team_id or meta.get("team_id") or "").strip().upper()
        if not resolved_team:
            raise ToolError(
                "could not determine Apple Team ID from signing certificate (pass --ios-sign-team)"
            )

        out_sigs_dir = Path(out_sigs_dir)
        out_sigs_dir.mkdir(parents=True, exist_ok=True)
        dst_nxcs = out_sigs_dir / f"{resolved_team}.nxcs"
        _copy_file_data(tmp_nxcs, dst_nxcs)
        return {
            "team_id": resolved_team,
            "authority": str(meta.get("authority") or ""),
            "lc_uuid": str(meta.get("lc_uuid") or ""),
            "signed_sha256": str(meta.get("signed_sha256") or ""),
            "cdhash": str(meta.get("cdhash") or ""),
            "expires_unix": int(meta.get("expires_unix") or 0),
            "signed_mode": str(signed_mode or meta.get("signed_mode") or "xcode-team"),
        }


def _stage_shader_lib(src: Path | None, dst_img: Path, chain: str) -> bool:
    if src is None:
        return False
    src_p = Path(src)
    if src_p.is_file():
        _copy_file_data(src_p, dst_img)
        return True
    img_beside = src_p.with_name(src_p.name + ".img") if not src_p.name.endswith(".img") else src_p
    if img_beside.is_file():
        _copy_file_data(img_beside, dst_img)
        return True
    if src_p.is_dir():
        dst_img.parent.mkdir(parents=True, exist_ok=True)
        try:
            import shader_lib
            shader_lib.subset(src_p, str(dst_img))
            return dst_img.is_file()
        except Exception as exc:
            raise ToolError(f"failed to pack shader library directory {src_p} for b-{chain}: {exc}") from exc
    return False


def stage_nx18_tree(
    out_dir: Path,
    *,
    chain: str,
    default_version: str,
    versions: dict[str, dict[str, Any]],
    preserve_versions: dict[str, dict[str, Any]] | None = None,
    media_sources: dict[str, Path] | None = None,
    media_dir: Path | None = None,
    cheats_dir: Path | None = None,
    built_at: str | None = None,
) -> Path:
    """Assemble a clean nx18/ tree at out_dir, skipping .DS_Store/._*, and write manifest.json."""
    out_dir = Path(out_dir)
    out_dir.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir = out_dir.with_name(f".{out_dir.name}.partial-{os.getpid()}")
    shutil.rmtree(tmp_dir, ignore_errors=True)
    tmp_dir.mkdir(parents=True, exist_ok=True)

    try:
        # 1. media/
        media_out = tmp_dir / "media"
        media_out.mkdir(parents=True, exist_ok=True)
        if media_dir is not None and Path(media_dir).is_dir():
            _copy_tree_filtered(Path(media_dir), media_out)
        if media_sources:
            for rel_name, src_path in sorted(media_sources.items()):
                if src_path is None:
                    continue
                src_p = Path(src_path)
                if not src_p.is_file() or is_detritus(src_p.name):
                    continue
                norm_rel = Path(rel_name).as_posix().lstrip("/")
                if any(is_detritus(part) for part in Path(norm_rel).parts):
                    continue
                _copy_file_data(src_p, media_out / norm_rel)
        media_files = _collect_rel_files(media_out)

        # 2. cheats/
        cheats_out = tmp_dir / "cheats"
        cheats_out.mkdir(parents=True, exist_ok=True)
        if cheats_dir is not None and Path(cheats_dir).is_dir():
            _copy_tree_filtered(Path(cheats_dir), cheats_out)
        cheat_files = _collect_rel_files(cheats_out)

        # 3. versions/v<N>/
        manifest_versions: dict[str, dict[str, Any]] = {}
        if preserve_versions:
            for prev_tag, prev_entry in sorted(preserve_versions.items()):
                if prev_tag not in versions and isinstance(prev_entry, dict):
                    manifest_versions[prev_tag] = dict(prev_entry)
        for ver_tag, spec in sorted(versions.items()):
            ver_out = tmp_dir / "versions" / ver_tag
            ver_out.mkdir(parents=True, exist_ok=True)

            # Parse version number
            ver_num = spec.get("version")
            if ver_num is None:
                ver_num = int(ver_tag[1:]) if ver_tag.startswith("v") and ver_tag[1:].isdigit() else 0

            # profile/
            prof_out = ver_out / "profile"
            has_profile = bool(spec.get("has_profile", False))
            profile_dir = Path(spec["profile_dir"]) if spec.get("profile_dir") else None
            if profile_dir is not None and profile_dir.is_dir():
                prof_out.mkdir(parents=True, exist_ok=True)
                for cand in sorted(profile_dir.iterdir()):
                    if cand.is_file() and is_runtime_profile_file(cand.name):
                        _copy_file_data(cand, prof_out / cand.name)
                if (prof_out / "game.tsv").is_file():
                    tid = str(spec.get("title_id") or "")
                    if not (prof_out / "profile.json").is_file():
                        canon = build_canonical_profile_json(prof_out, tid)
                        if canon is not None:
                            (prof_out / "profile.json").write_text(
                                json.dumps(canon, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                            )
                    if not (prof_out / "runtime_profile.json").is_file():
                        rp = build_runtime_profile_json(prof_out, tid)
                        (prof_out / "runtime_profile.json").write_text(
                            json.dumps(rp, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                        )
                has_profile = (prof_out / "game.tsv").is_file() or (prof_out / "profile.json").is_file() or (prof_out / "runtime_profile.json").is_file()
            launcher_json = Path(spec["launcher_json"]) if spec.get("launcher_json") else None
            if launcher_json is not None and launcher_json.is_file():
                prof_out.mkdir(parents=True, exist_ok=True)
                _copy_file_data(launcher_json, prof_out / "launcher.json")

            # html/ (offline applet docs, optional)
            has_html = bool(spec.get("has_html", False))
            html_dir = Path(spec["html_dir"]) if spec.get("html_dir") else None
            if html_dir is not None and html_dir.is_dir():
                copied_html = _copy_tree_filtered(html_dir, ver_out / "html")
                has_html = bool(copied_html)

            # pso/<gpu_tag>/*.mtl4a (optional GPU-family-keyed pre-compiled Metal 4 PSO archives)
            pso_dir = Path(spec["pso_dir"]) if spec.get("pso_dir") else None
            if pso_dir is not None and pso_dir.is_dir():
                _copy_tree_filtered(
                    pso_dir,
                    ver_out / "pso",
                    file_predicate=lambda p: p.suffix.lower() in (".mtl4a", ".txt", ".tsv"),
                )

            # programs/p<N>/ (multi-program Switch 2 Editions, optional)
            staged_programs: list[str] = []
            programs_dir = Path(spec["programs_dir"]) if spec.get("programs_dir") else None
            if programs_dir is not None and programs_dir.is_dir():
                for child in sorted(programs_dir.iterdir()):
                    if not child.is_dir() or not child.name.startswith("p") or not child.name[1:].isdigit():
                        continue
                    copied_prog = _copy_tree_filtered(child, ver_out / "programs" / child.name)
                    if copied_prog:
                        staged_programs.append(child.name[1:])

            # patched/
            patched_out = ver_out / "patched"
            has_patched = bool(spec.get("has_patched", False))
            staged_modules: list[str] = list(spec.get("modules") or [])
            patched_dir = Path(spec["patched_dir"]) if spec.get("patched_dir") else None
            if patched_dir is not None and patched_dir.is_dir():
                copied_patched = _copy_tree_filtered(
                    patched_dir,
                    patched_out,
                    file_predicate=lambda p, _pd=patched_dir: p.parent == _pd and _matches_patched(p.name),
                )
                has_patched = any(name.endswith(".patched.bin") for name in copied_patched)
                if not staged_modules:
                    raw_stems = [
                        name.removesuffix(".patched.bin")
                        for name in copied_patched
                        if name.endswith(".patched.bin")
                    ]
                    staged_modules = _resolve_canonical_modules(
                        raw_stems,
                        profile_dir=prof_out if prof_out.is_dir() else profile_dir,
                        patched_dir=patched_out,
                    )

            # jit/ (optional)
            has_jit = bool(spec.get("has_jit", False))
            jit_dir = Path(spec["jit_dir"]) if spec.get("jit_dir") else None
            if jit_dir is not None and jit_dir.is_dir():
                copied_jit = _copy_tree_filtered(jit_dir, ver_out / "jit")
                has_jit = bool(copied_jit)

            # signatures/ (optional public detached NXCSPAT2 team envelopes)
            ios_signatures: dict[str, dict[str, Any]] = {}
            if isinstance(spec.get("ios_signatures"), dict):
                ios_signatures = dict(spec["ios_signatures"])
            sigs_dir = Path(spec["signatures_dir"]) if spec.get("signatures_dir") else None
            if sigs_dir is not None and sigs_dir.is_dir():
                _copy_tree_filtered(
                    sigs_dir,
                    ver_out / "signatures",
                    file_predicate=lambda p: p.suffix.lower() == ".nxcs",
                )

            # msl_mac/ and msl_ios/ (optional)
            mac_img = ver_out / "msl_mac" / f"b-{chain}.img"
            ios_img = ver_out / "msl_ios" / f"b-{chain}.img"
            has_mac_shaders = bool(spec.get("has_mac_shaders", False))
            if spec.get("msl_mac") is not None:
                has_mac_shaders = _stage_shader_lib(Path(spec["msl_mac"]), mac_img, chain)
            has_ios_shaders = bool(spec.get("has_ios_shaders", False))
            if spec.get("msl_ios") is not None:
                has_ios_shaders = _stage_shader_lib(Path(spec["msl_ios"]), ios_img, chain)

            ver_entry: dict[str, Any] = {
                "version": int(ver_num),
                "build_id": str(spec.get("build_id") or ""),
                "modules": staged_modules,
                "has_patched": has_patched,
                "has_profile": has_profile,
                "has_mac_shaders": has_mac_shaders,
                "has_ios_shaders": has_ios_shaders,
                "has_jit": has_jit,
                "has_html": has_html,
            }
            if staged_programs:
                ver_entry["programs"] = staged_programs
            if ios_signatures:
                ver_entry["ios_signatures"] = ios_signatures
            manifest_versions[ver_tag] = ver_entry

        manifest = build_playable_manifest(
            chain=chain,
            default_version=default_version,
            versions=manifest_versions,
            media_files=media_files,
            cheat_files=cheat_files,
            built_at=built_at,
        )
        (tmp_dir / "manifest.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )

        shutil.rmtree(out_dir, ignore_errors=True)
        os.replace(tmp_dir, out_dir)
    except BaseException:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise
    return out_dir


# ---- External tool orchestration ----

def find_nx18_fast(repo: Path = REPO) -> Path:
    """Locate the nx18-fast binary."""
    env_bin = os.environ.get("DM_NX18_FAST")
    candidates = [
        Path(env_bin) if env_bin else None,
        repo / "dm/tools/nx18_fast_bin/nx18-fast",
        repo / "dm/tools/nx18_fast/target/release/nx18-fast",
    ]
    for cand in candidates:
        if cand is not None and cand.is_file():
            return cand
    found = shutil.which("nx18-fast")
    if found:
        return Path(found)
    raise ToolError(
        "nx18-fast binary not found (checked DM_NX18_FAST, dm/tools/nx18_fast_bin/nx18-fast, "
        "dm/tools/nx18_fast/target/release/nx18-fast, PATH)"
    )


def _run_json_streaming(
    cmd: list[str],
    reporter: Reporter,
    *,
    stage_k: int,
    stage_name: str,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    capture_result: bool = False,
    frac_range: tuple[float, float] = (0.0, 1.0),
) -> dict[str, Any] | None:
    """Run a child command emitting JSON event lines and forward progress to reporter."""
    lo, hi = float(frac_range[0]), float(frac_range[1])

    def _map_frac(raw: Any) -> float | None:
        if raw is None:
            return None
        try:
            v = max(0.0, min(1.0, float(raw)))
        except (TypeError, ValueError):
            return None
        return max(0.0, min(1.0, lo + (hi - lo) * v))

    def _clean_step(child_stage: str, raw_step: str) -> str:
        s = raw_step.strip()
        if s.lower() == "complete":
            s = "Verifying sealed N18C archive"
        cs = child_stage.strip()
        if cs and s and cs.lower() != s.lower() and not s.lower().startswith(cs.lower()):
            return f"{cs} · {s}"
        return s or cs or stage_name

    proc = subprocess.Popen(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        bufsize=1,
    )
    result_obj: dict[str, Any] | None = None
    tail: list[str] = []
    red_messages: list[str] = []
    child_k = 0
    child_n = 0
    child_name = ""
    assert proc.stdout is not None
    for raw_line in proc.stdout:
        line = raw_line.strip()
        if not line:
            continue
        parsed: dict[str, Any] | None = None
        if line.startswith("{"):
            try:
                obj = json.loads(line)
                if isinstance(obj, dict) and "ev" in obj:
                    parsed = obj
            except ValueError:
                parsed = None
        if parsed is not None:
            ev = parsed.get("ev")
            if ev == "stage":
                child_k = int(parsed.get("k") or 0)
                child_n = int(parsed.get("n") or 0)
                child_name = str(parsed.get("name") or "")
                sub_step = _clean_step(child_name, str(parsed.get("step") or ""))
                raw_f = (max(child_k - 1, 0) / child_n) if child_n > 0 else None
                reporter.progress(stage_k, stage_name, sub_step, _map_frac(raw_f))
            elif ev == "stage_end":
                summary = str(parsed.get("summary") or "").strip()
                cname = str(parsed.get("name") or child_name or stage_name).strip()
                if summary and reporter.mode == "json":
                    reporter.say(f"{cname}: {summary}")
            elif ev == "progress":
                raw_f = parsed.get("frac")
                if child_n > 0 and raw_f is not None:
                    try:
                        raw_f = (max(child_k - 1, 0) + max(0.0, min(1.0, float(raw_f)))) / child_n
                    except (TypeError, ValueError):
                        pass
                p_name = str(parsed.get("name") or child_name or "")
                p_step = _clean_step(p_name if p_name != stage_name else "", str(parsed.get("step") or ""))
                reporter.progress(
                    stage_k,
                    stage_name,
                    p_step,
                    _map_frac(raw_f),
                    done=parsed.get("done"),
                    total=parsed.get("total"),
                    unit=parsed.get("unit"),
                    est=parsed.get("est"),
                    note=parsed.get("note"),
                    eta=parsed.get("eta"),
                    elapsed=parsed.get("elapsed"),
                    rate_bps=parsed.get("rate_bps"),
                    blocks=parsed.get("blocks"),
                    dedup_saved_bytes=parsed.get("dedup_saved_bytes"),
                )
            elif ev == "say" and parsed.get("msg"):
                msg_s = str(parsed["msg"])
                reporter.say(msg_s)
                if msg_s.startswith("[RED]"):
                    clean = msg_s[5:].strip()
                    if clean:
                        red_messages.append(clean)
            elif ev == "step" and parsed.get("step"):
                p_name = str(parsed.get("name") or child_name or "")
                p_step = _clean_step(p_name if p_name != stage_name else "", str(parsed["step"]))
                reporter.progress(
                    stage_k,
                    stage_name,
                    p_step,
                    None,
                )
            elif ev == "result" and capture_result:
                result_obj = parsed.get("result") if isinstance(parsed.get("result"), dict) else parsed
            elif ev == "error":
                raw_msg = str(parsed.get("message") or parsed.get("msg") or "unknown error")
                clean = raw_msg[5:].strip() if raw_msg.startswith("[RED]") else raw_msg.strip()
                if clean:
                    red_messages.append(clean)
                    tail.append(clean)
                reporter.say(f"[RED] {clean or 'unknown error'}")
        else:
            tail.append(line)
            if len(tail) > 25:
                tail.pop(0)
            if reporter.mode == "text":
                reporter.say(line)
    rc = proc.wait()
    if rc != 0:
        if red_messages:
            raise ToolError(red_messages[-1])
        exe_name = Path(cmd[0]).name
        if len(cmd) > 1 and exe_name.startswith("python"):
            exe_name = Path(cmd[1]).name
        detail = "\n".join(tail[-10:])
        raise ToolError(f"{exe_name} failed ({rc})" + (f": {detail}" if detail else ""))
    return result_obj


def _inspect_nx(nx18_fast: Path, nx_file: Path) -> dict[str, Any]:
    r = subprocess.run(
        [str(nx18_fast), "inspect-nx", str(nx_file)],
        capture_output=True,
        text=True,
        errors="replace",
    )
    if r.returncode != 0:
        raise ToolError(f"nx18-fast inspect-nx failed ({r.returncode}): {(r.stderr or r.stdout).strip()}")
    return json.loads(r.stdout)


def _extract_playable_manifest(
    nx18_fast: Path,
    nx_file: Path,
    inspect_info: dict[str, Any],
    work_dir: Path,
    version_tag: str | None = None,
) -> dict[str, Any] | None:
    """Return embedded nx18/manifest.json from inspect output or a lightweight extract-playable call."""
    for key in ("playable_payload", "playable_manifest", "nx18_manifest"):
        cand = inspect_info.get(key)
        if isinstance(cand, dict) and cand.get("schema") == MANIFEST_SCHEMA:
            return cand
    probe_dir = work_dir / "nx18_probe"
    shutil.rmtree(probe_dir, ignore_errors=True)
    probe_dir.mkdir(parents=True, exist_ok=True)
    cmd = [str(nx18_fast), "extract-playable", str(nx_file), "--out-dir", str(probe_dir)]
    if version_tag:
        cmd += ["--version", version_tag]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
    if r.returncode != 0:
        return None
    for cand_path in (probe_dir / "nx18" / "manifest.json", probe_dir / "manifest.json"):
        if cand_path.is_file():
            try:
                return json.loads(cand_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                return None
    return None


def _parse_version_num(tag: str | None) -> int | None:
    if not tag:
        return None
    s = tag.strip()
    if s.startswith(("v", "V")):
        s = s[1:]
    if not s.isdigit():
        raise ToolError(f"invalid --package version tag (expected v<N> or <N>): {tag!r}")
    return int(s)


def _find_newest_version_tag(work_dir: Path) -> str:
    found: list[tuple[int, str]] = []
    for prefix_dir, strip_prefix in ((work_dir, "patched_v"), (work_dir / "extract", "v")):
        if not prefix_dir.is_dir():
            continue
        for child in prefix_dir.iterdir():
            if not child.is_dir() or not child.name.startswith(strip_prefix):
                continue
            num_s = child.name.removeprefix(strip_prefix)
            if num_s.isdigit():
                found.append((int(num_s), f"v{num_s}"))
    if not found:
        return "v0"
    found.sort()
    return found[-1][1]


def _write_art_focus_json(art_focus: str, dst: Path) -> Path:
    parts = [p.strip() for p in art_focus.split(",")]
    if len(parts) not in (2, 3):
        raise ToolError(f"--art-focus expects x,y[,zoom], got: {art_focus!r}")
    x = float(parts[0])
    y = float(parts[1])
    z = float(parts[2]) if len(parts) == 3 else 1.0
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(json.dumps({"x": x, "y": y, "zoom": z}) + "\n", encoding="utf-8")
    return dst


def _main_build_id(exefs_dir: Path) -> str:
    main_nso = exefs_dir / "main"
    if not main_nso.is_file():
        return ""
    try:
        with main_nso.open("rb") as f:
            data = f.read(0x60)
        if len(data) >= 0x60 and data[:4] == b"NSO0":
            return data[0x40:0x48].hex().upper()
    except OSError:
        pass
    return ""


def _mac_app_name(name: str) -> str:
    cleaned = re.sub(r"\s*[:/]\s*", " - ", name)
    return cleaned.encode("utf-8")[:200].decode("utf-8", "ignore").strip(" .-") or "nxnative"


def _control_name(ver_dir: Path) -> str:
    nacp_file = ver_dir / "control.nacp"
    if nacp_file.is_file():
        try:
            import nacp
            name = nacp.name(nacp_file)
            if name:
                return name
        except Exception:
            pass
    title_file = ver_dir / "title.txt"
    if title_file.is_file():
        return title_file.read_text(encoding="utf-8", errors="replace").strip()
    return ""


def _collect_media_sources(
    work_dir: Path,
    *,
    art: Path | None = None,
    art_video: Path | None = None,
    art_focus: str | None = None,
    logo: Path | None = None,
    icon: Path | None = None,
    manual: Path | None = None,
    cart_design: Path | None = None,
    cart_label: Path | None = None,
    cart_banner: Path | None = None,
    extract_dir: Path | None = None,
    title_id: str | None = None,
    allow_icon_fallback: bool = True,
) -> dict[str, Path]:
    sources: dict[str, Path] = {}
    settled = work_dir / "art"
    if settled.is_dir():
        for fname in MEDIA_SETTLED_FILES:
            cand = settled / fname
            if not (cand.is_file() and cand.stat().st_size > 0):
                continue
            if fname in ("art.jpg", "hero.jpg"):
                sources.setdefault("art.jpg", cand)
            elif fname in ("art.png", "hero.png"):
                if "art.jpg" not in sources:
                    sources.setdefault("art.png", cand)
            elif fname in ("icon.jpg", "icon.jpeg"):
                if "icon.png" not in sources:
                    sources.setdefault("icon.jpg", cand)
            else:
                sources[fname] = cand
    if extract_dir is not None:
        for fname in ("icon.edited.jpg", "icon.jpg", "icon.png"):
            cand = extract_dir / fname
            if cand.is_file() and cand.stat().st_size > 0:
                if "icon.png" not in sources and "icon.jpg" not in sources:
                    sources["icon.png" if fname.endswith(".png") else "icon.jpg"] = cand
                break
    if art is not None:
        sources.pop("art.png", None)
        sources["art.jpg" if art.suffix.lower() != ".png" else "art.png"] = art
    if art_video is not None:
        suffix = art_video.suffix.lower()
        target = "art_video.mov" if suffix == ".mov" else "art_video.mp4"
        sources[target] = art_video
    if art_focus:
        focus_path = _write_art_focus_json(art_focus, work_dir / "tmp" / "art_focus.json")
        sources["art_focus.json"] = focus_path
    if logo is not None:
        sources["logo.png"] = logo
    if icon is not None:
        sources.pop("icon.png", None)
        sources.pop("icon.jpg", None)
        sources["icon.png" if icon.suffix.lower() == ".png" else "icon.jpg"] = icon
    if allow_icon_fallback and "icon.png" not in sources and "icon.jpg" not in sources:
        tid = (title_id or "").strip().upper()
        nxplay_icon = (REPO / "docs" / "images" / "icons" / f"{tid}.png") if tid else None
        fallback_icon = REPO / "docs" / "images" / "nx18" / "nx18-icon-square-1024.png"
        if nxplay_icon is not None and nxplay_icon.is_file() and nxplay_icon.stat().st_size > 0:
            sources["icon.png"] = nxplay_icon
        elif fallback_icon.is_file() and fallback_icon.stat().st_size > 0:
            sources["icon.png"] = fallback_icon
    if manual is not None:
        sources["manual.pdf"] = manual
    if cart_design is not None and cart_design.is_file():
        sources["cart_design.json"] = cart_design
    if cart_label is not None and cart_label.is_file():
        sources["cart_label.jpg"] = cart_label
    if cart_banner is not None and cart_banner.is_file():
        sources["cart_banner.png"] = cart_banner
    return sources


def _pick_first_existing(*paths: Path | None) -> Path | None:
    for p in paths:
        if p is not None and p.exists():
            return p
    return None


def _pick_inspect_app(inspect_info: dict[str, Any]) -> dict[str, Any]:
    apps = inspect_info.get("applications") or []
    if not apps:
        raise ToolError("NX archive contains no applications")
    return apps[0]


# ---- Subcommand handlers ----

def _build_bsp_common_args(args: argparse.Namespace, out_nx: Path, work_dir: Path) -> list[str]:
    cmd = [
        sys.executable,
        str(REPO / "scripts" / "build_ipa_from_nsp.py"),
        str(out_nx),
        "--work-dir",
        str(work_dir),
        "--keep-extracted",
        "--progress",
        "json" if args.progress == "json" else "lines",
    ]
    if args.package:
        cmd += ["--package", args.package]
    if args.art:
        cmd += ["--art", str(args.art.resolve())]
    if args.art_video:
        cmd += ["--art-video", str(args.art_video.resolve())]
    if args.art_focus:
        cmd += ["--art-focus", args.art_focus]
    if args.logo:
        cmd += ["--logo", str(args.logo.resolve())]
    if args.icon:
        cmd += ["--icon", str(args.icon.resolve())]
    if args.manual:
        cmd += ["--manual", str(args.manual.resolve())]
    if args.mods:
        cmd += ["--mods", str(args.mods.resolve())]
    if args.app_name:
        cmd += ["--app-name", args.app_name]
    if args.languages:
        cmd += ["--languages", args.languages]
    return cmd


def cmd_build_playable_cart(args: argparse.Namespace) -> int:
    source = args.source.resolve()
    out_nx = args.out_nx.resolve()
    out_nx_existed_before = out_nx.is_file()
    try:
        return _cmd_build_playable_cart_impl(args, source, out_nx)
    except BaseException:
        if not out_nx_existed_before and source != out_nx:
            try:
                out_nx.unlink(missing_ok=True)
            except OSError:
                pass
        raise


def _cmd_build_playable_cart_impl(args: argparse.Namespace, source: Path, out_nx: Path) -> int:
    reporter = Reporter(args.progress)
    work_dir = args.work_dir.resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    out_nx.parent.mkdir(parents=True, exist_ok=True)
    nx18_fast = find_nx18_fast(REPO)
    chain = read_dmsh_chain(REPO)

    targets = args.targets
    total_stages = 1 if targets == "data-only" else (4 if targets == "universal" else 3)
    stage_k = 0

    # Stage 1: pack source packages into --out-nx if not already packed
    stage_k += 1
    if source == out_nx:
        reporter.stage(stage_k, total_stages, "Validate .nx", "inspecting")
        if not out_nx.is_file():
            raise ToolError(f".nx file does not exist: {out_nx}")
    elif source.is_file() and source.suffix.lower() == ".nx" and not out_nx.exists():
        reporter.stage(stage_k, total_stages, "Copy .nx", source.name)
        shutil.copy2(source, out_nx)
    else:
        reporter.stage(stage_k, total_stages, "Pack .nx", "scanning packages")
        scan_cmd = [str(nx18_fast), "scan-packages", str(source)]
        if args.keys:
            scan_cmd += ["--keys", str(args.keys.resolve())]
        r = subprocess.run(scan_cmd, capture_output=True, text=True, errors="replace")
        if r.returncode != 0:
            raise ToolError(f"nx18-fast scan-packages failed ({r.returncode}): {(r.stderr or r.stdout).strip()}")
        scanned = json.loads(r.stdout)
        base_entry = scanned.get("base")
        updates_list = scanned.get("updates") or []
        dlcs_list = scanned.get("dlcs") or []
        is_nup_or_dump = (
            (source.is_file() and source.suffix.lower() == ".nup")
            or (
                source.is_dir()
                and (
                    any(
                        p.is_file()
                        and not p.name.startswith(".")
                        and p.suffix.lower() == ".nup"
                        for p in source.iterdir()
                    )
                    or (source / "base" / "exefs" / "main.npdm").is_file()
                    or (source / "exefs" / "main.npdm").is_file()
                    or (source / "updates").is_dir()
                )
            )
        )
        if is_nup_or_dump:
            if not (isinstance(base_entry, dict) and base_entry.get("path")) and not updates_list:
                raise ToolError(f"no base game or standalone update found in {source}")
            base_path = str(source)
        elif isinstance(base_entry, dict) and base_entry.get("path"):
            base_path = base_entry["path"]
        elif updates_list:
            base_path = str(source)
        else:
            raise ToolError(f"no base package or standalone update found in {source}")
        keys_path = str(args.keys.resolve()) if args.keys else ""
        pack_spec = {
            "base_path": base_path,
            "update_paths": [] if is_nup_or_dump else [u["path"] for u in updates_list if u.get("path")],
            "dlc_paths": [] if is_nup_or_dump else [d["path"] for d in dlcs_list if d.get("path")],
            "prod_keys_path": keys_path,
            "compress_zstd": not args.no_zstd,
            "out_nx_path": str(out_nx),
        }
        tmp_dir = work_dir / "tmp"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        spec_path = tmp_dir / "pack_nx_spec.json"
        spec_path.write_text(json.dumps(pack_spec, indent=2) + "\n", encoding="utf-8")
        reporter.progress(stage_k, "Pack .nx", "packing archive", 0.05)
        _run_json_streaming(
            [str(nx18_fast), "pack-nx", "--spec", str(spec_path), "--progress-json"],
            reporter,
            stage_k=stage_k,
            stage_name="Pack .nx",
            capture_result=True,
        )

    inspect_info = _inspect_nx(nx18_fast, out_nx)
    app_info = _pick_inspect_app(inspect_info)
    title_id = str(app_info.get("title_id") or "").upper()
    try:
        import pack_nx as _pack_nx  # pyright: ignore[reportMissingImports]
        with _pack_nx.Nx(out_nx) as _nx_arc:
            _pid, _, _, _ = _pack_nx.scan(_nx_arc, dev=True)
            title_id = f"{_pid:016X}"
    except Exception:
        pass
    game_name = args.app_name or str(app_info.get("name") or title_id or out_nx.stem)
    versions_list = app_info.get("versions") or []
    newest_ver = max((int(v.get("version", 0)) for v in versions_list), default=0)
    ver_num = _parse_version_num(args.package)
    if ver_num is None:
        ver_num = newest_ver
    version_tag = f"v{ver_num}"
    bundle_id = f"org.nx18.{title_id.lower()}" if title_id else "org.nx18.game"

    if targets == "data-only":
        with out_nx.open("rb") as _f:
            _magic = _f.read(4)
        if _magic != b"N18C" or not inspect_info.get("is_nx18_sealed"):
            _seal_stage = work_dir / "nx18_seal_upgrade"
            shutil.rmtree(_seal_stage, ignore_errors=True)
            _seal_stage.mkdir(parents=True, exist_ok=True)
            try:
                _tmp_dir = work_dir / "tmp"
                _tmp_dir.mkdir(parents=True, exist_ok=True)
                _seal_spec = {
                    "nx_path": str(out_nx),
                    "extra_tree_dir": str(_seal_stage),
                    "compress_zstd": not args.no_zstd,
                }
                _seal_spec_path = _tmp_dir / "seal_data_only_spec.json"
                _seal_spec_path.write_text(json.dumps(_seal_spec, indent=2) + "\n", encoding="utf-8")
                _seal_cmd = [str(nx18_fast), "enrich-nx", "--spec", str(_seal_spec_path)]
                if args.progress == "json":
                    _seal_cmd.append("--progress-json")
                reporter.progress(stage_k, "Validate .nx", "sealing N18C", 0.5)
                _run_json_streaming(_seal_cmd, reporter, stage_k=stage_k, stage_name="Validate .nx")
            finally:
                shutil.rmtree(_seal_stage, ignore_errors=True)
            with out_nx.open("rb") as _f:
                _magic = _f.read(4)
            inspect_info = _inspect_nx(nx18_fast, out_nx)
            if _magic != b"N18C" or not inspect_info.get("is_nx18_sealed"):
                raise ToolError(f"failed to seal data-only virtual cart as N18C: {out_nx}")
        reporter.say(f"packed data-only virtual cart: {out_nx}")
        reporter.game(
            title_id=title_id,
            name=game_name,
            version=version_tag,
            bundle_id=bundle_id,
            out=str(out_nx),
            icon=str(args.icon.resolve()) if args.icon else None,
            build=None,
        )
        return 0

    # Stage 2/3: build Mac and/or iOS artifacts reusing work_dir caches
    common_bsp = _build_bsp_common_args(args, out_nx, work_dir)
    bsp_env = dict(os.environ, NX18_DEV="1")
    if targets in ("universal", "mac"):
        stage_k += 1
        reporter.stage(stage_k, total_stages, "Build Mac artifacts", "compiling")
        staged_app = work_dir / "stage_app" / f"{_mac_app_name(game_name)}.app"
        staged_app.parent.mkdir(parents=True, exist_ok=True)
        mac_cmd = [*common_bsp, "--platform", "mac-app", "-o", str(staged_app)]
        try:
            _run_json_streaming(mac_cmd, reporter, stage_k=stage_k, stage_name="Build Mac artifacts", env=bsp_env)
        finally:
            shutil.rmtree(staged_app.parent, ignore_errors=True)

    if targets in ("universal", "ios"):
        stage_k += 1
        reporter.stage(stage_k, total_stages, "Build iOS shaders", "compiling")
        ios_cmd = [*common_bsp, "--platform", "ios", "--prepare-xcode", "--gpu", "none"]
        _run_json_streaming(ios_cmd, reporter, stage_k=stage_k, stage_name="Build iOS shaders", env=bsp_env)

    # Final stage: stage nx18/ tree and enrich .nx
    stage_k += 1
    reporter.stage(stage_k, total_stages, "Seal playable cart", "staging nx18/")
    resolved_tag = version_tag if (work_dir / f"patched_{version_tag}").is_dir() else _find_newest_version_tag(work_dir)
    resolved_ver_num = _parse_version_num(resolved_tag) or 0
    extract_dir = work_dir / "extract" / resolved_tag
    patched_dir = work_dir / f"patched_{resolved_tag}"
    profile_dir = _pick_first_existing(
        work_dir / "profile" / title_id if title_id else None,
        REPO / "dm" / "games" / title_id if title_id else None,
    )
    msl_mac = _pick_first_existing(
        work_dir / "shader" / "cache" / f"b-{chain}.img",
        work_dir / "shader" / "cache" / f"b-{chain}",
    ) if targets in ("universal", "mac") else None
    msl_ios = _pick_first_existing(
        work_dir / "shader" / "ios" / f"b-{chain}.img",
        work_dir / "shader" / "ios" / f"b-{chain}",
    ) if targets in ("universal", "ios") else None
    jit_dir = _pick_first_existing(work_dir / "jit_capture", work_dir / "jit")
    html_dir = _pick_first_existing(extract_dir / "html", work_dir / "html")
    programs_dir = _pick_first_existing(work_dir / "programs")
    launcher_json = _pick_first_existing(work_dir / "app" / "launcher.json")
    if (
        targets in ("universal", "ios")
        and patched_dir.is_dir()
        and title_id
        and (REPO / "dm" / "games" / "settings.py").is_file()
    ):
        ios_launcher_cand = work_dir / "app" / "launcher_ios.json"
        ios_launcher_cand.parent.mkdir(parents=True, exist_ok=True)
        ios_settings_env = dict(
            os.environ,
            GFXAPI="nvn",
            SETTINGS_PLATFORM="ios",
            DM_LANG="en-US",
        )
        local_prof_root = work_dir / "profile"
        if profile_dir is not None and profile_dir.parent == local_prof_root:
            ios_settings_env["DM_GAMES_DIR"] = str(local_prof_root)
            ios_settings_env["DM_GAMES_FIRST"] = "1"
        nacp_cand = extract_dir / "control.nacp"
        sr = subprocess.run(
            [
                sys.executable,
                str(REPO / "dm" / "games" / "settings.py"),
                title_id,
                str(patched_dir),
                str(nacp_cand),
                str(ios_launcher_cand),
            ],
            env=ios_settings_env,
            capture_output=True,
            text=True,
            errors="replace",
        )
        if sr.returncode == 0 and ios_launcher_cand.is_file():
            launcher_json = ios_launcher_cand
    cheats_dir = _pick_first_existing(
        work_dir / "mods_stage" / "cheats",
        args.mods.resolve() / "cheats" if args.mods else None,
    )
    media_sources = _collect_media_sources(
        work_dir,
        art=args.art.resolve() if args.art else None,
        art_video=args.art_video.resolve() if args.art_video else None,
        art_focus=args.art_focus,
        logo=args.logo.resolve() if args.logo else None,
        icon=args.icon.resolve() if args.icon else None,
        manual=args.manual.resolve() if args.manual else None,
        cart_design=args.cart_design.resolve() if getattr(args, "cart_design", None) else None,
        cart_label=args.cart_label.resolve() if getattr(args, "cart_label", None) else None,
        cart_banner=args.cart_banner.resolve() if getattr(args, "cart_banner", None) else None,
        extract_dir=extract_dir if extract_dir.is_dir() else None,
        title_id=title_id,
    )
    build_id = _main_build_id(extract_dir / "ExeFS")

    nx18_stage_root = work_dir / "nx18_stage"
    nx18_stage_dir = nx18_stage_root / "nx18"
    prev_extract_root = work_dir / "nx18_prev_sigs"
    try:
        # Preserve existing multi-team signatures for resolved_tag and metadata for any
        # other versions already stored inside an existing multi-version .nx archive.
        prev_sigs_dir: Path | None = None
        prev_ios_sigs: dict[str, dict[str, Any]] = {}
        prev_other_versions: dict[str, dict[str, Any]] = {}
        if out_nx.is_file():
            shutil.rmtree(prev_extract_root, ignore_errors=True)
            prev_extract_root.mkdir(parents=True, exist_ok=True)
            prev_manifest: dict[str, Any] | None = None
            rp = subprocess.run(
                [str(nx18_fast), "extract-playable", str(out_nx), "--out-dir", str(prev_extract_root), "--version", resolved_tag],
                capture_output=True,
                text=True,
                errors="replace",
            )
            if rp.returncode == 0:
                prev_nx18 = prev_extract_root / "nx18" if (prev_extract_root / "nx18").is_dir() else prev_extract_root
                cand_sigs = prev_nx18 / "versions" / resolved_tag / "signatures"
                if cand_sigs.is_dir():
                    prev_sigs_dir = cand_sigs
                cand_man = prev_nx18 / "manifest.json"
                if cand_man.is_file():
                    try:
                        prev_manifest = json.loads(cand_man.read_text(encoding="utf-8"))
                    except (OSError, ValueError):
                        prev_manifest = None
            if prev_manifest is None:
                try:
                    prev_inspect = _inspect_nx(nx18_fast, out_nx)
                    prev_manifest = _extract_playable_manifest(
                        nx18_fast, out_nx, prev_inspect, prev_extract_root
                    )
                except Exception:
                    prev_manifest = None
            if isinstance(prev_manifest, dict):
                prev_vers = prev_manifest.get("versions")
                if isinstance(prev_vers, dict):
                    pv = prev_vers.get(resolved_tag)
                    if isinstance(pv, dict) and isinstance(pv.get("ios_signatures"), dict):
                        prev_ios_sigs = dict(pv["ios_signatures"])
                    for k, v in prev_vers.items():
                        if k != resolved_tag and isinstance(v, dict):
                            prev_other_versions[str(k)] = dict(v)

        reporter.progress(stage_k, "Seal playable cart", "staging playable nx18/ payload", 0.15)
        stage_nx18_tree(
            nx18_stage_dir,
            chain=chain,
            default_version=resolved_tag,
            versions={
                resolved_tag: {
                    "version": resolved_ver_num,
                    "build_id": build_id,
                    "title_id": title_id,
                    "profile_dir": profile_dir,
                    "launcher_json": launcher_json,
                    "patched_dir": patched_dir if patched_dir.is_dir() else None,
                    "jit_dir": jit_dir,
                    "html_dir": html_dir,
                    "programs_dir": programs_dir,
                    "msl_mac": msl_mac,
                    "msl_ios": msl_ios,
                    "signatures_dir": prev_sigs_dir,
                    "ios_signatures": prev_ios_sigs,
                }
            },
            preserve_versions=prev_other_versions or None,
            media_sources=media_sources,
            cheats_dir=cheats_dir,
        )

        # Stamp public team signature envelope (<TEAM_ID>.nxcs) from the exact staged patched/ tree
        if args.ios_sign_identity and targets in ("universal", "ios"):
            manifest_path = nx18_stage_dir / "manifest.json"
            staged_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            v_meta = (staged_manifest.get("versions") or {}).get(resolved_tag) or {}
            staged_patched = nx18_stage_dir / "versions" / resolved_tag / "patched"
            staged_jit = nx18_stage_dir / "versions" / resolved_tag / "jit"
            staged_mods = list(v_meta.get("modules") or [])
            if staged_patched.is_dir() and staged_mods and title_id:
                reporter.progress(stage_k, "Seal playable cart", "stamping iOS team signature", 0.35)
                try:
                    sig_entry = stamp_ios_team_signature(
                        nx18_fast,
                        staged_patched,
                        staged_mods,
                        title_id,
                        resolved_tag,
                        nx18_stage_dir / "versions" / resolved_tag / "signatures",
                        identity=args.ios_sign_identity,
                        team_id=args.ios_sign_team or "",
                        signed_mode=args.ios_sign_mode or "xcode-team",
                        keychain=args.ios_sign_keychain,
                        jit_dir=staged_jit if staged_jit.is_dir() else None,
                    )
                    v_meta.setdefault("ios_signatures", {})[sig_entry["team_id"]] = sig_entry
                    manifest_path.write_text(
                        json.dumps(staged_manifest, indent=2, sort_keys=True) + "\n",
                        encoding="utf-8",
                    )
                    reporter.say(f"stamped iOS team signature: {sig_entry['team_id']}.nxcs")
                except Exception as exc:
                    reporter.say(f"[RED] iOS team signature stamping skipped: {exc}")

        enrich_spec = {
            "nx_path": str(out_nx),
            "extra_tree_dir": str(nx18_stage_root),
            "compress_zstd": not args.no_zstd,
        }
        tmp_dir = work_dir / "tmp"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        enrich_spec_path = tmp_dir / "enrich_nx_spec.json"
        enrich_spec_path.write_text(json.dumps(enrich_spec, indent=2) + "\n", encoding="utf-8")
        reporter.progress(stage_k, "Seal playable cart", "sealing N18C archive", 0.45)
        enrich_cmd = [str(nx18_fast), "enrich-nx", "--spec", str(enrich_spec_path)]
        if args.progress == "json":
            enrich_cmd.append("--progress-json")
        _run_json_streaming(
            enrich_cmd,
            reporter,
            stage_k=stage_k,
            stage_name="Seal playable cart",
            frac_range=(0.45, 0.98),
        )
    finally:
        shutil.rmtree(nx18_stage_root, ignore_errors=True)
        shutil.rmtree(prev_extract_root, ignore_errors=True)

    icon_out = media_sources.get("icon.png") or media_sources.get("icon.jpg") or media_sources.get("icon.edited.jpg")
    reporter.say(f"playable virtual cart ready: {out_nx} ({resolved_tag}, chain {chain})")
    reporter.game(
        title_id=title_id,
        name=game_name,
        version=resolved_tag,
        bundle_id=bundle_id,
        out=str(out_nx),
        icon=str(icon_out) if icon_out else None,
        build=build_id or None,
    )
    return 0


def cmd_enrich_cart(args: argparse.Namespace) -> int:
    reporter = Reporter(args.progress)
    nx_file = args.nx_file.resolve()
    if not nx_file.is_file():
        raise ToolError(f".nx file does not exist: {nx_file}")
    work_dir = args.work_dir.resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    nx18_fast = find_nx18_fast(REPO)
    chain = read_dmsh_chain(REPO)

    reporter.stage(1, 2, "Stage overlay", "preparing media and cheats")
    overlay_root = work_dir / "nx18_enrich"
    nx18_dir = overlay_root / "nx18"
    shutil.rmtree(overlay_root, ignore_errors=True)
    overlay_root.mkdir(parents=True, exist_ok=True)
    try:
        # Preserve any existing embedded nx18/ tree (versions + manifest) when enriching
        r = subprocess.run(
            [str(nx18_fast), "extract-playable", str(nx_file), "--out-dir", str(overlay_root)],
            capture_output=True,
            text=True,
            errors="replace",
        )
        if r.returncode != 0 or not nx18_dir.is_dir():
            nx18_dir.mkdir(parents=True, exist_ok=True)

        media_out = nx18_dir / "media"
        media_out.mkdir(parents=True, exist_ok=True)
        enrich_title_id: str | None = None
        has_existing_media_icon = any(
            (media_out / n).is_file() and (media_out / n).stat().st_size > 0
            for n in ("icon.png", "icon.jpg", "icon.jpeg")
        )
        try:
            _insp = _inspect_nx(nx18_fast, nx_file)
            _app = _pick_inspect_app(_insp)
            enrich_title_id = str(_app.get("title_id") or "").upper() or None
        except Exception:
            enrich_title_id = None
        media_sources = _collect_media_sources(
            work_dir,
            art=args.art.resolve() if args.art else None,
            art_video=args.art_video.resolve() if args.art_video else None,
            art_focus=args.art_focus,
            logo=args.logo.resolve() if args.logo else None,
            icon=args.icon.resolve() if args.icon else None,
            manual=args.manual.resolve() if args.manual else None,
            cart_design=args.cart_design.resolve() if getattr(args, "cart_design", None) else None,
            cart_label=args.cart_label.resolve() if getattr(args, "cart_label", None) else None,
            cart_banner=args.cart_banner.resolve() if getattr(args, "cart_banner", None) else None,
            title_id=enrich_title_id,
            allow_icon_fallback=not has_existing_media_icon,
        )
        for rel_name, src_path in sorted(media_sources.items()):
            if src_path.is_file() and not is_detritus(src_path.name):
                _copy_file_data(src_path, media_out / rel_name)

        cheats_out = nx18_dir / "cheats"
        cheats_out.mkdir(parents=True, exist_ok=True)
        if args.cheats_dir:
            cdir = args.cheats_dir.resolve()
            if not cdir.is_dir():
                raise ToolError(f"--cheats-dir is not a directory: {cdir}")
            _copy_tree_filtered(cdir, cheats_out)

        manifest_path = nx18_dir / "manifest.json"
        existing_manifest: dict[str, Any] = {}
        if manifest_path.is_file():
            try:
                loaded = json.loads(manifest_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    existing_manifest = loaded
            except (OSError, ValueError):
                existing_manifest = {}

        updated_versions = (
            dict(existing_manifest["versions"])
            if isinstance(existing_manifest.get("versions"), dict)
            else {}
        )
        if args.ios_sign_identity and updated_versions:
            inspect_info = _inspect_nx(nx18_fast, nx_file)
            app_info = _pick_inspect_app(inspect_info)
            title_id = str(app_info.get("title_id") or "").upper()
            for v_tag, v_meta in sorted(updated_versions.items()):
                if not isinstance(v_meta, dict) or not v_meta.get("has_patched"):
                    continue
                v_patched = nx18_dir / "versions" / v_tag / "patched"
                v_jit = nx18_dir / "versions" / v_tag / "jit"
                v_mods = list(v_meta.get("modules") or [])
                if not v_patched.is_dir() or not v_mods or not title_id:
                    continue
                try:
                    sig_entry = stamp_ios_team_signature(
                        nx18_fast,
                        v_patched,
                        v_mods,
                        title_id,
                        v_tag,
                        nx18_dir / "versions" / v_tag / "signatures",
                        identity=args.ios_sign_identity,
                        team_id=args.ios_sign_team or "",
                        signed_mode=args.ios_sign_mode or "xcode-team",
                        keychain=args.ios_sign_keychain,
                        jit_dir=v_jit if v_jit.is_dir() else None,
                    )
                    v_meta.setdefault("ios_signatures", {})[sig_entry["team_id"]] = sig_entry
                    reporter.say(f"stamped iOS team signature ({v_tag}): {sig_entry['team_id']}.nxcs")
                except Exception as exc:
                    reporter.say(f"[RED] iOS team signature stamping skipped ({v_tag}): {exc}")

        updated_manifest = build_playable_manifest(
            chain=str(existing_manifest.get("dmsh_chain") or chain),
            default_version=str(existing_manifest.get("default_version") or "v0"),
            versions=updated_versions,
            media_files=_collect_rel_files(media_out),
            cheat_files=_collect_rel_files(cheats_out),
        )
        manifest_path.write_text(json.dumps(updated_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

        reporter.stage(2, 2, "Enrich .nx", "sealing generation")
        enrich_spec: dict[str, Any] = {
            "nx_path": str(nx_file),
            "extra_tree_dir": str(overlay_root),
            "add_update_paths": [str(Path(p).resolve()) for p in (args.add_update or [])],
            "add_dlc_paths": [str(Path(p).resolve()) for p in (args.add_dlc or [])],
            "compress_zstd": not args.no_zstd,
        }
        if args.keys:
            enrich_spec["prod_keys_path"] = str(args.keys.resolve())
        tmp_dir = work_dir / "tmp"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        spec_path = tmp_dir / "enrich_cart_spec.json"
        spec_path.write_text(json.dumps(enrich_spec, indent=2) + "\n", encoding="utf-8")

        enrich_cmd = [str(nx18_fast), "enrich-nx", "--spec", str(spec_path)]
        if args.progress == "json":
            enrich_cmd.append("--progress-json")
        _run_json_streaming(enrich_cmd, reporter, stage_k=2, stage_name="Enrich .nx")
    finally:
        shutil.rmtree(overlay_root, ignore_errors=True)
    reporter.say(f"enriched virtual cart: {nx_file}")
    return 0


def _install_cheats(src: Path, dst: Path) -> None:
    if not src.is_dir():
        return
    txt_files = [p for p in sorted(src.iterdir()) if p.is_file() and p.suffix.lower() == ".txt" and not is_detritus(p.name)]
    if not txt_files:
        return
    dst.mkdir(parents=True, exist_ok=True)
    for f in txt_files:
        target = dst / f.name
        if not target.exists():
            shutil.copyfile(f, target)


def _run_self_heal_mac(args: argparse.Namespace, reporter: Reporter, reason: str) -> int:
    reporter.say(f"fast path unavailable ({reason}); running full build_ipa_from_nsp.py")
    cmd = [
        sys.executable,
        str(REPO / "scripts" / "build_ipa_from_nsp.py"),
        str(args.nx_file.resolve()),
        "--platform",
        "mac-app",
        "--work-dir",
        str(args.work_dir.resolve()),
        "--progress",
        "json" if args.progress == "json" else "lines",
    ]
    if args.out_app:
        cmd += ["-o", str(args.out_app.resolve())]
    if args.package:
        cmd += ["--package", args.package]
    if args.mac_sign:
        cmd += ["--mac-sign", args.mac_sign]
    if args.ui_font:
        cmd += ["--ui-font", str(args.ui_font.resolve())]
    _run_json_streaming(cmd, reporter, stage_k=2, stage_name="Rebuild Mac app", env=dict(os.environ, NX18_DEV="1"))
    return 0


def _resolve_pso_manifest_for_offline(prof_dir: Path, work_dir: Path) -> Path | None:
    """Unpack pso_manifest.tsv.gz to a plain .tsv when a profile ships only the gzipped manifest.

    pso_offline.py defaults to pso_manifest.tsv without a .gz fallback, and its compute/mesh
    readers expect raw UTF-8 text rather than gzip bytes (matching dm/ios/tools/build_ipa.sh).
    """
    plain = prof_dir / "pso_manifest.tsv"
    gz = prof_dir / "pso_manifest.tsv.gz"
    if plain.is_file() or not gz.is_file():
        return None
    unpacked = work_dir / "pso" / "pso_manifest.tsv"
    unpacked.parent.mkdir(parents=True, exist_ok=True)
    with gzip.open(gz, "rb") as src, unpacked.open("wb") as dst:
        shutil.copyfileobj(src, dst)
    return unpacked


def cmd_load_mac(args: argparse.Namespace) -> int:
    import game as gamemod
    import pack_nx  # pyright: ignore[reportMissingImports]
    import shared_cache

    reporter = Reporter(args.progress)
    nx_file = args.nx_file.resolve()
    if not nx_file.is_file():
        raise ToolError(f".nx file does not exist: {nx_file}")
    work_dir = args.work_dir.resolve()
    logs_dir = work_dir / "logs"
    work_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    virtual_romfs = args.mount_mode == "virtual"
    nx18_fast = find_nx18_fast(REPO)
    current_chain = read_dmsh_chain(REPO)

    reporter.stage(1, 3, "Mount .nx", f"mode={args.mount_mode}")
    romfs_programs_dir: Path | None = None
    with pack_nx.Nx(nx_file) as nx_arc:
        nx_arc.nca_tool = pack_nx.Native(tmp=work_dir / "tmp", logs=logs_dir)
        app, base, vers, dlc = pack_nx.scan(nx_arc, dev=True)
        have = dict(vers)
        if base is not None:
            have[base.version] = base
        req_ver = _parse_version_num(args.package)
        ver = req_ver if req_ver is not None else max(vers, default=base.version if base is not None else 0)
        if ver not in have:
            raise ToolError(f"version v{ver} not in {nx_file.name} (available: {sorted(have)})")
        snap = have[ver]
        version_tag = f"v{ver}"
        extract_dir = work_dir / "extract" / version_tag
        pack_nx.pack_version(
            nx_arc,
            snap,
            base,
            app,
            extract_dir,
            say=reporter.say,
            virtual_romfs=virtual_romfs,
        )
        # Materialize sibling program RomFS images (e.g. Switch 2 Edition program 0 -> romfs_programs/0.img)
        sel_app = getattr(nx_arc, "selected", None)
        if sel_app is not None and len(sel_app.programs) > 1:
            sib_dir = work_dir / "romfs_programs"
            wrote_sib = False
            for prog in sel_app.programs:
                if prog.id == app:
                    continue
                sib_snaps = [
                    s for s in sel_app.snapshots
                    if s.program == prog.index and s.type != pack_nx.DLC and s.kind != "native" and s.romfs != pack_nx.NO
                ]
                if not sib_snaps:
                    continue
                sib_snap = max(sib_snaps, key=lambda s: s.version)
                pidx = prog.id & 0xFFF
                sib_dir.mkdir(parents=True, exist_ok=True)
                sib_img = sib_dir / f"{pidx}.img"
                if virtual_romfs:
                    pack_nx.pack_virtual(nx_arc, sib_snap.romfs, sib_snap, sib_img, say=reporter.say)
                else:
                    pack_nx.pack(nx_arc, sib_snap.romfs, sib_img, say=reporter.say)
                wrote_sib = True
            if wrote_sib:
                romfs_programs_dir = sib_dir
        aoc_dir: Path | None = None
        if dlc:
            aoc_dir = work_dir / "aoc"
            pack_nx.pack_dlc(
                nx_arc,
                app,
                dlc,
                aoc_dir,
                say=reporter.say,
                virtual_romfs=virtual_romfs,
            )

    inspect_info = _inspect_nx(nx18_fast, nx_file)
    manifest = _extract_playable_manifest(nx18_fast, nx_file, inspect_info, work_dir, version_tag=version_tag)

    if not can_use_fast_path(manifest, current_chain, version_tag, need_mac_shaders=True):
        if manifest is None:
            reason = "no embedded nx18/manifest.json"
        elif manifest.get("dmsh_chain") != current_chain:
            reason = f"chain mismatch (cart={manifest.get('dmsh_chain')}, host={current_chain})"
        else:
            reason = f"{version_tag} missing patched/profile/msl_mac artifacts"
        return _run_self_heal_mac(args, reporter, reason)

    # Fast path: extract embedded nx18/, build/reuse dmhost & fonts, optionally build PSO, pack app
    reporter.stage(2, 3, "Prepare runtime", f"fast path ({version_tag}, chain {current_chain})")
    extract_root = work_dir / "nx18_loaded"
    shutil.rmtree(extract_root, ignore_errors=True)
    extract_root.mkdir(parents=True, exist_ok=True)
    r = subprocess.run(
        [str(nx18_fast), "extract-playable", str(nx_file), "--out-dir", str(extract_root), "--version", version_tag],
        capture_output=True,
        text=True,
        errors="replace",
    )
    if r.returncode != 0:
        return _run_self_heal_mac(args, reporter, f"extract-playable failed ({r.returncode})")

    nx18_dir = extract_root / "nx18" if (extract_root / "nx18").is_dir() else extract_root
    ver_dir = nx18_dir / "versions" / version_tag
    profile_dir = ver_dir / "profile"
    patched_dir = ver_dir / "patched"
    msl_lib = ver_dir / "msl_mac" / f"b-{current_chain}"
    msl_img = ver_dir / "msl_mac" / f"b-{current_chain}.img"
    media_dir = nx18_dir / "media"
    cheats_dir = nx18_dir / "cheats"

    if not (profile_dir / "game.tsv").is_file() or not patched_dir.is_dir() or not msl_img.is_file():
        return _run_self_heal_mac(args, reporter, f"incomplete extracted nx18/{version_tag}")

    title_id = f"{app:016X}"
    # Materialize the extracted profile into a real folder named <title_id> (never a symlink to .../profile:
    # dm/games/game.py resolves symlinks in Game.__init__ and takes self.dir.name as g.id).
    env = dict(os.environ)
    prof_parent = work_dir / "nx18_games"
    prof_dir = prof_parent / title_id
    shutil.rmtree(prof_parent, ignore_errors=True)
    prof_dir.mkdir(parents=True, exist_ok=True)
    _copy_tree_filtered(profile_dir, prof_dir)
    repo_patches = REPO / "dm" / "games" / title_id / "patches.py"
    if not (prof_dir / "patches.py").is_file() and repo_patches.is_file():
        _copy_file_data(repo_patches, prof_dir / "patches.py")
    os.environ["DM_GAMES_DIR"] = env["DM_GAMES_DIR"] = gamemod.join_games_dir(
        [prof_parent, *gamemod.extra_dirs(env)]
    )
    os.environ["DM_GAMES_FIRST"] = env["DM_GAMES_FIRST"] = "1"
    g = gamemod.load(title_id)
    if g.id != title_id:
        raise ToolError(f"loaded profile id {g.id!r} does not match expected title ID {title_id!r}")

    # Reuse build_ipa_from_nsp helpers for host + GPU arch detection
    import build_ipa_from_nsp as bsp  # pyright: ignore[reportMissingImports]

    reporter.progress(2, "Prepare runtime", "building/reusing dmhost", 0.3)
    host = bsp.build_mac_host(REPO, work_dir / "tools" / "dmhost", env, logs_dir, g)

    reporter.progress(2, "Prepare runtime", "shared fonts", 0.6)
    font_dir = work_dir / "font"
    src_font = Path(os.environ.get("STD_FONT") or "/System/Library/Fonts/Supplemental/Arial Unicode.ttf")
    shared_cache.ensure_fonts(font_dir, src_font, py=sys.executable)

    # Optional offline PSO archive when profile carries pair/manifest tables (.tsv or .tsv.gz)
    pso_dir: Path | None = None
    if (prof_dir / "shader_pairs.tsv").is_file() and (
        (prof_dir / "pso_manifest.tsv").is_file()
        or (prof_dir / "pso_manifest.tsv.gz").is_file()
        or (prof_dir / "pso_pairs.tsv").is_file()
    ):
        reporter.progress(2, "Prepare runtime", "offline PSO archive", 0.8)
        try:
            arch = bsp.mac_gpu_arch(work_dir, env, logs_dir)
            pso_out = work_dir / "pso" / "mac"
            pso_cmd = [
                sys.executable,
                str(REPO / "dm" / "gfx" / "tools" / "pso_offline.py"),
                "--game",
                g.id,
                "--msl",
                str(msl_lib),
                "--out",
                str(pso_out),
                "--work",
                str(work_dir / "pso" / "mac-work"),
                "--gpu",
                arch,
                "--platform",
                "macos",
            ]
            unpacked_manifest = _resolve_pso_manifest_for_offline(prof_dir, work_dir)
            if unpacked_manifest is not None:
                pso_cmd.extend(["--manifest", str(unpacked_manifest)])
            pr = subprocess.run(pso_cmd, env=env, capture_output=True, text=True, errors="replace")
            if pr.returncode == 0 and any(pso_out.glob("*.mtl4a")):
                pso_dir = pso_out
        except Exception as exc:
            reporter.say(f"[RED] offline PSO skipped: {exc}")

    # Install cheats into the Mac app's Application Support folder
    _install_cheats(cheats_dir, Path.home() / "Library" / "Application Support" / "nxnative" / title_id / "cheats")

    # Regenerate Mac-specific launcher settings (universal carts may have staged iOS launcher.json last)
    mac_settings: Path | None = None
    settings_script = REPO / "dm" / "games" / "settings.py"
    if settings_script.is_file():
        cand_settings = work_dir / "app" / "launcher_mac.json"
        cand_settings.parent.mkdir(parents=True, exist_ok=True)
        sr = subprocess.run(
            [
                sys.executable,
                str(settings_script),
                g.id,
                str(patched_dir),
                str(extract_dir / "control.nacp"),
                str(cand_settings),
            ],
            env=dict(
                env,
                GFXAPI="nvn",
                SETTINGS_PLATFORM="mac",
                DM_LANG="en-US",
            ),
            capture_output=True,
            text=True,
            errors="replace",
        )
        if sr.returncode == 0 and cand_settings.is_file():
            mac_settings = cand_settings
    if mac_settings is None and (prof_dir / "launcher.json").is_file():
        mac_settings = prof_dir / "launcher.json"

    # Stage 3: pack <Game>.app
    reporter.stage(3, 3, "Pack Mac app", "packing bundle")
    game_name = _control_name(extract_dir) or g.get("name", title_id)
    out_app = args.out_app.resolve() if args.out_app else nx_file.parent / f"{_mac_app_name(game_name)}.app"
    bundle_id = f"org.nx18.{title_id.lower()}"
    pack_cmd = [
        sys.executable,
        str(REPO / "dm" / "mac" / "pack_app.py"),
        str(out_app),
        "--host",
        str(host),
        "--patched",
        str(patched_dir),
        "--romfs",
        str(extract_dir / "RomFS.img"),
        "--msl",
        str(msl_lib),
        "--tables",
        str(prof_dir),
        "--font",
        str(font_dir),
        "--title-id",
        title_id,
        "--name",
        game_name,
        "--version",
        version_tag,
        "--bundle-id",
        bundle_id,
        "--sign",
        args.mac_sign or "-",
    ]
    category = g.get("app_category", "")
    if category:
        pack_cmd += ["--category", category]
    marker = g.get("romfs_marker", "")
    if marker:
        pack_cmd += ["--marker", marker]
    if romfs_programs_dir is not None and romfs_programs_dir.is_dir():
        pack_cmd += ["--romfs-programs", str(romfs_programs_dir)]
    html_dir = _pick_first_existing(ver_dir / "html", extract_dir / "html")
    if html_dir is not None and html_dir.is_dir():
        pack_cmd += ["--html", str(html_dir)]
    programs_dir = ver_dir / "programs"
    if programs_dir.is_dir():
        for child in sorted(programs_dir.iterdir()):
            if not child.is_dir() or not child.name.startswith("p") or not child.name[1:].isdigit():
                continue
            p_idx = child.name[1:]
            p_patched = child / "patched"
            p_romfs = _pick_first_existing(
                romfs_programs_dir / f"{p_idx}.img" if romfs_programs_dir else None,
                child / "romfs.img",
                child / "romfs",
            )
            p_msl = _pick_first_existing(
                child / "msl_mac" / f"b-{current_chain}",
                child / "msl_mac" / f"b-{current_chain}.img",
            )
            p_tab = _pick_first_existing(child / "profile", prof_dir)
            p_html = child / "html"
            if p_patched and p_patched.is_dir() and p_romfs and p_msl and p_tab:
                pack_cmd += ["--program", "\t".join([p_idx, str(p_patched), str(p_romfs), str(p_msl), str(p_tab), str(p_html)])]
    if aoc_dir is not None and aoc_dir.is_dir():
        pack_cmd += ["--aoc", str(aoc_dir)]
    if pso_dir is not None:
        pack_cmd += ["--pso", str(pso_dir)]
    if mac_settings is not None:
        pack_cmd += ["--settings", str(mac_settings)]
    icon_file = _pick_first_existing(
        media_dir / "icon.png",
        media_dir / "icon.jpg",
        extract_dir / "icon.edited.jpg",
        extract_dir / "icon.jpg",
    )
    if icon_file is not None:
        pack_cmd += ["--icon", str(icon_file)]
    for opt, fname in (
        ("--art", "art.jpg"),
        ("--logo", "logo.png"),
        ("--about", "about.json"),
        ("--facts", "facts.json"),
        ("--manual", "manual.pdf"),
    ):
        cand = media_dir / fname
        if cand.is_file():
            pack_cmd += [opt, str(cand)]
    focus_file = media_dir / "art_focus.json"
    if focus_file.is_file() and (media_dir / "art.jpg").is_file():
        try:
            focus = json.loads(focus_file.read_text(encoding="utf-8"))
            pack_cmd += ["--art-focus", f"{focus['x']},{focus['y']},{focus.get('zoom', 1.0)}"]
        except (OSError, ValueError, KeyError):
            pass
    if args.ui_font:
        pack_cmd += ["--ui-font", str(args.ui_font.resolve())]

    r = subprocess.run(pack_cmd, env=env, capture_output=True, text=True, errors="replace")
    if r.returncode != 0:
        shutil.rmtree(extract_root, ignore_errors=True)
        shutil.rmtree(prof_parent, ignore_errors=True)
        raise ToolError(f"pack_app.py failed ({r.returncode}): {(r.stderr or r.stdout).strip()[-1500:]}")

    # Preserve reported icon outside transient nx18_loaded before cleaning up temporary staging folders.
    reported_icon = icon_file
    if icon_file is not None:
        try:
            icon_file.resolve().relative_to(extract_root.resolve())
            art_dir = work_dir / "art"
            art_dir.mkdir(parents=True, exist_ok=True)
            stable_icon = art_dir / icon_file.name
            _copy_file_data(icon_file, stable_icon)
            reported_icon = stable_icon
        except ValueError:
            pass
    shutil.rmtree(extract_root, ignore_errors=True)
    shutil.rmtree(prof_parent, ignore_errors=True)

    build_id = _main_build_id(extract_dir / "ExeFS")
    reporter.game(
        title_id=title_id,
        name=game_name,
        version=version_tag,
        bundle_id=bundle_id,
        out=str(out_app),
        icon=str(reported_icon) if reported_icon else None,
        build=build_id or None,
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="virtual_cart_tool.py",
        description="Build, enrich, and fast-load NX 18 playable .nx virtual cartridges.",
    )
    sub = ap.add_subparsers(dest="command", required=True)

    p_build = sub.add_parser("build-playable-cart", help="Build a playable .nx virtual cartridge")
    p_build.add_argument("source", type=Path, help="Source NSP/XCI/NSZ folder, file, or existing .nx")
    p_build.add_argument("--out-nx", type=Path, required=True, help="Output .nx cartridge path")
    p_build.add_argument("--work-dir", type=Path, required=True, help="Reusable build/cache directory")
    p_build.add_argument("-k", "--keys", type=Path, help="Path to prod.keys (when packing NSP/XCI/NSZ)")
    p_build.add_argument("--package", help="Specific version tag, e.g. v327680")
    p_build.add_argument(
        "--targets",
        choices=("universal", "mac", "ios", "data-only"),
        default="universal",
        help="Artifacts to embed in nx18/ (default: universal)",
    )
    p_build.add_argument("--art", type=Path)
    p_build.add_argument("--art-video", type=Path)
    p_build.add_argument("--art-focus", metavar="X,Y[,ZOOM]")
    p_build.add_argument("--logo", type=Path)
    p_build.add_argument("--icon", type=Path)
    p_build.add_argument("--manual", type=Path)
    p_build.add_argument("--cart-design", type=Path)
    p_build.add_argument("--cart-label", type=Path)
    p_build.add_argument("--cart-banner", type=Path)
    p_build.add_argument("--mods", type=Path)
    p_build.add_argument("--app-name")
    p_build.add_argument("--languages")
    p_build.add_argument("--ios-sign-identity", help="macOS codesign identity to stamp embedded <TEAM_ID>.nxcs")
    p_build.add_argument("--ios-sign-team", help="Apple Developer Team ID for embedded <TEAM_ID>.nxcs")
    p_build.add_argument("--ios-sign-mode", default="xcode-team", help="Signing mode tag for embedded .nxcs (default: xcode-team)")
    p_build.add_argument("--ios-sign-keychain", type=Path, help="Optional keychain path for codesign (e.g. BeamKeychain)")
    p_build.add_argument("--no-zstd", action="store_true")
    p_build.add_argument("--progress", choices=("json", "text"), default="text")
    p_build.set_defaults(func=cmd_build_playable_cart)

    p_enrich = sub.add_parser("enrich-cart", help="Overlay media/cheats or add updates/DLCs to an existing .nx")
    p_enrich.add_argument("nx_file", type=Path, help="Existing .nx archive path")
    p_enrich.add_argument("--work-dir", type=Path, required=True, help="Working directory for staging")
    p_enrich.add_argument("-k", "--keys", type=Path, help="Path to prod.keys (when adding updates/DLCs)")
    p_enrich.add_argument("--add-update", action="append", default=[], help="Update archive path (repeatable)")
    p_enrich.add_argument("--add-dlc", action="append", default=[], help="DLC archive path (repeatable)")
    p_enrich.add_argument("--art", type=Path)
    p_enrich.add_argument("--art-video", type=Path)
    p_enrich.add_argument("--art-focus", metavar="X,Y[,ZOOM]")
    p_enrich.add_argument("--logo", type=Path)
    p_enrich.add_argument("--icon", type=Path)
    p_enrich.add_argument("--manual", type=Path)
    p_enrich.add_argument("--cart-design", type=Path)
    p_enrich.add_argument("--cart-label", type=Path)
    p_enrich.add_argument("--cart-banner", type=Path)
    p_enrich.add_argument("--cheats-dir", type=Path)
    p_enrich.add_argument("--ios-sign-identity", help="macOS codesign identity to stamp embedded <TEAM_ID>.nxcs")
    p_enrich.add_argument("--ios-sign-team", help="Apple Developer Team ID for embedded <TEAM_ID>.nxcs")
    p_enrich.add_argument("--ios-sign-mode", default="xcode-team", help="Signing mode tag for embedded .nxcs (default: xcode-team)")
    p_enrich.add_argument("--ios-sign-keychain", type=Path, help="Optional keychain path for codesign (e.g. BeamKeychain)")
    p_enrich.add_argument("--no-zstd", action="store_true")
    p_enrich.add_argument("--progress", choices=("json", "text"), default="text")
    p_enrich.set_defaults(func=cmd_enrich_cart)

    p_load = sub.add_parser("load-mac", help="Mount a playable .nx and pack a Mac .app (fast path or self-heal)")
    p_load.add_argument("nx_file", type=Path, help="Playable .nx archive path")
    p_load.add_argument("--work-dir", type=Path, required=True, help="Working directory for mount/app build")
    p_load.add_argument("--out-app", type=Path, help="Output .app bundle path")
    p_load.add_argument("--package", help="Snapshot version tag to mount, e.g. v327680")
    p_load.add_argument("--mount-mode", choices=("virtual", "unpack"), default="virtual")
    p_load.add_argument("--mac-sign", help="codesign identity (default: ad-hoc '-')")
    p_load.add_argument("--ui-font", type=Path)
    p_load.add_argument("--progress", choices=("json", "text"), default="text")
    p_load.set_defaults(func=cmd_load_mac)

    return ap


def own_python_first() -> None:
    """Put this interpreter's folder first on PATH so child make/tool runs use Beam's Python 3.12+."""
    here = os.path.dirname(sys.executable or "")
    if not here or not os.path.isfile(os.path.join(here, "python3")):
        return
    parts = [d for d in os.environ.get("PATH", "").split(os.pathsep) if d and d != here]
    os.environ["PATH"] = os.pathsep.join([here] + parts)


def main(argv: list[str] | None = None) -> int:
    own_python_first()
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except (ToolError, FileNotFoundError, ValueError) as exc:
        if getattr(args, "progress", "text") == "json":
            print(json.dumps({"ev": "say", "msg": f"[RED] {exc}"}, separators=(",", ":")), flush=True)
        else:
            print(f"[RED] {exc}", file=sys.stderr)
        return 1
    except Exception as exc:
        if getattr(args, "progress", "text") == "json":
            print(json.dumps({"ev": "say", "msg": f"[RED] {exc}"}, separators=(",", ":")), flush=True)
        else:
            print(f"[RED] {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
