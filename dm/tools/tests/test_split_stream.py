"""shader_split writes each package record to its file as it is made: the files are the map's records in its order, only the current group's files are open, and a stop part way
(here a full disk at a later file) leaves no package files. Synthetic GLSLC programs only, no game files."""
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools/fuzz'))
import fuzz_shader_split as fz

# Runs the split with the module's open wrapped: it notes the most package files open at once, and with FAIL_AT=n the n-th package file fails to open (no space left)
RUN = r'''
import errno, os, sys
sys.path.insert(0, sys.argv[1]); sys.argv = [sys.argv[1] + '/shader_split.py'] + sys.argv[2:]
import shader_split as ss
real, files, peak = ss.open, [], [0]
def wrapped(path, mode='r', *a, **k):
    if 'w' in mode and str(path).endswith('.bin'):
        if len(files) + 1 == int(os.environ.get('FAIL_AT') or 0): raise OSError(errno.ENOSPC, 'No space left on device', path)
        f = real(path, mode, *a, **k); files.append(f); peak[0] = max(peak[0], sum(not g.closed for g in files)); return f
    return real(path, mode, *a, **k)
ss.open = wrapped
try: ss.main()
finally: print(f'most package files open: {peak[0]}', flush=True)
'''


def variant(s, n):   # another shader of the same stage: one instruction word differs
    ctl, code = s
    return ctl, code[:-16] + struct.pack('<Q', 0x0f + (n << 32)) + code[-8:]


class StreamedPackage(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.addCleanup(lambda: __import__('shutil').rmtree(self.tmp))
        rom = self.tmp / 'RomFS'; (rom / 'game.zip').mkdir(parents=True)   # Luigi's Mansion 3's profile: /game.zip/ is the group 'game', the rest 'other'
        (rom / 'a.glslc').write_bytes(fz.glslc([fz.VS, fz.PS]))
        (rom / 'game.zip/b.glslc').write_bytes(fz.glslc([variant(fz.VS, 1), variant(fz.PS, 1)]) + bytes(16) + fz.glslc([variant(fz.VS, 2), variant(fz.PS, 2)]))
        (self.tmp / 'main').write_bytes(b'NSO0' + bytes(0xfc))   # an NSO header of three empty segments
        self.pkg = self.tmp / 'pkg'; self.map = self.tmp / 'map.tsv'

    def split(self, **env):
        out = [self.pkg, self.map] + [self.tmp / n for n in ('facts.tsv', 'pairs.tsv', 'pso.tsv')]
        return subprocess.run([sys.executable, '-c', RUN, str(REPO / 'dm/gfx/tools'), self.tmp / 'RomFS', self.tmp / 'main', *out], capture_output=True, text=True,
                              env=dict(os.environ, DM_GAME='01007BB017812000', J='1', **env))

    def test_files_are_the_map_records_in_order_one_group_open_at_a_time(self):
        r = self.split(); self.assertEqual(r.returncode, 0, r.stderr)
        rows = [ln.split('\t') for ln in self.map.read_text().splitlines() if ln and not ln.startswith('#') and not ln.startswith('package\t')]
        self.assertEqual(sorted({row[0] for row in rows}), ['ps_game.bin', 'ps_other.bin', 'vs_game.bin', 'vs_other.bin'])
        for name in {row[0] for row in rows}:
            recs = (self.pkg / name).read_bytes().split(b'BTCDBTCD')[1:]
            self.assertEqual([rec[:8].hex() for rec in recs], [row[3] for row in sorted((row for row in rows if row[0] == name), key=lambda row: int(row[1]))], name)
        self.assertEqual(len(rows), 6)
        self.assertLessEqual(int(r.stdout.rsplit('most package files open: ', 1)[1].split()[0]), 2)   # a vertex and a pixel file of one group, not all four

    def test_a_stop_part_way_leaves_no_package_files(self):
        r = self.split(FAIL_AT='3')   # the first file of the second group: the first group's two files are written by then
        self.assertNotEqual(r.returncode, 0); self.assertIn('No space left on device', r.stderr)
        self.assertEqual(sorted(p.name for p in self.pkg.iterdir() if p.suffix == '.bin'), [])


if __name__ == '__main__': unittest.main()
