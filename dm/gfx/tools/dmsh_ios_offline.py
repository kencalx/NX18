#!/usr/bin/env python3
"""In-process Route B offline shader translation driver for iOS (and macOS parity tests).

Replaces dmsh_build.py's subprocess/fork/multiprocessing orchestration with direct
in-process calls into `_nx18_native` (registered by OfflineShaderBridge.mm on iOS)
or `_MacNativeBackend` (ctypes fallback to libdmsh_xlate_macos.dylib and
libspirv_cross_macos.dylib on macOS).

Zero subprocess, zero fork, zero multiprocessing.
Produces per-shader `.metal` source + `.json` reflection + `inputs.tsv` packed into
`<game_dir>/msl/b-<chain>.img` (`DMROMFS1`, 16-byte aligned, uncompressed for
zero-copy mmap in nvn_mtl.m), plus `<game_dir>/dm/c1_full.tsv` and
`<game_dir>/dm/cb_extent.tsv`.

Public entry point:
    build_from_job_zip(shader_job_zip: str, game_dir: str, chain_version: str = "") -> dict
"""
from __future__ import annotations

import collections
import concurrent.futures
import hashlib
import json
import mmap
import operator
import os
import re
import shutil
import struct
import sys
import threading
import types
import zipfile

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
_REPO_TOOLS = os.path.normpath(os.path.join(_HERE, '..', '..', 'tools'))
if os.path.isdir(_REPO_TOOLS) and _REPO_TOOLS not in sys.path:
    sys.path.insert(0, _REPO_TOOLS)
try:
    import fast_json as json  # noqa: E402 (msgspec -> orjson -> stdlib json)
except ImportError:
    pass


def _bootstrap_dmsh_abi():
    """Ensure dmsh_abi can import whether dmsh_abi.h lives at ../nvn/dmsh_abi.h
    (in-repo dm/gfx/nvn/ and canonical OfflineShaders/nvn/) or beside dmsh_abi.py,
    and always read dmsh_abi.h as UTF-8 even under a C/US-ASCII locale."""
    if 'dmsh_abi' in sys.modules:
        return
    default_hdr = os.path.join(_HERE, '..', 'nvn', 'dmsh_abi.h')
    local_hdr = os.path.join(_HERE, 'dmsh_abi.h')
    target_hdr = default_hdr if os.path.isfile(default_hdr) else local_hdr
    if not os.path.isfile(target_hdr):
        return
    abi_py = os.path.join(_HERE, 'dmsh_abi.py')
    with open(abi_py, 'r', encoding='utf-8') as f:
        src = f.read()
    patched = src.replace(
        "HEADER = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'nvn', 'dmsh_abi.h')",
        f"HEADER = {target_hdr!r}",
        1,
    ).replace(
        "with open(path) as f:",
        "with open(path, encoding='utf-8') as f:",
        1,
    )
    mod = types.ModuleType('dmsh_abi')
    mod.__file__ = abi_py
    sys.modules['dmsh_abi'] = mod
    exec(compile(patched, abi_py, 'exec'), mod.__dict__)


_bootstrap_dmsh_abi()

import c1_guard  # noqa: E402
import cb_extent  # noqa: E402
import dmsh_abi as abi  # noqa: E402
import dmsh_ampere  # noqa: E402
import dmsh_atomic  # noqa: E402
import dmsh_entry  # noqa: E402
import dmsh_fetch  # noqa: E402
import dmsh_geometry  # noqa: E402
import dmsh_mesh  # noqa: E402
import dmsh_meshstage  # noqa: E402
import dmsh_metalwa  # noqa: E402
import dmsh_pcomp  # noqa: E402
import dmsh_pull  # noqa: E402
import dmsh_reflect  # noqa: E402
import dmsh_rewrite  # noqa: E402
import dmsh_side  # noqa: E402
import dmsh_vin  # noqa: E402
import dmsh_wide  # noqa: E402
import shader_lib  # noqa: E402

# Constants mirrored from dmsh_chain.py / dmsh_build.py (kept inline so this module
# never imports dmsh_chain.py -> ../mac/min_os.mk or dmsh_facts.py -> DM_GAME).
INPUT_TABLES = (
    'shader_facts.tsv',
    'shader_map.tsv',
    'shader_map.tsv.conflicts.tsv',
    'shader_pairs.tsv',
    'pso_pairs.tsv',
    'bf_want.tsv',
    'geo_mesh.tsv',
    'dual_want.tsv',
    'pass_compute.tsv',
)
STAMP = 'inputs.tsv'
TF_SLOT = 8
NVN2_STAGE_INDEX = {'vs': 0, 'hs': 1, 'ms': 1, 'ds': 2, 'gs': 3, 'ps': 4}
SG_OPS = {
    333: 'true', 334: 'pred', 335: 'pred', 336: 'true',
    337: 'value', 338: 'value', 339: 'ballot',
    345: 'value', 346: 'value', 347: 'value', 348: 'value',
}
SG_BUILTINS = {
    36: 'one', 41: 'zero',
    4416: 'one4', 4417: 'one4', 4418: 'zero4', 4419: 'one4', 4420: 'zero4',
}
BATCH_SIZE = 64
_C1_METAL_RE = re.compile(r'^[0-9a-f]{16}_b(?:|g[0-4v]|l[013])\.metal$')
_CHAIN_DEFINE_RE = re.compile(r'#define\s+DMSH_CHAIN\s+"([0-9a-f]+)"')

_DEFAULT_XLATE_DYLIB = '/Volumes/LaCie/tools/dmsh-xlate-ios/macosx/libdmsh_xlate_macos.dylib'
_DEFAULT_SPVC_DYLIB = '/Volumes/LaCie/tools/spirv-cross-ios/macosx/libspirv_cross_macos.dylib'
_DEFAULT_IOS_CORE_DYLIB = '/Volumes/LaCie/tools/cargo-target/nx18_ios_core/macosx/libnx18_ios_core.dylib'
_MAC_BACKEND = None


def _read_chain_header() -> str:
    """Read DMSH_CHAIN from ../nvn/dmsh_chain.h (or ./dmsh_chain.h)."""
    for cand in (
        os.path.join(_HERE, '..', 'nvn', 'dmsh_chain.h'),
        os.path.join(_HERE, 'dmsh_chain.h'),
    ):
        if os.path.isfile(cand):
            with open(cand, 'r', encoding='utf-8') as f:
                m = _CHAIN_DEFINE_RE.search(f.read())
                if m:
                    return m.group(1)
    return ''


def _as_bytes(data, name: str) -> bytes:
    if isinstance(data, bytes):
        return data
    if isinstance(data, bytearray):
        return bytes(data)
    mv = memoryview(data)
    try:
        if not mv.c_contiguous:
            raise BufferError(f'{name} buffer is not C-contiguous')
        return mv.tobytes()
    finally:
        mv.release()


def _check_uint(val, bits: int, name: str) -> int:
    idx = operator.index(val)
    if idx < 0 or idx >= (1 << bits):
        raise ValueError(f'{name} out of u{bits} range: {idx}')
    return idx


