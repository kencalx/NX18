"""boot_verdict.py: a boot's stage and first missing piece from its log, and the tally across boots. Made-up logs in the host's line forms."""
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import boot_verdict as bv  # noqa: E402

HEAD = '[dm] build: commit b108eb48944c, shader chain d3bd483e954f, profile 0400FF500E34A001\n'


class Verdict(unittest.TestCase):
    def test_empty_log(self):
        self.assertEqual(bv.verdict('')['stage'], 'no-log')

    def test_crash_before_frames_names_the_red_line(self):
        log = HEAD + ('[dm] >>> nninitStartup\n'
                      '[dm] [RED] [mem] address region of 60.000 GB asked, returning to main+0x969a64: the alias region has 4.314 GB free\n'
                      '[dm] CRASH sig=11 addr=0 pc=sdk+0x798ce8 lr=main+0x9682f0 sp=0x172a45f30\n'
                      '[dm] [RED] [mem] the last address region asked, 60.000 GB, got no address before the crash\n')
        v = bv.verdict(log)
        self.assertEqual(v['stage'], 'crashed')
        self.assertEqual(v['crash'], {'signal': 11, 'addr': '0', 'pc': 'sdk+0x798ce8'})
        self.assertEqual(v['profile'], '0400FF500E34A001')
        self.assertIn('address region of 60.000 GB', v['first_missing'])   # the red line before the crash, not the one after

    def test_missing_import_comes_first(self):
        log = HEAD + ('[dm] UNIMPL _ZN2nn3ssl7Context6CreateEv (x0=0 x1=0 x2=0)\n'
                      '[dm] [RED] NVN unimplemented function called: nvnDeviceGetCurrentTimestampInNanoseconds (x0=0 x1=0)\n'
                      '[dm] UNIMPL _ZN2nn3ssl7Context6CreateEv (x0=0 x1=0 x2=0)\n'
                      '[dm] CRASH sig=11 addr=0 pc=main+0x10 lr=main+0x14 sp=0x1\n')
        v = bv.verdict(log)
        self.assertEqual(v['missing'], ['import _ZN2nn3ssl7Context6CreateEv', 'nvn nvnDeviceGetCurrentTimestampInNanoseconds'])
        self.assertEqual(v['first_missing'], 'import _ZN2nn3ssl7Context6CreateEv')

    def test_frames_then_menu_then_playing(self):
        log = HEAD + ('[dm] [state] screen: Loading\n[dm] [nvn] timing up to frame 600: 60.0 fps\n'
                      '[dm] [state] screen: Menu\n[dm] [nvn] timing up to frame 1200: 59.9 fps\n[dm] [state] screen: Playing\n')
        v = bv.verdict(log)
        self.assertEqual((v['stage'], v['frames']), ('playing', 1200))

    def test_frames_without_state_reports(self):
        v = bv.verdict(HEAD + '[dm] [nvn] timing up to frame 300: 30.0 fps\n')
        self.assertEqual(v['stage'], 'frames')

    def test_crash_after_frames_keeps_the_furthest_stage(self):
        v = bv.verdict(HEAD + '[dm] [nvn] timing up to frame 300: 30.0 fps\n[dm] CRASH sig=10 addr=0x8 pc=main+0x20 lr=x sp=y\n')
        self.assertEqual(v['stage'], 'frames')
        self.assertEqual(v['crash']['signal'], 10)

    def test_stall_before_frames(self):
        v = bv.verdict(HEAD + '[dm] [RED] stall: no present for 5.0 s while the game is in focus\n')
        self.assertEqual(v['stage'], 'stalled')

    def test_running_without_frames(self):
        self.assertEqual(bv.verdict(HEAD + '[dm] >>> nnosInitialize\n')['stage'], 'started')


class Tally(unittest.TestCase):
    def test_most_blocking_piece_first(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            for i, body in enumerate(['UNIMPL nn_a\nCRASH', 'UNIMPL nn_a\nUNIMPL nn_b\n', 'UNIMPL nn_b\n[nvn] timing up to frame 9\n[state] screen: Playing\n']):
                (d / f'g{i}.txt').write_text(f'[dm] build: commit c, shader chain s, profile P{i}\n[dm] {body}\n')
            stages, rows = bv.tally([d])
            self.assertEqual(stages, {'started': 2, 'playing': 1})
            self.assertEqual(rows[0], ('import nn_a', 2, 2))   # blocks two games first
            self.assertEqual(rows[1], ('import nn_b', 0, 2))   # called by two, blocks none first (one plays)


if __name__ == '__main__':
    unittest.main()
