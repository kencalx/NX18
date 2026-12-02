"""MARVEL vs. CAPCOM Fighting Collection: Arcade Classics' committed prewarm list (dm/games/010069301E220000/pso_manifest.tsv): the owner's iPhone 18 Pro Max pso_user.tsv
from play on 2026-12-02 (build 378c06140, Quality), its 5 K rows set aside. Every row must check clean against the profile's shader map as the host reads it
(dm/tools/pso_seed.py), none refused, in the counts its note gives, with no row repeated and no K or G row; the provisional profile's line is gone."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/010069301E220000'


class Committed(unittest.TestCase):
    def setUp(self):
        self.text = (GAME / 'pso_manifest.tsv').read_bytes().decode('utf-8')
        self.shmap = pso_seed.read_map(GAME / 'shader_map.tsv')
        self.lines = [ln for ln in self.text.split('\n') if ln]

    def test_checks_clean_none_refused(self):
        rows = [ln for ln in self.lines if not ln.startswith('#')]
        keep, bad = pso_seed.collect(rows, self.shmap)
        self.assertEqual((bad, len(keep)), ([], len(rows)))
        self.assertEqual(pso_seed.counts(keep), {'S': 0, 'R': 73, 'C': 0, 'M': 0, 'rows': 73})
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), 73)
        self.assertFalse([r for r in rows if r[:2] in ('K\t', 'G\t')])

    def test_note_and_no_provisional_line(self):
        self.assertIn('# MARVEL vs. CAPCOM Fighting Collection: Arcade Classics: 73 rows (0 S, 73 R, 0 C)', self.text)
        self.assertNotIn('Provisional profile', self.text)


if __name__ == '__main__':
    unittest.main()
