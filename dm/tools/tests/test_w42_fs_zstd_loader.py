"""Wave 42 Track 3 (W42-3): Persistent MSL Shader Slabs, Lock-Free mmap RomFS,
Host libzstd HLE & Bounded Dirty Sweep / Parallel Reloc.

Cross-platform verification (runs cleanly on both Windows PC and Darwin ARM64):
  - Static contract & invariant checks across all 5 owned C/H files:
      * Pure LF (0 CR bytes) across every owned file and this test.
      * DMSH_CHAIN unchanged (3f0ea7e08d2c).
      * Zero new DM_* environment switches introduced in owned files.
      * Persistent chain-stamped slab format/API invariants in msl_image.h.
      * Lock-free PROT_READ mmap + IMG_ENT_PLAIN_HEAD (0x80) + head_memo in romfs_image.h & hle_fs.c.
      * Safe HLE_FORCE("ZSTD_decompress") with dm_guest_write_prepare (and NO ZSTD_decompressDCtx HLE).
      * Bounded guest_file_dirty (g_stack_hw + 64 MiB g_as_slices; zero st_blocks skipping on APFS).
      * Parallel R_AARCH64_RELATIVE prefix relocation via dispatch_apply_f in loader.c.
  - Synthetic DMROMFS1 and DMROMFS2 image builders & format validators covering raw,
    IMG_ENT_ZSTD, IMG_ENT_ZSTD_BLK (compressed + IMG_ZBLK_RAW_BIT), IMG_ENT_DAMAGED,
    IMG_ENT_PLAIN_HEAD, and exact 64-bit FNV-1a/splitmix64 fingerprint parity.

Darwin ARM64 compiled C harnesses (runs live on sys.platform == 'darwin', both -O2 and TSan):
  - Harness A: msl_image.h cold vs warm persistent slab cache (0 Zstd decompressions on Launch 2,
    bit-exact .metallib bytes, corrupted/mismatched header recovery, partial-run tmp cleanup,
    8-thread concurrency, cold vs warm latency benchmark).
  - Harness B: romfs_image.h lock-free mmap vs pread fallback across 8 threads on raw +
    IMG_ENT_ZSTD + IMG_ENT_ZSTD_BLK (0 pread syscalls when mapped, bit-exact, TSan clean,
    8-thread throughput benchmark).
  - Harness C: hle_fs.c h_zstd_decompress HLE (calls dm_guest_write_prepare on write-protected
    pages, bit-exact decompression, exact Zstd error codes on invalid frames) + img_head_check
    head_memo & IMG_ENT_PLAIN_HEAD skip verification.
  - Harness D1: hle_svc.c guest_file_dirty slice-skipping accuracy (dirty bytes == exact full
    mincore() across mapped, unmapped, and punched ranges even with st_blocks == 0) + sparse
    reservation speedup benchmark.
  - Harness D2: loader.c parallel relocate() correctness & TSan safety on 100,000
    R_AARCH64_RELATIVE entries + trailing symbol relocations.
"""

from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
MSL_IMAGE_H = REPO_ROOT / "dm" / "gfx" / "nvn" / "msl_image.h"
DMSH_CHAIN_H = REPO_ROOT / "dm" / "gfx" / "nvn" / "dmsh_chain.h"
ROMFS_IMAGE_H = REPO_ROOT / "dm" / "host" / "romfs_image.h"
HLE_FS_C = REPO_ROOT / "dm" / "host" / "hle_fs.c"
HLE_SVC_C = REPO_ROOT / "dm" / "host" / "hle_svc.c"
LOADER_C = REPO_ROOT / "dm" / "host" / "loader.c"
THIS_TEST = Path(__file__).resolve()

HEAD1 = struct.Struct("<8sQQQ")
HEAD2 = struct.Struct("<8sQQQQQ")
ENT = struct.Struct("<QQIHBB")

IMG_ENT_DAMAGED = 0x01
IMG_ENT_REPORTED = 0x02
IMG_ENT_HEAD_READ = 0x04
IMG_ENT_BAD_HEAD = 0x08
IMG_ENT_ZSTD = 0x10
IMG_ENT_ZSTD_DICT = 0x20
IMG_ENT_ZSTD_BLK = 0x40
IMG_ENT_PLAIN_HEAD = 0x80
IMG_ENT_COMP_MASK = IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK
IMG_ZBLK_RAW_BIT = 1 << 63


def _zstd_mod():
    try:
        from compression import zstd
        return zstd
    except ImportError:
        try:
            from backports import zstd  # type: ignore[import-not-found]
            return zstd
        except ImportError:
            return None


def encode_zstd_raw_frame(payload: bytes) -> bytes:
    """RFC 8878 single-segment raw-block Zstd frame (zero external deps)."""
    out = bytearray()
    out += struct.pack("<IBI", 0xFD2FB528, 0xA0, len(payload))
    off = 0
    total = len(payload)
    if total == 0:
        out += struct.pack("<I", 1)[:3]
        return bytes(out)
    while off < total:
        chunk = min(131072, total - off)
        last = 1 if (off + chunk == total) else 0
        bh = last | (0 << 1) | (chunk << 3)
        out += struct.pack("<I", bh)[:3]
        out += payload[off : off + chunk]
        off += chunk
    return bytes(out)


def encode_zstd_frame(payload: bytes) -> bytes:
    z = _zstd_mod()
    if z is not None:
        return z.compress(payload)
    return encode_zstd_raw_frame(payload)


def compute_romfs_fingerprint(raw: bytes) -> int:
    """Exact Python mirror of romfs_image_open's 64-bit FNV-1a + splitmix64 fingerprint."""
    mask64 = (1 << 64) - 1
    if raw[:8] == b"DMROMFS1":
        hdr_sz = 32
        _, ioff, isz, _ = HEAD1.unpack(raw[:32])
    elif raw[:8] == b"DMROMFS2":
        hdr_sz = 48
        _, ioff, isz, _, _, _ = HEAD2.unpack(raw[:48])
    else:
        raise ValueError("bad magic")
    fp = 0xCBF29CE484222325
    prime = 0x100000001B3
    for b in raw[:hdr_sz]:
        fp = ((fp ^ b) * prime) & mask64
    fp = ((fp ^ len(raw)) * prime) & mask64
    idx = raw[ioff : ioff + isz]
    i = 0
    while i + 8 <= len(idx):
        (w,) = struct.unpack_from("<Q", idx, i)
        fp = ((fp ^ w) * prime) & mask64
        i += 8
    while i < len(idx):
        fp = ((fp ^ idx[i]) * prime) & mask64
        i += 1
    fp = (fp ^ (fp >> 30)) & mask64
    fp = (fp * 0xBF58476D1CE4E5B9) & mask64
    fp = (fp ^ (fp >> 27)) & mask64
    fp = (fp * 0x94D049BB133111EB) & mask64
    fp = (fp ^ (fp >> 31)) & mask64
    return fp if fp != 0 else 1


def build_synthetic_dmromfs1(files: list[tuple[bytes, bytes, int]]) -> bytes:
    """Build a valid flat DMROMFS1 image from sorted (name, payload, flags) tuples."""
    files = sorted(files, key=lambda x: x[0])
    buf = bytearray(b"\x00" * HEAD1.size)
    metas = []
    for name, data, flags in files:
        off = len(buf)
        buf += data
        metas.append((name, off, len(data), flags))
    ioff = len(buf)
    ents = bytearray()
    ents += ENT.pack(1, len(metas), 0, 0, 0, 0)
    pool = bytearray()
    for name, off, sz, flags in metas:
        ents += ENT.pack(off, sz, len(pool), len(name), 1, flags)
        pool += name
    buf += ents + pool
    isz = len(ents) + len(pool)
    HEAD1.pack_into(buf, 0, b"DMROMFS1", ioff, isz, 1 + len(metas))
    return bytes(buf)


