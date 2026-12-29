#!/usr/bin/env python3
"""Stage an on-device Single-App Cartridge folder (Documents/Games/<TITLE_ID>/) for NX 18 Beam.

Usage:
  cartridge.py --game <title_id> --work <work_dir> --out <out_game_dir>
               [--name <name>] [--version <ver>] [--romfs <path>] [--msl <path>]
               [--pso <path>] [--art-dir <dir>] [--dylib <path>]
               [--signed-mode unsigned|p12|sidestore_bundled]
               [--romfs-mode clone|copy|symlink]
"""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from xml.sax.saxutils import escape as xml_escape

HERE = Path(__file__).resolve().parent
DM_DIR = HERE.parents[1]
GAMES_DIR = DM_DIR / 'games'
if str(GAMES_DIR) not in sys.path:
    sys.path.insert(0, str(GAMES_DIR))
import game  # noqa: E402

CARTRIDGE_SCHEMA = 1
PG = 0x4000
SIGNED_MODES = ('unsigned', 'p12', 'sidestore_bundled')
ROMFS_MODES = ('clone', 'copy', 'symlink')
DEFAULT_MIN_IOS = '27.2'


def _r16(x: int) -> int:
    return (x + PG - 1) & ~(PG - 1)


def _dmsh_chain() -> str:
    h = DM_DIR / 'gfx' / 'nvn' / 'dmsh_chain.h'
    if h.is_file():
        m = re.search(r'^#define\s+DMSH_CHAIN\s+"([^"]+)"', h.read_text(encoding='utf-8'), re.M)
        if m:
            return m.group(1)
    return ''


