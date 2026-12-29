#!/usr/bin/env python3
"""Bundle all registered NX18 game profiles and static NSO/SDK patches into a compact iOS catalog JSON.

Usage:
  bundle_ios_profiles.py [--out <path>]

Default output path: beam/ios/Resources/WidgetSeed/bundled_profiles.json
"""
import argparse
import gzip
import importlib.util
import json
import os
from pathlib import Path
import sys
import zipfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
GAMES_DIR = REPO / 'dm' / 'games'
TOOLS_DIR = HERE
DEFAULT_OUT = REPO / 'beam' / 'ios' / 'Resources' / 'WidgetSeed' / 'bundled_profiles.json'

PROFILES_ZIP_SMALL_TSVS = (
    'bf_want.tsv',
    'shader_map.tsv.conflicts.tsv',
    'dual_want.tsv',
    'geo_mesh.tsv',
    'pass_compute.tsv',
    'ounce_img_1x.tsv',
    'shader_facts_manual.tsv',
    'pso_pairs.tsv',
)

for _p in (str(GAMES_DIR), str(TOOLS_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import game  # noqa: E402


def _to_hex(val) -> str:
    """Normalize bytes or hex strings into a lowercase hex string."""
    if isinstance(val, (bytes, bytearray, memoryview)):
        return bytes(val).hex()
    if isinstance(val, str):
        return bytes.fromhex(val).hex()
    raise TypeError(f'expected hex str or bytes, got {type(val).__name__}')


def _to_word_hex(val) -> str:
    """Normalize an OBS instruction word (8-char hex str, uint32 int, or 4 bytes) to lowercase 8-char hex."""
    if isinstance(val, int):
        return f'{val & 0xffffffff:08x}'
    if isinstance(val, (bytes, bytearray, memoryview)):
        return bytes(val).hex()
    if isinstance(val, str):
        return bytes.fromhex(val).hex()
    raise TypeError(f'expected word hex str, int, or bytes, got {type(val).__name__}')


def _load_py_module(path: Path, mod_name: str):
    spec = importlib.util.spec_from_file_location(mod_name, str(path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f'failed to create module spec for {path}')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_cuts(mod) -> dict:
    raw_cuts = getattr(mod, 'CUTS', None) or {}
    raw_alias = getattr(mod, 'ALIAS_CUTS', None) or {}
    out = {}
    for bid, items in raw_cuts.items():
        bid_key = str(bid).lower()
        alias_offs = {int(o) for o in (raw_alias.get(bid) or raw_alias.get(bid_key) or ())}
        out[bid_key] = [
            [int(off), _to_hex(orig), _to_hex(new), str(reason), int(off) in alias_offs]
            for off, orig, new, reason in items
        ]
    return out


def _extract_obs(mod) -> dict:
    raw_obs = getattr(mod, 'OBS', None) or {}
    out = {}
    for bid, items in raw_obs.items():
        bid_key = str(bid).lower()
        out[bid_key] = [
            [int(off), int(oid), _to_word_hex(word), str(reason)]
            for off, oid, word, reason in items
        ]
    return out


def _extract_capabilities(mod) -> dict:
    raw_caps = getattr(mod, 'CAPABILITIES', None) or {}
    out = {}
    for bid, caps in raw_caps.items():
        out[str(bid).lower()] = [str(c) for c in caps]
    return out


def default_profile() -> dict:
    """Safe baseline runtime_dict for unregistered provisional games, matching all keys of dm/host/runtime_profile.h."""
    return {
        # String fields
        'id': '',
        'name': '',
        'romfs_marker': '.',
        'game_args': '',
        'game_env': '',
        'launch_param': '',
        'ue_fps_cvar': 't.MaxFPS',
        'post_aa': 'off',
        'present_upscale': 'off',
        'ultrawide_cost': 'none',
        'aspect_ui_prefixes': '',
        'alt_site_build': '',
        'lr_skip_build': '',
        'alloc_lr_build': '',
        'tex_copy_staging_build': '',
        'upscaler_keys': '',
        'cvar_file': '',
        'cvar_rows': '',
        # Numeric fields
        'program_id': 0,
        'nmod': 2,
        'mem_reserve': 0x140000000,
        'mem_alias': 0xB8000000,
        'mem_stack': 0x10000000,
        'app_pool': 0xCD500000,
        'mem_used': 0x4000000,
        'app_cores': 0,
        'sys_resource': 0x2000000,
        'mem_map_limit': 0,
        'mem_39bit': 0,
        'stdalloc_cap': 0,
        'snowdrop_large': 2048 << 20,
        'snowdrop_512k': 512 << 20,
        'snowdrop_64k': 1280 << 20,
        'screen_aspect': 0,
        'present_display': 0,
        'present_choice': 0,
        'core_preempt': 0,
        'alloc_big_align': 0,
        'movie_restart': 0,
        'fps_target': 0,
        'fps_max': 60,
        'fps_hold': 1,
        'fps_hold_backoff': 0,
        'fps_resume': 0,
        'fps_40': 0,
        'replay_rt': 0,
        'frame_wg': 0,
        'replay_spares': 0,
        'depth_zero_copy': 0,
        'depth_lazy': 0,
        'pool_ids_8k': 0,
        'yield_storm': 0,
        'ghost_table': 512,
        'upload_slots': 3,
        'rrt_explicit': 0,
        'fwg_explicit': 0,
        'upsl_explicit': 0,
        'ue_texture_pool': 0,
        'ue_fence_block_ms': 0,
        'present_snap': 0,
        'present_trim': -1,
        'present_sharpen': 0,
        'enc_thread': 0,
        'shared_font_mode': -1,
        'pad_layout': 0,
        'opmode': 1,
        'sw2_mode': 0,
        'perf_boost': 0,
        'tex_flush_upload': 0,
        'shader_key_skip_off': 0,
        'shader_key_skip_len': 0,
        'render_cond': 0,
        'heat_gpu_stretch': 0,
        'drs_gpu_scale': 0,
        'gpu_time_scale': 1.0,
        'pass_alt_n': 0,
        'alt_site_n': 0,
        'lr_skip_n': 0,
        'alloc_retry_n': 0,
        'alloc_wait_n': 0,
        'up_bilinear': 0,
        'up_rcas': 0,
        'clock_kick': 0,
        'fps_fixed_at_start': 0,
        'present_repeat': 0,
        'framegen_tested': 0,
        'live_scale_patch': 0,
        'tex_dirty_upload': 0,
        'invalidate_wait': 0,
        'tex_dyn_slots': 0,
        'tex_copy_staging_pc': 0,
        'draw_barriers_game': 0,
        'pass_compute': 1,
        'signal_events_node': 1,
        'upscaler_n': 0,
        'vconv_range': 0,
        'has_nvn_api': 0,
        'nvn_api_major': 0,
        'nvn_api_minor': 0,
        'vi_bufmax_handheld': -1,
        'vi_bufmax_docked': -1,
        # Array fields
        'modules': ['main', 'sdk'],
        'build_modules': [],
        'display_versions': [],
        'pass_alt_shapes': [],
        'alt_sites': [],
        'lr_skip': [],
        'alloc_retry': [],
        'alloc_wait': [],
    }


def build_catalog() -> dict:
    """Build the full bundled iOS profiles catalog dict."""
    games_out = {}
    for idx, g in enumerate(game.all_games()):
        unsupported = g.get('unsupported', '')
        game_tsv = (g.dir / 'game.tsv').read_text(encoding='utf-8')
        try:
            profile = game.runtime_dict(g)
        except (SystemExit, KeyError, ValueError):
            if unsupported:
                profile = None
            else:
                raise

        cuts = {}
        obs = {}
        capabilities = {}
        patches_py = g.dir / 'patches.py'
        if patches_py.is_file():
            pmod = _load_py_module(patches_py, f'_bundle_patches_{idx}_{g.id}')
            cuts = _extract_cuts(pmod)
            obs = _extract_obs(pmod)
            capabilities = _extract_capabilities(pmod)

        games_out[g.id] = {
            'capabilities': capabilities,
            'cuts': cuts,
            'game_tsv': game_tsv,
            'name': g.get('name', ''),
            'obs': obs,
            'profile': profile,
            'unsupported': unsupported,
        }

    sdk_mod = _load_py_module(TOOLS_DIR / 'sdk_patches.py', '_bundle_sdk_patches')
    sdk_cuts = _extract_cuts(sdk_mod)

    return {
        'default_profile': default_profile(),
        'games': games_out,
        'schema': 1,
        'sdk_cuts': sdk_cuts,
    }


def write_catalog(out_path: Path, catalog: dict) -> None:
    """Atomically write compact JSON catalog to out_path."""
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(catalog, separators=(',', ':'), sort_keys=True, ensure_ascii=False)
    tmp = out_path.with_name(f'.{out_path.name}.tmp-{os.getpid()}')
    try:
        tmp.write_text(payload, encoding='utf-8')
        os.replace(tmp, out_path)
    except BaseException:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def _distill_pso_manifest_gk(profile_dir: Path) -> bytes | None:
    """Extract only G/K rows (plus leading # comments) from pso_manifest.tsv[.gz]."""
    plain = profile_dir / 'pso_manifest.tsv'
    gz = profile_dir / 'pso_manifest.tsv.gz'
    if plain.is_file():
        lines = plain.read_text(encoding='utf-8', errors='replace').splitlines()
    elif gz.is_file():
        with gzip.open(gz, 'rt', encoding='utf-8', errors='replace') as f:
            lines = f.read().splitlines()
    else:
        return None
    headers = []
    kept = []
    for ln in lines:
        if ln.startswith('#'):
            headers.append(ln)
            continue
        if ln.startswith(('G\t', 'K\t')):
            kept.append(ln)
    if not kept:
        return None
    return ('\n'.join(headers + kept) + '\n').encode('utf-8')


def _has_pso_prewarm_rows(lines_iter) -> bool:
    for ln in lines_iter:
        if ln.startswith(('R\t', 'C\t', 'M\t')):
            return True
    return False


def _atomic_write_bytes(out_path: Path, data: bytes) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_name(f'.{out_path.name}.tmp-{os.getpid()}')
    try:
        tmp.write_bytes(data)
        os.replace(tmp, out_path)
    except BaseException:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def write_pso_seeds_dir(out_dir: Path) -> int:
    """Write compressed full prewarm seeds (<TID>.tsv.gz) for registered games with R/C/M rows."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    emitted: set[str] = set()
    for g in sorted(game.all_games(), key=lambda x: x.id):
        pdir = g.dir
        plain = pdir / 'pso_manifest.tsv'
        gz = pdir / 'pso_manifest.tsv.gz'
        use_gz = gz.is_file() and (not plain.is_file() or gz.stat().st_mtime >= plain.stat().st_mtime)
        if use_gz:
            with gzip.open(gz, 'rt', encoding='utf-8', errors='replace') as f:
                if not _has_pso_prewarm_rows(f):
                    continue
            dst = out_dir / f'{g.id}.tsv.gz'
            _atomic_write_bytes(dst, gz.read_bytes())
            emitted.add(dst.name)
        elif plain.is_file():
            raw = plain.read_bytes()
            with plain.open('r', encoding='utf-8', errors='replace') as f:
                if not _has_pso_prewarm_rows(f):
                    continue
            dst = out_dir / f'{g.id}.tsv.gz'
            _atomic_write_bytes(dst, gzip.compress(raw, compresslevel=6, mtime=0))
            emitted.add(dst.name)
    for existing in out_dir.glob('*.tsv.gz'):
        if existing.name not in emitted:
            try:
                existing.unlink()
            except OSError:
                pass
    return len(emitted)


def write_profiles_zip(out_zip: Path) -> int:
    """Build compact deflated profiles.zip carrying all 617+ profiles, patches.py, and small runtime/shader tables."""
    out_zip = Path(out_zip)
    out_zip.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_zip.with_name(f'.{out_zip.name}.tmp-{os.getpid()}')
    count = 0
    try:
        with zipfile.ZipFile(tmp, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for g in sorted(game.all_games(), key=lambda x: x.id):
                pdir = g.dir
                tid = g.id
                gtsv = pdir / 'game.tsv'
                if not gtsv.is_file():
                    continue
                zf.write(gtsv, f'{tid}/game.tsv')
                count += 1
                patches_py = pdir / 'patches.py'
                if patches_py.is_file():
                    zf.write(patches_py, f'{tid}/patches.py')
                for tname in PROFILES_ZIP_SMALL_TSVS:
                    tp = pdir / tname
                    if tp.is_file():
                        zf.write(tp, f'{tid}/{tname}')
                gk = _distill_pso_manifest_gk(pdir)
                if gk is not None:
                    zf.writestr(f'{tid}/pso_manifest.tsv', gk)
        os.replace(tmp, out_zip)
    except BaseException:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise
    return count


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description='Bundle registered NX18 game profiles and patches for iOS.')
    ap.add_argument('--out', type=Path, default=DEFAULT_OUT, help='Output JSON file path')
    ap.add_argument('--profiles-zip', type=Path, default=None, help='Optional output profiles.zip path')
    ap.add_argument('--pso-seeds-dir', type=Path, default=None, help='Optional output directory for full <TID>.tsv.gz prewarm seeds')
    ap.add_argument('--no-pso-seeds', action='store_true', help='Skip emitting pso_seeds alongside --profiles-zip')
    args = ap.parse_args(argv)
    catalog = build_catalog()
    write_catalog(args.out, catalog)
    if args.profiles_zip is not None:
        write_profiles_zip(args.profiles_zip)
    if args.pso_seeds_dir is not None:
        write_pso_seeds_dir(args.pso_seeds_dir)
    elif args.profiles_zip is not None and not args.no_pso_seeds:
        write_pso_seeds_dir(args.profiles_zip.parent / 'pso_seeds')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