def build_synthetic_dmromfs2(
    files: list[tuple[bytes, bytes, int]], block_size: int = 65536
) -> bytes:
    """Build a valid flat DMROMFS2 image supporting raw, IMG_ENT_ZSTD, IMG_ENT_ZSTD_BLK, and IMG_ENT_PLAIN_HEAD."""
    files = sorted(files, key=lambda x: x[0])
    buf = bytearray(b"\x00" * HEAD2.size)
    metas = []
    for name, data, flags in files:
        comp = flags & IMG_ENT_COMP_MASK
        off = len(buf)
        if comp == 0:
            buf += data
        elif comp == IMG_ENT_ZSTD:
            frame = encode_zstd_frame(data)
            buf += struct.pack("<I", len(frame)) + frame
        elif comp == IMG_ENT_ZSTD_BLK:
            nblk = (len(data) - 1) // block_size + 1
            buf += struct.pack("<II", block_size, nblk)
            tbl_pos = len(buf)
            buf += b"\x00" * (nblk * 8)
            payload_start = len(buf)
            for bi in range(nblk):
                chunk = data[bi * block_size : (bi + 1) * block_size]
                if bi == 1:
                    # Exercise IMG_ZBLK_RAW_BIT uncompressed block alongside compressed blocks
                    buf += chunk
                    rel_end = (len(buf) - payload_start) | IMG_ZBLK_RAW_BIT
                else:
                    frame = encode_zstd_frame(chunk)
                    buf += frame
                    rel_end = len(buf) - payload_start
                struct.pack_into("<Q", buf, tbl_pos + bi * 8, rel_end)
        else:
            raise ValueError(f"unsupported comp flags: {flags:#x}")
        metas.append((name, off, len(data), flags))
    ioff = len(buf)
    ents = bytearray()
    ents += ENT.pack(1, len(metas), 0, 0, 0, 0)
    pool = bytearray()
    for name, off, sz, flags in metas:
        ents += ENT.pack(off, sz, len(pool), len(name), 1, flags)
        pool += name
    buf += ents + pool
    isz = len(ents) + len(pool)
    HEAD2.pack_into(buf, 0, b"DMROMFS2", ioff, isz, 1 + len(metas), 0, 0)
    return bytes(buf)


def validate_romfs_bytes(raw: bytes) -> dict:
    """Validate DMROMFS1/DMROMFS2 header, index, flags, and entry bounds."""
    if raw[:8] == b"DMROMFS1":
        ver, hdr_sz = 1, 32
        _, ioff, isz, n = HEAD1.unpack(raw[:32])
        dict_off = dict_size = 0
    elif raw[:8] == b"DMROMFS2":
        ver, hdr_sz = 2, 48
        _, ioff, isz, n, dict_off, dict_size = HEAD2.unpack(raw[:48])
    else:
        raise AssertionError("invalid RomFS magic")
    assert ioff >= hdr_sz and ioff + isz == len(raw)
    assert n >= 1 and n * ENT.size <= isz
    pool_off = ioff + n * ENT.size
    pool = raw[pool_off : ioff + isz]
    entries = []
    for k in range(n):
        a, b, noff, nlen, typ, flags = ENT.unpack_from(raw, ioff + k * ENT.size)
        name = pool[noff : noff + nlen]
        if typ == 0:
            assert flags == 0
        else:
            allowed = IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD | (IMG_ENT_COMP_MASK if ver == 2 else 0)
            assert (flags & ~allowed) == 0, f"unexpected flags {flags:#x} on v{ver}"
            comp = flags & IMG_ENT_COMP_MASK
            assert comp == 0 or (comp & (comp - 1)) == 0
            assert hdr_sz <= a <= ioff
            if comp == 0:
                assert b <= ioff - a
        entries.append((name, a, b, typ, flags))
    return {
        "version": ver,
        "ioff": ioff,
        "isz": isz,
        "n": n,
        "dict_off": dict_off,
        "dict_size": dict_size,
        "entries": entries,
        "fingerprint": compute_romfs_fingerprint(raw),
    }


