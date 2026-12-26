#!/usr/bin/env python3
"""Optional native Rust accelerator dispatcher (`dm/tools/nx18_fast_bin/nx18-fast`).

Every caller keeps its Python path as fallback (when the binary is absent, stale,
or `NX18_NO_RUST=1` is set). Not part of `DMSH_CHAIN`: it only accelerates work
whose output matches the Python implementation.
"""
from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent
CRATE_DIR = ROOT / 'nx18_fast'
DEFAULT_BIN = ROOT / 'nx18_fast_bin' / 'nx18-fast'
_checked: dict[str, bool] = {}


def source_sha() -> str:
    """16-hex-char digest matching `dm/tools/nx18_fast/build.rs`."""
    files = [CRATE_DIR / 'Cargo.toml', CRATE_DIR / 'build.rs']
    src = CRATE_DIR / 'src'
    if src.is_dir():
        files.extend(p for p in src.rglob('*.rs') if p.is_file())
    files = [p for p in files if p.is_file()]
    files.sort(key=lambda p: p.relative_to(CRATE_DIR).as_posix())
    h = hashlib.sha256()
    for p in files:
        h.update(p.relative_to(CRATE_DIR).as_posix().encode('utf-8'))
        h.update(b'\0')
        h.update(p.read_bytes())
        h.update(b'\0')
    return h.hexdigest()[:16]


def find_binary() -> Path | None:
    if os.environ.get('NX18_NO_RUST') == '1':
        return None
    cand = Path(os.environ['NX18_FAST_BIN']) if os.environ.get('NX18_FAST_BIN') else DEFAULT_BIN
    if not cand.is_file() or not os.access(cand, os.X_OK):
        return None
    key = str(cand)
    if key in _checked:
        return cand if _checked[key] else None
    try:
        r = subprocess.run([str(cand), '--source-sha'], capture_output=True, text=True, timeout=5)
        ok = r.returncode == 0
        if ok and CRATE_DIR.is_dir() and os.environ.get('NX18_FAST_ALLOW_STALE') != '1':
            want = source_sha()
            got = r.stdout.strip()
            if got != want:
                print(f'note: nx18-fast binary ({got}) does not match sources ({want}); using Python fallback', file=sys.stderr)
                ok = False
    except (OSError, subprocess.SubprocessError):
        ok = False
    _checked[key] = ok
    return cand if ok else None


def available() -> bool:
    return find_binary() is not None


def run(args: list[str], *, capture: bool = False, check: bool = True, env: dict[str, str] | None = None) -> subprocess.CompletedProcess | None:
    exe = find_binary()
    if exe is None:
        return None
    return subprocess.run(
        [str(exe), *args],
        capture_output=capture,
        text=True,
        check=check,
        env=env,
    )


def run_json_spec(subcmd: str, spec: dict, *, work_dir: str | Path | None = None) -> subprocess.CompletedProcess | None:
    exe = find_binary()
    if exe is None:
        return None
    fd, path = tempfile.mkstemp(prefix=f'nx18fast-{subcmd}-', suffix='.json', dir=str(work_dir) if work_dir else None)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(spec, f, separators=(',', ':'))
        return subprocess.run([str(exe), subcmd, '--spec', path], capture_output=True, text=True, check=False)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
