#!/usr/bin/env python3
"""Canonical in-process NX18 preparation pipeline for iOS (and parity testing on macOS).

Runs the actual, unmodified NX18 Python toolchain:
  - dm/tools/nro_collect.py (spanning romfs.img, romfs_programs/*.img, aoc/*.img)
  - dm/tools/patch_nso.py   (with in-process DM_PATCH_FRONT execve rerun + Pool replacement)
  - dm/games/profile_guess.py, game.py, settings.py
  - dm/gfx/tools/shader_split.py --json-paths (with in-process ProcessPoolExecutor + finalizer flush)

Packs a Zip64-safe <game_dir>/shader_job.zip with all profile tables and raw shader packages.
"""
from __future__ import annotations

import concurrent.futures as cf
import concurrent.futures.process as cf_proc
import contextlib
import hashlib
import json
import multiprocessing
import multiprocessing.context as mp_ctx
import multiprocessing.util as mp_util
import os
from pathlib import Path
import runpy
import shutil
import signal
import struct
import sys
import threading
from typing import Any
import zipfile


PROFILE_EXTRA_TSVS = (
    'bf_want.tsv',
    'shader_map.tsv.conflicts.tsv',
    'dual_want.tsv',
    'geo_mesh.tsv',
    'pass_compute.tsv',
    'ounce_img_1x.tsv',
    'shader_facts_manual.tsv',
    'pso_manifest.tsv',
    'pso_pairs.tsv',
    'geo_pairs.tsv',
    'mesh_pairs.tsv',
    'shader_map.tsv',
    'shader_facts.tsv',
    'shader_pairs.tsv',
    'c1_full.tsv',
    'cb_extent.tsv',
)


def _progress(stage: str, done: int, total: int) -> None:
    native = sys.modules.get('_nx18_native')
    if native is not None and hasattr(native, 'progress'):
        try:
            native.progress(stage, int(done), int(total))
        except Exception:
            pass


def _locate_tool(name: str, subdir_candidates: tuple[str, ...]) -> Path:
    for p in sys.path:
        if not p:
            continue
        base = Path(p)
        cand = base / name
        if cand.is_file():
            return cand
        for sub in subdir_candidates:
            c2 = base / sub / name
            if c2.is_file():
                return c2
    raise FileNotFoundError(f'canonical tool {name} not found on sys.path')


class _ExecveRerun(BaseException):
    """Raised by our scoped os.execve hook so patch_nso.py's DM_PATCH_FRONT rerun runs in-process."""

    def __init__(self, argv: list[str], env: dict[str, str]):
        super().__init__('in-process execve rerun')
        self.argv = list(argv)
        self.env = dict(env)


class _InProcessAsyncResult:
    def __init__(self, fn, args=(), kwargs=None):
        self._exc: BaseException | None = None
        self._res: Any = None
        try:
            self._res = fn(*args, **(kwargs or {}))
        except BaseException as exc:
            self._exc = exc

    def get(self, timeout=None):
        if self._exc is not None:
            raise self._exc
        return self._res

    def wait(self, timeout=None) -> None:
        return None

    def ready(self) -> bool:
        return True

    def successful(self) -> bool:
        return self._exc is None


class _InProcessPool:
    def __init__(self, processes=None, initializer=None, initargs=(), maxtasksperchild=None, context=None):
        self._initializer = initializer
        self._initargs = initargs
        self._reg_before = set(getattr(mp_util, '_finalizer_registry', {}).keys())
        self._reg_keys: list = []
        if initializer is not None:
            initializer(*initargs)
        reg = getattr(mp_util, '_finalizer_registry', None)
        if isinstance(reg, dict):
            self._reg_keys = [k for k in list(reg.keys()) if k not in self._reg_before]

    def _run_finalizers(self) -> None:
        reg = getattr(mp_util, '_finalizer_registry', None)
        if not isinstance(reg, dict) or not self._reg_keys:
            return
        keys = sorted(self._reg_keys, key=lambda k: k[0] if isinstance(k, tuple) and k else 0, reverse=True)
        self._reg_keys = []
        for k in keys:
            fin = reg.get(k)
            if fin is not None:
                try:
                    fin()
                except Exception:
                    pass
                reg.pop(k, None)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self._run_finalizers()
        return False

    def apply(self, func, args=(), kwds=None):
        return func(*args, **(kwds or {}))

    def apply_async(self, func, args=(), kwds=None, callback=None, error_callback=None):
        res = _InProcessAsyncResult(func, args, kwds)
        if res.successful():
            if callback is not None:
                callback(res.get())
        elif error_callback is not None:
            error_callback(res._exc)
        return res

    def map(self, func, iterable, chunksize=None):
        return [func(x) for x in iterable]

    def map_async(self, func, iterable, chunksize=None, callback=None, error_callback=None):
        return self.apply_async(self.map, (func, iterable, chunksize), callback=callback, error_callback=error_callback)

    def imap(self, func, iterable, chunksize=1):
        for x in iterable:
            yield func(x)

    def imap_unordered(self, func, iterable, chunksize=1):
        for x in iterable:
            yield func(x)

    def starmap(self, func, iterable, chunksize=None):
        return [func(*args) for args in iterable]

    def starmap_async(self, func, iterable, chunksize=None, callback=None, error_callback=None):
        return self.apply_async(self.starmap, (func, iterable, chunksize), callback=callback, error_callback=error_callback)

    def close(self):
        self._run_finalizers()

    def join(self):
        self._run_finalizers()

    def terminate(self):
        self._run_finalizers()


