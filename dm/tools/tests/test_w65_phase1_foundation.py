"""Phase 1 Closeout (P1-1, P1-5) Python tool & build-config tests:
- romfs_image.py --lz4 / write_lz4 packing, index reading, and C romfs_image.h decode parity
- pgo.py order / order_file Mach-O symbol ordering and idempotency
- dm/ios/tools/gen_build.py ThinLTO (YES_THIN vs NO on pgo_gen) and -Wl,-order_file wiring
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
sys.path.insert(0, str(REPO / 'dm/ios/tools'))

import pgo
import romfs_image


class RomfsLz4PackingAndParity(unittest.TestCase):
    def test_lz4_pack_read_index_and_c_parity(self):
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / 'romfs'
            src.mkdir()
            comp_bytes = (b'NX18_PHASE1_LZ4_BLOCK_PATTERN_0123456789' * 5200)[:200 * 1024]
            rng_bytes = os.urandom(130 * 1024)
            small_bytes = b'tiny_file_payload_' * 60
            (src / 'compressible.dat').write_bytes(comp_bytes)
            (src / 'random.bin').write_bytes(rng_bytes)
            (src / 'small.txt').write_bytes(small_bytes)

            img = Path(td) / 'RomFS.img'
            n = romfs_image.pack(src, img, lz4=True)
            self.assertEqual(n, 4)   # root + 3 files

            idx = romfs_image.read_index(img)
            self.assertIn('compressible.dat', idx)
            self.assertEqual(idx['compressible.dat'][2], len(comp_bytes))
            self.assertEqual(idx['random.bin'][2], len(rng_bytes))
            self.assertEqual(idx['small.txt'][2], len(small_bytes))
            # Verify raw DMROMFS2 flags directly from the index table
            raw_img = img.read_bytes()
            magic, ioff, isz, nent, _, _ = romfs_image.HEAD2.unpack_from(raw_img, 0)
            self.assertEqual(magic, romfs_image.MAGIC2)
            tbl_end = ioff + nent * romfs_image.ENT.size
            pool_b = raw_img[tbl_end:ioff + isz]
            flags_by_name = {}
            for k in range(1, nent):
                a, b, no, nl, t, fl = romfs_image.ENT.unpack_from(raw_img, ioff + k * romfs_image.ENT.size)
                flags_by_name[pool_b[no:no + nl].decode('utf-8')] = fl
            self.assertEqual(flags_by_name['compressible.dat'], romfs_image.IMG_ENT_LZ4_BLK)
            self.assertEqual(flags_by_name['random.bin'], 0)
            self.assertEqual(flags_by_name['small.txt'], 0)
            self.assertLess(img.stat().st_size, len(comp_bytes) + len(rng_bytes) + len(small_bytes))
            self.assertTrue(romfs_image.file_identity(img))

            # Compile tiny C reader against dm/host/romfs_image.h and verify byte-exact decode parity
            if sys.platform == 'darwin' and shutil.which('clang'):
                c_src = Path(td) / 'reader.c'
                c_bin = Path(td) / 'reader'
                c_src.write_text(
                    '#define DM_ZSTD 1\n'
                    '#include "romfs_image.h"\n'
                    '#include <stdio.h>\n'
                    'int main(int argc, char **argv) {\n'
                    '    if (argc < 3) return 2;\n'
                    '    romfs_img *m = romfs_image_open(argv[1]);\n'
                    '    if (!m) return 3;\n'
                    '    for (uint64_t k = 1; k < m->n; k++) {\n'
                    '        const img_ent *x = &m->e[k];\n'
                    '        if (!x->type) continue;\n'
                    '        char outp[1024];\n'
                    '        snprintf(outp, sizeof outp, "%s/%.*s", argv[2], (int)x->nlen, m->names + x->name);\n'
                    '        uint8_t *buf = malloc((size_t)x->b);\n'
                    '        if (!buf) return 4;\n'
                    '        if (romfs_image_read_ent(m, x, buf, (size_t)x->b, 0) != (ssize_t)x->b) return 5;\n'
                    '        FILE *f = fopen(outp, "wb");\n'
                    '        if (!f || fwrite(buf, 1, (size_t)x->b, f) != (size_t)x->b) return 6;\n'
                    '        fclose(f); free(buf);\n'
                    '    }\n'
                    '    romfs_image_close(m);\n'
                    '    return 0;\n'
                    '}\n'
                )
                out_dir = Path(td) / 'decoded'
                out_dir.mkdir()
                subprocess.run(
                    ['clang', '-O2', '-DDM_ZSTD=1',
                     f'-I{REPO / "dm/host"}', f'-I{REPO / "dm/third_party/zstd"}',
                     str(c_src), str(REPO / 'dm/third_party/zstd/zstddeclib.c'),
                     '-lcompression', '-lpthread', '-o', str(c_bin)],
                    check=True,
                )
                subprocess.run([str(c_bin), str(img), str(out_dir)], check=True)
                for fname, expected in [('compressible.dat', comp_bytes), ('random.bin', rng_bytes), ('small.txt', small_bytes)]:
                    got = (out_dir / fname).read_bytes()
                    self.assertEqual(hashlib.sha256(got).hexdigest(), hashlib.sha256(expected).hexdigest(), fname)


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs Xcode llvm-profdata')
class PgoOrderFileAndIosBuild(unittest.TestCase):
    def test_order_file_format_and_idempotency(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / 'host.order'
            n = pgo.order_file(pgo.PROFILE, out)
            self.assertGreater(n, 500)
            lines = out.read_text().splitlines()
            self.assertEqual(lines[:len(pgo.HOT_ASM_ORDER)], list(pgo.HOT_ASM_ORDER))
            for sym in lines:
                self.assertNotIn('.llvm.', sym)
                if not sym.startswith(('-[', '+[')):
                    self.assertTrue(sym.startswith('_'), f'C symbol missing leading underscore: {sym}')
            # Idempotent: second call must not rewrite file
            st1 = out.stat().st_mtime_ns
            n2 = pgo.order_file(pgo.PROFILE, out)
            self.assertEqual(n2, n)
            self.assertEqual(out.stat().st_mtime_ns, st1)

    def test_ios_gen_build_thinlto_and_order_file(self):
        gen_build = REPO / 'dm/ios/tools/gen_build.py'
        host_dir = REPO / 'dm/host'
        with tempfile.TemporaryDirectory() as td:
            out_use = Path(td) / 'use'
            env_use = dict(os.environ, GAME='0400486024DEC000', DM_GAME='0400486024DEC000', DM_DEVICE='iphone')
            env_use.pop('NX18_PGO', None)
            r_use = subprocess.run([sys.executable, str(gen_build), str(host_dir), str(out_use)],
                                   check=True, capture_output=True, text=True, env=env_use, cwd=REPO)
            self.assertIn('DM_LLVM_LTO = YES_THIN', r_use.stdout)
            m_prof = re.search(r'-fprofile-instr-use="([^"]*/gen/pgo/ios-host-[0-9a-f]{12}\.profdata)"', r_use.stdout)
            m_ord = re.search(r'-Wl,-order_file,"([^"]*/gen/pgo/ios-host-[0-9a-f]{12}\.order)"', r_use.stdout)
            self.assertIsNotNone(m_prof, f'expected content-stamped ios-host profdata in:\n{r_use.stdout}')
            self.assertIsNotNone(m_ord, f'expected content-stamped ios-host order file in:\n{r_use.stdout}')
            self.assertTrue(Path(m_prof.group(1)).is_file())
            self.assertTrue(Path(m_ord.group(1)).is_file())

            out_gen = Path(td) / 'gen'
            env_gen = dict(env_use, NX18_PGO='gen')
            r_gen = subprocess.run([sys.executable, str(gen_build), str(host_dir), str(out_gen)],
                                   check=True, capture_output=True, text=True, env=env_gen, cwd=REPO)
            self.assertIn('DM_LLVM_LTO = NO', r_gen.stdout)

    def test_ios_stamped_invalidates_path_on_profile_change_and_cleans_stale(self):
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            out_dir = td_p / 'pgo'
            p1 = td_p / 'p1.profdata'
            p2 = td_p / 'p2.profdata'
            recs1 = [('hle.c:gate_h', '1', ['# Func Hash:', '1', '# Num Counters:', '1', '# Counter Values:', '100'])]
            recs2 = [('hle.c:gate_h', '1', ['# Func Hash:', '1', '# Num Counters:', '1', '# Counter Values:', '250'])]
            pgo.write(recs1, p1)
            pgo.write(recs2, p2)
            links = {'hle.c': 'host__hle.c'}

            # Seed legacy unstamped files to ensure stale cleanup removes them too
            out_dir.mkdir(parents=True, exist_ok=True)
            (out_dir / 'ios-host.profdata').write_bytes(b'legacy')
            (out_dir / 'ios-host.order').write_bytes(b'legacy')

            prof1, ord1 = pgo.ios_stamped(p1, out_dir, links)
            self.assertIsNotNone(prof1)
            self.assertIsNotNone(ord1)
            self.assertRegex(Path(prof1).name, r'^ios-host-[0-9a-f]{12}\.profdata$')
            self.assertRegex(Path(ord1).name, r'^ios-host-[0-9a-f]{12}\.order$')
            self.assertFalse((out_dir / 'ios-host.profdata').exists())
            self.assertFalse((out_dir / 'ios-host.order').exists())

            # Idempotent on unchanged profile: same path and preserved mtime
            mt_p1 = Path(prof1).stat().st_mtime_ns
            mt_o1 = Path(ord1).stat().st_mtime_ns
            prof1b, ord1b = pgo.ios_stamped(p1, out_dir, links)
            self.assertEqual(prof1b, prof1)
            self.assertEqual(ord1b, ord1)
            self.assertEqual(Path(prof1).stat().st_mtime_ns, mt_p1)
            self.assertEqual(Path(ord1).stat().st_mtime_ns, mt_o1)

            # Profile change: new stamped filename and old stamped files removed
            prof2, ord2 = pgo.ios_stamped(p2, out_dir, links)
            self.assertIsNotNone(prof2)
            self.assertIsNotNone(ord2)
            self.assertNotEqual(prof2, prof1)
            self.assertNotEqual(ord2, ord1)
            self.assertTrue(Path(prof2).is_file())
            self.assertTrue(Path(ord2).is_file())
            self.assertFalse(Path(prof1).exists())
            self.assertFalse(Path(ord1).exists())


if __name__ == '__main__':
    unittest.main()
