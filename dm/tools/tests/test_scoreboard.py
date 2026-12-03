"""scoreboard.py: one row per session log from the host's timing, power tick, translation detail and memory lines (made-up lines in the host's forms)."""
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import scoreboard as sb  # noqa: E402

LOG = '''[dm] build: commit b108eb48944c, shader chain d3bd483e954f, profile 0400486024DEC000
[dm] [nvn] timing up to frame 600: frame time p50 16.67 / p95 18.10 / max 40.00 ms (600 frames); GPU p50 10.50 / p95 12.00 / max 20.00 ms (600 frames); translation layer recording p50 4.00 / p95 6.00 / max 9.00 ms (600 frames);
[dm] [nvn] power tick at 10.0 s, frame 600: CPU energy 1.20 W; CPU 180% (100 = one core), 70% of it on performance cores; performance cores 4.40 GHz, efficiency cores 2.00 GHz; 59.9 fps; GPU about 600.0 ms/s summed over command buffers, about 590.0 ms/s as the union of the frames' spans (both approximate)
[dm] [nvn] timing up to frame 1200: frame time p50 16.70 / p95 20.10 / max 50.00 ms (600 frames); GPU p50 11.50 / p95 13.00 / max 21.00 ms (600 frames); translation layer recording p50 5.00 / p95 7.00 / max 9.00 ms (600 frames);
[dm] [nvn] power tick at 20.0 s, frame 1200: CPU energy 1.00 W; CPU 150% (100 = one core), 60% of it on performance cores; performance cores 1.44 GHz, efficiency cores 1.80 GHz; 55.0 fps; GPU about 650.0 ms/s summed over command buffers, about 640.0 ms/s as the union of the frames' spans (both approximate)
[dm] [nvn] power tick at 30.0 s, frame 1800: CPU energy 0.90 W; CPU 150% (100 = one core), 60% of it on performance cores; performance cores 1.44 GHz, efficiency cores 1.80 GHz; 50.0 fps; GPU about 650.0 ms/s summed over command buffers, about 640.0 ms/s as the union of the frames' spans (both approximate)
[dm] [nvn] translation detail up to frame 1200: submit per frame 20.00 M cycles (0.40 cycles per instruction), CPU 4.500 ms of which kernel 0.100 ms, wall clock 5.000 ms; mean clock 3.30 GHz (cycles / CPU time); this thread's QoS 0x21
[dm] warning: footprint 4800 MB, 700 MB to the memory limit (os_proc_available_memory)
[dm] [heat] thermal state 2: the heat hold is on for 60 s of calm (x), but the host holds no frame rate in this game: nothing goes to 30 fps
[dm] [RED] stall: no present for 5.2 s while the game is in focus
'''


class Row(unittest.TestCase):
    def test_fields(self):
        r = sb.row(LOG)
        self.assertEqual(r['profile'], '0400486024DEC000')
        self.assertEqual((r['frame_p50'], r['frame_p95']), (16.69, 19.1))
        self.assertEqual((r['gpu_p50'], r['replay_p50']), (11.0, 4.5))
        self.assertEqual(r['replay_cpu_ms'], 4.5)
        self.assertEqual((r['cpu_w'], r['fps']), (1.0, 55.0))
        self.assertEqual(r['at_cap_share'], 1.0)   # both spans after the first tick ran at 1.44 GHz
        self.assertEqual((r['footprint_max_mb'], r['mem_warnings'], r['thermal_max'], r['stalls'], r['crashed']), (4800.0, 1, 2, 1, False))

    def test_empty_log(self):
        r = sb.row('')
        self.assertIsNone(r['fps']); self.assertEqual(r['windows'], 0)

    def test_table_has_a_row_per_log(self):
        t = sb.table([('a.txt', sb.row(LOG)), ('b.txt', sb.row(''))])
        self.assertEqual(len(t.splitlines()), 4)
        self.assertIn('| a.txt | 0400486024DEC000 | 55.0 |', t)


if __name__ == '__main__':
    unittest.main()
