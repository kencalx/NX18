#!/usr/bin/env python3
"""Tests for zero-copy multi-part RomFS directories (Documents/romfs.parts) across romfs_identity.h and romfs_image.h.
Compiled with -DROMFS_PART_SHIFT=15 (32 KiB parts) so multi-part boundary crossing runs in milliseconds without allocating gigabytes."""
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs
import romfs_image
import shader_lib

PART_SHIFT = 15
PART_BYTES = 1 << PART_SHIFT

HARNESS_C = r'''
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "romfs_identity.h"
#include "romfs_image.h"

static const img_ent *find_path(const romfs_img *m, const char *p) {
    uint64_t k = 0;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *e = strchr(p, '/');
        size_t len = e ? (size_t)(e - p) : strlen(p);
        if (m->e[k].type) return NULL;
        uint64_t lo = m->e[k].a, hi = lo + m->e[k].b;
        int ok = 0;
        while (lo < hi) {
            uint64_t mid = lo + (hi - lo) / 2;
            const img_ent *x = &m->e[mid];
            int c = memcmp(m->names + x->name, p, x->nlen < len ? x->nlen : len);
            if (!c) c = (x->nlen > len) - (x->nlen < len);
            if (!c) { k = mid; ok = 1; break; }
            if (c < 0) lo = mid + 1; else hi = mid;
        }
        if (!ok) return NULL;
        p = e ? e + 1 : p + len;
    }
    return &m->e[k];
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    if (!strcmp(argv[1], "id")) {
        romfs_id id; char line[400];
        if (!romfs_id_of_image(argv[2], &id)) { printf("ERR %d\n", errno); return 1; }
        romfs_id_text(&id, line, sizeof line);
        puts(line);
        return 0;
    }
    if (!strcmp(argv[1], "check") && argc == 4) {
        romfs_id want, got;
        int rc = romfs_id_check(argv[2], argv[3], &want, &got);
        printf("RC %d\n", rc);
        return rc;
    }
    if (!strcmp(argv[1], "open") && argc == 3) {
        romfs_img *m = romfs_image_open(argv[2]);
        if (!m) { printf("OPEN_ERR %d\n", errno); return 1; }
        printf("OK %llu %u %016llx\n", (unsigned long long)m->n, m->part_count, (unsigned long long)m->fingerprint);
        romfs_image_close(m);
        return 0;
    }
    if (!strcmp(argv[1], "cmp") && argc >= 5) {
        romfs_img *mono = romfs_image_open(argv[2]);
        romfs_img *parts = romfs_image_open(argv[3]);
        if (!mono || !parts) {
            fprintf(stderr, "open failed mono=%p parts=%p errno=%d\n", (void *)mono, (void *)parts, errno);
            if (mono) romfs_image_close(mono);
            if (parts) romfs_image_close(parts);
            return 1;
        }
        if (mono->fingerprint != parts->fingerprint || mono->n != parts->n) {
            fprintf(stderr, "fp/n mismatch: mono=%016llx/%llu parts=%016llx/%llu\n",
                    (unsigned long long)mono->fingerprint, (unsigned long long)mono->n,
                    (unsigned long long)parts->fingerprint, (unsigned long long)parts->n);
            return 1;
        }
        if (parts->part_count < 3) {
            fprintf(stderr, "expected >= 3 parts, got %u\n", parts->part_count);
            return 1;
        }
        for (int i = 4; i < argc; i++) {
            const img_ent *xm = find_path(mono, argv[i]);
            const img_ent *xp = find_path(parts, argv[i]);
            if (!xm || !xp || xm->b != xp->b) {
                fprintf(stderr, "entry mismatch for %s\n", argv[i]);
                return 1;
            }
            size_t len = (size_t)xm->b;
            uint8_t *bm = (uint8_t *)malloc(len ? len : 1);
            uint8_t *bp = (uint8_t *)malloc(len ? len : 1);
            ssize_t gm = romfs_image_read_ent(mono, xm, bm, len, 0);
            ssize_t gp = romfs_image_read_ent(parts, xp, bp, len, 0);
            if (gm != (ssize_t)len || gp != (ssize_t)len || (len && memcmp(bm, bp, len) != 0)) {
                fprintf(stderr, "full read mismatch for %s\n", argv[i]);
                return 1;
            }
            // Small cached cross-boundary reads for raw entries
            if (xp->type && !(xp->flags & IMG_ENT_COMP_MASK) && len > 256) {
                uint8_t cb[128];
                for (size_t off = 0; off + 128 <= len; off += 4093) {
                    ssize_t cr = romfs_image_pread_cached(parts, cb, 128, xp->a + off);
                    if (cr != 128 || memcmp(cb, bm + off, 128) != 0) {
                        fprintf(stderr, "cached read mismatch for %s at %zu\n", argv[i], off);
                        return 1;
                    }
                }
            }
            free(bm); free(bp);
        }
        romfs_image_close(mono);
        romfs_image_close(parts);
        puts("CMP_OK");
        return 0;
    }
    return 2;
}
'''


