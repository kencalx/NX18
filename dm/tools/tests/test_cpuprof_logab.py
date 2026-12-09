#!/usr/bin/env python3
"""Unit tests for dm/tools/cpuprof.py and dm/tools/log_ab.py."""
import sys
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1]
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import cpuprof  # noqa: E402
import log_ab  # noqa: E402


SAMPLE_TOC = """
Time Profiler
└── [calltree] Profile (schema: time-profile)

Details for dynamic tracks
Process
└── [calltree] Profile (schema: time-profile)

Process / Thread
└── [calltree] Profile (schema: time-profile)
"""

SAMPLE_LOG_BASE = """
[dm] [nvn] power tick at 10.0 s, frame 600: CPU energy 0.90 W; CPU 88% (100 = one core), 70% of it on performance cores; performance cores 3.50 GHz, efficiency cores 2.40 GHz; 60.0 fps; GPU about 400.0 ms/s summed over command buffers, about 420.0 ms/s as the union of the frames' spans (both approximate); acquiring thread demoted in 1 of 60 frames
[dm] [nvn] power up to frame 600: CPU energy 0.80 W, 13.3 mJ per frame (60.0 fps); CPU 90% (100 = one core), 50% of it on performance cores; wakeups 4500/s (out of platform idle 800); GPU 400.0 ms/s busy (the host's command buffers, overlaps merged); thermal 0; top yielders: none; tight runs ended, all threads: 1.5 ms of CPU in tight runs
[dm] [nvn] threads up to frame 600: same-core handoffs 100 (1.2 ms/s): 40 ended in a spin, 60 woken, 0 polls of 50 µs; spinning 0.80 ms/s (WFET); NVN queue event polls of 1 ms 12; encode thread wakes 200; queue finishes and sync waits blocked for the GPU 4; by core type, CPU on performance / efficiency cores (energy): acquiring (frame) thread 70 / 50 ms/s (60 mW), replay 60 / 60 ms/s (120 mW), encode 30 / 60 ms/s (50 mW), present 4 / 8 ms/s (3 mW)
[dm] [waits] up to frame 600, per frame: uniform copy waits by length <1 µs 1.00 / <2 2.00 / <5 3.00 / <10 0.50 / <50 0.20 / <500 0.10 / more 0.00 (slept 1.20; spin: WFET up to 4 µs)
[dm] [nvn] big copies up to frame 600: sparse gathers 10, 4.0 MB in 2.50 ms (0.0 MB streamed); streaming SVE off
"""

SAMPLE_LOG_HEAD = """
[dm] [nvn] power tick at 10.0 s, frame 600: CPU energy 0.72 W; CPU 78% (100 = one core), 65% of it on performance cores; performance cores 3.30 GHz, efficiency cores 2.20 GHz; 60.0 fps; GPU about 390.0 ms/s summed over command buffers, about 410.0 ms/s as the union of the frames' spans (both approximate); acquiring thread demoted in 0 of 60 frames
[dm] [nvn] power up to frame 600: CPU energy 0.65 W, 10.8 mJ per frame (60.0 fps); CPU 78% (100 = one core), 45% of it on performance cores; wakeups 3900/s (out of platform idle 650); GPU 395.0 ms/s busy (the host's command buffers, overlaps merged); thermal 0; top yielders: none; tight runs ended, all threads: 0.4 ms of CPU in tight runs
[dm] [nvn] threads up to frame 600: same-core handoffs 80 (0.9 ms/s): 50 ended in a spin, 30 woken, 0 polls of 50 µs; spinning 0.40 ms/s (WFET); NVN queue event polls of 1 ms 8; encode thread wakes 140; queue finishes and sync waits blocked for the GPU 2; by core type, CPU on performance / efficiency cores (energy): acquiring (frame) thread 65 / 45 ms/s (55 mW), replay 50 / 50 ms/s (95 mW), encode 20 / 50 ms/s (35 mW), present 4 / 7 ms/s (3 mW)
[dm] [waits] up to frame 600, per frame: uniform copy waits by length <1 µs 0.50 / <2 1.00 / <5 1.50 / <10 0.20 / <50 0.10 / <500 0.00 / more 0.00 (slept 0.40; spin: WFET up to 4 µs)
[dm] [nvn] big copies up to frame 600: sparse gathers 10, 4.0 MB in 1.60 ms (4.0 MB streamed); streaming SVE on
"""


