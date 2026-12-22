"""NSP script --work-dir / WORK_DIR: the build folder is the folder given, as it is, and the IPA (or Mac app) defaults to the folder holding it; without it the
build folder is <title ID>_build in the NSP folder and the IPA is in the NSP folder. The provisional profile goes in <build folder>/profile (copied once from the
default place when --work-dir is new). The run stops at the prerequisite check; no game files, keys or Xcode needed."""
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/games'))
import game
spec = importlib.util.spec_from_file_location('build_ipa_from_nsp', REPO / 'scripts/build_ipa_from_nsp.py')
if spec is None or spec.loader is None: raise ImportError('scripts/build_ipa_from_nsp.py')
nsp = importlib.util.module_from_spec(spec); spec.loader.exec_module(nsp)

TID = 0x010015100B514000   # a game with a profile in dm/games


def profile_ipa():
    profile = game.by_title(TID)
    assert profile, 'no profile for the test game'
    return profile.get('ipa')


class Stop(Exception): pass


class WorkDir(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(); self.addCleanup(td.cleanup)
        self.tmp = Path(td.name).resolve()
        self.nsps = self.tmp / 'nsps'; self.nsps.mkdir()
        (self.tmp / 'prod.keys').write_text('test')

    def plan(self, *opts, setting=''):
        """What main decides before it extracts anything: DM_ROOT (the build folder) and the IPA path the console reports; self.nsz_work is the build folder
        NszDecompressor was given"""
        fam = {'base': self.nsps / 'base.nsp', 'updates': [], 'dlc': []}
        args = nsp.parse_args([str(self.nsps), '-k', str(self.tmp / 'prod.keys'), *opts])
        said, seen = [], {}
        def stop(env, *a): seen.update(env); raise Stop()
        with mock.patch.object(nsp, 'find_repo', return_value=REPO), mock.patch.object(nsp, 'scan_nsps', return_value=(TID, fam)), \
             mock.patch.object(nsp, 'NszDecompressor', wraps=nsp.NszDecompressor) as nsz, mock.patch.object(nsp, 'nsp_versions', return_value={'v0': fam['base']}), \
             mock.patch.object(nsp, 'WORK_DIR', setting), mock.patch.object(nsp, 'check_prereqs', side_effect=stop), \
             mock.patch.object(nsp, 'say', side_effect=said.append):
            with self.assertRaises(Stop): nsp.main(args)
        self.nsz_work = nsz.call_args.args[0]
        ipa = next(m.split(': ', 1)[1] for m in said if m.startswith('output IPA: '))
        return Path(seen['DM_ROOT']), Path(ipa)

    def test_default(self):
        ipa = profile_ipa()
        self.assertEqual(self.plan(), (self.nsps / f'{TID:016X}_build', self.nsps / ipa))
        self.assertEqual(self.nsz_work, self.nsps / f'{TID:016X}_build')

    def test_option_moves_the_build_folder_and_the_default_ipa(self):
        ipa = profile_ipa()
        out = self.tmp / 'builds' / 'mine'
        self.assertEqual(self.plan('--work-dir', str(out)), (out, out.parent / ipa))
        self.assertEqual(self.nsz_work, out)   # the NSZ conversions are build files too

    def test_setting_does_the_same(self):
        ipa = profile_ipa()
        out = self.tmp / 'elsewhere'
        self.assertEqual(self.plan(setting=str(out)), (out, out.parent / ipa))
        self.assertEqual(self.nsz_work, out)

    def test_out_names_the_ipa_whatever_the_build_folder(self):
        out, ipa = self.plan('--work-dir', str(self.tmp / 'w'), '-o', str(self.tmp / 'x.ipa'))
        self.assertEqual((out, ipa), (self.tmp / 'w', self.tmp / 'x.ipa'))

    def test_profile_folder(self):
        args = lambda *o: nsp.parse_args([str(self.nsps), *o])
        default = self.nsps / f'{TID:016X}_build' / 'profile'
        with mock.patch.object(nsp, 'WORK_DIR', ''), mock.patch.object(nsp, 'PROFILE_OUT', ''), mock.patch.object(nsp, 'say'):
            self.assertEqual(nsp.profile_folder(args(), self.nsps, TID), default)
            work = self.tmp / 'w'
            self.assertEqual(nsp.profile_folder(args('--work-dir', str(work)), self.nsps, TID), work / 'profile')
            self.assertFalse(work.exists())   # no profile to migrate: nothing is made
            elsewhere = self.tmp / 'p'
            self.assertEqual(nsp.profile_folder(args('--work-dir', str(work), '--profile-out', str(elsewhere)), self.nsps, TID), elsewhere)
            # the setting does the same as the option
            with mock.patch.object(nsp, 'WORK_DIR', str(work)):
                self.assertEqual(nsp.profile_folder(args(), self.nsps, TID), work / 'profile')

    def test_the_builds_own_profile_is_not_taken_as_registered(self):
        # a provisional or derived profile in the folder this script writes them to, reached through DM_GAMES_DIR (the bring-up recipe the script prints; DM_GAMES_FIRST as a
        # derived build sets it): main took it for a registered one, and derived it onto itself (Chained Echoes)
        own, ipa = self.nsps / f'{TID:016X}_build' / 'profile', profile_ipa(); (own / f'{TID:016X}').mkdir(parents=True)
        mine = game.by_title(TID); assert mine, 'no profile for the test game'
        text = (mine.dir / 'game.tsv').read_text(encoding='utf-8')
        (own / f'{TID:016X}' / 'game.tsv').write_text(text.replace(f'ipa\t{ipa}\n', 'ipa\tOwnCopy.ipa\n'), encoding='utf-8')
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': str(own), 'DM_GAMES_FIRST': '1'}), mock.patch.object(nsp, 'PROFILE_OUT', ''):
            found = game.by_title(TID); assert found
            self.assertEqual(found.get('ipa'), 'OwnCopy.ipa')   # what the lookup finds without the rule
            self.assertIn(own, nsp.own_profile_folders(nsp.parse_args([str(self.nsps)]), self.nsps, TID))
            self.assertIn(own, nsp.own_profile_folders(nsp.parse_args([str(self.nsps), '--work-dir', str(self.tmp / 'w')]), self.nsps, TID))   # a profile from before --work-dir too
            dev = own.with_name('profile-v65536'); dev.mkdir()   # NX 18: NX18_DEV's folder for a version the cached profile does not describe (dev_profile_folder)
            self.assertIn(dev.resolve(), nsp.own_profile_folders(nsp.parse_args([str(self.nsps)]), self.nsps, TID))
            self.assertEqual(self.plan()[1], self.nsps / ipa)   # dm/games' profile, not the own copy

    def test_profile_migrates_once_and_keeps_the_original(self):
        old = self.nsps / f'{TID:016X}_build' / 'profile' / f'{TID:016X}'; old.mkdir(parents=True)
        (old / 'game.tsv').write_text('old')
        work = self.tmp / 'w'
        with mock.patch.object(nsp, 'WORK_DIR', ''), mock.patch.object(nsp, 'PROFILE_OUT', ''), mock.patch.object(nsp, 'say'):
            got = nsp.profile_folder(nsp.parse_args([str(self.nsps), '--work-dir', str(work)]), self.nsps, TID)
            self.assertEqual(got, work / 'profile')
            self.assertEqual((got / f'{TID:016X}' / 'game.tsv').read_text(), 'old')
            self.assertEqual((old / 'game.tsv').read_text(), 'old')   # the original stays
            (got / f'{TID:016X}' / 'game.tsv').write_text('edited'); (old / 'game.tsv').write_text('newer old')
            nsp.profile_folder(nsp.parse_args([str(self.nsps), '--work-dir', str(work)]), self.nsps, TID)
            self.assertEqual((got / f'{TID:016X}' / 'game.tsv').read_text(), 'edited')   # a profile there is not overwritten
            other = self.tmp / 'x'; (other / 'profile').mkdir(parents=True)
            nsp.profile_folder(nsp.parse_args([str(self.nsps), '--work-dir', str(other)]), self.nsps, TID)
            self.assertEqual(list((other / 'profile').iterdir()), [])   # a folder that already has a profile is left alone

    def test_a_profile_folder_with_the_path_separator_loads_the_provisional_profile(self):
        # GitHub issue #4214: a ':' in the NSP folder's path (Finder shows it as '/') split DM_GAMES_DIR there, so after the survey the provisional profile just written
        # was not found ("[RED] no game profile"). game.join_games_dir / parse_games_dir preserve colon-containing profile roots across main, --work-dir, --profile-out and merge_games_dir.
        new_game = 0x0100BC101C896000   # no profile in dm/games
        self.assertIsNone(game.by_title(new_game))
        odd = self.tmp / f'Tomb Raider IV{os.pathsep}V{os.pathsep}VI'; odd.mkdir()
        fam = {'base': odd / 'base.nsp', 'updates': [], 'dlc': []}
        def fake_write(pdir, app, facts, program_of=None):
            pdir.mkdir(parents=True, exist_ok=True)
            (pdir / 'game.tsv').write_text(
                f'title_id\t{app:016X}\nprogram_id\t{app:016X}\nname\tTomb Raider\nipa\tTombRaider.ipa\n'
                'app_category\tpublic.app-category.games\nbuild\tv0\t1.0.0\tmain=' + 'a' * 32 + '\n'
                'package\tv0\nshader_versions\tv0\nmodules\tmain\nromfs_marker\tromfs.img\n'
                'mem_reserve\t0xF0000000\nmem_alias\t0x10000000\nmem_stack\t0x10000000\napp_pool\t0xCD500000\n',
                encoding='utf-8')
            for name, text in nsp.EMPTY_TABLES.items(): (pdir / name).write_text(text, encoding='utf-8')
        def run_to_prereqs(*opts):
            seen = {}
            def stop(env, *a): seen.update(env); raise Stop()
            args = nsp.parse_args([*opts, '-k', str(self.tmp / 'prod.keys')])
            os.environ.pop('DM_GAMES_DIR', None)
            with mock.patch.object(nsp, 'find_repo', return_value=REPO), mock.patch.object(nsp, 'scan_nsps', return_value=(new_game, fam)), \
                 mock.patch.object(nsp, 'package_reader'), mock.patch.object(nsp, 'nsp_versions', return_value={'v0': fam['base']}), \
                 mock.patch.object(nsp, 'WORK_DIR', ''), mock.patch.object(nsp, 'PROFILE_OUT', ''), \
                 mock.patch.object(nsp, 'same_build', return_value=None), mock.patch.object(nsp, '_importable', return_value=True), mock.patch.object(nsp, 'check_capstone'), \
                 mock.patch.object(nsp, 'survey', return_value={}), mock.patch.object(nsp, 'write_profile', side_effect=fake_write), \
                 mock.patch.object(nsp, 'check_prereqs', side_effect=stop), mock.patch.object(nsp, 'say'):
                with self.assertRaises(Stop): nsp.main(args)
            return seen
        for opts, where in (([str(odd)], odd / f'{new_game:016X}_build' / 'profile'),
                            ([str(self.nsps), '--work-dir', str(odd / 'w')], odd / 'w' / 'profile'),
                            ([str(self.nsps), '--profile-out', str(odd / 'p')], odd / 'p')):
            with self.subTest(opts=opts[1:]):
                seen = run_to_prereqs(*opts)
                self.assertEqual(game.extra_dirs(seen)[0], where)
                with mock.patch.dict(os.environ, {'DM_GAMES_DIR': seen['DM_GAMES_DIR']}, clear=False):
                    self.assertEqual(game.load(f'{new_game:016X}').dir, where / f'{new_game:016X}')
        # games_dir_first preserves colon paths alongside ordinary roots.
        other = self.tmp / 'other_profiles'
        merged_env = {'DM_GAMES_DIR': game.join_games_dir([odd / 'p'])}
        os.environ['DM_GAMES_DIR'] = str(other)
        nsp.games_dir_first(merged_env, odd / 'w' / 'profile')
        self.assertEqual(game.extra_dirs(merged_env), [odd / 'w' / 'profile', other, odd / 'p'])


if __name__ == '__main__':
    unittest.main()