def split_image(img_path: Path, parts_dir: Path, id_line: str, part_bytes: int = PART_BYTES):
    data = img_path.read_bytes()
    parts_dir.mkdir(parents=True, exist_ok=True)
    idx = 0
    for off in range(0, len(data), part_bytes):
        (parts_dir / f'{idx:04d}.part').write_bytes(data[off:off + part_bytes])
        idx += 1
    (parts_dir / 'romfs.id').write_text(id_line + '\n')
    return idx


class RomFSPartsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.td = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.td.cleanup)
        root = Path(cls.td.name)
        src = root / 'harness.c'
        src.write_text(HARNESS_C)
        cls.exe = root / 'harness'
        subprocess.run([
            'clang', '-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function',
            f'-DROMFS_PART_SHIFT={PART_SHIFT}', '-DDM_ZSTD=1',
            '-I', str(REPO / 'dm/host'), '-I', str(REPO / 'dm/third_party/zstd'),
            '-o', str(cls.exe), str(src), str(REPO / 'dm/third_party/zstd/zstddeclib.c'), '-lpthread',
        ], check=True)

    def _check_v1_or_v2(self, zstd: bool):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / 'romfs'
            (src / 'sub').mkdir(parents=True)
            rng = random.Random(101 if zstd else 202)
            # Raw incompressible span crossing multiple 32 KiB part boundaries
            raw_big = rng.randbytes(80_000)
            (src / 'sub' / 'raw_big.bin').write_bytes(raw_big)
            # Many tiny entries to push the index across a part boundary too
            for i in range(450):
                (src / 'sub' / f'tiny_{i:04d}_padding_name.dat').write_bytes(bytes([i & 0xff]) * 32)
            # Compressible files for DMROMFS2 (single-frame Zstd + seekable block Zstd)
            small_c = b'{"dialog":"hello parts","n":42}\n' * 400
            (src / 'sub' / 'small.json').write_bytes(small_c)
            mixed = (b'PART_BLOCK_ZSTD_DATA_' * 7000)[:131072] + rng.randbytes(131072) + (b'TAIL_' * 6000)[:30000]
            (src / 'sub' / 'mixed.bin').write_bytes(mixed)

            img_path = root / 'romfs.img'
            romfs_image.pack(src, img_path, zstd=zstd)
            self.assertGreater(img_path.stat().st_size, PART_BYTES * 3)

            id_line = romfs_image.identity(img_path, '0400486024DEC000', '1.0', 'v0')
            expected_id = root / 'expected.id'
            expected_id.write_text(id_line + '\n')

            parts_dir = root / 'romfs.parts'
            nparts = split_image(img_path, parts_dir, id_line)
            self.assertGreaterEqual(nparts, 4)

            # Identity parity
            r_mono = subprocess.run([self.exe, 'id', img_path], capture_output=True, text=True, check=True)
            r_parts = subprocess.run([self.exe, 'id', parts_dir], capture_output=True, text=True, check=True)
            self.assertEqual(r_parts.stdout.strip(), r_mono.stdout.strip())
            r_chk = subprocess.run([self.exe, 'check', expected_id, parts_dir], capture_output=True, text=True)
            self.assertEqual(r_chk.returncode, 0, r_chk.stdout)

            # Read + fingerprint parity across part boundaries
            entries = ['sub/raw_big.bin', 'sub/small.json', 'sub/mixed.bin', 'sub/tiny_0000_padding_name.dat', 'sub/tiny_0449_padding_name.dat']
            r_cmp = subprocess.run([self.exe, 'cmp', img_path, parts_dir, *entries], capture_output=True, text=True)
            self.assertEqual(r_cmp.returncode, 0, r_cmp.stderr)
            self.assertIn('CMP_OK', r_cmp.stdout)

            # Extra stale tail part from an earlier larger version is ignored cleanly
            (parts_dir / f'{nparts + 2:04d}.part').write_bytes(b'STALE' * 100)
            self.assertEqual(subprocess.run([self.exe, 'check', expected_id, parts_dir], capture_output=True, text=True).returncode, 0)
            self.assertEqual(subprocess.run([self.exe, 'open', parts_dir], capture_output=True, text=True).returncode, 0)

    def test_dmromfs1_parts_identity_and_cross_boundary_reads(self):
        self._check_v1_or_v2(zstd=False)

    def test_dmromfs2_parts_identity_and_cross_boundary_reads(self):
        self._check_v1_or_v2(zstd=True)

    def test_incomplete_staging_missing_truncated_and_corrupted_index_rejected(self):
        ROMFS_ID_UNREADABLE = 4
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / 'romfs'
            src.mkdir()
            rng = random.Random(303)
            (src / 'a.bin').write_bytes(rng.randbytes(85_000))
            img_path = root / 'romfs.img'
            romfs_image.pack(src, img_path)
            id_line = romfs_image.identity(img_path, 'T', '1.0', 'v0')
            expected_id = root / 'expected.id'
            expected_id.write_text(id_line + '\n')

            def make_case(name: str):
                d = root / name
                n = split_image(img_path, d, id_line)
                return d, n

            # 1. "staging ..." marker in romfs.id
            d, _ = make_case('staging.parts')
            (d / 'romfs.id').write_text('staging ' + id_line + '\n')
            self.assertEqual(subprocess.run([self.exe, 'check', expected_id, d], capture_output=True).returncode, ROMFS_ID_UNREADABLE)
            self.assertNotEqual(subprocess.run([self.exe, 'open', d], capture_output=True).returncode, 0)

            # 2. Missing romfs.id
            d, _ = make_case('noid.parts')
            (d / 'romfs.id').unlink()
            self.assertEqual(subprocess.run([self.exe, 'check', expected_id, d], capture_output=True).returncode, ROMFS_ID_UNREADABLE)
            self.assertNotEqual(subprocess.run([self.exe, 'open', d], capture_output=True).returncode, 0)

            # 3. Missing middle part 0001.part
            d, _ = make_case('missing_part.parts')
            (d / '0001.part').unlink()
            self.assertEqual(subprocess.run([self.exe, 'check', expected_id, d], capture_output=True).returncode, ROMFS_ID_UNREADABLE)
            self.assertNotEqual(subprocess.run([self.exe, 'open', d], capture_output=True).returncode, 0)

            # 4. Truncated final part
            d, n = make_case('trunc.parts')
            last = d / f'{n - 1:04d}.part'
            last.write_bytes(last.read_bytes()[:-16])
            self.assertEqual(subprocess.run([self.exe, 'check', expected_id, d], capture_output=True).returncode, ROMFS_ID_UNREADABLE)
            self.assertNotEqual(subprocess.run([self.exe, 'open', d], capture_output=True).returncode, 0)

            # 5. Corrupted byte in trailing index of final part (romfs_id_of_image must hash actual bytes, not trust romfs.id)
            d, n = make_case('corrupt_idx.parts')
            last = d / f'{n - 1:04d}.part'
            b = bytearray(last.read_bytes())
            b[-1] ^= 0x55
            last.write_bytes(bytes(b))
            r = subprocess.run([self.exe, 'check', expected_id, d], capture_output=True)
            self.assertEqual(r.returncode, 5)  # ROMFS_ID_DIFFERENT

    def test_dmromfs2_dict_zstd_cross_part_reads(self):
        # Craft a real DMROMFS2 image with a trained Zstd dictionary (dict_size > 0, IMG_ENT_ZSTD_DICT) and verify multi-part read parity.
        z = romfs._zstd()
        if z is None or not hasattr(z, 'ZstdDict'):
            self.skipTest('stdlib/backports zstd dictionary support unavailable')
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            rng = random.Random(404)
            # 40 .metallib entries (>= ZDICT_MIN_FILES=32) with shared structure trigger real dictionary training; pad.bin forces 3+ parts.
            files = {}
            for i in range(40):
                body = (
                    f'MTLB_HEADER_V4_SHADER_ENTRY_{i:02d}_COMMON_PROLOGUE_VERTEX_FRAGMENT_'
                    f'ARGUMENT_BUFFER_BINDINGS_STAGE_INPUTS_CONSTANTS_{i:02d}\n'
                ).encode() * 18
                files[f's{i:02d}.metallib'] = body
            files['pad.bin'] = rng.randbytes(75_000)
            img_path = root / 'romfs.img'
            shader_lib.write(files, str(img_path), compress=True)
            hdr = img_path.read_bytes()[:48]
            self.assertEqual(hdr[:8], b'DMROMFS2')
            dict_off, dict_size = struct.unpack_from('<QQ', hdr, 32)
            self.assertGreater(dict_off, 0, 'expected trained Zstd dictionary offset > 0')
            self.assertGreater(dict_size, 0, 'expected trained Zstd dictionary size > 0')
            py_img = romfs.Image(img_path)
            has_dict_ent = any(py_img.entry(py_img.find(f's{i:02d}.metallib'))[5] == romfs.IMG_ENT_ZSTD_DICT for i in range(40))
            self.assertTrue(has_dict_ent, 'expected at least one IMG_ENT_ZSTD_DICT entry')

            id_line = romfs_image.identity(img_path, 'T', '1.0', 'v0')
            parts_dir = root / 'romfs.parts'
            split_image(img_path, parts_dir, id_line)
            r = subprocess.run([self.exe, 'cmp', img_path, parts_dir, 's00.metallib', 's39.metallib', 'pad.bin'], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)

    def test_main_m_strict_part_digits_and_cached_bundled_check(self):
        src = (REPO / 'dm/ios/Sources/main.m').read_text()
        self.assertNotIn('strtoul([n substringToIndex:4]', src)
        self.assertIn('isdigit((unsigned char)s[0])', src)
        self.assertIn('BOOL bundledComplete', src)


if __name__ == '__main__':
    unittest.main()