class _InProcessExecutor(cf.Executor):
    def __init__(self, max_workers=None, initializer=None, initargs=(), **kwargs):
        self._reg_before = set(getattr(mp_util, '_finalizer_registry', {}).keys())
        self._reg_keys: list = []
        if initializer is not None:
            initializer(*initargs)
        reg = getattr(mp_util, '_finalizer_registry', None)
        if isinstance(reg, dict):
            self._reg_keys = [k for k in list(reg.keys()) if k not in self._reg_before]

    def _run_finalizers(self) -> None:
        reg = getattr(mp_util, '_finalizer_registry', None)
        if not isinstance(reg, dict) or not self._reg_keys:
            return
        # Invoke newest/highest-priority registered finalizers (e.g. shader_split._spool_close)
        # before write_packages() reads the spool files.
        keys = sorted(self._reg_keys, key=lambda k: k[0] if isinstance(k, tuple) and k else 0, reverse=True)
        self._reg_keys = []
        for k in keys:
            fin = reg.get(k)
            if fin is not None:
                fin()
                reg.pop(k, None)

    def map(self, fn, *iterables, timeout=None, chunksize=1, **kwargs):
        return (fn(*args) for args in zip(*iterables))

    def submit(self, fn, /, *args, **kwargs) -> cf.Future[Any]:
        fut: cf.Future[Any] = cf.Future()
        if not fut.set_running_or_notify_cancel():
            return fut
        try:
            res = fn(*args, **kwargs)
        except BaseException as exc:
            fut.set_exception(exc)
        else:
            fut.set_result(res)
        return fut

    def shutdown(self, wait=True, *, cancel_futures=False):
        self._run_finalizers()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self._run_finalizers()
        return False


@contextlib.contextmanager
def _scoped_in_process_env(extra_env: dict[str, str]):
    old_env = os.environ.copy()
    old_argv = list(sys.argv)
    old_mp_pool = multiprocessing.Pool
    old_ctx_pool = mp_ctx.BaseContext.Pool
    old_cf_exec = cf.ProcessPoolExecutor
    old_cf_proc_exec = cf_proc.ProcessPoolExecutor
    nro_mod = sys.modules.get('nro_collect')
    had_nro_pool = nro_mod is not None and hasattr(nro_mod, 'Pool')
    old_nro_pool = getattr(nro_mod, 'Pool', None) if had_nro_pool else None
    old_signal = signal.signal
    old_sigmask = getattr(signal, 'pthread_sigmask', None)
    old_execve = os.execve
    old_sys_exit = sys.exit

    def _patched_signal(sig, handler):
        if threading.current_thread() is not threading.main_thread():
            return signal.SIG_DFL
        return old_signal(sig, handler)

    def _patched_sigmask(how, mask):
        if threading.current_thread() is not threading.main_thread():
            return set()
        if old_sigmask is not None:
            return old_sigmask(how, mask)
        return set()

    def _patched_execve(path, argv, env):
        raise _ExecveRerun(argv, env)

    os.environ.update(extra_env)
    multiprocessing.Pool = _InProcessPool
    mp_ctx.BaseContext.Pool = lambda self, *a, **kw: _InProcessPool(*a, **kw)  # pyright: ignore[reportAttributeAccessIssue]
    cf.ProcessPoolExecutor = _InProcessExecutor  # pyright: ignore[reportAttributeAccessIssue]
    cf_proc.ProcessPoolExecutor = _InProcessExecutor  # pyright: ignore[reportAttributeAccessIssue]
    if had_nro_pool and nro_mod is not None:
        nro_mod.Pool = _InProcessPool  # pyright: ignore[reportAttributeAccessIssue]
    signal.signal = _patched_signal
    if old_sigmask is not None:
        signal.pthread_sigmask = _patched_sigmask
    os.execve = _patched_execve
    try:
        yield
    finally:
        os.environ.clear()
        os.environ.update(old_env)
        sys.argv[:] = old_argv
        multiprocessing.Pool = old_mp_pool
        mp_ctx.BaseContext.Pool = old_ctx_pool
        cf.ProcessPoolExecutor = old_cf_exec
        cf_proc.ProcessPoolExecutor = old_cf_proc_exec
        if had_nro_pool and nro_mod is not None:
            nro_mod.Pool = old_nro_pool  # pyright: ignore[reportAttributeAccessIssue]
        signal.signal = old_signal
        if old_sigmask is not None:
            signal.pthread_sigmask = old_sigmask
        os.execve = old_execve
        sys.exit = old_sys_exit


def _run_script_in_process(script_path: Path, argv: list[str], extra_env: dict[str, str] | None = None) -> int:
    """Execute a canonical script with runpy, handling patch_nso.py's DM_PATCH_FRONT execve rerun loop."""
    cur_argv = [str(script_path), *argv]
    cur_env = dict(os.environ)
    if extra_env:
        cur_env.update(extra_env)
    for _attempt in range(8):
        with _scoped_in_process_env(cur_env):
            sys.argv[:] = cur_argv
            try:
                runpy.run_path(str(script_path), run_name='__main__')
                return 0
            except _ExecveRerun as rerun:
                # Re-enter script cleanly with updated argv/env (e.g. DM_PATCH_FRONT=0x...).
                # os.execve(sys.executable, [sys.executable] + sys.argv, env) passes
                # [executable, script_path, arg1, ...], so strip the leading script_path
                # rather than duplicating it into sys.argv[1].
                raw_argv = list(rerun.argv)
                if len(raw_argv) >= 2 and (
                    raw_argv[1] == str(script_path) or Path(raw_argv[1]).name == script_path.name
                ):
                    cur_argv = [str(script_path), *raw_argv[2:]]
                elif raw_argv and (
                    raw_argv[0] == str(script_path) or Path(raw_argv[0]).name == script_path.name
                ):
                    cur_argv = [str(script_path), *raw_argv[1:]]
                else:
                    cur_argv = [str(script_path), *raw_argv[1:]]
                cur_env = dict(rerun.env)
                continue
            except SystemExit as exc:
                code = exc.code
                if code is None or code == 0:
                    return 0
                if isinstance(code, int):
                    return code
                raise RuntimeError(str(code)) from None
    raise RuntimeError(f'{script_path.name}: exceeded in-process execve rerun limit')


def _read_npdm_sys_resource(exefs_dir: Path) -> int:
    npdm = exefs_dir / 'main.npdm'
    if not npdm.is_file():
        return 0
    raw = npdm.read_bytes()
    if len(raw) >= 0x18 and raw[:4] == b'META':
        return struct.unpack_from('<I', raw, 0x14)[0]
    return 0