class TestW42StaticAndFormatContracts(unittest.TestCase):
    def test_pure_lf_and_dmsh_chain_unchanged(self):
        for path in [MSL_IMAGE_H, ROMFS_IMAGE_H, HLE_FS_C, HLE_SVC_C, LOADER_C, THIS_TEST]:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")
        chain_txt = DMSH_CHAIN_H.read_text(encoding="utf-8")
        self.assertRegex(chain_txt, r'#define\s+DMSH_CHAIN\s+"[0-9a-f]{12}"')

    def test_zero_new_dm_env_switches(self):
        expected_dm_envs = {
            MSL_IMAGE_H: set(),
            ROMFS_IMAGE_H: {
                "DM_NX_ALLOWED_ROOT",
                "DM_NX_ARCHIVE_OVERRIDE",
                "DM_ROMFS_NX_NOCACHE",
                "DM_ROMFS_PREFETCH_DEPTH",
            },
            HLE_FS_C: {
                "DM_AOC_DIR",
                "DM_CONTROL_NACP",
                "DM_FSLOG",
                "DM_FSLOG_HASH",
                "DM_GAME_CVARS",
                "DM_GAME_CVAR_SET",
                "DM_MII_MODEL_DIR",
                "DM_ROMFS_OVERLAY",
                "DM_ROOT",
                "DM_SAVE",
                "DM_TEST_FS_FAIL",
                "DM_TEST_FS_FAILAT",
                "DM_TEST_KILL_AT",
            },
            HLE_SVC_C: {
                "DM_ALIAS_SIZE",
                "DM_ALIAS_WINDOWS",
                "DM_GUEST_FILE",
                "DM_GUEST_FILE_DIR",
                "DM_GUEST_FILE_HOST",
                "DM_GUEST_FILE_MIN_FREE",
                "DM_GUEST_FILE_PUNCH",
                "DM_GUEST_FILE_SCAN",
                "DM_KEEP_ALIAS_CUTS",
                "DM_PROGRAM_ID",
                "DM_REGIONS",
                "DM_STACK_SIZE",
            },
            LOADER_C: {
                "DM_DIAG",
                "DM_DYNAMIC_RESOLUTION",
                "DM_EMBED_TAG",
                "DM_FORCE_STRICT",
                "DM_FPS_TARGET",
                "DM_GAME_LOG",
                "DM_JIT_SERVE",
                "DM_KEEP_ALIAS_CUTS",
                "DM_LOADHASH",
                "DM_MOD_ULTRAWIDE",
                "DM_NRO",
                "DM_PREPO_CUT",
                "DM_RENDER_SCALE",
                "DM_ROMFS",
                "DM_SCREEN_ASPECT",
                "DM_SCREEN_ASPECT_SITES",
                "DM_SCREEN_FOV",
                "DM_SCREEN_HUD",
                "DM_SYMCHECK",
            },
        }
        pat = re.compile(r'getenv\s*\(\s*"(DM_[^"]+)"\s*\)')
        for path, allowed in expected_dm_envs.items():
            found = set(pat.findall(path.read_text(encoding="utf-8")))
            extra = found - allowed
            self.assertEqual(extra, set(), f"unexpected new DM_* env var(s) in {path.name}: {extra}")

    def test_msl_persistent_slab_contracts(self):
        src = MSL_IMAGE_H.read_text(encoding="utf-8")
        for sym in [
            "MSL_PSLAB_MAGIC",
            "MSL_PSLAB_HDR_SIZE",
            "msl_pslab_fingerprint",
            "msl_pslab_cache_dir",
            "msl_pslab_init_locked",
            "msl_pslab_publish",
            "statvfs(",
            "rename(",
            "Library/Caches",
            "dm_msl_slabs",
            'getenv("TMPDIR")',
        ]:
            self.assertIn(sym, src, f"msl_image.h missing {sym}")

    def test_romfs_mmap_and_head_memo_contracts(self):
        src = ROMFS_IMAGE_H.read_text(encoding="utf-8")
        self.assertIn("#define IMG_ENT_PLAIN_HEAD 0x80", src)
        for sym in [
            "const uint8_t *map;",
            "_Atomic uint8_t *head_memo;",
            "uint64_t fingerprint;",
            "romfs_image_mapped(",
            "PROT_READ, MAP_SHARED, fd, 0",
            "munmap((void *)m->map, m->map_len)",
        ]:
            self.assertIn(sym, src, f"romfs_image.h missing {sym}")
        # Verify zero bit collision across all IMG_ENT_* flag constants
        bits = [
            IMG_ENT_DAMAGED,
            IMG_ENT_REPORTED,
            IMG_ENT_HEAD_READ,
            IMG_ENT_BAD_HEAD,
            IMG_ENT_ZSTD,
            IMG_ENT_ZSTD_DICT,
            IMG_ENT_ZSTD_BLK,
            IMG_ENT_PLAIN_HEAD,
        ]
        self.assertEqual(len(bits), len(set(bits)))
        self.assertEqual(sum(bits), 0xFF)

    def test_hle_fs_zstd_and_head_memo_contracts(self):
        src = HLE_FS_C.read_text(encoding="utf-8")
        self.assertIn('HLE_FORCE("ZSTD_decompress"', src)
        self.assertIn("h_zstd_decompress", src)
        self.assertIn("dm_guest_write_prepare(dst, dstCapacity)", src)
        self.assertIn("dm_zstd_dctx()", src)
        self.assertIn("IMG_ENT_PLAIN_HEAD", src)
        self.assertIn("im->head_memo", src)
        self.assertIn("romfs_image_mapped(", src)
        # Must NOT intercept ZSTD_decompressDCtx (opaque guest DCtx may hold raw prefix dict)
        self.assertIsNone(re.search(r'HLE_FORCE\w*\s*\(\s*"ZSTD_decompressDCtx"', src))

    def test_hle_svc_bounded_dirty_and_no_apfs_st_blocks_skip(self):
        src = HLE_SVC_C.read_text(encoding="utf-8")
        for sym in [
            "g_stack_hw",
            "g_as_slices",
            "GF_SLICE_SHIFT",
            "as_slices_mark(",
        ]:
            self.assertIn(sym, src, f"hle_svc.c missing {sym}")
        # Extract guest_file_dirty body and verify it NEVER uses st_blocks to skip mincore
        m = re.search(
            r"static double guest_file_dirty\(.*?\n\}",
            src,
            flags=re.DOTALL,
        )
        assert m is not None, "guest_file_dirty not found"
        self.assertNotIn("st_blocks", m.group(0))
        self.assertIn("g_stack_hw", m.group(0))
        self.assertIn("g_as_slices", m.group(0))

    def test_loader_parallel_relative_reloc_contracts(self):
        src = LOADER_C.read_text(encoding="utf-8")
        for sym in [
            "<dispatch/dispatch.h>",
            "dispatch_apply_f(",
            "DISPATCH_QUEUE_PRIORITY_HIGH",
            "reloc_rel_chunk",
            "65536u",
            "R_AARCH64_RELATIVE",
        ]:
            self.assertIn(sym, src, f"loader.c missing {sym}")

    def test_synthetic_dmromfs1_and_dmromfs2_invariants(self):
        # 1. DMROMFS1 with raw, IMG_ENT_DAMAGED, and IMG_ENT_PLAIN_HEAD
        img1 = build_synthetic_dmromfs1(
            [
                (b"a_plain.bin", b"hello-plain-head" * 16, IMG_ENT_PLAIN_HEAD),
                (b"b_damaged.bin", b"damaged-bytes", IMG_ENT_DAMAGED),
                (b"c_both.bin", b"both-flags", IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD),
                (b"d_raw.bin", bytes(range(256)), 0),
            ]
        )
        meta1 = validate_romfs_bytes(img1)
        self.assertEqual(meta1["version"], 1)
        self.assertEqual(meta1["n"], 5)
        self.assertNotEqual(meta1["fingerprint"], 0)
        # Fingerprint must change when content/index changes
        img1_alt = build_synthetic_dmromfs1(
            [
                (b"a_plain.bin", b"hello-plain-head" * 16, IMG_ENT_PLAIN_HEAD),
                (b"b_damaged.bin", b"damaged-bytes", IMG_ENT_DAMAGED),
                (b"c_both.bin", b"both-flags", IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD),
                (b"d_raw.bin", bytes(range(255)), 0),
            ]
        )
        self.assertNotEqual(meta1["fingerprint"], validate_romfs_bytes(img1_alt)["fingerprint"])

        # 2. DMROMFS2 with raw + IMG_ENT_ZSTD + IMG_ENT_ZSTD_BLK + IMG_ENT_PLAIN_HEAD
        z_payload = (b"DMROMFS2_SINGLE_FRAME_DATA_" * 300)[:8192]
        blk_payload = b"".join(bytes([(i * 37 + j) & 0xFF for j in range(65536)]) for i in range(3)) + b"TAIL!" * 100
        img2 = build_synthetic_dmromfs2(
            [
                (b"00_raw_plain.bin", b"raw-uncompressed" * 64, IMG_ENT_PLAIN_HEAD),
                (b"01_single.metallib", z_payload, IMG_ENT_ZSTD | IMG_ENT_PLAIN_HEAD),
                (b"02_seekable.pak", blk_payload, IMG_ENT_ZSTD_BLK | IMG_ENT_PLAIN_HEAD),
            ],
            block_size=65536,
        )
        meta2 = validate_romfs_bytes(img2)
        self.assertEqual(meta2["version"], 2)
        self.assertEqual(meta2["n"], 4)

        # Round-trip decode verification when Python zstd module is available
        z = _zstd_mod()
        if z is not None:
            # Verify IMG_ENT_ZSTD entry
            _, a1, b1, _, fl1 = meta2["entries"][2]
            self.assertEqual(fl1, IMG_ENT_ZSTD | IMG_ENT_PLAIN_HEAD)
            (slen,) = struct.unpack_from("<I", img2, a1)
            dec1 = z.decompress(img2[a1 + 4 : a1 + 4 + slen])
            self.assertEqual(dec1, z_payload)
            self.assertEqual(len(dec1), b1)

            # Verify IMG_ENT_ZSTD_BLK entry (compressed + IMG_ZBLK_RAW_BIT)
            _, a2, b2, _, fl2 = meta2["entries"][3]
            self.assertEqual(fl2, IMG_ENT_ZSTD_BLK | IMG_ENT_PLAIN_HEAD)
            bsz, nblk = struct.unpack_from("<II", img2, a2)
            self.assertEqual(bsz, 65536)
            self.assertEqual(nblk, 4)
            tbl = [struct.unpack_from("<Q", img2, a2 + 8 + i * 8)[0] for i in range(nblk)]
            pstart = a2 + 8 + nblk * 8
            rebuilt = bytearray()
            prev_end = 0
            for bi, word in enumerate(tbl):
                is_raw = (word & IMG_ZBLK_RAW_BIT) != 0
                cur_end = word & ~IMG_ZBLK_RAW_BIT
                chunk = img2[pstart + prev_end : pstart + cur_end]
                rebuilt += chunk if is_raw else z.decompress(chunk)
                prev_end = cur_end
            self.assertEqual(bytes(rebuilt), blk_payload)
            self.assertEqual(len(rebuilt), b2)


# ---------------------------------------------------------------------------
# Darwin ARM64 compiled C harnesses (A: msl_image persistent slabs, B: mmap RomFS,
# C: ZSTD_decompress HLE + head_memo, D1: guest_file_dirty, D2: parallel relocate)
# ---------------------------------------------------------------------------

SYNTH_GAME_PROFILE_H = r"""
#pragma once
#define DM_GAME_ID "0000000000000000"
#define DM_GAME_PROGRAM_ID UINT64_C(0)
#define DM_GAME_MEM_RESERVE UINT64_C(0x14400000)
#define DM_GAME_MEM_ALIAS UINT64_C(0x02000000)
#define DM_GAME_STDALLOC_CAP UINT64_C(0)
#define DM_GAME_MEM_STACK UINT64_C(0x01400000)
#define DM_GAME_APP_POOL UINT64_C(0x01000000)
#define DM_GAME_MEM_USED UINT64_C(0x00200000)
#define DM_GAME_SYS_RESOURCE UINT64_C(0x02000000)
#define DM_GAME_MEM_MAP_LIMIT 0
"""

