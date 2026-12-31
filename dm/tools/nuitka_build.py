#!/usr/bin/env python3
"""Compile hot pure-Python NX 18 build modules to native Mach-O .so extensions via Nuitka.

Outputs live in `<repo>/.build/nuitka-mods/` (gitignored) with a SHA-256 source manifest
verified at import time by `dm/tools/nuitka_loader.py`, so edited `.py` sources are never
shadowed by stale `.so` files and `DMSH_CHAIN` hashes are untouched.

Usage:
  python3 dm/tools/nuitka_build.py --modules [--only cb_extent,nso_match] [--force]
  python3 dm/tools/nuitka_build.py --standalone dm/tools/virtual_cart_tool.py
  python3 dm/tools/nuitka_build.py --verify
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
import nuitka_loader  # noqa: E402

DEFAULT_TARGETS: tuple[tuple[str, str], ...] = (
    ("cb_extent", "dm/gfx/tools/cb_extent.py"),
    ("nso_match", "dm/tools/nso_match.py"),
    ("dmsh_reflect", "dm/gfx/tools/dmsh_reflect.py"),
    ("dmsh_rewrite", "dm/gfx/tools/dmsh_rewrite.py"),
    ("pso_offline", "dm/gfx/tools/pso_offline.py"),
)


def _nuitka_env() -> dict[str, str]:
    env = os.environ.copy()
    if Path("/Volumes/LaCie/tools").is_dir():
        env.setdefault("NUITKA_CACHE_DIR", "/Volumes/LaCie/tools/nuitka-cache")
    if "DEVELOPER_DIR" not in env and Path("/Applications/Xcode.app/Contents/Developer").is_dir():
        env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    return env


def _probe_nuitka_python(preferred: str | None = None) -> str:
    candidates: list[str] = []
    if preferred:
        candidates.append(preferred)
    candidates.append(sys.executable)
    for extra in (
        "/Volumes/LaCie/tools/nuitka-py313-venv/bin/python3",
        str(REPO / ".venv" / "bin" / "python3"),
        "/opt/homebrew/bin/python3.13",
    ):
        if extra not in candidates:
            candidates.append(extra)
    for cand in candidates:
        if not cand or not Path(cand).is_file():
            continue
        r = subprocess.run([cand, "-m", "nuitka", "--version"], env=_nuitka_env(), capture_output=True, text=True)
        if r.returncode == 0:
            return cand
    raise SystemExit("nuitka_build.py: Nuitka is not installed in any detected Python; run `python3 -m pip install nuitka`.")


def _python_cache_tag(py_exe: str) -> str:
    r = subprocess.run(
        [py_exe, "-c", "import sys; print(sys.implementation.cache_tag)"],
        capture_output=True,
        text=True,
        check=True,
    )
    return r.stdout.strip()


def build_modules(
    out_dir: Path,
    only: set[str] | None = None,
    force: bool = False,
    py_exe: str | None = None,
) -> Path:
    py = _probe_nuitka_python(py_exe)
    cache_tag = _python_cache_tag(py)
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = out_dir / "manifest.json"
    existing_mods: dict[str, dict[str, str]] = {}
    if manifest_path.is_file():
        try:
            old = json.loads(manifest_path.read_text(encoding="utf-8"))
            if old.get("cache_tag") == cache_tag and isinstance(old.get("modules"), dict):
                existing_mods = dict(old["modules"])
        except (OSError, json.JSONDecodeError):
            existing_mods = {}

    env = _nuitka_env()
    updated = dict(existing_mods)
    selected = [(name, rel) for name, rel in DEFAULT_TARGETS if only is None or name in only]
    if not selected:
        raise SystemExit(f"nuitka_build.py: no targets matched --only={sorted(only or ())}")

    for name, rel in selected:
        src = REPO / rel
        if not src.is_file():
            raise SystemExit(f"nuitka_build.py: source not found: {src}")
        sha = nuitka_loader.file_sha256(src)
        prev = existing_mods.get(name)
        if not force and prev and prev.get("sha256") == sha and (out_dir / prev.get("artifact", "")).is_file():
            print(f"nuitka_build: {name} up-to-date ({prev['artifact']})")
            continue

        print(f"nuitka_build: compiling {name} ({rel}) with {py}...")
        with tempfile.TemporaryDirectory(prefix=f"nx18_nuitka_{name}_") as td:
            cmd = [
                py,
                "-m",
                "nuitka",
                "--mode=module",
                "--clang",
                "--lto=no",
                "--no-pyi-file",
                "--remove-output",
                f"--output-dir={td}",
                str(src),
            ]
            r = subprocess.run(cmd, env=env, cwd=td)
            if r.returncode != 0:
                print(
                    f"nuitka_build: warning: skipping {name} ({rel}); upstream Nuitka exited {r.returncode} (will run from .py source)",
                    file=sys.stderr,
                )
                updated.pop(name, None)
                continue
            built = sorted(Path(td).glob(f"{name}*.so"))
            if not built:
                print(f"nuitka_build: warning: Nuitka produced no .so for {name}; skipping", file=sys.stderr)
                updated.pop(name, None)
                continue
            dst = out_dir / built[0].name
            shutil.copy2(built[0], dst)
            updated[name] = {
                "source": rel,
                "sha256": sha,
                "artifact": dst.name,
            }
            print(f"nuitka_build: wrote {dst} ({dst.stat().st_size} bytes)")
    if not updated:
        raise SystemExit("nuitka_build.py: no modules compiled successfully")

    manifest = {
        "version": 1,
        "python": py,
        "cache_tag": cache_tag,
        "modules": updated,
    }
    tmp = manifest_path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, manifest_path)
    nuitka_loader.ensure_sitecustomize(out_dir)
    print(f"nuitka_build: manifest updated at {manifest_path} ({len(updated)} modules, {cache_tag})")
    return manifest_path


def build_standalone(script: Path, out_dir: Path, py_exe: str | None = None) -> Path:
    py = _probe_nuitka_python(py_exe)
    src = script if script.is_absolute() else (REPO / script)
    if not src.is_file():
        raise SystemExit(f"nuitka_build.py: script not found: {src}")
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = [
        py,
        "-m",
        "nuitka",
        "--standalone",
        "--clang",
        "--lto=no",
        "--remove-output",
        f"--output-dir={out_dir}",
        str(src),
    ]
    r = subprocess.run(cmd, env=_nuitka_env())
    if r.returncode != 0:
        raise SystemExit(f"nuitka_build.py: standalone build failed for {src} (exit {r.returncode})")
    dist_dir = out_dir / f"{src.stem}.dist"
    print(f"nuitka_build: standalone bundle ready at {dist_dir}")
    return dist_dir


def verify_modules(out_dir: Path) -> int:
    manifest_path = out_dir / "manifest.json"
    if not manifest_path.is_file():
        print(f"nuitka_build: no manifest at {manifest_path}; run --modules first", file=sys.stderr)
        return 1
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    py = manifest.get("python") or sys.executable
    if not Path(py).is_file():
        py = sys.executable
    modules = manifest.get("modules", {})
    if not modules:
        print("nuitka_build: manifest has 0 compiled modules", file=sys.stderr)
        return 1

    # Run verification in a clean child process of the manifest's Python without dm/gfx/tools pre-seeded.
    probe = (
        "import importlib, json, os, sys\n"
        "from pathlib import Path\n"
        f"sys.path.insert(0, {str(HERE)!r})\n"
        "import nuitka_loader\n"
        f"loaded = nuitka_loader.activate({str(out_dir)!r}, force=True)\n"
        "res = {}\n"
        f"want_dm = str((Path({str(REPO)!r}) / 'dm').resolve())\n"
        f"want_ios = str((Path({str(REPO)!r}) / 'dm' / 'ios' / 'project.yml').resolve())\n"
        "for name in loaded:\n"
        "    m = importlib.import_module(name)\n"
        "    mod_file = getattr(m, '__file__', '')\n"
        "    entry = {\n"
        "        'file': mod_file,\n"
        "        'binary': getattr(m, '__nuitka_binary__', ''),\n"
        "        'file_readable': bool(mod_file) and os.path.isfile(mod_file),\n"
        "        'compiled': '__compiled__' in m.__dict__,\n"
        "    }\n"
        "    if name == 'pso_offline':\n"
        "        entry['dm_ok'] = str(Path(m.DM).resolve()) == want_dm\n"
        "        entry['ios_ok'] = str(Path(m.IOS_PROJECT).resolve()) == want_ios\n"
        "    elif name == 'nso_match':\n"
        "        m.registered_cuts('0' * 32)\n"
        "        entry['cuts_ok'] = True\n"
        "    elif name == 'cb_extent':\n"
        "        entry['standalone_ok'] = True\n"
        "    res[name] = entry\n"
        "print(json.dumps(res))\n"
    )
    clean_env = {k: v for k, v in os.environ.items() if k not in ("PYTEST_CURRENT_TEST", "COVERAGE_PROCESS_START", "COVERAGE_RUN", "NX18_USE_NUITKA", "NX18_REPO")}
    r = subprocess.run([py, "-c", probe], env=clean_env, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr or r.stdout, file=sys.stderr)
        return r.returncode
    loaded = json.loads(r.stdout.strip())
    for name in sorted(modules):
        info = loaded.get(name) or {}
        binary = info.get("binary", "")
        mod_file = info.get("file", "")
        compiled = bool(info.get("compiled"))
        binary_ok = bool(binary) and binary.endswith(".so") and Path(binary).resolve().parent == out_dir.resolve()
        want_src = (REPO / modules[name]["source"]).resolve()
        file_ok = bool(info.get("file_readable")) and bool(mod_file) and Path(mod_file).resolve() == want_src
        if not (compiled and binary_ok):
            print(f"nuitka_build: [RED] {name} did not load from compiled .so (got {info!r})", file=sys.stderr)
            return 1
        if not file_ok:
            print(f"nuitka_build: [RED] {name}.__file__ did not resolve to readable source {want_src} (got {info!r})", file=sys.stderr)
            return 1
        if name == "pso_offline" and not (info.get("dm_ok") and info.get("ios_ok")):
            print(f"nuitka_build: [RED] pso_offline repo anchor mismatch (got {info!r})", file=sys.stderr)
            return 1
        if name == "nso_match" and not info.get("cuts_ok"):
            print(f"nuitka_build: [RED] nso_match.registered_cuts failed (got {info!r})", file=sys.stderr)
            return 1
        if name == "cb_extent" and not info.get("standalone_ok"):
            print(f"nuitka_build: [RED] cb_extent standalone import failed (got {info!r})", file=sys.stderr)
            return 1
        artifact = out_dir / modules[name]["artifact"]
        print(f"nuitka_build: verified {name} -> {artifact}")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Compile and verify Nuitka native Mach-O modules for NX 18.")
    ap.add_argument("--modules", action="store_true", help="Compile hot pure-Python modules to .so in .build/nuitka-mods/")
    ap.add_argument("--only", help="Comma-separated subset of module names for --modules (e.g. cb_extent,nso_match)")
    ap.add_argument("--force", action="store_true", help="Rebuild even when SHA-256 matches manifest.json")
    ap.add_argument("--standalone", help="Compile a standalone zero-Python macOS bundle for the given script path")
    ap.add_argument("--verify", action="store_true", help="Verify manifest .so modules load cleanly in a fresh Python")
    ap.add_argument("--out-dir", help="Override output directory (default: .build/nuitka-mods or .build/nuitka-bin)")
    ap.add_argument("--python", help="Explicit Python interpreter with Nuitka installed")
    args = ap.parse_args(argv)

    if not (args.modules or args.standalone or args.verify):
        ap.error("specify --modules, --standalone <script>, or --verify")

    mod_dir = Path(args.out_dir) if args.out_dir else nuitka_loader.DEFAULT_MOD_DIR
    if args.modules:
        only = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
        build_modules(mod_dir, only=only, force=args.force, py_exe=args.python)
    if args.standalone:
        bin_dir = Path(args.out_dir) if args.out_dir else (REPO / ".build" / "nuitka-bin")
        build_standalone(Path(args.standalone), bin_dir, py_exe=args.python)
    if args.verify:
        return verify_modules(mod_dir)
    return 0


if __name__ == "__main__":
    sys.exit(main())