def _main_build_id(exefs_dir: Path) -> str:
    main_p = exefs_dir / 'main'
    if not main_p.is_file():
        return ''
    raw = main_p.read_bytes()[:0x60]
    if len(raw) >= 0x60 and raw[:4] == b'NSO0':
        return raw[0x40:0x48].hex().upper()
    return ''


def _pso_manifest_has_prewarm_rows(path: Path) -> bool:
    if not path.is_file():
        return False
    try:
        with path.open('r', encoding='utf-8', errors='replace') as fh:
            for ln in fh:
                if ln.startswith(('R\t', 'C\t', 'M\t')):
                    return True
    except OSError:
        return False
    return False


def _stage_full_pso_seed(tid: str, dm_dir: Path, bundle_offline_res_dir: str) -> bool:
    if not bundle_offline_res_dir:
        return False
    seed_gz = Path(bundle_offline_res_dir) / 'pso_seeds' / f'{tid}.tsv.gz'
    if not seed_gz.is_file():
        return False
    dst = dm_dir / 'pso_manifest.tsv'
    if _pso_manifest_has_prewarm_rows(dst):
        return False
    dm_dir.mkdir(parents=True, exist_ok=True)
    tmp = dm_dir / f'.pso_manifest.tsv.tmp-{os.getpid()}'
    try:
        import gzip
        with gzip.open(seed_gz, 'rb') as src, tmp.open('wb') as out:
            shutil.copyfileobj(src, out, length=65536)
        os.replace(tmp, dst)
        return True
    except BaseException:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def _synthesize_provisional_profile(
    prof_dir: Path,
    title_id: str,
    game_name: str,
    modules: list[str],
    is_switch2: bool,
    exefs_dir: Path,
) -> None:
    prof_dir.mkdir(parents=True, exist_ok=True)
    clean_name = game_name.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').strip() or title_id
    sys_res = _read_npdm_sys_resource(exefs_dir)
    if is_switch2:
        app_pool = '0x240000000'
        if sys_res == 0:
            mem_reserve = '0x270000000'
            mem_alias = '0x10000000'
            sys_res_str = '0x0'
        else:
            mem_reserve = '0x378000000'
            mem_alias = '0x118000000'
            sys_res_str = f'{sys_res:#x}'
    elif sys_res == 0:
        mem_reserve = '0x100000000'
        mem_alias = '0x10000000'
        app_pool = '0xCD500000'
        sys_res_str = '0x0'
    else:
        mem_reserve = '0x208000000'
        mem_alias = '0x118000000'
        app_pool = '0xCD500000'
        sys_res_str = f'{sys_res:#x}'
    lines = [
        f'title_id\t{title_id}',
        f'program_id\t{title_id}',
        f'name\t{clean_name}',
        f'modules\t{" ".join(modules)}',
        'romfs_marker\t.',
        f'mem_reserve\t{mem_reserve}',
        f'mem_alias\t{mem_alias}',
        'mem_stack\t0x10000000',
        f'app_pool\t{app_pool}',
        f'sys_resource\t{sys_res_str}',
        f'sw2_mode\t{"on" if is_switch2 else "off"}',
        'graphics_api\tnvn',
        'shader_note\tprovisional on-device profile',
    ]
    if is_switch2:
        lines.append('render_cond\ton')
        lines.append('upload_slots\t8')
    (prof_dir / 'game.tsv').write_text('\n'.join(lines) + '\n', encoding='utf-8')


def _materialize_profile(
    profiles_parent: Path,
    title_id: str,
    game_name: str,
    modules: list[str],
    is_switch2: bool,
    exefs_dir: Path,
    profiles_zip: Path | None,
) -> tuple[Path, bool]:
    prof_dir = profiles_parent / title_id
    if prof_dir.is_dir():
        shutil.rmtree(prof_dir, ignore_errors=True)
    if profiles_zip is not None and profiles_zip.is_file():
        prefix = f'{title_id}/'
        matched = []
        with zipfile.ZipFile(profiles_zip, 'r') as zf:
            for name in zf.namelist():
                if name.startswith(prefix) and not name.endswith('/'):
                    matched.append(name)
            if matched:
                prof_dir.mkdir(parents=True, exist_ok=True)
                for name in matched:
                    rel = name[len(prefix):]
                    dst = prof_dir / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_bytes(zf.read(name))
                if (prof_dir / 'game.tsv').is_file():
                    return prof_dir, True
    _synthesize_provisional_profile(prof_dir, title_id, game_name, modules, is_switch2, exefs_dir)
    return prof_dir, False


def _copy_module_metadata(patched_dir: Path, dm_dir: Path, mod_name: str) -> None:
    """Copy rewritten module metadata into dm_dir with *.gates.tsv strictly before *.gates.bin."""
    dm_dir.mkdir(parents=True, exist_ok=True)
    for ext in ('fixups.tsv', 'gates.tsv', 'gates.bin', 'cuts.tsv', 'obs.tsv', 'changed.tsv', 'variants'):
        src = patched_dir / f'{mod_name}.{ext}'
        if src.is_file():
            shutil.copyfile(src, dm_dir / f'{mod_name}.{ext}')


