"""Tests for dm/ios/tools/stage_resources.sh: stat short-circuit, APFS clonefile updates, pso/aoc directory sync, AppleDouble cleanup, and outside-bundle .romfs.checked validation cache."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[3]
STAGE = REPO / 'dm/ios/tools/stage_resources.sh'
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs_image


class StageResources(unittest.TestCase):
    def _fixture(self, root: Path):
        srcroot = root / 'xcode'
        gen = srcroot / 'Gen'
        gen.mkdir(parents=True)
        raw_romfs = root / 'raw_romfs'
        (raw_romfs / 'Data').mkdir(parents=True)
        (raw_romfs / 'Data' / 'marker').write_bytes(b'ok')
        (raw_romfs / 'Data' / 'payload.bin').write_bytes(b'A' * 4096)
        romfs_img = root / 'RomFS.img'
        romfs_image.pack(raw_romfs, romfs_img)

        chain_h = REPO / 'dm/gfx/nvn/dmsh_chain.h'
        chain = next(
            line.split('"')[1]
            for line in chain_h.read_text().splitlines()
            if line.startswith('#define DMSH_CHAIN "')
        )
        msl_dir = f'b-{chain}'
        shaders = root / f'{msl_dir}.img'
        raw_msl = root / 'raw_msl'
        raw_msl.mkdir()
        (raw_msl / 'a.metallib').write_bytes(b'MTLB' + b'1' * 128)
        romfs_image.pack(raw_msl, shaders)

        pso = root / 'pso'
        (pso / 'nested').mkdir(parents=True)
        (pso / 'prebuilt.tsv').write_text('# stamp\n')
        (pso / 'g19p.mtl4a').write_bytes(b'P' * 4096)
        (pso / 'nested' / 'part.bin').write_bytes(b'N' * 1024)

        aoc = root / 'aoc'
        aoc.mkdir()
        (aoc / '1.img').write_bytes(b'D' * 1024)

        dd = root / 'dd'
        app = dd / 'DmIOS.app'
        app.mkdir(parents=True)

        env_file = gen / 'resources.env'
        env_file.write_text(
            f'DM_RESOURCE_ROMFS={romfs_img}\n'
            f'DM_RESOURCE_MARKER=Data/marker\n'
            f'DM_RESOURCE_SHADERS={shaders}\n'
            f'DM_RESOURCE_MSLDIR={msl_dir}\n'
            f'DM_RESOURCE_AOC={aoc}\n'
            f'DM_RESOURCE_PSO={pso}\n'
            f'DM_RESOURCE_CHAIN_H={chain_h}\n'
            f'DM_RESOURCE_DATA_DIR={root}\n'
            f'DM_RESOURCE_TITLE=0100000000000000\n'
            f'DM_RESOURCE_VERSION=1.0\n'
            f'DM_RESOURCE_BUILD=v0\n'
        )
        return {
            'srcroot': srcroot,
            'gen': gen,
            'app': app,
            'dd': dd,
            'romfs_img': romfs_img,
            'shaders': shaders,
            'msl_dir': msl_dir,
            'pso': pso,
            'aoc': aoc,
        }

    def _run(self, fx, extra_env=None, path_prefix: Path | None = None):
        env = dict(os.environ)
        env.update(
            PLATFORM_NAME='iphoneos',
            SRCROOT=str(fx['srcroot']),
            TARGET_BUILD_DIR=str(fx['dd']),
            UNLOCALIZED_RESOURCES_FOLDER_PATH='DmIOS.app',
            DM_COPY_GAME_RESOURCES='YES',
            DM_COPY_ROMFS='YES',
        )
        if path_prefix is not None:
            env['PATH'] = f"{path_prefix}:{env.get('PATH', '')}"
        if extra_env:
            env.update(extra_env)
        return subprocess.run(['/bin/bash', str(STAGE)], env=env, capture_output=True, text=True)

    def _make_python_spy(self, root: Path):
        bin_dir = root / 'spybin'
        bin_dir.mkdir(exist_ok=True)
        count_file = root / 'romfs_py.count'
        real_py = subprocess.run(['which', 'python3'], capture_output=True, text=True, check=True).stdout.strip()
        shim = bin_dir / 'python3'
        shim.write_text(
            f'#!/bin/bash\n'
            f'case "$*" in *romfs.py*) echo 1 >> "{count_file}" ;; esac\n'
            f'exec "{real_py}" "$@"\n'
        )
        shim.chmod(0o755)
        return bin_dir, count_file

    def _hidden_under(self, app: Path):
        out = []
        for p in app.rglob('*'):
            if p.name.startswith('.'):
                out.append(p.relative_to(app).as_posix())
        return out

    def test_first_and_repeat_run_short_circuit_and_stay_clean(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            fx = self._fixture(root)
            spy_bin, count_file = self._make_python_spy(root)

            r1 = self._run(fx, path_prefix=spy_bin)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue((fx['app'] / 'romfs.img').is_file())
            self.assertTrue((fx['app'] / 'msl' / f"{fx['msl_dir']}.img").is_file())
            self.assertTrue((fx['app'] / 'pso' / 'g19p.mtl4a').is_file())
            self.assertTrue((fx['app'] / 'pso' / 'nested' / 'part.bin').is_file())
            self.assertTrue((fx['app'] / 'aoc' / '1.img').is_file())
            self.assertTrue((fx['gen'] / '.romfs.checked').is_file())
            self.assertEqual(self._hidden_under(fx['app']), [])
            self.assertEqual(len(count_file.read_text().splitlines()), 1)

            targets = [
                fx['app'] / 'romfs.img',
                fx['app'] / 'msl' / f"{fx['msl_dir']}.img",
                fx['app'] / 'pso' / 'g19p.mtl4a',
                fx['app'] / 'aoc' / '1.img',
            ]
            before = {p: (p.stat().st_ino, p.stat().st_ctime_ns) for p in targets}
            time.sleep(0.05)

            r2 = self._run(fx, path_prefix=spy_bin)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            after = {p: (p.stat().st_ino, p.stat().st_ctime_ns) for p in targets}
            self.assertEqual(after, before, 'repeat unchanged run must not rewrite existing files')
            self.assertEqual(len(count_file.read_text().splitlines()), 1, 'repeat run must skip romfs.py via .romfs.checked')
            self.assertEqual(self._hidden_under(fx['app']), [])

    def test_sync_dir_files_updates_only_changed_removes_stale_and_strips_appledouble(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            fx = self._fixture(root)
            self.assertEqual(self._run(fx).returncode, 0)

            stale = fx['app'] / 'pso' / 'obsolete.mtl4a'
            stale.write_bytes(b'old')
            stale_dir = fx['app'] / 'pso' / 'obsolete_dir'
            stale_dir.mkdir()
            (stale_dir / 'x').write_bytes(b'x')

            # Plant AppleDouble and .DS_Store sidecars in source and destination
            (fx['pso'] / '._g19p.mtl4a').write_bytes(b'ad')
            (fx['pso'] / '.DS_Store').write_bytes(b'ds')
            (fx['app'] / 'pso' / '._leftover').write_bytes(b'ad')

            unchanged = fx['app'] / 'pso' / 'prebuilt.tsv'
            unchanged_before = (unchanged.stat().st_ino, unchanged.stat().st_ctime_ns)
            time.sleep(0.05)
            changed_src = fx['pso'] / 'g19p.mtl4a'
            changed_src.write_bytes(b'Q' * 8192)
            # Ensure mtime advances even on coarse filesystems
            os.utime(changed_src, (time.time() + 2, time.time() + 2))

            r = self._run(fx)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual((unchanged.stat().st_ino, unchanged.stat().st_ctime_ns), unchanged_before)
            self.assertEqual((fx['app'] / 'pso' / 'g19p.mtl4a').read_bytes(), b'Q' * 8192)
            self.assertFalse(stale.exists())
            self.assertFalse(stale_dir.exists())
            self.assertEqual(self._hidden_under(fx['app']), [])

    def test_copy_romfs_no_and_disconnected_drive_failure(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            fx = self._fixture(root)
            self.assertEqual(self._run(fx).returncode, 0)

            r_sep = self._run(fx, extra_env={'DM_COPY_ROMFS': 'NO'})
            self.assertEqual(r_sep.returncode, 0, r_sep.stderr)
            self.assertFalse((fx['app'] / 'romfs.img').exists())
            self.assertTrue((fx['app'] / 'romfs.id').is_file())
            self.assertIn('DMROMFSID1', (fx['app'] / 'romfs.id').read_text())
            self.assertEqual(self._hidden_under(fx['app']), [])

            # Simulate disconnected external drive despite warm .romfs.checked
            fx['romfs_img'].unlink()
            r_missing = self._run(fx, extra_env={'DM_COPY_ROMFS': 'NO'})
            self.assertNotEqual(r_missing.returncode, 0)
            self.assertIn('[RED] Game files unavailable', r_missing.stderr)

    def test_sync_file_strips_existing_appledouble_sidecar(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            fx = self._fixture(root)
            self.assertEqual(self._run(fx).returncode, 0)
            # Update romfs source and leave an AppleDouble sidecar next to dest
            (fx['app'] / '._romfs.img').write_bytes(b'ad')
            new_raw = root / 'raw2'
            (new_raw / 'Data').mkdir(parents=True)
            (new_raw / 'Data' / 'marker').write_bytes(b'ok2')
            romfs_image.pack(new_raw, fx['romfs_img'])
            os.utime(fx['romfs_img'], (time.time() + 2, time.time() + 2))
            r = self._run(fx)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse((fx['app'] / '._romfs.img').exists())
            self.assertEqual(self._hidden_under(fx['app']), [])

    def test_sync_dir_files_strips_tmp_leftovers_on_initial_and_incremental_runs(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            fx = self._fixture(root)
            (fx['pso'] / 'g19p.mtl4a.tmp-999').write_bytes(b'leftover')
            r1 = self._run(fx)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertFalse((fx['app'] / 'pso' / 'g19p.mtl4a.tmp-999').exists(), 'initial copy must strip *.tmp-*')

            (fx['app'] / 'pso' / 'interrupted.mtl4a.tmp-888').write_bytes(b'interrupted')
            r2 = self._run(fx)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertFalse((fx['app'] / 'pso' / 'interrupted.mtl4a.tmp-888').exists(), 'incremental sync must remove *.tmp-*')
            self.assertIn("stat -f '%z:%Fm'", STAGE.read_text(), 'sync_file must compare sub-second mtimes')


if __name__ == '__main__':
    unittest.main()
