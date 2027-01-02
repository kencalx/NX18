#!/usr/bin/env python3
"""Wave 59 Track 2 verification suite:
  1. Guest stateless & shadow-mapped stateful compression HLE in dm/host/hle.c:
     - Stateless nn::util::DecompressZstd, ZSTD_decompress_usingDict, LZ4_decompress_safe_usingDict
     - Shadow-mapped stateful Zstd (createDCtx/DStream/_advanced, 32-slot LRU initStaticDCtx/DStream,
       createDDict/_byReference/_advanced, free*, mutators, decompressDCtx/usingDDict/Stream/simpleArgs)
     - Shadow-mapped streaming Zlib (inflateInit_, inflateInit2_, inflate, inflateReset, inflateReset2, inflateEnd)
     - HLE_FORCE_BIG registration, dm_guest_write_prepare, dm_gov_note_zstd_read, no guest allocator callbacks
  2. Apple Accelerate (vDSP) audio & REV2+ per-voice 2-stage biquad offload in dm/host/hle_audren_sv.c:
     - Gated cleanly under #if defined(__APPLE__) && defined(DM_ACCELERATE) so standalone harnesses
       without -framework Accelerate still compile and keep NEON/scalar paths intact
     - Batch strided PCM16/PCM8 decode via vDSP_vflt16 / vDSP_vflt8 + vDSP_vsmul
     - sv_voice_mix_add (vDSP_vsma) + sv_voice_mix_add_ramp (vDSP_vramp + vDSP_vma)
     - sv_mix_add 0-ULP non-FMA and in-place (o == src) safe vDSP_vsmul + vDSP_vadd
     - aux_read vDSP_vflt32 (keeping NEON FCVTNS NaN->0 parity in aux_write and sink pack)
     - REV2+ 2-stage per-voice biquad (V_IN + 0x24 / + 0x30) via cached vDSP_biquad_Setup + scalar DF1 fallback
"""

from __future__ import annotations

import gzip
import importlib.util
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
TESTS_DIR = HOST_DIR / "tests"
ZSTD_DIR = REPO / "dm" / "third_party" / "zstd"

HLE_C = HOST_DIR / "hle.c"
HLE_FS_C = HOST_DIR / "hle_fs.c"
HLE_AUDREN_SV_C = HOST_DIR / "hle_audren_sv.c"
HOST_MAKEFILE = HOST_DIR / "Makefile"
TESTS_MAKEFILE = TESTS_DIR / "Makefile"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    HLE_C,
    HLE_AUDREN_SV_C,
    HOST_MAKEFILE,
    TESTS_MAKEFILE,
    THIS_TEST,
)


def _zstd_make_raw_frame(payload: bytes) -> bytes:
    """Build a valid RFC 8878 Zstandard frame using Raw blocks (multi-block if > 128 KiB)."""
    out = bytearray()
    out.extend(struct.pack("<I", 0xFD2FB528))
    # Frame_Header_Descriptor: Single_Segment_Flag=1 (bit 5), FCS_Field_Size=2 (4-byte FCS, bits 7:6 = 2) -> 0xA0
    out.append(0xA0)
    out.extend(struct.pack("<I", len(payload)))
    pos = 0
    max_blk = 128 * 1024
    if not payload:
        out.extend(struct.pack("<I", 1)[:3])
        return bytes(out)
    while pos < len(payload):
        chunk = payload[pos : pos + max_blk]
        pos += len(chunk)
        last = 1 if pos >= len(payload) else 0
        # Block_Type = 0 (Raw_Block)
        bh = last | (0 << 1) | (len(chunk) << 3)
        out.extend(struct.pack("<I", bh)[:3])
        out.extend(chunk)
    return bytes(out)


def _zstd_make_dict_compressed_frame(prefix_lit: bytes, dict_bytes: bytes) -> tuple[bytes, bytes]:
    """Build a valid RFC 8878 Zstandard Compressed_Block frame whose single RLE-mode sequence
    copies 8 bytes directly out of a raw-content dictionary (offset reaches 9 bytes into dict).
    Without the dictionary, ZSTD_decompressDCtx fails with corruption_detected; with the
    dictionary, it produces prefix_lit + dict_bytes[-9:-1].
    """
    assert len(prefix_lit) == 4 and len(dict_bytes) >= 16
    expected = prefix_lit + dict_bytes[-9:-1]
    # Literals section: Raw_Literals_Block (type=0), 1-byte header (size_format=0 -> len << 3)
    lit_sec = bytes([(len(prefix_lit) << 3) | 0]) + prefix_lit
    # Sequences section: 1 sequence, RLE mode (1) for LL/OF/ML -> modes = 0x54
    # ll_sym = 4 (4 literals), of_sym = 4 (offset_value = 16 + 0 -> actual offset = 16 - 3 = 13),
    # ml_sym = 5 (match_len = 5 + 3 = 8 bytes). Bitstream: 4 zero extra bits + sentinel bit 1 -> 0x10.
    seq_sec = bytes([1, 0x54, 4, 4, 5, 0x10])
    blk_body = lit_sec + seq_sec
    bh = 1 | (2 << 1) | (len(blk_body) << 3)  # last=1, type=2 (Compressed_Block)
    frame = bytearray()
    frame.extend(struct.pack("<I", 0xFD2FB528))
    # Window_Descriptor (non-single-segment, window >= 1 KiB -> WD=0x00 -> 1 KiB), no dictID (raw-content dict)
    frame.append(0x00)
    frame.append(0x00)
    frame.extend(struct.pack("<I", bh)[:3])
    frame.extend(blk_body)
    return bytes(frame), expected


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


def _run_c(tmp: Path, name: str, code: str, extra_srcs=(), extra_flags=()) -> str:
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_text(code, encoding="utf-8", newline="\n")
    gdir = _make_game_profile_dir(tmp)
    cmd = [
        "clang",
        "-O2",
        "-g",
        "-Wall",
        "-Werror",
        "-Wno-unused-function",
        f"-I{HOST_DIR}",
        f"-I{gdir}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={res.returncode}):\nCMD: {' '.join(cmd)}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, check=False, timeout=60)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout


class TestW59StaticHygieneAndContracts(unittest.TestCase):
    def test_pure_lf_in_all_owned_files(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")

    def test_env_switches_check_passes(self) -> None:
        res = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")

    def test_line128_audit_zero_new_unisolated_shared_globals(self) -> None:
        spec = importlib.util.spec_from_file_location("line128_mod", str(TESTS_DIR / "line128.py"))
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        files = [str(HLE_C), str(HLE_AUDREN_SV_C)]
        dm_names = mod.declared(files)
        self.assertIn("g_zstd_shadow_mu", dm_names)
        self.assertIn("g_zlib_shadow_mu", dm_names)
        shared = mod.declared_shared(files, dm_names)
        # Only pre-existing read-once dm_cntfrq_cached (hle.c) is allowed outside DM_LINE.
        new_offenders = {k: v for k, v in shared.items() if k != "dm_cntfrq_cached"}
        self.assertEqual(new_offenders, {}, f"Unisolated shared globals found: {new_offenders}")

    def test_hle_fs_does_not_hook_zstd_decompress_dctx(self) -> None:
        src = HLE_FS_C.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r'HLE_FORCE\w*\s*\(\s*"ZSTD_decompressDCtx"', src))

    def test_hle_c_compression_hooks_and_safety_contracts(self) -> None:
        src = HLE_C.read_text(encoding="utf-8")
        required_big_hooks = (
            "_ZN2nn4util14DecompressZstdEPvmPKvmS1_m",
            "ZSTD_decompress_usingDict",
            "LZ4_decompress_safe_usingDict",
            "ZSTD_createDCtx",
            "ZSTD_createDStream",
            "ZSTD_createDCtx_advanced",
            "ZSTD_createDStream_advanced",
            "ZSTD_initStaticDCtx",
            "ZSTD_initStaticDStream",
            "ZSTD_createDDict",
            "ZSTD_createDDict_byReference",
            "ZSTD_createDDict_advanced",
            "ZSTD_freeDCtx",
            "ZSTD_freeDStream",
            "ZSTD_freeDDict",
            "ZSTD_DCtx_reset",
            "ZSTD_initDStream",
            "ZSTD_initDStream_usingDict",
            "ZSTD_initDStream_usingDDict",
            "ZSTD_DCtx_loadDictionary",
            "ZSTD_DCtx_loadDictionary_byReference",
            "ZSTD_DCtx_loadDictionary_advanced",
            "ZSTD_DCtx_refDDict",
            "ZSTD_DCtx_refPrefix",
            "ZSTD_DCtx_refPrefix_advanced",
            "ZSTD_DCtx_setParameter",
            "ZSTD_DCtx_setFormat",
            "ZSTD_DCtx_setMaxWindowSize",
            "ZSTD_decompressDCtx",
            "ZSTD_decompress_usingDDict",
            "ZSTD_decompressStream",
            "ZSTD_decompressStream_simpleArgs",
            "inflateInit_",
            "inflateInit2_",
            "inflate",
            "inflateReset",
            "inflateReset2",
            "inflateEnd",
        )
        for sym in required_big_hooks:
            self.assertIn(f'HLE_FORCE_BIG("{sym}"', src, f"Missing HLE_FORCE_BIG hook for {sym}")

        self.assertIn("DM_ZSTD_STATIC_MAX = 32", src)
        self.assertIn("DM_LINE(pthread_mutex_t, g_zstd_shadow_mu", src)
        self.assertIn("DM_LINE(pthread_mutex_t, g_zlib_shadow_mu", src)
        self.assertIn("dm_gov_note_zstd_read(", src)
        self.assertIn("dm_guest_write_prepare(", src)
        # Host must never invoke guest allocator function pointers directly
        self.assertNotIn("customMem.customAlloc(", src)
        self.assertNotIn("customMem.customFree(", src)
        self.assertNotIn("strm->zalloc(", src)
        self.assertNotIn("strm->zfree(", src)

    def test_accelerate_audio_and_makefile_contracts(self) -> None:
        sv = HLE_AUDREN_SV_C.read_text(encoding="utf-8")
        self.assertIn("#if defined(__APPLE__) && defined(DM_ACCELERATE)", sv)
        self.assertIn("#include <Accelerate/Accelerate.h>", sv)
        self.assertIn("vDSP_vflt16(", sv)
        self.assertIn("vDSP_vflt8(", sv)
        self.assertIn("vDSP_vsmul(", sv)
        self.assertIn("vDSP_vadd(", sv)
        self.assertIn("vDSP_vsma(", sv)
        self.assertIn("vDSP_vramp(", sv)
        self.assertIn("vDSP_vma(", sv)
        self.assertIn("vDSP_vflt32(", sv)
        self.assertIn("vDSP_biquad_CreateSetup(", sv)
        self.assertIn("vDSP_biquad_DestroySetup(", sv)
        self.assertIn("vDSP_biquad(", sv)
        # Preserve test_w55 regex extraction signature and NEON fallback
        m_vm = re.search(r"static inline void sv_voice_mix_add\(float \*o, const float \*src, float g, int S\) \{.*?^\}", sv, re.M | re.S)
        self.assertIsNotNone(m_vm, "sv_voice_mix_add signature/body broken for test_w55")
        assert m_vm is not None
        self.assertIn("vfmaq_n_f32", m_vm.group(0))
        # sv_mix_add MUST NOT use vDSP_vsma (0-ULP non-FMA + in-place alias invariant)
        m_ma = re.search(r"static inline void sv_mix_add\(float \*o, const float \*src, float g, int S\) \{.*?^\}", sv, re.M | re.S)
        self.assertIsNotNone(m_ma)
        assert m_ma is not None
        self.assertIn("vDSP_vsmul(", m_ma.group(0))
        self.assertIn("vDSP_vadd(", m_ma.group(0))
        self.assertNotIn("vDSP_vsma", m_ma.group(0))

        host_mk = HOST_MAKEFILE.read_text(encoding="utf-8")
        self.assertIn("-DDM_ACCELERATE=1", host_mk)
        self.assertIn("-framework Accelerate", host_mk)

        tests_mk = TESTS_MAKEFILE.read_text(encoding="utf-8")
        self.assertGreaterEqual(tests_mk.count("-DDM_ACCELERATE=1"), 3)
        self.assertGreaterEqual(tests_mk.count("-framework Accelerate"), 3)


