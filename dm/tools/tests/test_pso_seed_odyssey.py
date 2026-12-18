"""Super Mario Odyssey's committed prewarm list (dm/games/0100000000010000/pso_manifest.tsv, its README "Pipelines on a first start"): an iPhone 18 Pro Max's own pso_user.tsv
from the owner's play on 0.5 with Ultrawide on. Every row must check clean against the profile's shader map as the host reads it (dm/tools/pso_seed.py), in the counts its
header gives, with no row repeated or dropped, and the C rows must be compute shaders of the map (pso_offline.py puts them first in the archive's compute groups)."""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/0100000000010000'


class Committed(unittest.TestCase):
    def setUp(self):
        self.text = (GAME / 'pso_manifest.tsv').read_bytes().decode('utf-8')
        self.shmap = pso_seed.read_map(GAME / 'shader_map.tsv')

    def found(self, pattern, text):
        """re.search(pattern, text).groups(), or the test fails naming the pattern"""
        m = re.search(pattern, text)
        if m is None: self.fail(f'{pattern!r} not in {text!r}')
        return m.groups()

    def test_checks_clean(self):
        rows = [ln for ln in self.text.split('\n') if ln and not ln.startswith('#')]   # as the host splits them: a '\r' would stay in the row
        keep, bad = pso_seed.collect(rows, self.shmap)
        self.assertEqual((bad, len(keep)), ([], len(rows)))
        self.assertEqual(pso_seed.counts(keep), {'S': 15697, 'R': 17703, 'C': 39, 'M': 0, 'rows': 33439})
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), 33439)
        self.assertEqual(pso_seed.counts(keep[22395:22945]), {'S': 0, 'R': 548, 'C': 2, 'M': 0, 'rows': 550})
        self.assertEqual(pso_seed.counts(keep[23055:24281]), {'S': 0, 'R': 1226, 'C': 0, 'M': 0, 'rows': 1226})   # upstream's seed imports of the 2026-12-01 (final) check
        self.assertEqual(pso_seed.counts(keep[24281:]), {'S': 0, 'R': 9150, 'C': 8, 'M': 0, 'rows': 9158})   # upstream seed imports 468475e973 / 2ce0f133df (2026-12-18), last
        self.assertEqual(pso_seed.counts(keep[22945:23055]), {'S': 0, 'R': 110, 'C': 0, 'M': 0, 'rows': 110})   # upstream's seed imports of the 2026-11-30 (fifth) check   # upstream's 68e2c10c3, 9e2d31c2a and 9e689c5ba rows this list lacked, last
        self.assertEqual(pso_seed.counts(keep[17392:22313]), {'S': 0, 'R': 4906, 'C': 15, 'M': 0, 'rows': 4921})   # upstream's rows this list lacked at 53b6e312f
        self.assertEqual(pso_seed.counts(keep[22313:22395]), {'S': 0, 'R': 82, 'C': 0, 'M': 0, 'rows': 82})   # upstream's cab873fa6 and 2c3702e91 rows it lacked
        self.assertEqual(pso_seed.counts(keep[:17358]), {'S': 15694, 'R': 1650, 'C': 14, 'M': 0, 'rows': 17358})   # the rows before 2026-11-17's

    def test_header_counts_and_source(self):
        head = [ln for ln in self.text.split('\n') if ln.startswith('#')]
        self.assertNotIn('Provisional', ''.join(head))
        rec = next(ln for ln in head if ln.startswith('# Recorded on an iPhone 18 Pro Max'))
        self.assertIn('Ultrawide on', rec)
        self.assertEqual(self.found(r'(\d+) rows: (\d+) S, (\d+) R, (\d+) C\.', rec), ('15895', '15164', '723', '8'))
        lines = [ln for ln in self.text.split('\n') if ln]
        self.assertTrue(all(ln.startswith('#') for ln in lines[:len(head)]), 'the notes stand above the rows')
        grown = next(ln for ln in head if ln.startswith('# Grown on 2026-11-15'))   # the second session (build 431d5d18), with its log
        self.assertIn('431d5d18', grown)
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown), ('859', '305', '551', '3'))
        added = next(ln for ln in head if ln.startswith('# Added on 2026-11-15'))   # the X1.0 list's rows the others lack
        self.assertIn('6448f757', added)
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', added), ('604', '225', '376', '3'))
        grown2 = next(ln for ln in head if ln.startswith('# Grown on 2026-11-17'))   # the chain ae1dd68dc11c runs
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown2), ('34', '3', '31', '0'))
        up = next(ln for ln in head if ln.startswith("# Added on 2026-11-28 (second check) from upstream NXNative's list at 53b6e312f"))   # every row of upstream's list it lacked (the owner confirmed the game, 2026-11-28)
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up), ('4921', '0', '4906', '15'))
        for word in ('10c5d44ce', '7358330fa', '53b6e312f', '2101 refused rows', '1680 rows with a key this list already holds'): self.assertIn(word, up)
        up2 = next(ln for ln in head if ln.startswith("# Added on 2026-11-29 (third check) from upstream NXNative's seed imports cab873fa6 and 2c3702e91"))
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up2), ('82', '0', '82', '0'))
        for word in ("cab873fa6's 81 first, then 2c3702e91's 1", '21095 refused rows', '2 rows with a key this list already holds'): self.assertIn(word, up2)
        up3 = next(ln for ln in head if ln.startswith("# Added on 2026-11-29 (fourth check) from upstream NXNative's seed imports 68e2c10c3, 9e2d31c2a and 9e689c5ba"))
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up3), ('550', '0', '548', '2'))
        for word in ("68e2c10c3's 490 first, then 9e2d31c2a's 29, then 9e689c5ba's 31", '4195 refused rows', '13 rows with a key this list already holds'): self.assertIn(word, up3)

    def test_compute_rows_are_map_compute_shaders(self):
        c = [ln.split('\t')[1] for ln in self.text.split('\n') if ln.startswith('C\t')]
        self.assertEqual(len(c), 39)
        self.assertTrue(all(self.shmap.get(k[:-2]) == 'compute' for k in c))


if __name__ == '__main__':
    unittest.main()
