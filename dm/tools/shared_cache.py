#!/usr/bin/env python3
"""Flock-safe, content-addressed shared build artifact cache under `dm/host/gen/shared-cache/`
(never in the home folder: AGENTS.md). Stores cross-game reusable artifacts:
  - fonts/<sha16>/          (make_shared_fonts.py outputs)
  - mac-launcher/<sha16>/   (prebuilt Mac nxnative launcher binary)
  - ios-libs/<device>-<sha16>/ (prebuilt libvpx.a, libzstd.a, libDmIOSSwift.a)
"""
from __future__ import annotations

import contextlib
import ctypes
import errno
import fcntl
import hashlib
import os
import shutil
import subprocess
import sys
import threading
import time
from collections.abc import Sequence
from pathlib import Path

_TOOLS_DIR = str(Path(__file__).resolve().parent)
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)
import vol_space  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
_clonefile = getattr(ctypes.CDLL(None, use_errno=True), 'clonefile', None)


def root() -> Path:
    env = os.environ.get('DM_SHARED_BUILD_CACHE')
    if env == '0':
        return Path()
    if env:
        return Path(env)
    return REPO / 'dm' / 'host' / 'gen' / 'shared-cache'


def enabled() -> bool:
    return os.environ.get('DM_SHARED_BUILD_CACHE') != '0'


def _gone(func, path, exc):
    if not (isinstance(exc, OSError) and exc.errno == errno.ENOENT):
        raise exc


def _rmtree(path: Path | str) -> None:
    shutil.rmtree(path, onexc=_gone)


def sync_links(folder: str | Path, want: dict[str, str]) -> None:
    """Synchronize symlinks in `folder` to `want`, safe on macOS exFAT volumes where unlinking
    `x` automatically removes its AppleDouble companion `._x`."""
    folder = str(folder)
    for name in sorted(os.listdir(folder), key=lambda n: n.startswith('._')):
        if name not in want:
            p = os.path.join(folder, name)
            if os.path.isdir(p) and not os.path.islink(p):
                _rmtree(p)
            else:
                try:
                    os.unlink(p)
                except FileNotFoundError:
                    pass
    for name, target in want.items():
        p = os.path.join(folder, name)
        if os.path.islink(p) and os.readlink(p) == target:
            continue
        if os.path.lexists(p):
            try:
                os.unlink(p)
            except FileNotFoundError:
                pass
        os.symlink(target, p)


def clone_or_copy(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f'.{dst.name}.tmp-{os.getpid()}-{threading.get_ident()}')

    def _cleanup_tmp() -> None:
        with contextlib.suppress(OSError):
            if tmp.is_dir() and not tmp.is_symlink():
                _rmtree(tmp)
            elif tmp.exists() or tmp.is_symlink():
                tmp.unlink()

    _cleanup_tmp()
    try:
        try:
            if _clonefile is not None and _clonefile(os.fsencode(src), os.fsencode(tmp), 0) == 0:
                if dst.is_dir() and not dst.is_symlink():
                    _rmtree(dst)
                os.replace(tmp, dst)
                return
        except OSError:
            _cleanup_tmp()
        if src.is_dir():
            shutil.copytree(src, tmp, symlinks=True)
        else:
            shutil.copy2(src, tmp)
        if dst.is_dir() and not dst.is_symlink():
            _rmtree(dst)
        os.replace(tmp, dst)
    except BaseException:
        _cleanup_tmp()
        raise


def copy_dir_contents(src_dir: Path, dst_dir: Path) -> None:
    dst_dir.mkdir(parents=True, exist_ok=True)
    for item in src_dir.iterdir():
        if item.name.startswith('.'):
            continue
        clone_or_copy(item, dst_dir / item.name)


@contextlib.contextmanager
def entry_lock(category: str, key: str):
    base = root() / category
    base.mkdir(parents=True, exist_ok=True)
    lock_path = base / f'{key}.lock'
    with open(lock_path, 'a+b') as fh:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        except OSError:
            pass
        try:
            yield base / key
        finally:
            with contextlib.suppress(OSError):
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def touch(path: Path) -> None:
    with contextlib.suppress(OSError):
        now = time.time()
        os.utime(path, (now, now))


def prune(category: str, keep: int = 4) -> None:
    base = root() / category
    if not base.is_dir():
        return
    dirs = []
    for p in base.iterdir():
        if p.is_dir() and not p.name.startswith('.') and not p.name.endswith('.tmp') and '.tmp-' not in p.name:
            with contextlib.suppress(OSError):
                dirs.append((p.stat().st_mtime, p))
    dirs.sort(reverse=True)
    for _, old in dirs[keep:]:
        with contextlib.suppress(OSError):
            _rmtree(old)


def digest_files(paths: Sequence[Path], extra: Sequence[str] = ()) -> str:
    h = hashlib.sha256()
    for p in paths:
        h.update(str(p.name).encode('utf-8'))
        h.update(b'\0')
        try:
            h.update(p.read_bytes())
        except OSError:
            h.update(b'missing')
        h.update(b'\0')
    for s in extra:
        h.update(s.encode('utf-8', 'replace'))
        h.update(b'\0')
    return h.hexdigest()[:16]


