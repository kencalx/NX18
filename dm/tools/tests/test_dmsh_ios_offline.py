#!/usr/bin/env python3
"""End-to-end tests for dm/gfx/tools/dmsh_ios_offline.py using the macOS native dylibs
(libdmsh_xlate_macos.dylib + libspirv_cross_macos.dylib) and Metal 4 runtime compilation
via [MTLDevice newLibraryWithSource:options:error:] (MTLLanguageVersion4_1,
MTLMathModeRelaxed, preserveInvariance=YES, NO -fwrapv).
"""
from __future__ import annotations

import ast
import ctypes
import json
import os
from pathlib import Path
import re
import struct
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[3]
GFX_TOOLS = ROOT / 'dm/gfx/tools'
DM_TOOLS = ROOT / 'dm/tools'
for _p in (str(GFX_TOOLS), str(DM_TOOLS)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import dmsh_chain  # noqa: E402
import dmsh_ios_offline  # noqa: E402
import romfs  # noqa: E402

XLATE_DYLIB = Path('/Volumes/LaCie/tools/dmsh-xlate-ios/macosx/libdmsh_xlate_macos.dylib')
SPVC_DYLIB = Path('/Volumes/LaCie/tools/spirv-cross-ios/macosx/libspirv_cross_macos.dylib')

# ---- Minimal Maxwell (SM50) SASS assembler for authentic test shaders ----

_SCHED = 0x001FC000FC0007E0
_NOP = 0x50B0000000070F00
_PT = 7
_RZ = 255


def _mx_exit() -> int:
    return (0xE30 << 52) | (_PT << 16) | 0xF


def _mx_ldc(rd: int, ra: int, slot: int, off: int, size: int = 4) -> int:
    # LDC (LsSize2: 4=B32, 5=B64)
    return (
        (0xEF90 << 48)
        | ((size & 7) << 48)
        | ((slot & 0x1F) << 36)
        | ((off & 0xFFFF) << 20)
        | (_PT << 16)
        | ((ra & 0xFF) << 8)
        | (rd & 0xFF)
    )


def _mx_stg_e(ra: int, rb: int, imm24: int = 0, size: int = 4) -> int:
    # STG.E [Ra + imm24], Rb  (InstStg: Dest=data reg, SrcA=addr reg, E=bit 45)
    return (
        (0xEED8 << 48)
        | ((size & 7) << 48)
        | (1 << 45)
        | ((imm24 & 0xFFFFFF) << 20)
        | (_PT << 16)
        | ((ra & 0xFF) << 8)
        | (rb & 0xFF)
    )


def _mx_iadd_i(rd: int, ra: int, imm20: int) -> int:
    # IADD Rd, Ra, imm20 (signed 20-bit immediate)
    u = imm20 & 0xFFFFF
    return (
        (0x3810 << 48)
        | (((u >> 19) & 1) << 56)
        | ((u & 0x7FFFF) << 20)
        | (_PT << 16)
        | ((ra & 0xFF) << 8)
        | (rd & 0xFF)
    )


def _mx_fadd_r(rd: int, ra: int, rb: int) -> int:
    return (
        (0x5C58 << 48)
        | ((rb & 0xFF) << 20)
        | (_PT << 16)
        | ((ra & 0xFF) << 8)
        | (rd & 0xFF)
    )


def _mx_ald(rd: int, attr_off: int, al_size: int = 3) -> int:
    # ALD.{32,64,96,128} Rd, a[attr_off] (al_size 3 = 128-bit vec4)
    return (
        (0xEFD8 << 48)
        | ((al_size & 3) << 47)
        | (_RZ << 39)
        | ((attr_off & 0x7FF) << 20)
        | (_PT << 16)
        | (_RZ << 8)
        | (rd & 0xFF)
    )


def _mx_ast(src_b: int, attr_off: int, al_size: int = 3) -> int:
    # AST.{32,64,96,128} a[attr_off], src_b
    return (
        (0xEFF0 << 48)
        | ((al_size & 3) << 47)
        | (_RZ << 39)
        | ((attr_off & 0x7FF) << 20)
        | (_PT << 16)
        | (_RZ << 8)
        | (src_b & 0xFF)
    )


def _mx_ipa(rd: int, attr_off: int) -> int:
    # IPA Rd, a[attr_off], RZ
    return (
        (0xE0 << 56)
        | (_RZ << 39)
        | ((attr_off & 0x3FF) << 28)
        | (_RZ << 20)
        | (_PT << 16)
        | (_RZ << 8)
        | (rd & 0xFF)
    )


def _pack_maxwell_ops(ops: list[int]) -> bytes:
    out = bytearray()
    for i in range(0, len(ops), 3):
        chunk = ops[i:i + 3]
        while len(chunk) < 3:
            chunk.append(_NOP)
        out += struct.pack('<4Q', _SCHED, chunk[0], chunk[1], chunk[2])
    return bytes(out)


def _make_nvn1_ctl(code_len: int, c1_off: int, c1_len: int, is_cs: bool = False) -> bytes:
    ctl = bytearray(0x780)
    ctl[0:4] = bytes.fromhex('34127698')
    struct.pack_into('<2I', ctl, 0x700, c1_off, c1_off + c1_len)
    if is_cs:
        struct.pack_into('<3I', ctl, 0x748, 32, 1, 1)
    return bytes(ctl)


def _make_btcd_record(key_hex: str, code: bytes, ctl: bytes) -> bytes:
    hdr = bytearray(0x38)
    hdr[0:8] = b'BTCDBTCD'
    hdr[8:16] = bytes.fromhex(key_hex)
    struct.pack_into('<2I', hdr, 0x28, len(ctl), len(code))
    return bytes(hdr) + code + ctl


def _build_compute_record(key_hex: str) -> bytes:
    """Maxwell compute shader: reads c[3][0] (uniform slot 0), adds signed imm 0x7fff
    (exercising emit_wrap_ops signed wrapping arithmetic), stores result to compute SSBO 0
    at c[0][0x310]."""
    insts = _pack_maxwell_ops([
        _mx_ldc(2, _RZ, 0, 0x310, size=5),  # R2:R3 = c[0][0x310] (SSBO 0 address)
        _mx_ldc(4, _RZ, 3, 0x0, size=4),    # R4 = c[3][0x0] (uniform slot 0, word 0)
        _mx_iadd_i(5, 4, 0x7FFF),           # R5 = R4 + 0x7fff (signed integer wrap add)
        _mx_iadd_i(5, 5, 0x1234),           # R5 = R5 + 0x1234
        _mx_stg_e(2, 5, imm24=0, size=4),   # [R2] = R5
        _mx_exit(),
    ])
    code = bytes.fromhex('79563412') + bytes(0x100 - 4) + insts
    ctl = _make_nvn1_ctl(len(code), c1_off=len(code), c1_len=0, is_cs=True)
    return _make_btcd_record(key_hex, code, ctl)


def _build_vertex_record(key_hex: str) -> bytes:
    """Maxwell vertex shader: loads stage input attr 0 (locn0), adds uniform c[3][0].x,
    writes gl_Position (0x70) and output attr 0 (locn0 = 0x80). Does NOT write locn1
    so pairing with the pixel shader exercises vs_pad."""
    sph = [0] * 20
    # SPH type 1 (Vertex/Tess/Geom), stage 1 (VertexB)
    sph[0] = (1 << 0) | (1 << 10)
    # Generic input map bit for attr 0 (word 5..7) and output map (word 13..15)
    sph[5] = 0xF0000000  # generic input 0 xyzw
    sph[13] = 0xF0000000  # generic output 0 xyzw
    insts = _pack_maxwell_ops([
        _mx_ald(0, 0x80, al_size=3),        # R0..R3 = in attr 0 (locn0)
        _mx_ldc(4, _RZ, 3, 0x0, size=4),    # R4 = c[3][0]
        _mx_fadd_r(0, 0, 4),                # R0 = R0 + R4
        _mx_ast(0, 0x70, al_size=3),        # gl_Position = R0..R3
        _mx_ast(0, 0x80, al_size=3),        # out attr 0 (locn0) = R0..R3
        _mx_exit(),
    ])
    hdr = bytes.fromhex('78563412') + bytes(0x30 - 4)
    c1 = struct.pack('<4f', 1.0, 2.0, 3.0, 4.0)
    code_body = hdr + struct.pack('<20I', *sph) + insts
    c1_off = len(code_body)
    code = code_body + c1
    ctl = _make_nvn1_ctl(len(code), c1_off=c1_off, c1_len=len(c1))
    return _make_btcd_record(key_hex, code, ctl)


def _build_pixel_record(key_hex: str) -> bytes:
    """Maxwell pixel shader: interpolates locn0 (0x80) and locn1 (0x90) and outputs
    colour 0 RGBA (OmapTargets = 0xF). Exercises _bx.metal (alpha + logic + main0_u)
    and vertex padding for locn1."""
    sph = [0] * 20
    # SPH type 2 (Fragment), stage 5 (Fragment)
    sph[0] = (2 << 0) | (5 << 10)
    # ImapTypes: attr 0 (bits 0..7 of word 6) and attr 1 (bits 8..15 of word 6) = Perspective (2) per xyzw => 0xAA
    sph[6] = 0x0000AAAA
    sph[18] = 0x0000000F  # OmapTargets: colour 0 RGBA
    insts = _pack_maxwell_ops([
        _mx_ipa(0, 0x80), _mx_ipa(1, 0x84), _mx_ipa(2, 0x88),
        _mx_ipa(3, 0x8C), _mx_ipa(4, 0x90), _mx_fadd_r(0, 0, 4),
        _mx_exit(),
    ])
    hdr = bytes.fromhex('78563412') + bytes(0x30 - 4)
    code = hdr + struct.pack('<20I', *sph) + insts
    ctl = _make_nvn1_ctl(len(code), c1_off=len(code), c1_len=0)
    return _make_btcd_record(key_hex, code, ctl)


# ---- Direct Metal 4 [MTLDevice newLibraryWithSource:options:error:] compiler ----

class _Metal4Compiler:
    """Compiles MSL source via Metal.framework using exact nvn_mtl.m runtime options:
    MTLLanguageVersion4_1 (0x40001), MTLMathModeRelaxed (1), preserveInvariance=YES,
    optimizationLevel=Default (0), NO -fwrapv."""

    MTLLanguageVersion4_1 = (4 << 16) + 1
    MTLMathModeRelaxed = 1
    MTLLibraryOptimizationLevelDefault = 0

    def __init__(self):
        self._metal = ctypes.CDLL('/System/Library/Frameworks/Metal.framework/Metal')
        self._foundation = ctypes.CDLL('/System/Library/Frameworks/Foundation.framework/Foundation')
        self._objc = ctypes.CDLL('/usr/lib/libobjc.A.dylib')

        self._objc.objc_getClass.argtypes = [ctypes.c_char_p]
        self._objc.objc_getClass.restype = ctypes.c_void_p
        self._objc.sel_registerName.argtypes = [ctypes.c_char_p]
        self._objc.sel_registerName.restype = ctypes.c_void_p

        self._metal.MTLCreateSystemDefaultDevice.argtypes = []
        self._metal.MTLCreateSystemDefaultDevice.restype = ctypes.c_void_p
        self._dev = self._metal.MTLCreateSystemDefaultDevice()
        if not self._dev:
            raise RuntimeError('MTLCreateSystemDefaultDevice() returned NULL')

        self._msg0 = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(
            ('objc_msgSend', self._objc)
        )
        self._msg_str = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p)(
            ('objc_msgSend', self._objc)
        )
        self._msg_cstr = ctypes.CFUNCTYPE(ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p)(
            ('objc_msgSend', self._objc)
        )
        self._msg_set_u64 = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint64)(
            ('objc_msgSend', self._objc)
        )
        self._msg_set_i64 = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int64)(
            ('objc_msgSend', self._objc)
        )
        self._msg_set_bool = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool)(
            ('objc_msgSend', self._objc)
        )
        self._msg_new_lib = ctypes.CFUNCTYPE(
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_void_p),
        )(('objc_msgSend', self._objc))
        self._msg_release = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p)(
            ('objc_msgSend', self._objc)
        )

        self._cls_opts = self._objc.objc_getClass(b'MTLCompileOptions')
        self._cls_nsstr = self._objc.objc_getClass(b'NSString')
        self._sel_new = self._objc.sel_registerName(b'new')
        self._sel_release = self._objc.sel_registerName(b'release')
        self._sel_set_lang = self._objc.sel_registerName(b'setLanguageVersion:')
        self._sel_set_math = self._objc.sel_registerName(b'setMathMode:')
        self._sel_set_inv = self._objc.sel_registerName(b'setPreserveInvariance:')
        self._sel_set_opt = self._objc.sel_registerName(b'setOptimizationLevel:')
        self._sel_str_utf8 = self._objc.sel_registerName(b'stringWithUTF8String:')
        self._sel_new_lib = self._objc.sel_registerName(b'newLibraryWithSource:options:error:')
        self._sel_loc_desc = self._objc.sel_registerName(b'localizedDescription')
        self._sel_utf8 = self._objc.sel_registerName(b'UTF8String')

        self._opts = self._msg0(self._cls_opts, self._sel_new)
        self._msg_set_u64(self._opts, self._sel_set_lang, self.MTLLanguageVersion4_1)
        self._msg_set_i64(self._opts, self._sel_set_math, self.MTLMathModeRelaxed)
        self._msg_set_bool(self._opts, self._sel_set_inv, True)
        self._msg_set_i64(self._opts, self._sel_set_opt, self.MTLLibraryOptimizationLevelDefault)

    def compile(self, msl_source: str) -> tuple[bool, str]:
        ns_src = self._msg_str(self._cls_nsstr, self._sel_str_utf8, msl_source.encode('utf-8'))
        err = ctypes.c_void_p(0)
        lib = self._msg_new_lib(self._dev, self._sel_new_lib, ns_src, self._opts, ctypes.byref(err))
        if lib:
            self._msg_release(lib, self._sel_release)
            return True, ''
        msg = 'unknown Metal compilation error'
        if err.value:
            desc = self._msg0(err.value, self._sel_loc_desc)
            if desc:
                raw = self._msg_cstr(desc, self._sel_utf8)
                if raw:
                    msg = raw.decode('utf-8', errors='replace')
        return False, msg


