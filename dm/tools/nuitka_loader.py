#!/usr/bin/env python3
"""SHA-256 source-stamped loader for Nuitka-compiled native Python extension modules (.so).

Prevents stale compiled extensions from ever shadowing edited .py sources:
  - Reads `<repo>/.build/nuitka-mods/manifest.json` (or `$NX18_NUITKA_DIR/manifest.json`).
  - Verifies Python ABI tag (`sys.implementation.cache_tag`) and checks each `.py` source's
    live SHA-256 against `manifest.json` before registering its compiled `.so`.
  - Automatically disables itself under `pytest`, `coverage`, or `NX18_USE_NUITKA=0` so unit
    tests and coverage always trace `.py` sources accurately.
  - Provides `export_subprocess_env()` which generates a tiny `sitecustomize.py` and prepends
    it to `PYTHONPATH` so child workers (including `dmsh_build.py`, without modifying any
    `DMSH_CHAIN` source file) automatically load matching Nuitka `.so` modules.
"""
from __future__ import annotations

import hashlib
import importlib.abc
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import sys
from typing import Any

REPO = Path(__file__).resolve().parents[2]
DEFAULT_MOD_DIR = Path(os.environ.get("NX18_NUITKA_DIR") or (REPO / ".build" / "nuitka-mods"))

_ACTIVE_FINDER: _NuitkaManifestFinder | None = None


def is_disabled() -> bool:
    if sys.platform != "darwin":
        return True
    if os.environ.get("NX18_USE_NUITKA") == "0":
        return True
    if os.environ.get("PYTEST_CURRENT_TEST") or os.environ.get("COVERAGE_PROCESS_START") or os.environ.get("COVERAGE_RUN"):
        return True
    return "coverage" in sys.modules


def file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


class _SourceStampedExtensionLoader(importlib.machinery.ExtensionFileLoader):
    def __init__(self, fullname: str, so_path: Path, src_path: Path) -> None:
        super().__init__(fullname, str(so_path))
        self._so_path = str(so_path)
        self._src_path = str(src_path)

    def exec_module(self, module: Any) -> None:
        super().exec_module(module)
        module.__nuitka_binary__ = self._so_path
        module.__file__ = self._src_path
        spec = getattr(module, "__spec__", None)
        if spec is not None:
            spec.origin = self._src_path


class _NuitkaManifestFinder(importlib.abc.MetaPathFinder):
    def __init__(self, verified: dict[str, tuple[Path, Path]]) -> None:
        self.verified = verified

    def find_spec(self, fullname: str, path: Any = None, target: Any = None) -> importlib.machinery.ModuleSpec | None:
        pair = self.verified.get(fullname)
        if pair is None:
            return None
        so_path, src_path = pair
        loader = _SourceStampedExtensionLoader(fullname, so_path, src_path)
        return importlib.util.spec_from_file_location(fullname, str(so_path), loader=loader)


def load_verified_entries(mod_dir: Path | None = None, repo: Path = REPO) -> dict[str, tuple[Path, Path]]:
    base = Path(mod_dir) if mod_dir is not None else DEFAULT_MOD_DIR
    manifest_path = base / "manifest.json"
    if not manifest_path.is_file():
        return {}
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    if not isinstance(data, dict) or data.get("cache_tag") != sys.implementation.cache_tag:
        return {}
    modules = data.get("modules")
    if not isinstance(modules, dict):
        return {}

    verified: dict[str, tuple[Path, Path]] = {}
    for mod_name, entry in modules.items():
        if not isinstance(mod_name, str) or not isinstance(entry, dict):
            continue
        rel_src = entry.get("source")
        want_sha = entry.get("sha256")
        artifact = entry.get("artifact")
        if not (isinstance(rel_src, str) and isinstance(want_sha, str) and isinstance(artifact, str)):
            continue
        src_path = Path(rel_src) if os.path.isabs(rel_src) else (repo / rel_src)
        so_path = base / artifact
        if not (src_path.is_file() and so_path.is_file()):
            continue
        try:
            if file_sha256(src_path) == want_sha:
                verified[mod_name] = (so_path, src_path.resolve())
        except OSError:
            continue
    return verified


def load_verified_map(mod_dir: Path | None = None, repo: Path = REPO) -> dict[str, Path]:
    return {mod_name: so_path for mod_name, (so_path, _src_path) in load_verified_entries(mod_dir=mod_dir, repo=repo).items()}


def activate(mod_dir: Path | None = None, force: bool = False) -> list[str]:
    """Install the SHA-256-verified Nuitka finder at sys.meta_path[0]. Returns activated module names."""
    global _ACTIVE_FINDER
    if not force and is_disabled():
        return []
    entries = load_verified_entries(mod_dir=mod_dir)
    if not entries:
        return []
    os.environ.setdefault("NX18_REPO", str(REPO))
    for _so_path, src_path in entries.values():
        src_dir = str(src_path.parent)
        if src_dir not in sys.path:
            sys.path.insert(0, src_dir)
    if _ACTIVE_FINDER is not None and _ACTIVE_FINDER in sys.meta_path:
        sys.meta_path.remove(_ACTIVE_FINDER)
    _ACTIVE_FINDER = _NuitkaManifestFinder(entries)
    sys.meta_path.insert(0, _ACTIVE_FINDER)
    return sorted(entries)


def ensure_sitecustomize(mod_dir: Path | None = None) -> Path:
    """Write `<mod_dir>/site/sitecustomize.py` so child Python workers auto-activate Nuitka modules."""
    base = Path(mod_dir) if mod_dir is not None else DEFAULT_MOD_DIR
    site_dir = base / "site"
    site_dir.mkdir(parents=True, exist_ok=True)
    tools_dir = str(REPO / "dm" / "tools")
    body = (
        "# Generated by dm/tools/nuitka_loader.py — auto-activates SHA-256-verified Nuitka .so modules.\n"
        "import sys as _nx18_sys\n"
        f"_nx18_td = {tools_dir!r}\n"
        "if _nx18_td not in _nx18_sys.path:\n"
        "    _nx18_sys.path.insert(0, _nx18_td)\n"
        "try:\n"
        "    import nuitka_loader as _nx18_nl\n"
        f"    _nx18_nl.activate({str(base)!r})\n"
        "except Exception:\n"
        "    pass\n"
    )
    target = site_dir / "sitecustomize.py"
    if not target.is_file() or target.read_text(encoding="utf-8") != body:
        tmp = site_dir / f".sitecustomize.py.tmp.{os.getpid()}"
        tmp.write_text(body, encoding="utf-8")
        os.replace(tmp, target)
    return site_dir


def export_subprocess_env(env: dict[str, str] | None = None, mod_dir: Path | None = None) -> dict[str, str]:
    """Return a copy of `env` with `<mod_dir>/site` prepended to PYTHONPATH when compiled modules exist."""
    out = dict(os.environ if env is None else env)
    if is_disabled():
        return out
    base = Path(mod_dir) if mod_dir is not None else DEFAULT_MOD_DIR
    if not (base / "manifest.json").is_file():
        return out
    out.setdefault("NX18_REPO", str(REPO))
    site_dir = str(ensure_sitecustomize(base))
    cur = out.get("PYTHONPATH", "")
    parts = [p for p in cur.split(os.pathsep) if p]
    if site_dir not in parts:
        out["PYTHONPATH"] = os.pathsep.join([site_dir, *parts])
    return out