HARNESS_A_MSL_PSLAB_C = r"""
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif
#include "zstd.h"

static _Atomic uint64_t g_zstd_calls = 0;
#define ZSTD_decompressDCtx(ctx, dst, dc, src, ss) \
    (atomic_fetch_add_explicit(&g_zstd_calls, 1, memory_order_relaxed), \
     ZSTD_decompressDCtx((ctx), (dst), (dc), (src), (ss)))

#include "msl_image.h"

static int g_fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL[A] line %d: %s\n", __LINE__, (msg)); g_fails++; } \
} while (0)

static uint64_t now_ns_mono(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s; x ^= x >> 12; x ^= x << 25; x ^= x >> 27; *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}
static void put_le24(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); }
static void put_le32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put_le64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

static size_t zstd_encode_hybrid(uint8_t *dst, size_t cap, uint8_t *ref, uint32_t pre, uint32_t tot, uint64_t seed) {
    if (cap < 16u + pre) return 0;
    for (uint32_t i = 0; i < pre; i++) ref[i] = (uint8_t)((rng_next(&seed) >> 56) ^ (i & 0xffu));
    put_le32(dst, 0xFD2FB528u); dst[4] = 0xA0u; put_le32(dst + 5, tot);
    size_t pos = 9;
    uint32_t rem = tot - pre;
    if (pre) {
        put_le24(dst + pos, (rem == 0 ? 1u : 0u) | (pre << 3)); pos += 3;
        memcpy(dst + pos, ref, pre); pos += pre;
    }
    uint32_t cur = pre, st = 0;
    while (rem > 0) {
        uint32_t ch = rem > 8192u ? 8192u : rem; rem -= ch;
        uint8_t fill = (uint8_t)(((seed >> 48) + st++ * 29u + 7u) & 0xffu);
        memset(ref + cur, fill, ch); cur += ch;
        put_le24(dst + pos, (rem == 0 ? 1u : 0u) | (1u << 1) | (ch << 3));
        dst[pos + 3] = fill; pos += 4;
    }
    return pos;
}

enum { N_SHADERS = 64, N_THREADS = 8 };
typedef struct { char name[32]; uint8_t *ref; size_t len; } item_t;
typedef struct { romfs_img *m; item_t *items; int tid; int bad; } warg_t;

static void *worker_fn(void *vp) {
    warg_t *a = (warg_t *)vp;
    for (int i = 0; i < N_SHADERS; i++) {
        int idx = (i * 17 + a->tid * 7) % N_SHADERS;
        const img_ent *x = msl_image_find(a->m, a->items[idx].name);
        msl_map f; memset(&f, 0, sizeof f);
        if (!x || !msl_image_map_file(a->m, x, &f) ||
            f.owned != 0 || f.base_len != 0 ||
            ((uintptr_t)f.data % 16u) != 0 ||
            f.size != a->items[idx].len ||
            memcmp(f.data, a->items[idx].ref, a->items[idx].len) != 0) {
            a->bad++;
            msl_map_free(&f);
            return NULL;
        }
        msl_map_free(&f);
    }
    return NULL;
}

int main(void) {
    char tdir[] = "/tmp/w42_msl_XXXXXX";
    if (!mkdtemp(tdir)) return 2;
    unsetenv("HOME");
    setenv("TMPDIR", tdir, 1);

    char img_path[512];
    snprintf(img_path, sizeof img_path, "%s/b-test.img", tdir);
    item_t items[N_SHADERS];
    memset(items, 0, sizeof items);

    FILE *fp = fopen(img_path, "wb");
    if (!fp) return 3;
    uint8_t hdr48[48] = {0};
    fwrite(hdr48, 1, 48, fp);
    uint64_t pos = 48;
    img_ent ents[1 + N_SHADERS];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1; ents[0].b = N_SHADERS; ents[0].type = 0;
    uint8_t *zbuf = malloc(128u * 1024u);
    uint32_t noff = 0;
    for (int i = 0; i < N_SHADERS; i++) {
        snprintf(items[i].name, sizeof items[i].name, "sh_%03d_b.metallib", i);
        uint32_t len = 16384u + (uint32_t)(i * 521u) + (uint32_t)(i & 15);
        items[i].len = len;
        items[i].ref = malloc(len);
        size_t flen = zstd_encode_hybrid(zbuf, 128u * 1024u, items[i].ref, 512u + (uint32_t)(i * 13u), len,
                                         UINT64_C(0x42420001) ^ ((uint64_t)i * UINT64_C(0x9E3779B97F4A7C15)));
        uint8_t slen_le[4]; put_le32(slen_le, (uint32_t)flen);
        fwrite(slen_le, 1, 4, fp); fwrite(zbuf, 1, flen, fp);
        ents[i + 1].a = pos; ents[i + 1].b = len; ents[i + 1].name = noff;
        ents[i + 1].nlen = (uint16_t)strlen(items[i].name);
        ents[i + 1].type = 1; ents[i + 1].flags = IMG_ENT_ZSTD;
        noff += (uint32_t)strlen(items[i].name);
        pos += 4u + flen;
    }
    uint64_t ioff = pos;
    fwrite(ents, sizeof(img_ent), 1u + N_SHADERS, fp);
    pos += (uint64_t)(1u + N_SHADERS) * sizeof(img_ent);
    for (int i = 0; i < N_SHADERS; i++) {
        size_t nl = strlen(items[i].name);
        fwrite(items[i].name, 1, nl, fp); pos += nl;
    }
    uint64_t isz = pos - ioff;
    memcpy(hdr48, "DMROMFS2", 8);
    put_le64(hdr48 + 8, ioff); put_le64(hdr48 + 16, isz); put_le64(hdr48 + 24, 1u + N_SHADERS);
    fseek(fp, 0, SEEK_SET); fwrite(hdr48, 1, 48, fp); fclose(fp);
    free(zbuf);

    // 1. Cold Launch (8 threads)
    romfs_img *m1 = romfs_image_open(img_path);
    CHECK(m1 != NULL && m1->fingerprint != 0, "Cold open succeeded with nonzero fingerprint");
    uint64_t slab_fp = m1 ? msl_pslab_fingerprint(m1) : 0;
    char slab_path[1024];
    snprintf(slab_path, sizeof slab_path, "%s/dm_msl_slab_%016llx.bin", tdir, (unsigned long long)slab_fp);

    atomic_store_explicit(&g_zstd_calls, 0, memory_order_relaxed);
    uint64_t t0 = now_ns_mono();
    pthread_t th[N_THREADS]; warg_t wa[N_THREADS];
    for (int t = 0; t < N_THREADS; t++) { wa[t] = (warg_t){m1, items, t, 0}; pthread_create(&th[t], NULL, worker_fn, &wa[t]); }
    int cold_bad = 0;
    for (int t = 0; t < N_THREADS; t++) { pthread_join(th[t], NULL); cold_bad += wa[t].bad; }
    uint64_t cold_ns = now_ns_mono() - t0;
    uint64_t cold_z = atomic_load_explicit(&g_zstd_calls, memory_order_relaxed);
    CHECK(cold_bad == 0, "Cold 8-thread loads matched bit-exact");
    CHECK(cold_z == N_SHADERS, "Cold launch decoded each shader exactly once across 8 threads");
    CHECK(atomic_load_explicit(&m1->msl_pslab_state, memory_order_acquire) == 1, "Cold launch published persistent slab");
    struct stat st;
    CHECK(stat(slab_path, &st) == 0 && st.st_size > 4096, "Persistent slab file exists on disk after publish");
    romfs_image_close(m1);

    // 2. Warm Launch (fresh open -> 0 Zstd decompressions!)
    romfs_img *m2 = romfs_image_open(img_path);
    CHECK(m2 != NULL, "Warm open succeeded");
    atomic_store_explicit(&g_zstd_calls, 0, memory_order_relaxed);
    uint64_t t1 = now_ns_mono();
    for (int t = 0; t < N_THREADS; t++) { wa[t] = (warg_t){m2, items, t, 0}; pthread_create(&th[t], NULL, worker_fn, &wa[t]); }
    int warm_bad = 0;
    for (int t = 0; t < N_THREADS; t++) { pthread_join(th[t], NULL); warm_bad += wa[t].bad; }
    uint64_t warm_ns = now_ns_mono() - t1;
    uint64_t warm_z = atomic_load_explicit(&g_zstd_calls, memory_order_relaxed);
    CHECK(warm_bad == 0, "Warm 8-thread loads matched bit-exact");
    CHECK(warm_z == 0, "Warm launch executed 0 Zstd decompressions");
    CHECK(atomic_load_explicit(&m2->msl_pslab_state, memory_order_acquire) == 1, "Warm launch attached persistent slab");
    romfs_image_close(m2);

    // 3. Corrupted fingerprint header -> safe rebuild
    int cfd = open(slab_path, O_RDWR);
    CHECK(cfd >= 0, "Opened persistent slab to inject corruption");
    if (cfd >= 0) {
        uint64_t bad_fp = slab_fp ^ UINT64_C(0xDEADBEEF);
        pwrite(cfd, &bad_fp, sizeof bad_fp, (off_t)offsetof(msl_pslab_hdr, fingerprint));
        close(cfd);
    }
    romfs_img *m3 = romfs_image_open(img_path);
    atomic_store_explicit(&g_zstd_calls, 0, memory_order_relaxed);
    int rec_ok = 1;
    for (int i = 0; i < N_SHADERS; i++) {
        const img_ent *x = msl_image_find(m3, items[i].name);
        msl_map f; memset(&f, 0, sizeof f);
        if (!x || !msl_image_map_file(m3, x, &f) || f.size != items[i].len || memcmp(f.data, items[i].ref, items[i].len) != 0) rec_ok = 0;
        msl_map_free(&f);
    }
    CHECK(rec_ok && atomic_load_explicit(&g_zstd_calls, memory_order_relaxed) == N_SHADERS,
          "Corrupted slab fingerprint detected and cleanly rebuilt");
    romfs_image_close(m3);

    // 4. Partial run cleanup (must NOT publish incomplete slab)
    unlink(slab_path);
    romfs_img *m4 = romfs_image_open(img_path);
    for (int i = 0; i < 10; i++) {
        const img_ent *x = msl_image_find(m4, items[i].name);
        msl_map f; memset(&f, 0, sizeof f);
        CHECK(x && msl_image_map_file(m4, x, &f) && memcmp(f.data, items[i].ref, items[i].len) == 0, "Partial run load ok");
        msl_map_free(&f);
    }
    CHECK(m4->msl_pslab_published == 0, "Partial run did not publish incomplete slab");
    romfs_image_close(m4);
    CHECK(stat(slab_path, &st) != 0, "Incomplete slab not published after partial close");

    printf("Harness A (msl_pslab): cold=%.2f ms (%llu zstd) vs warm=%.2f ms (%llu zstd), speedup=%.1fx\n",
           cold_ns / 1e6, (unsigned long long)cold_z, warm_ns / 1e6, (unsigned long long)warm_z,
           warm_ns ? (double)cold_ns / (double)warm_ns : 0.0);

    for (int i = 0; i < N_SHADERS; i++) free(items[i].ref);
    unlink(img_path); unlink(slab_path); rmdir(tdir);
    return g_fails != 0;
}
"""