class DmshIosOfflineStaticChecks(unittest.TestCase):
    def test_zero_subprocess_fork_multiprocessing_or_toplevel_ctypes(self):
        src = (GFX_TOOLS / 'dmsh_ios_offline.py').read_text(encoding='utf-8')
        tree = ast.parse(src)
        top_imports = set()
        all_imports = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for a in node.names:
                    all_imports.add(a.name.split('.')[0])
            elif isinstance(node, ast.ImportFrom) and node.module:
                all_imports.add(node.module.split('.')[0])
        for node in tree.body:
            if isinstance(node, ast.Import):
                for a in node.names:
                    top_imports.add(a.name.split('.')[0])
            elif isinstance(node, ast.ImportFrom) and node.module:
                top_imports.add(node.module.split('.')[0])
        self.assertNotIn('subprocess', all_imports)
        self.assertNotIn('multiprocessing', all_imports)
        self.assertNotIn('ctypes', top_imports)
        self.assertNotIn('dmsh_chain', all_imports)
        self.assertNotIn('dmsh_facts', all_imports)
        self.assertNotIn('os.fork', src)

    def test_inputs_digest_matches_dmsh_chain(self):
        # Verify our standalone _profile_inputs_digest matches dmsh_chain.inputs(g)
        sys.path.insert(0, str(ROOT / 'dm/games'))
        import game as game_mod
        g = game_mod.load('010015100B514000')
        expected = dmsh_chain.inputs(g)
        got = dmsh_ios_offline._profile_inputs_digest(
            str(g.dir),
            dmsh_ios_offline._parse_game_tsv(str(g.dir / 'game.tsv')),
        )
        self.assertEqual(got, expected)

    def test_staged_ios_bundle_layout_imports(self):
        """Verify OfflineShaders/dmsh_py/ imports cleanly outside the repo tree with
        dmsh_abi.h either at ../nvn/dmsh_abi.h (canonical) or beside dmsh_abi.py."""
        import importlib
        import shutil

        py_files = [
            'dmsh_ios_offline.py', 'dmsh_abi.py', 'dmsh_alpha.py', 'dmsh_ampere.py',
            'dmsh_atomic.py', 'dmsh_entry.py', 'dmsh_fetch.py', 'dmsh_geometry.py',
            'dmsh_logic.py', 'dmsh_mesh.py', 'dmsh_meshstage.py', 'dmsh_metalwa.py',
            'dmsh_pcomp.py', 'dmsh_pull.py', 'dmsh_pull.metal', 'dmsh_reflect.py',
            'dmsh_rewrite.py', 'dmsh_side.py', 'dmsh_vin.py', 'dmsh_wide.py',
            'c1_guard.py', 'cb_extent.py',
        ]
        tool_files = ['romfs.py', 'shader_lib.py']
        drop_mods = {
            os.path.splitext(fn)[0] for fn in py_files + tool_files if fn.endswith('.py')
        }

        for abi_mode in ('parent_nvn', 'colocated'):
            with self.subTest(abi_mode=abi_mode), tempfile.TemporaryDirectory(prefix='nx18-bundle-') as td:
                bundle = Path(td) / 'OfflineShaders'
                dmsh_py = bundle / 'dmsh_py'
                dmsh_py.mkdir(parents=True)
                for fn in py_files:
                    shutil.copy2(GFX_TOOLS / fn, dmsh_py / fn)
                for fn in tool_files:
                    shutil.copy2(DM_TOOLS / fn, dmsh_py / fn)
                if abi_mode == 'parent_nvn':
                    nvn_dir = bundle / 'nvn'
                    nvn_dir.mkdir(parents=True)
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_abi.h', nvn_dir / 'dmsh_abi.h')
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_chain.h', nvn_dir / 'dmsh_chain.h')
                else:
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_abi.h', dmsh_py / 'dmsh_abi.h')
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_chain.h', dmsh_py / 'dmsh_chain.h')

                saved_path = list(sys.path)
                saved_mods = {k: sys.modules.pop(k) for k in list(sys.modules) if k in drop_mods}
                try:
                    sys.path = [str(dmsh_py)] + [
                        p for p in saved_path
                        if str(ROOT) not in os.path.abspath(p or '.')
                    ]
                    mod = importlib.import_module('dmsh_ios_offline')
                    assert mod.__file__ is not None
                    self.assertEqual(Path(mod.__file__).resolve(), (dmsh_py / 'dmsh_ios_offline.py').resolve())
                    self.assertEqual(mod.abi.KIND_CBUF, 'cbuf')
                    self.assertIn('dm_fetch', mod.dmsh_pull.FETCH)
                    m = re.search(r'#define\s+DMSH_CHAIN\s+"([^"]+)"', (ROOT / 'dm/gfx/nvn/dmsh_chain.h').read_text(encoding='utf-8'))
                    self.assertIsNotNone(m)
                    assert m is not None
                    self.assertEqual(mod._read_chain_header(), m.group(1))
                finally:
                    for k in list(sys.modules):
                        if k in drop_mods:
                            sys.modules.pop(k, None)
                    sys.modules.update(saved_mods)
                    sys.path[:] = saved_path

    def test_staged_bundle_imports_under_c_ascii_locale(self):
        """Regression test: OfflineShaders/dmsh_py must import cleanly under C/US-ASCII
        locale with both -X utf8=0 and -X utf8=1 (iOS embedded CPython default)."""
        import shutil
        import subprocess

        py_files = [
            'dmsh_ios_offline.py', 'dmsh_abi.py', 'dmsh_alpha.py', 'dmsh_ampere.py',
            'dmsh_atomic.py', 'dmsh_entry.py', 'dmsh_fetch.py', 'dmsh_geometry.py',
            'dmsh_logic.py', 'dmsh_mesh.py', 'dmsh_meshstage.py', 'dmsh_metalwa.py',
            'dmsh_pcomp.py', 'dmsh_pull.py', 'dmsh_pull.metal', 'dmsh_reflect.py',
            'dmsh_rewrite.py', 'dmsh_side.py', 'dmsh_vin.py', 'dmsh_wide.py',
            'c1_guard.py', 'cb_extent.py',
        ]
        tool_files = ['romfs.py', 'shader_lib.py']
        env = dict(os.environ, LC_ALL='C', LANG='C')

        for abi_mode in ('parent_nvn', 'colocated'):
            with tempfile.TemporaryDirectory(prefix='nx18-c-locale-') as td:
                bundle = Path(td) / 'OfflineShaders'
                dmsh_py = bundle / 'dmsh_py'
                dmsh_py.mkdir(parents=True)
                for fn in py_files:
                    shutil.copy2(GFX_TOOLS / fn, dmsh_py / fn)
                for fn in tool_files:
                    shutil.copy2(DM_TOOLS / fn, dmsh_py / fn)
                if abi_mode == 'parent_nvn':
                    nvn_dir = bundle / 'nvn'
                    nvn_dir.mkdir(parents=True)
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_abi.h', nvn_dir / 'dmsh_abi.h')
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_chain.h', nvn_dir / 'dmsh_chain.h')
                else:
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_abi.h', dmsh_py / 'dmsh_abi.h')
                    shutil.copy2(ROOT / 'dm/gfx/nvn/dmsh_chain.h', dmsh_py / 'dmsh_chain.h')

                for utf8_flag in ('utf8=0', 'utf8=1'):
                    with self.subTest(abi_mode=abi_mode, utf8_flag=utf8_flag):
                        code = (
                            f"import sys; sys.path.insert(0, {str(dmsh_py)!r}); "
                            "import dmsh_ios_offline as m; "
                            "assert m.abi.KIND_CBUF == 'cbuf', m.abi.KIND_CBUF"
                        )
                        proc = subprocess.run(
                            [sys.executable, '-I', '-X', utf8_flag, '-c', code],
                            env=env,
                            capture_output=True,
                            text=True,
                        )
                        self.assertEqual(
                            proc.returncode,
                            0,
                            f'import failed ({abi_mode}, {utf8_flag}):\nstdout: {proc.stdout}\nstderr: {proc.stderr}',
                        )