def _write_json(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    text = json.dumps(obj, indent=2, ensure_ascii=False) + '\n'
    tmp = path.with_name(path.name + '.tmp')
    tmp.write_text(text, encoding='utf-8')
    tmp.replace(path)


def _clone_or_copy_file(src: Path, dst: Path, mode: str = 'clone') -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() and not dst.is_symlink():
        try:
            if src.resolve() == dst.resolve():
                return
        except OSError:
            pass
    if dst.is_symlink() or dst.exists():
        if dst.is_dir() and not dst.is_symlink():
            shutil.rmtree(dst)
        else:
            dst.unlink()
    if mode == 'symlink':
        dst.symlink_to(src.resolve())
        return
    if mode == 'clone':
        tmp = dst.with_name(dst.name + f'.tmp-{os.getpid()}')
        if tmp.exists() or tmp.is_symlink():
            tmp.unlink()
        r = subprocess.run(['/bin/cp', '-cp', '--', str(src), str(tmp)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0 and tmp.exists():
            tmp.replace(dst)
            return
        if tmp.exists():
            tmp.unlink()
    shutil.copy2(src, dst)


def _clone_or_copy_tree(src: Path, dst: Path, mode: str = 'clone') -> None:
    if dst.is_symlink():
        dst.unlink()
    elif dst.exists():
        shutil.rmtree(dst)
    if mode == 'symlink':
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.symlink_to(src.resolve())
        return
    dst.mkdir(parents=True, exist_ok=True)
    if mode == 'clone':
        r = subprocess.run(['/bin/cp', '-cRp', '--', f'{src}/.', str(dst)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0:
            for junk in dst.rglob('._*'):
                try:
                    junk.unlink()
                except OSError:
                    pass
            for junk in dst.rglob('.DS_Store'):
                try:
                    junk.unlink()
                except OSError:
                    pass
            return
        shutil.rmtree(dst)
    shutil.copytree(src, dst, ignore=shutil.ignore_patterns('._*', '.DS_Store', '*.tmp-*'))


def _read_build_id(fixups_path: Path) -> str:
    if not fixups_path.is_file():
        return ''
    with fixups_path.open('r', encoding='utf-8', errors='replace') as f:
        for line in f:
            m = re.match(r'^#\s*BUILD_ID\s+([0-9a-fA-F]{16,64})', line)
            if m:
                return m.group(1).lower()
    return ''


def _module_sections(name: str, bin_path: Path, fixups_path: Path, tag: str = '') -> list:
    """Compute 16 KiB-aligned Mach-O section pieces matching dm/ios/tools/gen_embed.py."""
    hdr = {}
    with fixups_path.open('r', encoding='utf-8', errors='replace') as f:
        for line in f:
            if line.startswith('# '):
                parts = line[2:].split(maxsplit=1)
                if len(parts) == 2:
                    hdr[parts[0]] = parts[1].strip()
    if 'TEXT_END' not in hdr or 'PATCH_OFF' not in hdr:
        return []
    te = int(hdr['TEXT_END'], 16)
    po = int(hdr['PATCH_OFF'], 16)
    sz = bin_path.stat().st_size
    a, end = _r16(te), _r16(sz)
    if po < 0:
        fl = int(hdr['FILE_IMAGE_LEN'], 16)
        bl = int(hdr.get('BACK_LEN', '0'), 16)
        parts = [(0, a), (a, fl), (fl, end - bl)]
        if bl:
            parts.append((end - bl, end))
    else:
        parts = [(0, a), (a, po), (po, end)]
    sect_names = (
        ('__TEXT', f'__dm{tag}{name}x0'),
        (f'__DM{tag}{name}W', '__img'),
        ('__TEXT', f'__dm{tag}{name}x1'),
        ('__TEXT', f'__dm{tag}{name}x2'),
    )
    out = []
    for (seg, sect), (lo, hi) in zip(sect_names, parts):
        out.append({
            'segment': seg,
            'section': sect,
            'file_offset': lo,
            'file_end': hi,
            'file_fill': max(0, min(hi, sz) - lo),
            'size': hi - lo,
        })
    return out


def _find_first(candidates: list) -> Path | None:
    for p in candidates:
        if p and p.exists():
            return p
    return None


def _write_framework_plist(fw_dir: Path, title_id: str, version: str) -> None:
    fw_name = f'Game_{title_id}'
    safe_fw = xml_escape(fw_name)
    safe_tid = xml_escape(title_id)
    safe_ver = xml_escape(version)
    plist = fw_dir / 'Info.plist'
    content = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0">\n'
        '<dict>\n'
        f'  <key>CFBundleExecutable</key><string>{safe_fw}</string>\n'
        f'  <key>CFBundleIdentifier</key><string>com.nx18.cartridge.{safe_tid}</string>\n'
        f'  <key>CFBundleName</key><string>{safe_fw}</string>\n'
        '  <key>CFBundlePackageType</key><string>FMWK</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{safe_ver}</string>\n'
        '  <key>CFBundleVersion</key><string>1</string>\n'
        f'  <key>MinimumOSVersion</key><string>{DEFAULT_MIN_IOS}</string>\n'
        '</dict>\n'
        '</plist>\n'
    )
    plist.write_text(content, encoding='utf-8')


def _discover_profile_roots(work: Path, game_id: str) -> list[Path]:
    """Find provisional or derived profile roots beside `work` so DM_GAMES_DIR resolves games outside dm/games/."""
    tid = game_id.upper()
    candidates: list[Path] = []
    if work.is_dir():
        p_main = work / 'profile'
        if p_main.is_dir():
            candidates.append(p_main)
        extra_prof = [
            p for p in work.iterdir()
            if p.is_dir() and p.name.startswith('profile') and p.name != 'profile'
        ]
        extra_prof.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        candidates.extend(extra_prof)
    parent = work.parent
    if parent.is_dir():
        for p in (parent / f'{tid}_build' / 'profile', parent / 'profile'):
            if p.is_dir():
                candidates.append(p)
    found: list[Path] = []
    for root in candidates:
        if (root / tid / 'game.tsv').is_file() or any(root.glob('*/game.tsv')):
            if root not in found:
                found.append(root)
    return found


def _load_or_synthesize_game(
    game_id: str,
    work: Path,
    work_dm_roots: list[Path],
    name: str | None,
    scratch_dir: Path,
) -> game.Game:
    """Load the game profile from dm/games or discovered provisional profile dirs, else synthesize a valid fallback."""
    extra = game.extra_dirs()
    discovered = _discover_profile_roots(work, game_id)
    if discovered:
        merged = game.join_games_dir(extra + discovered)
        if merged:
            os.environ['DM_GAMES_DIR'] = merged
    load_id = game_id.upper() if os.sep not in str(game_id) else game_id
    try:
        return game.load(load_id)
    except SystemExit:
        pass

    tid = game_id.upper()
    order = ['main', *(f'subsdk{i}' for i in range(10)), 'sdk']
    mods = [
        m for m in order
        if any((r / f'{m}.fixups.tsv').is_file() for r in work_dm_roots if r.is_dir())
    ]
    if not mods:
        mods = ['main', 'sdk']
    is_sw2 = tid.startswith('0400')
    mem_reserve = '0x280000000' if is_sw2 else '0x140000000'
    mem_alias = '0x140000000' if is_sw2 else '0xB8000000'
    mem_stack = '0x10000000'
    app_pool = '0x240000000' if is_sw2 else '0xCD500000'
    display_name = (name or tid).replace('\t', ' ').replace('\n', ' ').strip() or tid
    synth_dir = scratch_dir / tid
    synth_dir.mkdir(parents=True, exist_ok=True)
    lines = [
        f'title_id\t{tid}',
        f'program_id\t{tid}',
        f'name\t{display_name}',
        f'modules\t{" ".join(mods)}',
        'romfs_marker\t.',
        f'mem_reserve\t{mem_reserve}',
        f'mem_alias\t{mem_alias}',
        f'mem_stack\t{mem_stack}',
        f'app_pool\t{app_pool}',
    ]
    (synth_dir / 'game.tsv').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    return game.Game(synth_dir)


def stage_cartridge(
    game_id: str,
    work_dir: Path,
    out_dir: Path,
    *,
    name: str | None = None,
    version: str | None = None,
    romfs: Path | None = None,
    msl: Path | None = None,
    pso: Path | None = None,
    art_dir: Path | None = None,
    dylib: Path | None = None,
    signed_mode: str = 'unsigned',
    romfs_mode: str = 'clone',
    tag: str = '',
) -> dict:
    if signed_mode not in SIGNED_MODES:
        raise ValueError(f'signed_mode must be one of {SIGNED_MODES}: {signed_mode}')
    if romfs_mode not in ROMFS_MODES:
        raise ValueError(f'romfs_mode must be one of {ROMFS_MODES}: {romfs_mode}')

    work = work_dir.resolve()
    out = out_dir.resolve()
    dm_out = out / 'dm'
    dm_out.mkdir(parents=True, exist_ok=True)
    for sub in ('save', 'cheats', 'Companion', 'captures'):
        (out / sub).mkdir(parents=True, exist_ok=True)

    # Search roots for work artifacts (flat work_dir, work_dir/dm, newest non-partial work_dir/patched*, and pre-staged out/dm)
    work_dm_roots = [work]
    if (work / 'dm').is_dir():
        work_dm_roots.append(work / 'dm')
    if work.is_dir():
        patched_dirs = [
            p for p in work.iterdir()
            if p.is_dir() and p.name.startswith('patched') and not p.name.endswith('.partial')
        ]
        patched_dirs.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        work_dm_roots.extend(patched_dirs)
    if dm_out.is_dir() and dm_out not in work_dm_roots:
        work_dm_roots.append(dm_out)

    with tempfile.TemporaryDirectory(prefix='nx18-cart-profile-') as tmp_prof:
        g = _load_or_synthesize_game(game_id, work, work_dm_roots, name, Path(tmp_prof))
        rp = game.runtime_dict(g)
        tid = g.id.upper()

        # 1. dm/profile.json (exact runtime_dict output)
        _write_json(dm_out / 'profile.json', rp)

        # 2. Rewriter metadata: *.fixups.tsv, *.gates.*, *.cuts.tsv, *.obs.tsv, nro.tsv
        meta_patterns = ('*.fixups.tsv', '*.gates.bin', '*.gates.tsv', '*.cuts.tsv', '*.obs.tsv')
        for root in work_dm_roots:
            if not root.is_dir() or root.resolve() == dm_out.resolve():
                continue
            for pat in meta_patterns:
                for src in sorted(root.glob(pat)):
                    if src.is_file():
                        _clone_or_copy_file(src, dm_out / src.name)
            nro_tsv = root / 'nro.tsv'
            if nro_tsv.is_file():
                _clone_or_copy_file(nro_tsv, dm_out / 'nro.tsv')

        # 3. Shader tables & launcher.json
        table_names = (
            'shader_map.tsv',
            'c1_full.tsv',
            'cb_extent.tsv',
            'shader_pairs.tsv',
            'pso_manifest.tsv',
            'ounce_img_1x.tsv',
            'pso_pairs.tsv',
        )
        table_search_roots = [r for r in work_dm_roots if r.resolve() != dm_out.resolve()]
        for tbl in table_names:
            src = _find_first([r / tbl for r in table_search_roots] + [g.table(tbl)])
            if src and src.is_file():
                _clone_or_copy_file(src, dm_out / tbl)
        launcher = _find_first([r / 'launcher.json' for r in table_search_roots])
        if launcher and launcher.is_file():
            _clone_or_copy_file(launcher, dm_out / 'launcher.json')

    # Determine main build ID and display version
    build_id = _read_build_id(dm_out / 'main.fixups.tsv')
    resolved_ver = version
    if not resolved_ver:
        if build_id:
            for bid, disp in rp['display_versions']:
                if bid.lower() == build_id:
                    resolved_ver = disp
                    break
        if not resolved_ver:
            resolved_ver = '1.0.0'
    resolved_name = name if name is not None else rp['name']

    # 4. msl/
    msl_relpath = ''
    if msl is not None:
        msl_src = msl.resolve()
        if not msl_src.exists():
            raise FileNotFoundError(f'msl path not found: {msl_src}')
        msl_out = out / 'msl'
        msl_out.mkdir(parents=True, exist_ok=True)
        chain = _dmsh_chain()
        if msl_src.is_file():
            target_name = msl_src.name if msl_src.name.startswith('b-') else (f'b-{chain}.img' if chain else msl_src.name)
            _clone_or_copy_file(msl_src, msl_out / target_name)
            msl_relpath = f'msl/{target_name}'
        else:
            b_entries = sorted(p for p in msl_src.iterdir() if p.name.startswith('b-'))
            if msl_src.name.startswith('b-'):
                _clone_or_copy_tree(msl_src, msl_out / msl_src.name)
                msl_relpath = f'msl/{msl_src.name}'
            elif b_entries:
                for ent in b_entries:
                    if ent.is_file():
                        _clone_or_copy_file(ent, msl_out / ent.name)
                    elif ent.is_dir():
                        _clone_or_copy_tree(ent, msl_out / ent.name)
                preferred = next((e for e in b_entries if chain and e.name in (f'b-{chain}.img', f'b-{chain}')), b_entries[0])
                msl_relpath = f'msl/{preferred.name}'
            else:
                target_name = f'b-{chain}' if chain else msl_src.name
                _clone_or_copy_tree(msl_src, msl_out / target_name)
                msl_relpath = f'msl/{target_name}'

    # 5. optional pso/
    pso_relpath = ''
    if pso is not None:
        pso_src = pso.resolve()
        if not pso_src.exists():
            raise FileNotFoundError(f'pso path not found: {pso_src}')
        if pso_src.is_dir():
            _clone_or_copy_tree(pso_src, out / 'pso')
        else:
            (out / 'pso').mkdir(parents=True, exist_ok=True)
            _clone_or_copy_file(pso_src, out / 'pso' / pso_src.name)
        pso_relpath = 'pso'

    # 6. romfs.img (APFS clonefile, copy, or symlink)
    romfs_relpath = ''
    if romfs is not None:
        romfs_src = romfs.resolve()
        if not romfs_src.exists():
            raise FileNotFoundError(f'romfs path not found: {romfs_src}')
        if romfs_src.is_file():
            _clone_or_copy_file(romfs_src, out / 'romfs.img', mode=romfs_mode)
            romfs_relpath = 'romfs.img'
        else:
            _clone_or_copy_tree(romfs_src, out / 'romfs', mode=romfs_mode)
            romfs_relpath = 'romfs'

    # 7. art/
    if art_dir is not None:
        art_src = art_dir.resolve()
        if not art_src.is_dir():
            raise FileNotFoundError(f'art-dir not found: {art_src}')
        art_out = out / 'art'
        art_out.mkdir(parents=True, exist_ok=True)
        for ent in sorted(art_src.iterdir()):
            if ent.is_file() and not ent.name.startswith('.'):
                _clone_or_copy_file(ent, art_out / ent.name)

    # 8. Optional prebuilt framework dylib
    fw_name = f'Game_{tid}'
    fw_relpath = ''
    if dylib is not None:
        dylib_src = dylib.resolve()
        if not dylib_src.exists():
            raise FileNotFoundError(f'dylib path not found: {dylib_src}')
        fw_dir = out / f'{fw_name}.framework'
        if dylib_src.is_dir() and dylib_src.name.endswith('.framework'):
            _clone_or_copy_tree(dylib_src, fw_dir)
        else:
            fw_dir.mkdir(parents=True, exist_ok=True)
            _clone_or_copy_file(dylib_src, fw_dir / fw_name)
            _write_framework_plist(fw_dir, tid, resolved_ver)
        fw_relpath = f'{fw_name}.framework/{fw_name}'

    # 9. dylib_spec.json for nx18-fast cartridge-dylib
    mod_order = g.build_modules().get(build_id, g.words('modules')) if build_id else g.words('modules')
    mod_specs = []
    for mod in mod_order:
        bin_p = _find_first([r / f'{mod}.patched.bin' for r in work_dm_roots])
        fix_p = _find_first([r / f'{mod}.fixups.tsv' for r in work_dm_roots])
        var_p = _find_first([r / f'{mod}.variants' for r in work_dm_roots])
        sections = _module_sections(mod, bin_p, fix_p, tag=tag) if (bin_p and fix_p) else []
        mod_specs.append({
            'name': mod,
            'patched_bin': str(bin_p.resolve()) if bin_p else None,
            'fixups_tsv': str(fix_p.resolve()) if fix_p else None,
            'variants': str(var_p.resolve()) if var_p else None,
            'sections': sections,
        })

    nro_specs = []
    nro_tab = dm_out / 'nro.tsv'
    if nro_tab.is_file():
        for line in nro_tab.read_text(encoding='utf-8', errors='replace').splitlines():
            if not line.strip() or line.startswith(('#', 'refused\t')):
                continue
            nro_name = line.split('\t')[0].strip()
            if not nro_name:
                continue
            bin_p = _find_first([r / f'{nro_name}.patched.bin' for r in work_dm_roots])
            fix_p = _find_first([r / f'{nro_name}.fixups.tsv' for r in work_dm_roots])
            nro_specs.append({
                'name': nro_name,
                'patched_bin': str(bin_p.resolve()) if bin_p else None,
                'fixups_tsv': str(fix_p.resolve()) if fix_p else None,
            })

    jit_p = _find_first([work / 'jit.img', work / 'jit' / 'jit.img'])
    dylib_spec = {
        'schema': CARTRIDGE_SCHEMA,
        'title_id': tid,
        'framework_name': fw_name,
        'install_name': f'@rpath/{fw_name}.framework/{fw_name}',
        'framework_relpath': f'{fw_name}.framework/{fw_name}',
        'out_dylib': str((out / f'{fw_name}.framework/{fw_name}').resolve()),
        'tag': tag,
        'min_ios': DEFAULT_MIN_IOS,
        'work_dir': str(work),
        'modules': mod_specs,
        'nros': nro_specs,
        'jit_img': str(jit_p.resolve()) if jit_p else None,
    }
    _write_json(out / 'dylib_spec.json', dylib_spec)

    # 10. cartridge.json
    is_switch2 = tid.startswith('04') or bool(rp['sw2_mode'])
    meta = {
        'schema': CARTRIDGE_SCHEMA,
        'title_id': tid,
        'name': resolved_name,
        'version': resolved_ver,
        'build_id': build_id,
        'is_switch2': is_switch2,
        'framework_relpath': fw_relpath,
        'signed_mode': signed_mode,
        'romfs_relpath': romfs_relpath,
        'msl_relpath': msl_relpath,
        'pso_relpath': pso_relpath,
        'last_played': None,
        'installed_at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    }
    _write_json(out / 'cartridge.json', meta)
    return meta


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description='Stage an NX 18 Beam single-app game cartridge directory.')
    ap.add_argument('--game', required=True, help='Base game title ID (or profile folder path)')
    ap.add_argument('--work', required=True, type=Path, help='Work directory with rewritten modules and tables')
    ap.add_argument('--out', required=True, type=Path, help='Destination Documents/Games/<TITLE_ID> folder')
    ap.add_argument('--name', default=None, help='Override game display name')
    ap.add_argument('--version', default=None, help='Override display version string')
    ap.add_argument('--romfs', type=Path, default=None, help='Path to romfs.img or romfs directory')
    ap.add_argument('--msl', type=Path, default=None, help='Path to msl shader library image or folder')
    ap.add_argument('--pso', type=Path, default=None, help='Path to optional offline PSO archive folder')
    ap.add_argument('--art-dir', type=Path, default=None, help='Directory containing icon.png / art.jpg / logo.png')
    ap.add_argument('--dylib', type=Path, default=None, help='Prebuilt Game_<TITLE_ID> dylib or .framework')
    ap.add_argument('--signed-mode', choices=SIGNED_MODES, default='unsigned',
                    help='Signing mode recorded in cartridge.json (default: unsigned)')
    ap.add_argument('--romfs-mode', choices=ROMFS_MODES, default='clone',
                    help='How to stage romfs.img: APFS clonefile (default), copy, or symlink')
    ap.add_argument('--tag', default='', help='Optional multi-program embed tag')
    args = ap.parse_args(argv)

    meta = stage_cartridge(
        args.game,
        args.work,
        args.out,
        name=args.name,
        version=args.version,
        romfs=args.romfs,
        msl=args.msl,
        pso=args.pso,
        art_dir=args.art_dir,
        dylib=args.dylib,
        signed_mode=args.signed_mode,
        romfs_mode=args.romfs_mode,
        tag=args.tag,
    )
    print(f"staged cartridge {meta['title_id']} ({meta['name']} v{meta['version']}) -> {args.out}")
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
