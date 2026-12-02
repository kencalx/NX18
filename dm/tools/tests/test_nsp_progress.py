"""NSP script progress (scripts/build_ipa_from_nsp.py --progress): the json mode's events, a count held back and sent by the ticker, a failed step's log tail,
and the human modes' lines; no game files, keys or Xcode needed (temporary files only in a temporary folder)."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[3] / 'scripts/build_ipa_from_nsp.py'
spec = importlib.util.spec_from_file_location('build_ipa_from_nsp', SCRIPT)
nsp = importlib.util.module_from_spec(spec); spec.loader.exec_module(nsp)

class OneTick:
    """A ticker stop event that lets one tick through"""
    def __init__(self): self.n = 0
    def wait(self, timeout): self.n += 1; return self.n > 1
    def is_set(self): return False

class Json(unittest.TestCase):
    def setUp(self):
        self.now, self.out = 100.0, io.StringIO()
        self.prog = nsp.Progress('json')
        for cm in (contextlib.redirect_stdout(self.out), mock.patch.object(nsp.time, 'monotonic', side_effect=lambda: self.now),
                   mock.patch.object(nsp.threading, 'Thread'), mock.patch.object(nsp, 'PROG', self.prog)):   # no real ticker: the tests tick it themselves
            cm.__enter__(); self.addCleanup(cm.__exit__, None, None, None)

    def events(self, ev=None):
        return [e for e in map(json.loads, self.out.getvalue().splitlines()) if ev in (None, e['ev'])]

    def test_warned_stage_end(self):   # a stage that finished without what it makes (the pipeline archive): ok, with a warn flag the launcher can show
        self.prog.plan(2)
        self.prog.stage('Pipeline archive'); self.prog.end('failed, the app is packed without one', warn=True)
        self.prog.stage('pack'); self.prog.end('done')
        e = self.events('stage_end')
        self.assertEqual([(x['ok'], x.get('warn')) for x in e], [(True, True), (True, None)])

    def test_events(self):
        self.prog.plan(2)
        self.prog.stage('extract Pokémon', step='reading', done=0, total=10, unit='files', est=True)
        self.prog.set(step='writing', done=2, total=4)
        self.prog.say('[RED] two\nlines')
        self.prog.end('4 files')
        self.prog.stage('rewrite')
        self.prog.close(ok=False); self.prog.close(ok=False)
        es = self.events()
        self.assertEqual([e['ev'] for e in es], ['stage', 'progress', 'step', 'progress', 'say', 'stage_end', 'stage', 'progress', 'stage_end'])
        self.assertEqual([es[0][k] for k in ('k', 'n', 'name', 'step')], [1, 2, 'extract Pokémon', 'reading'])
        self.assertEqual([es[1][k] for k in ('frac', 'est', 'eta')], [0, True, None])
        self.assertEqual([es[3][k] for k in ('step', 'frac', 'unit', 'est')], ['writing', 0.5, '', False])   # a new step starts with no count
        self.assertEqual(es[4]['msg'], '[RED] two\nlines')
        self.assertEqual([es[5][k] for k in ('ok', 'summary')], [True, '4 files'])
        self.assertEqual([es[7][k] for k in ('done', 'total', 'frac')], [None, None, None])
        self.assertFalse(es[8]['ok'])
        self.assertIn('Pokémon', self.out.getvalue())   # not escaped

    def test_count_held_back(self):
        self.prog.stage('rewrite', done=0, total=3, unit='modules')
        self.now += 1; self.prog.set(done=1)
        self.now += 0.1; self.prog.set(done=2)   # within JSON_INTERVAL of the last event
        self.prog._tick(OneTick())
        self.assertEqual([e['done'] for e in self.events('progress')], [0, 1])
        self.now += 0.5; self.prog._tick(OneTick())   # the ticker sends it
        self.assertEqual([e['done'] for e in self.events('progress')], [0, 1, 2])
        self.prog.set(done=3); self.prog.end()   # held back again, then sent before stage_end
        es = self.events()
        self.assertEqual([es[-2][k] for k in ('done', 'frac')], [3, 0.99])
        self.assertEqual(es[-1]['ev'], 'stage_end')

    def test_no_prompt(self):
        with mock.patch.object(nsp, 'in_ipython', return_value=True), mock.patch('builtins.input') as inp:
            with self.assertRaisesRegex(nsp.BuildError, 'does not prompt'): nsp.ask('NSP folder: ', 'the NSP folder')
        inp.assert_not_called()

    def test_failed_step(self):
        self.prog.stage('child')
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'child.log'
            with self.assertRaisesRegex(nsp.BuildError, 'exit code 7'):
                nsp.run([sys.executable, '-c', 'import sys; print("out"); print("err", file=sys.stderr); sys.exit(7)'], log)
            self.assertEqual(sorted(log.read_text().split()), ['err', 'out'])
        es = self.events()
        self.assertEqual([e['ev'] for e in es], ['stage', 'progress', 'stage_end', 'say'])
        self.assertFalse(es[2]['ok'])
        self.assertTrue('out' in es[3]['msg'] and 'err' in es[3]['msg'])

    def test_game(self):   # which game the app is (issue #1627): the event, then the message for people
        app, icon = Path('/b/Zelda.app'), Path('/b/x/extract/v131072/icon.jpg')
        nsp.say_game(0x0400486024DEC000, 'The Legend of Zelda', '1.0', 'org.nxnative.0400486024dec000', app, icon)
        nsp.say_game(0x0400486024DEC000, 'Zelda', '1.0', 'b', None, None)   # an Xcode project, a game without an icon
        es = self.events()
        self.assertEqual([e['ev'] for e in es], ['game', 'say', 'game', 'say'])
        self.assertEqual({k: v for k, v in es[0].items() if k != 't'}, {'ev': 'game', 'title_id': '0400486024DEC000', 'name': 'The Legend of Zelda', 'version': '1.0',
                                                                   'bundle_id': 'org.nxnative.0400486024dec000', 'out': str(app), 'icon': str(icon), 'build': None})
        self.assertIn(f'; app: {app}', es[1]['msg'])
        self.assertEqual((es[2]['out'], es[2]['icon']), (None, None))
        self.assertNotIn('; app:', es[3]['msg'])
        self.prog.mode = 'lines'; nsp.say_game(1, 'Zelda', '1.0', 'b', Path('/b/z.ipa'), None)   # the human modes get only the message
        self.assertNotIn('"ev"', self.out.getvalue().splitlines()[-1])

    def test_game_build(self):   # main's build ID of the packed version (Beam N3): 16 hex digits, upper case, as cheat files and mod folders name it
        with tempfile.TemporaryDirectory() as tmp:
            exefs = Path(tmp)
            self.assertIsNone(nsp.main_build(exefs), 'no main: a sparse base game')
            (exefs / 'main').write_bytes(bytes(0x40) + bytes.fromhex('79e5950ffa85acf6' + '00' * 8))
            nsp.say_game(1, 'Zelda', '1.0', 'b', None, None, nsp.main_build(exefs))
        self.assertEqual(self.events('game')[0]['build'], '79E5950FFA85ACF6')

    def test_mods_event(self):   # what the packer took and left out (Beam N4)
        info = {'folder': '/g/mods', 'report': '/g/b/mods_stage/v0.txt', 'cheats': True, 'offered': [{'role': 'fps', 'mod': '60 FPS', 'runs': 3, 'left_out': []}],
                'left_out': [{'path': 'contents/x/romfs', 'why': 'a RomFS mod (only code patches are packed)'}]}
        nsp.mods_event(0x0100DCA0064A6000, '79E5950FFA85ACF6', info)
        e = self.events('mods')[0]
        self.assertEqual({k: v for k, v in e.items() if k != 't'}, dict(info, ev='mods', title_id='0100DCA0064A6000', build='79E5950FFA85ACF6'))

    def test_identify_dump(self):   # --identify on a dump folder (Beam N2): every version, its build, no profile, nothing written beside the game
        sys.path.insert(0, str(SCRIPT.parents[1] / 'dm/games')); sys.path.insert(0, str(SCRIPT.parents[1] / 'dm/tools'))
        import profile_guess, nacp
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(nsp, 'pg', profile_guess, create=True), mock.patch.object(nsp, 'nacp', nacp, create=True):
            d = Path(tmp) / 'Game'
            vers = {}
            for ver, bid in (('base', 'aa' * 8), ('updates/65536', 'bb' * 8)):
                v = d / ver; (v / 'exefs').mkdir(parents=True); (v / 'romfs').mkdir()
                (v / 'exefs/main.npdm').write_bytes(b'META'); (v / 'exefs/main').write_bytes(bytes(0x40) + bytes.fromhex(bid + '00' * 8))
                vers[ver] = v
            fam = {'base': vers['base'], 'updates': [(65536, vers['updates/65536'])], 'dlc': [(0x0100000000AAB001, None, d / 'dlc')], 'dump': True}
            gm = mock.Mock(); gm.by_title.return_value = None; gm.by_build.return_value = None
            before = sorted(p.relative_to(d) for p in d.rglob('*'))
            nsp.identify(d, 0x0100000000AAA000, fam, None, SCRIPT.parents[1], {}, gm, 'folder')
            self.assertEqual(sorted(p.relative_to(d) for p in d.rglob('*')), before, 'nothing written beside the game')
        e = self.events('identify')[0]
        self.assertEqual((e['title_id'], e['name'], e['platform'], e['kind'], e['packs'], e['profile']), ('0100000000AAA000', 'Game', 'switch1', 'folder', 'v65536', None))
        self.assertEqual([(v['version'], v['build'], v['registered']) for v in e['versions']], [('v0', 'AAAAAAAAAAAAAAAA', None), ('v65536', 'BBBBBBBBBBBBBBBB', None)])
        self.assertEqual(e['dlc'], [{'title_id': '0100000000AAB001', 'version': None}])

    def art(self, result=None, error=None, manual=None, key='', env_key=None, online=True, given=None, given_logo=None):
        """launcher_art with game_art.settle stubbed (no network): what settle was asked, the events and the messages"""
        calls, env = [], {k: v for k, v in nsp.os.environ.items() if k != 'STEAMGRIDDB_KEY'}
        if env_key is not None: env['STEAMGRIDDB_KEY'] = env_key
        def settle(title_id, name, art_dir, *, given, online, key, say, given_logo=None):
            calls.append(dict(title_id=title_id, name=name, art_dir=art_dir, given=given, given_logo=given_logo, online=online, key=key))
            say('launcher art: from the stub')
            if error: raise error
            return result
        with mock.patch.object(nsp.game_art, 'settle', settle), mock.patch.object(nsp, 'STEAMGRIDDB_KEY', key), mock.patch.object(nsp, '_ENV_KEY', ''), \
             mock.patch.dict(nsp.os.environ, env, clear=True):
            r = nsp.launcher_art(0x0100F2C0115B6000, "Luigi's Mansion 3", Path('/b/w'), given, online, manual, given_logo)
            self.assertFalse('STEAMGRIDDB_KEY' in nsp.os.environ, 'read once, then out of the environment the tools inherit')
        return r, calls, self.events() if self.prog.mode == 'json' else []

    def test_art(self):   # the launcher's art: settle once with the application's title ID and the build folder's art/, then the event art (the event game is left as it is)
        art, about, manual = Path('/b/w/art/art.jpg'), Path('/b/w/art/about.json'), Path('/m/manual.pdf')
        url = 'https://img-eshop.cdn.nintendo.net/i/banner.jpg'
        r, calls, es = self.art({'art': art, 'source': 'titledb', 'url': url, 'logo': None, 'about': about}, manual=manual, given=Path('/g/art.png'), online=False)
        self.assertEqual(r, (art, about, manual, None))
        self.assertEqual(calls, [dict(title_id=0x0100F2C0115B6000, name="Luigi's Mansion 3", art_dir=Path('/b/w/art'), given=Path('/g/art.png'), given_logo=None, online=False, key='')])
        self.assertEqual([e['ev'] for e in es], ['say', 'say', 'art'])
        self.assertEqual(es[1]['msg'].split('] ', 1)[1], f'manual: {manual}')
        self.assertEqual({k: v for k, v in es[2].items() if k != 't'}, {'ev': 'art', 'path': str(art), 'source': 'titledb', 'url': url, 'logo': None, 'about': str(about), 'manual': str(manual)})
        self.out.truncate(0); self.out.seek(0)
        r, _, es = self.art({'art': None, 'source': None, 'url': None, 'logo': None, 'about': None})   # nothing found: the launcher blurs the icon
        self.assertEqual(r, (None, None, None, None))
        self.assertEqual({k: v for k, v in es[-1].items() if k != 't'}, {'ev': 'art', 'path': None, 'source': None, 'url': None, 'logo': None, 'about': None, 'manual': None})
        self.out.truncate(0); self.out.seek(0)   # SteamGridDB's hero and logo, or --logo: the event names logo.png, which the launcher shows in place of the name
        logo, hero = Path('/b/w/art/logo.png'), 'https://cdn2.steamgriddb.com/hero/x.png'
        r, calls, es = self.art({'art': art, 'source': 'steamgriddb', 'url': hero, 'logo': logo, 'about': about}, given_logo=Path('/g/logo.webp'))
        self.assertEqual(r, (art, about, None, logo)); self.assertEqual(calls[0]['given_logo'], Path('/g/logo.webp'))
        self.assertEqual({k: v for k, v in es[-1].items() if k != 't'}, {'ev': 'art', 'path': str(art), 'source': 'steamgriddb', 'url': hero, 'logo': str(logo), 'about': str(about), 'manual': None})
        self.prog.mode = 'lines'; n = len(self.out.getvalue().splitlines()); self.art({'art': art, 'source': 'given', 'url': None, 'about': None})   # the human modes get only the messages
        self.assertFalse(any('"ev"' in ln for ln in self.out.getvalue().splitlines()[n:]))

    def test_art_key(self):   # the SteamGridDB key: the setting, else the environment; it goes to settle and nowhere else
        _, calls, _ = self.art({'art': None}, key='setting-key-1234', env_key='env-key-5678')
        self.assertEqual(calls[0]['key'], 'setting-key-1234')
        self.assertIn('do not commit it with the key', self.out.getvalue(), 'a key typed into the tracked script: a reminder')
        _, calls, _ = self.art({'art': None}, env_key='env-key-5678')
        self.assertEqual(calls[0]['key'], 'env-key-5678')
        _, calls, _ = self.art({'art': None})
        self.assertEqual(calls[0]['key'], '')
        self.assertNotIn('5678', self.out.getvalue()); self.assertNotIn('1234', self.out.getvalue())

    def test_key_never_in_a_tools_environment(self):   # the key in the environment: main takes it out before any tool runs, and tool_env leaves it out of an environment given to it
        class Stop(Exception): pass
        dummy = 'dummy-not-a-key-9137'
        with mock.patch.object(nsp, '_ENV_KEY', 'a previous run'), mock.patch.dict(nsp.os.environ, {'STEAMGRIDDB_KEY': dummy, 'NX18_TEST_MARK': '1'}), \
             mock.patch.object(nsp, 'progress_mode', side_effect=Stop):
            with self.assertRaises(Stop): nsp.main(nsp.parse_args([]))
            self.assertFalse('STEAMGRIDDB_KEY' in nsp.os.environ)
            self.assertEqual(nsp._ENV_KEY, dummy, 'kept for launcher_art alone')
            env = nsp.tool_env()
            self.assertFalse(dummy in json.dumps(env)); self.assertEqual(env['NX18_TEST_MARK'], '1')
            child = subprocess.run([sys.executable, '-c', 'import json, os; print(json.dumps(dict(os.environ)))'], capture_output=True, text=True, check=True).stdout
            self.assertFalse(dummy in child, 'nor a tool started without env=')
            self.assertEqual(nsp.env_key(), dummy)
        with mock.patch.object(nsp, '_ENV_KEY', 'a previous run'), mock.patch.dict(nsp.os.environ, {}), mock.patch.object(nsp, 'progress_mode', side_effect=Stop):
            nsp.os.environ.pop('STEAMGRIDDB_KEY', None)
            with self.assertRaises(Stop): nsp.main(nsp.parse_args([]))
            self.assertEqual(nsp.env_key(), '', 'a run without the variable has no key from the run before (Spyder runs again in the same process)')
        self.assertNotIn('STEAMGRIDDB_KEY', nsp.tool_env({'STEAMGRIDDB_KEY': dummy, 'PATH': '/usr/bin'}))

    def test_art_failure_does_not_stop_the_build(self):   # a failure settle did not catch is a line without the key, and the app goes without art
        r, _, es = self.art(error=OSError('HTTP 401 for Bearer secret-key-42'), key='secret-key-42', manual=Path('/m/manual.pdf'))
        self.assertEqual(r, (None, None, Path('/m/manual.pdf'), None))
        self.assertTrue(any(e['ev'] == 'say' and 'launcher art: none (OSError: HTTP 401 for Bearer <key>)' in e['msg'] for e in es), es)
        self.assertEqual((es[-1]['ev'], es[-1]['path'], es[-1]['manual']), ('art', None, '/m/manual.pdf'))
        self.assertNotIn('secret-key-42', self.out.getvalue())

class ShadersStale(unittest.TestCase):
    """build_shaders tells a front end (event shaders_stale, json mode) that cached libraries cannot be reused, once, before it rebuilds them"""
    class Stop(Exception): pass

    def run_step(self, mode, chain_dir=None, digest='aaaa', stamp=None, caches=None, keys=('x',), mac=True, reuse=False):
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            sh = Path(tmp) / 'sh'
            if caches is None: caches = [('cache', chain_dir or 'b-OLD', ('x',), stamp)]
            for target, chain, cached, inputs in caches:
                d = sh / target / chain; d.mkdir(parents=True)
                for key in cached: (d / f'{key}_b.metallib').write_text('')
                if inputs: (d / 'inputs.tsv').write_text(f'game\tg\ninputs\t{inputs}\n')
            (Path(tmp) / 'shader_map.tsv').write_text(''.join(f'p.bin\t{i}\tvs\t{k}\tsrc\n' for i, k in enumerate(keys)))
            prog = nsp.Progress(mode)
            g = mock.Mock(); g.dir = Path(tmp); g.table.side_effect = lambda name: Path(tmp) / name
            done = subprocess.CompletedProcess([], 0, stdout=f'{digest}\n', stderr='')
            with contextlib.redirect_stdout(out), mock.patch.object(nsp, 'PROG', prog), mock.patch.object(nsp.threading, 'Thread'), \
                 mock.patch.object(nsp, 'chain_of', return_value='NEW'), mock.patch.object(nsp.subprocess, 'run', return_value=done), \
                 mock.patch.object(nsp, 'run', side_effect=self.Stop) as build, mock.patch.object(nsp, 'rmtree'), \
                 mock.patch.object(nsp, 'fingerprint', return_value='K'), mock.patch.object(nsp, 'reused', return_value='ready' if reuse else None), \
                 mock.patch.object(nsp, 'chain_tables', return_value=True):
                args = ('py', Path(tmp), sh, Path(tmp) / 'xlate', {'WORK': tmp}, Path(tmp), g)
                if reuse:
                    nsp.build_shaders(*args, pkg_key='P', mac=mac)
                    build.assert_not_called()
                else:
                    with self.assertRaises(self.Stop): nsp.build_shaders(*args, mac=mac)
        return out.getvalue()

    def events(self, text): return [e for e in (json.loads(l) for l in text.splitlines()) if e['ev'] == 'shaders_stale']

    def test_chain_changed(self):
        es = self.events(self.run_step('json'))
        self.assertEqual(len(es), 1)
        self.assertEqual([es[0][k] for k in ('reason', 'old', 'new', 'count')], ['chain', 'b-OLD', 'b-NEW', 1])

    def test_inputs_changed(self):
        es = self.events(self.run_step('json', chain_dir='b-NEW', digest='bbbb', stamp='aaaa'))
        self.assertEqual([es[0][k] for k in ('reason', 'old', 'new', 'count')], ['inputs', 'aaaa', 'bbbb', 1])

    def test_current_has_no_event(self):
        self.assertEqual(self.events(self.run_step('json', chain_dir='b-NEW', digest='aaaa', stamp='aaaa')), [])

    def test_partial_current_chain_still_reports_stale(self):
        caches = [('cache', 'b-OLD', ('a', 'b'), 'aaaa'), ('cache', 'b-NEW', ('a',), None)]
        es = self.events(self.run_step('json', caches=caches, keys=('a', 'b')))
        self.assertEqual(len(es), 1)
        self.assertEqual([es[0][k] for k in ('reason', 'old', 'new', 'count')], ['chain', 'b-OLD', 'b-NEW', 2])

    def test_current_mac_does_not_hide_stale_ios(self):
        caches = [('cache', 'b-NEW', ('x',), 'aaaa'), ('ios', 'b-OLD', ('x',), 'aaaa')]
        es = self.events(self.run_step('json', caches=caches, mac=False))
        self.assertEqual(len(es), 1)
        self.assertEqual([es[0][k] for k in ('reason', 'count')], ['chain', 2])

    def test_count_uses_current_keys_not_historical_copies(self):
        caches = [('cache', 'b-OLD', ('a', 'removed'), 'aaaa'), ('cache', 'b-OLDER', ('a',), 'aaaa')]
        es = self.events(self.run_step('json', caches=caches, keys=('a', 'b', 'b')))
        self.assertEqual(es[0]['count'], 2)   # a and b, once each; removed is no longer built

    def test_count_includes_both_selected_targets(self):
        caches = [('cache', 'b-NEW', ('x',), 'aaaa'), ('ios', 'b-NEW', ('x',), 'aaaa')]
        es = self.events(self.run_step('json', caches=caches, digest='bbbb', mac=False))
        self.assertEqual([es[0][k] for k in ('reason', 'count')], ['inputs', 2])

    def test_ios_only_count_excludes_old_mac_libraries(self):
        caches = [('cache', 'b-OLD', ('x',), 'aaaa'), ('ios', 'b-OLD', ('x',), 'aaaa')]
        es = self.events(self.run_step('json', caches=caches, mac=False))
        self.assertEqual(es[0]['count'], 1)

    def test_unselected_mac_stamp_has_no_event(self):
        caches = [('cache', 'b-NEW', (), 'old'), ('ios', 'b-NEW', ('x',), 'aaaa')]
        self.assertEqual(self.events(self.run_step('json', caches=caches, mac=False)), [])

    def test_completed_current_chain_ignores_old_folders(self):
        caches = [('cache', 'b-OLD', ('x',), 'old'), ('cache', 'b-NEW', ('x',), 'aaaa')]
        self.assertEqual(self.events(self.run_step('json', caches=caches)), [])

    def test_no_cached_libraries_has_no_event(self):
        self.assertEqual(self.events(self.run_step('json', caches=[])), [])

    def test_reused_libraries_have_no_event(self):
        self.assertEqual(self.events(self.run_step('json', chain_dir='b-NEW', stamp='aaaa', reuse=True)), [])

    def test_event_precedes_rebuild_with_same_message(self):
        es = [json.loads(line) for line in self.run_step('json').splitlines()]
        stale = next(i for i, e in enumerate(es) if e['ev'] == 'shaders_stale')
        self.assertIsInstance(es[stale]['t'], (int, float))
        self.assertEqual(es[stale + 1]['ev'], 'say')
        self.assertIn('[NOTE] cached shader libraries cannot be reused', es[stale + 1]['msg'])

    def test_no_json_unless_asked(self):
        for mode in ('bar', 'lines', 'off'):
            with self.subTest(mode=mode):
                out = self.run_step(mode)
                self.assertNotIn('shaders_stale', out)
                self.assertIn('[NOTE] cached shader libraries cannot be reused (b-OLD -> b-NEW)', out)


class Cli(unittest.TestCase):
    def test_argument_error_precedes_json_mode(self):
        r = subprocess.run([sys.executable, '-B', str(SCRIPT), '--progress', 'json', '--invalid-option'],
                           capture_output=True, text=True, timeout=30)
        self.assertEqual((r.returncode, r.stdout), (2, ''))
        self.assertIn('usage:', r.stderr)
        self.assertIn('unrecognized arguments: --invalid-option', r.stderr)

    def test_json_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = subprocess.run([sys.executable, '-B', str(SCRIPT), '--progress', 'json', str(Path(tmp) / 'missing'), '-k', str(Path(tmp) / 'keys')],
                               capture_output=True, text=True, timeout=30)
        self.assertEqual((r.returncode, r.stderr), (1, ''))
        es = [json.loads(l) for l in r.stdout.splitlines()]
        self.assertTrue(es and all(e['ev'] == 'say' for e in es))
        self.assertIn('[RED] not a folder:', es[-1]['msg'])

class HumanModes(unittest.TestCase):
    def test_main_ending_by_an_exception_ends_the_stage_and_stops_the_ticker(self):
        # A caller of main other than cli (a test that stops it with a mock): the open stage ends with its ✗ line and the ticker thread stops. Left running, it wrote the
        # stage's beat line every BEAT seconds into whatever sys.stdout was later (test_triage_report's redirected report, in the full run)
        class Stop(Exception): pass
        self.assertTrue(hasattr(nsp.main, '__wrapped__'), 'main is wrapped by closes_progress')
        prog = nsp.Progress('lines')
        @nsp.closes_progress
        def run():
            prog.plan(3); prog.stage('survey: code modules', step='reading')
            raise Stop
        with mock.patch.object(nsp, 'PROG', prog), contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaises(Stop): run()
            ticker = prog.ticker
            self.assertIsNone(prog.cur); self.assertIsNone(ticker)
            self.assertIn('✗ [1/3] survey: code modules', out.getvalue())
            self.assertEqual(prog.mode, 'lines')   # the mode stays: cli's message after it is still JSON in json mode
        def done():
            prog.plan(1); prog.stage('pack'); prog.end('done'); return 7
        with mock.patch.object(nsp, 'PROG', prog), contextlib.redirect_stdout(io.StringIO()) as out:   # a run that returns with its stages ended: the ticker stops, nothing more is printed
            self.assertEqual(nsp.closes_progress(done)(), 7)
            self.assertIsNone(prog.ticker); self.assertNotIn('✗', out.getvalue())

    def test_lines(self):
        for mode in ('bar', 'lines', 'off'):
            with self.subTest(mode=mode), contextlib.redirect_stdout(io.StringIO()) as out:
                prog = nsp.Progress(mode); prog.plan(1)
                prog.stage('compile', done=0, total=10); ticker = prog.ticker
                prog.set(step='writing', done=1); prog.say('message'); prog.close()
                if ticker: ticker.join(2); self.assertFalse(ticker.is_alive())
            text = out.getvalue()
            self.assertIn('message', text)
            self.assertIn('✓ [1/1] compile', text)
            with contextlib.redirect_stdout(io.StringIO()) as out2:
                prog = nsp.Progress(mode); prog.plan(1); prog.stage('archive'); prog.end('failed', warn=True); prog.close()
            self.assertIn('⚠ [1/1] archive', out2.getvalue())
            self.assertEqual('\r' in text, mode == 'bar')
            self.assertEqual(ticker is None, mode == 'off')

if __name__ == '__main__':
    unittest.main()