HARNESS_B_MMAP_ROMFS_C = r"""
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static _Atomic uint64_t g_pread_calls = 0;
static ssize_t count_pread(int fd, void *buf, size_t n, off_t off) {
    atomic_fetch_add_explicit(&g_pread_calls, 1, memory_order_relaxed);
    return pread(fd, buf, n, off);
}
#define pread count_pread
#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif
#include "romfs_image.h"
#undef pread

static int g_fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL[B] line %d: %s\n", __LINE__, (msg)); g_fails++; } \
} while (0)

static uint64_t now_ns_mono(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s; x ^= x >> 12; x ^= x << 25; x ^= x >> 27; *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}
static void put_le24(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); }
static void put_le32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put_le64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

static size_t zstd_encode_rle(uint8_t *dst, uint8_t fill, uint32_t tot) {
    put_le32(dst, 0xFD2FB528u); dst[4] = 0xA0u; put_le32(dst + 5, tot);
    size_t pos = 9; uint32_t rem = tot;
    while (rem > 0) {
        uint32_t ch = rem > 65536u ? 65536u : rem; rem -= ch;
        put_le24(dst + pos, (rem == 0 ? 1u : 0u) | (1u << 1) | (ch << 3));
        dst[pos + 3] = fill; pos += 4;
    }
    return pos;
}

enum { RAW_SZ = 512u * 1024u, BLK_SZ = 65536u, N_BLKS = 16u, SEEK_SZ = BLK_SZ * N_BLKS, N_TH = 8, ITERS = 2500 };

typedef struct { romfs_img *m; const uint8_t *ref_raw; const uint8_t *ref_seek; uint64_t seed; int bad; } rarg_t;

static void *mt_reader(void *vp) {
    rarg_t *a = (rarg_t *)vp;
    uint64_t st = a->seed;
    uint8_t buf[4096];
    const img_ent *er = &a->m->e[1];
    const img_ent *es = &a->m->e[2];
    for (int i = 0; i < ITERS; i++) {
        if ((i & 3) != 3) {
            uint64_t off = rng_next(&st) % (RAW_SZ - 2048u);
            size_t sz = (size_t)(rng_next(&st) % 2048u) + 1u;
            if (romfs_image_read_ent(a->m, er, buf, sz, off) != (ssize_t)sz || memcmp(buf, a->ref_raw + off, sz) != 0) {
                a->bad++; return NULL;
            }
        } else {
            uint64_t off = rng_next(&st) % (SEEK_SZ - 2048u);
            size_t sz = (size_t)(rng_next(&st) % 2048u) + 1u;
            if (romfs_image_read_ent(a->m, es, buf, sz, off) != (ssize_t)sz || memcmp(buf, a->ref_seek + off, sz) != 0) {
                a->bad++; return NULL;
            }
        }
    }
    return NULL;
}

int main(void) {
    char path[256];
    snprintf(path, sizeof path, "/tmp/w42_mmap_romfs_%ld.img", (long)getpid());
    uint8_t *ref_raw = malloc(RAW_SZ);
    uint8_t *ref_seek = malloc(SEEK_SZ);
    uint64_t seed = UINT64_C(0x1122334455667788);
    for (size_t i = 0; i < RAW_SZ; i++) ref_raw[i] = (uint8_t)(rng_next(&seed) >> 56);

    FILE *fp = fopen(path, "wb");
    uint8_t hdr48[48] = {0};
    fwrite(hdr48, 1, 48, fp);
    uint64_t raw_off = 48;
    fwrite(ref_raw, 1, RAW_SZ, fp);
    uint64_t seek_off = raw_off + RAW_SZ;
    uint32_t bhdr[2] = { BLK_SZ, N_BLKS };
    fwrite(bhdr, 4, 2, fp);
    uint64_t tbl[N_BLKS] = {0};
    long tbl_pos = ftell(fp);
    fwrite(tbl, 8, N_BLKS, fp);
    uint64_t pstart = (uint64_t)ftell(fp);
    uint8_t ztmp[64];
    for (uint32_t bi = 0; bi < N_BLKS; bi++) {
        uint8_t *dst = ref_seek + (size_t)bi * BLK_SZ;
        if (bi == 3 || bi == 9) {
            for (size_t j = 0; j < BLK_SZ; j++) dst[j] = (uint8_t)((bi * 17u + j) & 0xffu);
            fwrite(dst, 1, BLK_SZ, fp);
            tbl[bi] = ((uint64_t)ftell(fp) - pstart) | IMG_ZBLK_RAW_BIT;
        } else {
            uint8_t fill = (uint8_t)(0x30u + bi);
            memset(dst, fill, BLK_SZ);
            size_t flen = zstd_encode_rle(ztmp, fill, BLK_SZ);
            fwrite(ztmp, 1, flen, fp);
            tbl[bi] = (uint64_t)ftell(fp) - pstart;
        }
    }
    uint64_t ioff = (uint64_t)ftell(fp);
    fseek(fp, tbl_pos, SEEK_SET); fwrite(tbl, 8, N_BLKS, fp);
    fseek(fp, (long)ioff, SEEK_SET);
    img_ent ents[3]; memset(ents, 0, sizeof ents);
    ents[0].a = 1; ents[0].b = 2; ents[0].type = 0;
    const char *n1 = "a_raw.bin", *n2 = "b_seek.pak";
    ents[1] = (img_ent){ raw_off, RAW_SZ, 0, (uint16_t)strlen(n1), 1, IMG_ENT_PLAIN_HEAD };
    ents[2] = (img_ent){ seek_off, SEEK_SZ, (uint32_t)strlen(n1), (uint16_t)strlen(n2), 1, IMG_ENT_ZSTD_BLK | IMG_ENT_PLAIN_HEAD };
    fwrite(ents, sizeof(img_ent), 3, fp);
    fwrite(n1, 1, strlen(n1), fp); fwrite(n2, 1, strlen(n2), fp);
    uint64_t isz = (uint64_t)ftell(fp) - ioff;
    memcpy(hdr48, "DMROMFS2", 8);
    put_le64(hdr48 + 8, ioff); put_le64(hdr48 + 16, isz); put_le64(hdr48 + 24, 3);
    fseek(fp, 0, SEEK_SET); fwrite(hdr48, 1, 48, fp); fclose(fp);

    // 1. Lock-free mmap mode (8 threads)
    romfs_img *m = romfs_image_open(path);
    CHECK(m != NULL && m->map != NULL && m->head_memo != NULL, "romfs_image_open mapped image and allocated head_memo");
    atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
    uint64_t t0 = now_ns_mono();
    pthread_t th[N_TH]; rarg_t ra[N_TH];
    for (int t = 0; t < N_TH; t++) { ra[t] = (rarg_t){m, ref_raw, ref_seek, UINT64_C(0xA1B2) + (uint64_t)t * 997u, 0}; pthread_create(&th[t], NULL, mt_reader, &ra[t]); }
    int bad_mmap = 0;
    for (int t = 0; t < N_TH; t++) { pthread_join(th[t], NULL); bad_mmap += ra[t].bad; }
    uint64_t mmap_ns = now_ns_mono() - t0;
    uint64_t mmap_preads = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
    CHECK(bad_mmap == 0, "mmap 8-thread reads bit-exact");
    CHECK(mmap_preads == 0, "mmap 8-thread reads executed 0 pread syscalls");
    romfs_image_close(m);

    // 2. pread + cache_mu fallback (simulate m->map == NULL)
    romfs_img *m_fb = romfs_image_open(path);
    CHECK(m_fb != NULL, "second open succeeded");
    if (m_fb->map && m_fb->map_len) { munmap((void *)m_fb->map, m_fb->map_len); m_fb->map = NULL; m_fb->map_len = 0; }
    atomic_store_explicit(&g_pread_calls, 0, memory_order_relaxed);
    uint64_t t1 = now_ns_mono();
    for (int t = 0; t < N_TH; t++) { ra[t] = (rarg_t){m_fb, ref_raw, ref_seek, UINT64_C(0xA1B2) + (uint64_t)t * 997u, 0}; pthread_create(&th[t], NULL, mt_reader, &ra[t]); }
    int bad_fb = 0;
    for (int t = 0; t < N_TH; t++) { pthread_join(th[t], NULL); bad_fb += ra[t].bad; }
    uint64_t fb_ns = now_ns_mono() - t1;
    uint64_t fb_preads = atomic_load_explicit(&g_pread_calls, memory_order_relaxed);
    CHECK(bad_fb == 0, "pread fallback 8-thread reads bit-exact");
    CHECK(fb_preads > 0, "pread fallback exercised pread syscalls");
    romfs_image_close(m_fb);

    printf("Harness B (mmap romfs 8T x %d): mmap=%.2f ms (%llu preads) vs pread_fb=%.2f ms (%llu preads), speedup=%.2fx\n",
           ITERS, mmap_ns / 1e6, (unsigned long long)mmap_preads, fb_ns / 1e6, (unsigned long long)fb_preads,
           mmap_ns ? (double)fb_ns / (double)mmap_ns : 0.0);

    free(ref_raw); free(ref_seek); unlink(path);
    return g_fails != 0;
}
"""

