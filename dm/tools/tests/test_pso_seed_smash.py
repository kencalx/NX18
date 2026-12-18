"""Super Smash Bros. Ultimate's committed prewarm list (dm/games/01006A800016E000/pso_manifest.tsv, its README "Pipelines on a first start"): an iPhone 18 Pro Max's own
pso_user.tsv from the owner's play (update 13.0.5), which came without a log. Every row must check clean against the profile's shader map as the host reads it
(dm/tools/pso_seed.py), none refused, in the counts its header gives, with no row repeated or dropped; the provisional profile's line is gone, the header says what is not known
of the run, the R rows are the X1.0 line's (the border field: 1,024 hex digits), and the C rows must be compute shaders of the map (pso_offline.py puts them first in the
archive's compute groups)."""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/01006A800016E000'


class Committed(unittest.TestCase):
    def setUp(self):
        self.text = (GAME / 'pso_manifest.tsv').read_bytes().decode('utf-8')
        self.shmap = pso_seed.read_map(GAME / 'shader_map.tsv')
        self.lines = [ln for ln in self.text.split('\n') if ln]

    def found(self, pattern, text):
        """re.search(pattern, text).groups(), or the test fails naming the pattern"""
        m = re.search(pattern, text)
        if m is None: self.fail(f'{pattern!r} not in {text!r}')
        return m.groups()

    def test_checks_clean_none_refused(self):
        rows = [ln for ln in self.lines if not ln.startswith('#')]   # as the host splits them: a '\r' would stay in the row
        keep, bad = pso_seed.collect(rows, self.shmap)
        self.assertEqual((bad, len(keep)), ([], len(rows)))
        self.assertEqual(pso_seed.counts(keep), {'S': 14448, 'R': 39530, 'C': 46, 'M': 0, 'rows': 54024})   # +16681 (16665 R, 16 C) of 2026-12-18 upstream seed imports 468475e973 / 2ce0f133df
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), 54024)
        self.assertEqual(pso_seed.counts(keep[34803:35713]), {'S': 0, 'R': 910, 'C': 0, 'M': 0, 'rows': 910})
        self.assertEqual(pso_seed.counts(keep[35713:35718]), {'S': 0, 'R': 5, 'C': 0, 'M': 0, 'rows': 5})   # upstream's seed imports of the 2026-11-30 (fifth) check, last   # upstream's 68e2c10c3 rows this list lacked
        self.assertEqual(pso_seed.counts(keep[35718:36602]), {'S': 826, 'R': 58, 'C': 0, 'M': 0, 'rows': 884})   # the owner's iPhone run on a TV (13c62f60c, 2026-12-01)
        self.assertEqual(pso_seed.counts(keep[36602:37322]), {'S': 0, 'R': 719, 'C': 1, 'M': 0, 'rows': 720})   # upstream's seed imports of the 2026-12-01 (final) check
        self.assertEqual(pso_seed.counts(keep[37322:37323]), {'S': 0, 'R': 1, 'C': 0, 'M': 0, 'rows': 1})   # upstream's seed import b9f48bd3c (2026-12-02)
        self.assertEqual(pso_seed.counts(keep[37323:37343]), {'S': 0, 'R': 20, 'C': 0, 'M': 0, 'rows': 20})   # owner iPhone19,3 gameplay (2026-12-18)
        self.assertEqual(pso_seed.counts(keep[37343:]), {'S': 0, 'R': 16665, 'C': 16, 'M': 0, 'rows': 16681})   # upstream seed imports 468475e973 / 2ce0f133df (2026-12-18), last
        self.assertEqual(pso_seed.counts(keep[30132:34803]), {'S': 0, 'R': 4670, 'C': 1, 'M': 0, 'rows': 4671})   # upstream's cab873fa6 and 2c3702e91 rows this list lacked
        self.assertEqual(pso_seed.counts(keep[18930:30132]), {'S': 0, 'R': 11191, 'C': 11, 'M': 0, 'rows': 11202})   # upstream's rows this list lacked at 53b6e312f
        self.assertEqual(pso_seed.counts(keep[:18930]), {'S': 13622, 'R': 5291, 'C': 17, 'M': 0, 'rows': 18930})   # the rows before 2026-11-28's
        self.assertEqual(pso_seed.counts(keep[:17817]), {'S': 13051, 'R': 4752, 'C': 14, 'M': 0, 'rows': 17817})   # the rows before 2026-11-24's
        self.assertEqual(pso_seed.counts(keep[:17282]), {'S': 12804, 'R': 4465, 'C': 13, 'M': 0, 'rows': 17282})   # the rows before 2026-11-17's
        self.assertEqual(pso_seed.counts(keep[:16266]), {'S': 12328, 'R': 3925, 'C': 13, 'M': 0, 'rows': 16266})
        self.assertEqual({len(r.split('\t')[1]) for r in rows[:18930] if r.startswith('R\t')}, {1024})   # the phone's rows carry the border field
        self.assertEqual({len(r.split('\t')[1]) for r in rows[18930:30132] if r.startswith('R\t')}, {1024, 1008, 880})
        self.assertEqual({len(r.split('\t')[1]) for r in rows[30132:34803] if r.startswith('R\t')}, {1024, 1008, 880})   # upstream's older rows read with the later fields zero, as the host reads them
        self.assertEqual({len(r.split('\t')[1]) for r in rows[34803:35713] if r.startswith('R\t')}, {1024})   # 68e2c10c3's rows all carry the border field

    def test_header_counts_and_source(self):
        head = [ln for ln in self.lines if ln.startswith('#')]
        self.assertTrue(head[0].startswith('# Prewarm seed list'))
        self.assertNotIn('Provisional', ''.join(head))
        self.assertTrue(all(ln.startswith('#') for ln in self.lines[:len(head)]), 'the notes stand above the rows')
        rec = next(ln for ln in head if ln.startswith('# Recorded on an iPhone 18 Pro Max'))
        for word in ('13.0.5', 'v2031616', 'Documents/pso_user.tsv', 'No log.txt', 'not known', 'border field'):
            self.assertIn(word, rec)
        self.assertEqual(self.found(r'(\d+) rows: (\d+) S, (\d+) R, (\d+) C\.', rec), ('10303', '9169', '1128', '6'))
        self.assertIn('no row refused', next(ln for ln in head if 'pso_seed.py check' in ln))
        grown = next(ln for ln in head if ln.startswith('# Grown on 2026-11-15'))   # the second session (build 431d5d18), with its log
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown), ('5963', '3159', '2797', '7'))
        grown2 = next(ln for ln in head if ln.startswith('# Grown on 2026-11-16'))   # the third session (build 29dcbb4d)
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown2), ('1016', '476', '540', '0'))
        grown3 = next(ln for ln in head if ln.startswith('# Grown on 2026-11-17'))   # the chain ae1dd68dc11c runs
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown3), ('535', '247', '287', '1'))
        grown4 = next(ln for ln in head if ln.startswith('# Grown on 2026-11-24'))   # the Ultrawide run
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', grown4), ('1113', '571', '539', '3'))
        up = next(ln for ln in head if ln.startswith("# Added on 2026-11-28 (second check) from upstream NXNative's list at 53b6e312f"))   # every row of upstream's list it lacked (the owner confirmed the game, 2026-11-28)
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up), ('11202', '0', '11191', '11'))
        for word in ('93ffd8af0', 'a67695c02', 'f59463bc1', '53b6e312f', '10508 refused rows', '3840 rows with a key this list already holds'): self.assertIn(word, up)
        up2 = next(ln for ln in head if ln.startswith("# Added on 2026-11-29 (third check) from upstream NXNative's seed imports cab873fa6 and 2c3702e91"))
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up2), ('4671', '0', '4670', '1'))
        for word in ("cab873fa6's 4441 first, then 2c3702e91's 230", '1377 refused rows', '631 rows with a key this list already holds'): self.assertIn(word, up2)
        up3 = next(ln for ln in head if ln.startswith("# Added on 2026-11-29 (fourth check) from upstream NXNative's seed import 68e2c10c3"))
        self.assertEqual(self.found(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', up3), ('910', '0', '910', '0'))
        for word in ('all from 68e2c10c3', '264 rows with a key this list already holds'): self.assertIn(word, up3)
        self.assertNotIn('refused', up3)

    def test_compute_rows_are_map_compute_shaders(self):
        c = [ln.split('\t')[1] for ln in self.lines if ln.startswith('C\t')]
        self.assertEqual(len(c), 46)
        self.assertTrue(all(self.shmap.get(k[:-2]) == 'compute' for k in c))


if __name__ == '__main__':
    unittest.main()
