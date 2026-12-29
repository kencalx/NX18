# dm/games/game.py's profile-key validation, on a synthetic profile: pso_gpu (the GPU architectures the app's offline pipeline archive is made for) takes, none and no others; the retired pso_mtl4 is tolerated (on silently, off with a warning, never an error),
# and a profile without the key generates its header unchanged; present_sharpen's levels, off without the key; present_trim's ticks, -1 (the host's default: 60 on iOS, off on the Mac) without the key; post_aa's values, off without the key; the game's upscaler shaders (the launcher's Game's upscaler) are the compute shaders its shader map found in an NDSR pack, under any name or container
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
GAME = REPO / 'dm/games/game.py'
ID = '0100000000F0F000'
TSV = ('title_id\t' + ID + '\nname\tTest\nprogram_id\t' + ID + '\nmodules\tmain\nromfs_marker\tromfs.img\n'   # what a header needs beside the keys under test
       'mem_reserve\t0x100000\nmem_alias\t0x100000\nmem_stack\t0x100000\napp_pool\t0x100000\n')


def header(rows):
    """game.py header of a synthetic profile with these extra rows: (exit code, its output)"""
    with tempfile.TemporaryDirectory() as d:
        Path(d, ID).mkdir()
        (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
        r = subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')],
                           env={**os.environ, 'DM_GAMES_DIR': d}, capture_output=True, text=True)
    return r.returncode, (r.stderr + r.stdout).strip()


class PsoGPU(unittest.TestCase):
    def test_valid_tokens(self):
        for rows in ('', 'pso_gpu\tg18p\n', 'pso_gpu\tapplegpu_g19p\n',   # without the key: the header is made as before, no message
                     'pso_gpu\tg18p g19p\n', 'pso_gpu\tg14s g15s g16s g17p\n', 'pso_mtl4\ton\npso_gpu\tg18p\n'):
            rc, out = header(rows)
            self.assertEqual((rc, out), (0, ''), rows)

    def test_rejected_tokens(self):
        for rows in ('pso_gpu\tnone\n',                     # none is not a value: absence of the key says no archive of its own
                     'pso_gpu\tg18p none\n', 'pso_gpu\tx g18p!\n', 'pso_gpu\tg14s g15s g16s g17p g18p\n',
                     'pso_gpu\tapplegpu_g19p,x\n'):
            rc, out = header(rows)
            self.assertNotEqual(rc, 0, rows)
            self.assertIn(': pso_gpu takes 1-4 whitespace-separated GPU architectures', out, rows)


class PsoMtl4(unittest.TestCase):   # retired: upstream profiles still carry it, and no value stops a build
    def test_tolerated(self):
        for value, warned in (('on', False), ('off', True), ('maybe', True)):
            with self.subTest(value=value), tempfile.TemporaryDirectory() as d:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + f'pso_mtl4\t{value}\n')
                r = subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual('pso_mtl4' in r.stderr and 'ignored' in r.stderr, warned, r.stderr)
                self.assertNotIn('PSO_MTL4', (Path(d, ID) / 'game.h').read_text())   # the host reads no such macro