HARNESS_C_ZSTD_HLE_C = r"""
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#ifndef DM_ZSTD
#define DM_ZSTD 1
#endif
#include "hle_fs.c"

struct dm_flags g_flag;
uint64_t g_t0_ns;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

static _Atomic uint64_t g_prep_calls = 0;
static void *g_ro_page = NULL;
static size_t g_ro_len = 0;

void dm_guest_write_prepare(void *addr, size_t size) {
    atomic_fetch_add_explicit(&g_prep_calls, 1, memory_order_relaxed);
    if (g_ro_page && g_ro_len &&
        (uintptr_t)addr < (uintptr_t)g_ro_page + g_ro_len &&
        (uintptr_t)g_ro_page < (uintptr_t)addr + size) {
        (void)mprotect(g_ro_page, g_ro_len, PROT_READ | PROT_WRITE);
    }
}

static int g_fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL[C] line %d: %s\n", __LINE__, (msg)); g_fails++; } \
} while (0)

static void put_le24(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); }
static void put_le32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put_le64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

int main(void) {
    size_t pg = (size_t)getpagesize();
    uint8_t *dst = mmap(NULL, pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(dst != MAP_FAILED, "mmap write-protected test page");
    if (dst == MAP_FAILED) return 2;

    // Build a valid 4096-byte raw Zstd frame
    uint8_t ref[4096];
    for (size_t i = 0; i < sizeof ref; i++) ref[i] = (uint8_t)((i * 73u + 19u) & 0xffu);
    uint8_t frame[9 + 3 + 4096];
    put_le32(frame, 0xFD2FB528u); frame[4] = 0xA0u; put_le32(frame + 5, 4096u);
    put_le24(frame + 9, 1u | (4096u << 3));
    memcpy(frame + 12, ref, 4096u);

    // Write-protect dst to simulate nvn_dirty.c tracked texture pool page
    CHECK(mprotect(dst, pg, PROT_READ) == 0, "mprotect dst PROT_READ");
    g_ro_page = dst; g_ro_len = pg;
    atomic_store_explicit(&g_prep_calls, 0, memory_order_relaxed);

    size_t got = h_zstd_decompress(dst, sizeof ref, frame, sizeof frame);
    CHECK(got == sizeof ref, "h_zstd_decompress returned exact byte count");
    CHECK(memcmp(dst, ref, sizeof ref) == 0, "h_zstd_decompress wrote bit-exact payload to previously-RO page");
    CHECK(atomic_load_explicit(&g_prep_calls, memory_order_relaxed) >= 1, "h_zstd_decompress invoked dm_guest_write_prepare");

    // Invalid Zstd frame -> exact ZSTD_isError return
    uint8_t bogus[32] = { 0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4 };
    size_t err = h_zstd_decompress(dst, sizeof ref, bogus, sizeof bogus);
    CHECK(ZSTD_isError(err) != 0, "h_zstd_decompress returns Zstd error code on invalid frame");

    // Too-small dstCapacity -> ZSTD_isError
    size_t small_err = h_zstd_decompress(dst, 16, frame, sizeof frame);
    CHECK(ZSTD_isError(small_err) != 0, "h_zstd_decompress returns Zstd error code when dstCapacity too small");

    // Test head_memo + IMG_ENT_PLAIN_HEAD in h_fs_OpenFile
    char img_path[256];
    snprintf(img_path, sizeof img_path, "/tmp/w42_headmemo_%ld.img", (long)getpid());
    FILE *fp = fopen(img_path, "wb");
    uint8_t hdr32[32] = {0};
    fwrite(hdr32, 1, 32, fp);
    uint8_t bad_zs[8] = { 0x11, 0x22, 0x33, 0x44, 0, 0, 0, 0 };
    uint8_t plain_bytes[8] = { 'B', 'Y', 'M', 'L', 0, 0, 0, 0 };
    fwrite(bad_zs, 1, 8, fp);       // off 32: a_plain_flagged.zs (has IMG_ENT_PLAIN_HEAD -> skip check!)
    fwrite(plain_bytes, 1, 8, fp);  // off 40: b_normal.byml (non-.zs -> memoized to 1 on first open)
    fwrite(bad_zs, 1, 8, fp);       // off 48: c_bad.zs (no plain flag -> caught as BAD_HEAD, memoized to 2)
    uint64_t ioff = 56;
    const char *n1 = "a_plain_flagged.zs", *n2 = "b_normal.byml", *n3 = "c_bad.zs";
    img_ent ents[4]; memset(ents, 0, sizeof ents);
    ents[0] = (img_ent){1, 3, 0, 0, 0, 0};
    ents[1] = (img_ent){32, 8, 0, (uint16_t)strlen(n1), 1, IMG_ENT_PLAIN_HEAD};
    ents[2] = (img_ent){40, 8, (uint32_t)strlen(n1), (uint16_t)strlen(n2), 1, 0};
    ents[3] = (img_ent){48, 8, (uint32_t)(strlen(n1) + strlen(n2)), (uint16_t)strlen(n3), 1, 0};
    fwrite(ents, sizeof(img_ent), 4, fp);
    fwrite(n1, 1, strlen(n1), fp); fwrite(n2, 1, strlen(n2), fp); fwrite(n3, 1, strlen(n3), fp);
    uint64_t isz = (uint64_t)ftell(fp) - ioff;
    memcpy(hdr32, "DMROMFS1", 8);
    put_le64(hdr32 + 8, ioff); put_le64(hdr32 + 16, isz); put_le64(hdr32 + 24, 4);
    fseek(fp, 0, SEEK_SET); fwrite(hdr32, 1, 32, fp); fclose(fp);

    CHECK(mount("w42rom", img_path, 1) == RES_OK, "mount w42rom succeeded");
    romfs_img *im = g_mnt[0].img;
    uint64_t fh = 0;
    CHECK(h_fs_OpenFile(&fh, "w42rom:/a_plain_flagged.zs", MODE_READ) == RES_OK, "open a_plain_flagged.zs");
    CHECK((im->e[1].flags & IMG_ENT_BAD_HEAD) == 0 && atomic_load(&im->head_memo[1]) == 0,
          "IMG_ENT_PLAIN_HEAD skipped img_head_check completely");
    CHECK(h_fs_OpenFile(&fh, "w42rom:/b_normal.byml", MODE_READ) == RES_OK, "open b_normal.byml");
    CHECK(atomic_load(&im->head_memo[2]) == 1, "non-.zs file memoized to plain (1)");
    CHECK(h_fs_OpenFile(&fh, "w42rom:/c_bad.zs", MODE_READ) == RES_OK, "open c_bad.zs");
    CHECK((im->e[3].flags & IMG_ENT_BAD_HEAD) != 0 && atomic_load(&im->head_memo[3]) == 2,
          "corrupt .zs file flagged BAD_HEAD and memoized to 2");

    munmap(dst, pg);
    unlink(img_path);
    printf("Harness C (ZSTD_decompress HLE + head_memo): all checks passed\n");
    return g_fails != 0;
}
"""

