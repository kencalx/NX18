"""The prewarm seed list checked and grown from recorded lists (dm/tools/pso_seed.py), on a small shader map: the rows the host takes, each refusal (a key of no map or of
another stage, a key the prewarm drops, a pointer, bytes after a key, a path, a short or non-hex key, a mesh shader in an R row, a colour slot with a depth or other non-colour format), repeated rows (a line, and an R row written
before attr_hi against the same key whole), add's order, notes and counts, the provisional line it removes, rows the list names already, and nothing written on a refused row.
And Persona 5 Royal's committed list, which must check clean."""
import io
import os
import re
import struct
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pso_seed

V, P, C, T, M, G = 'a' * 16, 'b' * 16, 'c' * 16, 'd' * 16, 'e' * 16, '9' * 16
MAP = ('# kind: evidence\npackage\tindex\tstage\tdm_ctl_sha16\tsource\n'
       f'x.bin\t0\tvertex\t{V}\tmain\nx.bin\t1\tpixel\t{P}\tmain\nx.bin\t2\tcompute\t{C}\tmain\nx.bin\t3\ttask\t{T}\tmain\nx.bin\t4\tmesh\t{M}\tmain\nx.bin\t5\tgeometry\t{G}\tmain\n')
REPO = Path(__file__).resolve().parents[3]


def skey(vs=V + '_b', fs=P + '_b', vs_stage=0, fs_stage=1, merged=0, fz=0, ptr=0, fsfn=0, tail=b'', border=0, spare=0, pmark=0, pad=0, size=512, cfmt=(70,)):
    """An R / M row's pso_skey hex as dm/gfx/nvn/nvn_pso_skey.h lays it out on arm64, field by field: vs[24], fs[24], four flags, pso_fz_desc (34) and padding to 88,
    then pso_key (two pointers, ... the specialized fragment pointer at 336, border at 416, then key_spare, pool_mark_off and pso_pad[2]: what was border_spare); tail: bytes written after the vertex key's end. size 504: a row
    from before border (0.5's lists); cfmt: the colour slots' pixel formats from slot 0 (default RGBA8Unorm on slot 0)"""
    k = bytearray(424)
    struct.pack_into('<Q', k, 0, ptr)
    for i, f in enumerate(cfmt): struct.pack_into('<I', k, 16 + 4 * i, f)   # cfmt[i]; 70: RGBA8Unorm
    struct.pack_into('<Q', k, 336, fsfn)
    struct.pack_into('<I4B', k, 416, border, spare, pmark, pad, 0)
    v = (vs.encode() + b'\0' + tail).ljust(24, b'\0')[:24]
    head = v + fs.encode().ljust(24, b'\0') + bytes((vs_stage, fs_stage, merged, fz)) + bytes(36)
    return (head + bytes(k)).hex()[:2 * size]