def _collect_nros_multi_image(
    images: list[str],
    nro_stage_dir: Path,
    extra_env: dict[str, str],
) -> list[Path]:
    """Collect registered NROs across romfs.img + romfs_programs/*.img + aoc/*.img."""
    import nro_collect
    from romfs import os as ros, open as ropen

    all_want: dict[bytes, str] = {}
    for img in images:
        if not img or not Path(img).exists():
            continue
        try:
            all_want.update(nro_collect.nrr_hashes(img))
        except Exception:
            continue
    if not all_want:
        return []

    nro_stage_dir.mkdir(parents=True, exist_ok=True)
    nro_collect_py = _locate_tool('nro_collect.py', ('dm/tools', 'dm_py/dm/tools'))

    # Fast primary run on the first image containing .nrr hashes
    primary_img = images[0]
    if nro_collect.nrr_hashes(primary_img):
        _run_script_in_process(nro_collect_py, [primary_img, str(nro_stage_dir), '--missing-ok'], extra_env)

    # Parse already-found hashes from primary run's nro.tsv
    found: dict[bytes, tuple[str, str, bytes]] = {}
    nro_tsv = nro_stage_dir / 'nro.tsv'
    existing_rows: list[str] = []
    if nro_tsv.is_file():
        for ln in nro_tsv.read_text(encoding='utf-8', errors='replace').splitlines():
            if not ln.strip() or ln.startswith('#'):
                continue
            cols = ln.split('\t')
            if len(cols) >= 5:
                existing_rows.append(ln)
                try:
                    found[bytes.fromhex(cols[1])] = (cols[4], cols[0], b'')
                except ValueError:
                    pass

    missing = {h: nrr for h, nrr in all_want.items() if h not in found}
    if missing and len(images) > 1:
        # Collect zstd dictionaries across all mounted images (e.g. Pack/ZsDic.pack.zs in romfs_programs/0.img)
        zdicts: dict[int, bytes] = {}
        for img in images:
            try:
                zdicts.update(nro_collect.zs_dicts(img))
            except Exception:
                continue
        zd_cache: dict[int, object] = {}
        import smash_arc

        for img in images[1:]:
            if not missing or not Path(img).exists():
                continue
            tag = Path(img).name
            for dp, _, fs in ros.walk(img):
                for fname in sorted(fs or ()):
                    if not missing:
                        break
                    if fname.endswith('.nrr'):
                        continue
                    p = ros.path.join(dp, fname)
                    try:
                        sz = ros.path.getsize(p)
                    except OSError:
                        continue
                    if sz < 0x40:
                        continue
                    with ropen(p, 'rb') as fh:
                        head = fh.read(0x40)
                    rel = f'{tag}:{ros.path.relpath(p, img)}'
                    if fname.lower().endswith('.nrolz'):
                        import lz4.block
                        raw = ropen(p, 'rb').read()
                        usz = struct.unpack('>I', raw[:4])[0]
                        if 0x40 < usz < (1 << 30) and usz <= (len(raw) - 4) * 255:
                            try:
                                body = lz4.block.decompress(raw[4:], uncompressed_size=usz)
                            except Exception:
                                body = b''
                            if nro_collect.nro_size(body[:0x40]) == len(body):
                                h = hashlib.sha256(body).digest()
                                if h in missing:
                                    found[h] = (f'lz4 {rel}', '', body)
                                    del missing[h]
                        continue
                    if nro_collect.nro_size(head) == sz:
                        body = ropen(p, 'rb').read()
                        h = hashlib.sha256(body).digest()
                        if h in missing:
                            found[h] = (f'loose {rel}', '', body)
                            del missing[h]
                    elif zdicts and nro_collect.zs_dict_id(head) in zdicts:
                        did = nro_collect.zs_dict_id(head)
                        zstd = nro_collect.zstd_mod()
                        if did not in zd_cache:
                            zd_cache[did] = zstd.ZstdDict(zdicts[did])
                        raw = ropen(p, 'rb').read()
                        try:
                            first = zstd.ZstdDecompressor(zstd_dict=zd_cache[did]).decompress(raw[:0x48000], max_length=0x40)  # pyright: ignore[reportArgumentType]
                            n = nro_collect.nro_size(first)
                            if n:
                                body = zstd.decompress(raw, zstd_dict=zd_cache[did])  # pyright: ignore[reportArgumentType]
                                h = hashlib.sha256(body).digest()
                                if len(body) == n and h in missing:
                                    found[h] = (f'zstd dictionary {did} {rel}', '', body)
                                    del missing[h]
                        except Exception:
                            pass
                    elif head[:8] == smash_arc.MAGIC:
                        try:
                            from romfs import mmap as rmmap
                            nro_ext = smash_arc.hash40('nro')
                            with ropen(p, 'rb') as fh, rmmap(fh.fileno(), 0, access=0) as m:  # pyright: ignore[reportCallIssue]
                                for e in smash_arc.files(p):  # pyright: ignore[reportOptionalIterable]
                                    if e[4] != nro_ext:
                                        continue
                                    body = smash_arc.read(m, e)
                                    h = hashlib.sha256(body).digest()
                                    if h in missing:
                                        found[h] = (f'index {rel}#{e[0]:010x}', '', body)
                                        del missing[h]
                        except Exception:
                            pass

        # Write newly discovered NROs and regenerate nro.tsv
        next_idx = len(existing_rows)
        new_rows = list(existing_rows)
        for h in sorted(h for h, (_, name, body) in found.items() if body):
            where, _, body = found[h]
            sdk_name = nro_collect.online_sdk(body)
            if sdk_name:
                new_rows.append(f'refused\t{h.hex()}\t{len(body)}\t{all_want[h]}\t{where} ({sdk_name})')
                continue
            name = f'nro{next_idx}'
            next_idx += 1
            (nro_stage_dir / f'{name}.nro').write_bytes(body)
            new_rows.append(f'{name}\t{h.hex()}\t{len(body)}\t{all_want[h]}\t{where}')
        nro_tsv.write_text('# name\tsha256\tsize\tnrr\twhere\n' + '\n'.join(new_rows) + '\n', encoding='utf-8')

    return sorted(p for p in nro_stage_dir.glob('nro*.nro') if p.is_file())


def _is_nvn2_row(row_cols: list[str]) -> bool:
    if len(row_cols) < 5:
        return False
    stage = row_cols[2].strip().lower()
    src = row_cols[4]
    if stage in ('ts', 'ms', 'rt'):
        return True
    return ('#NDSR' in src) or ('#NDVE' in src) or ('#NVN2' in src)