class TestCpuProf(unittest.TestCase):
    def test_parse_toc_and_pick(self):
        inst, dyn = cpuprof.parse_toc(SAMPLE_TOC)
        self.assertIn('Time Profiler', inst)
        self.assertIn('Process', dyn)
        track, detail = cpuprof.pick_calltree(inst, dyn)
        self.assertEqual((track, detail), ('Time Profiler', 'Profile'))

    def test_parse_calltree_json_and_diff(self):
        base_j = {
            'columns': [
                {'title': 'Library Name', 'unit': ''},
                {'title': 'Weight', 'unit': 'ms'},
                {'title': 'Self Weight', 'unit': 'ms'},
                {'title': 'Symbol Names', 'unit': ''},
            ],
            'rows': [
                {'cells': ['dmhost', 120.0, 40.0, 'rec_exec']},
                {'cells': ['dmhost', 80.0, 20.0, 'nvn_hm_get']},
            ],
        }
        head_j = {
            'columns': base_j['columns'],
            'rows': [
                {'cells': ['dmhost', 90.0, 25.0, 'rec_exec']},
                {'cells': ['dmhost', 75.0, 12.0, 'nvn_hm_get']},
            ],
        }
        base = cpuprof.parse_calltree_json(base_j)
        head = cpuprof.parse_calltree_json(head_j)
        self.assertEqual(base['metric'], 'Weight')
        self.assertEqual(base['unit'], 'ms')
        rows = cpuprof.diff_summaries(base, head, top=10, sort_by='self')
        self.assertEqual(rows[0]['symbol'], 'rec_exec')
        self.assertAlmostEqual(rows[0]['delta'], -15.0)
        self.assertEqual(rows[1]['symbol'], 'nvn_hm_get')
        self.assertAlmostEqual(rows[1]['delta'], -8.0)

    def test_parse_calltree_markdown(self):
        md = (
            '| Library Name | Weight | Self Weight | Symbol Names |\n'
            '| --- | --- | --- | --- |\n'
            '| dmhost | 12.5 ms | 4.5 ms | rec_put |\n'
            '| dmhost | 500 us | 250 us | ubc_wait |\n'
        )
        res = cpuprof.parse_calltree_markdown(md)
        self.assertEqual(len(res['functions']), 2)
        self.assertAlmostEqual(res['functions'][0]['self'], 4.5)
        self.assertAlmostEqual(res['functions'][1]['self'], 0.25)


class TestLogAB(unittest.TestCase):
    def test_parse_and_compare(self):
        base = log_ab.parse_log(SAMPLE_LOG_BASE)
        head = log_ab.parse_log(SAMPLE_LOG_HEAD)
        self.assertAlmostEqual(base['metrics']['mj_per_frame']['median'], 13.3)
        self.assertAlmostEqual(head['metrics']['mj_per_frame']['median'], 10.8)
        self.assertAlmostEqual(base['metrics']['enc_wakes_s']['median'], 200.0)
        self.assertAlmostEqual(head['metrics']['enc_wakes_s']['median'], 140.0)
        self.assertAlmostEqual(base['metrics']['role_encode_ms_s']['median'], 90.0)
        self.assertAlmostEqual(head['metrics']['role_encode_ms_s']['median'], 70.0)
        self.assertAlmostEqual(base['metrics']['ubc_waits_f']['median'], 6.8)
        self.assertAlmostEqual(head['metrics']['ubc_slept_f']['median'], 0.4)
        self.assertAlmostEqual(head['metrics']['big_copy_ms']['median'], 1.6)
        self.assertEqual(base['metrics']['demoted_frames']['median'], 1.0)
        self.assertEqual(head['metrics']['demoted_frames']['median'], 0.0)

    def test_frame_filter(self):
        filtered = log_ab.parse_log(SAMPLE_LOG_BASE, min_frame=700)
        self.assertNotIn('mj_per_frame', filtered['metrics'])
        self.assertEqual(filtered['metrics']['demoted_frames']['median'], 0.0)


if __name__ == '__main__':
    unittest.main()