class Rows(unittest.TestCase):
    def setUp(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'shader_map.tsv'; p.write_text(MAP); self.map = pso_seed.read_map(p)

    def why(self, line): return pso_seed.row_problem(line, self.map)

    def test_the_map_as_the_host_reads_it(self):
        self.assertEqual(self.map, {V: 'vertex', P: 'pixel', C: 'compute', T: 'task', M: 'mesh', G: 'geometry'})

    def test_rows_the_host_takes(self):
        for line in (f'S\t{V}_b\t0', f'S\t{P}_b\t1', f'C\t{C}_b', f'R\t{skey()}', f'R\t{skey(fs="", fs_stage=0)}', f'R\t{skey(size=504)}', f'R\t{skey(border=1)}', f'R\t{skey(pmark=1)}', f'R\t{skey(size=440)}', f'R\t{skey(size=432)}',
                     f'M\t{T}_b\t{skey(vs=M + "_b", vs_stage=4)}', f'M\t-\t{skey(vs=M + "_b", vs_stage=4)}', f'G\t{V}\t{G}'):
            self.assertIsNone(self.why(line), line[:40])

    def test_refused(self):
        cases = {
            f'S\t{"f" * 16}_b\t0': 'not in the shader map', f'S\t{V}_b\t1': 'vertex shader', f'S\t{V}_bgv\t0': 'prewarm drops', f'S\t{V}\t0': 'prewarm drops',
            f'S\t{V}_b': 'S row', f'C\t{P}_b': 'pixel shader', f'R\t{skey(ptr=0x10f000000)}': 'pointer', f'R\t{skey(fsfn=0x1000)}': 'pointer',
            f'R\t{skey(tail=b"xy")}': 'after a shader key', f'R\t{skey(size=500)}': 'hex digits', f'R\t{skey()[:-2]}zz': 'not hex',
            f'R\t{skey(vs=M + "_b", vs_stage=4)}': 'mesh shader in an R row', f'R\t{skey(fs=V + "_b")}': 'vertex shader', f'R\t{skey(merged=2)}': 'flags', f'R\t{skey(border=2)}': 'flags', f'R\t{skey(spare=1)}': 'key_spare', f'R\t{skey(pad=1)}': 'pso_pad', f'R\t{skey(pmark=2)}': 'pool_mark_off 2',
            f'M\t{V}_b\t{skey(vs=M + "_b", vs_stage=4)}': 'vertex shader', f'M\t-\t{skey()}': 'not a task / mesh', f'X\t{V}_b': 'unknown row kind',
            f'G\t{V}_b\t{G}': 'G row', f'G\t{V}': 'G row', f'G\t{G}\t{V}': 'geometry shader', f'G\t{V}\t{"f" * 16}': 'not in the shader map',
            f'S\t/var/mobile/{V}_b\t0': 'a path', f'C\t{C}_b\r': 'carriage return'}
        for line, want in cases.items():
            self.assertIn(want, self.why(line) or '', line[:60])

    def test_colour_slots_only_take_colour_formats(self):
        # upstream 92dea66c4: Ocarina of Time's row with Depth32Float (252) on colour slot 0 aborted the MTLDevice prewarm; a format of each other kind, on any slot, M rows too
        for f in (0, 10, 55, 70, 81, 94, 115, 125):
            self.assertIsNone(self.why(f'R\t{skey(cfmt=(f,) * 8)}'), f)
        for cfmt, slot, f in (((252,), 0, 252), ((70, 250), 1, 250), ((70,) * 7 + (260,), 7, 260), ((130,), 0, 130), ((1,), 0, 1), ((70, 0, 999), 2, 999)):
            self.assertIn(f'pixel format {f} on colour slot {slot}', self.why(f'R\t{skey(cfmt=cfmt)}') or '', cfmt)
            self.assertIn(f'pixel format {f} on colour slot {slot}', self.why(f'M\t{T}_b\t{skey(vs=M + "_b", vs_stage=4, cfmt=cfmt)}') or '', cfmt)
        bad = f'R\t{skey(cfmt=(252,))}'
        keep, refused = pso_seed.collect([f'R\t{skey()}', bad], self.map)
        self.assertEqual((keep, [r for r, _ in refused]), ([f'R\t{skey()}'], [bad]))

    def test_repeats_are_left_out_as_the_host_leaves_them(self):
        short = f'R\t{skey(size=432)}'
        whole = f'R\t{skey(size=432)}' + '0' * (1024 - 864)   # the same key, with atest / logic, attr_hi and border written as zero
        rel05 = f'R\t{skey(size=432)}' + '0' * (1008 - 864)   # and as 0.5 wrote it, without border
        keep, bad = pso_seed.collect([f'S\t{V}_b\t0', short, f'S\t{V}_b\t0', whole, rel05, f'C\t{C}_b', f'R\t{skey(border=1)}'], self.map)
        self.assertEqual((keep, bad), ([f'S\t{V}_b\t0', short, f'C\t{C}_b', f'R\t{skey(border=1)}'], []))   # border 1 is another pipeline


class Add(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory(); self.p = Path(self.d.name)
        (self.p / 'shader_map.tsv').write_text(MAP); self.map = pso_seed.read_map(self.p / 'shader_map.tsv')
        self.man = self.p / 'pso_manifest.tsv'
        self.man.write_text('# Prewarm seed list (shipped in the app).\n# Provisional profile: empty until recorded on the Mac (DM_PSO_MANIFEST=off DM_PSO_RECORD).\n')

    def tearDown(self): self.d.cleanup()

    def rec(self, *rows):
        p = self.p / 'pso_user.tsv'; p.write_text(''.join(r + '\n' for r in rows)); return p

    def test_appends_in_order_with_notes_and_counts(self):
        r = f'R\t{skey()}'
        new, bad = pso_seed.add(self.man, [self.rec(f'S\t{V}_b\t0', f'S\t{P}_b\t1', r, f'S\t{V}_b\t0', f'C\t{C}_b')], self.map, ['from a phone: {rows} rows, {S} S, {R} R, {C} C'], keep_s=True)
        self.assertEqual(bad, [])
        self.assertEqual(self.man.read_text(), f'# Prewarm seed list (shipped in the app).\n# from a phone: 4 rows, 2 S, 1 R, 1 C\nS\t{V}_b\t0\nS\t{P}_b\t1\n{r}\nC\t{C}_b\n')
        # a second list adds only what the manifest does not name, below the rows and notes already there
        new, bad = pso_seed.add(self.man, [self.rec(f'S\t{P}_b\t1', f'R\t{skey(fs="", fs_stage=0)}')], self.map, ['# later: {R} R'], keep_s=True)
        self.assertEqual(new, [f'R\t{skey(fs="", fs_stage=0)}'])
        self.assertTrue(self.man.read_text().endswith(f'C\t{C}_b\n# later: 1 R\nR\t{skey(fs="", fs_stage=0)}\n'))
        before = self.man.read_text()
        self.assertEqual(pso_seed.add(self.man, [self.rec(f'S\t{P}_b\t1')], self.map, ['nothing new'], keep_s=True)[0], [])
        self.assertEqual(self.man.read_text(), before)   # nothing new: the list is left as it is, no note

    def test_a_refused_row_writes_nothing_unless_dropped(self):
        before = self.man.read_text()
        src = self.rec(f'S\t{V}_b\t0', f'R\t{skey(ptr=1)}')
        new, bad = pso_seed.add(self.man, [src], self.map, keep_s=True)
        self.assertEqual((len(bad), self.man.read_text()), (1, before))
        new, bad = pso_seed.add(self.man, [src], self.map, drop_invalid=True, keep_s=True)
        self.assertEqual(new, [f'S\t{V}_b\t0'])
        self.assertNotIn('Provisional', self.man.read_text())

    def test_the_command_line(self):
        src = self.rec(f'S\t{V}_b\t0', f'C\t{C}_b')
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            self.assertEqual(pso_seed.main(['add', '--map', str(self.p / 'shader_map.tsv'), '--manifest', str(self.man), '--note', '{S} S', '--keep-s', str(src)]), 0)
            self.assertEqual(pso_seed.main(['check', '--map', str(self.p / 'shader_map.tsv'), str(self.man)]), 0)
            self.assertEqual(pso_seed.main(['check', '--map', str(self.p / 'shader_map.tsv'), str(self.rec(f'S\t{P}_b\t0'))]), 1)
            crlf = self.p / 'crlf.tsv'; crlf.write_bytes(f'S\t{V}_b\t0\r\nC\t{C}_b\r\n'.encode())   # the host drops the C row; add takes the rows clean
            self.assertEqual(pso_seed.main(['check', '--map', str(self.p / 'shader_map.tsv'), str(crlf)]), 1)
        self.assertIn('2 rows added (S 1, R 0, C 1, M 0)', out.getvalue())
        self.assertIn('pixel shader in the shader map', err.getvalue())
        self.assertIn('carriage return', err.getvalue())


class NoSRows(unittest.TestCase):
    """DM_PSO_DROP_S (the host ignores S rows, nvn_mtl.m drop_s_on): add skips a recorded list's S rows by default, unchecked, and --keep-s or DM_PSO_DROP_S=0 adds them as
    before; strip-s takes them out of a committed list only while the shader-build digest and the offline archive's rows stay the same"""
    def setUp(self):
        self.d = tempfile.TemporaryDirectory(); self.p = Path(self.d.name)
        (self.p / 'shader_map.tsv').write_text(MAP); self.map = pso_seed.read_map(self.p / 'shader_map.tsv')
        self.man = self.p / 'pso_manifest.tsv'; self.man.write_text('# Prewarm seed list (shipped in the app).\n')
        self.env = os.environ.pop('DM_PSO_DROP_S', None)

    def tearDown(self):
        if self.env is not None: os.environ['DM_PSO_DROP_S'] = self.env
        else: os.environ.pop('DM_PSO_DROP_S', None)
        self.d.cleanup()

    def rec(self, *rows):
        p = self.p / 'rec.tsv'; p.write_text(''.join(r + '\n' for r in rows)); return p

    def test_add_skips_s_rows_by_default(self):
        src = self.rec(f'S\t{V}_b\t0', f'S\t{"f" * 16}_b\t1', f'C\t{C}_b')   # the second S row names no key of the map: skipped, not refused
        skipped = []
        new, bad = pso_seed.add(self.man, [src], self.map, ['{S} S, {C} C'], skipped=skipped)
        self.assertEqual((new, bad, len(skipped)), ([f'C\t{C}_b'], [], 2))
        self.assertEqual(self.man.read_text(), f'# Prewarm seed list (shipped in the app).\n# 0 S, 1 C\nC\t{C}_b\n')
        # negative control: as before (--keep-s), the S rows are checked and the unknown key refuses the list
        new, bad = pso_seed.add(self.man, [src], self.map, keep_s=True)
        self.assertEqual(len(bad), 1)
        self.assertNotIn('S\t', self.man.read_text())

    def test_dm_pso_drop_s_0_keeps_them(self):
        os.environ['DM_PSO_DROP_S'] = '0'
        new, bad = pso_seed.add(self.man, [self.rec(f'S\t{V}_b\t0', f'C\t{C}_b')], self.map)
        self.assertEqual((new, bad), ([f'S\t{V}_b\t0', f'C\t{C}_b'], []))

    def test_the_command_line_says_what_it_skipped(self):
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(pso_seed.main(['add', '--map', str(self.p / 'shader_map.tsv'), '--manifest', str(self.man), str(self.rec(f'S\t{V}_b\t0', f'C\t{C}_b'))]), 0)
        self.assertIn('1 S rows of the recorded lists skipped', out.getvalue())
        self.assertIn('1 rows added (S 0, R 0, C 1, M 0)', out.getvalue())

    def test_strip_s(self):
        r, m = f'R\t{skey()}', f'M\t-\t{skey(vs=M + "_b", vs_stage=4)}'
        text = f'# notes\nS\t{V}_b\t0\n{r}\nS\t{P}_b\t1\nC\t{C}_b\n\n# more\n{m}\nG\t{V}\t{G}\nK\t{V}\t{P}\n'
        self.man.write_text(text)
        self.assertEqual(pso_seed.strip_s(self.man), (2, None))
        self.assertEqual(self.man.read_text(), f'# notes\n{r}\nC\t{C}_b\n\n# more\n{m}\nG\t{V}\t{G}\nK\t{V}\t{P}\n')
        self.assertEqual(pso_seed.strip_s(self.man), (0, None))   # none left: the file as it is

    def test_strip_s_keeps_a_real_profile_digest_and_refuses_a_change(self):
        import shutil
        sys.path.insert(0, str(REPO / 'dm/games')); sys.path.insert(0, str(REPO / 'dm/gfx/tools'))
        import dmsh_chain, game
        src = REPO / 'dm/games/0100BC0018138000'   # Super Mario RPG: 701 S rows beside R rows
        prof = self.p / src.name; shutil.copytree(src, prof, ignore=shutil.ignore_patterns('*.md'))
        before = dmsh_chain.inputs(game.load(str(prof)))
        n, why = pso_seed.strip_s(prof / 'pso_manifest.tsv', game.load(str(prof)))
        self.assertEqual((n, why), (701, None))
        self.assertEqual(dmsh_chain.inputs(game.load(str(prof))), before)
        # negative control: a digest that read the S rows refuses the cut and leaves the list as it was
        shutil.copyfile(src / 'pso_manifest.tsv', prof / 'pso_manifest.tsv'); raw = (prof / 'pso_manifest.tsv').read_bytes()
        real = dmsh_chain.inputs
        try:
            dmsh_chain.inputs = lambda g: real(g) + str(len(g.table('pso_manifest.tsv').read_bytes()))
            n, why = pso_seed.strip_s(prof / 'pso_manifest.tsv', game.load(str(prof)))
        finally:
            dmsh_chain.inputs = real
        self.assertIn('shader-build digest would change', why or '')
        self.assertEqual((prof / 'pso_manifest.tsv').read_bytes(), raw)


class Committed(unittest.TestCase):
    def test_persona_5_royal_checks_clean(self):   # recorded on an iPhone 18 Pro Max (its README, Pipelines on a first start)
        g = REPO / 'dm/games/01005CA01580E000'
        shmap = pso_seed.read_map(g / 'shader_map.tsv')
        rows = pso_seed.rows_of((g / 'pso_manifest.tsv').read_bytes().decode('utf-8'), strip_cr=False)
        keep, bad = pso_seed.collect(rows, shmap)
        self.assertEqual((bad, len(keep), len(rows)), ([], len(rows), len(rows)))
        self.assertEqual(pso_seed.counts(keep), {'S': 30357, 'R': 6424, 'C': 3, 'M': 0, 'rows': 36784})
        self.assertEqual(pso_seed.counts(keep[-2324:]), {'S': 0, 'R': 2324, 'C': 0, 'M': 0, 'rows': 2324})   # upstream seed imports 468475e973 / 2ce0f133df (2026-12-18), last
        self.assertEqual(pso_seed.counts(keep[-2324 - 930:-2324]), {'S': 0, 'R': 930, 'C': 0, 'M': 0, 'rows': 930})   # owner iPhone19,3 gameplay (2026-12-18)
        self.assertEqual(pso_seed.counts(keep[-2324 - 930 - 19 - 22:-2324 - 930 - 19]), {'S': 0, 'R': 22, 'C': 0, 'M': 0, 'rows': 22})   # upstream's cab873fa6 rows it lacked (2026-11-29, third check)
        self.assertEqual(pso_seed.counts(keep[-2324 - 930 - 19:-2324 - 930]), {'S': 0, 'R': 19, 'C': 0, 'M': 0, 'rows': 19})   # upstream's 9e2d31c2a rows it lacked (2026-11-29, fourth check)

    def grown(self, gid, counts, notes):
        """A list grown from iPhone sessions: every row checks clean against the map in the counts given, none repeated, and each
        (note start, (rows, S, R, C)) is a header line above the rows giving the counts of the rows it added"""
        g = REPO / 'dm/games' / gid
        shmap = pso_seed.read_map(g / 'shader_map.tsv')
        text = (g / 'pso_manifest.tsv').read_bytes().decode('utf-8')
        rows = pso_seed.rows_of(text, strip_cr=False)
        keep, bad = pso_seed.collect(rows, shmap)
        self.assertEqual((bad, len(keep), len(rows)), ([], len(rows), len(rows)))
        self.assertEqual(pso_seed.counts(keep), counts)
        self.assertEqual(len({pso_seed.identity(r) for r in rows}), counts['rows'])
        lines = [ln for ln in text.split('\n') if ln]
        head = [ln for ln in lines if ln.startswith('#')]
        self.assertTrue(all(ln.startswith('#') for ln in lines[:len(head)]), 'the notes stand above the rows')
        self.assertNotIn('Provisional', ''.join(head))
        for start, want in notes:
            note = next((ln for ln in head if ln.startswith(start)), None)
            assert note is not None, start
            m = re.search(r'(\d+) rows \((\d+) S, (\d+) R, (\d+) C\)', note)
            assert m, note
            self.assertIsNotNone(m, note)
            self.assertEqual(tuple(int(x) for x in m.groups()), want)
        return rows

    def test_mario_kart_8_deluxe_grown_from_the_phone(self):   # its README, Files and shaders
        rows = self.grown('0100152000022000', {'S': 3577, 'R': 22754, 'C': 28, 'M': 0, 'rows': 26359},
                   [('# Grown on 2026-11-15 from an iPhone 18 Pro Max play session (about 5 min, build 431d5d18', (3133, 2566, 564, 3)),
                    ('# Added on 2026-11-15 from an earlier iPhone 18 Pro Max Documents/pso_user.tsv (0.5, build 5b302cd0', (395, 272, 123, 0)),
                    ('# Added on 2026-11-28 (second check) from upstream NXNative\'s list at 53b6e312f', (17783, 0, 17759, 24)),   # every row of upstream's list it lacked
                    ('# Added on 2026-11-29 (third check) from upstream NXNative\'s seed imports cab873fa6 and 2c3702e91', (217, 0, 217, 0)),   # only rows new upstream since 53b6e312f
                    ('# Added on 2026-11-29 (fourth check) from upstream NXNative\'s seed imports 68e2c10c3 and 9e2d31c2a', (18, 0, 18, 0)),   # only rows new upstream since cec5ff248
                    ('# Added on 2026-12-01 (final check) from upstream NXNative\'s seed imports', (220, 0, 220, 0)),
                    ('# Added on 2026-12-18 from owner iPhone19,3 gameplay (x3-preview aa36d34115a2)', (30, 0, 30, 0)),
                    ("# Added on 2026-12-18 from upstream NXNative's seed imports 468475e973 and 2ce0f133df", (2901, 0, 2901, 0))])
        self.assertEqual(pso_seed.counts(rows[-2901:]), {'S': 0, 'R': 2901, 'C': 0, 'M': 0, 'rows': 2901})
        rows = rows[:-2901]
        self.assertEqual(pso_seed.counts(rows[-30:]), {'S': 0, 'R': 30, 'C': 0, 'M': 0, 'rows': 30})
        rows = rows[:-30]
        self.assertEqual(pso_seed.counts(rows[-220:]), {'S': 0, 'R': 220, 'C': 0, 'M': 0, 'rows': 220})
        rows = rows[:-220]
        self.assertEqual(pso_seed.counts(rows[-18 - 217 - 17783:-18 - 217]), {'S': 0, 'R': 17759, 'C': 24, 'M': 0, 'rows': 17783})
        self.assertEqual(pso_seed.counts(rows[-18 - 217:-18]), {'S': 0, 'R': 217, 'C': 0, 'M': 0, 'rows': 217})
        self.assertEqual(pso_seed.counts(rows[-18:]), {'S': 0, 'R': 18, 'C': 0, 'M': 0, 'rows': 18})


    def test_catherine_grown_from_the_phone(self):   # its README, Shaders
        self.grown('0100BF00112C0000', {'S': 1097, 'R': 702, 'C': 6, 'M': 0, 'rows': 1805},
                   [('# Grown on 2026-11-15 from an iPhone 18 Pro Max play session (about 9 min, build 431d5d18', (509, 396, 113, 0)),
                    ('# Grown on 2026-11-16 from the same iPhone 18 Pro Max\'s Documents/pso_user.tsv', (703, 381, 322, 0))])

    def test_super_mario_rpg_grown_from_the_phone(self):   # its README, Files and shaders
        rows = self.grown('0100BC0018138000', {'S': 701, 'R': 2725, 'C': 0, 'M': 0, 'rows': 3426},
                   [('# Grown on 2026-11-15 from an iPhone 18 Pro Max play session (about 4 min, build 431d5d18', (444, 246, 198, 0)),
                    ("# Added on 2026-11-30 from the owner's iPhone 18 Pro Max Documents/pso_user.tsv (5113a23d3, Quality", (448, 192, 256, 0)),
                    ("# Added on 2026-12-01 (final check) from upstream NXNative's seed import 236f12c83", (459, 0, 459, 0)),
                    ('# Added on 2026-12-18 from owner iPhone19,3 gameplay (x3-preview aa36d34115a2)', (572, 0, 572, 0)),
                    ("# Added on 2026-12-18 from upstream NXNative's seed imports 468475e973 and 2ce0f133df", (1123, 0, 1123, 0))])
        self.assertEqual(pso_seed.counts(rows[-1123:]), {'S': 0, 'R': 1123, 'C': 0, 'M': 0, 'rows': 1123})
        rows = rows[:-1123]
        self.assertEqual(pso_seed.counts(rows[-572:]), {'S': 0, 'R': 572, 'C': 0, 'M': 0, 'rows': 572})
        self.assertEqual(pso_seed.counts(rows[-572 - 459:-572]), {'S': 0, 'R': 459, 'C': 0, 'M': 0, 'rows': 459})

    def test_donkey_kong_bananza_grown_from_the_phone(self):   # its README, Files
        rows = self.grown('040074A01BF12000', {'S': 8159, 'R': 33016, 'C': 205, 'M': 0, 'G': 9, 'rows': 41389},
                          [('# Grown on 2026-11-15 from an iPhone 18 Pro Max\'s Documents/pso_user.tsv after three play sessions', (4657, 4412, 245, 0)),
                           ('# Added on 2026-11-15 from an earlier iPhone 18 Pro Max Documents/pso_user.tsv (X1.0, build 6448f757', (8, 0, 8, 0)),
                           ('# Grown on 2026-11-17 from the same iPhone 18 Pro Max\'s Documents/pso_user.tsv after runs on chain ae1dd68dc11c', (283, 1, 282, 0)),
                           ('# Grown on 2026-11-19 from the same iPhone 18 Pro Max\'s Documents/pso_user.tsv after the X2.0 runs of 2026-11-17 to 19 on chain ae1dd68dc11c', (5566, 1677, 3880, 9)),
                           ('# Added on 2026-11-27 from upstream NXNative c48caaea6, ce02afbf2, b1ef1be1c', (234, 16, 218, 0)),   # 3.2.0 inbox rows
                           ('# Added on 2026-11-27 from upstream NXNative\'s list at 1a54371cf', (30, 0, 30, 0)),   # upstream's rows since the last check; 8bd55038c (1.0) still left out
                           ('# Added on 2026-11-28 from upstream NXNative\'s list at 7bc66e5a3 (MIT; its seed commits', (1673, 0, 1669, 4)),   # only rows new upstream since 1a54371cf, no S rows (28d41fc9d)
                           ('# Added on 2026-11-28 from upstream NXNative\'s list at 7bc66e5a3 (MIT; seed commits 4a7a373f2', (5, 0, 0, 0)),   # its 5 G rows, with the shader-chain batch
                           ('# Added on 2026-11-28 (second check) from upstream NXNative\'s list at 53b6e312f', (5388, 0, 5387, 1)),   # only rows new upstream since 7bc66e5a3; then its 3 G rows
                           ('# Added on 2026-11-29 (third check) from upstream NXNative\'s seed imports cab873fa6 and 2c3702e91', (91, 0, 91, 0)),   # only rows new upstream since 53b6e312f
                           ('# Added on 2026-11-29 (fourth check) from upstream NXNative\'s seed imports 68e2c10c3 and 9e2d31c2a', (212, 0, 212, 0)),   # only rows new upstream since cec5ff248
                           ('# Added on 2026-12-01 (final check) from upstream NXNative\'s seed imports', (93, 0, 93, 0)),
                           ("# Added on 2026-12-18 from upstream NXNative's seed imports 468475e973 and 2ce0f133df", (18524, 0, 18370, 154))])
        self.assertEqual(pso_seed.counts(rows[-18524:]), {'S': 0, 'R': 18370, 'C': 154, 'M': 0, 'rows': 18524})
        rows = rows[:-18524]
        self.assertEqual(pso_seed.counts(rows[-93:]), {'S': 0, 'R': 93, 'C': 0, 'M': 0, 'rows': 93})
        rows = rows[:-93]
        self.assertEqual(pso_seed.counts(rows[-145:]), {'S': 0, 'R': 145, 'C': 0, 'M': 0, 'rows': 145})   # upstream's seed imports of the 2026-11-30 (fifth) check
        rows = rows[:-145]
        self.assertEqual(pso_seed.counts(rows[-212:]), {'S': 0, 'R': 212, 'C': 0, 'M': 0, 'rows': 212})
        rows = rows[:-212]
        self.assertEqual(pso_seed.counts(rows[-91:]), {'S': 0, 'R': 91, 'C': 0, 'M': 0, 'rows': 91})
        rows = rows[:-91]
        rows, late = rows[:-5388 - 3], rows[-5388 - 3:]   # the second check's two blocks: R / C rows, then G rows (a shader-build input) under their own note
        self.assertEqual(pso_seed.counts(late[:-3]), {'S': 0, 'R': 5387, 'C': 1, 'M': 0, 'rows': 5388})
        self.assertEqual(pso_seed.counts(late[-3:]), {'S': 0, 'R': 0, 'C': 0, 'M': 0, 'G': 3, 'rows': 3})
        self.assertEqual(pso_seed.counts(rows[-5 - 1673 - 30 - 234:-5 - 1673 - 30]), {'S': 16, 'R': 218, 'C': 0, 'M': 0, 'rows': 234})
        self.assertEqual(pso_seed.counts(rows[-5 - 1673 - 30:-5 - 1673]), {'S': 0, 'R': 30, 'C': 0, 'M': 0, 'rows': 30})
        self.assertEqual(pso_seed.counts(rows[-5 - 1673:-5]), {'S': 0, 'R': 1669, 'C': 4, 'M': 0, 'rows': 1673})
        self.assertEqual(pso_seed.counts(rows[-5:]), {'S': 0, 'R': 0, 'C': 0, 'M': 0, 'G': 5, 'rows': 5})
        self.assertFalse([r for r in rows if '_bg' in r or '_bl' in r or '5f626776' in r], 'the geometry path\'s rows are left out')

    def test_super_mario_bros_wonder_recorded_on_the_phone(self):   # its README, Pipelines on a first start
        self.grown('010015100B514000', {'S': 6242, 'R': 1409, 'C': 18, 'M': 0, 'rows': 7669},
                   [('# Recorded on an iPhone 18 Pro Max from the owner\'s play (build 431d5d18', (6162, 5509, 642, 11)),
                    ('# Grown on 2026-11-16 from a second iPhone 18 Pro Max session (about 4.5 min, build 29dcbb4d', (468, 291, 176, 1)),
                    ('# Grown on 2026-11-17 from the same iPhone 18 Pro Max\'s Documents/pso_user.tsv after runs on chain ae1dd68dc11c', (435, 157, 275, 3)),
                    ('# Added on 2026-11-27 from upstream NXNative\'s list at 1a54371cf', (604, 285, 316, 3))])

    def test_star_fox_grown_from_the_phone(self):   # its README, Pipelines on a first start
        self.grown('0400E88025B1A000', {'S': 700, 'R': 1594, 'C': 26, 'M': 0, 'rows': 2320},
                   [('# Grown on 2026-11-15 from an iPhone 18 Pro Max play session (about 6 min, build 431d5d18', (83, 39, 44, 0)),
                    ('# Grown on 2026-11-16 from a second iPhone 18 Pro Max session (about 6 min, build 29dcbb4d', (6, 4, 2, 0)),
                    ('# Grown on 2026-11-19 from the same iPhone 18 Pro Max\'s Documents/pso_user.tsv after the X2.0 runs of 2026-11-17 to 19 on chain ae1dd68dc11c', (133, 61, 72, 0)),
                    ('# Added on 2026-11-28 from upstream NXNative\'s list at 7bc66e5a3', (130, 0, 130, 0)),   # only rows new upstream since 1a54371cf
                    ('# Added on 2026-11-28 (second check) from upstream NXNative\'s list at 53b6e312f', (319, 0, 318, 1)),   # only rows new upstream since 7bc66e5a3
                    ('# Added on 2026-11-29 (third check) from upstream NXNative\'s seed import cab873fa6', (151, 0, 150, 1)),   # only rows new upstream since 53b6e312f
                    ('# Added on 2026-11-29 (fourth check) from upstream NXNative\'s seed imports 68e2c10c3 and 9e2d31c2a', (42, 0, 41, 1)),   # only rows new upstream since cec5ff248
                    ("# Added on 2026-12-18 from upstream NXNative's seed imports 468475e973 and 2ce0f133df", (336, 0, 329, 7))])

    def test_13_sentinels_grown_from_the_phone(self):   # its README, Rendering (Prewarm list)
        self.grown('01003FC01670C000', {'S': 751, 'R': 147, 'C': 0, 'M': 0, 'rows': 898},
                   [('# Grown on 2026-11-15 from an iPhone 18 Pro Max play session (about 12 min, build 431d5d18', (38, 0, 38, 0)),
                    ('# Added on 2026-11-15 from an earlier iPhone 18 Pro Max Documents/pso_user.tsv (0.5, build 5b302cd0', (2, 0, 2, 0))])

if __name__ == '__main__':
    unittest.main()