def _merge_sibling_shader_split(
    primary_pkg: Path,
    primary_dm: Path,
    sib_pkg: Path,
    sib_dm: Path,
    filter_nvn2_only: bool,
) -> None:
    """Merge shaders from a sibling program RomFS split into primary raw_shaders/ & dm/*.tsv."""
    p_map_path = primary_dm / 'shader_map.tsv'
    s_map_path = sib_dm / 'shader_map.tsv'
    if not s_map_path.is_file():
        return

    primary_headers: list[str] = []
    primary_rows: list[list[str]] = []
    seen_keys: set[str] = set()
    used_pkgs: set[str] = set()
    if p_map_path.is_file():
        for ln in p_map_path.read_text(encoding='utf-8', errors='replace').splitlines():
            if ln.startswith(('#', 'package\t')):
                primary_headers.append(ln)
            elif ln.strip():
                cols = ln.split('\t')
                if len(cols) >= 5:
                    primary_rows.append(cols)
                    seen_keys.add(cols[3])
                    used_pkgs.add(cols[0])
    if not primary_headers:
        primary_headers = [
            '# kind: evidence  merged multi-program shader map',
            'package\tindex\tstage\tdm_ctl_sha16\tsource',
        ]

    added_keys: set[str] = set()
    copied_pkgs: dict[str, str] = {}
    for ln in s_map_path.read_text(encoding='utf-8', errors='replace').splitlines():
        if not ln.strip() or ln.startswith(('#', 'package\t')):
            continue
        cols = ln.split('\t')
        if len(cols) < 5:
            continue
        if filter_nvn2_only and not _is_nvn2_row(cols):
            continue
        key = cols[3]
        if key in seen_keys:
            continue
        orig_pkg = cols[0]
        if orig_pkg not in copied_pkgs:
            dst_pkg = orig_pkg
            if dst_pkg in used_pkgs:
                dst_pkg = f'sib_{orig_pkg}'
            src_f = sib_pkg / orig_pkg
            if not src_f.is_file():
                continue
            primary_pkg.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src_f, primary_pkg / dst_pkg)
            copied_pkgs[orig_pkg] = dst_pkg
            used_pkgs.add(dst_pkg)
        new_cols = list(cols)
        new_cols[0] = copied_pkgs[orig_pkg]
        primary_rows.append(new_cols)
        seen_keys.add(key)
        added_keys.add(key)

    if not added_keys:
        return

    p_map_path.write_text(
        '\n'.join(primary_headers + ['\t'.join(r) for r in primary_rows]) + '\n',
        encoding='utf-8',
    )

    # Merge shader_facts.tsv
    p_facts_path = primary_dm / 'shader_facts.tsv'
    s_facts_path = sib_dm / 'shader_facts.tsv'
    if s_facts_path.is_file():
        facts: dict[str, str] = {}
        headers: list[str] = []
        if p_facts_path.is_file():
            for ln in p_facts_path.read_text(encoding='utf-8', errors='replace').splitlines():
                if ln.startswith('#'):
                    headers.append(ln)
                elif '\t' in ln:
                    k, v = ln.split('\t', 1)
                    facts[k] = v
        for ln in s_facts_path.read_text(encoding='utf-8', errors='replace').splitlines():
            if not ln.strip() or ln.startswith('#') or '\t' not in ln:
                continue
            k, v = ln.split('\t', 1)
            if k in added_keys and k not in facts:
                facts[k] = v
        p_facts_path.write_text(
            '\n'.join(headers + [f'{k}\t{facts[k]}' for k in sorted(facts)]) + '\n',
            encoding='utf-8',
        )

    # Merge pair TSVs
    for pair_name in ('shader_pairs.tsv', 'pso_pairs.tsv', 'geo_pairs.tsv', 'mesh_pairs.tsv'):
        s_pp = sib_dm / pair_name
        p_pp = primary_dm / pair_name
        if not s_pp.is_file():
            continue
        existing = set()
        lines = []
        if p_pp.is_file():
            for ln in p_pp.read_text(encoding='utf-8', errors='replace').splitlines():
                lines.append(ln)
                if ln.strip() and not ln.startswith('#'):
                    existing.add(ln)
        for ln in s_pp.read_text(encoding='utf-8', errors='replace').splitlines():
            if not ln.strip() or ln.startswith('#') or ln in existing:
                continue
            parts = ln.split('\t')
            if any(tok in added_keys for tok in parts):
                lines.append(ln)
                existing.add(ln)
        p_pp.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def _pack_shader_job_zip(
    out_zip: Path,
    title_id: str,
    game_name: str,
    is_switch2: bool,
    prof_dir: Path,
    dm_dir: Path,
    raw_shaders_dir: Path,
) -> None:
    out_zip.parent.mkdir(parents=True, exist_ok=True)
    tmp_zip = out_zip.with_name(f'.{out_zip.name}.tmp-{os.getpid()}')
    try:
        with zipfile.ZipFile(tmp_zip, 'w', compression=zipfile.ZIP_DEFLATED, allowZip64=True) as zf:
            meta = {
                'title_id': title_id,
                'name': game_name,
                'is_switch2': bool(is_switch2),
            }
            zf.writestr('job_meta.json', json.dumps(meta, indent=2) + '\n')

            game_tsv = prof_dir / 'game.tsv'
            if not game_tsv.is_file():
                game_tsv = dm_dir / 'game.tsv'
            if game_tsv.is_file():
                zf.write(game_tsv, f'profile/{title_id}/game.tsv')

            written_tables: set[str] = set()
            for src_dir in (dm_dir, prof_dir):
                if not src_dir.is_dir():
                    continue
                for tname in PROFILE_EXTRA_TSVS:
                    if tname in written_tables:
                        continue
                    tp = src_dir / tname
                    if tp.is_file():
                        zf.write(tp, f'profile/{title_id}/{tname}')
                        written_tables.add(tname)

            if raw_shaders_dir.is_dir():
                for pkg_f in sorted(raw_shaders_dir.iterdir()):
                    if pkg_f.is_file() and not pkg_f.name.startswith('.'):
                        zf.write(pkg_f, f'raw_shaders/{pkg_f.name}')
        os.replace(tmp_zip, out_zip)
    except BaseException:
        try:
            if tmp_zip.exists():
                tmp_zip.unlink()
        except OSError:
            pass
        raise


def _count_shader_map_rows(map_path: Path) -> int:
    if not map_path.is_file():
        return 0
    return sum(
        1 for ln in map_path.read_text(encoding='utf-8', errors='replace').splitlines()
        if ln.strip() and not ln.startswith('#') and not ln.startswith('package\t')
    )