@unittest.skipUnless(
    XLATE_DYLIB.is_file() and SPVC_DYLIB.is_file(),
    'macOS native dylibs missing under /Volumes/LaCie/tools/',
)
class DmshIosOfflineEndToEnd(unittest.TestCase):
    def test_build_from_job_zip_and_metal4_compile(self):
        tid = '0100DEADBEEF0000'
        cs_key = '1111111111111111'
        vs_key = '2222222222222222'
        ps_key = '3333333333333333'
        expected_chain = dmsh_chain.version()
        self.assertRegex(expected_chain, r'^[0-9a-f]{12}$')

        cs_rec = _build_compute_record(cs_key)
        vs_rec = _build_vertex_record(vs_key)
        ps_rec = _build_pixel_record(ps_key)

        game_tsv = (
            f'title_id\t{tid}\n'
            'name\tOfflineShaderTest\n'
            'nvn_test_key\t1\n'
        )
        shader_map = (
            'package\tindex\tstage\tdm_ctl_sha16\tsource\n'
            f'cs_test.bin\t0\tcompute\t{cs_key}\tcs_wrap_test\n'
            f'vs_test.bin\t0\tvertex\t{vs_key}\tvs_pair_test\n'
            f'ps_test.bin\t0\tpixel\t{ps_key}\tps_pair_test\n'
        )
        shader_facts = (
            f'{cs_key}\t{{"local":[32,1,1],"shared":0}}\n'
        )
        shader_pairs = f'{vs_key}\t{ps_key}\n'

        with tempfile.TemporaryDirectory(prefix='nx18-ios-offline-') as td:
            td_p = Path(td)
            job_zip = td_p / 'shader_job.zip'
            game_dir = td_p / 'game'

            with zipfile.ZipFile(job_zip, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
                zf.writestr('job_meta.json', json.dumps({'title_id': tid, 'name': 'OfflineShaderTest', 'is_switch2': False}))
                zf.writestr(f'profile/{tid}/game.tsv', game_tsv)
                zf.writestr(f'profile/{tid}/shader_map.tsv', shader_map)
                zf.writestr(f'profile/{tid}/shader_facts.tsv', shader_facts)
                zf.writestr(f'profile/{tid}/shader_pairs.tsv', shader_pairs)
                zf.writestr('raw_shaders/cs_test.bin', cs_rec)
                zf.writestr('raw_shaders/vs_test.bin', vs_rec)
                zf.writestr('raw_shaders/ps_test.bin', ps_rec)

            # Track progress calls via a thin proxy around _MacNativeBackend
            real_backend = dmsh_ios_offline._MacNativeBackend()
            progress_events: list[tuple[str, int, int]] = []

            class _TrackedNative:
                xlate_batch = staticmethod(real_backend.xlate_batch)
                spvc_msl = staticmethod(real_backend.spvc_msl)
                spvc_glsl450 = staticmethod(real_backend.spvc_glsl450)
                chain_version = staticmethod(real_backend.chain_version)

                @staticmethod
                def progress(stage: str, done: int, total: int) -> None:
                    progress_events.append((stage, done, total))

            sys.modules['_nx18_native'] = _TrackedNative  # type: ignore[assignment]
            try:
                result = dmsh_ios_offline.build_from_job_zip(str(job_zip), str(game_dir))
            finally:
                sys.modules.pop('_nx18_native', None)

            # 1. Return contract & cleanup
            self.assertEqual(result['ok'], 3, f'expected 3 shaders ok, got {result}')
            self.assertEqual(result['failed'], 0)
            self.assertEqual(result['total'], 3)
            self.assertEqual(result['chain'], expected_chain)
            img_path = Path(result['msl_img'])
            self.assertEqual(img_path, game_dir / 'msl' / f'b-{expected_chain}.img')
            self.assertTrue(img_path.is_file())
            self.assertFalse((game_dir / 'msl' / f'b-{expected_chain}').exists(), 'loose b-<V>/ must be removed')
            self.assertFalse(any(p.name.startswith('.shader_work_') for p in game_dir.iterdir()), 'work dir must be cleaned up')
            self.assertTrue(any(st == 'Translating Switch shaders...' and d == 3 and t == 3 for st, d, t in progress_events))

            # 2. Verify DMROMFS1 uncompressed, 16-byte aligned archive readable by romfs.Path
            with open(img_path, 'rb') as f:
                self.assertEqual(f.read(8), b'DMROMFS1')
            img = romfs.Image(str(img_path))
            self.assertEqual(img.version, 1)
            for name, idx in img.children(0):
                off, sz, _, _, typ, flags = img.entry(idx)
                self.assertEqual(typ, 1)
                self.assertEqual(flags, 0, f'{name} must be uncompressed in DMROMFS1')
                self.assertEqual(off % 16, 0, f'{name} offset {off} must be 16-byte aligned')

            root = romfs.Path(str(img_path))
            names = sorted(p.name for p in root.iterdir())
            for req in (
                'inputs.tsv',
                f'{cs_key}_b.metal', f'{cs_key}_b.json',
                f'{vs_key}_b.metal', f'{vs_key}_b.json', f'{vs_key}_bp.metal',
                f'{ps_key}_b.metal', f'{ps_key}_b.json', f'{ps_key}_bx.metal',
            ):
                self.assertIn(req, names, f'missing {req} in {names}')

            # 3. Verify inputs.tsv stamp + dm/c1_full.tsv + dm/cb_extent.tsv headers
            stamp_txt = (root / 'inputs.tsv').read_text(encoding='utf-8')
            stamp = dict(
                ln.split('\t', 1) for ln in stamp_txt.splitlines()
                if '\t' in ln and not ln.startswith('#')
            )
            self.assertEqual(stamp.get('game'), tid)
            digest = stamp.get('inputs', '')
            self.assertEqual(len(digest), 12)
            want_head = f'# chain b-{expected_chain} inputs {digest}'

            c1_path = game_dir / 'dm' / 'c1_full.tsv'
            cb_path = game_dir / 'dm' / 'cb_extent.tsv'
            self.assertTrue(c1_path.is_file())
            self.assertTrue(cb_path.is_file())
            self.assertEqual(c1_path.read_text(encoding='utf-8').splitlines()[0], want_head)
            cb_lines = cb_path.read_text(encoding='utf-8').splitlines()
            self.assertEqual(cb_lines[0], want_head)
            self.assertTrue(
                any(ln.startswith(cs_key + '\t') for ln in cb_lines),
                f'expected {cs_key} uniform/storage extent row in cb_extent.tsv:\n' + '\n'.join(cb_lines),
            )

            # 4. Verify reflection JSON fields & shader-specific transformations
            cs_json = json.loads((root / f'{cs_key}_b.json').read_text(encoding='utf-8'))
            self.assertEqual(cs_json['chain'], expected_chain)
            self.assertEqual(cs_json['route'], 'B')
            self.assertEqual(cs_json['entry'], 'main0')
            self.assertEqual(cs_json['stage'], 'cs')
            cs_kinds = {b['kind'] for b in cs_json['bindings']}
            self.assertIn('cbuf', cs_kinds)
            self.assertIn('sbuf', cs_kinds)
            cs_msl = (root / f'{cs_key}_b.metal').read_text(encoding='utf-8')
            self.assertIn('as_type<int>(', cs_msl, f'emit_wrap_ops=True must emit wrapping int ops:\n{cs_msl}')

            vs_json = json.loads((root / f'{vs_key}_b.json').read_text(encoding='utf-8'))
            self.assertEqual(vs_json['chain'], expected_chain)
            self.assertEqual(vs_json['entry'], 'main0')
            self.assertEqual(vs_json['entry_z'], 'main0_z')
            self.assertEqual(vs_json['vs_pad'], [1], f'paired PS reads locn1; VS must pad locn1: {vs_json}')
            self.assertIn('pull', vs_json)
            self.assertEqual(vs_json['pull']['entry'], 'main0')
            self.assertEqual(vs_json['pull']['slot'], 16)

            ps_json = json.loads((root / f'{ps_key}_b.json').read_text(encoding='utf-8'))
            self.assertEqual(ps_json['chain'], expected_chain)
            self.assertEqual(ps_json['entry'], 'main0')
            self.assertEqual(ps_json['raster'].get('omap'), 0xF)
            self.assertIn('alpha', ps_json)
            self.assertTrue(ps_json.get('entry_u_side'))

            # 5. Compile EVERY .metal file in b-<expected_chain>.img with Metal 4 runtime options (NO -fwrapv)
            compiler = _Metal4Compiler()
            metal_files = [n for n in names if n.endswith('.metal')]
            self.assertGreaterEqual(len(metal_files), 5)
            for mf in metal_files:
                src = (root / mf).read_text(encoding='utf-8')
                ok, err = compiler.compile(src)
                self.assertTrue(ok, f'Metal 4 newLibraryWithSource failed for {mf}: {err}\n--- MSL ---\n{src}')


class IosCanonicalAndPsoSeedTests(unittest.TestCase):
    def test_synthesize_provisional_profile_valid_for_game_load(self):
        import struct
        sys.path.insert(0, str(ROOT / 'dm/tools'))
        sys.path.insert(0, str(ROOT / 'dm/games'))
        import ios_canonical_pipeline as icp
        import game as game_mod

        cases = [
            ('0100AAA000000000', False, 0, 0x100000000, 0x10000000, 0xCD500000, 0, 0, 3),
            ('0100BBB000000000', False, 0x2000000, 0x208000000, 0x118000000, 0xCD500000, 0x2000000, 0, 3),
            ('0400CCC000000000', True, 0, 0x270000000, 0x10000000, 0x240000000, 0, 1, 8),
            ('0400DDD000000000', True, 0x4800000, 0x378000000, 0x118000000, 0x240000000, 0x4800000, 1, 8),
        ]
        with tempfile.TemporaryDirectory(prefix='nx18-prov-prof-') as td:
            root = Path(td)
            old_dir = os.environ.get('DM_GAMES_DIR')
            old_first = os.environ.get('DM_GAMES_FIRST')
            try:
                os.environ['DM_GAMES_DIR'] = str(root)
                os.environ['DM_GAMES_FIRST'] = '1'
                for tid, is_sw2, sys_res, exp_res, exp_alias, exp_pool, exp_sr, exp_rc, exp_up in cases:
                    exefs = root / f'exefs_{tid}'
                    exefs.mkdir(parents=True)
                    npdm = bytearray(0x20)
                    npdm[0:4] = b'META'
                    struct.pack_into('<I', npdm, 0x14, sys_res)
                    (exefs / 'main.npdm').write_bytes(npdm)
                    prof_dir = root / tid
                    icp._synthesize_provisional_profile(prof_dir, tid, f'Test {tid}', ['main', 'sdk'], is_sw2, exefs)
                    txt = (prof_dir / 'game.tsv').read_text(encoding='utf-8')
                    self.assertNotIn('depth_mode\tneg', txt)
                    g = game_mod.load(tid)
                    rd = game_mod.runtime_dict(g)
                    self.assertEqual(rd['mem_reserve'], exp_res)
                    self.assertEqual(rd['mem_alias'], exp_alias)
                    self.assertEqual(rd['app_pool'], exp_pool)
                    self.assertEqual(rd['sys_resource'], exp_sr)
                    self.assertEqual(rd['render_cond'], exp_rc)
                    self.assertEqual(rd['upload_slots'], exp_up)
            finally:
                if old_dir is None:
                    os.environ.pop('DM_GAMES_DIR', None)
                else:
                    os.environ['DM_GAMES_DIR'] = old_dir
                if old_first is None:
                    os.environ.pop('DM_GAMES_FIRST', None)
                else:
                    os.environ['DM_GAMES_FIRST'] = old_first

    def test_write_pso_seeds_dir_and_stage_full_pso_seed(self):
        import gzip
        sys.path.insert(0, str(ROOT / 'dm/tools'))
        import bundle_ios_profiles as bip
        import ios_canonical_pipeline as icp

        with tempfile.TemporaryDirectory(prefix='nx18-pso-seeds-') as td:
            seeds_dir = Path(td) / 'OfflineShaders' / 'pso_seeds'
            n = bip.write_pso_seeds_dir(seeds_dir)
            self.assertGreater(n, 0)
            botw_seed = seeds_dir / '04007EF00011E001.tsv.gz'
            self.assertTrue(botw_seed.is_file(), 'expected bundled BotW S2 prewarm seed')
            with gzip.open(botw_seed, 'rt', encoding='utf-8') as fh:
                rows = [ln for ln in fh if ln.startswith(('R\t', 'C\t', 'M\t'))]
            self.assertEqual(len(rows), 1351)

            # Verify _stage_full_pso_seed replaces a missing or G/K-only pso_manifest.tsv
            dm_dir = Path(td) / 'dm'
            dm_dir.mkdir(parents=True)
            dst = dm_dir / 'pso_manifest.tsv'
            dst.write_text('# header\nG\tdeadbeef\n', encoding='utf-8')
            staged = icp._stage_full_pso_seed('04007EF00011E001', dm_dir, str(Path(td) / 'OfflineShaders'))
            self.assertTrue(staged)
            staged_rows = [ln for ln in dst.read_text(encoding='utf-8').splitlines() if ln.startswith(('R\t', 'C\t', 'M\t'))]
            self.assertEqual(len(staged_rows), 1351)
            # Idempotent once prewarm rows are present
            self.assertFalse(icp._stage_full_pso_seed('04007EF00011E001', dm_dir, str(Path(td) / 'OfflineShaders')))

    def test_refresh_launcher_and_facts_registered_and_provisional(self):
        sys.path.insert(0, str(ROOT / 'dm/tools'))
        import bundle_ios_profiles as bip
        import ios_canonical_pipeline as icp

        with tempfile.TemporaryDirectory(prefix='nx18-launcher-heal-') as td:
            root = Path(td)
            offline_dir = root / 'OfflineShaders'
            offline_dir.mkdir(parents=True)
            bip.write_profiles_zip(offline_dir / 'profiles.zip')

            # 1. Registered title (BotW Switch 2) from profiles.zip
            reg_game = root / 'Games' / '04007EF00011E001'
            reg_dm = reg_game / 'dm'
            reg_dm.mkdir(parents=True)
            res_reg = icp.refresh_launcher_and_facts(
                '04007EF00011E001',
                str(reg_game),
                str(reg_dm),
                str(offline_dir),
            )
            self.assertGreaterEqual(res_reg['settings_count'], 20)
            reg_data = json.loads((reg_dm / 'launcher.json').read_text(encoding='utf-8'))
            self.assertGreaterEqual(len(reg_data['settings']), 20)
            self.assertTrue(reg_data.get('presets'))
            self.assertTrue(reg_data.get('moves'))
            envs = {s['env'] for s in reg_data['settings']}
            self.assertIn('DM_OPMODE', envs)
            self.assertIn('DM_PRESENT_UPSCALE', envs)
            self.assertIn('DM_POST_AA', envs)
            self.assertIn('DM_PICTURE_FIT', envs)
            self.assertIn('DM_SHOW_FPS', envs)

            # 2. Provisional cartridge with only dm/profile.json (no game.tsv or control.nacp)
            prov_tid = '0100999988887777'
            prov_game = root / 'Games' / prov_tid
            prov_dm = prov_game / 'dm'
            prov_dm.mkdir(parents=True)
            (prov_dm / 'profile.json').write_text(json.dumps({
                'id': prov_tid,
                'name': 'Provisional Test Game',
                'modules': ['rtld', 'main', 'sdk'],
                'graphics_api': 'nvn',
                'pad_layout': 1,
                'sw2_mode': 0,
            }), encoding='utf-8')
            res_prov = icp.refresh_launcher_and_facts(
                prov_tid,
                str(prov_game),
                str(prov_dm),
                str(offline_dir),
            )
            self.assertGreaterEqual(res_prov['settings_count'], 20)
            prov_data = json.loads((prov_dm / 'launcher.json').read_text(encoding='utf-8'))
            self.assertGreaterEqual(len(prov_data['settings']), 20)
            self.assertTrue(prov_data.get('presets'))
            self.assertTrue(prov_data.get('moves'))

    def test_run_script_in_process_execve_rerun_preserves_argv(self):
        sys.path.insert(0, str(ROOT / 'dm/tools'))
        import ios_canonical_pipeline as icp

        with tempfile.TemporaryDirectory(prefix='nx18-execve-rerun-') as td:
            root = Path(td)
            # 1. Exact patch_nso.py convention: os.execve(sys.executable, [sys.executable] + sys.argv, env)
            script_a = root / 'patch_sim_a.py'
            out_a = root / 'out_a.json'
            script_a.write_text(
                'import json, os, sys\n'
                'if "DM_PATCH_FRONT" not in os.environ:\n'
                '    os.execve(sys.executable, [sys.executable] + sys.argv, dict(os.environ, DM_PATCH_FRONT="0x400000"))\n'
                'open(sys.argv[4], "w", encoding="utf-8").write(json.dumps({"argv": sys.argv, "front": os.environ.get("DM_PATCH_FRONT")}))\n',
                encoding='utf-8',
            )
            rc_a = icp._run_script_in_process(script_a, ['fake_main', 'out_dir', 'main', str(out_a)], {})
            self.assertEqual(rc_a, 0)
            res_a = json.loads(out_a.read_text(encoding='utf-8'))
            self.assertEqual(res_a['front'], '0x400000')
            self.assertEqual(res_a['argv'], [str(script_a), 'fake_main', 'out_dir', 'main', str(out_a)])

            # 2. Direct script convention: os.execve(str(script), [str(script), arg1, ...], env)
            script_b = root / 'patch_sim_b.py'
            out_b = root / 'out_b.json'
            script_b.write_text(
                'import json, os, sys\n'
                'if "DM_PATCH_FRONT" not in os.environ:\n'
                '    os.execve(sys.argv[0], list(sys.argv), dict(os.environ, DM_PATCH_FRONT="0x800000"))\n'
                'open(sys.argv[4], "w", encoding="utf-8").write(json.dumps({"argv": sys.argv, "front": os.environ.get("DM_PATCH_FRONT")}))\n',
                encoding='utf-8',
            )
            rc_b = icp._run_script_in_process(script_b, ['fake_main', 'out_dir', 'main', str(out_b)], {})
            self.assertEqual(rc_b, 0)
            res_b = json.loads(out_b.read_text(encoding='utf-8'))
            self.assertEqual(res_b['front'], '0x800000')
            self.assertEqual(res_b['argv'], [str(script_b), 'fake_main', 'out_dir', 'main', str(out_b)])

    def test_romfs_n18c_unseal_uses_native_bridge_without_ctypes(self):
        sys.path.insert(0, str(ROOT / 'dm/tools'))
        import romfs
        import types

        calls = []

        def fake_ctr(key, iv_prefix, byte_offset, data):
            calls.append((key, iv_prefix, byte_offset, data))
            return bytes(b ^ 0x5A for b in data)

        fake_native = types.ModuleType('_nx18_native')
        fake_native.aes_ctr_crypt_offset = fake_ctr  # type: ignore[attr-defined]
        prev = sys.modules.get('_nx18_native')
        sys.modules['_nx18_native'] = fake_native
        try:
            out = romfs._nx18_ctr_crypt_offset(b'K' * 16, b'I' * 8, 8192 + 5, b'\x00\x5A\xFF')
            self.assertEqual(out, b'\x5A\x00\xA5')
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][2], 8197)
        finally:
            if prev is None:
                sys.modules.pop('_nx18_native', None)
            else:
                sys.modules['_nx18_native'] = prev


if __name__ == '__main__':
    unittest.main()