@unittest.skipUnless(sys.platform == "darwin", "Darwin C runtime harnesses run on macOS")
class TestW59DarwinRuntimeHarnesses(unittest.TestCase):
    def test_compression_hle_stateless_stateful_zstd_zlib_and_lz4_dict(self) -> None:
        raw_small = bytes(((i * 29 + 7) & 0xFF) for i in range(4096))
        raw_multi = bytes(((i * 17 + (i >> 4)) & 0xFF) if (i % 13 < 4) else (0x30 + (i % 9)) for i in range(160 * 1024))
        zstd_small = _zstd_make_raw_frame(raw_small)
        zstd_multi = _zstd_make_raw_frame(raw_multi)
        dict_bytes = bytes(b"0123456789ABCDEF_DICT_PAYLOAD_XYZ_9876543210")
        zstd_dict_frame, zstd_dict_expected = _zstd_make_dict_compressed_frame(b"HEAD", dict_bytes)
        zlib_stream = zlib.compress(raw_multi, 6)
        gzip_stream = gzip.compress(raw_small, compresslevel=6)

        with tempfile.TemporaryDirectory(prefix="w59_comp_") as td:
            tmp = Path(td)
            (tmp / "raw_small.bin").write_bytes(raw_small)
            (tmp / "raw_multi.bin").write_bytes(raw_multi)
            (tmp / "zstd_small.bin").write_bytes(zstd_small)
            (tmp / "zstd_multi.bin").write_bytes(zstd_multi)
            (tmp / "dict.bin").write_bytes(dict_bytes)
            (tmp / "zstd_dict.bin").write_bytes(zstd_dict_frame)
            (tmp / "zstd_dict_exp.bin").write_bytes(zstd_dict_expected)
            (tmp / "zlib_stream.bin").write_bytes(zlib_stream)
            (tmp / "gzip_stream.bin").write_bytes(gzip_stream)

            zstd_obj = tmp / "zstddeclib.o"
            subprocess.run(
                ["clang", "-O2", "-g", "-fsanitize=address,undefined", f"-I{ZSTD_DIR}", "-c", str(ZSTD_DIR / "zstddeclib.c"), "-o", str(zstd_obj)],
                check=True,
            )

            code = rf'''
#define NX_DM_GOV_STRONG 1
#define ZSTD_STATIC_LINKING_ONLY
#define ZSTD_DISABLE_DEPRECATE_WARNINGS
#include <assert.h>
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#include "hle.h"
#include "dm_gov.h"
#include "zstd.h"

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
uint64_t unimpl_stubs[4096];
uint64_t now_ns(void) {{ return 0; }}
uint64_t guest_ticks(void) {{ return 0; }}
void guest_clock_read_wait(void) {{}}
int dm_sdk_ounce(void) {{ return 0; }}
void *hlecount_wrap(const char *k, const char *n, void *fn) {{ (void)k; (void)n; return fn; }}
void thr_svc_enter(uint64_t *r, uint64_t a) {{ (void)r; (void)a; }}
void thr_svc_leave(void) {{}}
void dm_spin_wait(uint64_t r, uint64_t a) {{ (void)r; (void)a; }}
uint64_t svc_dispatch(int n, uint64_t *r, uint64_t a) {{ (void)n; (void)r; (void)a; return 0; }}

static _Atomic uint64_t g_prep_calls;
void dm_guest_write_prepare(void *addr, size_t len) {{ (void)addr; (void)len; atomic_fetch_add(&g_prep_calls, 1); }}

// Mock guest Zstd & Zlib originals to verify shadow hits (0 orig decompress calls) vs fallback (orig called).
static _Atomic uint64_t g_orig_util_dzstd_calls;
static _Atomic uint64_t g_orig_zstd_using_dict_calls;
static _Atomic uint64_t g_orig_zstd_dctx_calls;
static _Atomic uint64_t g_orig_zstd_using_ddict_calls;
static _Atomic uint64_t g_orig_zstd_stream_calls;
static _Atomic uint64_t g_orig_zstd_simple_calls;
static _Atomic uint64_t g_orig_zlib_inflate_calls;
static int g_enable_util_dzstd_fallback = 0;

static unsigned mock_util_DecompressZstd(void *dst, size_t dstSz, const void *src, size_t srcSz, void *w, size_t ws) {{
    (void)dst; (void)dstSz; (void)src; (void)srcSz; (void)w; (void)ws;
    atomic_fetch_add(&g_orig_util_dzstd_calls, 1);
    return 0u;
}}
static ZSTD_DCtx *mock_createDCtx(void) {{ return ZSTD_createDCtx(); }}
static ZSTD_DStream *mock_createDStream(void) {{ return ZSTD_createDStream(); }}
static ZSTD_DCtx *mock_createDCtx_adv(ZSTD_customMem cm) {{
    // Sentinel pointers prove host never called cm.customAlloc / cm.customFree!
    assert((uintptr_t)cm.customAlloc == (uintptr_t)0xdeadbeef00001111ull);
    assert((uintptr_t)cm.customFree == (uintptr_t)0xdeadbeef00002222ull);
    return ZSTD_createDCtx();
}}
static ZSTD_DStream *mock_createDStream_adv(ZSTD_customMem cm) {{
    assert((uintptr_t)cm.customAlloc == (uintptr_t)0xdeadbeef00001111ull);
    return ZSTD_createDStream();
}}
static ZSTD_DCtx *mock_initStaticDCtx(void *ws, size_t sz) {{ return ZSTD_initStaticDCtx(ws, sz); }}
static ZSTD_DStream *mock_initStaticDStream(void *ws, size_t sz) {{ return ZSTD_initStaticDStream(ws, sz); }}
static ZSTD_DDict *mock_createDDict(const void *b, size_t s) {{ return ZSTD_createDDict(b, s); }}
static ZSTD_DDict *mock_createDDict_byRef(const void *b, size_t s) {{ return ZSTD_createDDict_byReference(b, s); }}
static ZSTD_DDict *mock_createDDict_adv(const void *b, size_t s, ZSTD_dictLoadMethod_e lm, ZSTD_dictContentType_e ct, ZSTD_customMem cm) {{
    assert((uintptr_t)cm.customAlloc == (uintptr_t)0xdeadbeef00001111ull);
    return ZSTD_createDDict_advanced(b, s, lm, ct, ZSTD_defaultCMem);
}}
static size_t mock_freeDCtx(ZSTD_DCtx *d) {{ return ZSTD_freeDCtx(d); }}
static size_t mock_freeDStream(ZSTD_DStream *d) {{ return ZSTD_freeDStream(d); }}
static size_t mock_freeDDict(ZSTD_DDict *d) {{ return ZSTD_freeDDict(d); }}
static size_t mock_DCtx_reset(ZSTD_DCtx *d, ZSTD_ResetDirective r) {{ return ZSTD_DCtx_reset(d, r); }}
static size_t mock_initDStream(ZSTD_DStream *d) {{ return ZSTD_initDStream(d); }}
static size_t mock_initDStream_usingDict(ZSTD_DStream *d, const void *dict, size_t sz) {{ return ZSTD_initDStream_usingDict(d, dict, sz); }}
static size_t mock_initDStream_usingDDict(ZSTD_DStream *d, const ZSTD_DDict *dd) {{ return ZSTD_initDStream_usingDDict(d, dd); }}
static size_t mock_DCtx_loadDict(ZSTD_DCtx *d, const void *dict, size_t sz) {{ return ZSTD_DCtx_loadDictionary(d, dict, sz); }}
static size_t mock_DCtx_loadDict_ref(ZSTD_DCtx *d, const void *dict, size_t sz) {{ return ZSTD_DCtx_loadDictionary_byReference(d, dict, sz); }}
static size_t mock_DCtx_loadDict_adv(ZSTD_DCtx *d, const void *dict, size_t sz, ZSTD_dictLoadMethod_e lm, ZSTD_dictContentType_e ct) {{
    return ZSTD_DCtx_loadDictionary_advanced(d, dict, sz, lm, ct);
}}
static size_t mock_DCtx_refDDict(ZSTD_DCtx *d, const ZSTD_DDict *dd) {{ return ZSTD_DCtx_refDDict(d, dd); }}
static size_t mock_DCtx_refPrefix(ZSTD_DCtx *d, const void *p, size_t sz) {{ return ZSTD_DCtx_refPrefix(d, p, sz); }}
static size_t mock_DCtx_refPrefix_adv(ZSTD_DCtx *d, const void *p, size_t sz, ZSTD_dictContentType_e ct) {{ return ZSTD_DCtx_refPrefix_advanced(d, p, sz, ct); }}
static size_t mock_DCtx_setParam(ZSTD_DCtx *d, ZSTD_dParameter p, int v) {{ return ZSTD_DCtx_setParameter(d, p, v); }}
static size_t mock_DCtx_setFormat(ZSTD_DCtx *d, ZSTD_format_e f) {{ return ZSTD_DCtx_setFormat(d, f); }}
static size_t mock_DCtx_setMaxWin(ZSTD_DCtx *d, size_t w) {{ return ZSTD_DCtx_setMaxWindowSize(d, w); }}
static size_t mock_decompress_usingDict(ZSTD_DCtx *d, void *dst, size_t cap, const void *src, size_t sz, const void *dict, size_t dsz) {{
    atomic_fetch_add(&g_orig_zstd_using_dict_calls, 1);
    return ZSTD_decompress_usingDict(d, dst, cap, src, sz, dict, dsz);
}}
static size_t mock_decompressDCtx(ZSTD_DCtx *d, void *dst, size_t cap, const void *src, size_t sz) {{
    atomic_fetch_add(&g_orig_zstd_dctx_calls, 1);
    return ZSTD_decompressDCtx(d, dst, cap, src, sz);
}}
static size_t mock_decompress_usingDDict(ZSTD_DCtx *d, void *dst, size_t cap, const void *src, size_t sz, const ZSTD_DDict *dd) {{
    atomic_fetch_add(&g_orig_zstd_using_ddict_calls, 1);
    return ZSTD_decompress_usingDDict(d, dst, cap, src, sz, dd);
}}
static size_t mock_decompressStream(ZSTD_DStream *d, ZSTD_outBuffer *out, ZSTD_inBuffer *in) {{
    atomic_fetch_add(&g_orig_zstd_stream_calls, 1);
    return ZSTD_decompressStream(d, out, in);
}}
static size_t mock_decompressStream_simple(ZSTD_DCtx *d, void *dst, size_t cap, size_t *dp, const void *src, size_t sz, size_t *sp) {{
    atomic_fetch_add(&g_orig_zstd_simple_calls, 1);
    return ZSTD_decompressStream_simpleArgs(d, dst, cap, dp, src, sz, sp);
}}

// Real libz pointers for mock guest zlib
static int (*rz_init)(z_streamp, const char *, int);
static int (*rz_init2)(z_streamp, int, const char *, int);
static int (*rz_inf)(z_streamp, int);
static int (*rz_rst)(z_streamp);
static int (*rz_rst2)(z_streamp, int);
static int (*rz_end)(z_streamp);

static void load_real_zlib(void) {{
    void *h = dlopen("/usr/lib/libz.1.dylib", RTLD_LAZY | RTLD_LOCAL);
    assert(h != NULL);
    rz_init = dlsym(h, "inflateInit_");
    rz_init2 = dlsym(h, "inflateInit2_");
    rz_inf = dlsym(h, "inflate");
    rz_rst = dlsym(h, "inflateReset");
    rz_rst2 = dlsym(h, "inflateReset2");
    rz_end = dlsym(h, "inflateEnd");
    assert(rz_init && rz_init2 && rz_inf && rz_rst && rz_rst2 && rz_end);
}}
static alloc_func g_rz_zalloc;
static free_func g_rz_zfree;
static int mock_inflateInit_(z_streamp s, const char *v, int sz) {{
    alloc_func za = s->zalloc; free_func zf = s->zfree;
    s->zalloc = Z_NULL; s->zfree = Z_NULL;
    int rc = rz_init(s, v, sz);
    g_rz_zalloc = s->zalloc; g_rz_zfree = s->zfree;
    s->zalloc = za; s->zfree = zf;
    return rc;
}}
static int mock_inflateInit2_(z_streamp s, int wb, const char *v, int sz) {{
    alloc_func za = s->zalloc; free_func zf = s->zfree;
    s->zalloc = Z_NULL; s->zfree = Z_NULL;
    int rc = rz_init2(s, wb, v, sz);
    g_rz_zalloc = s->zalloc; g_rz_zfree = s->zfree;
    s->zalloc = za; s->zfree = zf;
    return rc;
}}
static int mock_inflate(z_streamp s, int fl) {{
    atomic_fetch_add(&g_orig_zlib_inflate_calls, 1);
    alloc_func za = s->zalloc; free_func zf = s->zfree;
    s->zalloc = g_rz_zalloc; s->zfree = g_rz_zfree;
    int rc = rz_inf(s, fl);
    s->zalloc = za; s->zfree = zf;
    return rc;
}}
static int mock_inflateReset(z_streamp s) {{ return rz_rst(s); }}
static int mock_inflateReset2(z_streamp s, int wb) {{ return rz_rst2(s, wb); }}
static int mock_inflateEnd(z_streamp s) {{
    s->zalloc = g_rz_zalloc; s->zfree = g_rz_zfree;
    return rz_end(s);
}}

void *guest_sym(const char *name) {{
    if (!strcmp(name, "_ZN2nn4util14DecompressZstdEPvmPKvmS1_m")) return g_enable_util_dzstd_fallback ? (void *)mock_util_DecompressZstd : NULL;
    if (!strcmp(name, "ZSTD_createDCtx")) return (void *)mock_createDCtx;
    if (!strcmp(name, "ZSTD_createDStream")) return (void *)mock_createDStream;
    if (!strcmp(name, "ZSTD_createDCtx_advanced")) return (void *)mock_createDCtx_adv;
    if (!strcmp(name, "ZSTD_createDStream_advanced")) return (void *)mock_createDStream_adv;
    if (!strcmp(name, "ZSTD_initStaticDCtx")) return (void *)mock_initStaticDCtx;
    if (!strcmp(name, "ZSTD_initStaticDStream")) return (void *)mock_initStaticDStream;
    if (!strcmp(name, "ZSTD_createDDict")) return (void *)mock_createDDict;
    if (!strcmp(name, "ZSTD_createDDict_byReference")) return (void *)mock_createDDict_byRef;
    if (!strcmp(name, "ZSTD_createDDict_advanced")) return (void *)mock_createDDict_adv;
    if (!strcmp(name, "ZSTD_freeDCtx")) return (void *)mock_freeDCtx;
    if (!strcmp(name, "ZSTD_freeDStream")) return (void *)mock_freeDStream;
    if (!strcmp(name, "ZSTD_freeDDict")) return (void *)mock_freeDDict;
    if (!strcmp(name, "ZSTD_DCtx_reset")) return (void *)mock_DCtx_reset;
    if (!strcmp(name, "ZSTD_initDStream")) return (void *)mock_initDStream;
    if (!strcmp(name, "ZSTD_initDStream_usingDict")) return (void *)mock_initDStream_usingDict;
    if (!strcmp(name, "ZSTD_initDStream_usingDDict")) return (void *)mock_initDStream_usingDDict;
    if (!strcmp(name, "ZSTD_DCtx_loadDictionary")) return (void *)mock_DCtx_loadDict;
    if (!strcmp(name, "ZSTD_DCtx_loadDictionary_byReference")) return (void *)mock_DCtx_loadDict_ref;
    if (!strcmp(name, "ZSTD_DCtx_loadDictionary_advanced")) return (void *)mock_DCtx_loadDict_adv;
    if (!strcmp(name, "ZSTD_DCtx_refDDict")) return (void *)mock_DCtx_refDDict;
    if (!strcmp(name, "ZSTD_DCtx_refPrefix")) return (void *)mock_DCtx_refPrefix;
    if (!strcmp(name, "ZSTD_DCtx_refPrefix_advanced")) return (void *)mock_DCtx_refPrefix_adv;
    if (!strcmp(name, "ZSTD_DCtx_setParameter")) return (void *)mock_DCtx_setParam;
    if (!strcmp(name, "ZSTD_DCtx_setFormat")) return (void *)mock_DCtx_setFormat;
    if (!strcmp(name, "ZSTD_DCtx_setMaxWindowSize")) return (void *)mock_DCtx_setMaxWin;
    if (!strcmp(name, "ZSTD_decompress_usingDict")) return (void *)mock_decompress_usingDict;
    if (!strcmp(name, "ZSTD_decompressDCtx")) return (void *)mock_decompressDCtx;
    if (!strcmp(name, "ZSTD_decompress_usingDDict")) return (void *)mock_decompress_usingDDict;
    if (!strcmp(name, "ZSTD_decompressStream")) return (void *)mock_decompressStream;
    if (!strcmp(name, "ZSTD_decompressStream_simpleArgs")) return (void *)mock_decompressStream_simple;
    if (!strcmp(name, "inflateInit_")) return (void *)mock_inflateInit_;
    if (!strcmp(name, "inflateInit2_")) return (void *)mock_inflateInit2_;
    if (!strcmp(name, "inflate")) return (void *)mock_inflate;
    if (!strcmp(name, "inflateReset")) return (void *)mock_inflateReset;
    if (!strcmp(name, "inflateReset2")) return (void *)mock_inflateReset2;
    if (!strcmp(name, "inflateEnd")) return (void *)mock_inflateEnd;
    return NULL;
}}

static void *swforce_lookup(const char *name) {{
    unsigned long bytes = 0;
    const hle_force_ent *e = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &bytes);
    assert(e != NULL);
    for (size_t i = 0; i < bytes / sizeof *e; i++)
        if (e[i].name && strcmp(e[i].name, name) == 0) return e[i].fn;
    return NULL;
}}

static uint8_t *slurp(const char *path, size_t *out_n) {{
    FILE *f = fopen(path, "rb");
    assert(f);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    assert(sz >= 0);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)sz + 1);
    assert(b && fread(b, 1, (size_t)sz, f) == (size_t)sz);
    fclose(f);
    *out_n = (size_t)sz;
    return b;
}}

int main(void) {{
    load_real_zlib();

    unsigned (*fn_util_dzstd)(void *, size_t, const void *, size_t, void *, size_t) = swforce_lookup("_ZN2nn4util14DecompressZstdEPvmPKvmS1_m");
    size_t (*fn_zstd_using_dict)(ZSTD_DCtx *, void *, size_t, const void *, size_t, const void *, size_t) = swforce_lookup("ZSTD_decompress_usingDict");
    int (*fn_lz4_dict)(const char *, char *, int, int, const char *, int) = swforce_lookup("LZ4_decompress_safe_usingDict");
    int (*fn_lz4)(const char *, char *, int, int) = swforce_lookup("LZ4_decompress_safe");
    ZSTD_DCtx *(*fn_createDCtx)(void) = swforce_lookup("ZSTD_createDCtx");
    ZSTD_DStream *(*fn_createDStream)(void) = swforce_lookup("ZSTD_createDStream");
    ZSTD_DCtx *(*fn_createDCtx_adv)(ZSTD_customMem) = swforce_lookup("ZSTD_createDCtx_advanced");
    ZSTD_DCtx *(*fn_initStaticDCtx)(void *, size_t) = swforce_lookup("ZSTD_initStaticDCtx");
    ZSTD_DDict *(*fn_createDDict)(const void *, size_t) = swforce_lookup("ZSTD_createDDict");
    ZSTD_DDict *(*fn_createDDict_ref)(const void *, size_t) = swforce_lookup("ZSTD_createDDict_byReference");
    ZSTD_DDict *(*fn_createDDict_adv)(const void *, size_t, ZSTD_dictLoadMethod_e, ZSTD_dictContentType_e, ZSTD_customMem) = swforce_lookup("ZSTD_createDDict_advanced");
    size_t (*fn_freeDCtx)(ZSTD_DCtx *) = swforce_lookup("ZSTD_freeDCtx");
    size_t (*fn_freeDStream)(ZSTD_DStream *) = swforce_lookup("ZSTD_freeDStream");
    size_t (*fn_freeDDict)(ZSTD_DDict *) = swforce_lookup("ZSTD_freeDDict");
    size_t (*fn_reset)(ZSTD_DCtx *, ZSTD_ResetDirective) = swforce_lookup("ZSTD_DCtx_reset");
    size_t (*fn_initDStream)(ZSTD_DStream *) = swforce_lookup("ZSTD_initDStream");
    size_t (*fn_initDStream_dd)(ZSTD_DStream *, const ZSTD_DDict *) = swforce_lookup("ZSTD_initDStream_usingDDict");
    size_t (*fn_loadDict)(ZSTD_DCtx *, const void *, size_t) = swforce_lookup("ZSTD_DCtx_loadDictionary");
    size_t (*fn_refDDict)(ZSTD_DCtx *, const ZSTD_DDict *) = swforce_lookup("ZSTD_DCtx_refDDict");
    size_t (*fn_refPrefix)(ZSTD_DCtx *, const void *, size_t) = swforce_lookup("ZSTD_DCtx_refPrefix");
    size_t (*fn_setParam)(ZSTD_DCtx *, ZSTD_dParameter, int) = swforce_lookup("ZSTD_DCtx_setParameter");
    size_t (*fn_dctx_dec)(ZSTD_DCtx *, void *, size_t, const void *, size_t) = swforce_lookup("ZSTD_decompressDCtx");
    size_t (*fn_ddict_dec)(ZSTD_DCtx *, void *, size_t, const void *, size_t, const ZSTD_DDict *) = swforce_lookup("ZSTD_decompress_usingDDict");
    size_t (*fn_stream_dec)(ZSTD_DStream *, ZSTD_outBuffer *, ZSTD_inBuffer *) = swforce_lookup("ZSTD_decompressStream");
    size_t (*fn_simple_dec)(ZSTD_DCtx *, void *, size_t, size_t *, const void *, size_t, size_t *) = swforce_lookup("ZSTD_decompressStream_simpleArgs");
    int (*fn_inf_init)(z_streamp, const char *, int) = swforce_lookup("inflateInit_");
    int (*fn_inf_init2)(z_streamp, int, const char *, int) = swforce_lookup("inflateInit2_");
    int (*fn_inf)(z_streamp, int) = swforce_lookup("inflate");
    int (*fn_inf_rst)(z_streamp) = swforce_lookup("inflateReset");
    int (*fn_inf_rst2)(z_streamp, int) = swforce_lookup("inflateReset2");
    int (*fn_inf_end)(z_streamp) = swforce_lookup("inflateEnd");
    assert(fn_util_dzstd && fn_zstd_using_dict && fn_lz4_dict && fn_lz4 && fn_createDCtx && fn_createDStream &&
           fn_createDCtx_adv && fn_initStaticDCtx && fn_createDDict && fn_createDDict_ref && fn_createDDict_adv &&
           fn_freeDCtx && fn_freeDStream && fn_freeDDict && fn_reset && fn_initDStream && fn_initDStream_dd &&
           fn_loadDict && fn_refDDict && fn_refPrefix && fn_setParam && fn_dctx_dec && fn_ddict_dec &&
           fn_stream_dec && fn_simple_dec && fn_inf_init && fn_inf_init2 && fn_inf && fn_inf_rst &&
           fn_inf_rst2 && fn_inf_end);

    size_t n_rs, n_rm, n_zs, n_zm, n_dict, n_zd, n_zde, n_zlb, n_gz;
    uint8_t *raw_s = slurp("{tmp / 'raw_small.bin'}", &n_rs);
    uint8_t *raw_m = slurp("{tmp / 'raw_multi.bin'}", &n_rm);
    uint8_t *zstd_s = slurp("{tmp / 'zstd_small.bin'}", &n_zs);
    uint8_t *zstd_m = slurp("{tmp / 'zstd_multi.bin'}", &n_zm);
    uint8_t *dict_b = slurp("{tmp / 'dict.bin'}", &n_dict);
    uint8_t *zstd_d = slurp("{tmp / 'zstd_dict.bin'}", &n_zd);
    uint8_t *zstd_de = slurp("{tmp / 'zstd_dict_exp.bin'}", &n_zde);
    uint8_t *zlb = slurp("{tmp / 'zlib_stream.bin'}", &n_zlb);
    uint8_t *gzb = slurp("{tmp / 'gzip_stream.bin'}", &n_gz);
    uint8_t *out = calloc(1, n_rm + 64);

    // 1. Stateless nn::util::DecompressZstd
    uint32_t zr0 = atomic_load(&dm_gov_telem_line_.zstd_reads);
    assert(fn_util_dzstd(out, n_rs, zstd_s, n_zs, NULL, 0) == 1u);
    assert(memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&dm_gov_telem_line_.zstd_reads) == zr0 + 1u);
    assert(fn_util_dzstd(NULL, n_rs, zstd_s, n_zs, NULL, 0) == 0u);
    assert(fn_util_dzstd(out, 16, zstd_s, n_zs, NULL, 0) == 0u);
    g_enable_util_dzstd_fallback = 1;
    assert(fn_util_dzstd(out, 16, zstd_s, n_zs, NULL, 0) == 0u);
    assert(atomic_load(&g_orig_util_dzstd_calls) == 1u);

    // 2. Stateless ZSTD_decompress_usingDict (unmapped dctx -> TLS fast path; error -> orig fallback)
    ZSTD_DCtx *raw_unmapped = ZSTD_createDCtx();
    memset(out, 0, 64);
    size_t dr = fn_zstd_using_dict(raw_unmapped, out, 64, zstd_d, n_zd, dict_b, n_dict);
    assert(dr == n_zde && memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_using_dict_calls) == 0u);
    // Corrupt frame triggers fallback to orig
    uint8_t bad_z[8] = {{0x28, 0xB5, 0x2F, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF}};
    assert(ZSTD_isError(fn_zstd_using_dict(raw_unmapped, out, 64, bad_z, sizeof bad_z, dict_b, n_dict)));
    assert(atomic_load(&g_orig_zstd_using_dict_calls) == 1u);

    // 3. LZ4_decompress_safe_usingDict: external dict, boundary-crossing wrap + overlap, contiguous prefix dict, bounds errors
    {{
        const char *ext_dict = "ABCDEFGHIJKLMNO"; // 15 bytes
        // Token 0x12 (1 lit 'Z', match len = 2+4 = 6), off = 8 (1 in dst + 7 back into dict -> "IJKLMN")
        uint8_t blk1[] = {{0x12, 'Z', 0x08, 0x00, 0x10, '!'}};
        char d1[32] = {{0}};
        int r1 = fn_lz4_dict((const char *)blk1, d1, sizeof blk1, sizeof d1, ext_dict, 15);
        assert(r1 == 8 && memcmp(d1, "ZIJKLMN!", 8) == 0);
        // Boundary crossing with overlap: 1 lit 'X', off = 3 (2 back into dict: "NO", then wraps to dst "XNO...") len = 8
        uint8_t blk2[] = {{0x14, 'X', 0x03, 0x00, 0x00}};
        char d2[32] = {{0}};
        int r2 = fn_lz4_dict((const char *)blk2, d2, sizeof blk2, sizeof d2, ext_dict, 15);
        assert(r2 == 9 && memcmp(d2, "XNOXNOXNO", 9) == 0);
        // Contiguous prefix dict (dictStart + dictSize == dst)
        char contig[64];
        memcpy(contig, ext_dict, 15);
        int r3 = fn_lz4_dict((const char *)blk2, contig + 15, sizeof blk2, 32, contig, 15);
        assert(r3 == 9 && memcmp(contig + 15, "XNOXNOXNO", 9) == 0);
        // Out-of-bounds offset past dict fails cleanly
        uint8_t blk_oob[] = {{0x10, 'A', 0x20, 0x00, 0x00}};
        assert(fn_lz4_dict((const char *)blk_oob, d2, sizeof blk_oob, sizeof d2, ext_dict, 15) < 0);
        assert(fn_lz4_dict((const char *)blk1, d1, sizeof blk1, sizeof d1, NULL, 15) < 0);
        assert(fn_lz4_dict((const char *)blk1, d1, sizeof blk1, sizeof d1, ext_dict, -1) < 0);
        // Non-dict LZ4_decompress_safe unchanged
        uint8_t blk_plain[] = {{0x40, 'T', 'E', 'S', 'T'}};
        assert(fn_lz4((const char *)blk_plain, d1, sizeof blk_plain, sizeof d1) == 4 && memcmp(d1, "TEST", 4) == 0);
    }}

    // 4. Shadow-mapped stateful Zstd (createDCtx_advanced + DDict + refPrefix + loadDictionary + streaming + simpleArgs)
    ZSTD_customMem poisoned_cm = {{
        (ZSTD_allocFunction)(uintptr_t)0xdeadbeef00001111ull,
        (ZSTD_freeFunction)(uintptr_t)0xdeadbeef00002222ull,
        (void *)(uintptr_t)0xdeadbeef00003333ull,
    }};
    ZSTD_DCtx *gd = fn_createDCtx_adv(poisoned_cm);
    assert(gd != NULL);
    ZSTD_DDict *gdd = fn_createDDict_adv(dict_b, n_dict, ZSTD_dlm_byCopy, ZSTD_dct_rawContent, poisoned_cm);
    ZSTD_DDict *gdd_ref = fn_createDDict_ref(dict_b, n_dict);
    assert(gdd != NULL && gdd_ref != NULL);

    memset(out, 0, n_zde);
    assert(fn_ddict_dec(gd, out, 64, zstd_d, n_zd, gdd) == n_zde && memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_using_ddict_calls) == 0u);

    // refDDict + decompressDCtx
    assert(!ZSTD_isError(fn_refDDict(gd, gdd_ref)));
    memset(out, 0, n_zde);
    assert(fn_dctx_dec(gd, out, 64, zstd_d, n_zd) == n_zde && memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 0u);

    // refPrefix + decompressDCtx
    assert(!ZSTD_isError(fn_refPrefix(gd, dict_b, n_dict)));
    memset(out, 0, n_zde);
    assert(fn_dctx_dec(gd, out, 64, zstd_d, n_zd) == n_zde && memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 0u);

    // loadDictionary + decompressDCtx
    ZSTD_DStream *gds = fn_createDStream();
    assert(gds != NULL);
    ZSTD_DDict *gdd_plain = fn_createDDict(dict_b, n_dict);
    assert(gdd_plain != NULL);
    assert(!ZSTD_isError(fn_loadDict(gds, dict_b, n_dict)));
    memset(out, 0, n_zde);
    assert(fn_dctx_dec(gds, out, 64, zstd_d, n_zd) == n_zde && memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 0u);
    assert(fn_freeDDict(gdd_plain) == 0 && fn_freeDStream(gds) == 0);

    // Multi-chunk ZSTD_decompressStream & ZSTD_decompressStream_simpleArgs
    assert(!ZSTD_isError(fn_reset(gd, ZSTD_reset_session_and_parameters)));
    assert(!ZSTD_isError(fn_initDStream(gd)));
    memset(out, 0, n_rm);
    size_t in_off = 0, out_off = 0, sr = 1;
    while (sr > 0) {{
        size_t chunk_in = (n_zm - in_off) > 777 ? 777 : (n_zm - in_off);
        ZSTD_inBuffer inb = {{ zstd_m + in_off, chunk_in, 0 }};
        ZSTD_outBuffer outb = {{ out + out_off, (n_rm - out_off) > 1024 ? 1024 : (n_rm - out_off), 0 }};
        sr = fn_stream_dec(gd, &outb, &inb);
        assert(!ZSTD_isError(sr));
        in_off += inb.pos;
        out_off += outb.pos;
    }}
    assert(out_off == n_rm && memcmp(out, raw_m, n_rm) == 0);
    assert(atomic_load(&g_orig_zstd_stream_calls) == 0u);

    // ZSTD_decompressStream_simpleArgs with initDStream_usingDDict
    assert(!ZSTD_isError(fn_initDStream_dd(gd, gdd)));
    memset(out, 0, 64);
    size_t dp = 0, sp = 0;
    assert(fn_simple_dec(gd, out, 64, &dp, zstd_d, n_zd, &sp) == 0 && dp == n_zde && sp == n_zd);
    assert(memcmp(out, zstd_de, n_zde) == 0);
    assert(atomic_load(&g_orig_zstd_simple_calls) == 0u);

    // Tainted shadow falls back to orig; ZSTD_reset_session_and_parameters untaints it
    assert(ZSTD_isError(fn_setParam(gd, (ZSTD_dParameter)99999, 1)));
    memset(out, 0, n_rs);
    assert(fn_dctx_dec(gd, out, n_rs, zstd_s, n_zs) == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 1u);
    assert(!ZSTD_isError(fn_reset(gd, ZSTD_reset_session_and_parameters)));
    memset(out, 0, n_rs);
    assert(fn_dctx_dec(gd, out, n_rs, zstd_s, n_zs) == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 1u); // shadow hit again!

    // Unmapped DCtx falls back cleanly to orig
    memset(out, 0, n_rs);
    assert(fn_dctx_dec(raw_unmapped, out, n_rs, zstd_s, n_zs) == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == 2u);
    ZSTD_freeDCtx(raw_unmapped);

    assert(fn_freeDDict(gdd) == 0 && fn_freeDDict(gdd_ref) == 0 && fn_freeDCtx(gd) == 0);

    // 5. ZSTD_initStaticDCtx 32-slot bounded LRU ring (49 distinct workspaces -> 0 leaks, true LRU eviction)
    size_t ws_sz = ZSTD_estimateDCtxSize();
    uint8_t *ws_pool = aligned_alloc(16, 49 * ((ws_sz + 15) & ~(size_t)15));
    assert(ws_pool != NULL);
    size_t ws_stride = (ws_sz + 15) & ~(size_t)15;
    ZSTD_DCtx *statics[49];
    for (int i = 0; i < 48; i++) {{
        statics[i] = fn_initStaticDCtx(ws_pool + (size_t)i * ws_stride, ws_sz);
        assert(statics[i] != NULL);
    }}
    // Slots 16..47 are the 32 MRU static contexts: touching 16 promotes it above 17!
    uint64_t orig_before = atomic_load(&g_orig_zstd_dctx_calls);
    assert(fn_dctx_dec(statics[16], out, n_rs, zstd_s, n_zs) == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == orig_before); // slot 16 was a shadow HIT!
    // Slot 0 was evicted -> falls back cleanly to orig
    assert(fn_dctx_dec(statics[0], out, n_rs, zstd_s, n_zs) == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == orig_before + 1u);
    // Insert slot 48 -> evicts slot 17 (NOT slot 16, proving true LRU!)
    statics[48] = fn_initStaticDCtx(ws_pool + 48 * ws_stride, ws_sz);
    assert(statics[48] != NULL);
    assert(fn_dctx_dec(statics[16], out, n_rs, zstd_s, n_zs) == n_rs);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == orig_before + 1u); // slot 16 STILL hit!
    assert(fn_dctx_dec(statics[17], out, n_rs, zstd_s, n_zs) == n_rs);
    assert(atomic_load(&g_orig_zstd_dctx_calls) == orig_before + 2u); // slot 17 evicted -> orig!
    free(ws_pool);

    // 6. Shadow-mapped streaming Zlib (inflateInit_, inflateInit2_, multi-chunk inflate, inflateReset, inflateReset2, inflateEnd, unmapped fallback)
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    // Poisoned guest zalloc/zfree MUST NEVER be invoked by host shadow
    zs.zalloc = (alloc_func)(uintptr_t)0xdeadbeef00004444ull;
    zs.zfree = (free_func)(uintptr_t)0xdeadbeef00005555ull;
    assert(fn_inf_init2(&zs, 15, ZLIB_VERSION, (int)sizeof zs) == Z_OK);
    memset(out, 0, n_rm);
    size_t zin = 0, zout = 0;
    int zrc = Z_OK;
    while (zrc != Z_STREAM_END) {{
        size_t ci = (n_zlb - zin) > 257 ? 257 : (n_zlb - zin);
        size_t co = (n_rm + 16 - zout) > 521 ? 521 : (n_rm + 16 - zout);
        zs.next_in = zlb + zin;
        zs.avail_in = (uInt)ci;
        zs.next_out = out + zout;
        zs.avail_out = (uInt)co;
        zrc = fn_inf(&zs, Z_NO_FLUSH);
        assert(zrc == Z_OK || zrc == Z_STREAM_END || (zrc == Z_BUF_ERROR && zin < n_zlb));
        zin += ci - zs.avail_in;
        zout += co - zs.avail_out;
    }}
    assert(zout == n_rm && zs.total_out == n_rm && memcmp(out, raw_m, n_rm) == 0);
    assert(atomic_load(&g_orig_zlib_inflate_calls) == 0u);

    // inflateReset2 switches from zlib (15) to gzip (31)
    assert(fn_inf_rst2(&zs, 31) == Z_OK);
    memset(out, 0, n_rs);
    zs.next_in = gzb; zs.avail_in = (uInt)n_gz;
    zs.next_out = out; zs.avail_out = (uInt)n_rs;
    assert(fn_inf(&zs, Z_FINISH) == Z_STREAM_END && zs.total_out == n_rs && memcmp(out, raw_s, n_rs) == 0);
    assert(atomic_load(&g_orig_zlib_inflate_calls) == 0u);
    assert(fn_inf_rst(&zs) == Z_OK);
    assert(fn_inf_end(&zs) == Z_OK);

    // Unmapped z_stream falls back cleanly to orig
    z_stream unm;
    memset(&unm, 0, sizeof unm);
    assert(rz_init2(&unm, 15, ZLIB_VERSION, (int)sizeof unm) == Z_OK);
    memset(out, 0, n_rm);
    unm.next_in = zlb; unm.avail_in = (uInt)n_zlb;
    unm.next_out = out; unm.avail_out = (uInt)n_rm;
    assert(fn_inf(&unm, Z_FINISH) == Z_STREAM_END && memcmp(out, raw_m, n_rm) == 0);
    assert(atomic_load(&g_orig_zlib_inflate_calls) == 1u);
    rz_end(&unm);

    free(raw_s); free(raw_m); free(zstd_s); free(zstd_m);
    free(dict_b); free(zstd_d); free(zstd_de); free(zlb); free(gzb); free(out);
    puts("PASS: w59_compression_hle");
    return 0;
}}
'''
            out = _run_c(
                tmp,
                "t_w59_comp",
                code,
                extra_srcs=(HLE_C, zstd_obj),
                extra_flags=("-DDM_ZSTD=1", f"-I{ZSTD_DIR}", "-fsanitize=address,undefined", "-mllvm", "-asan-globals=0", "-lpthread"),
            )
            self.assertIn("PASS: w59_compression_hle", out)

    def test_accelerate_audio_vdsp_vs_standalone_neon_and_biquad(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "hle_audren_sv.c"

struct dm_flags g_flag;
uint64_t g_t0_ns;
__thread _Atomic int dm_host_work;
uint32_t hle_new_event(uint32_t *w) { if (w) *w = 1; return 2; }
uint32_t hle_dup_readable_handle(uint32_t h) { return h; }
int hle_signal_event_handle(uint32_t w) { (void)w; return 1; }
uint32_t sf_session(const char *n, sf_answer a, void *c, void (*cl)(void *)) { (void)n; (void)a; (void)c; (void)cl; return 1; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t ss) { (void)fn; (void)arg; (void)prio; (void)ss; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open(int ch) { (void)ch; return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t rev) { (void)p; (void)rev; return 0x10000; }

static void wr16s(uint8_t *p, int16_t v) { memcpy(p, &v, 2); }
static void wrf(uint8_t *p, float v) { memcpy(p, &v, 4); }
static uint32_t f32_bits(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static uint64_t xs64(uint64_t *s) { uint64_t x = *s; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return *s = x; }

static void ref_mix_add_nonfma(float *o, const float *src, float g, int S) {
#pragma STDC FP_CONTRACT OFF
    for (int i = 0; i < S; i++) o[i] = o[i] + src[i] * g;
}

static uint64_t fnv64(const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < n; i++) h = (h ^ b[i]) * 1099511628211ull;
    return h;
}

int main(void) {
    uint64_t rng = 0x59a0d10beef12345ull;

    // 1. sv_mix_add 0-ULP non-FMA parity across lengths and in-place aliasing (o == src)
    const int lens[] = {1, 3, 4, 7, 8, 15, 240, 243};
    for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        int S = lens[li];
        float o_got[256], o_ref[256], src[256];
        for (int i = 0; i < S; i++) {
            o_got[i] = o_ref[i] = (float)((int64_t)(xs64(&rng) % 65535) - 32768) * 0.125f;
            src[i] = (float)((int64_t)(xs64(&rng) % 65535) - 32768) * 0.375f;
        }
        if (S >= 4) { o_got[0] = o_ref[0] = NAN; o_got[1] = o_ref[1] = INFINITY; o_got[2] = o_ref[2] = -0.0f; }
        sv_mix_add(o_got, src, 0.70710677f, S);
        ref_mix_add_nonfma(o_ref, src, 0.70710677f, S);
        for (int i = 0; i < S; i++) {
            if (isnan(o_ref[i]) && isnan(o_got[i])) continue;
            assert(f32_bits(o_got[i]) == f32_bits(o_ref[i]));
        }
        // In-place o == src
        for (int i = 0; i < S; i++) o_got[i] = o_ref[i] = ((float)i - 120.5f) * 3.125f;
        sv_mix_add(o_got, o_got, 0.33333334f, S);
        ref_mix_add_nonfma(o_ref, o_ref, 0.33333334f, S);
        for (int i = 0; i < S; i++) assert(f32_bits(o_got[i]) == f32_bits(o_ref[i]));
    }

    // 2. sv_voice_mix_add & sv_voice_mix_add_ramp (constant + ramping)
    {
        float o1[243], o2[243], src[243];
        for (int i = 0; i < 243; i++) { o1[i] = o2[i] = (float)(i - 100); src[i] = (float)((i * 19) % 251 - 125); }
        sv_voice_mix_add(o1, src, 0.625f, 243);
        for (int i = 0; i < 243; i++) assert(fabsf(o1[i] - (o2[i] + src[i] * 0.625f)) <= 1e-4f);
        sv_voice_mix_add_ramp(o2, src, 0.25f, 0.75f, 243);
        float step = (0.75f - 0.25f) / 243.0f;
        for (int i = 0; i < 243; i++) {
            float ref = (float)(i - 100) + src[i] * (0.25f + step * (float)i);
            assert(fabsf(o2[i] - ref) <= 1e-3f);
        }
    }

    // 3. aux_read wrap-around bit-exactness
    {
        int32_t ring[256];
        for (int i = 0; i < 256; i++) ring[i] = (i - 128) * 12345;
        uint8_t info[0x80] = {0};
        wr32(info + 0x40, 200);
        float dst[243];
        aux_read(info, ring, 256, dst, 243, 5, 243);
        for (int i = 0; i < 243; i++) assert(f32_bits(dst[i]) == f32_bits((float)ring[(205 + i) % 256]));
        assert(rd32(info + 0x40) == (200 + 243) % 256);
    }

    // 4. 75-voice strided PCM16 (stereo + 6ch) & PCM8 (mono + stereo) native-rate decode + looping/chaining
    static int16_t pcm16_st[600 * 2];
    static int16_t pcm16_6ch[300 * 6];
    static int8_t pcm8_st[500 * 2];
    for (int i = 0; i < 600 * 2; i++) pcm16_st[i] = (int16_t)(((i * 53) % 4001) - 2000);
    for (int i = 0; i < 300 * 6; i++) pcm16_6ch[i] = (int16_t)(((i * 29) % 2001) - 1000);
    for (int i = 0; i < 500 * 2; i++) pcm8_st[i] = (int8_t)(((i * 11) % 127) - 63);

    sv_rnd *r = calloc(1, sizeof *r);
    assert(r != NULL);
    pthread_mutex_init(&r->mu, NULL);
    r->rate = 48000; r->samples = 240; r->nmixbuf = 2;
    r->nvoice = 75; r->ncr = 6; r->nmix = 1; r->nsink = 1;
    r->voice = calloc((size_t)r->nvoice, sizeof *r->voice);
    r->cr = calloc((size_t)r->ncr, CR_IN);
    r->mix = calloc(1, MIX_IN);
    r->sink = calloc(1, SINK_IN);
    r->mb = calloc((size_t)MIXBUF * (size_t)r->samples, sizeof(float));

    for (int c = 0; c < 6; c++) {
        uint8_t *cr = r->cr + (size_t)c * CR_IN;
        wrf(cr + 4, (c & 1) ? 0.01f : 0.02f);
        wrf(cr + 8, (c & 1) ? 0.02f : 0.01f);
        cr[0x64] = 1;
    }
    wrf(r->mix, 1.0f); wr32(r->mix + 4, 48000); wr32(r->mix + 8, 2); r->mix[0xc] = 1;
    wr32(r->mix + 0x10, 0); wr32(r->mix + 0x924, UNUSED_MIX); wr32(r->mix + 0x928, 0xffffffffu);
    r->sink[0] = 1; r->sink[1] = 1; wr32(r->sink + 0x120, 2); r->sink[0x124] = 0; r->sink[0x125] = 1;

    for (int vi = 0; vi < 75; vi++) {
        sv_voice *v = &r->voice[vi];
        v->inuse = 1; v->state = 0; v->valid[0] = 1;
        int mode = vi % 3;
        v->p[9] = 1; v->p[0xa] = 0;
        v->p[0xb] = (mode == 2) ? 1 : 2;
        wr32(v->p + 0xc, 48000);
        int nch = (mode == 0) ? 2 : (mode == 1) ? 6 : 2;
        wr32(v->p + 0x18, (uint32_t)nch);
        wrf(v->p + 0x1c, 1.0f);
        wrf(v->p + 0x20, 0.5f);
        wr32(v->p + 0x58, 0); wr32(v->p + 0x5c, 0xffffffffu);
        uint8_t *wb = v->p + 0x60;
        if (mode == 0) {
            wr64(wb, (uint64_t)(uintptr_t)pcm16_st); wr64(wb + 8, sizeof pcm16_st);
            wr32(wb + 0x10, (uint32_t)(vi % 50)); wr32(wb + 0x14, 300); wb[0x18] = 1; // looping
        } else if (mode == 1) {
            wr64(wb, (uint64_t)(uintptr_t)pcm16_6ch); wr64(wb + 8, sizeof pcm16_6ch);
            wr32(wb + 0x10, 0); wr32(wb + 0x14, 300); wb[0x18] = 0;
        } else {
            wr64(wb, (uint64_t)(uintptr_t)pcm8_st); wr64(wb + 8, sizeof pcm8_st);
            wr32(wb + 0x10, (uint32_t)(vi % 30)); wr32(wb + 0x14, 320); wb[0x18] = 1;
        }
        for (int c = 0; c < nch; c++) wr32(v->p + 0x140 + 4 * c, (uint32_t)c);
    }

    int16_t mix75_frames[3][FRAME_MAX * 2];
    memset(mix75_frames, 0, sizeof mix75_frames);
    for (int f = 0; f < 3; f++) sv_render(r, mix75_frames[f]);
    assert(sv_frame_loud(mix75_frames[0], 480) == 1);
    const char *out_path = getenv("W59_MIX75_OUT");
    if (out_path && *out_path) {
        FILE *fp = fopen(out_path, "wb");
        assert(fp != NULL);
        assert(fwrite(mix75_frames, sizeof mix75_frames, 1, fp) == 1);
        fclose(fp);
    }

    // 5. REV2+ per-voice 2-stage biquad filter (bypass, 1-stage, 2-stage cascaded, NaN sanitize, teardown)
    sv_voice bqv;
    memset(&bqv, 0, sizeof bqv);
    bqv.inuse = 1;
    // Identity stage 0 -> bypassed (output bit-exact)
    bqv.p[0x24] = 1;
    wr16s(bqv.p + 0x26, 16384); wr16s(bqv.p + 0x28, 0); wr16s(bqv.p + 0x2a, 0);
    wr16s(bqv.p + 0x2c, 0); wr16s(bqv.p + 0x2e, 0);
    assert(sv_biquad_stage_active(bqv.p + 0x24) == 0);

    // Stage 0: stable LPF (r=0.7, cos=0.8 -> a1=+1.12 [18350], a2=-0.49 [-8028], b=[1515,3031,1515])
    // Stage 1: stable LPF (r=0.5, cos=0.5 -> a1=+0.50 [8192],  a2=-0.25 [-4096], b=[3072,6144,3072])
    const int16_t st0[5] = {1515, 3031, 1515, 18350, -8028};
    const int16_t st1[5] = {3072, 6144, 3072, 8192, -4096};
    bqv.p[0x24] = 1;
    for (int k = 0; k < 5; k++) wr16s(bqv.p + 0x26 + 2 * k, st0[k]);
    bqv.p[0x30] = 1;
    for (int k = 0; k < 5; k++) wr16s(bqv.p + 0x32 + 2 * k, st1[k]);
    assert(sv_biquad_stage_active(bqv.p + 0x24) == 1 && sv_biquad_stage_active(bqv.p + 0x30) == 1);

    float vbuf[6][FRAME_MAX];
    memset(vbuf, 0, sizeof vbuf);
    uint8_t ch_used[6] = {1, 1, 0, 0, 0, 0};
    // Ch 0: unit impulse (10000.0f at s=0); Ch 1: sine wave
    double ref0[240], ref1[240];
    for (int s = 0; s < 240; s++) {
        vbuf[0][s] = (s == 0) ? 10000.0f : 0.0f;
        vbuf[1][s] = 8000.0f * sinf(2.0f * 3.14159265f * 440.0f * (float)s / 48000.0f);
        ref0[s] = vbuf[0][s];
        ref1[s] = vbuf[1][s];
    }
    // Analytical double-precision Switch DF1 reference (+a1*y1 + a2*y2)
    const int16_t *stages[2] = {st0, st1};
    double *refs[2] = {ref0, ref1};
    for (int c = 0; c < 2; c++) {
        for (int st = 0; st < 2; st++) {
            double b0 = stages[st][0] / 16384.0, b1 = stages[st][1] / 16384.0, b2 = stages[st][2] / 16384.0;
            double a1 = stages[st][3] / 16384.0, a2 = stages[st][4] / 16384.0;
            double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
            for (int s = 0; s < 240; s++) {
                double x = refs[c][s];
                double y = b0 * x + b1 * x1 + b2 * x2 + a1 * y1 + a2 * y2;
                x2 = x1; x1 = x; y2 = y1; y1 = y;
                refs[c][s] = y;
            }
        }
    }

    sv_voice_apply_biquad(&bqv, vbuf, 2, ch_used, 240);
    double max_err = 0.0;
    for (int s = 0; s < 240; s++) {
        double e0 = fabs((double)vbuf[0][s] - ref0[s]);
        double e1 = fabs((double)vbuf[1][s] - ref1[s]);
        if (e0 > max_err) max_err = e0;
        if (e1 > max_err) max_err = e1;
    }
    assert(max_err < 0.05); // < 0.05 out of 32768 (~1.5e-6 full scale)

    // NaN sanitization: feeding NAN resets delay state cleanly and leaves output finite
    vbuf[0][0] = NAN;
    for (int s = 1; s < 16; s++) vbuf[0][s] = 100.0f;
    sv_voice_apply_biquad(&bqv, vbuf, 2, ch_used, 16);
    for (int s = 0; s < 16; s++) assert(isfinite(vbuf[0][s]));

    sv_voice_bq_destroy(&bqv);
    // Clean teardown of 75-voice renderer
    for (int i = 0; i < r->nvoice; i++) sv_voice_bq_destroy(&r->voice[i]);
    free(r->voice); free(r->cr); free(r->mix); free(r->sink); free(r->mb);
    pthread_mutex_destroy(&r->mu);
    free(r);

    printf("MAX_BQ_ERR=%.6f PASS\n", max_err);
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w59_audio_") as td:
            tmp = Path(td)
            p_acc = tmp / "mix75_acc.bin"
            p_std = tmp / "mix75_std.bin"
            old_env = os.environ.get("W59_MIX75_OUT")
            try:
                os.environ["W59_MIX75_OUT"] = str(p_acc)
                out_acc = _run_c(
                    tmp,
                    "t_w59_audio_acc",
                    code,
                    extra_flags=("-DDM_ACCELERATE=1", "-fsanitize=address,undefined", "-framework", "Accelerate", "-lpthread", "-lm"),
                )
                os.environ["W59_MIX75_OUT"] = str(p_std)
                out_std = _run_c(
                    tmp,
                    "t_w59_audio_std",
                    code,
                    extra_flags=("-fsanitize=address,undefined", "-lpthread", "-lm"),
                )
            finally:
                if old_env is None:
                    os.environ.pop("W59_MIX75_OUT", None)
                else:
                    os.environ["W59_MIX75_OUT"] = old_env
            self.assertIn("PASS", out_acc)
            self.assertIn("PASS", out_std)
            b_acc = p_acc.read_bytes()
            b_std = p_std.read_bytes()
            self.assertEqual(len(b_acc), len(b_std))
            s_acc = struct.unpack(f"<{len(b_acc) // 2}h", b_acc)
            s_std = struct.unpack(f"<{len(b_std) // 2}h", b_std)
            max_diff = max(abs(a - b) for a, b in zip(s_acc, s_std))
            self.assertLessEqual(max_diff, 1, f"Accelerate vs standalone 75-voice max int16 diff={max_diff}")

    def test_libdeflate_oneshot_hle_and_mt_tls(self) -> None:
        raw_payload = bytes(
            ((i * 29 + (i >> 5)) & 0xFF) if (i % 11 < 3) else (0x41 + (i % 13))
            for i in range(192 * 1024)
        )
        zlib_stream = zlib.compress(raw_payload, 6)
        zlib_trailing = zlib_stream + b"\xDE\xAD\xBE\xEF"
        gzip_single = gzip.compress(raw_payload, compresslevel=6)
        gzip_a = gzip.compress(raw_payload[:65536], compresslevel=6)
        gzip_b = gzip.compress(raw_payload[65536:], compresslevel=6)
        gzip_multi = gzip_a + gzip_b
        co = zlib.compressobj(6, zlib.DEFLATED, -15)
        deflate_raw = co.compress(raw_payload) + co.flush()
        zlib_empty = zlib.compress(b"", 6)
        libdeflate_dir = REPO / "dm" / "third_party" / "libdeflate"
        ld_srcs = [
            libdeflate_dir / "lib" / rel
            for rel in (
                "utils.c",
                "adler32.c",
                "crc32.c",
                "deflate_decompress.c",
                "zlib_decompress.c",
                "gzip_decompress.c",
                "arm/cpu_features.c",
                "x86/cpu_features.c",
            )
        ]

        with tempfile.TemporaryDirectory(prefix="w59_libdeflate_") as td:
            tmp = Path(td)
            (tmp / "raw.bin").write_bytes(raw_payload)
            (tmp / "zlib.bin").write_bytes(zlib_stream)
            (tmp / "zlib_trail.bin").write_bytes(zlib_trailing)
            (tmp / "gzip_single.bin").write_bytes(gzip_single)
            (tmp / "gzip_multi.bin").write_bytes(gzip_multi)
            (tmp / "deflate.bin").write_bytes(deflate_raw)
            (tmp / "zlib_empty.bin").write_bytes(zlib_empty)

            ld_objs = []
            for s in ld_srcs:
                obj = tmp / f"ld_{s.parent.name}_{s.stem}.o"
                subprocess.run(
                    [
                        "clang",
                        "-O2",
                        "-g",
                        "-fvisibility=hidden",
                        "-fsanitize=address,undefined",
                        f"-I{libdeflate_dir}",
                        "-c",
                        str(s),
                        "-o",
                        str(obj),
                    ],
                    check=True,
                )
                ld_objs.append(obj)

            code = r'''
#define NX_DM_GOV_STRONG 1
#include <assert.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#include "hle.h"
#include "dm_gov.h"

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
uint64_t unimpl_stubs[4096];
uint64_t now_ns(void) { return 0; }
uint64_t guest_ticks(void) { return 0; }
void guest_clock_read_wait(void) {}
int dm_sdk_ounce(void) { return 0; }
void *hlecount_wrap(const char *k, const char *n, void *fn) { (void)k; (void)n; return fn; }
void thr_svc_enter(uint64_t *r, uint64_t a) { (void)r; (void)a; }
void thr_svc_leave(void) {}
void dm_spin_wait(uint64_t r, uint64_t a) { (void)r; (void)a; }
uint64_t svc_dispatch(int n, uint64_t *r, uint64_t a) { (void)n; (void)r; (void)a; return 0; }
void *guest_sym(const char *name) { (void)name; return NULL; }
static _Atomic uint64_t g_prep_calls;
void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; atomic_fetch_add(&g_prep_calls, 1); }

static void *swforce_lookup(const char *name) {
    unsigned long bytes = 0;
    const hle_force_ent *e = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &bytes);
    assert(e != NULL);
    for (size_t i = 0; i < bytes / sizeof *e; i++)
        if (e[i].name && strcmp(e[i].name, name) == 0) return e[i].fn;
    return NULL;
}

static uint8_t *slurp(const char *path, size_t *out_n) {
    FILE *f = fopen(path, "rb");
    assert(f);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    assert(sz >= 0);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)sz + 1);
    assert(b && fread(b, 1, (size_t)sz, f) == (size_t)sz);
    fclose(f);
    *out_n = (size_t)sz;
    return b;
}

typedef struct {
    unsigned (*dzlib)(void *, size_t, const void *, size_t, void *, size_t);
    const uint8_t *src;
    size_t src_n;
    const uint8_t *exp;
    size_t exp_n;
} thr_arg;

static void *worker(void *p) {
    thr_arg *a = (thr_arg *)p;
    uint8_t *out = malloc(a->exp_n);
    assert(out != NULL);
    for (int i = 0; i < 4; i++) {
        memset(out, 0, a->exp_n);
        assert(a->dzlib(out, a->exp_n, a->src, a->src_n, NULL, 0) == 1u);
        assert(memcmp(out, a->exp, a->exp_n) == 0);
    }
    free(out);
    return NULL;
}

int main(void) {
    unsigned (*fn_dzlib)(void *, size_t, const void *, size_t, void *, size_t) =
        swforce_lookup("_ZN2nn4util14DecompressZlibEPvmPKvmS1_m");
    unsigned (*fn_dgzip)(void *, size_t, const void *, size_t, void *, size_t) =
        swforce_lookup("_ZN2nn4util14DecompressGzipEPvmPKvmS1_m");
    unsigned (*fn_ddefl)(void *, size_t, const void *, size_t, void *, size_t) =
        swforce_lookup("_ZN2nn4util17DecompressDeflateEPvmPKvmS1_m");
    int (*fn_unc)(Bytef *, uLongf *, const Bytef *, uLong) = swforce_lookup("uncompress");
    int (*fn_unc2)(Bytef *, uLongf *, const Bytef *, uLong *) = swforce_lookup("uncompress2");
    assert(fn_dzlib && fn_dgzip && fn_ddefl && fn_unc && fn_unc2);

    size_t n_raw = 0, n_zlb = 0, n_zt = 0, n_gs = 0, n_gm = 0, n_df = 0, n_ze = 0;
    uint8_t *raw = slurp("raw.bin", &n_raw);
    uint8_t *zlb = slurp("zlib.bin", &n_zlb);
    uint8_t *zt = slurp("zlib_trail.bin", &n_zt);
    uint8_t *gs = slurp("gzip_single.bin", &n_gs);
    uint8_t *gm = slurp("gzip_multi.bin", &n_gm);
    uint8_t *df = slurp("deflate.bin", &n_df);
    uint8_t *ze = slurp("zlib_empty.bin", &n_ze);
    uint8_t *out = malloc(n_raw + 16);
    assert(out != NULL);

    // 1. DecompressZlib (normal + trailing bytes)
    memset(out, 0, n_raw);
    assert(fn_dzlib(out, n_raw, zlb, n_zlb, NULL, 0) == 1u);
    assert(memcmp(out, raw, n_raw) == 0);
    memset(out, 0, n_raw);
    assert(fn_dzlib(out, n_raw, zt, n_zt, NULL, 0) == 1u);
    assert(memcmp(out, raw, n_raw) == 0);

    // 2. DecompressGzip (single-member via libdeflate + concatenated multi-member fallback to libz)
    memset(out, 0, n_raw);
    assert(fn_dgzip(out, n_raw, gs, n_gs, NULL, 0) == 1u);
    assert(memcmp(out, raw, n_raw) == 0);
    memset(out, 0, n_raw);
    assert(fn_dgzip(out, n_raw, gm, n_gm, NULL, 0) == 1u);
    assert(memcmp(out, raw, n_raw) == 0);

    // 3. DecompressDeflate (raw deflate)
    memset(out, 0, n_raw);
    assert(fn_ddefl(out, n_raw, df, n_df, NULL, 0) == 1u);
    assert(memcmp(out, raw, n_raw) == 0);

    // 4. uncompress (valid, trailing bytes, empty payload, Z_BUF_ERROR, Z_DATA_ERROR)
    uLongf dlen = (uLongf)n_raw;
    memset(out, 0, n_raw);
    assert(fn_unc(out, &dlen, zlb, (uLong)n_zlb) == Z_OK && dlen == n_raw && memcmp(out, raw, n_raw) == 0);
    dlen = (uLongf)n_raw;
    memset(out, 0, n_raw);
    assert(fn_unc(out, &dlen, zt, (uLong)n_zt) == Z_OK && dlen == n_raw && memcmp(out, raw, n_raw) == 0);
    dlen = 16;
    assert(fn_unc(out, &dlen, ze, (uLong)n_ze) == Z_OK && dlen == 0);
    dlen = (uLongf)(n_raw - 1);
    assert(fn_unc(out, &dlen, zlb, (uLong)n_zlb) == Z_BUF_ERROR);
    uint8_t bad[16] = { 0x78, 0x9c, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 };
    dlen = 64;
    assert(fn_unc(out, &dlen, bad, sizeof bad) == Z_DATA_ERROR);

    // 5. uncompress2 (exact destLen and consumed sourceLen with trailing bytes)
    dlen = (uLongf)n_raw;
    uLong slen = (uLong)n_zt;
    memset(out, 0, n_raw);
    assert(fn_unc2(out, &dlen, zt, &slen) == Z_OK);
    assert(dlen == n_raw && slen == n_zlb && memcmp(out, raw, n_raw) == 0);

    // 6. Multi-threaded TLS decompressor reuse & destructor cleanup under ASan/UBSan
    pthread_t th[8];
    thr_arg arg = { fn_dzlib, zlb, n_zlb, raw, n_raw };
    for (int i = 0; i < 8; i++) assert(pthread_create(&th[i], NULL, worker, &arg) == 0);
    for (int i = 0; i < 8; i++) assert(pthread_join(th[i], NULL) == 0);

    assert(atomic_load(&g_prep_calls) >= 8u);
    free(raw); free(zlb); free(zt); free(gs); free(gm); free(df); free(ze); free(out);
    puts("PASS: w59_libdeflate_hle");
    return 0;
}
'''
            old_cwd = os.getcwd()
            try:
                os.chdir(tmp)
                out = _run_c(
                    tmp,
                    "t_w59_libdeflate",
                    code,
                    extra_srcs=(HLE_C, *ld_objs),
                    extra_flags=(
                        "-DDM_LIBDEFLATE=1",
                        f"-I{libdeflate_dir}",
                        "-fsanitize=address,undefined",
                        "-mllvm",
                        "-asan-globals=0",
                        "-lpthread",
                    ),
                )
            finally:
                os.chdir(old_cwd)
            self.assertIn("PASS: w59_libdeflate_hle", out)


if __name__ == "__main__":
    unittest.main()