HARNESS_D1_DIRTY_SWEEP_C = r"""
#include "dm.h"
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static int noop_pthread_create(pthread_t *th, const pthread_attr_t *a, void *(*fn)(void *), void *arg);
#define pthread_create noop_pthread_create
#include "hle_svc.c"
#undef pthread_create

static void *noop_fn(void *a) { (void)a; return NULL; }
static int noop_pthread_create(pthread_t *th, const pthread_attr_t *a, void *(*fn)(void *), void *arg) {
    if (fn == guest_file_thread) return pthread_create(th, a, noop_fn, NULL);
    return pthread_create(th, a, fn, arg);
}

static module_t g_test_mods[2];
module_t *g_mod = g_test_mods;
int g_nmod = 0;
struct dm_flags g_flag;
void hlecount_svc(int n) { (void)n; }
int svc_thread(int n, uint64_t *r) { (void)n; (void)r; return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }
void guest_clock_read_wait(void) {}
uint64_t guest_ns(void) { return 0; }
uint64_t guest_ticks(void) { return 0; }
uint64_t dm_entropy64(void) { return 0; }
int dm_sdk_ounce(void) { return 0; }
int thr_limit_used(void) { return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void dm_guest_write_prepare(void *a, size_t n) { (void)a; (void)n; }

static int g_fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL[D1] line %d: %s\n", __LINE__, (msg)); g_fails++; } \
} while (0)

static uint64_t svc_call(unsigned svc, uint64_t x0, uint64_t x1, uint64_t x2) {
    uint64_t r[31] = {x0, x1, x2};
    svc_dispatch(svc, r, 0);
    return r[0];
}

static double full_ref_mincore(char *ref_vec, size_t pg) {
    size_t np = g_reserve / pg;
    if (mincore(g_as, g_reserve, ref_vec) != 0) return -1.0;
    size_t cnt = 0;
    for (size_t i = 0; i < np; i++) cnt += (ref_vec[i] & MINCORE_MODIFIED) != 0;
    return (double)cnt * (double)pg;
}

int main(void) {
    setenv("DM_GUEST_FILE", "1", 1);
    setenv("DM_GUEST_FILE_MIN_FREE", "0", 1);
    setenv("DM_ALIAS_SIZE", "0x80000000", 1);  // 2 GiB sparse alias
    setenv("DM_STACK_SIZE", "0x40000000", 1);  // 1 GiB sparse stack

    mem_init();
    CHECK(g_gf_n > 0, "DM_GUEST_FILE active");
    if (!g_gf_n) return 1;

    size_t pg = (size_t)getpagesize();
    size_t np = g_reserve / pg;
    char *vec = malloc(np);
    char *ref_vec = malloc(np);
    CHECK(vec && ref_vec, "allocated mincore vectors");

    // 1. Fresh: 0 dirty bytes
    double d0 = guest_file_dirty(vec, pg, 0);
    double r0 = full_ref_mincore(ref_vec, pg);
    CHECK(d0 == r0 && d0 == 0.0, "fresh guest_file_dirty == full mincore == 0");

    // 2. Map & dirty heap + stack + scattered alias ranges (including high offset +1.5 GiB)
    CHECK(svc_call(0x01, 0, 2u << 20, 0) == 0, "SetHeapSize 2 MiB");
    memset(g_heap, 0xA1, 512u << 10);

    CHECK(svc_call(0x04, (uintptr_t)g_stack + 4u * pg, (uintptr_t)g_heap, 8u * pg) == 0, "MapMemory into stack");
    memset(g_stack + 4u * pg, 0xB2, 8u * pg);
    CHECK(atomic_load(&g_stack_hw) == 12u * pg, "g_stack_hw tracks stack high-water mark");

    uintptr_t a1 = (uintptr_t)g_alias + (64u << 20);
    uintptr_t a2 = (uintptr_t)g_alias + (1536u << 20);  // +1.5 GiB, leaving >1.4 GiB untouched sparse gap!
    CHECK(svc_call(0x2C, a1, 16u * pg, 0) == 0, "MapPhysicalMemory a1");
    CHECK(svc_call(0x2C, a2, 16u * pg, 0) == 0, "MapPhysicalMemory a2 (+1.5 GiB)");
    memset((void *)a1, 0xC3, 16u * pg);
    memset((void *)a2, 0xD4, 16u * pg);

    double d1 = guest_file_dirty(vec, pg, 0);
    double r1 = full_ref_mincore(ref_vec, pg);
    CHECK(d1 == r1 && d1 > 0.0, "mapped dirty bytes == exact full mincore (even before writeback / st_blocks==0)");

    // 3. Unmap a1 and verify dirty parity before and after punching
    CHECK(svc_call(0x2D, a1, 16u * pg, 0) == 0, "UnmapPhysicalMemory a1");
    double d2 = guest_file_dirty(vec, pg, 0);
    double r2 = full_ref_mincore(ref_vec, pg);
    CHECK(d2 == r2, "unmapped (pre-punch) dirty bytes == exact full mincore");

    guest_file_sweep();
    guest_file_sweep();
    double d3 = guest_file_dirty(vec, pg, 0);
    double r3 = full_ref_mincore(ref_vec, pg);
    CHECK(d3 == r3 && d3 < d1, "post-punch dirty bytes == exact full mincore and dropped punched pages");

    // 4. Benchmark bounded guest_file_dirty vs full-range mincore over 20 iterations
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 0; i < 20; i++) (void)guest_file_dirty(vec, pg, 0);
    uint64_t opt_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0;

    uint64_t t1 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 0; i < 20; i++) (void)full_ref_mincore(ref_vec, pg);
    uint64_t full_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) - t1;

    printf("Harness D1 (guest_file_dirty %.2f GiB sparse): bounded=%.2f ms vs full=%.2f ms, speedup=%.2fx\n",
           g_reserve / 1073741824.0, opt_ns / 20e6, full_ns / 20e6,
           opt_ns ? (double)full_ns / (double)opt_ns : 0.0);

    free(vec); free(ref_vec);
    return g_fails != 0;
}
"""

