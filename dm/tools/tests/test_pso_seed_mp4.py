"""Metroid Prime 4's committed prewarm list (dm/games/010019A01E2F2000/pso_manifest.tsv): the owner's iPhone 18 Pro Max pso_user.tsv from play on 2026-12-01, its K rows
set aside and its two geometry-stage (_bgv) R rows left out, as the prewarm drops them (warm_map_stage). Every row must check clean against the profile's shader map as the
host reads it (dm/tools/pso_seed.py), none refused, in the counts its note gives, with no row repeated; the provisional profile's line is gone."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/010019A01E2F2000'


class Committed(unittest.TestCase):
    def setUp(self):
        self.text = (GAME / 'pso_manifest.tsv').read_bytes().decode('utf-8')
        self.shmap = pso_seed.read_map(GAME / 'shader_map.tsv')
        self.lines = [ln for ln in self.text.split('\n') if ln]

    def test_checks_clean_none_refused(self):
        rows = [ln for ln in self.lines if not ln.startswith('#')]
        keep, bad = pso_seed.collect(rows, self.shmap)
        self.assertEqual((bad, len(keep)), ([], len(rows)))
        self.assertEqual(pso_seed.counts(keep), {'S': 0, 'R': 6254, 'C': 0, 'M': 0, 'rows': 6254})   # the owner's 12-01 run, 11 from DM_SW2_MODE=1, and +5605 R from upstream seed imports 468475e973 / 2ce0f133df
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), 6254)

    def test_note_and_no_provisional_line(self):
        self.assertIn('# Metroid Prime 4: 638 rows (0 S, 638 R, 0 C)', self.text)
        self.assertIn('# Metroid Prime 4 with DM_SW2_MODE=1 (its Switch 2 path): 11 more rows (0 S, 11 R, 0 C)', self.text)
        self.assertNotIn('Provisional profile', self.text)


if __name__ == '__main__':
    unittest.main()