def ensure_fonts(out_dir: Path, src_font: Path, py: str | None = None) -> bool:
    """Populate `out_dir` with shared fonts from cache (building once under flock on miss)."""
    tools = REPO / 'dm' / 'tools'
    scripts = [tools / 'make_shared_fonts.py', tools / 'make_ext_font.py']
    if not enabled():
        subprocess.run([py or sys.executable, str(scripts[0]), str(out_dir), str(src_font)], check=True)
        return False
    st = src_font.stat() if src_font.is_file() else None
    key = digest_files(scripts, [str(src_font), str(st.st_size if st else -1), str(st.st_mtime_ns if st else -1)])
    with entry_lock('fonts', key) as cached:
        ready = cached / 'korean.ttf'
        hit = ready.is_file()
        if not hit:
            tmp = cached.with_name(f'.{key}.tmp-{os.getpid()}')
            shutil.rmtree(tmp, ignore_errors=True)
            tmp.mkdir(parents=True, exist_ok=True)
            try:
                subprocess.run([py or sys.executable, str(scripts[0]), str(tmp), str(src_font)], check=True, stdout=subprocess.DEVNULL)
                if cached.is_dir():
                    shutil.rmtree(cached, ignore_errors=True)
                os.replace(tmp, cached)
                prune('fonts', keep=4)
            except BaseException:
                shutil.rmtree(tmp, ignore_errors=True)
                raise
        touch(cached)
        copy_dir_contents(cached, out_dir)
        return hit


def pso_cache_enabled() -> bool:
    return enabled()


def _pso_batch_path(arch: str, key: str) -> Path | None:
    if not arch or not key or len(key) < 2:
        return None
    if any(ch in arch for ch in ('/', '\\', '\0')) or '..' in arch:
        return None
    if any(ch in key for ch in ('/', '\\', '\0')) or '..' in key:
        return None
    return root() / 'pso-batches' / arch / key[:2] / f'{key}.mtl4a'


def get_pso_batch(arch: str, key: str, dst: Path) -> bool:
    """Restore a cached compiled PSO batch `.mtl4a` into `dst` (APFS clonefile when same volume)."""
    if not pso_cache_enabled():
        return False
    cached = _pso_batch_path(arch, key)
    if cached is None:
        return False
    try:
        st = cached.stat()
        if not cached.is_file() or st.st_size <= 0:
            return False
        clone_or_copy(cached, Path(dst))
        touch(cached)
        return True
    except OSError:
        return False


def put_pso_batch(arch: str, key: str, src: Path, *, min_free_bytes: int = 15 << 30) -> bool:
    """Publish a compiled PSO batch `.mtl4a` atomically into the shared cache when space permits."""
    if not pso_cache_enabled():
        return False
    src_p = Path(src)
    cached = _pso_batch_path(arch, key)
    if cached is None:
        return False
    try:
        if not src_p.is_file() or src_p.stat().st_size <= 0:
            return False
        if cached.is_file() and cached.stat().st_size > 0:
            touch(cached)
            return True
        cache_root = root()
        cache_root.mkdir(parents=True, exist_ok=True)
        if min_free_bytes > 0 and vol_space.free_bytes(cache_root) < min_free_bytes:
            return False
        clone_or_copy(src_p, cached)
        return True
    except OSError:
        return False


def prune_pso_batches(max_bytes: int = 8 << 30) -> int:
    """LRU-evict oldest cached PSO batches under a non-blocking lock until total size <= max_bytes."""
    if not pso_cache_enabled():
        return 0
    base = root() / 'pso-batches'
    if not base.is_dir():
        return 0
    lock_path = base / '.prune.lock'
    try:
        fh = open(lock_path, 'a+b')
    except OSError:
        return 0
    try:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0
        entries: list[tuple[float, int, Path]] = []
        total = 0
        for p in base.rglob('*.mtl4a'):
            if p.name.startswith('.') or '.tmp-' in p.name:
                continue
            try:
                st = p.stat()
                if p.is_file():
                    entries.append((st.st_mtime, st.st_size, p))
                    total += st.st_size
            except OSError:
                pass
        if total <= max_bytes:
            return 0
        entries.sort(key=lambda item: item[0])
        deleted = 0
        touched_dirs: set[Path] = set()
        for _, size, p in entries:
            if total <= max_bytes:
                break
            try:
                p.unlink()
                total -= size
                deleted += 1
                touched_dirs.add(p.parent)
            except OSError:
                pass
        for d in sorted(touched_dirs, key=lambda x: len(x.parts), reverse=True):
            with contextlib.suppress(OSError):
                if d != base and not any(d.iterdir()):
                    d.rmdir()
        return deleted
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
        fh.close()


def main(argv: list[str] | None = None) -> int:
    args = argv if argv is not None else sys.argv[1:]
    if len(args) == 3 and args[0] == 'fonts':
        hit = ensure_fonts(Path(args[1]), Path(args[2]), py=os.environ.get('FONT_PY') or sys.executable)
        print('hit' if hit else 'built')
        return 0
    if len(args) == 1 and args[0] == 'root':
        print(root())
        return 0
    print('usage: shared_cache.py fonts <out_dir> <source.ttf> | root', file=sys.stderr)
    return 2


if __name__ == '__main__':
    raise SystemExit(main())
