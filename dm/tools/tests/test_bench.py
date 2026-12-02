#!/usr/bin/env python3
# scripts/bench.py: the measured window of the host's per-frame rows (DM_NVN_TSV) and the percentiles taken from it, and the profiles' bench.tsv routes
import signal
import argparse, contextlib, importlib.util, io, json, os, sys, tempfile, unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('bench', REPO / 'scripts/bench.py'); bench = importlib.util.module_from_spec(spec); spec.loader.exec_module(bench)


class Bench(unittest.TestCase):
    def test_window_and_percentiles(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / 'frames.tsv'
            rows = ['# kind: nvn-per-frame', 'frame\tname\tvalue']
            for i in range(200):   # 100 frames before the window, 100 in it: 99 of 10 ms and one of 50 ms; the GPU time of the last frame in the window not known yet
                t = 10 + i * 0.01
                rows += [f'{i}\t@t_s\t{t:.3f}', f'{i}\t@frame_ms\t{50.0 if i == 150 else 10.0}', f'{i}\t@presented_ms\t{-1 if i == 160 else 8.333}']
                if i < 199: rows.append(f'{i}\t@gpu_ms\t{7.0 + (i % 10) * 0.1:.1f}')
                rows.append(f'{i}\tnvnQueueSubmitCommands\t3')   # call-count rows are not timing rows
            f.write_text('\n'.join(rows) + '\n')
            ft, shown, gpu, dropped, n = bench.frames(f, 11.0, 12.0)
            self.assertEqual(n, 100); self.assertEqual(len(ft), 100); self.assertEqual(dropped, 1); self.assertEqual(len(shown), 99); self.assertEqual(len(gpu), 99)
            s = bench.summary(ft, shown, gpu, dropped, n, 1.0, 1000 / 120)
            self.assertEqual(s['fps'], 100.0); self.assertEqual(s['frame_p50'], 10.0); self.assertEqual(s['frame_p99'], 10.0); self.assertEqual(s['frame_max'], 50.0)
            self.assertEqual(s['over_budget'], 1)   # only the 50 ms frame is longer than 1.5 × 8.33 ms

    def test_percentile(self):
        xs = list(range(1, 101))
        self.assertEqual(bench.pct(xs, 50), 50); self.assertEqual(bench.pct(xs, 99), 99); self.assertEqual(bench.pct(xs, 100), 100); self.assertIsNone(bench.pct([], 50))

    def test_profile_routes(self):   # every bench.tsv parses: four columns at least, numbers in the window columns
        for t in (REPO / 'dm/games').glob('*/bench.tsv'):
            rs = bench.routes(t.parent.name)
            self.assertTrue(rs, t)
            for name, r in rs.items(): self.assertTrue(r['keys'] and r['secs'] > 0 and r['from'] >= 0, f'{t}: {name}')

    def test_optional_metrics_across_runs(self):
        runs = [{'frames': 2, 'fps': 60, 'gpu_p50': None}, {'frames': 2, 'fps': 58, 'gpu_p50': 7, 'game_speed': 1.0},
                {'frames': 2, 'fps': 62, 'gpu_p50': 9}, {'frames': 0, 'fps': 1, 'game_speed': 0.1}]
        for order in (runs, list(reversed(runs))):
            row = bench.table({'base': order}, ['fps', 'gpu_p50', 'game_speed', 'missing']).splitlines()[-1]
            self.assertEqual(row, '| base | 3 | 60 (58–62) | 8 (7–9) | 1 | – |')

    def test_cli_relative_paths(self):
        with mock.patch.dict(os.environ), tempfile.TemporaryDirectory() as d:
            os.environ.pop('DM_PSO_BUNDLE', None)   # exercise the default regardless of the caller's archive override
            root = Path(d); gid = '01007EF00011E000'; build = root / f'{gid}_build'
            (build / 'run/save').mkdir(parents=True); (build / 'run/save/sentinel').write_text('original')
            (build / 'extract/v0/RomFS').mkdir(parents=True); (build / 'pso/mac').mkdir(parents=True)   # the offline archive the Mac app bundles
            (root / 'variant/patched_v0').mkdir(parents=True)
            (root / 'variant/msl').mkdir(); (root / 'variant/pso').mkdir(); (root / 'variant/shmap.tsv').write_text('# synthetic\n')
            host = root / 'variant/host'
            host.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
paths = [sys.argv[1]] + [os.environ[k] for k in ('DM_ROOT', 'DM_ROMFS', 'DM_SAVE', 'DM_TEMP', 'DM_MSL_DIR', 'DM_NVN_SHMAP', 'DM_NVN_TSV', 'DM_CTL', 'DM_PSO_BUNDLE')]
assert all(pathlib.Path(p).is_absolute() for p in paths), paths
assert pathlib.Path(sys.argv[1]).is_dir()
assert pathlib.Path(os.environ['DM_MSL_DIR']).is_dir()
assert pathlib.Path(os.environ['DM_PSO_BUNDLE']) == pathlib.Path(os.environ['DM_ROOT']) / 'pso/mac'
assert pathlib.Path(os.environ['DM_NVN_SHMAP']).is_file()
archive = os.environ['DM_PSO_ARCHIVE']
assert archive == 'off' or pathlib.Path(archive).is_absolute() and pathlib.Path(archive).is_dir()
save = pathlib.Path(os.environ['DM_SAVE']) / 'sentinel'
assert save.read_text() == 'original'
save.write_text('child changed its copy')
pathlib.Path(os.environ['DM_NVN_TSV']).write_text('1\\t@t_s\\t0.01\\n1\\t@frame_ms\\t10\\n')
pathlib.Path('paths.json').write_text(json.dumps(paths))
import signal
while True: signal.pause()   # a host stays up until the script stops it: one that exits by itself, even with 0, fails the run (test_host_early_exit)
''')
            host.chmod(0o755)
            route = {'keys': '0:A', 'from': 0, 'secs': 0.1, 'about': 'synthetic'}
            cwd = Path.cwd()
            try:
                os.chdir(root)
                variant = 'base:host=variant/host,patched=variant/patched_v0,msl=variant/msl,shmap=variant/shmap.tsv'
                for extra in (['--variant', variant + ',pso=variant/pso'], ['--variant', variant, '--pso-archive', 'variant/pso'],
                              ['--variant', variant + ',pso=off'], ['--variant', variant, '--pso-archive', 'off']):
                    with mock.patch.object(sys, 'argv', ['bench.py', build.name, '--out', 'relative-results', '--runs', '1', '--no-hud'] + extra), \
                         mock.patch.object(bench, 'routes', return_value={'test': route}), mock.patch.object(bench, 'EXIT_TAIL', 1.0), contextlib.redirect_stdout(io.StringIO()):
                        with self.assertRaises(SystemExit) as ex: bench.main()
                    self.assertEqual(ex.exception.code, 0, (root / 'relative-results/base-1/log.txt').read_text())
                    self.assertNotIn('host_exit', json.loads((root / 'relative-results/results.json').read_text())['results']['base'][0])
                    results = json.loads((root / 'relative-results/results.json').read_text())
                    self.assertEqual(results['results']['base'][0]['frames'], 1)
                    self.assertTrue((root / 'relative-results/results.md').is_file())
                    self.assertEqual((build / 'run/save/sentinel').read_text(), 'original')
            finally:
                os.chdir(cwd)

    def test_host_early_exit(self):
        # upstream 4bc156259: a host that ends before the script stops it (an exit code, an early exit 0, a signal) keeps its partial timings and its exit code in results.json,
        # is left out of the medians, is named on stdout, and makes the script exit with 1; a host that stays up is a good run
        with mock.patch.dict(os.environ), tempfile.TemporaryDirectory() as d:
            os.environ.pop('DM_PSO_BUNDLE', None)
            root = Path(d); gid = '01007EF00011E000'; build = root / f'{gid}_build'
            for sub in ('patched_v0', 'extract/v0/RomFS', 'run/save'): (build / sub).mkdir(parents=True)
            host = root / 'host'
            host.write_text('''#!/bin/sh
printf '1\\t@t_s\\t0.01\\n1\\t@frame_ms\\t10\\n' > "$DM_NVN_TSV"
case "$FAKE_EXIT" in
    stay) exec sleep 60 ;;
    kill) kill -9 $$ ;;
    *) exit "$FAKE_EXIT" ;;