def sharpen_macro(rows):
    """DM_GAME_PRESENT_SHARPEN of a synthetic profile's header with these extra rows"""
    with tempfile.TemporaryDirectory() as d:
        Path(d, ID).mkdir()
        (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
        subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
        return [l for l in (Path(d, ID) / 'game.h').read_text().splitlines() if 'PRESENT_SHARPEN' in l]


class PresentSharpen(unittest.TestCase):   # the present's Sharpening by default (settings.tsv DM_PRESENT_SHARPEN's levels 0 to 3)
    def test_levels_and_the_default(self):
        self.assertEqual(sharpen_macro(''), ['#define DM_GAME_PRESENT_SHARPEN 0'])   # without the key: off
        for i, v in enumerate(('off', 'low', 'medium', 'high')):
            self.assertEqual(sharpen_macro(f'present_sharpen\t{v}\n'), [f'#define DM_GAME_PRESENT_SHARPEN {i}'], v)

    def test_rejected_values(self):
        for v in ('2', 'Medium', 'max', ''):   # the settings row's numbers are not the key's words; an empty value is no level either
            rc, out = header(f'present_sharpen\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('present_sharpen must be off, low, medium or high', out, v)


class ViBufmax(unittest.TestCase):   # the display buffer tier's cap (hle_vi.c buf_max_cap): tiers 0 (720) to 3 (2160) per mode, -1 none; no lines without the key
    def macros(self, rows):
        with tempfile.TemporaryDirectory() as d:
            Path(d, ID).mkdir()
            (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
            subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
            return [l for l in (Path(d, ID) / 'game.h').read_text().splitlines() if 'VI_BUFMAX' in l]

    def test_modes_and_the_default(self):
        self.assertEqual(self.macros(''), [])   # without the key the header is unchanged: hle_vi.c's own -1
        self.assertEqual(self.macros('vi_bufmax\toff\n'), ['#define DM_GAME_VI_BUFMAX_HANDHELD -1', '#define DM_GAME_VI_BUFMAX_DOCKED -1'])
        self.assertEqual(self.macros('vi_bufmax\thandheld:720\n'), ['#define DM_GAME_VI_BUFMAX_HANDHELD 0', '#define DM_GAME_VI_BUFMAX_DOCKED -1'])
        self.assertEqual(self.macros('vi_bufmax\tdocked:1440 handheld:1080\n'), ['#define DM_GAME_VI_BUFMAX_HANDHELD 1', '#define DM_GAME_VI_BUFMAX_DOCKED 2'])

    def test_rejected_values(self):
        for v in ('720', 'handheld:1280', 'handheld:720 handheld:1080', 'tv:720', 'off handheld:720'):
            rc, out = header(f'vi_bufmax\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('vi_bufmax must be off', out, v)


class PresentUpscale(unittest.TestCase):   # the present's Upscaling by default (settings.tsv DM_PRESENT_UPSCALE's values; nvn_mtl.m fx_mode when the variable is unset)
    def test_values_and_the_default(self):
        for rows, want in (('', '"off"'), ('present_upscale\toff\n', '"off"'), ('present_upscale\tmetalfx\n', '"metalfx"')):
            rc, _ = header(rows); self.assertEqual(rc, 0, rows)
            with tempfile.TemporaryDirectory() as d:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
                self.assertIn(f'#define DM_GAME_PRESENT_UPSCALE {want}', (Path(d, ID) / 'game.h').read_text(), rows)
        for v in ('1', 'MetalFX', 'on'):
            rc, out = header(f'present_upscale\t{v}\n'); self.assertNotEqual(rc, 0, v); self.assertIn('present_upscale must be off or metalfx', out, v)


class PresentTrim(unittest.TestCase):   # DM_PRESENT_TRIM's K by default (nvn_mtl.m present_trim_k): display-link ticks in a row with two or more frames waiting before one is dropped
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'PRESENT_TRIM' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_PRESENT_TRIM -1'])   # without the key: the host's default (nvn_mtl.m present_trim_k: 60 on iOS, off on the Mac)
        for v in ('0', '30', '60', '600'):   # an explicit 0 is off on iOS too
            self.assertEqual(self.macro(f'present_trim\t{v}\n'), [f'#define DM_GAME_PRESENT_TRIM {v}'], v)

    def test_rejected_values(self):
        for v in ('1', '29', '601', '-60', '-1', '60.0', 'on', ''):   # -1 is the macro without the key, not a value   # under 30 ticks a run of frame-time jitter alone could trigger it and drop the frames DM_PRESENT_FIFO keeps
            rc, out = header(f'present_trim\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('present_trim must be 0 (off) or 30 to 600 display-link ticks', out, v)

    def test_profiles_that_set_it(self):   # a game that sets it was run with it on a device, and its note says what it measured: Ocarina of Time (iPhone 18 Pro Max, 30 fps, enqueue to display about 85 -> 53 ms)
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_PRESENT_TRIM 60'])
        on = []
        for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv')):
            keys = dict(l.split('\t', 1) for l in tsv.read_text(encoding='utf-8').splitlines() if '\t' in l and not l.startswith('#'))
            if 'present_trim' not in keys: continue   # an explicit 0 needs its note too: it turns the iOS default off for the game
            on.append(tsv.parent.name); note = tsv.parent / 'README.md'
            self.assertIn('present_trim', note.read_text(encoding='utf-8') if note.is_file() else '', f'{tsv.parent.name}: its README.md should give the device run behind present_trim')
        self.assertIn('0400486024DEC000', on)


class MovieRestart(unittest.TestCase):   # a VideoToolbox movie session iOS invalidated in the background restarted at the next key frame (hle_movie.c movie_vt_restart; DM_MOVIE_RESTART overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'MOVIE_RESTART' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_MOVIE_RESTART 0'])   # without the key: off, every other game as before
        self.assertEqual(self.macro('movie_restart\ton\n'), ['#define DM_GAME_MOVIE_RESTART 1'])
        self.assertEqual(self.macro('movie_restart\toff\n'), ['#define DM_GAME_MOVIE_RESTART 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'movie_restart\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('movie_restart must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time (X1.0), and any game that sets it names it in its note
        on = [tsv.parent for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['movie_restart', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertIn('0400486024DEC000', [d.name for d in on])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_MOVIE_RESTART 1'])
        for d in on: self.assertIn('movie_restart', (d / 'README.md').read_text(encoding='utf-8') if (d / 'README.md').is_file() else '', d.name)


class FpsHoldBackoff(unittest.TestCase):   # the waits after a held probe's short run at hold 1 (nvn_fstep.h FSTEP_BURST_N; DM_FPS_HOLD_BACKOFF overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'FPS_HOLD_BACKOFF' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_FPS_HOLD_BACKOFF 0'])   # without the key: doubling, every other game as before
        self.assertEqual(self.macro('fps_hold_backoff\tburst\n'), ['#define DM_GAME_FPS_HOLD_BACKOFF 1'])
        self.assertEqual(self.macro('fps_hold_backoff\tdouble\n'), ['#define DM_GAME_FPS_HOLD_BACKOFF 0'])
        for v in ('on', '1', 'Burst', ''):
            rc, out = header(f'fps_hold_backoff\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('fps_hold_backoff must be double or burst', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone (X1.0), named in its note
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['fps_hold_backoff', 'burst'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_FPS_HOLD_BACKOFF 1'])
        self.assertIn('fps_hold_backoff', (REPO / 'dm/games/0400486024DEC000/README.md').read_text(encoding='utf-8'))


class FpsResume(unittest.TestCase):   # the frame across a stay in the background on time and owing nothing (nvn_fstep.h nvn_fstep.away; DM_FPS_RESUME overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'FPS_RESUME' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_FPS_RESUME 0'])   # without the key: off, every other game as before
        self.assertEqual(self.macro('fps_resume\ton\n'), ['#define DM_GAME_FPS_RESUME 1'])
        self.assertEqual(self.macro('fps_resume\toff\n'), ['#define DM_GAME_FPS_RESUME 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'fps_resume\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('fps_resume must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone (X1.0), named in its note
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['fps_resume', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_FPS_RESUME 1'])
        self.assertIn('fps_resume', (REPO / 'dm/games/0400486024DEC000/README.md').read_text(encoding='utf-8'))


class Fps40(unittest.TestCase):   # the game is checked at 40 fps: the heat ladder's 40 fps rung and DM_FPS_40 (hle_nvn.c fps40_ok; heat-ladder.md D12)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'FPS_40' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_FPS_40 0'])
        self.assertEqual(self.macro('fps_40\ton\n'), ['#define DM_GAME_FPS_40 1'])
        for v in ('1', 'yes', ''):
            rc, out = header(f'fps_40\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('fps_40 must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone: its frame-ratio stub counts ticks of 1/120 s (FRAME_STEP_120)
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['fps_40', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertIn('FRAME_STEP_120', (REPO / 'dm/games/0400486024DEC000/patches.py').read_text(encoding='utf-8'))


class ReplayRt(unittest.TestCase):   # the NVN queue replay and encode threads' time-constraint policy (nvn_rt.h, hle_nvn.c nvn_rtw_tick; DM_REPLAY_RT overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'REPLAY_RT' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_REPLAY_RT 0'])   # without the key: off, every other game as before
        self.assertEqual(self.macro('replay_rt\ton\n'), ['#define DM_GAME_REPLAY_RT 1'])
        self.assertEqual(self.macro('replay_rt\toff\n'), ['#define DM_GAME_REPLAY_RT 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'replay_rt\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('replay_rt must be on or off', out, v)

    def test_profiles_that_set_it(self):   # all 11 Switch 2 flagship profiles set replay_rt on, each naming the key in its note; Persona 4 Golden keeps the default
        want = [
            '040015100B514001', '0400380020056000', '040041E0212AE000', '0400486024DEC000',
            '040074A01BF12000', '040077201BE50000', '04007EF00011E001', '04007EF01F8AE000',
            '0400C3F00006E000', '0400E88025B1A000', '0400F2C0115B6001',
        ]
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['replay_rt', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, want)
        for gid in want:
            self.assertEqual(self.macro('', gid), ['#define DM_GAME_REPLAY_RT 1'], gid)
            self.assertIn('replay_rt', (REPO / 'dm/games' / gid / 'README.md').read_text(encoding='utf-8'), gid)
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_REPLAY_RT 0'])


class FrameWg(unittest.TestCase):   # the frame deadline told through a work interval (frame_wg.c, hle_nvn.c frame_wg_on; DM_FRAME_WG overrides): a test arm, off for every game
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'FRAME_WG' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_FRAME_WG 0'])
        self.assertEqual(self.macro('frame_wg\ton\n'), ['#define DM_GAME_FRAME_WG 1'])
        self.assertEqual(self.macro('frame_wg\toff\n'), ['#define DM_GAME_FRAME_WG 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'frame_wg\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('frame_wg must be on or off', out, v)

    def test_profiles_setting_it(self):   # all 11 Switch 2 flagship profiles set frame_wg on after the iPhone 18 Pro Max A/B; Persona 4 Golden leaves it off
        want = [
            '040015100B514001', '0400380020056000', '040041E0212AE000', '0400486024DEC000',
            '040074A01BF12000', '040077201BE50000', '04007EF00011E001', '04007EF01F8AE000',
            '0400C3F00006E000', '0400E88025B1A000', '0400F2C0115B6001',
        ]
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[0] == 'frame_wg' for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, want)
        for gid in want:
            self.assertEqual(self.macro('', gid), ['#define DM_GAME_FRAME_WG 1'], gid)
            note = (REPO / 'dm/games' / gid / 'README.md').read_text(encoding='utf-8')
            self.assertIn('DM_FRAME_WG', note, gid)
            self.assertIn('frame_wg', note, gid)
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_FRAME_WG 0'])


class ReplaySpares(unittest.TestCase):   # 32 spare command copies and 64 spare pool tables (nvn_queue.inc nvn_replay_spares; DM_REPLAY_SPARES overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'REPLAY_SPARES' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_REPLAY_SPARES 0'])   # without the key: 4 and 16, every other game as before
        self.assertEqual(self.macro('replay_spares\ton\n'), ['#define DM_GAME_REPLAY_SPARES 1'])
        self.assertEqual(self.macro('replay_spares\toff\n'), ['#define DM_GAME_REPLAY_SPARES 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'replay_spares\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('replay_spares must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time (X1.0) alone, and it names the key in its note; Persona 4 Golden keeps the default
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['replay_spares', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_REPLAY_SPARES 1'])
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_REPLAY_SPARES 0'])
        self.assertIn('replay_spares', (REPO / 'dm/games/0400486024DEC000/README.md').read_text(encoding='utf-8'))


class DepthLazy(unittest.TestCase):   # large depth textures made placement sparse, tiles mapped where the GPU writes (nvn_mtl.m lz_make; DM_NVN_DEPTH_LAZY overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'DEPTH_LAZY' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_DEPTH_LAZY 0'])
        self.assertEqual(self.macro('depth_lazy\ton\n'), ['#define DM_GAME_DEPTH_LAZY 1'])
        self.assertEqual(self.macro('depth_lazy\toff\n'), ['#define DM_GAME_DEPTH_LAZY 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'depth_lazy\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('depth_lazy must be on or off', out, v)

    def test_no_profile_sets_it_yet(self):   # off for every game until a device A/B decides (Ocarina of Time first)
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:1] == ['depth_lazy'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, [])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_DEPTH_LAZY 0'])


class DepthZeroCopy(unittest.TestCase):   # new single-sample Depth16 / Depth32F textures zeroed by copies, not a clear pass (nvn_mtl.m tex_zero_fill; DM_DEPTH_ZERO_COPY overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'DEPTH_ZERO_COPY' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_DEPTH_ZERO_COPY 0'])   # without the key: the clear pass, every other game as before
        self.assertEqual(self.macro('depth_zero_copy\ton\n'), ['#define DM_GAME_DEPTH_ZERO_COPY 1'])
        self.assertEqual(self.macro('depth_zero_copy\toff\n'), ['#define DM_GAME_DEPTH_ZERO_COPY 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'depth_zero_copy\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('depth_zero_copy must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone while X1.0 is frozen, and it names the key in its note; Luigi's Mansion 3 and Persona 4 Golden keep the default
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['depth_zero_copy', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_DEPTH_ZERO_COPY 1'])
        self.assertEqual(self.macro('', '0100DCA0064A6000'), ['#define DM_GAME_DEPTH_ZERO_COPY 0'])
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_DEPTH_ZERO_COPY 0'])
        self.assertIn('depth_zero_copy', (REPO / 'dm/games/0400486024DEC000/README.md').read_text(encoding='utf-8'))


class PoolIds8k(unittest.TestCase):   # a pool table's lists of IDs to take again hold 8,192 instead of 1,024 (nvn_mtl.m pool_ids_max; DM_POOL_IDS_8K overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'POOL_IDS_8K' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_POOL_IDS_8K 0'])   # without the key: 1,024, every other game as before
        self.assertEqual(self.macro('pool_ids_8k\ton\n'), ['#define DM_GAME_POOL_IDS_8K 1'])
        self.assertEqual(self.macro('pool_ids_8k\toff\n'), ['#define DM_GAME_POOL_IDS_8K 0'])
        for v in ('1', 'yes', 'On', '8192', ''):
            rc, out = header(f'pool_ids_8k\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('pool_ids_8k must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone while X1.0 is frozen, and it names the key in its note; Luigi's Mansion 3 and Persona 4 Golden keep the default
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['pool_ids_8k', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['0400486024DEC000'])
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_POOL_IDS_8K 1'])
        self.assertEqual(self.macro('', '0100DCA0064A6000'), ['#define DM_GAME_POOL_IDS_8K 0'])
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_POOL_IDS_8K 0'])
        self.assertIn('pool_ids_8k', (REPO / 'dm/games/0400486024DEC000/README.md').read_text(encoding='utf-8'))


class GhostTable(unittest.TestCase):   # the finalized-texture table's size (nvn_mtl.m ghost_cap; DM_NVN_GHOST overrides)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'GHOST_TABLE' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_GHOST_TABLE 512'])   # without the key: 512, every other game as before
        for v in ('64', '4096', '8192', '1000'):
            self.assertEqual(self.macro(f'ghost_table\t{v}\n'), [f'#define DM_GAME_GHOST_TABLE {v}'], v)
        for v in ('63', '8193', '0', '-1', 'on', '4k', ''):
            rc, out = header(f'ghost_table\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('ghost_table must be a number of textures from 64 to 8192', out, v)

    def test_profiles_that_set_it(self):   # Professor Layton and Ocarina of Time, each naming the key in its note; Persona 4 Golden keeps the default
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[0] == 'ghost_table' for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, ['01007E301AA90000', '0400486024DEC000'])
        for gid in on:
            self.assertEqual(self.macro('', gid), ['#define DM_GAME_GHOST_TABLE 4096'], gid)
            self.assertIn('ghost_table', (REPO / 'dm/games' / gid / 'README.md').read_text(encoding='utf-8'), gid)
        self.assertEqual(self.macro('', '010062B01525C000'), ['#define DM_GAME_GHOST_TABLE 512'])


class UploadSlots(unittest.TestCase):   # upload batch slots in rotation (nvn_mtl.m up_slots_pick; DM_NVN_UP_SLOTS overrides; adapted from MacNativeGames 6ecb27c1)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'UPLOAD_SLOTS' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_UPLOAD_SLOTS 3'])   # without the key: 3, every other game as before
        for v in ('3', '5', '8', '16'):
            self.assertEqual(self.macro(f'upload_slots\t{v}\n'), [f'#define DM_GAME_UPLOAD_SLOTS {v}'], v)
        for v in ('2', '17', '0', '-1', 'on', '8x', ''):
            rc, out = header(f'upload_slots\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('upload_slots must be a number of slots from 3 to 16', out, v)

    def test_profiles_that_set_it(self):   # Breath of the Wild (S1 and S2) plus the 9 other Switch 2 profiles with upload_slots 8, each naming the key in its README; Tears of the Kingdom S1 and Wonder S2 keep 3
        want = [
            '01007EF00011E000',
            '0400380020056000', '040041E0212AE000', '0400486024DEC000', '040074A01BF12000',
            '040077201BE50000', '04007EF00011E001', '04007EF01F8AE000', '0400C3F00006E000',
            '0400E88025B1A000', '0400F2C0115B6001',
        ]
        on = [tsv.parent.name for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[0] == 'upload_slots' for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual(on, want)
        for gid in want:
            expected = 16 if gid == '0400486024DEC000' else 8
            self.assertEqual(self.macro('', gid), [f'#define DM_GAME_UPLOAD_SLOTS {expected}'], gid)
            self.assertIn('upload_slots', (REPO / 'dm/games' / gid / 'README.md').read_text(encoding='utf-8'), gid)
        self.assertEqual(self.macro('', '0100F2C0115B6000'), ['#define DM_GAME_UPLOAD_SLOTS 3'])
        self.assertEqual(self.macro('', '040015100B514001'), ['#define DM_GAME_UPLOAD_SLOTS 3'])


class PostAA(unittest.TestCase):   # the present's edge smoothing by default (settings.tsv DM_POST_AA's values, nvn_upscale_pick.h aa_parse)
    def macro(self, rows):
        with tempfile.TemporaryDirectory() as d:
            Path(d, ID).mkdir()
            (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
            subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
            return [l for l in (Path(d, ID) / 'game.h').read_text().splitlines() if 'POST_AA' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_POST_AA "off"'])   # without the key: off
        for v in ('off', 'edge', 'edge-sharp'):
            self.assertEqual(self.macro(f'post_aa\t{v}\n'), [f'#define DM_GAME_POST_AA "{v}"'], v)

    def test_rejected_values(self):
        for v in ('ab', 'on', 'Edge', '1', ''):   # ab is a measurement switch, never a profile's default; an empty value is no choice either
            rc, out = header(f'post_aa\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('post_aa must be off, edge or edge-sharp', out, v)

    def test_no_profile_turns_it_on(self):   # HUD and text are smoothed with the scene until a game has a hook before its HUD: a default waits for a device A/B and captures
        for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv')):
            keys = dict(l.split('\t', 1) for l in tsv.read_text(encoding='utf-8').splitlines() if '\t' in l and not l.startswith('#'))
            self.assertEqual(keys.get('post_aa', 'off').strip(), 'off', tsv.parent.name)


MAP = ('# kind: evidence  Test shaders\n# column 5 records where each key first appears\npackage\tindex\tstage\tdm_ctl_sha16\tsource\n'
       'cs_other.bin\t1\tcompute\tc56db3d5a0f1b5af\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.release.sarc.zs/agl_ndsr.pck#NDSR@0x124900\n'
       'cs_other.bin\t2\tcompute\t7629d857a0a93833\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.debug.sarc.zs/agl_ndsr.pck#NDSR@0xeb4c0\n'
       'cs_other.bin\t3\tcompute\t7629d857a0a93833\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.release.sarc.zs/agl_ndsr.pck#NDSR@0x124a00\n'   # a key twice: once
       'ps_other.bin\t4\tpixel\t0e423e497f1e3355\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.release.sarc.zs/agl_ndsr.pck#NDSR@0x1247d8\n'   # the pack's draw shaders: not the upscaler
       'cs_other.bin\t5\tcompute\t0123456789abcdef\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.release.sarc.zs/agl_common.sharcb#BAHS@0x40\n'
       'cs_other.bin\t6\tcompute\tfa3033d05c0a41d6\t/Lib/agl/agl_resource.Nin_Ounce_NVN2.release.sarc.zs/agl_ndsr_vr_light.pck#NDSR@0x84910\n'   # Ocarina of Time's sibling packs
       'cs_other.bin\t7\tcompute\t805f2de96bd6d78d\t/Bin/Nvn2-upper_left.ndsr#NDSR@0xc4500\n'   # the pack under another engine's name (Kirby Air Riders)
       'cs_other.bin\t8\tcompute\tddc729bcdb4c8df9\t/data.zip/66e36a907a6b7251#NDSR@0x12da#NDSR@0xec640\n'   # nested in another container (Star Fox)
       'cs_other.bin\t9\tcompute\tc2fc2ddd604c25e7\t/Movie/Ndve/Ndve-Nvn2-vid_seq5.dat.zs#NDSR@0x1000\n'   # the pack inside nn::ndve's movie file
       'cs_other.bin\t10\tcompute\tba079f68ae288dba\t/Movie/Ndve/Ndve-Nvn2-vid_seq5.dat.zs#NDVE@0x1423e8\n')   # that file's own movie network: not the pack's


def macros(shader_map):
    """The upscaler macros of a synthetic profile's header, with this shader map (None: none)"""
    with tempfile.TemporaryDirectory() as d:
        Path(d, ID).mkdir()
        (Path(d, ID) / 'game.tsv').write_text(TSV)
        if shader_map is not None: (Path(d, ID) / 'shader_map.tsv').write_text(shader_map)
        subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
        return [l for l in (Path(d, ID) / 'game.h').read_text().splitlines() if 'UPSCALER' in l]


class UpscalerKeys(unittest.TestCase):
    def test_from_shader_map(self):
        none = ['#define DM_GAME_UPSCALER_KEYS ""', '#define DM_GAME_UPSCALER_N 0']   # the launcher hides the setting
        self.assertEqual(macros(None), none)
        self.assertEqual(macros(MAP.split('cs_other.bin')[0]), none)
        self.assertEqual(macros(MAP), ['#define DM_GAME_UPSCALER_KEYS "7629d857a0a93833,805f2de96bd6d78d,c2fc2ddd604c25e7,c56db3d5a0f1b5af,ddc729bcdb4c8df9,fa3033d05c0a41d6"', '#define DM_GAME_UPSCALER_N 6'])




class BuildModules(unittest.TestCase):
    """Versions of a game with different modules (Mario Kart World: the base game has main subsdk0 sdk, 1.8.0 main subsdk0 subsdk1 sdk): each build row's own modules, in the load order
    of modules, go into the header for the host (main.c profile_modules picks the row of main's build), `game.py modules` gives the same list for a folder of rewritten modules, and a
    module a row names that modules does not list stays unloaded (Hades' subsdk0 and subsdk1)"""
    ROWS = ('modules\tmain subsdk0 subsdk1 sdk\n'
            'build\tv0\t1.0.0\tmain=' + 'a' * 32 + '\tsubsdk0=' + 'b' * 32 + '\tsdk=' + 'c' * 32 + '\n'
            'build\tv917504\t1.8.0\tmain=' + 'd' * 32 + '\tsubsdk1=' + 'e' * 32 + '\tsubsdk0=' + 'f' * 32 + '\tsdk=' + '1' * 32 + '\n')

    def run_game(self, rows, *args):
        with tempfile.TemporaryDirectory() as d:
            Path(d, ID).mkdir()
            (Path(d, ID) / 'game.tsv').write_text(TSV.replace('modules\tmain\n', '') + rows)
            args = [a.replace('{d}', d) for a in args]
            mods = Path(d, 'patched'); mods.mkdir()
            (mods / 'main.fixups.tsv').write_text('# PATCH_OFF\t0x1000\n# BUILD_ID\t' + 'd' * 32 + '\n')
            r = subprocess.run([sys.executable, str(GAME), *args], env={**os.environ, 'DM_GAMES_DIR': d}, capture_output=True, text=True)
            text = Path(d, 'game.h').read_text() if Path(d, 'game.h').exists() else ''
        return r, text

    def test_header_rows(self):
        r, text = self.run_game(self.ROWS, 'header', ID, '{d}/game.h')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('#define DM_GAME_MODULES {"main", "subsdk0", "subsdk1", "sdk"}', text)
        self.assertIn('#define DM_GAME_BUILD_MODULES {"' + 'a' * 32 + '", "main subsdk0 sdk"}, {"' + 'd' * 32 + '", "main subsdk0 subsdk1 sdk"}', text)

    def test_modules_of_a_rewritten_folder(self):
        r, _ = self.run_game(self.ROWS, 'modules', ID, '{d}/patched')
        self.assertEqual((r.returncode, r.stdout.strip()), (0, 'main subsdk0 subsdk1 sdk'), r.stderr)   # main's build is 1.8.0's
        r, _ = self.run_game(self.ROWS.replace('d' * 32, '2' * 32), 'modules', ID, '{d}/patched')
        self.assertEqual((r.returncode, r.stdout.strip()), (0, 'main subsdk0 subsdk1 sdk'), r.stderr)   # no row for its build: the profile's modules

    def test_modules_in_a_folder(self):
        sys.path.insert(0, str(REPO / 'dm/games'))
        import game
        with tempfile.TemporaryDirectory() as d:
            Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV.replace('modules\tmain\n', '') + self.ROWS)
            g = game.Game(Path(d, ID))
            for name in ('main', 'sdk', 'subsdk0'): Path(d, name).write_bytes(b'')
            self.assertEqual(g.modules_in(d), ['main', 'subsdk0', 'sdk'])
            self.assertEqual(g.build_modules()['a' * 32], ['main', 'subsdk0', 'sdk'])

    def test_unlisted_module_not_loaded(self):
        r, text = self.run_game(self.ROWS.replace('subsdk1=', 'subsdk2='), 'header', ID, '{d}/game.h')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('{"' + 'd' * 32 + '", "main subsdk0 sdk"}', text)


class YieldStorm(unittest.TestCase):   # what the host does with a yield storm (hle_thread.c ystorm_note; DM_YIELD_STORM overrides): count (the default) or sleep
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}   # a profile of the repository
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'YIELD_STORM' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_YIELD_STORM 0'])   # without the key: count, which changes nothing
        self.assertEqual(self.macro('yield_storm\tcount\n'), ['#define DM_GAME_YIELD_STORM 0'])
        self.assertEqual(self.macro('yield_storm\tsleep\n'), ['#define DM_GAME_YIELD_STORM 1'])
        for v in ('on', '1', 'off', 'Sleep', ''):   # DM_YIELD_STORM's 1 and 0 are not the key's words
            rc, out = header(f'yield_storm\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('yield_storm must be count or sleep', out, v)

    def test_profiles_that_sleep(self):   # Ocarina of Time sleeps (test 3's battery runs on an iPhone 18 Pro Max); a game that sleeps names the key in its note, with the device run behind it
        self.assertEqual(self.macro('', '0400486024DEC000'), ['#define DM_GAME_YIELD_STORM 1'])
        for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv')):
            if not any(l.split('\t')[:2] == ['yield_storm', 'sleep'] for l in tsv.read_text(encoding='utf-8').splitlines()): continue
            note = tsv.parent / 'README.md'
            self.assertIn('yield_storm', note.read_text(encoding='utf-8') if note.is_file() else '', tsv.parent.name)


def profile_macros(rows, word):
    """The lines of a synthetic profile's header that name word, with these extra rows"""
    with tempfile.TemporaryDirectory() as d:
        Path(d, ID).mkdir()
        (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
        subprocess.run([sys.executable, str(GAME), 'header', ID, str(Path(d, ID) / 'game.h')], env={**os.environ, 'DM_GAMES_DIR': d}, check=True, capture_output=True)
        return [l for l in (Path(d, ID) / 'game.h').read_text().splitlines() if word in l]


class UpscalerBilinear(unittest.TestCase):   # the game's upscaler, where MetalFX would draw it, as a bilinear stretch (nvn_mtl.m up_bil_on; DM_NVN_UP_BILINEAR overrides)
    def test_values_and_the_default(self):
        self.assertEqual(profile_macros('', 'UP_BILINEAR'), ['#define DM_GAME_UP_BILINEAR 0'])   # without the key: MetalFX
        self.assertEqual(profile_macros('upscaler_bilinear\ton\n', 'UP_BILINEAR'), ['#define DM_GAME_UP_BILINEAR 1'])
        self.assertEqual(profile_macros('upscaler_bilinear\toff\n', 'UP_BILINEAR'), ['#define DM_GAME_UP_BILINEAR 0'])

    def test_rejected_values(self):
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'upscaler_bilinear\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('upscaler_bilinear must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Donkey Kong Bananza alone, and its Quality preset turns it off
        on = [t.parent.name for t in sorted((REPO / 'dm/games').glob('*/game.tsv')) if 'upscaler_bilinear\ton' in t.read_text(encoding='utf-8').splitlines()]
        self.assertEqual(on, ['040074A01BF12000'])
        self.assertIn('preset\tquality\tDM_NVN_UP_BILINEAR=0', (REPO / 'dm/games/040074A01BF12000/game.tsv').read_text(encoding='utf-8').splitlines())


class UpscalerRcas(unittest.TestCase):   # the game's upscaler, where MetalFX would draw it, as a bilinear + FSR1 RCAS sharpen pass (nvn_mtl.m up_rcas_on; DM_NVN_UP_RCAS overrides)
    def test_values_and_the_default(self):
        self.assertEqual(profile_macros('', 'UP_RCAS'), ['#define DM_GAME_UP_RCAS 0'])   # without the key: off
        self.assertEqual(profile_macros('upscaler_rcas\ton\n', 'UP_RCAS'), ['#define DM_GAME_UP_RCAS 1'])
        self.assertEqual(profile_macros('upscaler_rcas\toff\n', 'UP_RCAS'), ['#define DM_GAME_UP_RCAS 0'])

    def test_rejected_values(self):
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'upscaler_rcas\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('upscaler_rcas must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time, Mario Kart World, and Star Fox set upscaler_rcas on, and their Quality preset turns it off
        want = ['0400486024DEC000', '0400C3F00006E000', '0400E88025B1A000']
        on = [t.parent.name for t in sorted((REPO / 'dm/games').glob('*/game.tsv')) if 'upscaler_rcas\ton' in t.read_text(encoding='utf-8').splitlines()]
        self.assertEqual(on, want)
        for gid in want:
            self.assertIn('preset\tquality\tDM_NVN_UP_RCAS=0', (REPO / 'dm/games' / gid / 'game.tsv').read_text(encoding='utf-8').splitlines(), gid)
            self.assertIn('upscaler_rcas', (REPO / 'dm/games' / gid / 'README.md').read_text(encoding='utf-8'), gid)


class PassAlternate(unittest.TestCase):   # passes drawn every other frame by shape (nvn_pass_alt.h): <W>x<H>:<colour>/<depth> as before, and cube:<colour>, joined by commas
    def test_values_and_the_default(self):
        self.assertEqual(profile_macros('', 'PASS_ALT'), ['#define DM_GAME_PASS_ALT_N 0', '#define DM_GAME_PASS_ALT_SHAPES {{0}}'])   # without the key: none
        self.assertEqual(profile_macros('pass_alternate\toff\n', 'PASS_ALT'), ['#define DM_GAME_PASS_ALT_N 0', '#define DM_GAME_PASS_ALT_SHAPES {{0}}'])
        self.assertEqual(profile_macros('pass_alternate\t128x128:92/252\n', 'PASS_ALT'), ['#define DM_GAME_PASS_ALT_N 1', '#define DM_GAME_PASS_ALT_SHAPES {{128, 128, 92, 252, 0}}'])   # the one-shape spelling as before
        self.assertEqual(profile_macros('pass_alternate\t128x128:92/252,cube:92\n', 'PASS_ALT'), ['#define DM_GAME_PASS_ALT_N 2', '#define DM_GAME_PASS_ALT_SHAPES {{128, 128, 92, 252, 0}, {0, 0, 92, 0, 1}}'])
        self.assertEqual(profile_macros('pass_alternate\tcube:115\n', 'PASS_ALT'), ['#define DM_GAME_PASS_ALT_N 1', '#define DM_GAME_PASS_ALT_SHAPES {{0, 0, 115, 0, 1}}'])

    def test_rejected_values(self):
        for v in ('on', '128x128:92', '128x128:92/0', '0x128:92/252', 'cube', 'cube:0', 'cube:92/252', '128x128:92/252,', '128x128:92/252 cube:92', 'cube:92,cube:92',
                  'cube:1,cube:2,cube:3,cube:4,cube:5', ''):
            rc, out = header(f'pass_alternate\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('pass_alternate', out, v)

    def test_profiles_that_set_it(self):   # Donkey Kong Bananza alone: its 128x128 view and its RG11B10Float cubes, both off in its Quality preset
        on = {t.parent.name: l.split('\t')[1] for t in sorted((REPO / 'dm/games').glob('*/game.tsv')) for l in t.read_text(encoding='utf-8').splitlines() if l.startswith('pass_alternate\t')}
        self.assertEqual(on, {'040074A01BF12000': '128x128:92/252,cube:92', '0400486024DEC000': 'cube:92', '0100F2C0115B6000': 'cube:92'})
        rows = (REPO / 'dm/games/040074A01BF12000/game.tsv').read_text(encoding='utf-8').splitlines()
        for sw in ('DM_NVN_PASS_ALT', 'DM_NVN_CUBE_ALT'): self.assertIn(f'preset\tquality\t{sw}=0', rows)



class PassAlternateSites(unittest.TestCase):   # passes drawn every other frame by the game's call site (hle_nvn.c nvn_pass_site_alt; off unless DM_NVN_PASS_ALT_LR=1): <main build ID>:<offsets>
    B = '0123456789abcdef0123456789abcdef'
    BUILD = f'build\tv0\t1.0.0\tmain={B}\n'   # the build the offsets are of: a build row's main

    def test_values_and_the_default(self):
        none = ['#define DM_GAME_ALT_SITE_N 0', '#define DM_GAME_ALT_SITE_BUILD ""', '#define DM_GAME_ALT_SITES {0}']
        self.assertEqual(profile_macros('', 'ALT_SITE'), none)   # without the key: none
        self.assertEqual(profile_macros('pass_alternate_sites\toff\n', 'ALT_SITE'), none)
        self.assertEqual(profile_macros(self.BUILD + f'pass_alternate_sites\t{self.B}:0x24a9e4\n', 'ALT_SITE'),
                         ['#define DM_GAME_ALT_SITE_N 1', f'#define DM_GAME_ALT_SITE_BUILD "{self.B}"', '#define DM_GAME_ALT_SITES {0x24a9e4}'])
        self.assertEqual(profile_macros(self.BUILD + f'pass_alternate_sites\t{self.B}:0x24a9e4,0x2611f0\n', 'ALT_SITE')[2], '#define DM_GAME_ALT_SITES {0x24a9e4, 0x2611f0}')
        most = ','.join(hex(4 * (i + 1)) for i in range(32))   # 32 sites, the most (Ocarina of Time names 25)
        self.assertEqual(profile_macros(self.BUILD + f'pass_alternate_sites\t{self.B}:{most}\n', 'ALT_SITE')[0], '#define DM_GAME_ALT_SITE_N 32')
        self.assertEqual(profile_macros('pass_alternate\tcube:92\n', 'PASS_ALT_N'), ['#define DM_GAME_PASS_ALT_N 1'])   # the shapes as before beside it

    def test_rejected_values(self):
        B = self.B
        for v in ('on', '0x24a9e4', f'{B}', f'{B}:', f'{B}:24a9e4', f'{B}:0x24a9e5', f'{B}:0x0', f'{B}:0x24a9e4,', f'{B}:0x24a9e4,0x24a9e4', f'{B[:-1]}:0x24a9e4', f'{B.upper()}:0x24a9e4',
                  f'{B}:0x24a9e4 0x2611f0', f'{B}:' + ','.join(hex(4 * (i + 1)) for i in range(33)), f'{"f" * 32}:0x24a9e4', ''):   # the next to last: no build row has that main
            rc, out = header(self.BUILD + f'pass_alternate_sites\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('pass_alternate_sites', out, v)

    def test_profiles_that_set_it(self):   # Ocarina of Time alone, on its v131072 main; no preset turns DM_NVN_PASS_ALT_LR on yet in any profile
        on = {t.parent.name: l.split('\t')[1] for t in sorted((REPO / 'dm/games').glob('*/game.tsv')) for l in t.read_text(encoding='utf-8').splitlines() if l.startswith('pass_alternate_sites\t')}
        self.assertEqual(list(on), ['0400486024DEC000'])
        main, sites = on['0400486024DEC000'].split(':')
        self.assertEqual(main, 'e0f3ccfaf50065ae4ea01eb5aeb13b1a')
        self.assertEqual(len(sites.split(',')), 22)   # bloom 9, depth of field 7, skin blur 1, SSAO 5 (the callers' return addresses, game.tsv; the Mac check of 2026-11-29 dropped three)
        for dropped in ('0x260fe0', '0x26d0dc', '0x64c644'):   # the depth of field's composite into the frame's picture, and two passes into targets other passes draw first each frame
            self.assertNotIn(dropped, sites.split(','))
        for t in (REPO / 'dm/games').glob('*/game.tsv'):
            rows = t.read_text(encoding='utf-8').splitlines()
            self.assertFalse([r for r in rows if r.startswith('preset\t') and 'DM_NVN_PASS_ALT_LR' in r], f'{t.parent.name}: off in every preset until the owner chooses')

class PassLrSkip(unittest.TestCase):   # the bind wrappers a pass's call site is named past (hle_nvn.c site_pick, DM_NVN_PASS_LR): <main build ID>:<start>-<end>,...
    B = '0123456789abcdef0123456789abcdef'
    BUILD = f'build\tv0\t1.0.0\tmain={B}\n'

    def test_values_and_the_default(self):
        none = ['#define DM_GAME_LR_SKIP_N 0', '#define DM_GAME_LR_SKIP_BUILD ""', '#define DM_GAME_LR_SKIP {0}']
        self.assertEqual(profile_macros('', 'LR_SKIP'), none)
        self.assertEqual(profile_macros('pass_lr_skip\toff\n', 'LR_SKIP'), none)
        self.assertEqual(profile_macros(self.BUILD + f'pass_lr_skip\t{self.B}:0x1144000-0x1146000\n', 'LR_SKIP'),
                         ['#define DM_GAME_LR_SKIP_N 1', f'#define DM_GAME_LR_SKIP_BUILD "{self.B}"', '#define DM_GAME_LR_SKIP {0x1144000, 0x1146000}'])
        self.assertEqual(profile_macros(self.BUILD + f'pass_lr_skip\t{self.B}:0x1790000-0x17c6000,0x1144000-0x1146000\n', 'LR_SKIP')[2],
                         '#define DM_GAME_LR_SKIP {0x1144000, 0x1146000, 0x1790000, 0x17c6000}')   # sorted by start
        most = ','.join(f'{hex(0x100 * i)}-{hex(0x100 * i + 0x80)}' for i in range(8))
        self.assertEqual(profile_macros(self.BUILD + f'pass_lr_skip\t{self.B}:{most}\n', 'LR_SKIP')[0], '#define DM_GAME_LR_SKIP_N 8')

    def test_rejected_values(self):
        B = self.B
        for v in ('on', '0x100-0x200', f'{B}', f'{B}:', f'{B}:0x100', f'{B}:0x200-0x100', f'{B}:0x100-0x100', f'{B}:0x101-0x200', f'{B}:0x100-0x202', f'{B}:0x100-0x300,0x200-0x400',
                  f'{B}:0x100-0x200,', f'{B}:100-200', f'{B.upper()}:0x100-0x200', f'{B}:' + ','.join(f'{hex(0x100 * i)}-{hex(0x100 * i + 0x80)}' for i in range(9)), f'{"f" * 32}:0x100-0x200', ''):
            rc, out = header(self.BUILD + f'pass_lr_skip\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('pass_lr_skip', out, v)

    def test_profiles_that_set_it(self):   # Pokopia, Fortune's Weave and Fast Fusion, on the mains of the S2 Ghidra study (2026-11-28, E7), and Ocarina of Time (2026-11-29), each a build row of its profile
        on = {t.parent.name: l.split('\t')[1] for t in sorted((REPO / 'dm/games').glob('*/game.tsv')) for l in t.read_text(encoding='utf-8').splitlines() if l.startswith('pass_lr_skip\t')}
        self.assertEqual(on, {'0400A3A01EE4C000': '76a489f3bd3642fa5e18bd83d32c98ba:0x1144000-0x1146000,0x1790000-0x17c6000',
                              '04007EF01F8AE000': 'db93b0125f4850601d61c3edde012f8e:0x55c00-0x56000',
                              '040041E0212AE000': 'e76e60ef4fe21decb40223b5de5e6396:0xf5500-0xf5548,0xf58c4-0xf58fc,0x106000-0x123000',
                              '0400486024DEC000': 'e0f3ccfaf50065ae4ea01eb5aeb13b1a:0x23dae0-0x23e280,0x245760-0x247200,0x26f500-0x26f770,0x9cbaf0-0x9cbc00',
                              # the S1 Ghidra study (2026-11-29, E12): Xenoblade Chronicles 3, Luigi's Mansion 3, Smash, Mario Kart 8 Deluxe 4.0.1 and Bayonetta 3, ends from main's eh_frame
                              '010074F013262000': '82d187fe9ef9be921b8e1b1cddf7bd28:0xe99cf0-0xe9f5f0,0xea8e60-0xeaa360',
                              '0100DCA0064A6000': '79e5950ffa85acf63e28c9aec051eac2:0x7cd880-0x7ce864',
                              '01006A800016E000': '21450c647b8c5940ed5b68218ea128fd:0x37f1f40-0x3801cf0',
                              '0100152000022000': '158c0c7399aabd7bf83795c2ef3484c7:0x626900-0x626a70,0x62e820-0x62e980,0x6340a0-0x634a44,0x64a59c-0x64b028,0xa69bb8-0xa69c60',
                              '01004A4010FEA000': 'b47cc79b88b7091ea514b2b725c50ae0:0xcf0f20-0xcf12cc,0xcf1740-0xcf21ec,0xcf24b0-0xcf2710,0xcf67b0-0xcf7008,0xd08f2c-0xd093a8'})


class HeatGpuStretch(unittest.TestCase):   # the stretch family (nvn_mtl.m post_run; hle_nvn.c scale_set) and the GPU headroom through it (drs_gpu_scale; hle_nvn.c drs_gpu_tick)
    FAMILY = ['0400380020056000', '040041E0212AE000', '040074A01BF12000', '0400C3F00006E000']   # Splatoon Raiders, Fast Fusion, Donkey Kong Bananza, Mario Kart World

    def test_values_and_the_default(self):
        self.assertEqual(profile_macros('', 'HEAT_GPU_STRETCH'), ['#define DM_GAME_HEAT_GPU_STRETCH 0'])
        self.assertEqual(profile_macros('heat_gpu_stretch\ton\n', 'HEAT_GPU_STRETCH'), ['#define DM_GAME_HEAT_GPU_STRETCH 1'])
        self.assertEqual(profile_macros('', 'DRS_GPU_SCALE'), ['#define DM_GAME_DRS_GPU_SCALE 0'])
        self.assertEqual(profile_macros('heat_gpu_stretch\ton\ndrs_gpu_scale\ton\n', 'DRS_GPU_SCALE'), ['#define DM_GAME_DRS_GPU_SCALE 1'])
        rc, out = header('drs_gpu_scale\ton\n')   # the controller needs a live lever: the stretch, or a patches.py with ctx.live_scale
        self.assertNotEqual(rc, 0); self.assertIn('drs_gpu_scale', out)

    def test_profiles_that_set_it(self):   # every game whose dynamic resolution reads its report span; the headroom controller off in each one's Quality preset (Quality takes no trade)
        def rows(t): return t.read_text(encoding='utf-8').splitlines()
        games = sorted((REPO / 'dm/games').glob('*/game.tsv'))
        self.assertEqual([t.parent.name for t in games if 'heat_gpu_stretch\ton' in rows(t)], self.FAMILY)
        self.assertEqual([t.parent.name for t in games if 'drs_gpu_scale\ton' in rows(t)], self.FAMILY)
        for g in self.FAMILY: self.assertIn('preset\tquality\tDM_DRS_GPU_SCALE=0', rows(REPO / 'dm/games' / g / 'game.tsv'), g)



class InvalidateWait(unittest.TestCase):   # InvalidateMappedRange waits for overlapping queued GPU writes (nvn_queue.inc; DM_NVN_INVALIDATE_WAIT overrides; opt-in per profile, #4049/#4146)
    def macro(self, rows, gid=None):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d, 'game.h')
            if gid is None:
                Path(d, ID).mkdir(); (Path(d, ID) / 'game.tsv').write_text(TSV + rows)
                env = {**os.environ, 'DM_GAMES_DIR': d}
            else: env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}
            subprocess.run([sys.executable, str(GAME), 'header', gid or ID, str(out)], env=env, check=True, capture_output=True)
            return [l for l in out.read_text().splitlines() if 'INVALIDATE_WAIT' in l]

    def test_values_and_the_default(self):
        self.assertEqual(self.macro(''), ['#define DM_GAME_INVALIDATE_WAIT 0'])
        self.assertEqual(self.macro('invalidate_wait\ton\n'), ['#define DM_GAME_INVALIDATE_WAIT 1'])
        self.assertEqual(self.macro('invalidate_wait\toff\n'), ['#define DM_GAME_INVALIDATE_WAIT 0'])
        for v in ('1', 'yes', 'On', ''):
            rc, out = header(f'invalidate_wait\t{v}\n')
            self.assertNotEqual(rc, 0, v); self.assertIn('invalidate_wait must be on or off', out, v)

    def test_profiles_that_set_it(self):   # Donkey Kong Bananza alone (unsynchronized SsboSelectedCells readback, #4049/#4146), documented in its README
        on = [tsv.parent for tsv in sorted((REPO / 'dm/games').glob('*/game.tsv'))
              if any(l.split('\t')[:2] == ['invalidate_wait', 'on'] for l in tsv.read_text(encoding='utf-8').splitlines())]
        self.assertEqual([d.name for d in on], ['040074A01BF12000'])
        self.assertEqual(self.macro('', '040074A01BF12000'), ['#define DM_GAME_INVALIDATE_WAIT 1'])
        self.assertEqual(self.macro('', '0100F2C0115B6000'), ['#define DM_GAME_INVALIDATE_WAIT 0'])
        for d in on:
            self.assertIn('invalidate_wait', (d / 'README.md').read_text(encoding='utf-8'), d.name)

class GamesDirParsing(unittest.TestCase):
    def test_plain_json_and_single_colon_directory(self):
        sys.path.insert(0, str(REPO / 'dm/games'))
        import game
        sep = os.pathsep
        self.assertEqual(game.parse_games_dir(''), [])
        self.assertEqual(game.parse_games_dir(f'/a{sep}/b'), [Path('/a'), Path('/b')])
        self.assertEqual(game.join_games_dir(['/a', '', '/b', '/a']), f'/a{sep}/b')
        colon = f'/tmp/Tomb Raider IV{sep}V{sep}VI/profile'
        joined = game.join_games_dir([colon, '/other'])
        self.assertTrue(joined.startswith('['), joined)
        self.assertEqual(game.parse_games_dir(joined), [Path(colon), Path('/other')])
        bracket = '[custom]/profile'
        self.assertEqual(game.parse_games_dir(game.join_games_dir([bracket])), [Path(bracket)])
        self.assertEqual(game.parse_games_dir(bracket), [Path(bracket)])   # malformed JSON falls back to plain path
        with tempfile.TemporaryDirectory() as d:
            odd = Path(d) / f'Tomb Raider IV{sep}V{sep}VI' / 'profile'
            (odd / ID).mkdir(parents=True)
            (odd / ID / 'game.tsv').write_text(TSV)
            # Both a direct single-folder export (bring-up recipe) and a JSON-encoded list resolve cleanly.
            for env_val in (str(odd), game.join_games_dir([odd, Path(d) / 'other'])):
                with self.subTest(env_val=env_val):
                    r = subprocess.run([sys.executable, str(GAME), 'dir', ID],
                                       env={**os.environ, 'DM_GAMES_DIR': env_val}, capture_output=True, text=True)
                    self.assertEqual(r.returncode, 0, r.stderr)
                    self.assertEqual(Path(r.stdout.strip()).resolve(), (odd / ID).resolve())


if __name__ == '__main__':
    unittest.main()