def _update_computed_mem_used(prof_dir: Path, patched_dir: Path, modules: list[str], exefs_dir: Path) -> None:
    if _read_npdm_sys_resource(exefs_dir) > 0:
        return
    gtsv = prof_dir / 'game.tsv'
    if not gtsv.is_file():
        return
    lines = gtsv.read_text(encoding='utf-8').splitlines()
    for ln in lines:
        if ln.split('\t', 1)[0].strip() == 'mem_used':
            return
    import profile_guess as pg
    need = pg.mem_used(str(patched_dir), modules) or 0x4000000
    if need > 0x4000000:
        lines.append(f'mem_used\t{need:#x}')
        gtsv.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def run_from_spec(spec_json_path: str, bundle_offline_res_dir: str = '') -> dict:
    spec_path = Path(spec_json_path)
    spec = json.loads(spec_path.read_text(encoding='utf-8'))

    tid = str(spec['title_id']).strip().upper()
    game_name = str(spec.get('game_name') or tid)
    is_switch2 = bool(spec.get('is_switch2', tid.startswith('04')))
    exefs_dir = Path(spec['exefs_dir'])
    modules = list(spec.get('modules') or [])
    game_dir = Path(spec['game_dir'])
    dm_dir = Path(spec['dm_dir'])
    patched_dir = Path(spec['patched_dir'])
    romfs_img = str(spec.get('romfs_img') or '')
    romfs_programs_imgs = [str(p) for p in (spec.get('romfs_programs_imgs') or []) if p]
    aoc_imgs = [str(p) for p in (spec.get('aoc_imgs') or []) if p]
    prebaked_shaders_loaded = bool(spec.get('prebaked_shaders_loaded', False))
    out_prep_result_json = Path(spec['out_prep_result_json'])
    control_nacp = str(spec.get('control_nacp') or '')

    profiles_zip_str = str(spec.get('profiles_zip') or '')
    if not profiles_zip_str and bundle_offline_res_dir:
        cand = Path(bundle_offline_res_dir) / 'profiles.zip'
        if cand.is_file():
            profiles_zip_str = str(cand)
    profiles_zip = Path(profiles_zip_str) if profiles_zip_str else None

    work_dir = game_dir / '.canonical_prep_work'
    profiles_parent = work_dir / 'profiles'
    profiles_parent.mkdir(parents=True, exist_ok=True)
    dm_dir.mkdir(parents=True, exist_ok=True)
    patched_dir.mkdir(parents=True, exist_ok=True)

    _progress('Loading canonical game profile...', 5, 100)
    prof_dir, is_registered = _materialize_profile(
        profiles_parent, tid, game_name, modules, is_switch2, exefs_dir, profiles_zip
    )

    base_env = {
        'DM_GAME': tid,
        'DM_GAMES_DIR': str(profiles_parent),
        'DM_GAMES_FIRST': '1',
        'DM_REWRITE_J': '1',
        'J': '1',
    }

    patch_nso_py = _locate_tool('patch_nso.py', ('dm/tools', 'dm_py/dm/tools'))
    shader_split_py = _locate_tool('shader_split.py', ('dm/gfx/tools', 'dm_py/dm/gfx/tools'))
    settings_py = _locate_tool('settings.py', ('dm/games', 'dm_py/dm/games'))

    # Step 4a: Collect & rewrite NROs across all mounted images
    _progress('Collecting & rewriting NRO dynamic modules...', 15, 100)
    nro_stage_dir = work_dir / 'nros'
    all_images = [p for p in [romfs_img, *romfs_programs_imgs, *aoc_imgs] if p]
    with _scoped_in_process_env(base_env):
        collected_nros = _collect_nros_multi_image(all_images, nro_stage_dir, base_env)

    if collected_nros:
        for nro_path in collected_nros:
            nro_stem = nro_path.stem
            rc = _run_script_in_process(patch_nso_py, [str(nro_path), str(patched_dir), nro_stem], base_env)
            if rc != 0:
                raise RuntimeError(f'patch_nso.py failed ({rc}) on {nro_stem}')
            _copy_module_metadata(patched_dir, dm_dir, nro_stem)
        nro_tsv = nro_stage_dir / 'nro.tsv'
        if nro_tsv.is_file():
            shutil.copyfile(nro_tsv, patched_dir / 'nro.tsv')
            shutil.copyfile(nro_tsv, dm_dir / 'nro.tsv')
        base_env['DM_BOOT_NROS'] = ','.join(str(p) for p in collected_nros)

    # Step 4b: Rewrite ExeFS NSO modules
    n_mods = max(1, len(modules))
    for i, mod_name in enumerate(modules):
        _progress(f'Rewriting {mod_name} with canonical patch_nso.py...', 20 + int(30 * i / n_mods), 100)
        mod_src = exefs_dir / mod_name
        if not mod_src.is_file():
            raise FileNotFoundError(f'ExeFS module missing: {mod_src}')
        rc = _run_script_in_process(patch_nso_py, [str(mod_src), str(patched_dir), mod_name], base_env)
        if rc != 0:
            raise RuntimeError(f'patch_nso.py failed ({rc}) on {mod_name}')
        _copy_module_metadata(patched_dir, dm_dir, mod_name)

    # Step 4c: Canonical dm/profile.json & dm/launcher.json
    _progress('Generating canonical profile.json & launcher.json...', 55, 100)
    with _scoped_in_process_env(base_env):
        if not is_registered:
            _update_computed_mem_used(prof_dir, patched_dir, modules, exefs_dir)
        import game as gamemod
        g = gamemod.load(tid)
        rdict = gamemod.runtime_dict(g)
        (dm_dir / 'profile.json').write_text(json.dumps(rdict, indent=2, sort_keys=True) + '\n', encoding='utf-8')
        for src in sorted(prof_dir.iterdir()):
            if src.is_file() and (src.name == 'game.tsv' or src.name.endswith('.tsv')):
                dst = dm_dir / src.name
                if src.resolve() != dst.resolve():
                    shutil.copyfile(src, dst)

        launcher_out = dm_dir / 'launcher.json'
        gfx_api = g.get('graphics_api', 'nvn') or 'nvn'
        nacp_arg = control_nacp if control_nacp and Path(control_nacp).is_file() else str(work_dir / 'missing.nacp')
        settings_env = dict(base_env, SETTINGS_PLATFORM='ios', GFXAPI=gfx_api, DM_LANG='en-US')
        try:
            rc_set = _run_script_in_process(
                settings_py,
                [tid, str(patched_dir), nacp_arg, str(launcher_out)],
                settings_env,
            )
        except Exception as exc:
            sys.stderr.write(f'[RED] ios_canonical_pipeline: settings.py failed for {tid}: {exc}\n')
            rc_set = 1
        if rc_set != 0 or not launcher_out.is_file():
            sys.stderr.write(f'[RED] ios_canonical_pipeline: settings.py exited {rc_set} for {tid}; writing empty launcher.json\n')
            launcher_out.write_text(json.dumps({'settings': []}, indent=2) + '\n', encoding='utf-8')
        else:
            _maybe_write_facts_json(tid, nacp_arg, dm_dir, settings_env)

    # Step 4d: Canonical shader splitting & shader_job.zip
    shader_count = 0
    shader_job_zip_str = ''
    if not prebaked_shaders_loaded:
        _progress('Splitting shaders with canonical shader_split.py...', 65, 100)
        raw_shaders_dir = work_dir / 'raw_shaders'
        if raw_shaders_dir.exists():
            shutil.rmtree(raw_shaders_dir, ignore_errors=True)
        raw_shaders_dir.mkdir(parents=True, exist_ok=True)
        main_nso = exefs_dir / 'main'
        if not main_nso.is_file():
            main_nso = exefs_dir / modules[0]
        split_args = [
            '--json-paths',
            json.dumps([romfs_img]),
            json.dumps([str(main_nso)]),
            str(raw_shaders_dir),
            str(dm_dir / 'shader_map.tsv'),
            str(dm_dir / 'shader_facts.tsv'),
            str(dm_dir / 'shader_pairs.tsv'),
            str(dm_dir / 'pso_pairs.tsv'),
        ]
        if aoc_imgs:
            split_args.append(json.dumps(aoc_imgs))
        rc_sp = _run_script_in_process(shader_split_py, split_args, base_env)
        if rc_sp != 0:
            raise RuntimeError(f'shader_split.py failed ({rc_sp})')

        primary_count = _count_shader_map_rows(dm_dir / 'shader_map.tsv')
        if romfs_programs_imgs:
            for idx, sib_img in enumerate(romfs_programs_imgs):
                _progress(f'Scanning sibling program RomFS ({idx + 1}/{len(romfs_programs_imgs)})...', 80, 100)
                sib_work = work_dir / f'sib_split_{idx}'
                sib_pkg = sib_work / 'pkg'
                sib_dm = sib_work / 'dm'
                sib_dm.mkdir(parents=True, exist_ok=True)
                sib_args = [
                    '--json-paths',
                    json.dumps([sib_img]),
                    json.dumps([str(main_nso)]),
                    str(sib_pkg),
                    str(sib_dm / 'shader_map.tsv'),
                    str(sib_dm / 'shader_facts.tsv'),
                    str(sib_dm / 'shader_pairs.tsv'),
                    str(sib_dm / 'pso_pairs.tsv'),
                ]
                sib_rc = _run_script_in_process(shader_split_py, sib_args, base_env)
                if sib_rc == 0:
                    _merge_sibling_shader_split(
                        raw_shaders_dir,
                        dm_dir,
                        sib_pkg,
                        sib_dm,
                        filter_nvn2_only=(is_switch2 and primary_count > 0),
                    )
                    primary_count = _count_shader_map_rows(dm_dir / 'shader_map.tsv')

        shader_count = _count_shader_map_rows(dm_dir / 'shader_map.tsv')
        _progress('Packing shader_job.zip...', 92, 100)
        job_zip = game_dir / 'shader_job.zip'
        _pack_shader_job_zip(job_zip, tid, game_name, is_switch2, prof_dir, dm_dir, raw_shaders_dir)
        shader_job_zip_str = str(job_zip)
    else:
        shader_count = _count_shader_map_rows(dm_dir / 'shader_map.tsv')

    _stage_full_pso_seed(tid, dm_dir, bundle_offline_res_dir)

    result = {
        'shader_count': shader_count,
        'shader_job_zip': shader_job_zip_str,
        'build_id': _main_build_id(exefs_dir),
        'modules': modules,
        'is_registered': is_registered,
    }
    out_prep_result_json.parent.mkdir(parents=True, exist_ok=True)
    out_prep_result_json.write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
    _progress('Canonical preparation complete', 100, 100)
    return result


