"""Compile and run the launcher's real settings model on macOS; no simulator or UI required."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/games'))
import settings


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS Swift toolchain')
class LauncherStorageTests(unittest.TestCase):
    def test_only_changed_choices_are_stored(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'patched').mkdir()
            (tmp / 'patched/main.fixups.tsv').write_text('# RENDER_SCALE\t1\n# FPS_STATE_OFF\t1\n')   # the render-scale row, a range; Hold frames when late, which needs the frame step's state page
            (tmp / 'wonder').mkdir()
            for d in ('patched', 'wonder'): (tmp / d / 'mods.tsv').write_text('# header\nultrawide\tsome mod\t3\n')   # the Ultrawide row (iPhone and iPad), which the rules grey and hide
            with patch.dict(os.environ, {'GFXAPI': 'nvn'}), patch.object(settings.nacp, 'languages', return_value=['en-US', 'ja']):
                (tmp / 'launcher.json').write_text(json.dumps(settings.build('01007EF00011E000', tmp / 'patched', tmp / 'control.nacp')))
                (tmp / 'launcher_wonder.json').write_text(json.dumps(settings.build('010015100B514000', tmp / 'wonder', tmp / 'control.nacp')))   # no Picture shape: MetalFX greyed with Stretch on a window not 16:9
                sw2 = settings.build('0400486024DEC000', tmp / 'patched', tmp / 'control.nacp')   # Ocarina of Time, a Switch 2 game: Console mode defaults to Handheld on iOS
                for s in sw2['settings']:
                    if s['env'] == 'DM_RENDER_SCALE': s['base'] = {'docked': [1600, 900], 'handheld': [1280, 720]}   # its profile has no render_base: Breath of the Wild's, for the size shown
                (tmp / 'launcher_sw2.json').write_text(json.dumps(sw2))
                # The Frame generation row is a Switch 2 game's (settings.tsv console:switch2); the model's DM_PRESET checks with it run on Breath of the Wild's list and presets,
                # so that list gets the row as a DLSS game has it (no zero motion), where settings.tsv orders it
                botw = json.loads((tmp / 'launcher.json').read_text()); names = [r['env'] for r in sw2['settings']]
                fg = dict(next(r for r in sw2['settings'] if r['env'] == 'DM_FRAMEGEN')); fg.pop('also', None)
                after = names[names.index('DM_FRAMEGEN') + 1:]; envs = [r['env'] for r in botw['settings']]
                at = next((envs.index(e) for e in after if e in envs), len(envs)); botw['settings'].insert(at, fg)
                (tmp / 'launcher.json').write_text(json.dumps(botw))
                with patch.dict(os.environ, {'SETTINGS_PLATFORM': 'mac'}):   # the Mac window's list: Display mode, the render scale's base size
                    (tmp / 'launcher_mac.json').write_text(json.dumps(settings.build('01007EF00011E000', tmp / 'patched', tmp / 'control.nacp')))
            exe, sync = tmp / 'launcher_storage_check', tmp / 'save_sync.o'
            # the window's cloud-save check calls the host's save_sync_report, which the app links as save_sync.o (dm/mac/pack_app.py)
            compile_result = subprocess.run(['xcrun', '-sdk', 'macosx', 'clang', '-I', str(REPO / 'dm/host'), '-c', '-o', str(sync), str(REPO / 'dm/host/save_sync.c')], capture_output=True, text=True, timeout=300)
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            # and launcher.c's dm_mac_cloud_place (where the saves go), which has launcher.c's main beside it: a stand-in that says off
            place = tmp / 'cloud_place.o'; (tmp / 'cloud_place.c').write_text('#include <stddef.h>\nint dm_mac_cloud_place(char *out, size_t n, int *missed) { if (n) out[0] = 0; if (missed) *missed = 0; return 0; }\n')
            compile_result = subprocess.run(['xcrun', '-sdk', 'macosx', 'clang', '-c', '-o', str(place), str(tmp / 'cloud_place.c')], capture_output=True, text=True, timeout=300)
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            compile_result = subprocess.run(['xcrun', '-sdk', 'macosx', 'swiftc', '-swift-version', '6', '-parse-as-library', '-module-cache-path', str(tmp / 'module-cache'),
                            '-o', str(exe), str(REPO / 'dm/ios/Sources/LauncherSettings.swift'), str(REPO / 'dm/ios/Sources/TouchLayout.swift'), str(REPO / 'dm/ios/Sources/LauncherRow.swift'), str(REPO / 'dm/ios/Sources/LauncherStart.swift'), str(REPO / 'dm/ios/Sources/SaveSyncReport.swift'),
                            str(REPO / 'dm/mac/Launcher.swift'), str(REPO / 'dm/mac/MacFirstSync.swift'), str(REPO / 'dm/ios/Sources/LauncherGuideFiles.swift'), str(REPO / 'dm/ios/Sources/NXFont.swift'),
                            *[str(REPO / 'dm/ios/Sources' / n) for n in ['LauncherPanel.swift', 'LauncherFocus.swift', 'NX18Look.swift', 'NX18Glass.swift', 'NXButtonGlyph.swift', 'NXButtonGlyphData.swift', 'NX18Card.swift', 'NX18Profile.swift', 'GameDocuments.swift', 'ArtFocus.swift']],   # the Gate panel's files (pack_app.py swift_sources)
                            str(Path(__file__).with_name('launcher_layout_check.swift')), str(Path(__file__).with_name('launcher_storage_check.swift')), str(sync), str(place)], capture_output=True, text=True, timeout=300)
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            # a home of its own (CFFIXED_USER_HOME): the Mac's controls for all my games (nxnative/Controls) and every preference the check writes stay in the temporary folder
            (tmp / 'home').mkdir()
            r = subprocess.run([str(exe), str(tmp / 'launcher.json'), str(tmp / 'launcher_mac.json'), str(tmp / 'launcher_wonder.json'), str(tmp / 'launcher_sw2.json')], capture_output=True, text=True, timeout=60,
                               env={**os.environ, 'CFFIXED_USER_HOME': str(tmp / 'home')})
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('launcher storage: 0 failed', r.stdout)


class BeamControlsRowsTests(unittest.TestCase):
    def test_beams_controller_rows_match_settings_py(self):
        # Beam's Settings › Controls draws the six Controller rows from its own copy (beam/Sources/Model/BeamControls.swift rowsJSON), having no game's list: the rows as
        # settings.py gives them in a Mac app's launcher.json, so a change to settings.tsv's Controls rows shows here until the copy follows
        src = (REPO / 'beam/Sources/Model/BeamControls.swift').read_text()
        beam = json.loads(src[src.index('#"""') + 4:src.index('"""#')])
        keys = ['DM_PAD_LAYOUT', 'DM_STICK_SWAP', 'DM_STICK_INVERT', 'DM_STICK_DEAD', 'DM_MOTION', 'DM_MOTION_SCALE']
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {'GFXAPI': 'nvn', 'SETTINGS_PLATFORM': 'mac'}), patch.object(settings.nacp, 'languages', return_value=['en-US']):
            built = settings.build('0400486024DEC000', Path(tmp), Path(tmp) / 'control.nacp')
        rows = [r for r in built['settings'] if r['env'] in keys]
        self.assertEqual([r['env'] for r in beam], keys)
        self.assertEqual(beam, rows, 'beam/Sources/Model/BeamControls.swift rowsJSON differs from settings.py: copy the six rows from a Mac list')


if __name__ == '__main__':
    unittest.main()
