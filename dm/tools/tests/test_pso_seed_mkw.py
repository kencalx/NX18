"""Mario Kart World's committed prewarm list (dm/games/0400C3F00006E000/pso_manifest.tsv, its README "Pipelines on a first start"): an iPhone 18 Pro Max's own
pso_user.tsv from the owner's play on X1.0 (the base game v0, handheld, Picture Stretch) over two starts, the first after a fresh install with no list. Every row must check clean
against the profile's shader map as the host reads it (dm/tools/pso_seed.py), none refused, in the counts its header gives, with no row repeated or dropped; the provisional
profile's line is gone, the header names the M row form, the C rows must be compute shaders of the map (pso_offline.py puts them first in the archive's compute groups) and the
M rows native task / mesh pipelines whose task, mesh and pixel shaders are the map's (pso_offline.py builds them whole for the archive)."""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/0400C3F00006E000'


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
        self.assertEqual(pso_seed.counts(keep), {'S': 6552, 'R': 13373, 'C': 234, 'M': 18, 'rows': 20177})
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), 20177)
        self.assertEqual(pso_seed.counts(keep[:6563]), {'S': 4900, 'R': 1526, 'C': 125, 'M': 12, 'rows': 6563})   # the X1.0 recording first
        grown = next(ln for ln in self.lines if ln.startswith('# Grown on 2026-11-16'))
        self.assertIn('2404 rows (652 S, 1733 R, 19 C)', grown)
        self.assertEqual(pso_seed.counts(keep[:8967]), {'S': 5552, 'R': 3259, 'C': 144, 'M': 12, 'rows': 8967})   # the rows before 2026-11-17's
        grown2 = next(ln for ln in self.lines if ln.startswith('# Grown on 2026-11-17'))   # the chain ae1dd68dc11c runs
        self.assertIn('278 rows (52 S, 224 R, 2 C)', grown2)
        self.assertEqual(pso_seed.counts(keep[:9927]), {'S': 5755, 'R': 4004, 'C': 156, 'M': 12, 'rows': 9927})   # NX 18's own rows, before upstream's
        up = next(ln for ln in self.lines if ln.startswith('# Added on 2026-11-27 from upstream NXNative'))   # upstream's inbox captures, last
        self.assertIn('4146 rows (769 S, 3320 R, 55 C), 2 M', up)
        self.assertEqual(pso_seed.counts(keep[9927:14073]), {'S': 769, 'R': 3320, 'C': 55, 'M': 2, 'rows': 4146})
        for c in ('d2a2a43d7', 'fc2a15d03', 'c4e3ef3a1', '044805078', '2bc609e00', 'the 35 rows'): self.assertIn(c, up)
        up2 = next(ln for ln in self.lines if ln.startswith("# Added on 2026-11-27 from upstream NXNative's list at 1a54371cf"))   # the second check's rows
        self.assertIn('145 rows (28 S, 117 R, 0 C), 0 M', up2)
        self.assertIn('35 of upstream\'s rows refused', up2)
        self.assertEqual(pso_seed.counts(keep[14073:14218]), {'S': 28, 'R': 117, 'C': 0, 'M': 0, 'rows': 145})
        up3 = next(ln for ln in self.lines if ln.startswith("# Added on 2026-11-28 from upstream NXNative's list at 7bc66e5a3"))   # the third check's rows
        self.assertIn('1987 rows (0 S, 1976 R, 11 C), 0 M', up3)
        for c in ('3d6b4975b', '16b2da9b1', '7d398f7a9', '717e51f07', '22 refused rows'): self.assertIn(c, up3)
        self.assertEqual(pso_seed.counts(keep[14218:16205]), {'S': 0, 'R': 1976, 'C': 11, 'M': 0, 'rows': 1987})   # only rows new upstream since 1a54371cf, no S rows (28d41fc9d)
        up4 = next(ln for ln in self.lines if ln.startswith("# Added on 2026-11-28 (second check) from upstream NXNative's list at 53b6e312f"))   # the fourth check's rows
        self.assertIn('481 rows (0 S, 479 R, 2 C), 0 M', up4)
        for c in ('d379ceda3', 'ab2712dfc', '3ec05262e', 'f59463bc1', '53b6e312f', '36851 refused rows'): self.assertIn(c, up4)
        self.assertEqual(pso_seed.counts(keep[16205:16686]), {'S': 0, 'R': 479, 'C': 2, 'M': 0, 'rows': 481})   # only rows new upstream since 7bc66e5a3
        up5 = next(ln for ln in self.lines if ln.startswith("# Added on 2026-11-29 (third check) from upstream NXNative's seed imports cab873fa6 and 2c3702e91"))   # the fifth check's rows
        self.assertIn('166 rows (0 S, 166 R, 0 C), 0 M', up5)
        for c in ("cab873fa6's 137 first, then 2c3702e91's 29", '585 refused rows'): self.assertIn(c, up5)
        self.assertEqual(pso_seed.counts(keep[16686:16852]), {'S': 0, 'R': 166, 'C': 0, 'M': 0, 'rows': 166})   # only rows new upstream since 53b6e312f
        up6 = next(ln for ln in self.lines if ln.startswith("# Added on 2026-11-29 (fourth check) from upstream NXNative's seed imports 68e2c10c3, bb865c46e, 6a80c9699 and 9e689c5ba"))   # the sixth check's rows, last
        self.assertIn('268 rows (0 S, 268 R, 0 C), 0 M', up6)
        for c in ("68e2c10c3's 116 first, then bb865c46e's 5, then 6a80c9699's 37, then 9e689c5ba's 110", '5496 refused rows'): self.assertIn(c, up6)
        self.assertEqual(pso_seed.counts(keep[16852:17120]), {'S': 0, 'R': 268, 'C': 0, 'M': 0, 'rows': 268})
        self.assertEqual(pso_seed.counts(keep[17120:17158]), {'S': 0, 'R': 36, 'C': 2, 'M': 0, 'rows': 38})   # upstream's seed imports of the 2026-11-30 (fifth) check   # only rows new upstream since cec5ff248
        self.assertEqual(pso_seed.counts(keep[17158:17299]), {'S': 0, 'R': 140, 'C': 1, 'M': 0, 'rows': 141})   # upstream's seed imports of the 2026-12-01 (final) check
        self.assertEqual(pso_seed.counts(keep[17299:17337]), {'S': 0, 'R': 38, 'C': 0, 'M': 0, 'rows': 38})   # owner iPhone19,3 gameplay (2026-12-18)
        self.assertEqual(pso_seed.counts(keep[17337:]), {'S': 0, 'R': 2829, 'C': 7, 'M': 4, 'rows': 2840})   # upstream seed imports 468475e973 / 2ce0f133df (2026-12-18), last

    def test_header_counts_and_source(self):
        head = [ln for ln in self.lines if ln.startswith('#')]
        self.assertTrue(head[0].startswith('# Prewarm seed list'))
        self.assertIn('M<TAB>task shader key or -<TAB>native task / mesh pipeline key', head[0])
        self.assertNotIn('Provisional', ''.join(head))
        self.assertTrue(all(ln.startswith('#') for ln in self.lines[:8]), 'the recording\'s notes stand above the rows')   # later blocks each have their note above them
        rec = next(ln for ln in head if ln.startswith('# Recorded on an iPhone 18 Pro Max'))
        for word in ('X1.0', '6448f757', 'chain 222e58e346d6', 'base game v0', 'handheld', 'Picture Stretch', 'fresh install', 'Documents/pso_user.tsv'):
            self.assertIn(word, rec)
        self.assertEqual(self.found(r'(\d+) rows: (\d+) S, (\d+) R, (\d+) C, (\d+) M\.', rec), ('6563', '4900', '1526', '125', '12'))
        self.assertEqual(self.found(r'recording (\d+) rows .* the (\d+) rows they did not hold', rec), ('6074', '489'))
        self.assertIn('no row refused', next(ln for ln in head if 'pso_seed.py check' in ln))

    def test_compute_rows_are_map_compute_shaders(self):
        c = [ln.split('\t')[1] for ln in self.lines if ln.startswith('C\t')]
        self.assertEqual(len(c), 234)
        self.assertTrue(all(self.shmap.get(k[:-2]) == 'compute' for k in c))

    def test_mesh_rows_are_map_task_mesh_pipelines(self):
        m = [ln.split('\t') for ln in self.lines if ln.startswith('M\t')]
        self.assertEqual((len(m), sum(r[1] == '-' for r in m)), (18, 7))
        for _, task, key in m:
            if task != '-': self.assertEqual(self.shmap.get(task[:-2]), 'task')
            b, why = pso_seed.parse_skey(key)
            if b is None: self.fail(f'{key}: {why}')
            (vs, _), (fs, _) = pso_seed.name_field(b[0:24]), pso_seed.name_field(b[24:48])
            self.assertEqual((self.shmap.get(vs[:-2]), self.shmap.get(fs[:-2])), ('mesh', 'pixel'))


if __name__ == '__main__':
    unittest.main()