esac
''')
            host.chmod(0o755)
            route = {'keys': '0:A', 'from': 0, 'secs': 0.1, 'about': 'synthetic'}
            for mode, want_rc, want_exit in (('stay', 0, None), ('70', 1, 70), ('0', 1, 0), ('kill', 1, -signal.SIGKILL)):
                out = root / f'out-{mode}'; buf = io.StringIO()
                argv = ['bench.py', str(build), '--out', str(out), '--runs', '1', '--no-hud', '--variant', f'base:host={host},FAKE_EXIT={mode}']
                with mock.patch.object(sys, 'argv', argv), mock.patch.object(bench, 'routes', return_value={'test': route}), \
                     mock.patch.object(bench, 'EXIT_TAIL', 0.4), contextlib.redirect_stdout(buf):
                    with self.assertRaises(SystemExit) as ex: bench.main()
                self.assertEqual(ex.exception.code, want_rc, mode)
                r = json.loads((out / 'results.json').read_text())['results']['base'][0]
                self.assertEqual(r['frames'], 1, mode)
                self.assertEqual(r.get('host_exit'), want_exit, mode)
                md = (out / 'results.md').read_text()
                if want_exit is None: self.assertIn('| base | 1 | 10 |', md)
                else:
                    self.assertIn('| base | 0 | – |', md)
                    self.assertIn(f'host exited early with {want_exit}', buf.getvalue())
        self.assertEqual(bench.table({'failed': [{'frames': 2, 'fps': 1, 'host_exit': 70}]}, ['fps', 'gpu_p50']).splitlines()[-1], '| failed | 0 | – | – |')

    def test_out_folder_lock_and_stale_files(self):
        # upstream ed044282c: one writer per --out folder, a run folder cleared of this script's own files before a rerun, results written whole
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / 'out'; run = out / 'base-1'; (run / 'save').mkdir(parents=True); (run / 'temp').mkdir()
            for name in ('frames.tsv', 'log.txt', 'ctl', 'shot_12s.png', 'keep.txt', 'save/old', 'temp/old'): (run / name).write_text('stale')
            bench._clean_run_dir(run)
            self.assertEqual(sorted(p.name for p in run.iterdir()), ['keep.txt'])
            bench._write_atomic(out / 'results.md', 'whole')
            self.assertEqual((out / 'results.md').read_text(), 'whole')
            self.assertEqual([p.name for p in out.iterdir() if p.name.endswith('.tmp')], [])
            with bench.hold_out_lock(out):
                self.assertEqual((out / '.bench.lock').read_text().strip(), str(os.getpid()))
                with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as ex:
                    with bench.hold_out_lock(out): self.fail('a second writer of the same folder got the lock')
                self.assertEqual(ex.exception.code, 1); self.assertIn('already writing', err.getvalue())
            with bench.hold_out_lock(out): pass   # released: the next invocation takes it

    def test_failed_launch_releases_lock(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d); build = root / 'build'; (build / 'patched_v0').mkdir(parents=True); (build / 'extract/v0/RomFS').mkdir(parents=True)
            save = root / 'source-save'; save.mkdir(); lock = root / 'bench.lock'
            a = argparse.Namespace(save=save, pso_archive=None, fps=None, scale=None, env=[], no_hud=True, shots=None)
            with self.assertRaises(FileNotFoundError):
                bench.run_one(a, '01007EF00011E000', build, {'host': str(root / 'missing-host')}, {'keys': '0:A', 'from': 0, 'secs': 1}, root / 'out', lock)
            self.assertFalse(lock.exists(), 'a failed launch must not block the next benchmark')

    def test_cloud_saves_off(self):   # an inherited DM_SAVE_SYNC would sync the run's scratch save with the player's cloud save (docs/reference/services.md)
        with tempfile.TemporaryDirectory() as d:
            root = Path(d); build = root / 'build'; (build / 'patched_v0').mkdir(parents=True); (build / 'extract/v0/RomFS').mkdir(parents=True)
            save = root / 'source-save'; save.mkdir()
            a = argparse.Namespace(save=save, pso_archive=None, fps=None, scale=None, env=[], no_hud=True, shots=None)
            seen = {}
            def popen(cmd, env, **kw): seen.update(env); raise FileNotFoundError(cmd[0])
            route = {'keys': '0:A', 'from': 0, 'secs': 1}
            with mock.patch.dict(os.environ, DM_SAVE_SYNC=str(root / 'cloud'), DM_SAVE_SYNC_CHOICE='cloud'), mock.patch.object(bench.subprocess, 'Popen', popen):
                with self.assertRaises(FileNotFoundError): bench.run_one(a, '01007EF00011E000', build, {'host': str(root / 'host')}, route, root / 'out', None)
                self.assertEqual(seen['DM_SAVE_SYNC'], '0'); self.assertNotIn('DM_SAVE_SYNC_CHOICE', seen)
                with contextlib.redirect_stderr(io.StringIO()):
                    for var, env in (({'host': str(root / 'host'), 'DM_SAVE_SYNC': str(root / 'cloud')}, []), ({'host': str(root / 'host')}, [f'DM_SAVE_SYNC={root}/cloud'])):
                        with self.assertRaises(SystemExit): bench.run_one(argparse.Namespace(**{**vars(a), 'env': env}), '01007EF00011E000', build, var, route, root / 'out', None)
                seen.clear()
                with self.assertRaises(FileNotFoundError): bench.run_one(argparse.Namespace(**{**vars(a), 'env': ['DM_SAVE_SYNC=0']}), '01007EF00011E000', build, {'host': str(root / 'host')}, route, root / 'out', None)
                self.assertEqual(seen['DM_SAVE_SYNC'], '0')


if __name__ == '__main__':
    unittest.main()
