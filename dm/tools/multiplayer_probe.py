#!/usr/bin/env python3
"""General Horizon Local Wireless (nn::ldn) multiplayer capability probe.

Checks guest code modules (excluding Nintendo's `sdk` and `rtld`) for imports of
`nn::ldn::GetNetworkInfo` (`_ZN2nn3ldn14GetNetworkInfo`), which real Local Wireless
titles require to read connected station nodes and IPv4 addresses, while avoiding
false positives from:
  - `control.nacp` LocalCommunicationId and `main.npdm` ACI0 `ldn:u` (both populated
    by Nintendo's default SDK templates on single-player titles),
  - `sdk` / `rtld` (which always export `nn::ldn`), and
  - Unreal Engine 4/5's unused `OnlineSubsystemSwitch` `FLdnManager` stub (which links
    13 `nn::ldn` symbols on single-player UE games without `GetNetworkInfo`).

Usage:
  multiplayer_probe.py --json <path>...
"""
import json
import os
import re
import struct
import sys
from pathlib import Path

_TOOLS_DIR = Path(__file__).resolve().parent
_SCRIPTS_DIR = _TOOLS_DIR.parents[1] / 'scripts'
for _p in (str(_TOOLS_DIR), str(_SCRIPTS_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from decomp import lz4_block

LDN_NEEDLE = b'_ZN2nn3ldn14GetNetworkInfo'
SKIP_MODULES = {
    'sdk',
    'rtld',
    'sdk.patched.bin',
    'rtld.patched.bin',
    'main.npdm',
    'control.nacp',
}


def _should_skip_name(name: str) -> bool:
    if not name or name.startswith('.'):
        return True
    low = name.lower()
    return low in SKIP_MODULES


def nso_bytes_has_multiplayer(data: bytes) -> bool:
    """Return True if an NSO0, NRO0, or raw/patched module imports nn::ldn::GetNetworkInfo."""
    if not data:
        return False
    if len(data) >= 0x68 and data[:4] == b'NSO0':
        flags = struct.unpack_from('<I', data, 0x0C)[0]
        ro_off, _ro_mem, ro_size = struct.unpack_from('<III', data, 0x20)
        ro_csize = struct.unpack_from('<I', data, 0x64)[0]
        if ro_size == 0:
            return False
        if flags & 2:
            if ro_off + ro_csize <= len(data) and ro_csize > 0 and ro_size <= (512 << 20):
                try:
                    ro = lz4_block(data[ro_off:ro_off + ro_csize], ro_size)
                    return LDN_NEEDLE in ro
                except Exception:
                    return LDN_NEEDLE in data
            return False
        if ro_off + ro_size <= len(data):
            return LDN_NEEDLE in data[ro_off:ro_off + ro_size]
        return False
    return LDN_NEEDLE in data


def probe_exefs_dir(exefs_dir: Path, nro_dir: Path | None = None) -> bool | None:
    """Inspect non-sdk/rtld modules inside an ExeFS (and optional romfs_nro) directory."""
    inspected = False
    if exefs_dir.is_dir():
        for p in sorted(exefs_dir.iterdir()):
            if not p.is_file() or _should_skip_name(p.name):
                continue
            inspected = True
            try:
                if nso_bytes_has_multiplayer(p.read_bytes()):
                    return True
            except OSError:
                continue
    if nro_dir is not None and nro_dir.is_dir():
        for p in sorted(nro_dir.rglob('*')):
            if not p.is_file() or _should_skip_name(p.name):
                continue
            inspected = True
            try:
                if nso_bytes_has_multiplayer(p.read_bytes()):
                    return True
            except OSError:
                continue
    return False if inspected else None


def probe_version_dirs(dirs) -> bool | None:
    """Inspect ordered version directories (each holding ExeFS/ and optional romfs_nro/)."""
    for d in dirs:
        dp = Path(d)
        for sub in ('ExeFS', 'exefs'):
            exefs = dp / sub
            if exefs.is_dir():
                res = probe_exefs_dir(exefs, dp / 'romfs_nro')
                if res is not None:
                    return res
    return None


def _nx_read_slice(n, file_idx: int, start: int, length: int) -> bytes:
    """Read byte range [start, start + length) from file_idx inside a pack_nx.Nx archive."""
    if length <= 0:
        return b''
    size, first, count, _, _ = n.files[file_idx]
    end = min(size, start + length)
    if start >= end:
        return b''
    out = bytearray()
    pos = 0
    for k in range(count):
        if pos >= end:
            break
        bid = n.refs[first + k]
        # Peek uncompressed block length without decoding blocks strictly before `start`.
        blk_len = n.blocks[bid][1]
        blk_end = pos + blk_len
        if blk_end <= start:
            pos = blk_end
            continue
        raw = bytes(n.block(bid))
        lo = max(0, start - pos)
        hi = min(len(raw), end - pos)
        if lo < hi:
            out.extend(raw[lo:hi])
        pos = blk_end
    return bytes(out)


def _nx_stream_contains(n, file_idx: int, needle: bytes) -> bool:
    """Stream-scan an archive file's blocks for needle with overlap, avoiding full buffering."""
    _size, first, count, _, _ = n.files[file_idx]
    overlap = len(needle) - 1
    tail = b''
    for k in range(count):
        chunk = bytes(n.block(n.refs[first + k]))
        if needle in (tail + chunk):
            return True
        if overlap > 0:
            buf = tail + chunk
            tail = buf[-overlap:] if len(buf) >= overlap else buf
    return False


def _nx_probe_extra_patched(n) -> bool | None:
    """If an .nx Virtual Cart carries prebuilt playable patched binaries in Extra Files, scan them."""
    import pack_nx   # pyright: ignore[reportMissingImports]
    extra = getattr(n, 'extra_root', pack_nx.NO)
    if extra == pack_nx.NO:
        return None
    inspected = False
    stack = [extra]
    while stack:
        d = stack.pop()
        for raw_name, isdir, idx in n.children(d):
            if isdir:
                stack.append(idx)
                continue
            name = os.fsdecode(raw_name)
            if not name.endswith('.patched.bin') or _should_skip_name(name):
                continue
            inspected = True
            if _nx_stream_contains(n, idx, LDN_NEEDLE):
                return True
    return False if inspected else None


def _probe_nx(path: Path) -> bool | None:
    import pack_nx   # pyright: ignore[reportMissingImports]
    with pack_nx.Nx(path) as n:
        extra_res = _nx_probe_extra_patched(n)
        if extra_res is True:
            return True
        snaps = [
            s for s in n.snapshots
            if s.type != pack_nx.DLC and s.exefs != pack_nx.NO
        ]
        snaps.sort(key=lambda s: s.version, reverse=True)
        for s in snaps:
            inspected = False
            for raw_name, isdir, fi in n.children(s.exefs):
                if isdir:
                    continue
                name = os.fsdecode(raw_name)
                if _should_skip_name(name):
                    continue
                inspected = True
                head = n.head(fi, 0x80)
                if len(head) >= 0x68 and head[:4] == b'NSO0':
                    flags = struct.unpack_from('<I', head, 0x0C)[0]
                    ro_off, _ro_mem, ro_size = struct.unpack_from('<III', head, 0x20)
                    ro_csize = struct.unpack_from('<I', head, 0x64)[0]
                    if ro_size == 0:
                        continue
                    if flags & 2:
                        if ro_csize > 0 and ro_size <= (512 << 20):
                            comp = _nx_read_slice(n, fi, ro_off, ro_csize)
                            try:
                                if LDN_NEEDLE in lz4_block(comp, ro_size):
                                    return True
                            except Exception:
                                pass
                    else:
                        ro = _nx_read_slice(n, fi, ro_off, ro_size)
                        if LDN_NEEDLE in ro:
                            return True
                elif _nx_stream_contains(n, fi, LDN_NEEDLE):
                    return True
            if inspected:
                return False
    return None


def _probe_nup(path: Path) -> bool | None:
    import pack_nup   # pyright: ignore[reportMissingImports]
    with pack_nup.Nup(path) as n:
        pkgs = [
            k for k in n.packages
            if k.kind != pack_nup.ADDON and k.exefs != pack_nup.NO_DIR
        ]
        pkgs.sort(key=lambda k: k.version, reverse=True)
        for pkg in pkgs:
            inspected = False
            for raw_name, isdir, fi in n.children(pkg.exefs):
                if isdir:
                    continue
                name = os.fsdecode(raw_name)
                if _should_skip_name(name):
                    continue
                inspected = True
                if nso_bytes_has_multiplayer(n.read(fi)):
                    return True
            if inspected:
                return False
    return None


def _ver_sort_key(p: Path) -> int:
    m = re.match(r'^v(\d+)$', p.name, re.IGNORECASE)
    return int(m.group(1)) if m else -1


def probe_source(path: Path) -> bool | None:
    """Fast non-extracting probe for an .nx, .nup, dump folder, or folder with prior extract/."""
    p = Path(path)
    if not p.exists():
        return None
    if p.is_file():
        suf = p.suffix.lower()
        if suf == '.nx':
            try:
                return _probe_nx(p)
            except Exception:
                return None
        if suf == '.nup':
            try:
                return _probe_nup(p)
            except Exception:
                return None
        # Single NSP/XCI file: check sibling build/extract folders if present
        p = p.parent

    if p.is_dir():
        # 1. Direct dump folder (exefs/ or ExeFS/)
        for sub in ('exefs', 'ExeFS'):
            if (p / sub).is_dir():
                res = probe_exefs_dir(p / sub, nro_dir=p / 'romfs_nro')
                if res is not None:
                    return res
        # 2. Single .nx or .nup directly inside the folder
        nx_files = sorted(f for f in p.iterdir() if f.is_file() and f.suffix.lower() == '.nx' and not f.name.startswith('.'))
        if len(nx_files) == 1:
            try:
                res = _probe_nx(nx_files[0])
                if res is not None:
                    return res
            except Exception:
                pass
        nup_files = sorted(f for f in p.iterdir() if f.is_file() and f.suffix.lower() == '.nup' and not f.name.startswith('.'))
        if len(nup_files) == 1:
            try:
                res = _probe_nup(nup_files[0])
                if res is not None:
                    return res
            except Exception:
                pass
        # 3. Prior extraction folders beside an NSP folder (build/extract/v*, *_build/extract/v*)
        extract_roots = []
        if (p / 'build' / 'extract').is_dir():
            extract_roots.append(p / 'build' / 'extract')
        for child in sorted(p.iterdir()):
            if child.is_dir() and child.name.endswith('_build') and (child / 'extract').is_dir():
                extract_roots.append(child / 'extract')
        for root in extract_roots:
            vdirs = sorted((d for d in root.iterdir() if d.is_dir()), key=_ver_sort_key, reverse=True)
            res = probe_version_dirs(vdirs)
            if res is not None:
                return res
    return None


def main(argv: list[str]) -> int:
    args = argv[1:]
    if not args or args[0] != '--json':
        sys.stderr.write('usage: multiplayer_probe.py --json <path>...\n')
        return 2
    out = {}
    for raw in args[1:]:
        out[raw] = probe_source(Path(raw))
    print(json.dumps(out))
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
