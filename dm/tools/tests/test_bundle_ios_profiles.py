#!/usr/bin/env python3
"""Unit tests for dm/tools/bundle_ios_profiles.py."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
TOOLS_DIR = REPO / 'dm' / 'tools'
GAMES_DIR = REPO / 'dm' / 'games'
for _p in (str(TOOLS_DIR), str(GAMES_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import bundle_ios_profiles  # noqa: E402
import game  # noqa: E402


class BundleIOSProfilesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix='nx18-bundle-profiles-')
        cls.out_path = Path(cls._tmp.name) / 'bundled_profiles.json'
        subprocess.run(
            [sys.executable, str(TOOLS_DIR / 'bundle_ios_profiles.py'), '--out', str(cls.out_path)],
            check=True,
        )
        cls.raw_text = cls.out_path.read_text(encoding='utf-8')
        cls.data = json.loads(cls.raw_text)

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def test_top_level_schema_and_compact_json(self):
        self.assertEqual(set(self.data.keys()), {'schema', 'default_profile', 'games', 'sdk_cuts'})
        self.assertEqual(self.data['schema'], 1)
        # Compact JSON: no pretty indentation or trailing spaces after separators
        self.assertNotIn('\n', self.raw_text)
        reencoded = json.dumps(self.data, separators=(',', ':'), sort_keys=True, ensure_ascii=False)
        self.assertEqual(self.raw_text, reencoded)

    def test_default_profile_matches_runtime_profile_keys(self):
        mario_profile = game.runtime_dict(game.load('010015100B514000'))
        default_prof = self.data['default_profile']
        self.assertEqual(set(default_prof.keys()), set(mario_profile.keys()))
        self.assertEqual(default_prof['ue_fps_cvar'], 't.MaxFPS')
        self.assertEqual(default_prof['fps_max'], 60)
        self.assertEqual(default_prof['fps_hold'], 1)
        self.assertEqual(default_prof['ghost_table'], 512)
        self.assertEqual(default_prof['upload_slots'], 3)
        self.assertEqual(default_prof['present_trim'], -1)
        self.assertEqual(default_prof['shared_font_mode'], -1)
        self.assertEqual(default_prof['opmode'], 1)
        self.assertEqual(default_prof['gpu_time_scale'], 1.0)
        self.assertEqual(default_prof['pass_compute'], 1)
        self.assertEqual(default_prof['signal_events_node'], 1)
        self.assertEqual(default_prof['vi_bufmax_handheld'], -1)
        self.assertEqual(default_prof['vi_bufmax_docked'], -1)
        self.assertEqual(default_prof['modules'], ['main', 'sdk'])
        self.assertEqual(default_prof['nmod'], 2)

    def test_mario_entry(self):
        games = self.data['games']
        self.assertGreaterEqual(len(games), len(game.all_games()))
        self.assertIn('010015100B514000', games)
        mario = games['010015100B514000']
        self.assertEqual(
            set(mario.keys()),
            {'name', 'unsupported', 'game_tsv', 'profile', 'cuts', 'obs', 'capabilities'},
        )
        self.assertEqual(mario['name'], 'Super Mario Bros. Wonder')
        self.assertEqual(mario['unsupported'], '')
        self.assertIn('010015100B514000', mario['game_tsv'])
        self.assertEqual(mario['profile'], game.runtime_dict(game.load('010015100B514000')))
        self.assertIsInstance(mario['cuts'], dict)
        self.assertIsInstance(mario['obs'], dict)
        self.assertIsInstance(mario['capabilities'], dict)

    def test_sdk_cuts_and_game_patches_schema(self):
        sdk_cuts = self.data['sdk_cuts']
        self.assertIsInstance(sdk_cuts, dict)
        self.assertIn('9de92bad67c4150268943ab4843ace65', sdk_cuts)
        hex_re = re.compile(r'^[0-9a-f]+$')
        for bid, entries in sdk_cuts.items():
            self.assertRegex(bid, hex_re)
            self.assertGreater(len(entries), 0)
            for row in entries:
                self.assertEqual(len(row), 5)
                off, orig_hex, new_hex, reason, is_alias = row
                self.assertIsInstance(off, int)
                self.assertRegex(orig_hex, hex_re)
                self.assertRegex(new_hex, hex_re)
                self.assertEqual(len(orig_hex) % 2, 0)
                self.assertEqual(len(new_hex) % 2, 0)
                self.assertIsInstance(reason, str)
                self.assertIsInstance(is_alias, bool)

        found_cuts = 0
        found_alias = 0
        found_obs = 0
        found_caps = 0
        for tid, entry in self.data['games'].items():
            self.assertEqual(
                set(entry.keys()),
                {'name', 'unsupported', 'game_tsv', 'profile', 'cuts', 'obs', 'capabilities'},
                f'unexpected keys for {tid}',
            )
            for bid, rows in entry['cuts'].items():
                self.assertRegex(bid, hex_re)
                for row in rows:
                    self.assertEqual(len(row), 5)
                    off, orig_hex, new_hex, reason, is_alias = row
                    self.assertIsInstance(off, int)
                    self.assertRegex(orig_hex, hex_re)
                    self.assertRegex(new_hex, hex_re)
                    self.assertIsInstance(reason, str)
                    self.assertIsInstance(is_alias, bool)
                    found_cuts += 1
                    if is_alias:
                        found_alias += 1
            for bid, rows in entry['obs'].items():
                self.assertRegex(bid, hex_re)
                for row in rows:
                    self.assertEqual(len(row), 4)
                    off, oid, word, reason = row
                    self.assertIsInstance(off, int)
                    self.assertIsInstance(oid, int)
                    self.assertRegex(word, r'^[0-9a-f]{8}$')
                    self.assertIsInstance(reason, str)
                    found_obs += 1
            for bid, caps in entry['capabilities'].items():
                self.assertRegex(bid, hex_re)
                self.assertIsInstance(caps, list)
                for cap in caps:
                    self.assertIsInstance(cap, str)
                    found_caps += 1

        self.assertGreater(found_cuts, 0)
        self.assertGreater(found_alias, 0)
        self.assertGreater(found_obs, 0)
        self.assertGreater(found_caps, 0)

    def test_unsupported_profile_error_is_guarded(self):
        """Ensure an unsupported profile whose game.tsv fails runtime_dict() yields profile=None."""
        with tempfile.TemporaryDirectory(prefix='nx18-unsup-') as td:
            prof = Path(td) / '0100FFFF00000000'
            prof.mkdir(parents=True)
            (prof / 'game.tsv').write_text(
                'title_id\t0100FFFF00000000\n'
                'name\tUnsupported Test Title\n'
                'unsupported\trequires unsupported engine\n',
                encoding='utf-8',
            )
            old_env = bundle_ios_profiles.os.environ.get('DM_GAMES_DIR')
            try:
                bundle_ios_profiles.os.environ['DM_GAMES_DIR'] = td
                cat = bundle_ios_profiles.build_catalog()
            finally:
                if old_env is None:
                    bundle_ios_profiles.os.environ.pop('DM_GAMES_DIR', None)
                else:
                    bundle_ios_profiles.os.environ['DM_GAMES_DIR'] = old_env
            self.assertIn('0100FFFF00000000', cat['games'])
            item = cat['games']['0100FFFF00000000']
            self.assertEqual(item['unsupported'], 'requires unsupported engine')
            self.assertIsNone(item['profile'])


if __name__ == '__main__':
    unittest.main()