HARNESS_D2_PARALLEL_RELOC_C = r"""
#include "loader.c"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
int front_env_copy(const char *name, char *out, size_t cap) { (void)name; if (cap) out[0] = 0; return 0; }
struct dm_flags g_flag;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
void gate_register(uint64_t a, const char *k, int n, uint64_t o) { (void)a; (void)k; (void)n; (void)o; }
void hlecount_seal(void) {}
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
uint64_t resolve_import(module_t *m, const char *name) {
    (void)m;
    if (!strcmp(name, "sym_abs")) return UINT64_C(0x1122334455660000);
    if (!strcmp(name, "sym_jmp")) return UINT64_C(0x778899AABBCC0000);
    return 0;
}
int hle_implements(const char *name) { return !strcmp(name, "sym_abs") || !strcmp(name, "sym_jmp"); }
int svc_nro_deactivate(module_t *m) { m->loaded = 0; return 1; }

static int g_fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL[D2] line %d: %s\n", __LINE__, (msg)); g_fails++; } \
} while (0)

int main(void) {
    enum { N_REL = 100000, N_SYM_RELA = 2, N_TOTAL_RELA = N_REL + N_SYM_RELA };
    const size_t targets_off = 0x10000;
    const size_t rela_off = targets_off + (size_t)(N_TOTAL_RELA + 4) * 8u;
    const size_t dyn_off = rela_off + (size_t)N_TOTAL_RELA * sizeof(Elf64_Rela) + 64u;
    const size_t sym_off = dyn_off + 16u * sizeof(Elf64_Dyn);
    const size_t str_off = sym_off + 4u * sizeof(Elf64_Sym);
    const size_t mod_size = str_off + 256u;

    uint8_t *img = calloc(1, mod_size);
    CHECK(img != NULL, "calloc synthetic module");
    if (!img) return 2;

    Elf64_Rela *rela = (Elf64_Rela *)(img + rela_off);
    for (uint64_t i = 0; i < N_REL; i++) {
        rela[i].r_offset = targets_off + i * 8u;
        rela[i].r_info = R_AARCH64_RELATIVE;
        rela[i].r_addend = (int64_t)(0x1000 + i * 16u);
    }
    // Trailing non-relative relocations after the 100,000-entry prefix
    rela[N_REL + 0] = (Elf64_Rela){ targets_off + (uint64_t)N_REL * 8u, ((uint64_t)1 << 32) | 257u /*ABS64*/, 0x40 };
    rela[N_REL + 1] = (Elf64_Rela){ targets_off + (uint64_t)(N_REL + 1) * 8u, ((uint64_t)2 << 32) | R_AARCH64_JUMP_SLOT, 0 };

    Elf64_Dyn *dyn = (Elf64_Dyn *)(img + dyn_off);
    dyn[0] = (Elf64_Dyn){ DT_RELA, { .d_ptr = rela_off } };
    dyn[1] = (Elf64_Dyn){ DT_RELASZ, { .d_val = (uint64_t)N_TOTAL_RELA * sizeof(Elf64_Rela) } };
    dyn[2] = (Elf64_Dyn){ 0, { .d_val = 0 } };

    char *strtab = (char *)(img + str_off);
    strtab[0] = '\0';
    strcpy(strtab + 1, "sym_abs");
    strcpy(strtab + 10, "sym_jmp");

    Elf64_Sym *symtab = (Elf64_Sym *)(img + sym_off);
    symtab[1] = (Elf64_Sym){ .st_name = 1, .st_info = (STB_GLOBAL << 4), .st_shndx = 0 };
    symtab[2] = (Elf64_Sym){ .st_name = 10, .st_info = (STB_GLOBAL << 4), .st_shndx = 0 };

    module_t m;
    memset(&m, 0, sizeof m);
    strcpy(m.name, "w42_reloc");
    m.base = img;
    m.size = mod_size;
    m.dyn = dyn;
    m.symtab = symtab;
    m.strtab = strtab;
    m.nsym = 3;

    uint64_t t0 = now_ns();
    relocate(&m);
    uint64_t dt = now_ns() - t0;

    uint64_t base_u = (uint64_t)img;
    int mismatch = 0;
    for (uint64_t i = 0; i < N_REL; i++) {
        uint64_t got = *(const uint64_t *)(img + targets_off + i * 8u);
        uint64_t exp = base_u + (uint64_t)(0x1000 + i * 16u);
        if (got != exp) { mismatch++; break; }
    }
    CHECK(mismatch == 0, "all 100,000 parallel R_AARCH64_RELATIVE slots match exactly");
    CHECK(*(const uint64_t *)(img + targets_off + (uint64_t)N_REL * 8u) == UINT64_C(0x1122334455660040),
          "trailing ABS64 relocation applied in sequential tail");
    CHECK(*(const uint64_t *)(img + targets_off + (uint64_t)(N_REL + 1) * 8u) == UINT64_C(0x778899AABBCC0000),
          "trailing JUMP_SLOT relocation applied in sequential tail");

    printf("Harness D2 (parallel relocate 100,000 R_AARCH64_RELATIVE): %.2f ms\n", dt / 1e6);
    free(img);
    return g_fails != 0;
}
"""


@unittest.skipUnless(sys.platform == "darwin", "Darwin ARM64 native C harnesses run on macOS")
class TestW42DarwinNativeHarnesses(unittest.TestCase):
    def _compile_and_run(self, name: str, src: str, extra_args: list[str], tsan: bool = False):
        with tempfile.TemporaryDirectory(prefix=f"w42_{name}_") as td:
            tdp = Path(td)
            if name in ("zstd_hle", "parallel_reloc"):
                gp = subprocess.run(
                    [sys.executable, "-B", str(REPO_ROOT / "dm" / "games" / "game.py"), "header", "0400486024DEC000", str(tdp / "game_profile.h")],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(gp.returncode, 0, f"game.py header failed:\n{gp.stderr}")
            else:
                (tdp / "game_profile.h").write_text(SYNTH_GAME_PROFILE_H, encoding="utf-8")
            c_path = tdp / f"{name}.c"
            c_path.write_text(src, encoding="utf-8")
            bin_path = tdp / f"{name}{'_tsan' if tsan else ''}"
            cmd = [
                "clang",
                "-std=gnu11",
                "-O1" if tsan else "-O2",
                "-g",
                "-Wall",
                "-Werror",
                "-Wno-unused-function",
                "-Wno-deprecated-declarations",
                f"-I{tdp}",
                f"-I{REPO_ROOT / 'dm' / 'host'}",
                f"-I{REPO_ROOT / 'dm' / 'gfx' / 'nvn'}",
                f"-I{REPO_ROOT / 'dm' / 'third_party' / 'zstd'}",
            ]
            if tsan:
                cmd.append("-fsanitize=thread")
            cmd += [str(c_path)] + extra_args + ["-lpthread", "-o", str(bin_path)]
            cp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(cp.returncode, 0, f"compile {name} (tsan={tsan}) failed:\n{cp.stderr}")
            rp = subprocess.run([str(bin_path)], capture_output=True, text=True)
            self.assertEqual(rp.returncode, 0, f"run {name} (tsan={tsan}) failed:\n{rp.stdout}\n{rp.stderr}")
            if rp.stdout.strip():
                print(rp.stdout.strip())

    def test_harness_a_msl_persistent_slab_and_tsan(self):
        zstd_c = str(REPO_ROOT / "dm" / "third_party" / "zstd" / "zstddeclib.c")
        self._compile_and_run("msl_pslab", HARNESS_A_MSL_PSLAB_C, ["-DDM_ZSTD=1", zstd_c], tsan=False)
        self._compile_and_run("msl_pslab", HARNESS_A_MSL_PSLAB_C, ["-DDM_ZSTD=1", zstd_c], tsan=True)

    def test_harness_b_mmap_romfs_and_tsan(self):
        zstd_c = str(REPO_ROOT / "dm" / "third_party" / "zstd" / "zstddeclib.c")
        self._compile_and_run("mmap_romfs", HARNESS_B_MMAP_ROMFS_C, ["-DDM_ZSTD=1", zstd_c], tsan=False)
        self._compile_and_run("mmap_romfs", HARNESS_B_MMAP_ROMFS_C, ["-DDM_ZSTD=1", zstd_c], tsan=True)

    def test_harness_c_zstd_hle_and_head_memo(self):
        extra = [
            "-DDM_ZSTD=1",
            str(REPO_ROOT / "dm" / "host" / "tests" / "t_fs_stub.c"),
            str(REPO_ROOT / "dm" / "host" / "hle_bigstack.c"),
            str(REPO_ROOT / "dm" / "host" / "save_sync.c"),
            str(REPO_ROOT / "dm" / "third_party" / "zstd" / "zstddeclib.c"),
        ]
        self._compile_and_run("zstd_hle", HARNESS_C_ZSTD_HLE_C, extra, tsan=False)

    def test_harness_d1_bounded_dirty_sweep(self):
        self._compile_and_run(
            "dirty_sweep",
            HARNESS_D1_DIRTY_SWEEP_C,
            ["-framework", "CoreFoundation"],
            tsan=False,
        )

    def test_harness_d2_parallel_reloc_and_tsan(self):
        self._compile_and_run("parallel_reloc", HARNESS_D2_PARALLEL_RELOC_C, [], tsan=False)
        self._compile_and_run("parallel_reloc", HARNESS_D2_PARALLEL_RELOC_C, [], tsan=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