class _MacNativeBackend:
    """macOS ctypes fallback implementing the exact `_nx18_native` contract."""

    def __init__(self, xlate_dylib: str | None = None, spvc_dylib: str | None = None):
        import ctypes  # Lazy: _ctypes is disabled on iOS Python 3.13

        self._ctypes = ctypes
        xlate_path = xlate_dylib or os.environ.get('NX18_XLATE_DYLIB') or _DEFAULT_XLATE_DYLIB
        spvc_path = spvc_dylib or os.environ.get('NX18_SPVC_DYLIB') or _DEFAULT_SPVC_DYLIB
        self._xlate = ctypes.CDLL(xlate_path)
        self._spvc = ctypes.CDLL(spvc_path)

        self._xlate_batch_fn = self._xlate.nx18_xlate_batch
        self._xlate_batch_fn.argtypes = [
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        self._xlate_batch_fn.restype = ctypes.c_int

        self._spvc_msl_fn = self._spvc.nx18_spvc_compile_msl
        self._spvc_msl_fn.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_int,
            ctypes.c_int,
            ctypes.POINTER(ctypes.c_void_p),
            ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        self._spvc_msl_fn.restype = ctypes.c_int

        self._spvc_glsl_fn = self._spvc.nx18_spvc_compile_glsl450
        self._spvc_glsl_fn.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.POINTER(ctypes.c_void_p),
            ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        self._spvc_glsl_fn.restype = ctypes.c_int

        self._spvc_free_fn = self._spvc.nx18_spvc_free
        self._spvc_free_fn.argtypes = [ctypes.c_void_p]
        self._spvc_free_fn.restype = None

        self._ios_core = None
        self._ios_core_free_fn = None
        self._spv_single_lane_fn = None
        self._spv_flatten_sets_fn = None
        self._spv_dce_fn = None
        self._mesh_opt_u16_fn = None
        self._mesh_unstrip_u32_fn = None
        self._arm64_disasm_fn = None
        self._arm64_rename_x18_fn = None
        self.has_rspirv = False
        core_path = os.environ.get('NX18_IOS_CORE_DYLIB') or _DEFAULT_IOS_CORE_DYLIB
        if os.path.isfile(core_path):
            core = None
            try:
                core = ctypes.CDLL(core_path)
                free_fn = core.nx18_free_bytes
                free_fn.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
                free_fn.restype = None
                self._ios_core_free_fn = free_fn
                self._ios_core = core
            except (OSError, AttributeError):
                core = None
                self._ios_core = None
                self._ios_core_free_fn = None

            if core is not None:
                try:
                    spv_sl = core.nx18_spv_single_lane_in_process
                    spv_sl.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.POINTER(ctypes.c_int),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    spv_sl.restype = ctypes.c_int

                    spv_fs = core.nx18_spv_flatten_sets_in_process
                    spv_fs.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    spv_fs.restype = ctypes.c_int

                    spv_dce = core.nx18_spv_dce_in_process
                    spv_dce.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    spv_dce.restype = ctypes.c_int

                    self._spv_single_lane_fn = spv_sl
                    self._spv_flatten_sets_fn = spv_fs
                    self._spv_dce_fn = spv_dce
                    self.has_rspirv = True
                except AttributeError:
                    self._spv_single_lane_fn = None
                    self._spv_flatten_sets_fn = None
                    self._spv_dce_fn = None
                    self.has_rspirv = False

                try:
                    mesh_opt = core.nx18_mesh_optimize_u16_in_process
                    mesh_opt.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.c_size_t,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    mesh_opt.restype = ctypes.c_int
                    self._mesh_opt_u16_fn = mesh_opt
                except AttributeError:
                    self._mesh_opt_u16_fn = None

                try:
                    mesh_unstrip = core.nx18_mesh_unstripify_u32_in_process
                    mesh_unstrip.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.c_uint32,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    mesh_unstrip.restype = ctypes.c_int
                    self._mesh_unstrip_u32_fn = mesh_unstrip
                except AttributeError:
                    self._mesh_unstrip_u32_fn = None

                try:
                    arm_dis = core.nx18_arm64_disasm_in_process
                    arm_dis.argtypes = [
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                        ctypes.c_uint64,
                        ctypes.POINTER(ctypes.c_void_p),
                        ctypes.POINTER(ctypes.c_size_t),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    arm_dis.restype = ctypes.c_int
                    self._arm64_disasm_fn = arm_dis
                except AttributeError:
                    self._arm64_disasm_fn = None

                try:
                    arm_ren = core.nx18_arm64_rename_x18_word
                    arm_ren.argtypes = [
                        ctypes.c_uint32,
                        ctypes.c_uint8,
                        ctypes.POINTER(ctypes.c_uint32),
                        ctypes.POINTER(ctypes.c_int),
                        ctypes.c_char_p,
                        ctypes.c_size_t,
                    ]
                    arm_ren.restype = ctypes.c_int
                    self._arm64_rename_x18_fn = arm_ren
                except AttributeError:
                    self._arm64_rename_x18_fn = None

        self._chain = _read_chain_header()

    def xlate_batch(self, job_json_path: str, out_dir: str) -> tuple[int, str]:
        ctypes = self._ctypes
        err_cap = 256 * 1024
        err_buf = ctypes.create_string_buffer(err_cap)
        rc = self._xlate_batch_fn(
            os.fsencode(job_json_path),
            os.fsencode(out_dir),
            err_buf,
            err_cap,
        )
        return int(rc), err_buf.value.decode('utf-8', errors='replace')

    def spvc_msl(self, spv_bytes: bytes, pad_frag_out: bool = True, emit_wrap_ops: bool = True) -> str:
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(4096)
        rc = self._spvc_msl_fn(
            spv_bytes,
            len(spv_bytes),
            1 if pad_frag_out else 0,
            1 if emit_wrap_ops else 0,
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        if rc != 0 or not out_ptr.value:
            msg = err_buf.value.decode('utf-8', errors='replace') or f'spvc_msl failed (rc={rc})'
            if out_ptr.value:
                self._spvc_free_fn(out_ptr)
            raise RuntimeError(msg)
        try:
            return ctypes.string_at(out_ptr.value, out_len.value).decode('utf-8')
        finally:
            self._spvc_free_fn(out_ptr)

    def spvc_glsl450(self, spv_bytes: bytes) -> str:
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(4096)
        rc = self._spvc_glsl_fn(
            spv_bytes,
            len(spv_bytes),
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        if rc != 0 or not out_ptr.value:
            msg = err_buf.value.decode('utf-8', errors='replace') or f'spvc_glsl450 failed (rc={rc})'
            if out_ptr.value:
                self._spvc_free_fn(out_ptr)
            raise RuntimeError(msg)
        try:
            return ctypes.string_at(out_ptr.value, out_len.value).decode('utf-8')
        finally:
            self._spvc_free_fn(out_ptr)

    def progress(self, stage: str, done: int, total: int) -> None:
        pass

    def chain_version(self) -> str:
        return self._chain

    def spv_single_lane(self, spv_bytes: bytes | bytearray | memoryview) -> bytes | None:
        fn = self._spv_single_lane_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(spv_bytes, 'spv_bytes')
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        changed = ctypes.c_int(0)
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            ctypes.byref(changed),
            err_buf,
            len(err_buf),
        )
        try:
            if rc != 0:
                msg = err_buf.value.decode('utf-8', errors='replace') or f'spv_single_lane failed (rc={rc})'
                raise RuntimeError(msg)
            if not changed.value or not out_ptr.value:
                return None
            return ctypes.string_at(out_ptr.value, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def spv_flatten_sets(self, spv_bytes: bytes | bytearray | memoryview) -> bytes:
        fn = self._spv_flatten_sets_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(spv_bytes, 'spv_bytes')
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        try:
            if rc != 0 or not out_ptr.value:
                msg = err_buf.value.decode('utf-8', errors='replace') or f'spv_flatten_sets failed (rc={rc})'
                raise ValueError(msg)
            return ctypes.string_at(out_ptr.value, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def spv_dce(self, spv_bytes: bytes | bytearray | memoryview) -> bytes:
        fn = self._spv_dce_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(spv_bytes, 'spv_bytes')
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        try:
            if rc != 0 or not out_ptr.value:
                msg = err_buf.value.decode('utf-8', errors='replace') or f'spv_dce failed (rc={rc})'
                raise RuntimeError(msg)
            return ctypes.string_at(out_ptr.value, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def mesh_optimize_u16(self, idx_bytes: bytes | bytearray | memoryview, vertex_count: int) -> bytes:
        fn = self._mesh_opt_u16_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(idx_bytes, 'idx_bytes')
        ctypes = self._ctypes
        vcount = _check_uint(vertex_count, ctypes.sizeof(ctypes.c_size_t) * 8, 'vertex_count')
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            vcount,
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        try:
            if rc != 0 or (out_len.value > 0 and not out_ptr.value):
                msg = err_buf.value.decode('utf-8', errors='replace') or f'mesh_optimize_u16 failed (rc={rc})'
                raise ValueError(msg)
            ptr = out_ptr.value
            if out_len.value == 0 or ptr is None:
                return b''
            return ctypes.string_at(ptr, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def mesh_unstripify_u32(self, strip_bytes: bytes | bytearray | memoryview, restart_index: int = 0) -> bytes:
        fn = self._mesh_unstrip_u32_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(strip_bytes, 'strip_bytes')
        restart = _check_uint(restart_index, 32, 'restart_index')
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            restart,
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        try:
            if rc != 0 or (out_len.value > 0 and not out_ptr.value):
                msg = err_buf.value.decode('utf-8', errors='replace') or f'mesh_unstripify_u32 failed (rc={rc})'
                raise ValueError(msg)
            ptr = out_ptr.value
            if out_len.value == 0 or ptr is None:
                return b''
            return ctypes.string_at(ptr, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def arm64_disasm(self, code_bytes: bytes | bytearray | memoryview, base_addr: int = 0) -> bytes:
        fn = self._arm64_disasm_fn
        free_fn = self._ios_core_free_fn
        if fn is None or free_fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        raw = _as_bytes(code_bytes, 'code_bytes')
        base = _check_uint(base_addr, 64, 'base_addr')
        ctypes = self._ctypes
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t()
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            raw,
            len(raw),
            base,
            ctypes.byref(out_ptr),
            ctypes.byref(out_len),
            err_buf,
            len(err_buf),
        )
        try:
            ptr = out_ptr.value
            if rc != 0 or ptr is None:
                msg = err_buf.value.decode('utf-8', errors='replace') or f'arm64_disasm failed (rc={rc})'
                raise ValueError(msg)
            return ctypes.string_at(ptr, out_len.value)
        finally:
            if out_ptr.value:
                free_fn(out_ptr, out_len.value)

    def arm64_rename_x18_word(self, word: int, new_reg_index: int) -> int | None:
        fn = self._arm64_rename_x18_fn
        if fn is None:
            raise RuntimeError('libnx18_ios_core.dylib is not loaded')
        w = _check_uint(word, 32, 'word')
        reg = _check_uint(new_reg_index, 8, 'new_reg_index')
        ctypes = self._ctypes
        out_word = ctypes.c_uint32(w)
        changed = ctypes.c_int(0)
        err_buf = ctypes.create_string_buffer(512)
        rc = fn(
            w,
            reg,
            ctypes.byref(out_word),
            ctypes.byref(changed),
            err_buf,
            len(err_buf),
        )
        if rc != 0:
            msg = err_buf.value.decode('utf-8', errors='replace') or f'arm64_rename_x18_word failed (rc={rc})'
            raise ValueError(msg)
        return int(out_word.value) if changed.value else None


def _get_native():
    """Return the pre-registered iOS `_nx18_native` module or the macOS ctypes backend."""
    global _MAC_BACKEND
    try:
        import _nx18_native  # type: ignore[import-not-found]
        return _nx18_native
    except ImportError:
        if _MAC_BACKEND is None:
            _MAC_BACKEND = _MacNativeBackend()
        return _MAC_BACKEND


def _storage_constant_mode() -> str:
    return os.environ.get('DMSH_SCONST', 'fp')


def _parse_game_tsv(path: str) -> list[tuple[str, list[str]]]:
    rows: list[tuple[str, list[str]]] = []
    if not os.path.isfile(path):
        return rows
    with open(path, 'r', encoding='utf-8') as f:
        for line in f.read().splitlines():
            if not line.strip() or line.lstrip().startswith('#'):
                continue
            c = line.split('\t')
            rows.append((c[0].strip(), [v.strip() for v in c[1:]]))
    return rows


def _table_pairs(path: str, kind: str | None = None) -> set[tuple[str, str]]:
    out: set[tuple[str, str]] = set()
    if not os.path.isfile(path):
        return out
    with open(path, 'r', encoding='utf-8') as f:
        for ln in f.read().splitlines():
            c = ln.split('\t') if kind else ln.split()
            if kind:
                c = c[1:] if c[:1] == [kind] else []
            elif not ln.strip() or ln.startswith('#'):
                continue
            if len(c) >= 2 and c[0] and c[1]:
                out.add((c[0][:16], c[1][:16]))
    return out


def _profile_inputs_digest(profile_dir: str, game_rows: list[tuple[str, list[str]]]) -> str:
    """Exact replica of dmsh_chain.inputs(g) for an unpacked profile directory."""
    h = hashlib.sha256()
    for fn in INPUT_TABLES:
        p = os.path.join(profile_dir, fn)
        if os.path.isfile(p):
            with open(p, 'rb') as f:
                data = f.read()
        else:
            data = b'missing'
        h.update(f'game/{fn}'.encode() + b'\0' + data + b'\0')
    manifest = os.path.join(profile_dir, 'pso_manifest.tsv')
    rec = _table_pairs(manifest, 'G')
    if rec:
        h.update(b'game/pso_manifest.tsv G\0' + ''.join(f'{v}\t{k}\n' for v, k in sorted(rec)).encode() + b'\0')
    rk = _table_pairs(manifest, 'K')
    if rk:
        h.update(b'game/pso_manifest.tsv K\0' + ''.join(f'{v}\t{k}\n' for v, k in sorted(rk)).encode() + b'\0')
    prof_rows = ''.join(f'{k}\t{chr(9).join(v)}\n' for k, v in game_rows if k.startswith(('nvn_', 'shader_'))).encode()
    h.update(prof_rows)
    return h.hexdigest()[:12]


def _write_stamp(lib_dir: str, game_id: str, digest: str) -> None:
    tmp = os.path.join(lib_dir, STAMP + '.tmp')
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write(
            '# the game and the profile inputs this library was built from (dm/gfx/tools/dmsh_chain.py inputs)\n'
            f'game\t{game_id}\n'
            f'inputs\t{digest}\n'
        )
    os.replace(tmp, os.path.join(lib_dir, STAMP))


def _atomic_json(path: str, value) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f'{path}.tmp-{os.getpid()}-{threading.get_ident()}'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(value, f, ensure_ascii=False, separators=(',', ':'))
    os.replace(tmp, path)


def _write_text(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f'{path}.tmp-{os.getpid()}-{threading.get_ident()}'
    with open(tmp, 'w', encoding='utf-8', newline='') as f:
        f.write(text)
    os.replace(tmp, path)


# [HOST-4] Marker stamped into .metal outputs generated with emit_wrap_ops=1 so runtime
# source compilation (which lacks -fwrapv) can verify wrap-safe integer lowering.
_WRAP_OPS_MARKER = '// nx18_emit_wrap_ops=1\n'


def _write_metal(path: str, text: str) -> None:
    if not text.startswith(_WRAP_OPS_MARKER):
        text = _WRAP_OPS_MARKER + text
    _write_text(path, text)


def _safe_extract_zip(zip_path: str, dst_dir: str) -> None:
    dst_abs = os.path.abspath(dst_dir)
    os.makedirs(dst_abs, exist_ok=True)
    with zipfile.ZipFile(zip_path, 'r') as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            rel = info.filename.lstrip('/')
            if not rel or rel.startswith('..') or '/../' in f'/{rel}/':
                raise ValueError(f'unsafe zip entry path: {info.filename!r}')
            target = os.path.abspath(os.path.join(dst_abs, rel))
            if not target.startswith(dst_abs + os.sep):
                raise ValueError(f'zip entry escapes destination: {info.filename!r}')
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with zf.open(info, 'r') as src, open(target, 'wb') as out:
                shutil.copyfileobj(src, out, 256 * 1024)


def _record_index(path: str) -> tuple[int, dict[str, tuple[int, int]]]:
    """Open package read-only and index BTCDBTCD record byte ranges via mmap."""
    fd = os.open(path, os.O_RDONLY)
    try:
        n = os.fstat(fd).st_size
        if not n:
            return fd, {}
        with mmap.mmap(fd, n, access=mmap.ACCESS_READ) as m:
            offs = [x.start() for x in re.finditer(b'BTCDBTCD', m)] + [n]
            recs = {m[o + 8:o + 16].hex(): (o, e) for o, e in zip(offs, offs[1:])}
        return fd, recs
    except Exception:
        os.close(fd)
        raise


def _pread_all(fd: int, length: int, offset: int) -> bytes:
    if hasattr(os, 'pread'):
        return os.pread(fd, length, offset)
    os.lseek(fd, offset, os.SEEK_SET)
    return os.read(fd, length)


def _load_facts(path: str) -> dict[str, dict]:
    if not os.path.isfile(path):
        return {}
    out: dict[str, dict] = {}
    with open(path, 'r', encoding='utf-8') as f:
        for ln in f:
            if ln.strip() and not ln.startswith('#'):
                k, v = ln.rstrip('\n').split('\t', 1)
                out[k] = json.loads(v)
    return out


def _load_pairs(profile_dir: str, raw_dir: str) -> dict[str, set[str]]:
    pairs: dict[str, set[str]] = collections.defaultdict(set)
    for table in ('shader_pairs.tsv', 'pso_pairs.tsv'):
        path = os.path.join(profile_dir, table)
        if table == 'pso_pairs.tsv' and not os.path.isfile(path):
            path = os.path.join(os.path.dirname(os.path.abspath(raw_dir)), table)
        if not os.path.isfile(path):
            continue
        with open(path, 'r', encoding='utf-8') as f:
            for ln in f:
                if ln.strip() and not ln.startswith('#'):
                    cols = ln.split()
                    if len(cols) >= 2:
                        pairs[cols[0]].add(cols[1])
    return pairs


def _load_key_set(path: str, first_col: bool = False) -> set[str]:
    if not os.path.isfile(path):
        return set()
    out: set[str] = set()
    with open(path, 'r', encoding='utf-8') as f:
        for ln in f:
            s = ln.strip()
            if not s or s.startswith('#'):
                continue
            out.add(s.split()[0] if first_col else s)
    return out


# ---- Shader preparation helpers (mirrored from dmsh_build.py, no sys.exit) ----

def _vertex_ab(key: str, code: bytes, ctl: bytes):
    if len(code) < 0x80 or len(ctl) < 0x760 or code[:4] != bytes.fromhex('78563412'):
        return None
    w0 = struct.unpack_from('<I', code, 0x30)[0]
    if w0 & 0x1f != 1 or (w0 >> 10) & 0xf != 0:
        return None
    a_sph, a_len, _, b_sph, b_len, _ = struct.unpack_from('<6I', ctl, 0x748)
    if not any((a_sph, a_len, b_sph, b_len)):
        return None
    bw0 = struct.unpack_from('<I', code, b_sph)[0] if 0x80 <= b_sph <= len(code) - 0x50 else 0
    c1o = struct.unpack_from('<I', ctl, 0x700)[0]
    a_end, b_end = a_sph + a_len, b_sph + b_len
    if (a_sph != 0x30 or not a_end <= c1o <= b_sph or b_end > len(code)
            or bw0 & 0x1f != 1 or (bw0 >> 10) & 0xf != 1
            or a_len < 0x50 or b_len < 0x50 or (a_len - 0x50) % 32 or (b_len - 0x50) % 32):
        raise ValueError(
            f'{key}: vertex shader of shader type 0 without a VertexB part in the expected place '
            f'(control +0x748 {a_sph:#x} {a_len:#x} {b_sph:#x} {b_len:#x}, +0x700 {c1o:#x})'
        )
    trailing = code[b_end:]
    if c1o + 0x30 == b_sph:
        c1 = trailing
    else:
        if any(trailing):
            raise ValueError(f'{key}: two-part vertex shader whose part B carries constants of its own')
        c1 = code[c1o:b_sph]
    sa = list(struct.unpack_from('<20I', code, a_sph))
    sb = list(struct.unpack_from('<20I', code, b_sph))
    sph = (
        [sb[0] | sa[0] & ~(0xf << 10)]
        + [max(sa[i] & 0xffffff, sb[i] & 0xffffff) | sb[i] & ~0xffffff for i in (1, 2, 3)]
        + [sb[4]]
        + [sa[i] | sb[i] for i in range(5, 20)]
    )
    a = bytearray(code[a_sph + 0x50:a_end])
    b = code[b_sph + 0x50:b_end]
    for o in range(0, len(a), 8):
        if o % 32 == 0:
            continue
        ins = struct.unpack_from('<Q', a, o)[0]
        if ins >> 52 == 0xe30 and ins & 0x1f == 0xf:
            struct.pack_into('<Q', a, o, 0xe24 << 52 | ((len(a) - (o + 8)) & 0xffffff) << 20 | ins & 0xfffff)
    return code[:0x30] + struct.pack('<20I', *sph) + bytes(a) + b, c1


def _ps_omap(code: bytes):
    return struct.unpack_from('<I', code, 18 * 4)[0] if len(code) >= 0x50 else None


def _early_flag(ctl: bytes, code: bytes) -> bool:
    flag = dmsh_ampere.early_fragment_tests(ctl) if dmsh_ampere.is_nvn2(ctl) else len(ctl) > 0x718 and ctl[0x718] != 0
    return bool(flag) and len(code) >= 0x50 and not (struct.unpack_from('<I', code, 19 * 4)[0] & 2)


def _kills_pixels(code: bytes) -> bool:
    return len(code) >= 4 and bool((struct.unpack_from('<I', code, 0)[0] >> 15) & 1)


def _early_killer(ctl: bytes, code: bytes) -> bool:
    return _early_flag(ctl, code) and _kills_pixels(code) and bool(_ps_omap(code))


def _early_fragment_tests(ctl: bytes, code: bytes) -> bool:
    return _early_flag(ctl, code) and not _early_killer(ctl, code)


def _tf_layout(key: str, ctl: bytes):
    if len(ctl) < 0x6ec:
        return None
    strides = struct.unpack_from('<4H', ctl, 0x6dc)
    if not any(strides):
        return None
    out = []
    for b in range(4):
        if not strides[b]:
            out.append([])
            continue
        count = ctl[0x6e8 + b]
        locs = list(ctl[0xdc + 0x80 * b:0xdc + 0x80 * b + count])
        sizes = list(ctl[0x4dc + 0x80 * b:0x4dc + 0x80 * b + count])
        if (not 1 <= count <= 128 or any(not 0x20 <= x < 0x40 for x in locs)
                or any(not 1 <= n <= 4 for n in sizes) or strides[b] != 4 * sum(sizes)):
            return None
        out.append({'stride': strides[b], 'outputs': [[o - 0x20, 0, n] for o, n in zip(locs, sizes)]})
    return out


def _vs_tf(src: str, tf, geometry: bool = False) -> str:
    m = re.search(r'\bvertex\s+main0_out\s+main0\s*\((.*?)\)\s*\{', src, re.S)
    if not m:
        raise ValueError('vertex shader without a main0 main function for transform feedback')
    params, body = m.group(1), src[m.end():]
    vm = re.search(r'uint\s+(\w+)\s*\[\[vertex_id\]\]', params)
    vid = vm.group(1) if vm else 'dm_vid'
    im = re.search(r'uint\s+(\w+)\s*\[\[instance_id\]\]', params)
    iid = im.group(1) if im else 'dm_iid'
    st = re.search(r'struct main0_out\s*\{(.*?)\};', src, re.S)
    names = {int(l): nm for nm, l in re.findall(r'float4 (\w+) \[\[user\(locn(\d+)\)\]\]', st.group(1) if st else '')}
    stores = []
    for b, e in enumerate(tf):
        if not e:
            continue
        offset = 0
        for o, start, n in e['outputs']:
            for i, c in enumerate('xyzw'[start:start + n]):
                value = f'as_type<uint>(out.{names[o]}.{c})' if o in names else ('0x3f800000u' if c == 'w' else '0u')
                stores.append(
                    f'dm_tf{b}[dm_tf.offset[{b}] / 4 + dm_linear * {e["stride"] // 4} + {offset + i}] = {value};'
                )
            offset += n
    extra = ('' if vm else ', uint dm_vid [[vertex_id]]') + ('' if im else ', uint dm_iid [[instance_id]]')
    extra += ''.join(f', device uint* dm_tf{b} [[buffer({TF_SLOT + b})]]' for b, e in enumerate(tf) if e)
    extra += ', constant dm_tf_capture& dm_tf [[buffer(14)]]'
    pro = f'uint dm_linear = ({iid} - dm_tf.base_instance) * dm_tf.count + {vid} - dm_tf.first;\n'
    if geometry:
        pro += f'{vid} = dm_tf.order[dm_linear];\n'
    decl = '\nstruct dm_tf_capture { uint4 offset; uint4 args; device const uint* order; uint first, count, base_instance, pad; ulong reserved; };\n'
    return (
        decl
        + f'\nvertex void main0_tf({params}{extra})\n{{\n'
        + pro
        + body.replace('return out;', '{ if (dm_linear < dm_tf.args.x) { ' + ' '.join(stores) + ' } return; }')
    )


def _job_for(key: str, pkg_name: str, rec: bytes, wb: str, facts: dict[str, dict]):
    ci = rec.find(bytes.fromhex('34127698'), 0x38)
    if ci < 0:
        raise ValueError(f'{key}: missing control magic 0x98761234')
    code = rec[0x38:ci]
    ctl = rec[ci:]
    stage = pkg_name[:2]
    extra: dict = {}
    if dmsh_ampere.is_nvn2(ctl):
        c1 = dmsh_ampere.c1_segment(ctl, code)
        code = code[:dmsh_ampere.inst_len(ctl)]
        extra['arch'] = 'sm86'
        if stage in ('vs', 'gs'):
            try:
                if tf := dmsh_ampere.transform_feedback(ctl):
                    extra['tf'] = tf
            except ValueError:
                pass
        if stage == 'cs':
            extra['nvn2_cs'] = (
                [
                    rec[ci + 0xb1], rec[ci + 0xb2], rec[ci + 0xb3],
                    struct.unpack_from('<H', rec, ci + 0xba)[0],
                    rec[ci + 0xa9] * 4, rec[ci + 0xb4], rec[ci + 0xb5], rec[ci + 0xaa] * 4,
                ]
                + [rec[ci + 0xab + b] * 4 for b in range(6)]
            )
            if lmem := dmsh_ampere.compute_local_memory(ctl):
                extra['lmem'] = lmem
        if stage in NVN2_STAGE_INDEX:
            extra['stage_bank'] = abi.NVN2_STAGE_BANK + NVN2_STAGE_INDEX[stage]
        if stage in ('ts', 'ms'):
            mesh = dmsh_meshstage.info(ctl, rec[0x38:ci])
            lay, size = dmsh_meshstage.memory(mesh)
            if dmsh_meshstage.own_shared(code[0x80:]) or size > dmsh_meshstage.METAL_MAX_SHARED:
                mesh['refused'] = "shared memory of its own, or stage memory past Metal's limit"
            if lmem := dmsh_ampere.sph_local_memory(code):
                extra['lmem'] = lmem
            extra.update(mesh_stage=mesh, stage_memory=lay, local=[mesh['threads'], 1, 1], shared=size)
            code = code[0x80:]
            stage = 'cs'
    else:
        c1o, c1t = struct.unpack_from('<2I', rec, ci + 0x700)
        c1 = rec[0x38 + c1o:0x38 + c1t]
        ab = _vertex_ab(key, code, ctl) if stage == 'vs' else None
        if ab:
            code, c1 = ab
        if stage != 'cs':
            code = code[0x30:]
        elif code[:4] == bytes.fromhex('79563412'):
            if any(code[0x30:0x100]):
                raise ValueError(f'{key}: compute code area +0x30..+0x100 is not all zero')
            code = code[0x100:]
        tf = _tf_layout(key, ctl) if stage in ('vs', 'gs') else None
        if tf:
            extra['tf'] = tf
    if stage == 'ps' and _early_fragment_tests(ctl, code):
        extra['early_fragment_tests'] = True
    elif stage == 'ps' and _early_killer(ctl, code):
        extra['early_killer'] = True
    cp = os.path.join(wb, key + '.bin')
    with open(cp, 'wb') as f:
        f.write(code)
    j = {
        'key': key,
        'stage': stage,
        'code': cp,
        'tex': {},
        'img': {},
        'attr': {},
        'fout': {},
        'c1': c1.hex(),
        **extra,
        'debug': os.environ.get('XLATE_DEBUG', '1') != '0',
        'reduced': os.environ.get('XLATE_REDUCED', '1') == '1',
    }
    if extra.get('mesh_stage'):
        return j, c1
    if key not in facts:
        j['no_facts'] = True
        return j, c1
    j.update(facts[key])
    return j, c1


def _ep_drop(x: list[int], ids: dict[int, str]) -> list[int]:
    k = 3
    while k < len(x):
        k += 1
        if any((x[k - 1] >> (8 * b)) & 0xff == 0 for b in range(4)):
            break
    y = x[:k] + [v for v in x[k:] if v not in ids]
    y[0] = len(y) << 16 | (x[0] & 0xffff)
    return y


_SPIRV_MAGIC = 0x07230203
_KHR_SG_OPS = frozenset((4421, 4422, 4428, 4429, 4430, 4431, 4432))


def _spv_parse_words(d: bytes) -> tuple[list[int], list[list[int]]]:
    raw = _as_bytes(d, 'spv_bytes')
    if len(raw) < 20 or len(raw) % 4 != 0:
        raise ValueError(f'invalid SPIR-V binary length {len(raw)}')
    words = list(struct.unpack(f'<{len(raw) // 4}I', raw))
    if words[0] != _SPIRV_MAGIC:
        raise ValueError(f'invalid SPIR-V magic 0x{words[0]:08x}')
    ins: list[list[int]] = []
    i = 5
    nwords = len(words)
    while i < nwords:
        n = words[i] >> 16
        if n == 0 or i + n > nwords:
            raise ValueError('invalid SPIR-V instruction')
        ins.append(words[i:i + n])
        i += n
    return words[:5], ins


def _spv_single_lane_py_bytes(d: bytes) -> tuple[bytes, bool]:
    hdr, ins = _spv_parse_words(d)
    op = lambda x: x[0] & 0xffff
    if not any(op(x) in SG_OPS or (op(x) == 71 and len(x) > 3 and x[2] == 11 and x[3] in SG_BUILTINS) for x in ins):
        return d, False
    if any((340 <= op(x) <= 366 and op(x) not in SG_OPS) or op(x) in _KHR_SG_OPS for x in ins):
        return d, False
    bvar = {x[1]: SG_BUILTINS[x[3]] for x in ins if op(x) == 71 and len(x) > 3 and x[2] == 11 and x[3] in SG_BUILTINS}
    bptr = {}
    for x in ins:
        if op(x) in (65, 66) and len(x) > 3 and x[3] in bvar:
            if len(x) != 5 or not bvar[x[3]].endswith('4'):
                return d, False
            bptr[x[2]] = (bvar[x[3]], x[4])
    if any(op(x) in (65, 66) and len(x) > 3 and x[3] in bptr for x in ins):
        return d, False
    uint = next((x[1] for x in ins if op(x) == 21 and x[2:4] == [32, 0]), None)
    boolt = next((x[1] for x in ins if op(x) == 20), None)
    uvec4 = next((x[1] for x in ins if op(x) == 23 and x[2] == uint and x[3] == 4), None)
    bound = hdr[3]
    if bound == 0:
        raise ValueError('invalid SPIR-V ID bound 0')
    c = {}
    types_list = []
    if uint is None:
        uint = bound
        bound += 1
        types_list.append([21 | 4 << 16, uint, 32, 0])
    if boolt is None:
        boolt = bound
        bound += 1
        types_list.append([20 | 2 << 16, boolt])
    if uvec4 is None:
        uvec4 = bound
        bound += 1
        types_list.append([23 | 4 << 16, uvec4, uint, 4])
    for nm in ('zero', 'one', 'zero4', 'one4', 'true'):
        c[nm] = bound
        bound += 1
    if bound > 0xFFFFFFFF:
        raise ValueError('SPIR-V ID bound overflow')
    consts = types_list + [
        [43 | 4 << 16, uint, c['zero'], 0],
        [43 | 4 << 16, uint, c['one'], 1],
        [44 | 7 << 16, uvec4, c['zero4'], c['zero'], c['zero'], c['zero'], c['zero']],
        [44 | 7 << 16, uvec4, c['one4'], c['one'], c['zero'], c['zero'], c['zero']],
        [41 | 3 << 16, boolt, c['true']],
    ]
    dead_meta = set(bvar) | set(bptr)
    out, placed = [], False
    for x in ins:
        o = op(x)
        if o == 17 and len(x) > 1 and x[1] in (61, 62, 63, 64, 65, 66, 67, 68, 4423, 4431):
            continue
        if o == 10 and (b'ballot' in struct.pack(f'<{len(x) - 1}I', *x[1:]) or b'subgroup' in struct.pack(f'<{len(x) - 1}I', *x[1:])):
            continue
        if o in (71, 5632, 5, 6) and len(x) > 1 and x[1] in dead_meta:
            continue
        if o == 332 and len(x) > 1 and (x[1] in dead_meta or any(v in dead_meta for v in x[3:])):
            continue
        if o == 74 and len(x) > 1:
            if x[1] in dead_meta:
                continue
            if len(x) > 2:
                kept_targets = [t for t in x[2:] if t not in dead_meta]
                if not kept_targets:
                    continue
                if len(kept_targets) != len(x) - 2:
                    x = [((2 + len(kept_targets)) << 16) | 74, x[1], *kept_targets]
        if o == 59 and len(x) > 2 and x[2] in bvar:
            continue
        if o == 15:
            x = _ep_drop(x, bvar)
        if o == 54 and not placed:
            out += consts
            placed = True
        if o == 61 and len(x) > 3 and x[3] in bvar:
            out.append([83 | 4 << 16, x[1], x[2], c[bvar[x[3]]]])
            continue
        if o in (65, 66) and len(x) > 2 and x[2] in bptr:
            continue
        if o == 61 and len(x) > 3 and x[3] in bptr:
            nm, index = bptr[x[3]]
            out.append([77 | 5 << 16, x[1], x[2], c[nm], index])
            continue
        if o in SG_OPS:
            kind = SG_OPS[o]
            if kind == 'ballot':
                out.append([169 | 6 << 16, x[1], x[2], x[4], c['one4'], c['zero4']])
                continue
            out.append([83 | 4 << 16, x[1], x[2], c['true'] if kind == 'true' else x[4]])
            continue
        out.append(x)
    if not placed:
        return d, False
    hdr[3] = bound
    flat = hdr + [v for x in out for v in x]
    return struct.pack(f'<{len(flat)}I', *flat), True


def _spv_flatten_sets_py_bytes(data: bytes) -> bytes:
    raw = _as_bytes(data, 'spv_bytes')
    if len(raw) < 20 or len(raw) % 4 != 0:
        raise ValueError(f'invalid SPIR-V binary length {len(raw)}')
    w = list(struct.unpack('<%dI' % (len(raw) // 4), raw))
    if w[0] != _SPIRV_MAGIC:
        raise ValueError(f'invalid SPIR-V magic 0x{w[0]:08x}')
    sets_by_id: dict[int, list[tuple[int, int]]] = collections.defaultdict(list)
    bindings_by_id: dict[int, list[int]] = collections.defaultdict(list)
    i = 5
    while i < len(w):
        n, op = w[i] >> 16, w[i] & 65535
        if not n or i + n > len(w):
            raise ValueError('invalid SPIR-V instruction')
        if op == 71 and n == 4:
            if w[i + 2] == 34:
                sets_by_id[w[i + 1]].append((w[i + 3], i + 3))
            elif w[i + 2] == 33:
                bindings_by_id[w[i + 1]].append(i + 3)
        i += n
    for ident, occs in sets_by_id.items():
        unique_sets = {s for s, _ in occs}
        if len(unique_sets) > 1:
            raise ValueError('conflicting descriptor sets on same ID')
        s = next(iter(unique_sets))
        if s:
            if s not in (1, 2) or ident not in bindings_by_id:
                raise ValueError('unknown geometry auxiliary descriptor set')
            offset = 10000 if s == 1 else 11000
            b_slots = bindings_by_id[ident]
            unique_bvals = {w[pos] for pos in b_slots}
            if len(unique_bvals) > 1:
                raise ValueError('conflicting bindings on same ID')
            new_bind = next(iter(unique_bvals)) + offset
            if new_bind > 0xFFFFFFFF:
                raise ValueError('descriptor binding offset overflow')
            for pos in b_slots:
                w[pos] = new_bind
            for _, at in occs:
                w[at] = 0
    seen_bindings: dict[int, int] = {}
    for ident, b_slots in bindings_by_id.items():
        bval = w[b_slots[0]]
        prev = seen_bindings.get(bval)
        if prev is not None and prev != ident:
            raise ValueError(f'descriptor binding collision at set 0 binding {bval}')
        seen_bindings[bval] = ident
    return struct.pack('<%dI' % len(w), *w)


def _use_native_rspirv(native, method: str) -> bool:
    return (
        os.environ.get('NX18_NO_RUST') != '1'
        and bool(getattr(native, 'has_rspirv', True))
        and hasattr(native, method)
    )


def _spv_single_lane_bytes(spv_bytes: bytes, native=None) -> tuple[bytes, bool]:
    if native is not None and _use_native_rspirv(native, 'spv_single_lane'):
        rewritten = native.spv_single_lane(spv_bytes)
        if rewritten is None:
            return spv_bytes, False
        return rewritten, True
    return _spv_single_lane_py_bytes(spv_bytes)


def _spv_flatten_sets_bytes(spv_bytes: bytes, native=None) -> bytes:
    if native is not None and _use_native_rspirv(native, 'spv_flatten_sets'):
        return native.spv_flatten_sets(spv_bytes)
    return _spv_flatten_sets_py_bytes(spv_bytes)


def _spv_opt_bytes(spv_bytes: bytes, native=None) -> bytes:
    if os.environ.get('DMSH_SPIRV_OPT') != '1':
        return spv_bytes
    min_bytes = int(os.environ.get('DMSH_SPIRV_OPT_MIN', '32768'))
    if len(spv_bytes) <= min_bytes:
        return spv_bytes
    if native is not None and _use_native_rspirv(native, 'spv_dce'):
        try:
            return native.spv_dce(spv_bytes)
        except Exception:
            return spv_bytes
    return spv_bytes


def _gs_slice(spv_bytes: bytes, native) -> dict | None:
    try:
        g = native.spvc_glsl450(spv_bytes)
    except Exception:
        return None
    if ('layout(triangles) in;' not in g
            or 'layout(max_vertices = 3, triangle_strip) out;' not in g
            or g.count('EmitVertex();') != 3
            or 'EndPrimitive' in g):
        return None
    ins = {m.group(2): int(m.group(1)) for m in re.finditer(r'layout\(location = (\d+)\) in vec4 (\w+)\[3\];', g)}
    outs = {m.group(2): int(m.group(1)) for m in re.finditer(r'layout\(location = (\d+)\) out vec4 (\w+);', g)}
    body = g[g.find('void main()'):]
    var, layer = {}, set()
    for st in (s.strip() for s in re.split(r'[;{}]', body[body.find('{') + 1:])):
        if not st or st == 'if (false)' or re.fullmatch(
            r'int \w+ = -?\d+|\w+ = int\(0x80000000\)|int \w+ = \w+|EmitVertex\(\)', st
        ):
            continue
        m = re.fullmatch(r'float (\w+) = (\w+)\[\w+\]\.([xyzw])', st)
        if m and m.group(2) in ins:
            var[m.group(1)] = (ins[m.group(2)], m.group(3))
            continue
        m = re.fullmatch(r'float (\w+) = gl_in\[\w+\]\.gl_Position\.([xyzw])', st)
        if m:
            var[m.group(1)] = ('pos', m.group(2))
            continue
        m = re.fullmatch(r'gl_Position\.([xyzw]) = (\w+)', st)
        if m and var.get(m.group(2)) == ('pos', m.group(1)):
            continue
        m = re.fullmatch(r'(\w+)\.([xyzw]) = (\w+)', st)
        if m and m.group(1) in outs and var.get(m.group(3)) == (outs[m.group(1)], m.group(2)):
            continue
        m = re.fullmatch(r'gl_Layer = floatBitsToInt\((\w+)\)', st)
        if m and m.group(1) in var and var[m.group(1)][0] != 'pos':
            layer.add(var[m.group(1)])
            continue
        return None
    if len(layer) != 1 or g.count('gl_Layer =') != 3:
        return None
    (loc_idx, comp), = layer
    return {'loc': loc_idx, 'comp': comp}


def _partner_inputs(key: str, pairs: dict[str, set[str]], out_b_dir: str) -> set[int]:
    want: set[int] = set()
    for ps in pairs.get(key, ()):
        p = os.path.join(out_b_dir, ps + '_b.metal')
        if os.path.isfile(p):
            with open(p, 'r', encoding='utf-8') as f:
                want |= {int(x) for x in re.findall(r'\[\[user\(locn(\d+)\)', f.read())}
    return want


def _partner_reads(key: str, pairs: dict[str, set[str]], out_b_dir: str, loc: dict, rec_of) -> dict[int, int] | None:
    if not pairs.get(key):
        return None
    reads: dict[int, int] = collections.defaultdict(int)
    for ps in pairs[key]:
        got: dict[int, int] = {}
        if ps in loc:
            rec = rec_of(ps)[1]
            ci = rec.find(bytes.fromhex('34127698'), 0x38)
            if ci >= 0:
                code = rec[0x38:ci]
                got = dmsh_meshstage.pixel_reads(code[:0x80] if dmsh_ampere.is_nvn2(rec[ci:]) else code[0x30:0x80])
        p = os.path.join(out_b_dir, ps + '_b.metal')
        if os.path.isfile(p):
            with open(p, 'r', encoding='utf-8') as f:
                msl_locs = {int(x) for x in re.findall(r'\[\[user\(locn(\d+)\)', f.read())}
            for n in msl_locs - got.keys():
                got[n] = 0xf
        for n, mask in got.items():
            reads[n] |= mask
    return dict(reads)


def _vs_pad(key: str, src: str, pairs: dict[str, set[str]], out_b_dir: str) -> tuple[str, list[int]]:
    miss = sorted(_partner_inputs(key, pairs, out_b_dir) - {int(x) for x in re.findall(r'\[\[user\(locn(\d+)\)', src)})
    i = src.find('struct main0_out\n{\n')
    j = src.find('\n};', i)
    k = src.find('main0_out out = {};')
    if not miss or i < 0 or j < 0 or k < 0:
        return src, []
    src = src[:j] + ''.join(f'\n    float4 dm_pad{l} [[user(locn{l})]];' for l in miss) + src[j:]
    k = src.find('main0_out out = {};') + len('main0_out out = {};')
    return src[:k] + ''.join(f'\n    out.dm_pad{l} = float4(0.0, 0.0, 0.0, 1.0);' for l in miss) + src[k:], miss


def _geometry_finish(key: str, wb: str, j: dict, c1: bytes, ctx: dict):
    native = ctx['native']
    chain = ctx['chain']
    out_b_dir = ctx['out_b_dir']
    loc = ctx['loc']
    pc_of = ctx['pc_of']

    with open(j['code'], 'rb') as f:
        code = f.read()
    dmsh_geometry.output_layout(code, 0)
    gjobs = [{**j, 'key': key + '_g' + str(t), 'geometry_topology': t} for t in range(5)]
    jp = os.path.join(wb, key + '_geometry.json')
    _atomic_json(jp, gjobs)
    rc, stderr = _xlate_batch(ctx, jp, wb)
    if rc != 0:
        return 'geometry failed', stderr.strip()[:160], None

    base = None
    for t, job in enumerate(gjobs):
        layout = dmsh_geometry.output_layout(code, t)
        k = job['key']
        spv_path = os.path.join(wb, k + '.spv')
        with open(spv_path, 'rb') as f:
            spv_bytes = f.read()
        spv_bytes = _spv_opt_bytes(_spv_flatten_sets_bytes(spv_bytes, native), native)
        try:
            msl_raw = native.spvc_msl(spv_bytes, True, True)
        except Exception as e:
            return 'geometry MSL failed', str(e)[:160], None
        try:
            selected = dmsh_metalwa.apply(
                dmsh_rewrite.uniform_tests(
                    dmsh_rewrite.select_guards(
                        dmsh_rewrite.bit0_mask(
                            dmsh_rewrite.precise(
                                dmsh_atomic.check_msl(msl_raw)
                            )
                        )
                    )
                )
            )[0]
        except ValueError as e:
            return 'geometry MSL failed', str(e)[:160], None
        plain = dmsh_geometry.topology_pointer(dmsh_reflect.pool_arrays(selected))
        src = dmsh_geometry.capture_input(plain)
        with open(os.path.join(wb, k + '.res.json'), 'r', encoding='utf-8') as f:
            res = json.load(f)
        refl = {
            'key': key + '_bg' + str(t),
            'route': 'B',
            'chain': chain,
            'dm_ctl': key,
            'source': f'{loc[key][0]}#{loc[key][1]}',
            'pc_paired': pc_of[key],
            'stage': 'gs',
            'entry': 'main0',
            'msl_entry_kind': 'kernel',
            'threadgroup_size': [32, 1, 1],
            'geometry': dict(layout, stride=res['geometry_stride']),
            'c1': c1.hex(),
            'notes': res['notes'],
            'drv_reads': dmsh_reflect.drv_reads(src),
            'drv_unfillable': [],
            'bindings': dmsh_reflect.reflect(key, 'gs', src, res),
            'vertex_inputs': [],
            'raster': {},
        }

        def _save(suffix: str, text: str, meta: dict):
            _write_metal(os.path.join(out_b_dir, key + suffix + '.metal'), text)
            _atomic_json(os.path.join(out_b_dir, key + suffix + '.json'), meta)

        _save('_bg' + str(t), src, refl)
        if dmsh_geometry.passthrough(code) and t in (0, 1, 3):
            try:
                lean, reads = dmsh_geometry.lean(plain, res['geometry_stride'])
            except ValueError as e:
                lean, reads = None, None
                refl['notes'] = refl['notes'] + [str(e)]
            if lean:
                _save(
                    '_bl' + str(t),
                    lean,
                    {
                        **refl,
                        'key': key + '_bl' + str(t),
                        'geometry': dict(layout, stride=1, lean=True, capture_reads=reads),
                        'drv_reads': dmsh_reflect.drv_reads(lean),
                        'bindings': dmsh_reflect.reflect(key, 'gs', lean, res),
                    },
                )
        if t == 0:
            base = {**refl, 'key': key + '_b'}
            _save('_b', src, base)
            rspv_path = os.path.join(wb, k + '.reader.spv')
            with open(rspv_path, 'rb') as f:
                rspv_bytes = f.read()
            rspv_bytes = _spv_opt_bytes(_spv_flatten_sets_bytes(rspv_bytes, native), native)
            try:
                rmsl = native.spvc_msl(rspv_bytes, True, True)
            except Exception as e:
                return 'geometry reader failed', str(e)[:160], None
            try:
                selected_r = dmsh_rewrite.uniform_tests(
                    dmsh_rewrite.select_guards(
                        dmsh_rewrite.bit0_mask(
                            dmsh_rewrite.precise(
                                dmsh_atomic.check_msl(rmsl)
                            )
                        )
                    )
                )
                reader = dmsh_rewrite.position_no_contract(
                    dmsh_entry.vs_layer(
                        dmsh_entry.vs_init(
                            dmsh_geometry.reader(
                                dmsh_reflect.pool_arrays(selected_r)
                            )
                        )
                    )
                )
            except ValueError as e:
                return 'geometry reader failed', str(e)[:160], None
            analysis, full = dmsh_entry.vs_depth(reader)
            meta = {
                'key': key + '_bgv',
                'route': 'B',
                'chain': chain,
                'dm_ctl': key,
                'stage': 'vs',
                'entry': 'main0',
                'entry_z': 'main0_z',
                'msl_entry_kind': 'vertex',
                'geometry_reader': True,
                'geometry_output': layout['output'],
                **({'layer_out': True} if dmsh_entry.layer_out(analysis) else {}),
                'c1': '',
                'notes': [],
                'drv_reads': {},
                'drv_unfillable': [],
                'bindings': dmsh_reflect.reflect(
                    key, 'vs', analysis,
                    {'sbufs': [], 'textures': res.get('textures', []), 'images': res.get('images', [])},
                ),
                'vertex_inputs': [],
                'raster': {},
            }
            if j.get('tf'):
                full += _vs_tf(analysis, j['tf'], geometry=True)
                meta.update(entry_tf='main0_tf', tf_strides=[e['stride'] if e else 0 for e in j['tf']])
            _save('_bgv', full, meta)
    return 'ok', '', base


def _xlate_batch(ctx: dict, job_json_path: str, out_dir: str) -> tuple[int, str]:
    xlate_lock = ctx.get('xlate_lock')
    native = ctx['native']
    if xlate_lock is not None:
        with xlate_lock:
            return native.xlate_batch(job_json_path, out_dir)
    return native.xlate_batch(job_json_path, out_dir)


def _finish_shader(key: str, wb: str, j: dict, c1: bytes, ctx: dict):
    native = ctx['native']
    chain = ctx['chain']
    out_b_dir = ctx['out_b_dir']
    loc = ctx['loc']
    pc_of = ctx['pc_of']
    pairs = ctx['pairs']
    bf_want = ctx['bf_want']
    dual_want = ctx['dual_want']
    rec_of = ctx['rec_of']
    sconst_mode = ctx['sconst_mode']

    pkg_name, k_idx = loc[key]
    spv_path = os.path.join(wb, key + '.spv')

    if j['stage'] == 'gs':
        with open(spv_path, 'rb') as f:
            spv_bytes = f.read()
        s = _gs_slice(spv_bytes, native) if not j.get('tf') else None
        if s:
            refl = {
                'key': key + '_b',
                'route': 'B',
                'chain': chain,
                'dm_ctl': key,
                'source': f'{pkg_name}#{k_idx}',
                'pc_paired': pc_of[key],
                'stage': 'gs',
                'gs_slice': s,
                'notes': [],
                'drv_reads': '',
                'drv_unfillable': [],
                'bindings': [],
            }
            _atomic_json(os.path.join(out_b_dir, key + '_b.json'), refl)
            return 'ok', '', refl
        try:
            return _geometry_finish(key, wb, j, c1, ctx)
        except Exception as e:
            return 'geometry failed', str(e)[:160], None

    with open(spv_path, 'rb') as f:
        spv_bytes = f.read()
    if j['stage'] in ('vs', 'ds'):
        spv_bytes, _ = _spv_single_lane_bytes(spv_bytes, native)
    spv_bytes = _spv_opt_bytes(spv_bytes, native)
    try:
        src = native.spvc_msl(spv_bytes, True, True)
    except Exception as e:
        return 'MSL failed', str(e)[:160], None

    if j['stage'] == 'vs':
        extra = {l: t for l, t in dmsh_entry.int_inputs(src).items() if l not in j['attr']}
        if extra:
            j['attr'].update(extra)
            jp = os.path.join(wb, f'job1_{key}.json')
            _atomic_json(jp, [j])
            rc, stderr = _xlate_batch(ctx, jp, wb)
            if rc != 0 or not os.path.isfile(spv_path):
                return 'translation failed', ('integer-input retranslation: ' + stderr.strip())[:160], None
            with open(spv_path, 'rb') as f:
                spv_bytes = f.read()
            spv_bytes, _ = _spv_single_lane_bytes(spv_bytes, native)
            spv_bytes = _spv_opt_bytes(spv_bytes, native)
            try:
                src = native.spvc_msl(spv_bytes, True, True)
            except Exception as e:
                return 'MSL failed', str(e)[:160], None

    try:
        src = dmsh_atomic.check_msl(src)
    except ValueError as e:
        return 'image atomic MSL failed', str(e)[:160], None
    src = dmsh_rewrite.precise(src)
    src = dmsh_rewrite.bit0_mask(src)
    try:
        src = dmsh_rewrite.select_guards(src)
    except ValueError as e:
        return 'uniform bounds rewrite failed', str(e)[:160], None
    src = dmsh_rewrite.mul_extended(src)
    src = dmsh_rewrite.nocontraction_inline(src)
    try:
        src = dmsh_rewrite.float_add_msl(src)
    except ValueError as e:
        return 'float atomic add rewrite failed', str(e)[:160], None
    try:
        src = dmsh_rewrite.gather_offsets(src)
    except ValueError as e:
        return 'gather offsets rewrite failed', str(e)[:160], None
    if j['stage'] not in ('vs', 'ds'):
        src, _ = dmsh_rewrite.shfl_native(src)
        src, _ = dmsh_rewrite.fswzadd_fold(src)
    src, _ = dmsh_rewrite.bitcast_roundtrip(src)
    src, _ = dmsh_rewrite.brev_flo_ctz(src)
    src = dmsh_rewrite.ldsm_barriers(src)
    try:
        src = dmsh_rewrite.hmma_msl(src)
    except ValueError as e:
        return 'HMMA rewrite failed', str(e)[:160], None
    try:
        src = dmsh_rewrite.shared_store_msl(src)
    except ValueError as e:
        return 'shared store rewrite failed', str(e)[:160], None
    try:
        src = dmsh_reflect.pool_arrays(src)
    except ValueError as e:
        return 'pool rewrite failed', str(e)[:160], None
    src = dmsh_wide.wide_loads(src)

    with open(os.path.join(wb, key + '.res.json'), 'r', encoding='utf-8') as f:
        res = json.load(f)

    src, cb_fixed = dmsh_rewrite.bounded_uniform_reads(src)
    for b in res['cbufs']:
        if b['slot'] in cb_fixed:
            b['fixed'] = max(b['fixed'], cb_fixed[b['slot']])
    read_only = {
        i for i, b in enumerate(sorted(res['sbufs'], key=lambda b: b['binding']))
        if not (b['flags'] & 1) and b['cb_slot'] != abi.GMEM_MAP_CB_SLOT
    }
    src = dmsh_wide.constant_reads(src, read_only, sconst_mode)
    src = dmsh_rewrite.tg_fence(src)
    src = dmsh_rewrite.border_emu(src)
    if j['stage'] == 'ps':
        src = dmsh_rewrite.frag_z_snap(src)[0]
    try:
        src = dmsh_rewrite.uniform_tests(src)
    except ValueError as e:
        return 'uniform tests rewrite failed', str(e)[:160], None

    blend0 = 0
    if j['stage'] == 'ps':
        src, blend0 = dmsh_rewrite.blend_zero(src)
        src = dmsh_rewrite.discard_outputs(src)[0]
        src = dmsh_rewrite.discard_unify(src)[0]
        src = dmsh_rewrite.discard_late(src)[0]

    first, spill, loop_sites = [], 0, []
    mesh = j.get('mesh_stage')
    if j['stage'] not in ('vs', 'ds'):
        try:
            t = dmsh_metalwa.apply(src)[0]
            if t != src:
                src = t
        except ValueError as e:
            return 'metal workaround rewrite failed', str(e)[:160], None

    if mesh:
        if mesh.get('refused'):
            return 'mesh stage failed', mesh['refused'], None
        try:
            src = dmsh_meshstage.to_stage(src, mesh, _partner_reads(key, pairs, out_b_dir, loc, rec_of))
        except ValueError as e:
            return 'mesh stage failed', str(e)[:160], None
    elif j['stage'] == 'cs':
        src, first = dmsh_rewrite.first_store(src, j.get('local'))
        try:
            src, spill = dmsh_rewrite.tg_spill(src)
        except ValueError as e:
            return 'shared memory rewrite failed', str(e)[:160], None
        try:
            src, loop_sites = dmsh_rewrite.compute_loops(src)
        except ValueError as e:
            return 'compute loop containment failed', str(e)[:160], None
        src = dmsh_rewrite.max_threads(src, j.get('local'))

    try:
        t = dmsh_rewrite.position_no_contract(src)
        if t != src:
            src = t
    except ValueError as e:
        return 'position invariance rewrite failed', str(e)[:160], None

    if 'dmsh_raw_find' in src:
        src = dmsh_rewrite.raw_cache_by_value(dmsh_rewrite.raw_noinline(src, mesh['kind'] if mesh else j['stage']))

    pad: list[int] = []
    if j['stage'] == 'vs':
        src = dmsh_entry.vs_base_instance(dmsh_entry.vs_layer(dmsh_entry.vs_init(src)))
    if j['stage'] == 'vs' and pairs.get(key):
        src, pad = _vs_pad(key, src, pairs, out_b_dir)

    lay = None
    discard = False
    viewport_mask = False
    msl_text = src

    if j['stage'] == 'vs':
        try:
            src, unculled = dmsh_entry.vs_viewport_mask(src)
        except ValueError as e:
            return 'vertex viewport mask failed', str(e)[:160], None
        viewport_mask = src != unculled
        capture = dmsh_geometry.capture(unculled)
        src, full = dmsh_entry.vs_depth(src)
        layer_source = dmsh_entry.vs_depth(unculled)[1] if viewport_mask else full
        full += capture
        discard = dmsh_entry.vs_writes(src, dmsh_reflect.reflect(key, 'vs', src, res))
        if discard:
            full += dmsh_entry.vs_discard(unculled)
        if j.get('tf'):
            full += _vs_tf(unculled, j['tf'])
        full, lay = dmsh_entry.vs_layer_entry(full, layer_source)
        msl_text = full

    if j['stage'] == 'ps' and j.get('early_killer') and dmsh_reflect.fragment_stores(src):
        e = dmsh_side.entry(src, 'main0')
        if e and not e['attr'].strip():
            src = src[:e['start']] + '[[early_fragment_tests]] ' + src[e['start']:]
            msl_text = src
            del j['early_killer']
            j['early_fragment_tests'] = True

    fu = dmsh_entry.fs_uint(src) if j['stage'] == 'ps' else None
    fd = dmsh_entry.fs_dual(src) if j['stage'] == 'ps' and key in dual_want else None
    early = j['stage'] == 'ps' and (
        dmsh_reflect.pool_early_variant(src)
        or ('read_only' if (j.get('early_killer') and '[[early_fragment_tests]]' not in src) else False)
    )
    shared = dmsh_side.shared_body(src) if (fu or fd or early) else None
    fe = ''
    if shared and early:
        e = dmsh_side.entry(src, 'main0')
        if e and not e['attr'].strip():
            fe = dmsh_side.calling({**e, 'attr': '[[early_fragment_tests]] '}, 'main0_early', e['ret'], 'return out;')
    if shared and (fu or fd or fe):
        msl_text = shared + (fu or '') + (fd or '') + fe
    else:
        fu = fd = None
        fe = ''

    try:
        binds = dmsh_reflect.reflect(key, mesh['kind'] if mesh else j['stage'], src, res)
    except ValueError as e:
        return 'reflection failed', str(e)[:160], None

    # Write base <key>_b.metal (always plain msl_text with wrap-ops marker for tools & runtime)
    _write_metal(os.path.join(out_b_dir, key + '_b.metal'), msl_text)

    side_refl: dict = {}
    if j['stage'] == 'vs':
        pv, pinfo = dmsh_pull.variant(msl_text)
        if pv and isinstance(pinfo, dict):
            _write_metal(os.path.join(out_b_dir, key + '_bp.metal'), pv)
            side_refl['pull'] = {k: v for k, v in pinfo.items() if v is not None}
        vv, shadows = dmsh_vin.variant(msl_text)
        if vv:
            _write_metal(os.path.join(out_b_dir, key + '_bv.metal'), vv)
            side_refl['vin'] = {'entry': 'main0', 'entry_z': 'main0_z', 'shadow': shadows}
    elif j['stage'] == 'ps':
        unit_src, side_info = dmsh_side.unit(msl_text)
        typed = bool(re.search(r'\bfragment\s+main0_out_u\s+main0_u\s*\(', msl_text))
        if unit_src or typed:
            _write_metal(os.path.join(out_b_dir, key + '_bx.metal'), unit_src or msl_text)
            if unit_src:
                for field in ('alpha', 'logic'):
                    if side_info.get(field):
                        side_refl[field] = {'entries': side_info[field]}
            if typed:
                side_refl['entry_u_side'] = True
        folded, fmeta = dmsh_fetch.fold(msl_text, binds, om_only_ok=(key in bf_want))
        if folded and isinstance(fmeta, dict):
            _write_metal(os.path.join(out_b_dir, key + '_bf.metal'), folded)
            side_refl['fetch'] = fmeta

    entry = re.search(r'(vertex|fragment|kernel)\s+\S+\s+(\w+)\s*\(', src)
    dr = dmsh_reflect.drv_reads(src)
    with open(j['code'], 'rb') as f:
        code_bytes = f.read()

    refl = {
        'key': key + '_b',
        'route': 'B',
        'chain': chain,
        'dm_ctl': key,
        'source': f'{pkg_name}#{k_idx}',
        'pc_paired': pc_of[key],
        'stage': mesh['kind'] if mesh else j['stage'],
        **(
            {
                'mesh_stage': {
                    'kind': mesh['kind'],
                    'threads': mesh['threads'],
                    'payload': mesh['payload'],
                    'task': mesh.get('task', True),
                    **({'prim': 1} if mesh.get('prim') else {}),
                },
                **({'entry_z': 'main0_z'} if mesh['kind'] == 'ms' else {}),
                **({'entry_object': 'main0_o'} if mesh['kind'] == 'ms' and not mesh.get('task', True) else {}),
            }
            if mesh else {}
        ),
        **({'mesh_spill': 1} if mesh and mesh.get('spill') else {}),
        'entry': entry.group(2) if entry else 'main0',
        'msl_entry_kind': entry.group(1) if entry else None,
        **({'entry_z': 'main0_z', 'entry_geometry_capture': 'main0_gs'} if j['stage'] == 'vs' else {}),
        **({'viewport_mask': True} if viewport_mask else {}),
        **({'layer_out': True} if j['stage'] == 'vs' and dmsh_entry.layer_out(src) else {}),
        **({'entry_discard': 'main0_discard'} if discard else {}),
        **({'entry_tf': 'main0_tf', 'tf_strides': [e['stride'] if e else 0 for e in j['tf']]} if j.get('tf') else {}),
        **({'entry_layer': 'main0_l', 'entry_layer_z': 'main0_lz', 'layer_from': lay} if lay else {}),
        **(
            {
                'entry_u': 'main0_u',
                **{f'entry_u_{k}': True for k, v in dmsh_entry.typed_ops(fu).items() if v},
            }
            if fu else {}
        ),
        **({'entry_d': 'main0_d'} if fd else {}),
        **(
            {'entry_early': 'main0_early', **({'early_read_only': True} if early == 'read_only' else {})}
            if fe else {}
        ),
        **({'blend_zero': True} if blend0 else {}),
        **(
            {
                'first_store': [
                    {'reg': next(b['reg'] for b in binds if b['msl_name'] == n), 'word': w_idx, 'value': val}
                    for n, w_idx, val in first
                ]
            }
            if first else {}
        ),
        **({'tg_spill': spill} if spill else {}),
        **({'loop_sites': loop_sites} if j['stage'] == 'cs' and loop_sites else {}),
        'threadgroup_size': j.get('local'),
        'c1': c1.hex(),
        'notes': res['notes'] + (['not in the answer table, queries use defaults'] if j.get('no_facts') else []),
        'drv_reads': dr,
        'drv_unfillable': dmsh_reflect.unfillable(dr, mesh['kind'] if mesh else j['stage']),
        'bindings': binds,
        'vertex_inputs': [{'location': int(m.group(3)), 'msl_type': m.group(1)} for m in dmsh_reflect.attributes(src)],
        'raster': {
            **dmsh_reflect.raster_facts(j['stage'], src),
            **({'omap': _ps_omap(code_bytes)} if j['stage'] == 'ps' else {}),
        },
        'vs_pad': pad,
    }
    refl.update(side_refl)
    _atomic_json(os.path.join(out_b_dir, key + '_b.json'), refl)
    analysis_out = ctx.get('analysis')
    if analysis_out is not None:
        marked = msl_text if msl_text.startswith(_WRAP_OPS_MARKER) else (_WRAP_OPS_MARKER + msl_text)
        metal_bytes = marked.encode('utf-8')
        refl_bytes = json.dumps(refl, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        c1_flag = c1_guard.unproven_in(c1_guard.text_of(metal_bytes), refl_bytes)
        cb_toks = cb_extent.tokens(refl_bytes, metal_bytes)
        lock = ctx.get('lock')
        if lock is not None:
            with lock:
                analysis_out[0][key + '_b.metal'] = c1_flag
                analysis_out[1][key + '_b.json'] = cb_toks
        else:
            analysis_out[0][key + '_b.metal'] = c1_flag
            analysis_out[1][key + '_b.json'] = cb_toks
    return 'ok', '', refl


def _build_mesh_pairs(pairs: set[tuple[str, str]], out_b_dir: str) -> None:
    for vk, gk in sorted(pairs):
        vs_p = os.path.join(out_b_dir, vk + '_b.metal')
        if not os.path.isfile(vs_p):
            continue
        with open(vs_p, 'r', encoding='utf-8') as f:
            vs_src = f.read()
        bl3_p = os.path.join(out_b_dir, gk + '_bl3.metal')
        bl3_j = os.path.join(out_b_dir, gk + '_bl3.json')
        if os.path.isfile(bl3_p) and os.path.isfile(bl3_j):
            try:
                with open(bl3_p, 'r', encoding='utf-8') as f:
                    gs_src = f.read()
                with open(bl3_j, 'r', encoding='utf-8') as f:
                    reads = json.load(f)['geometry']['capture_reads']
                msl = dmsh_mesh.compose(vs_src, gs_src, reads)
                msl = dmsh_rewrite.raw_cache_by_value(dmsh_rewrite.raw_noinline(msl, 'ms'))
                _write_metal(os.path.join(out_b_dir, f'{vk}_{gk}_m3.metal'), msl)
            except (ValueError, KeyError, OSError):
                pass
            continue
        gv_p = os.path.join(out_b_dir, gk + '_bgv.metal')
        if not os.path.isfile(gv_p):
            continue
        with open(gv_p, 'r', encoding='utf-8') as f:
            gv_src = f.read()
        for t in (0, 1, 3):
            ag_p = os.path.join(out_b_dir, f'{gk}_bg{t}.metal')
            aj_p = os.path.join(out_b_dir, f'{gk}_bg{t}.json')
            if not (os.path.isfile(ag_p) and os.path.isfile(aj_p)):
                continue
            try:
                with open(ag_p, 'r', encoding='utf-8') as f:
                    ag_src = f.read()
                with open(aj_p, 'r', encoding='utf-8') as f:
                    geo = dict(json.load(f)['geometry'], input_topology=t)
                msl = dmsh_mesh.compose_amplifying(vs_src, ag_src, gv_src, geo)
                msl = dmsh_rewrite.raw_cache_by_value(dmsh_rewrite.raw_noinline(msl, 'ms'))
                _write_metal(os.path.join(out_b_dir, f'{vk}_{gk}_ma{t}.metal'), msl)
            except (ValueError, KeyError, OSError):
                pass


def _build_pc_pairs(pairs: set[tuple[str, str]], out_b_dir: str) -> None:
    for vk, fk in sorted(pairs):
        vs_p = os.path.join(out_b_dir, vk + '_b.metal')
        fs_p = os.path.join(out_b_dir, fk + '_b.metal')
        if not (os.path.isfile(vs_p) and os.path.isfile(fs_p)):
            continue
        try:
            with open(vs_p, 'r', encoding='utf-8') as f:
                vs_src = f.read()
            with open(fs_p, 'r', encoding='utf-8') as f:
                fs_src = f.read()
            msl, _ = dmsh_pcomp.compose(vs_src, fs_src)
            _write_metal(os.path.join(out_b_dir, f'{vk}_{fk}_pc.metal'), msl)
        except (ValueError, KeyError, OSError):
            pass


def _write_analysis_tables(
    out_b_dir: str,
    dm_dir: str,
    chain: str,
    inputs_digest: str,
    precomputed: tuple[dict[str, bool], dict[str, str]] | None = None,
) -> None:
    """Write dm/c1_full.tsv and dm/cb_extent.tsv in-process (zero multiprocessing/subprocess).
    Reuses per-shader analysis computed in-memory during _finish_shader when available."""
    head = f'# chain b-{chain} inputs {inputs_digest}'
    names = sorted(os.listdir(out_b_dir))
    pre_c1 = precomputed[0] if precomputed is not None else {}
    pre_cb = precomputed[1] if precomputed is not None else {}

    c1_keys: list[str] = []
    for name in names:
        if not _C1_METAL_RE.fullmatch(name):
            continue
        key = name[:-len('_b.metal')] if name.endswith('_b.metal') else name[:-len('.metal')]
        if name in pre_c1:
            if pre_c1[name]:
                c1_keys.append(key)
            continue
        with open(os.path.join(out_b_dir, name), 'rb') as f:
            metal_bytes = f.read()
        refl_path = os.path.join(out_b_dir, key + '_b.json')
        refl_bytes = None
        if os.path.isfile(refl_path):
            with open(refl_path, 'rb') as f:
                refl_bytes = f.read()
        if c1_guard.unproven_in(c1_guard.text_of(metal_bytes), refl_bytes):
            c1_keys.append(key)

    cb_rows: list[str] = []
    for name in names:
        if not name.endswith('_b.json') or len(name) != 16 + len('_b.json'):
            continue
        if name in pre_cb:
            toks = pre_cb[name]
            if toks:
                cb_rows.append(name[:-len('_b.json')] + '\t' + toks)
            continue
        refl_path = os.path.join(out_b_dir, name)
        metal_path = os.path.join(out_b_dir, name[:-len('.json')] + '.metal')
        with open(refl_path, 'rb') as f:
            refl_bytes = f.read()
        metal_bytes = None
        if os.path.isfile(metal_path):
            with open(metal_path, 'rb') as f:
                metal_bytes = f.read()
        toks = cb_extent.tokens(refl_bytes, metal_bytes)
        if toks:
            cb_rows.append(name[:-len('_b.json')] + '\t' + toks)

    os.makedirs(dm_dir, exist_ok=True)
    _write_text(os.path.join(dm_dir, 'c1_full.tsv'), head + '\n' + ''.join(k + '\n' for k in c1_keys))
    _write_text(
        os.path.join(dm_dir, 'cb_extent.tsv'),
        head + '\n'
        + '# shader key, then reg:bytes for each uniform slot whose reads stay inside its first bytes, and s<reg> for each storage slot it never writes (cb_extent.py)\n'
        + ''.join(r + '\n' for r in cb_rows),
    )


def build_from_job_zip(
    shader_job_zip: str,
    game_dir: str,
    chain_version: str = '',
) -> dict:
    """Translate all Switch shaders in `shader_job_zip` into `<game_dir>/msl/b-<V>.img`
    (`DMROMFS1`, uncompressed, 16-byte aligned) and `<game_dir>/dm/{c1_full,cb_extent}.tsv`.

    Returns {'ok': int, 'failed': int, 'total': int, 'chain': str, 'msl_img': str}.
    """
    native = _get_native()
    chain = (chain_version or '').strip()
    if not chain:
        try:
            chain = (native.chain_version() or '').strip()
        except Exception:
            chain = ''
    if not chain:
        chain = _read_chain_header()
    if not chain:
        raise RuntimeError('Unable to determine DMSH_CHAIN version')

    game_dir_abs = os.path.abspath(game_dir)
    os.makedirs(game_dir_abs, exist_ok=True)
    work_dir = os.path.join(game_dir_abs, f'.shader_work_{os.getpid()}')
    if os.path.exists(work_dir):
        shutil.rmtree(work_dir, ignore_errors=True)
    os.makedirs(work_dir, exist_ok=True)

    packs: dict[str, tuple[int, dict[str, tuple[int, int]]]] = {}
    try:
        native.progress('Unpacking shader job...', 0, 1)
        job_dir = os.path.join(work_dir, 'job')
        _safe_extract_zip(shader_job_zip, job_dir)

        meta_path = os.path.join(job_dir, 'job_meta.json')
        tid = ''
        if os.path.isfile(meta_path):
            with open(meta_path, 'r', encoding='utf-8') as f:
                tid = str(json.load(f).get('title_id') or '').strip()
        prof_root = os.path.join(job_dir, 'profile')
        if not tid and os.path.isdir(prof_root):
            subdirs = sorted(d for d in os.listdir(prof_root) if os.path.isdir(os.path.join(prof_root, d)))
            if subdirs:
                tid = subdirs[0]
        if not tid:
            raise ValueError('shader_job.zip missing title_id in job_meta.json and profile/')
        profile_dir = os.path.join(prof_root, tid)
        raw_dir = os.path.join(job_dir, 'raw_shaders')

        game_rows = _parse_game_tsv(os.path.join(profile_dir, 'game.tsv'))
        depth_mode = next((v[0] for k, v in game_rows if k == 'depth_mode' and v and v[0] in ('gl', 'zero')), 'gl')
        inputs_digest = _profile_inputs_digest(profile_dir, game_rows)

        map_path = os.path.join(profile_dir, 'shader_map.tsv')
        loc: dict[str, tuple[str, int]] = {}
        pc_of: dict[str, str] = {}
        if os.path.isfile(map_path):
            with open(map_path, 'r', encoding='utf-8') as f:
                for ln in f:
                    if not ln.strip() or ln.startswith('#'):
                        continue
                    c = ln.rstrip('\n').split('\t')
                    if len(c) > 4 and c[0].endswith('.bin'):
                        pc_of.setdefault(c[3], c[4])
                        loc.setdefault(c[3], (c[0], int(c[1])))
        conflicts_path = map_path + '.conflicts.tsv'
        if os.path.isfile(conflicts_path):
            with open(conflicts_path, 'r', encoding='utf-8') as f:
                for ln in f:
                    if not ln.strip() or ln.startswith(('#', 'dm_')):
                        continue
                    c = ln.rstrip('\n').split('\t')
                    if len(c) > 1 and c[0] in pc_of:
                        pc_of[c[0]] = c[1]

        facts = _load_facts(os.path.join(profile_dir, 'shader_facts.tsv'))
        pairs = _load_pairs(profile_dir, raw_dir)
        bf_want = _load_key_set(os.path.join(profile_dir, 'bf_want.tsv'), first_col=False)
        dual_want = _load_key_set(os.path.join(profile_dir, 'dual_want.tsv'), first_col=True)
        mesh_pairs = (
            _table_pairs(os.path.join(profile_dir, 'pso_manifest.tsv'), 'G')
            | _table_pairs(os.path.join(profile_dir, 'geo_mesh.tsv'))
        )
        pc_pairs = (
            _table_pairs(os.path.join(profile_dir, 'pso_manifest.tsv'), 'K')
            | _table_pairs(os.path.join(profile_dir, 'pass_compute.tsv'))
        )

        packs_lock = threading.Lock()
        ctx_lock = threading.Lock()
        xlate_lock = threading.Lock()
        analysis_acc: tuple[dict[str, bool], dict[str, str]] = ({}, {})

        def rec_of(key: str) -> tuple[str, bytes]:
            pkg_name = loc[key][0]
            with packs_lock:
                entry = packs.get(pkg_name)
                if entry is None:
                    entry = _record_index(os.path.join(raw_dir, pkg_name))
                    packs[pkg_name] = entry
                fd, recs = entry
                if key not in recs:
                    raise KeyError(f'{pkg_name} holds no record for shader {key}')
                o, e = recs[key]
                if not hasattr(os, 'pread'):
                    return pkg_name, _pread_all(fd, e - o, o)
            return pkg_name, _pread_all(fd, e - o, o)

        out_b_dir = os.path.join(work_dir, f'b-{chain}')
        os.makedirs(out_b_dir, exist_ok=True)

        ctx = {
            'native': native,
            'chain': chain,
            'out_b_dir': out_b_dir,
            'loc': loc,
            'pc_of': pc_of,
            'pairs': pairs,
            'bf_want': bf_want,
            'dual_want': dual_want,
            'rec_of': rec_of,
            'sconst_mode': _storage_constant_mode(),
            'lock': ctx_lock,
            'xlate_lock': xlate_lock,
            'analysis': analysis_acc,
        }

        keys = sorted(loc)
        total = len(keys)
        phase1 = [k for k in keys if k not in pairs]
        phase2 = [k for k in keys if k in pairs]
        batches = (
            [phase1[i:i + BATCH_SIZE] for i in range(0, len(phase1), BATCH_SIZE)]
            + [phase2[i:i + BATCH_SIZE] for i in range(0, len(phase2), BATCH_SIZE)]
        )

        ok_count = 0
        failed_count = 0
        done = 0
        native.progress('Translating Switch shaders...', 0, total)
        finish_workers = min(4, os.cpu_count() or 2)

        def _run_finish(k: str, wb_dir: str, job: dict, c1_bytes: bytes) -> bool:
            try:
                st, _, _ = _finish_shader(k, wb_dir, job, c1_bytes, ctx)
                return st == 'ok'
            except (Exception, SystemExit):
                return False

        with concurrent.futures.ThreadPoolExecutor(max_workers=finish_workers) as pool:
            for bi, batch in enumerate(batches):
                wb = os.path.join(work_dir, f'batch_{bi}')
                os.makedirs(wb, exist_ok=True)
                try:
                    batch_jobs: dict[str, dict] = {}
                    batch_c1s: dict[str, bytes] = {}
                    job_errors: dict[str, str] = {}
                    for k in batch:
                        try:
                            pkg_name, rec = rec_of(k)
                            batch_jobs[k], batch_c1s[k] = _job_for(k, pkg_name, rec, wb, facts)
                        except (Exception, SystemExit) as e:
                            job_errors[k] = str(e)[:160]

                    xerr: dict[str, str] = {}
                    if batch_jobs:
                        jp = os.path.join(wb, f'jobs_{bi}.json')
                        _atomic_json(jp, [batch_jobs[k] for k in batch if k in batch_jobs])
                        _, stderr = native.xlate_batch(jp, wb)
                        for ln in (stderr or '').splitlines():
                            m = re.match(r'\[RED\] (\w+): (.*)', ln)
                            if m:
                                xerr[m.group(1)] = m.group(2)[:160]

                    ready = [
                        k for k in batch
                        if k not in job_errors and k not in xerr and os.path.isfile(os.path.join(wb, k + '.spv'))
                    ]
                    failed_count += len(batch) - len(ready)
                    done += len(batch) - len(ready)
                    if ready:
                        if finish_workers > 1 and len(ready) > 1:
                            futs = [pool.submit(_run_finish, k, wb, batch_jobs[k], batch_c1s[k]) for k in ready]
                            for fut in concurrent.futures.as_completed(futs):
                                if fut.result():
                                    ok_count += 1
                                else:
                                    failed_count += 1
                                done += 1
                                native.progress('Translating Switch shaders...', done, total)
                        else:
                            for k in ready:
                                if _run_finish(k, wb, batch_jobs[k], batch_c1s[k]):
                                    ok_count += 1
                                else:
                                    failed_count += 1
                                done += 1
                                native.progress('Translating Switch shaders...', done, total)
                    elif len(batch) > len(ready):
                        native.progress('Translating Switch shaders...', done, total)
                finally:
                    shutil.rmtree(wb, ignore_errors=True)

        if mesh_pairs:
            native.progress('Composing mesh shaders...', 0, len(mesh_pairs))
            _build_mesh_pairs(mesh_pairs, out_b_dir)
            native.progress('Composing mesh shaders...', len(mesh_pairs), len(mesh_pairs))

        if pc_pairs:
            native.progress('Composing pass-as-compute shaders...', 0, len(pc_pairs))
            _build_pc_pairs(pc_pairs, out_b_dir)
            native.progress('Composing pass-as-compute shaders...', len(pc_pairs), len(pc_pairs))

        _write_stamp(out_b_dir, tid, inputs_digest)

        native.progress('Analyzing constant buffers...', 0, 2)
        dm_dir = os.path.join(game_dir_abs, 'dm')
        _write_analysis_tables(out_b_dir, dm_dir, chain, inputs_digest, precomputed=analysis_acc)
        native.progress('Analyzing constant buffers...', 2, 2)

        msl_dir = os.path.join(game_dir_abs, 'msl')
        img_path = os.path.join(msl_dir, f'b-{chain}.img')
        # [HOST-1] If every shader failed (total > 0 and ok_count == 0), preserve any existing library instead of clobbering it.
        if total > 0 and ok_count == 0:
            return {
                'ok': ok_count,
                'failed': failed_count,
                'total': total,
                'chain': chain,
                'depth_mode': depth_mode,
                'msl_img': img_path if os.path.isfile(img_path) else '',
            }

        os.makedirs(msl_dir, exist_ok=True)
        files = {
            n: os.path.join(out_b_dir, n)
            for n in sorted(os.listdir(out_b_dir))
            if not n.startswith('.') and '.tmp' not in n and os.path.isfile(os.path.join(out_b_dir, n))
        }
        shader_lib.write(
            files,
            img_path,
            compress=False,
            on_progress=lambda d, tot, _sz: native.progress('Packing shader archive...', d, tot),
        )
        # Remove any stale loose b-<V>/ folder beside the packed image
        loose_b_dir = os.path.join(msl_dir, f'b-{chain}')
        if os.path.isdir(loose_b_dir):
            shutil.rmtree(loose_b_dir, ignore_errors=True)

        return {
            'ok': ok_count,
            'failed': failed_count,
            'total': total,
            'chain': chain,
            'depth_mode': depth_mode,
            'msl_img': img_path,
        }
    finally:
        for fd, _ in packs.values():
            try:
                os.close(fd)
            except OSError:
                pass
        shutil.rmtree(work_dir, ignore_errors=True)
