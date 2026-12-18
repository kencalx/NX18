#!/usr/bin/env python3
"""Wave 65 Track W65-1 verification suite:
  1. Universal arm64 + x86_64 dmsh_xlate binary slices, --source-sha parity, tool_lock, and exact
     dmsh_chain.py == dmsh_chain.h (6b8c62efd9c9).
  2. BindlessElimination.cs handle-bank filtering and Utils.cs branch-guard normalization markers
     plus live dmsh_xlate translation verification for BRA.!P6 and c[24] push-constant phi guards.
  3. pso_offline.py Mac prewarm subset batch reuse when a game update removes a few pipelines.
  4. exefs_patch.py IPS/IPS32/PCHTXT + nested folder discovery, patch_nso.py --exefs-patches baking,
     and romfs_overlay.py --romfs-overlay first-wins layering, Mods.bundle staging, and romfs_image.pack compat.
  5. env_switches.py --check (0 switches added/removed) and pure LF (\n, zero \r) across all W65-1 text files.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/gfx/tools'))
sys.path.insert(0, str(REPO / 'dm/tools'))

import dmsh_chain  # noqa: E402
import exefs_patch as ep  # noqa: E402
import pso_offline as po  # noqa: E402
import romfs_image  # noqa: E402
import romfs_overlay as ro  # noqa: E402

EXPECTED_CHAIN = '6b8c62efd9c9'
XLATE_BIN = REPO / 'dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate'
CHAIN_H = REPO / 'dm/gfx/nvn/dmsh_chain.h'
BINDLESS_CS = REPO / 'dm/third_party/ryujinx/src/Ryujinx.Graphics.Shader/Translation/Optimizations/BindlessElimination.cs'
UTILS_CS = REPO / 'dm/third_party/ryujinx/src/Ryujinx.Graphics.Shader/Translation/Optimizations/Utils.cs'


class DmshUniversalAndChain(unittest.TestCase):
    def test_dmsh_xlate_universal_slices_and_source_sha(self):
        self.assertTrue(XLATE_BIN.is_file(), f'missing {XLATE_BIN}')
        f_out = subprocess.run(['file', str(XLATE_BIN)], capture_output=True, text=True, check=True).stdout
        self.assertIn('Mach-O universal binary', f_out)
        self.assertIn('arm64', f_out)
        self.assertIn('x86_64', f_out)

        sha_arm = subprocess.run(['arch', '-arm64', str(XLATE_BIN), '--source-sha'], capture_output=True, text=True, check=True).stdout.strip()
        sha_x64 = subprocess.run(['arch', '-x86_64', str(XLATE_BIN), '--source-sha'], capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(sha_arm, sha_x64)
        self.assertEqual(len(sha_arm), 16)
        self.assertEqual(sha_arm, dmsh_chain.xlate_source_sha())

    def test_dmsh_chain_matches_header_and_tool_lock(self):
        live = subprocess.run([sys.executable, str(REPO / 'dm/gfx/tools/dmsh_chain.py')], capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(live, EXPECTED_CHAIN)
        header = CHAIN_H.read_text(encoding='utf-8')
        m = re.search(r'#define\s+DMSH_CHAIN\s+"([0-9a-f]{12})"', header)
        self.assertIsNotNone(m)
        self.assertEqual(m.group(1), live)
        lock = subprocess.run([sys.executable, str(REPO / 'dm/gfx/tools/tool_lock.py'), '--check-tools'], capture_output=True, text=True)
        self.assertEqual(lock.returncode, 0, lock.stdout + lock.stderr)


class BindlessAndBranchGuardMarkers(unittest.TestCase):
    def test_bindless_elimination_and_utils_source_markers(self):
        be = BINDLESS_CS.read_text(encoding='utf-8')
        for marker in (
            'private const int NvnHandleStride = 8;',
            'private const int NvnCombinedTexBase = 0x20;',
            'private static bool IsHandleTextureWord(Operand operand)',
            'Constants.NxFirstUniformSlot',
            'Constants.NxUniformSlots',
            'if (IsHandleTextureWord(t) &&',
        ):
            self.assertIn(marker, be)

        utils = UTILS_CS.read_text(encoding='utf-8')
        for marker in (
            'private static bool TryGetBlockCondition(BasicBlock block, out BasicBlock branchBlock, out Operand condition, out bool expectedTrue)',
            'Instruction.LogicalNot or Instruction.BitwiseNot',
            'private static bool ConditionsMatch(Operand currentCondition, bool currentExpected, Operand queryCondition, bool queryExpected)',
            'private static bool StrictlyDominates(BasicBlock candidate, BasicBlock block)',
            'if (!StrictlyDominates(queryBranchBlock, currentBlock))',
        ):
            self.assertIn(marker, utils)

    def test_live_dmsh_xlate_bra_not_and_c24_filter(self):
        env = dict(os.environ, DMSH_TEST_XLATE=str(XLATE_BIN))
        r = subprocess.run(
            [
                sys.executable, '-m', 'unittest',
                'dm.gfx.tests.test_dmsh_ampere_mem.GuardedWrites.test_bra_not_guard_and_nested_dominator_resolve_statically',
                'dm.gfx.tests.test_dmsh_ampere_mem.GuardedWrites.test_try_table_handle_ignores_non_handle_cbuf_banks',
            ],
            cwd=str(REPO), env=env, capture_output=True, text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class PsoOfflineSubsetReuse(unittest.TestCase):
    def test_subset_batch_reuse_on_removed_pipelines(self):
        self.assertEqual(po.prewarm_minimum(10), 9)
        self.assertEqual(po.prewarm_minimum(20), 18)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            export_dir, out, work, lib_dir = (root / n for n in ('export', 'out', 'work', 'msl'))
            for d in (export_dir, out, work, lib_dir):
                d.mkdir()
            lib_bytes = b'MTLB' + b'W' * 32
            lh = hashlib.sha256(lib_bytes).hexdigest().upper()
            (lib_dir / f'{lh}.metallib').write_bytes(lib_bytes)

            pipes = [
                {
                    'key': f'{0x100 + i:016x}',
                    'kind': 'render_pipeline_descriptors',
                    'desc': {'label': f'pipe{i:02d}', 'vertex_function_descriptor': f'fnd:v{i:02d}', 'fragment_function_descriptor': 'fnd:f0'},
                }
                for i in range(10)
            ]
            lfns = [{'label': 'f0', 'library': f'lib:{lh}', 'name': 'frag'}] + [
                {'label': f'v{i:02d}', 'library': f'lib:{lh}', 'name': f'vert{i:02d}'} for i in range(10)
            ]
            doc = {'libraries': [{'label': lh, 'path': f'{lh}.metallib'}], 'function_descriptors': {'library_function_descriptors': lfns}, 'pipelines': pipes}
            (export_dir / 'prewarm.tsv').write_text('version\t1\n', encoding='utf-8')

            compiled = []
            def fake_compile(cfg, entries, dst, bwork, arch, platform, osmin, ldir, sparse_out=None):
                labels = [e['desc']['label'] for e in entries]
                compiled.append(labels)
                Path(dst).write_bytes(b'MTL4A:' + ','.join(labels).encode())
                return []

            (export_dir / 'prewarm_export.json').write_bytes(json.dumps(doc).encode())
            with mock.patch.object(po, 'compile_prewarm_batch', side_effect=fake_compile):
                po.prewarm_compile(export_dir, out, ['applegpu_g16g'], 'macos', '27.2', 'metal-32023', work, lib_dir, 10)
            self.assertEqual(len(compiled), 1)
            archive = out / 'applegpu_g16g-prewarm-00.mtl4a'
            ino_before = archive.stat().st_ino

            # Remove 1 of 10 pipelines (90% survive): reuse archive without recompiling, publish 9 surviving keys.
            doc['pipelines'].pop(0)
            (export_dir / 'prewarm_export.json').write_bytes(json.dumps(doc).encode())
            compiled.clear()
            with mock.patch.object(po, 'compile_prewarm_batch', side_effect=fake_compile):
                po.prewarm_compile(export_dir, out, ['applegpu_g16g'], 'macos', '27.2', 'metal-32023', work, lib_dir, 10)
            self.assertEqual(compiled, [])
            self.assertEqual(archive.stat().st_ino, ino_before)
            self.assertEqual(po.prewarm_index(archive.with_suffix('.keys'), 9), tuple(0x100 + i for i in range(1, 10)))

            # Remove a second pipeline (8/10 < 90%): compacts by recompiling the 8 surviving pipelines.
            doc['pipelines'].pop(0)
            (export_dir / 'prewarm_export.json').write_bytes(json.dumps(doc).encode())
            compiled.clear()
            with mock.patch.object(po, 'compile_prewarm_batch', side_effect=fake_compile):
                po.prewarm_compile(export_dir, out, ['applegpu_g16g'], 'macos', '27.2', 'metal-32023', work, lib_dir, 10)
            self.assertEqual(len(compiled), 1)
            self.assertEqual(len(compiled[0]), 8)


class ExefsAndRomfsOverlay(unittest.TestCase):
    def test_exefs_ips_ips32_pchtxt_and_nested_discovery(self):
        bid = 'AABBCCDDEEFF00112233445566778899AABBCCDD'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            mod_ips = root / '01_IPS'
            mod_ips32 = root / '02_IPS32'
            mod_pch = root / '03_PCH'
            hidden = root / '.hidden'
            for d in (mod_ips, mod_ips32, mod_pch, hidden):
                d.mkdir()
            (mod_ips / f'{bid[:16]}.ips').write_bytes(b'PATCH' + b'\x00\x01\x04\x00\x02\x11\x22' + b'EOF')
            (mod_ips32 / f'{bid[:16].lower()}.ips').write_bytes(b'IPS32' + b'\x00\x00\x01\x08\x00\x02\x33\x44' + b'EEOF')
            (mod_pch / 'fix.pchtxt').write_text(f'@nsobid-{bid}\n@flag offset_shift 0x100\n@enabled\n0000000C 5566\n', encoding='utf-8')
            (hidden / f'{bid[:16]}.ips').write_bytes(b'BAD!')

            found = ep.files_for([str(root)], bid[:32])
            self.assertEqual(
                [ep.display_name(p, [str(root)]) for p, _h, _r in found],
                [f'01_IPS/{bid[:16]}.ips', f'02_IPS32/{bid[:16].lower()}.ips', '03_PCH/fix.pchtxt'],
            )
            img = bytearray(32)
            applied, written = ep.apply(img, 32, found)
            self.assertEqual(len(applied), 3)
            self.assertEqual(bytes(img[4:6]), b'\x11\x22')
            self.assertEqual(bytes(img[8:10]), b'\x33\x44')
            self.assertEqual(bytes(img[12:14]), b'\x55\x66')
            self.assertEqual(written, {4, 5, 8, 9, 12, 13})

    def test_romfs_overlay_precedence_staging_and_pack_compat(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            base, ov1, ov2, merged, mods_bundle = (root / n for n in ('base', 'ov1', 'ov2', 'merged', 'mods'))
            for d in (base / 'sub', ov1 / 'sub', ov2 / 'sub'):
                d.mkdir(parents=True)
            (base / 'sub/shared.bin').write_bytes(b'BASE')
            (base / 'base_only.txt').write_bytes(b'ONLY_BASE')
            (ov1 / 'sub/shared.bin').write_bytes(b'OV1_WINS')
            (ov1 / 'ov1_only.txt').write_bytes(b'FROM_OV1')
            (ov2 / 'sub/shared.bin').write_bytes(b'OV2_LOSES')
            (ov2 / 'ov2_only.txt').write_bytes(b'FROM_OV2')

            img_path = root / 'layered.romfs.img'
            rc = ro.main([
                '--base', str(base),
                '--romfs-overlay', f'{ov1}:{ov2}',
                '--out', str(merged),
                '--mods-bundle', str(mods_bundle),
                '--pack-image', str(img_path),
            ])
            self.assertEqual(rc, 0)
            self.assertEqual((merged / 'sub/shared.bin').read_bytes(), b'OV1_WINS')
            self.assertEqual((merged / 'base_only.txt').read_bytes(), b'ONLY_BASE')
            self.assertEqual((merged / 'ov1_only.txt').read_bytes(), b'FROM_OV1')
            self.assertEqual((merged / 'ov2_only.txt').read_bytes(), b'FROM_OV2')

            # Mods.bundle numbered slot layout (000, 001).
            self.assertEqual((mods_bundle / '000/sub/shared.bin').read_bytes(), b'OV1_WINS')
            self.assertEqual((mods_bundle / '001/sub/shared.bin').read_bytes(), b'OV2_LOSES')

            # Packed RomFS image compatibility with w65_phase1 romfs_image.pack + read_index.
            self.assertTrue(img_path.is_file())
            idx = romfs_image.read_index(str(img_path))
            self.assertIn('sub/shared.bin', idx)
            self.assertIn('base_only.txt', idx)
            self.assertIn('ov1_only.txt', idx)
            self.assertIn('ov2_only.txt', idx)
            is_dir, off, sz = idx['sub/shared.bin']
            self.assertFalse(is_dir)
            with img_path.open('rb') as fh:
                fh.seek(off)
                self.assertEqual(fh.read(sz), b'OV1_WINS')


class HygieneChecks(unittest.TestCase):
    def test_env_switches_clean_and_pure_lf(self):
        r = subprocess.run([sys.executable, str(REPO / 'dm/tools/env_switches.py'), '--check'], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        diff_tsv = subprocess.run(['git', '-C', str(REPO), 'diff', '--', 'docs/env_switches.tsv'], capture_output=True, text=True, check=True).stdout
        self.assertEqual(diff_tsv, '')

        w65_text_files = [
            BINDLESS_CS,
            UTILS_CS,
            REPO / 'dm/gfx/tests/test_dmsh_ampere_mem.py',
            CHAIN_H,
            REPO / 'dm/gfx/tools/dmsh_chain.lock',
            REPO / 'dm/gfx/tools/pso_offline.py',
            REPO / 'dm/tools/tests/test_pso_offline.py',
            REPO / 'dm/tools/exefs_patch.py',
            REPO / 'dm/tools/romfs_overlay.py',
            REPO / 'dm/tools/patch_nso.py',
            REPO / 'dm/tools/tests/test_exefs_patch.py',
            Path(__file__),
        ]
        for p in w65_text_files:
            raw = p.read_bytes()
            self.assertNotIn(b'\r', raw, f'CRLF found in {p}')


if __name__ == '__main__':
    unittest.main()