def _maybe_write_facts_json(tid: str, nacp_path: str, dm_dir: Path, env: dict[str, str]) -> bool:
    facts_out = dm_dir / 'facts.json'
    if facts_out.is_file() and facts_out.stat().st_size > 2:
        return True
    try:
        about_facts_py = _locate_tool('about_facts.py', ('dm/tools', 'dm_py/dm/tools'))
    except FileNotFoundError:
        return False
    prof_dir = Path(env.get('DM_GAMES_DIR', '')) / tid
    if not (prof_dir / 'game.tsv').is_file():
        return False
    control_arg = nacp_path if nacp_path and Path(nacp_path).is_file() else ''
    try:
        rc = _run_script_in_process(
            about_facts_py,
            [control_arg, str(prof_dir), str(facts_out)],
            env,
        )
        return rc == 0 and facts_out.is_file()
    except Exception as exc:
        sys.stderr.write(f'[RED] ios_canonical_pipeline: about_facts.py failed for {tid}: {exc}\n')
        return False


def _synthesize_game_tsv_from_profile_json(prof_dir: Path, title_id: str, dm_dir: Path) -> bool:
    prof_json = dm_dir / 'profile.json'
    if not prof_json.is_file():
        return False
    try:
        data = json.loads(prof_json.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return False
    if not isinstance(data, dict):
        return False

    prof_dir.mkdir(parents=True, exist_ok=True)
    is_switch2 = bool(data.get('sw2_mode')) or title_id.startswith('04')
    raw_name = str(data.get('name') or title_id).replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').strip()
    modules = data.get('modules')
    if isinstance(modules, list) and modules:
        mod_str = ' '.join(str(m) for m in modules if str(m).strip())
    else:
        mod_str = 'rtld main subsdk0 sdk'

    def _hex_field(key: str, default: str) -> str:
        val = data.get(key)
        if isinstance(val, int) and val >= 0:
            return hex(val)
        if isinstance(val, str) and val.strip():
            return val.strip()
        return default

    lines = [
        f'title_id\t{title_id}',
        f'program_id\t{title_id}',
        f'name\t{raw_name or title_id}',
        f'modules\t{mod_str}',
        'romfs_marker\t.',
        f'mem_reserve\t{_hex_field("mem_reserve", "0x270000000" if is_switch2 else "0x100000000")}',
        f'mem_alias\t{_hex_field("mem_alias", "0x10000000")}',
        f'mem_stack\t{_hex_field("mem_stack", "0x10000000")}',
        f'app_pool\t{_hex_field("app_pool", "0x240000000" if is_switch2 else "0xCD500000")}',
        f'sys_resource\t{_hex_field("sys_resource", "0x0")}',
        f'sw2_mode\t{"on" if is_switch2 else "off"}',
        f'graphics_api\t{str(data.get("graphics_api") or "nvn")}',
    ]
    pad_layout = data.get('pad_layout')
    if pad_layout in (0, 1, 2):
        lines.append(f'pad_layout\t{("simple", "full", "touch")[int(pad_layout)]}')
    elif isinstance(pad_layout, str) and pad_layout.strip():
        pl = {'2d': 'simple', '3d': 'full', 'tap': 'touch'}.get(pad_layout.strip().lower(), pad_layout.strip().lower())
        if pl in ('simple', 'full', 'touch'):
            lines.append(f'pad_layout\t{pl}')
    if isinstance(data.get('fps_target'), int) and data['fps_target'] > 0:
        lines.append(f'fps_target\t{int(data["fps_target"])}')
    if isinstance(data.get('render_scale'), (int, float)) and data['render_scale'] > 0:
        lines.append(f'render_scale\t{data["render_scale"]}')
    if is_switch2:
        lines.append('render_cond\ton')
        lines.append('upload_slots\t8')
    (prof_dir / 'game.tsv').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    return True


def refresh_launcher_and_facts(
    title_id: str,
    game_dir: str,
    dm_dir: str,
    bundle_offline_res_dir: str = '',
) -> dict:
    """Regenerates <dm_dir>/launcher.json (SETTINGS_PLATFORM=ios) and <dm_dir>/facts.json in-process.

    Works for both registered titles (via profiles.zip or dm/games/<TID>) and provisional
    already-installed cartridges (via existing <dm_dir>/game.tsv or <dm_dir>/profile.json).
    """
    tid = str(title_id).strip().upper()
    gdir = Path(game_dir)
    ddir = Path(dm_dir)
    ddir.mkdir(parents=True, exist_ok=True)

    profiles_zip: Path | None = None
    if bundle_offline_res_dir:
        cand = Path(bundle_offline_res_dir) / 'profiles.zip'
        if cand.is_file():
            profiles_zip = cand

    work_dir = gdir / '.launcher_refresh_work'
    profiles_parent = work_dir / 'profiles'
    prof_dir = profiles_parent / tid
    if work_dir.exists():
        shutil.rmtree(work_dir, ignore_errors=True)
    prof_dir.mkdir(parents=True, exist_ok=True)

    try:
        materialized = False
        if profiles_zip is not None:
            prefix = f'{tid}/'
            with zipfile.ZipFile(profiles_zip, 'r') as zf:
                matched = [n for n in zf.namelist() if n.startswith(prefix) and not n.endswith('/')]
                if matched:
                    for name in matched:
                        rel = name[len(prefix):]
                        dst = prof_dir / rel
                        dst.parent.mkdir(parents=True, exist_ok=True)
                        dst.write_bytes(zf.read(name))
                    materialized = (prof_dir / 'game.tsv').is_file()

        if not materialized and (ddir / 'game.tsv').is_file():
            for src in ddir.iterdir():
                if src.is_file() and (src.name == 'game.tsv' or src.name.endswith('.tsv')):
                    shutil.copyfile(src, prof_dir / src.name)
            materialized = True

        if not materialized:
            materialized = _synthesize_game_tsv_from_profile_json(prof_dir, tid, ddir)

        if not materialized:
            # Minimal fallback so settings.py still produces full iOS settings even if only title_id is known.
            _synthesize_provisional_profile(prof_dir, tid, tid, ['rtld', 'main', 'sdk'], tid.startswith('04'), work_dir)

        settings_py = _locate_tool('settings.py', ('dm/games', 'dm_py/dm/games'))
        base_env = {
            'DM_GAME': tid,
            'DM_GAMES_DIR': str(profiles_parent),
            'DM_GAMES_FIRST': '1',
            'SETTINGS_PLATFORM': 'ios',
            'GFXAPI': 'nvn',
            'DM_LANG': 'en-US',
        }
        with _scoped_in_process_env(base_env):
            import game as gamemod
            g = gamemod.load(tid)
            gfx_api = g.get('graphics_api', 'nvn') or 'nvn'
            base_env['GFXAPI'] = gfx_api

        nacp_candidates = (
            ddir / 'control.nacp',
            gdir / 'control.nacp',
            gdir / 'Companion' / 'control.nacp',
        )
        nacp_arg = next((str(p) for p in nacp_candidates if p.is_file()), str(work_dir / 'missing.nacp'))
        tmp_out = ddir / f'.launcher.json.tmp-{os.getpid()}'
        rc_set = _run_script_in_process(
            settings_py,
            [tid, str(ddir), nacp_arg, str(tmp_out)],
            base_env,
        )
        if rc_set != 0 or not tmp_out.is_file():
            raise RuntimeError(f'settings.py exited {rc_set} for {tid}')

        data = json.loads(tmp_out.read_text(encoding='utf-8'))
        os.replace(tmp_out, ddir / 'launcher.json')
        facts_ok = _maybe_write_facts_json(tid, nacp_arg, ddir, base_env)
        return {
            'title_id': tid,
            'settings_count': len(data.get('settings') or []),
            'presets': list(data.get('presets') or []),
            'facts_written': facts_ok,
        }
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
