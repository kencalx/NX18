"""The launcher's settings (dm/games/settings.tsv through dm/games/settings.py): rows by graphics API and profile, single-screen sections, toggle values and the strict format;
the meta column's optional fields, and the written list against docs/launcher.schema.json, the contract front ends read."""
import importlib.util
import json
import os
import re
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('launcher_settings', ROOT / 'dm/games/settings.py')
assert spec and spec.loader, 'dm/games/settings.py: no module spec'
settings = importlib.util.module_from_spec(spec)
spec.loader.exec_module(settings)

BOTW, WONDER, DQ11S = '01007EF00011E000', '010015100B514000', '01006C300E9F0000'
TROUBLE_NVN = ['DM_PRESENT_SNAP', 'DM_PSO_PREBUILD', 'DM_NVN_ENC_THREAD', 'DM_FPS_HOLD', 'DM_METAL_HUD']   # Troubleshooting (presets-first P6): drawn only while one differs
FRAME_STEP = ('FPS_STATE_OFF',)   # main's rewriter table of a build with a frame step state page (patch_nso.py): Hold frames when late reads it


def build(gid, api, platform=None, fixups=(), mods=()):
    """The settings rows, by variable, of the game's list; fixups are the keys of main's rewriter table (main.fixups.tsv), mods the switchable mods' roles (mods.tsv)"""
    env = {'GFXAPI': api, **({'SETTINGS_PLATFORM': platform} if platform else {})}
    with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, env):
        if not platform: os.environ.pop('SETTINGS_PLATFORM', None)
        if fixups: (Path(tmp) / 'main.fixups.tsv').write_text(''.join(f'# {k}\t1\n' for k in fixups))
        if mods: (Path(tmp) / 'mods.tsv').write_text('# header\n' + ''.join(f'{r}\tsome mod\t3\n' for r in mods))
        return {s['env']: s for s in settings.build(gid, tmp, Path(tmp) / 'control.nacp')['settings']}


def build_table(text, gid=BOTW, fixups=()):   # a list from a settings table of the test's own, for the format's checks
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / 'settings.tsv').write_text('# header\n' + text, encoding='utf-8')
        if fixups: (Path(tmp) / 'main.fixups.tsv').write_text(''.join(f'# {k}\t1\n' for k in fixups))
        with patch.object(settings, 'HERE', Path(tmp)), patch.object(settings.nacp, 'languages', return_value=['en-US']):
            return {s['env']: s for s in settings.build(gid, tmp, Path(tmp) / 'control.nacp')['settings']}


def row(var, kind='toggle', values='-', default='0', meta='', shown='always'):
    return '\t'.join((var, kind, values, default, shown, 'Game', var, '', meta)) + '\n'


def rows_with_languages(listed):   # the settings rows, by variable, of a game whose control data lists these languages
    with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=listed), patch.dict(os.environ, {'GFXAPI': 'nvn', 'DM_LANG': 'en-US'}):
        return {s['env']: s for s in settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')['settings']}


class LauncherSettingsTests(unittest.TestCase):
    def test_game_language_row_offers_the_games_own_or_every_language_when_unknown(self):
        self.assertNotIn('DM_LANG', rows_with_languages(['ja']))   # one language: nothing to pick
        s = rows_with_languages(['en-US', 'ja'])['DM_LANG']
        self.assertEqual((s['options'], s['note']), ([['en-US', 'American English'], ['ja', 'Japanese']], ''))
        s = rows_with_languages([])['DM_LANG']   # no control data: a dump, a NUP without a NACP
        self.assertEqual(s['options'], [list(l) for l in settings.nacp.LANGUAGES])
        self.assertEqual((s['default'], s['note']), ('en-US', settings.UNKNOWN_LANGUAGES))

    def test_upscaling_is_opt_in_for_every_graphics_api(self):
        for api, gid in [('nvn', BOTW), ('vulkan', '0100535012974000'), ('gl', '010014E00DB56000')]:
            with self.subTest(api=api):
                s = build(gid, api)['DM_PRESENT_UPSCALE']
                self.assertEqual((s['kind'], s['section'], s['default']), ('choice', 'Game', 'off'))
                self.assertEqual(s['options'], [['off', 'Standard'], ['metalfx', 'MetalFX']])

    def test_sharpening_for_every_graphics_api_and_platform_with_the_profile_default(self):   # a Game row the in-game menu also offers (front_ios.m dm_setting_live)
        for api, gid in [('nvn', BOTW), ('vulkan', '0100535012974000'), ('gl', '010014E00DB56000')]:
            for platform in ('ios', 'mac'):
                with self.subTest(api=api, platform=platform):
                    s = build(gid, api, platform)['DM_PRESENT_SHARPEN']
                    self.assertEqual((s['kind'], s['section'], s['default'], s['label']), ('choice', 'Game', '0', 'Sharpening'))   # no profile sets present_sharpen yet: Off
                    self.assertEqual(s['options'], [['0', 'Off'], ['1', 'Low'], ['2', 'Medium'], ['3', 'High']])
                    self.assertIn('MetalFX', s['note'])
        rows = list(build(BOTW, 'nvn'))
        self.assertEqual(rows.index('DM_PRESENT_SHARPEN'), rows.index('DM_PRESENT_UPSCALE') + 1)   # beside Upscaling
        real = settings.game.header_one   # a profile's present_sharpen is the row's default
        with patch.object(settings.game, 'header_one', lambda g: real(g).replace('#define DM_GAME_PRESENT_SHARPEN 0', '#define DM_GAME_PRESENT_SHARPEN 2')):
            self.assertEqual(build(BOTW, 'nvn')['DM_PRESENT_SHARPEN']['default'], '2')

    def test_anti_aliasing_for_every_graphics_api_and_platform_with_the_profile_default(self):   # a Game row the in-game menu also offers (front_ios.m dm_setting_live)
        for api, gid in [('nvn', BOTW), ('vulkan', '0100535012974000'), ('gl', '010014E00DB56000')]:
            for platform in ('ios', 'mac'):
                with self.subTest(api=api, platform=platform):
                    s = build(gid, api, platform)['DM_POST_AA']
                    self.assertEqual((s['kind'], s['section'], s['default'], s['label']), ('choice', 'Game', 'off', 'Anti-aliasing'))   # no profile sets post_aa: Off
                    self.assertEqual(s['options'], [['off', 'Off'], ['edge', 'Edge smoothing'], ['edge-sharp', 'Edge smoothing (sharp)']])
                    self.assertIn('HUD', s['note'])
        rows = list(build(BOTW, 'nvn'))
        self.assertEqual(rows.index('DM_POST_AA'), rows.index('DM_PRESENT_SHARPEN') + 1)   # beside Upscaling and Sharpening
        real = settings.game.header_one   # a profile's post_aa is the row's default
        with patch.object(settings.game, 'header_one', lambda g: real(g).replace('#define DM_GAME_POST_AA "off"', '#define DM_GAME_POST_AA "edge"')):
            self.assertEqual(build(BOTW, 'nvn')['DM_POST_AA']['default'], 'edge')

    def test_frame_buffering_by_graphics_api(self):
        for api, gid in [('nvn', BOTW), ('vulkan', '0100535012974000'), ('gl', '010014E00DB56000'), ('', BOTW)]:
            with self.subTest(api=api):
                rows = build(gid, api)
                self.assertEqual('DM_PRESENT_SNAP' in rows, api == 'nvn')
                if api == 'nvn':
                    s = rows['DM_PRESENT_SNAP']
                    self.assertEqual((s['kind'], s['section'], s['default']), ('toggle', 'Troubleshooting', '1'))   # Breath of the Wild's profile: present_snap on
                    self.assertIn('latency', s['note'])

    def test_sections_keep_the_profile_defaults(self):
        botw, wonder = build(BOTW, 'nvn', fixups=FRAME_STEP), build(WONDER, 'nvn')
        self.assertEqual([e for e, s in botw.items() if s['section'] == 'Troubleshooting'], TROUBLE_NVN)
        self.assertEqual(botw['DM_LOW_POWER_CAP']['section'], 'Game', 'Low Power Mode at 30 fps is a choice (Other choices), not troubleshooting')
        self.assertNotIn('DM_PSO_MTL4', botw)   # retired: every pipeline is built through MTL4Compiler, nothing to choose
        self.assertNotIn('needs', botw['DM_PSO_PREBUILD'])   # the prebuild is always there to turn off
        self.assertEqual(wonder['DM_PRESENT_SNAP']['default'], '0')
        self.assertEqual((botw['DM_PSO_PREBUILD']['default'], botw['DM_NVN_ENC_THREAD']['default'], botw['DM_METAL_HUD']['default']), ('1', '1', '0'))   # the host's iOS defaults
        self.assertEqual(list(dict.fromkeys(s['section'] for s in botw.values())), ['Game', 'Controls', 'Troubleshooting'])
        self.assertNotIn('DM_FPS_HOLD', wonder)   # no frame step, as the Frame rate row
        self.assertIn('first start', botw['DM_PSO_PREBUILD']['note'])   # it runs once in the prepare step, before the first frame
        self.assertIn('deferred-encoding error', botw['DM_NVN_ENC_THREAD']['note'])   # off only for a FATAL deferred encoding stop (docs/settings.md, Encode thread)
        self.assertIn('GPU time', botw['DM_METAL_HUD']['note'])   # what Apple's overlay shows, as docs/settings.md's Performance HUD says
        # On the Mac the row is off by default (the profile's enc_thread off), so the iPhone's "Leave on" note would push a Mac player against the tested default: a
        # device:mac hint replaces it there, and only for games whose profile leaves it off (Need for Speed: Hot Pursuit Remastered's enc_thread on keeps the plain note on the Mac too)
        self.assertEqual(botw['DM_NVN_ENC_THREAD']['hint'], [{'when': ['device:mac'], 'why': 'Off on the Mac by default: steadier slowest frames'}])
        self.assertNotIn('hint', build('010029B0118E8000', 'nvn', 'mac')['DM_NVN_ENC_THREAD'])

    def test_hold_frames_takes_on_and_off(self):   # the host reads DM_FPS_HOLD as on / off (hle_nvn.c), not 1 / 0
        s = build(BOTW, 'nvn', fixups=FRAME_STEP)['DM_FPS_HOLD']
        self.assertEqual((s['on'], s['off'], s['default']), ('on', 'off', 'on'))
        s = build(BOTW, 'nvn')['DM_SHOW_FPS']
        self.assertEqual((s['on'], s['off']), ('1', '0'))

    def test_iphone_switches_only_on_the_iphone(self):   # the frame-rate counter and touch feedback are the iOS front end's (front_ios.m, DmGamepad.m)
        ios, mac = build(BOTW, 'nvn'), build(BOTW, 'nvn', 'mac')
        self.assertEqual(build(BOTW, 'nvn', 'ios').keys(), ios.keys())   # ios when unset
        self.assertEqual(set(ios) - set(mac), {'DM_SHOW_FPS', 'DM_TOUCH_HAPTICS', 'DM_TOUCH_SIZE', 'DM_TOUCH_OPACITY', 'DM_PICTURE_FIT', 'DM_LOW_POWER_CAP', 'DM_CAPTURE_SYSTEM'})   # Low Power Mode at 30 fps: the Mac reports no Low Power Mode
        self.assertIn('DM_RUMBLE', mac); self.assertIn('DM_METAL_HUD', mac)
        self.assertEqual(set(mac) - set(ios), {'DM_FULLSCREEN'})   # the Mac window's Display mode (front_mac.m reads 1 or 0)
        s = mac['DM_FULLSCREEN']
        self.assertEqual((s['kind'], s['default'], s['options'], s['level']), ('choice', '0', [['0', 'Window'], ['1', 'Fullscreen']], 'basic'))

    def test_touch_control_size_and_opacity_default_to_the_look_they_always_had(self):   # DmGamepad.m: 1 and 1 are the controls' size and colours before the rows existed
        rows = build(BOTW, 'nvn')
        size, opacity = rows['DM_TOUCH_SIZE'], rows['DM_TOUCH_OPACITY']
        self.assertEqual((size['kind'], size['section'], size['default'], size['options']), ('choice', 'Controls', '1', [['0.7', 'Small'], ['0.85', 'Medium'], ['1', 'Large']]))
        self.assertEqual((opacity['kind'], opacity['section'], opacity['default']), ('choice', 'Controls', '1'))
        self.assertEqual([o[1] for o in opacity['options']], ['Faint', 'Light', 'Normal', 'Strong'])
        self.assertTrue(all(0.5 <= float(o[0]) <= 1 for o in size['options']) and all(0.1 <= float(o[0]) <= 2 for o in opacity['options']), 'within the ranges DmGamepad.m takes')
        envs = list(rows)
        self.assertEqual(envs[envs.index('DM_TOUCH_SIZE'):envs.index('DM_TOUCH_SIZE') + 3], ['DM_TOUCH_SIZE', 'DM_TOUCH_OPACITY', 'DM_TOUCH_HAPTICS'])

    def test_hold_frames_only_where_the_frame_step_state_page_is(self):
        """hle_nvn.c fstep_hold is its only reader, and only a build with the frame step's state page (patch_nso.py FPS_STATE_OFF) has the step: Dragon Quest XI S
        has a frame rate cap (fps_target 60) but no frame step, so the row would do nothing there"""
        dq = build(DQ11S, 'nvn')
        self.assertIn('DM_FPS_TARGET', dq); self.assertNotIn('DM_FPS_HOLD', dq)
        s = build(BOTW, 'nvn', fixups=FRAME_STEP)['DM_FPS_HOLD']
        self.assertEqual(s['inactive'], [{'when': ['DM_FPS_TARGET=30/120'], 'why': 'Only matters at 60 fps'}])   # at 30 and 120 fps the hold is fixed (hle_nvn.c fstep_tick kmax)
        self.assertNotIn('DM_FPS_HOLD', build(BOTW, 'nvn'))

    def test_controller_rows_on_both_platforms(self):   # controller remapping phase 1 (pad_map.h): six rows of the Controls page's Controller group, none on the main page
        controller = ['DM_PAD_LAYOUT', 'DM_STICK_SWAP', 'DM_STICK_INVERT', 'DM_STICK_DEAD', 'DM_MOTION', 'DM_MOTION_SCALE']
        connect = {'when': ['controller:none'], 'why': 'Connect a controller to use these'}
        no_pad_on_mac = {'when': ['controller:none', 'device:mac'], 'why': 'Connect a controller to use these'}   # the phone's own gyro plays without one
        for platform in ('ios', 'mac'):
            with self.subTest(platform=platform):
                rows = build(BOTW, 'nvn', platform)
                envs = list(rows)
                self.assertEqual(envs[envs.index('DM_PAD_LAYOUT'):envs.index('DM_PAD_LAYOUT') + 6], controller)
                self.assertEqual([rows[e]['label'] for e in controller], ['Button layout', 'Swap sticks', 'Invert camera', 'Stick dead zone', 'Motion controls', 'Motion sensitivity'])
                for e in controller:
                    self.assertEqual(rows[e]['section'], 'Controls'); self.assertNotIn('level', rows[e], 'no controller row on the main page')
                layout, swap, invert, dead, motion, scale = (rows[e] for e in controller)
                self.assertEqual((layout['kind'], layout['default'], layout['options']), ('choice', 'switch', [['switch', 'Switch'], ['printed', 'As printed']]))   # pad_map_parse's words
                self.assertEqual(layout['inactive'], [{'when': ['controller:nintendo'], 'why': 'Nintendo controller: buttons match'}])
                self.assertEqual((swap['kind'], swap['default'], swap['on'], swap['off']), ('toggle', '0', '1', '0'))
                self.assertEqual((invert['kind'], invert['default'], invert['on'], invert['off']), ('toggle', 'none', 'ry', 'none'))   # off by default; only the camera's y; DM_STICK_INVERT=lx,ly,rx,ry for the rest
                self.assertEqual((dead['default'], dead['options']), ('0', [['0', 'Off'], ['0.08', 'Small'], ['0.15', 'Large']]))
                self.assertEqual((motion['kind'], motion['default']), ('toggle', '1'))
                self.assertEqual((scale['kind'], scale['default'], scale['needs']), ('choice', '1', 'DM_MOTION=1'))   # shown only while motion is on
                self.assertEqual([float(o[0]) for o in scale['options']], [0.5, 0.75, 1, 1.25, 1.5, 2])   # 50 to 200 %, within pad_map.h's 25 to 400
                for r in (layout, swap, invert, dead): self.assertEqual(r['hint'], [connect])
                for r in (motion, scale): self.assertEqual(r['hint'], [no_pad_on_mac])

    def test_rumble_sub_rows_need_rumble_and_cutoff_greys_at_no_strength(self):
        rows = build(BOTW, 'nvn')
        self.assertEqual((rows['DM_RUMBLE_GAIN']['needs'], rows['DM_RUMBLE_MIN']['needs']), ('DM_RUMBLE=1', 'DM_RUMBLE=1'))
        self.assertEqual(rows['DM_RUMBLE_MIN']['inactive'], [{'when': ['DM_RUMBLE_GAIN=0'], 'why': 'Rumble strength is 0 %'}])   # the strength multiplies every output (haptics_apple.m)
        for env in ('DM_RUMBLE', 'DM_RUMBLE_GAIN'):
            self.assertEqual(rows[env]['hint'], [{'when': ['haptics:none', 'controller:none'], 'why': 'Rumble needs a controller on this device'}])

    def test_metalfx_is_greyed_where_stretch_changes_the_shape(self):
        """Stretch keeps MetalFX out where it stretches the picture to another shape (nvn_mtl.m fx_why: 1 % or more off, as the spatial scaler is made for a uniform scale), so
        MetalFX is greyed there (inactive, the saved choice kept) and comes back with Fit or Fill. Only where the window has the picture's shape (within the 1 %) does Stretch
        leave MetalFX working: the 16:9 picture of a game without Picture shape in a 16:9 window, and with Picture shape the shape chosen (Match screen: the window's own where it
        is taller than 16:9, front_ios.m startGame). Ultrawide, which stretches too, keeps its hint: there MetalFX still scales a crop smaller than its texture"""
        stretch = ['DM_PICTURE_FIT=stretch', 'tv:none']   # with a TV connected the picture is shown there whole, and MetalFX runs (front_ios.m)
        ultrawide = {'option': 'metalfx', 'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85', 'tv:none'], 'why': 'With Ultrawide, only when the game draws a smaller picture'}
        nofx = {'option': 'metalfx', 'when': ['mfx:none'], 'why': 'This device has no MetalFX scaler'}
        def greyed(*when): return {'option': 'metalfx', 'when': stretch + list(when), 'why': 'Not with Stretch: pick Fit or Fill'}
        wide = [greyed('window<1.76'), greyed('window>=1.7956')]   # 16:9 within fx_why's 1 %: from 1.76 to 1.7956
        for gid, fixups in ((WONDER, ()), (WONDER, ('DYNAMIC_RESOLUTION',)), ('0100F2C0115B6000', ('RENDER_SCALE',))):   # no Picture shape row: the 16:9 picture
            with self.subTest(gid=gid, fixups=fixups):
                s = build(gid, 'nvn', fixups=fixups, mods=['ultrawide'])['DM_PRESENT_UPSCALE']
                self.assertEqual(s['inactive'], [nofx] + wide, 'the device without the scaler first, then Stretch to a shape other than 16:9')
                self.assertEqual(s['hint'], [ultrawide])
        s = build(BOTW, 'nvn', fixups=('RENDER_SCALE',), mods=['ultrawide'])['DM_PRESENT_UPSCALE']   # Picture shape: Stretch stretches the shape chosen to the window's
        self.assertEqual(s['inactive'], [nofx, greyed('DM_SCREEN_ASPECT=0', 'window<1.76'), greyed('DM_SCREEN_ASPECT=0', 'window>=1.7956'),
                                         greyed('DM_SCREEN_ASPECT=1.43', 'window<1.4157'), greyed('DM_SCREEN_ASPECT=1.43', 'window>=1.4443'),
                                         greyed('DM_SCREEN_ASPECT=auto', 'window<1.3'), greyed('DM_SCREEN_ASPECT=auto', 'window>=1.7956')])
        self.assertEqual(s['hint'], [ultrawide])
        self.assertEqual(build(WONDER, 'nvn')['DM_PRESENT_UPSCALE']['inactive'], [nofx] + wide)
        self.assertNotIn('hint', build(WONDER, 'nvn')['DM_PRESENT_UPSCALE'], 'no Ultrawide row without the mod: no rule on it')
        mac = build(WONDER, 'nvn', 'mac')['DM_PRESENT_UPSCALE']   # no Picture row on the Mac: nothing stretches there
        self.assertEqual((mac['inactive'], mac.get('hint')), ([nofx], None))
        for r in s['inactive'][1:]:   # each rule's window bounds against fx_why's 1 % around the picture's shape: greyed outside, MetalFX inside
            shape = {'DM_SCREEN_ASPECT=1.43': 1.43}.get(r['when'][2], 16 / 9)
            w = re.fullmatch(r'window(<|>=)([\d.]+)', r['when'][-1])
            assert w, f'{r["when"]}: last condition is not a window bound'
            op, bound = w.groups()
            if r['when'][2] == 'DM_SCREEN_ASPECT=auto' and op == '<': self.assertEqual(bound, '1.3'); continue   # below Match screen's 1.3 the picture is 16:9 (front_ios.m)
            off = abs(float(bound) / shape - 1)
            self.assertTrue(0.0099 <= off <= 0.0101, f'{r["when"]}: {off:.4f} off {shape:.3f}')

    def test_ultrawide_greys_picture_and_picture_shape(self):   # front_ios.m: on a screen of 1.85:1 or more, Ultrawide stretches the picture and keeps it 16:9
        rows = build(BOTW, 'nvn', mods=['ultrawide'])
        self.assertEqual(rows['DM_PICTURE_FIT']['inactive'], [{'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85'], 'why': 'Ultrawide always stretches the picture'}])
        self.assertEqual(rows['DM_SCREEN_ASPECT']['inactive'], [{'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85'], 'why': 'Ultrawide keeps the 16:9 picture'}])
        self.assertEqual(rows['DM_SCREEN_ASPECT']['hint'], [{'option': 'auto', 'when': ['window>=1.77'], 'why': '16:9 on this screen'}])
        self.assertEqual(rows['DM_PICTURE_FIT']['shows'], [{'option': 'stretch', 'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85']}], 'greyed, Picture shows the Stretch the game is held at')
        self.assertEqual(rows['DM_SCREEN_ASPECT']['shows'], [{'option': '0', 'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85']}], 'and Picture shape the 16:9 picture')
        self.assertNotIn('inactive', build(BOTW, 'nvn')['DM_PICTURE_FIT'], 'without the mod nothing greys Picture')
        self.assertNotIn('shows', build(BOTW, 'nvn')['DM_PICTURE_FIT'], 'or shows another value')
        mac = build(BOTW, 'nvn', 'mac', mods=['ultrawide'])['DM_SCREEN_ASPECT']
        self.assertFalse({'inactive', 'hint'} & set(mac), 'the Mac has neither Ultrawide nor Match screen')

    def test_rows_that_never_work_on_a_device_are_hidden_there(self):
        rows = build(BOTW, 'nvn', mods=['ultrawide'])
        self.assertEqual(rows['DM_MOD_ULTRAWIDE']['hide'], [{'when': ['device:ipad']}])   # front_ios.m leaves the mod off below 1.85:1, every iPad
        self.assertEqual(rows['DM_MOD_ULTRAWIDE']['inactive'], [{'when': ['screen<1.85'], 'why': "This screen isn't wider than 16:9"}])
        self.assertEqual(rows['DM_TOUCH_HAPTICS']['hide'], [{'when': ['haptics:none']}])   # DmGamepad.m plays touch feedback on the device's haptic engine only

    def test_ultrawide_says_its_cost_where_the_profile_measured_one(self):   # game.py ultrawide_cost: a hint on the row, which stays selectable and off by default
        LM3 = '0100DCA0064A6000'   # ultrawide_cost fps: below 60 fps in busy rooms on an iPhone 18 Pro Max (its README, Ultrawide)
        cost = {'when': ['device:iphone'], 'why': 'Can drop below 60 fps in busy scenes on iPhone'}
        s = build(LM3, 'nvn', mods=['ultrawide'])['DM_MOD_ULTRAWIDE']
        self.assertEqual(s['hint'], [cost])
        self.assertEqual(s['inactive'], [{'when': ['screen<1.85'], 'why': "This screen isn't wider than 16:9"}], 'a hint, not a greying')
        self.assertEqual(s['default'], '0', 'Ultrawide stays off by default')
        self.assertLessEqual(len(cost['why']), settings.WHY_MAX)
        for gid in (BOTW, WONDER):   # no ultrawide_cost: no hint
            with self.subTest(gid=gid):
                self.assertNotIn('hint', build(gid, 'nvn', mods=['ultrawide'])['DM_MOD_ULTRAWIDE'])
        with tempfile.TemporaryDirectory() as d:   # the key's values are checked
            (Path(d) / 'X').mkdir(); (Path(d) / 'X' / 'game.tsv').write_text((settings.game.find_dir(LM3) / 'game.tsv').read_text().replace('ultrawide_cost\tfps', 'ultrawide_cost\tslow'))
            with self.assertRaises(SystemExit): settings.game.header_one(settings.game.Game(Path(d) / 'X'))

    def test_frame_generation_is_offered_on_every_switch_2_game_with_its_caution(self):   # the owner, 2026-11-28: off by default, the ghosting caution where untested
        OOT, MKW, STARFOX, FW = '0400486024DEC000', '0400C3F00006E000', '0400E88025B1A000', '04007EF01F8AE000'
        untested = 'Not tested on this game yet: moving scenes may ghost.'
        for gid, platform in ((OOT, None), (OOT, 'mac'), (FW, None), (FW, 'mac')):
            with self.subTest(gid=gid, platform=platform):
                s = build(gid, 'nvn', platform)['DM_FRAMEGEN']
                self.assertEqual((s['kind'], s['default'], s['on'], s['off'], s['section'], s['label']), ('toggle', '0', '1', '0', 'Game', 'Frame generation'))
                self.assertEqual(s['note'], 'Doubles the frame rate with MetalFX and sets the matching frame rate automatically.')
                self.assertEqual(s['caution'], untested, 'no profile has framegen_tested yet')
                self.assertNotIn('preset', s, 'no preset moves it: a personal row')
                self.assertNotIn('level', s, 'under Customize, not a quick tile')
        self.assertNotIn('DM_FRAMEGEN', build('0100535012974000', 'vulkan', 'mac'), 'frame generation is the NVN host\'s (nvn_framegen.inc)')
        self.assertNotIn('DM_FRAMEGEN', build('010014E00DB56000', 'gl', 'mac'), 'frame generation is the NVN host\'s (nvn_framegen.inc)')
        # Switch 1 NVN games also offer frame generation (present-time structural depth + velocity capture, zero-motion fallback)
        TOTK = '0100F2C0115B6000'
        for gid, platform in ((BOTW, None), (BOTW, 'mac'), (WONDER, None), (TOTK, None)):
            with self.subTest(gid=gid, platform=platform):
                rows = build(gid, 'nvn', platform)
                fg = rows['DM_FRAMEGEN']
                self.assertEqual((fg['kind'], fg['default'], fg['section'], fg['label']), ('toggle', '0', 'Game', 'Frame generation'))
                self.assertEqual(fg['caution'], untested)
                self.assertEqual(fg['also'], {'DM_FRAMEGEN_MOTION': 'zero'}, 'Switch 1 games enable zero-motion fallback when no velocity buffer is found')
                fgm = rows['DM_FRAMEGEN_MODE']
                self.assertEqual(fgm['needs'], 'DM_FRAMEGEN=1')
                self.assertEqual([o[0] for o in fgm['options']], ['eco', '60', '120'])
        self.assertEqual(build(BOTW, 'nvn')['DM_FRAMEGEN_MODE']['default'], '120', 'Switch 1 60 fps target defaults to ProMotion (falls back to 60 on 60 Hz)')
        self.assertEqual(build(WONDER, 'nvn')['DM_FRAMEGEN_MODE']['default'], '60', 'Switch 1 game without DM_FPS_TARGET defaults to Standard')
        # zero motion where the game is Switch 1 or its upscaler is an NDSR network; Switch 2 DLSS (Fire Emblem Fortune\'s Weave) gets nothing more
        self.assertEqual(build(OOT, 'nvn')['DM_FRAMEGEN']['also'], {'DM_FRAMEGEN_MOTION': 'zero'})
        self.assertNotIn('also', build(FW, 'nvn')['DM_FRAMEGEN'])
        # a game whose profile has the present repeat (Mario Kart World, Star Fox, Bananza) runs both (nvn_present_repeat.inc): the same untested caution, no pacing line
        for gid in (MKW, STARFOX, '040074A01BF12000'):
            with self.subTest(gid=gid):
                self.assertEqual(build(gid, 'nvn')['DM_FRAMEGEN']['caution'], untested)
        # Frame generation mode sub-setting (preset-linked) and automatic Frame rate lock/shows rules on DM_FPS_TARGET
        oot = build(OOT, 'nvn')
        self.assertEqual(oot['DM_FRAMEGEN_MODE']['needs'], 'DM_FRAMEGEN=1')
        self.assertEqual(oot['DM_FRAMEGEN_MODE']['preset'], {'battery': 'eco', 'quality': '60', 'performance': '120'})
        self.assertEqual(oot['DM_FRAMEGEN_MODE']['default'], '120')
        self.assertIn({'when': ['DM_FRAMEGEN=1', 'DM_FRAMEGEN_MODE=eco/60'], 'why': 'Frame generation sets 30 fps'}, oot['DM_FPS_TARGET']['inactive'])
        self.assertIn({'option': '30', 'when': ['DM_FRAMEGEN=1', 'DM_FRAMEGEN_MODE=eco/60']}, oot['DM_FPS_TARGET']['shows'])
        self.assertIn({'option': '60', 'when': ['DM_FRAMEGEN=1', 'DM_FRAMEGEN_MODE=120', 'hz>=120']}, oot['DM_FPS_TARGET']['shows'])
        # a profile that says it was tested drops the caution; its value is checked
        tested = lambda g, real=settings.game.header_one: real(g).replace('#define DM_GAME_FRAMEGEN_TESTED 0', '#define DM_GAME_FRAMEGEN_TESTED 1')
        with patch.object(settings.game, 'header_one', tested):
            self.assertNotIn('caution', build(FW, 'nvn')['DM_FRAMEGEN'])
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'X').mkdir(); (Path(d) / 'X' / 'game.tsv').write_text((settings.game.find_dir(BOTW) / 'game.tsv').read_text() + 'framegen_tested\tyes\n')
            with self.assertRaises(SystemExit): settings.game.header_one(settings.game.Game(Path(d) / 'X'))
        for g in settings.game.all_games():   # none yet: a profile sets it only after a real-screen test recorded in its README (dm/games/README.md, Keys)
            self.assertEqual(g.get('framegen_tested', 'off'), 'off', f'{g.id}: framegen_tested on needs its real-screen test in the game\'s README; update this test with it')

    def test_caution_and_also_are_strict(self):
        t = build_table(row('DM_A', meta='caution=DM_GAME_FPS_MAX==120~Fast|always~Plain;also=DM_X_ON=1')
                        + row('DM_B', meta='also=platform:mac~DM_X_MAC=1')
                        + row('DM_C', meta='also=platform:mac~DM_X_MAC=1|console:switch1~DM_X_SW1=1'))
        self.assertEqual((t['DM_A']['caution'], t['DM_A']['also']), ('Plain', {'DM_X_ON': '1'}), 'the first clause that holds; also without a condition is always')
        self.assertNotIn('also', t['DM_B'], 'a condition that fails: no switch')
        self.assertEqual(t['DM_C']['also'], {'DM_X_SW1': '1'}, 'pipe-separated also clauses pick the first matching condition')
        for bad, why in [(row('DM_A', meta='also=DM_B=1') + row('DM_B'), 'a row sets'), (row('DM_A', 'choice', '1=One,2=Two', '1', 'also=DM_X=1'), 'for a toggle'),
                         (row('DM_A', meta='caution=always~' + 'x' * (settings.WHY_MAX + 1)), 'longer than'), (row('DM_A', meta='caution=Plain'), 'does not match'),
                         (row('DM_A', meta='also=DM_X'), 'does not match'), (row('DM_A', meta='caution=nonsense~Plain'), 'unknown condition')]:
            with self.subTest(why=why), self.assertRaises(SystemExit) as e:
                build_table(bad)
            self.assertIn(why, str(e.exception))

    def test_device_and_environment_rules(self):
        rows, mac = build(BOTW, 'nvn'), build('0100F2C0115B6000', 'nvn', 'mac')
        self.assertEqual(rows['DM_PAD_PRESS_TO_JOIN']['inactive'], [{'when': ['DM_PAD_MERGE=1'], 'why': 'All controllers are player 1 (env.txt)'}])
        capture = [{'when': ['DM_GPU_CAPTURE=*'], 'why': 'Off while GPU capture is on'}, {'when': ['capture:on'], 'why': 'Off while GPU capture is on'}]
        self.assertEqual(rows['DM_PSO_PREBUILD']['inactive'], capture)   # the capture profile opens no archive: the prebuild has none to build into
        self.assertNotIn('inactive', mac['DM_SW2'], 'the packer writes the Bluetooth key with every list (pack_app.py info_plist): nothing to grey')
        self.assertEqual(rows['DM_SHOW_FPS']['hint'], [{'when': ['DM_METAL_HUD=1'], 'why': 'The Performance HUD shows the frame rate too'}])
        self.assertFalse([r for r in rows['DM_FPS_TARGET'].get('inactive', ()) if r.get('option') == '120'], 'the 120 fps rule goes only where the option is offered')
        with patch.object(settings.game, 'header_one', lambda g, real=settings.game.header_one: real(g).replace('#define DM_GAME_FPS_MAX 60', '#define DM_GAME_FPS_MAX 120')):
            s = build(BOTW, 'nvn', 'mac')['DM_FPS_TARGET']
        self.assertIn({'option': '120', 'when': ['hz<120'], 'why': "This display can't show 120 Hz"}, s['inactive'])

    def test_rules_resolve_pack_terms_and_write_aliases(self):
        text = (row('DM_PRESENT_UPSCALE', 'choice', 'off=Standard,metalfx=MetalFX', 'off') + row('DM_X', meta='hint=DM_PRESENT_UPSCALE=metalfx~a|DM_PRESENT_UPSCALE!=off~b')
                + row('DM_Y', meta='inactive=DM_X=1&fixups:K/L~c|DM_X=1&!fixups:K~d|DM_X=1&gfxapi:nvn~e|DM_X=1&DM_GAME_FPS_TARGET==60~f') + row('DM_Z', meta='hint=DM_NOT_HERE=1~g', shown='always')
                + row('DM_NOT_HERE', shown='fixups:NEVER'))
        with patch.dict(os.environ, {'GFXAPI': 'gl'}):
            rows = build_table(text, fixups=('L',))
        self.assertEqual(rows['DM_X']['hint'], [{'when': ['DM_PRESENT_UPSCALE=metalfx/1'], 'why': 'a'}, {'when': ['DM_PRESENT_UPSCALE!=off/0'], 'why': 'b'}])   # nvn_upscale_pick.h up_parse's spellings
        self.assertEqual(rows['DM_Y']['inactive'], [{'when': ['DM_X=1'], 'why': 'c'}, {'when': ['DM_X=1'], 'why': 'd'}, {'when': ['DM_X=1'], 'why': 'f'}])   # e: not packed for NVN
        self.assertNotIn('hint', rows['DM_Z'], 'a rule on a setting this game does not list can never hold')

    def test_rules_are_strict(self):
        base = row('DM_A', 'choice', 'a=A,b=B', 'a') + row('DM_R', 'range', '0:1:0.1', '0')
        for meta, why in [('inactive=DM_NOPE=1~x', 'no row sets'), ('inactive=DM_A=c~x', 'never takes'), ('inactive=DM_R=2~x', 'never takes'), ('inactive=DM_R=lots~x', 'not a number'),
                          ('inactive=c:DM_A=a~x', 'option'), ('inactive=DM_A=a', 'does not match'), ('inactive=DM_A=a~', 'does not match'), ('inactive=DM_A=a~' + 'x' * 61, 'longer than'),
                          ('inactive=DM_A=a;inactive=DM_A=b~x', 'does not match'), ('hint=size>3~x', 'unknown hint term'), ('hide=DM_A=a', 'device terms'), ('hide=fixups:K', 'device term'),
                          ('inactive=fixups:K~x', 'only pack-time'), ('inactive=DM_GAME_FPS_TARGET=60~x', 'with =='), ('inactive=DM_A=*~x', 'never takes'),
                          ('inactive=DM_GPU_CAPTURE=1~x', 'only as set'), ('inactive=DM_PAD_MERGE=2~x', 'never takes'), ('hide=a:device:ipad', 'whole row')]:
            with self.subTest(meta=meta), self.assertRaises(SystemExit) as e:
                build_table(base + row('DM_X', 'choice', 'a=A,b=B', 'a', meta=meta))
            self.assertIn(why, str(e.exception))
        with self.assertRaises(SystemExit) as e:   # a range has no options to grey
            build_table(base + row('DM_X', 'range', '0:1:0.1', '0', meta='inactive=0:DM_A=a~x'))
        self.assertIn('option', str(e.exception))
        ok = build_table(base + row('DM_X', 'choice', 'a=A,b=B', 'a', meta='inactive=b:DM_A=b&device:iphone/ipad~x|DM_R=0.5~y;hint=DM_PAD_MERGE=1~z;hide=device:mac&hz>=120'))['DM_X']
        self.assertEqual((ok['inactive'], ok['hint'], ok['hide']), ([{'option': 'b', 'when': ['DM_A=b', 'device:iphone/ipad'], 'why': 'x'}, {'when': ['DM_R=0.5'], 'why': 'y'}],
                                                                   [{'when': ['DM_PAD_MERGE=1'], 'why': 'z'}], [{'when': ['device:mac', 'hz>=120']}]))

    def test_shows_rules(self):   # the value a greyed row shows while the host holds it there (Picture at Stretch under Ultrawide), the saved choice kept
        base = row('DM_A', 'choice', 'a=A,b=B', 'a') + row('DM_T')
        ok = build_table(base + row('DM_X', 'choice', 'a=A,b=B,c=C?fixups:NEVER', 'a', meta='inactive=DM_A=b&device:iphone~x;shows=b:DM_A=b&device:iphone'))['DM_X']
        self.assertEqual(ok['shows'], [{'option': 'b', 'when': ['DM_A=b', 'device:iphone']}])
        toggle = build_table(base + row('DM_X', meta='inactive=DM_A=b~x|DM_T=1~y;shows=1:DM_T=1'))['DM_X']
        self.assertEqual(toggle['shows'], [{'option': '1', 'when': ['DM_T=1']}], 'a toggle shows on or off')
        unoffered = build_table(base + row('DM_X', 'choice', 'a=A,b=B,c=C?fixups:NEVER', 'a', meta='inactive=DM_A=b~x;shows=c:DM_A=b'))['DM_X']
        self.assertNotIn('shows', unoffered, 'a value this game does not offer is left out, the greying stays')
        self.assertIn('inactive', unoffered)
        for meta, why in [('shows=b:DM_A=b', 'whole-row inactive rule'), ('inactive=a:DM_A=b~x;shows=b:DM_A=b', 'whole-row inactive rule'),
                          ('inactive=DM_A=b&DM_T=1~x;shows=b:DM_A=b', 'whole-row inactive rule'), ('inactive=DM_A=b~x;shows=DM_A=b', 'does not match'),
                          ('inactive=DM_A=b~x;shows=b:DM_A=b~x', 'does not match'), ('inactive=DM_A=b~x;shows=z:DM_A=b', 'option DM_X does not have'),
                          ('inactive=device:iphone~x;shows=b:device:iphone|device:ipad', 'shows names the value')]:
            with self.subTest(meta=meta), self.assertRaises(SystemExit) as e:
                build_table(base + row('DM_X', 'choice', 'a=A,b=B', 'a', meta=meta))
            self.assertIn(why, str(e.exception))
        with self.assertRaises(SystemExit) as e:   # a range has no option to show
            build_table(base + row('DM_X', 'range', '0:1:0.1', '0', meta='inactive=DM_A=b~x;shows=1:DM_A=b'))
        self.assertIn('option', str(e.exception))
        with self.assertRaises(SystemExit) as e:
            settings.rules('shows', 'b:DM_A=b~x', 1, 'DM_X', {'DM_X': ('choice', 'a=A,b=B'), 'DM_A': ('choice', 'a=A,b=B')})
        self.assertIn('no reason', str(e.exception))

    def test_greying_cycles_are_refused(self):   # two rows that grey each other could both stay greyed with no way out for the player
        for text in (row('DM_A', meta='inactive=DM_B=1~x') + row('DM_B', meta='inactive=DM_A=0~y'),
                     row('DM_A', meta='inactive=DM_B=1~x') + row('DM_B', meta='inactive=DM_C=1~y') + row('DM_C', meta='inactive=DM_A=1~z', shown='fixups:NEVER'),
                     row('DM_A', 'choice', 'a=A,b=B', 'a', meta='inactive=b:DM_A=a~x')):
            with self.subTest(text=text), self.assertRaisesRegex(SystemExit, 'cycle'):
                build_table(text)
        build_table(row('DM_A', meta='inactive=DM_B=1~x') + row('DM_B', meta='hint=DM_A=0~y'))   # a hint greys nothing
        self.assertIsNone(settings.greying_cycle({v: settings.rules('inactive', m, n, v, table) for n, (v, m, table) in enumerate(real_inactive(), 1)}), 'the real table')

    def test_dynamic_resolution_and_render_scale_together_need_a_rule(self):   # loader.c dm_fps_state_apply: below 100 % the render scale fixes the size
        with self.assertRaisesRegex(SystemExit, 'both Dynamic resolution and Render scale'):
            build(BOTW, 'nvn', fixups=('DYNAMIC_RESOLUTION', 'RENDER_SCALE'))
        text = row('DM_DYNAMIC_RESOLUTION', shown='fixups:DYNAMIC_RESOLUTION') + row('DM_RENDER_SCALE', 'range', '0.5:1.0:0.05', '1.0', shown='fixups:RENDER_SCALE')
        with self.assertRaisesRegex(SystemExit, 'both Dynamic resolution and Render scale'):
            build_table(text, fixups=('DYNAMIC_RESOLUTION', 'RENDER_SCALE'))
        ruled = row('DM_DYNAMIC_RESOLUTION', meta='inactive=DM_RENDER_SCALE!=1~Off below 100 % render scale', shown='fixups:DYNAMIC_RESOLUTION') + text.split('\n', 1)[1]
        self.assertIn('inactive', build_table(ruled, fixups=('DYNAMIC_RESOLUTION', 'RENDER_SCALE'))['DM_DYNAMIC_RESOLUTION'])

    def test_switchable_mods_only_with_the_mods_packed(self):   # mods.tsv beside the rewritten modules (build_ipa_from_nsp.py build_variants)
        def rows(roles, platform):
            with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn', 'SETTINGS_PLATFORM': platform}):
                if roles: (Path(tmp) / 'mods.tsv').write_text('# header\n' + ''.join(f'{r}\tsome mod\t3\n' for r in roles))
                return {s['env'] for s in settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')['settings']}
        self.assertFalse({'DM_MOD_FPS', 'DM_MOD_ULTRAWIDE'} & rows([], 'ios'))
        self.assertTrue({'DM_MOD_FPS', 'DM_MOD_ULTRAWIDE'} <= rows(['fps', 'ultrawide'], 'ios'))
        mac = rows(['fps', 'ultrawide'], 'mac')
        self.assertIn('DM_MOD_FPS', mac); self.assertNotIn('DM_MOD_ULTRAWIDE', mac, 'Ultrawide stretches the picture, which only the iPhone and iPad front end does')

    def test_ultrawide_for_the_games_own_camera(self):   # Breath of the Wild 1.9.0 / Tears of the Kingdom 1.4.3: the camera stubs declare CAMERA_ASPECT (patch_nso.py), no mod needed
        rows = build(BOTW, 'nvn', fixups=FRAME_STEP + ('CAMERA_ASPECT',))
        self.assertIn('DM_MOD_ULTRAWIDE', rows, 'the same Ultrawide row, no new one')
        self.assertEqual(rows['DM_MOD_ULTRAWIDE']['label'], 'Ultrawide')
        self.assertEqual(rows['DM_PICTURE_FIT']['inactive'], [{'when': ['DM_MOD_ULTRAWIDE=1', 'screen>=1.85'], 'why': 'Ultrawide always stretches the picture'}])
        self.assertNotIn('DM_MOD_ULTRAWIDE', build(BOTW, 'nvn', fixups=FRAME_STEP), 'a build without the camera stubs and no mod: no row')
        self.assertNotIn('DM_MOD_ULTRAWIDE', build(BOTW, 'nvn', 'mac', fixups=FRAME_STEP + ('CAMERA_ASPECT',)), 'the iPhone and iPad front end only')

    def test_any_of_several_shown_terms(self):   # / in the shown column: any of them; a term without a kind takes the one before it
        text = row('DM_A', shown='mods:ultrawide/fixups:K') + row('DM_B', shown='fixups:L/K') + row('DM_C', shown='fixups:L/M') + row('DM_D', shown='!fixups:L/K')
        got = build_table(text, fixups=('K',))
        self.assertTrue({'DM_A', 'DM_B'} <= set(got)); self.assertFalse({'DM_C', 'DM_D'} & set(got), '! negates the whole any')

    def test_frame_rate_as_the_present_interval(self):   # present_interval_choice: Persona 5 Royal's 30 / 60 (DM_PRESENT_INTERVAL game / display)
        p5r = build('01005CA01580E000', 'nvn')['DM_PRESENT_INTERVAL']
        self.assertEqual((p5r['label'], p5r['default'], p5r['options']), ('Frame rate', 'display', [['game', '30 fps'], ['display', '60 fps']]))   # on60: 60 in Balanced and Quality
        self.assertEqual(p5r.get('preset', {}).get('battery'), 'game', 'Battery Saver keeps 30')
        self.assertNotIn('DM_PRESENT_INTERVAL', build(BOTW, 'nvn'), 'a game without the profile key keeps its own interval')
        # The row offers 30 and 60 itself: a profile that also sets present_interval display would have the launcher's default override its tested 60, so it is refused
        with tempfile.TemporaryDirectory() as tmp:
            src = ROOT / 'dm/games/01005CA01580E000'; d = Path(tmp) / src.name; d.mkdir()
            (d / 'game.tsv').write_text((src / 'game.tsv').read_text(encoding='utf-8') + 'present_interval\tdisplay\n', encoding='utf-8')
            with self.assertRaisesRegex(SystemExit, 'leave present_interval at game'): settings.game.header_one(settings.game.Game(d))

    def test_defaults_follow_each_platform_host(self):
        # The <ios>|<mac> default form: nvn_rec.h rec_on is on on iOS and follows the profile on the Mac (DM_NVN_ENC_THREAD 1|DM_GAME_ENC_THREAD). A retired pso_mtl4 off in the
        # profile changes nothing: no row reads it
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp) / WONDER; d.mkdir()   # Wonder's profile with pso_mtl4 off
            (d / 'game.tsv').write_text((ROOT / 'dm/games' / WONDER / 'game.tsv').read_text(encoding='utf-8') + 'pso_mtl4\toff\n', encoding='utf-8')
            off = settings.game.Game(d)
            for gid, prof in ((BOTW, None), (WONDER, None), (WONDER, off)):
                with self.subTest(game=gid, pso_mtl4='off' if prof else 'default'), patch.object(settings.game, 'load', side_effect=lambda i, prof=prof, real=settings.game.load: prof or real(i)):
                    ios, mac = build(gid, 'nvn', 'ios'), build(gid, 'nvn', 'mac')
                    self.assertEqual((ios['DM_NVN_ENC_THREAD']['default'], mac['DM_NVN_ENC_THREAD']['default']), ('1', '0'))
                    self.assertNotIn('DM_PSO_MTL4', ios); self.assertNotIn('DM_PSO_MTL4', mac)
                    self.assertEqual((ios['DM_PSO_PREBUILD']['default'], mac['DM_PSO_PREBUILD']['default']), ('1', '1'))

    def test_console_mode_defaults_to_handheld_for_a_switch_2_game_on_ios(self):
        # DM_OPMODE 0?console:switch2&!profile:op_mode,DM_GAME_OPMODE|DM_GAME_OPMODE: the iPhone and iPad list only; the host's own DM_GAME_OPMODE (game.py) stays docked
        OOT, GALAXY = '0400486024DEC000', '0100346017304000'   # Ocarina of Time (Switch 2, no op_mode); Super Mario Galaxy (Switch 1, op_mode handheld)
        for gid, ios, mac in [(OOT, '0', '1'), (BOTW, '1', '1'), (GALAXY, '0', '0')]:
            with self.subTest(game=gid):
                self.assertEqual((build(gid, 'nvn', 'ios')['DM_OPMODE']['default'], build(gid, 'nvn', 'mac')['DM_OPMODE']['default']), (ios, mac))
        self.assertIn('#define DM_GAME_OPMODE 1', settings.game.header_one(settings.game.load(OOT)), 'the host keeps docked as its own default')
        for op_mode, ios in [('console', '1'), ('handheld', '0')]:   # a Switch 2 profile that sets op_mode keeps it
            with self.subTest(op_mode=op_mode), tempfile.TemporaryDirectory() as tmp:
                d = Path(tmp) / OOT; d.mkdir()
                (d / 'game.tsv').write_text((ROOT / 'dm/games' / OOT / 'game.tsv').read_text(encoding='utf-8') + f'op_mode\t{op_mode}\n', encoding='utf-8')
                with patch.object(settings.game, 'load', return_value=settings.game.Game(d)):
                    self.assertEqual((build(OOT, 'nvn', 'ios')['DM_OPMODE']['default'], build(OOT, 'nvn', 'mac')['DM_OPMODE']['default']), (ios, ios))
        with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):   # the sdk module decides the console
            (Path(tmp) / 'sdk.patched.bin').write_bytes(b'\0' * 64 + b'nnSdk spec: Ounce ' + b'\0' * 16)
            os.environ.pop('SETTINGS_PLATFORM', None)
            self.assertEqual({s['env']: s for s in settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')['settings']}['DM_OPMODE']['default'], '0')

    def test_conditional_defaults(self):   # <value>?<cond>&<cond>,...,<value>: the first whose conditions hold; ! negates one
        choice = lambda default: build_table(row('DM_X', 'choice', '1=One,2=Two,3=Three', default))['DM_X']['default']
        self.assertEqual(choice('2?console:switch2,3?platform:ios&!profile:op_mode,1'), '3')   # Breath of the Wild: Switch 1, no op_mode
        self.assertEqual(choice('2?console:switch1&profile:title_id,1'), '2')
        self.assertEqual(choice('2?platform:mac,1|3'), '1')
        for default in ('2?console:switch2', '2?console:switch2,1?always', ',1', '2?,1', '?always,1'):
            with self.subTest(default=default), self.assertRaisesRegex(SystemExit, 'conditional default'):
                choice(default)
        for default, error in (('2?console:switch3,1', 'console is switch1 or switch2'), ('2?profile:,1', 'profile:<key>'), ('2?weather:sunny,1', 'unknown condition')):
            with self.subTest(default=default), self.assertRaisesRegex(SystemExit, error):
                choice(default)

    def test_unknown_platform_is_rejected(self):
        with self.assertRaisesRegex(SystemExit, 'SETTINGS_PLATFORM must be ios or mac'):
            build(WONDER, 'nvn', 'mca')

    def test_malformed_platform_defaults_are_rejected(self):
        for default in ('1|', '|0', '1|0|1'):
            with self.subTest(default=default), tempfile.TemporaryDirectory() as tmp:
                row = '\t'.join(('DM_X', 'toggle', '-', default, 'always', 'Game', 'X')) + '\n'
                (Path(tmp) / 'settings.tsv').write_text(row, encoding='utf-8')
                with patch.object(settings, 'HERE', Path(tmp)), patch.object(settings.nacp, 'languages', return_value=['en-US']), \
                        self.assertRaisesRegex(SystemExit, 'platform default'):
                    settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')

    def test_meta_fields_and_the_schema_version(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US', 'ja']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
            (Path(tmp) / 'main.fixups.tsv').write_text('# RENDER_SCALE\t1\n')   # the render scale row's condition
            listed = settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')
        rows = {s['env']: s for s in listed['settings']}
        self.assertEqual(listed['schema'], 1)
        self.assertEqual([e for e, s in rows.items() if s.get('level') == 'basic'], ['DM_OPMODE', 'DM_LANG', 'DM_PICTURE_FIT', 'DM_SHOW_FPS', 'DM_TOUCH_SIZE', 'DM_TOUCH_OPACITY', 'DM_TOUCH_HAPTICS', 'DM_RUMBLE', 'DM_SW2'])   # the quick tiles (presets-first §5)
        self.assertFalse([e for e, s in rows.items() if s.get('level') == 'basic' and 'preset' in s], 'no preset moves a quick tile')
        self.assertEqual((listed['presets'], listed['moves']['battery'][:2]), (['battery', 'balanced', 'quality'], ['DM_FPS_TARGET', 'DM_RENDER_SCALE']))
        self.assertEqual(rows['DM_RUMBLE_GAIN']['needs'], 'DM_RUMBLE=1')
        self.assertFalse({'level', 'needs'} & set(rows['DM_METAL_HUD']), 'a row without meta has no optional fields')

    def test_console_from_the_sdk_modules_build_spec(self):   # loader.c dm_sdk_ounce: the Switch 2's sdk says "spec: Ounce"; the title ID only when there is no sdk module
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(settings.console('0400486024DEC000', tmp), 'switch2')
            self.assertEqual(settings.console(BOTW, tmp), 'switch1')
            (Path(tmp) / 'sdk.gates.bin').write_bytes(b'\0' * 64)   # the rewriter's side file, sorted before the module: not read
            (Path(tmp) / 'sdk.patched.bin').write_bytes(b'\0' * 64 + b'nnSdk spec: NX ' + b'\0' * 16)
            self.assertEqual(settings.console('0400486024DEC000', tmp), 'switch1')   # the module wins over the title ID
            (Path(tmp) / 'sdk.patched.bin').write_bytes(b'\0' * 64 + b'nnSdk spec: Ounce ' + b'\0' * 16)
            self.assertEqual(settings.console(BOTW, tmp), 'switch2')
            with patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                self.assertEqual(settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')['console'], 'switch2')

    def test_presets_resolve_to_each_rows_values(self):
        """preset: Battery and Quality's value per row (Balanced is the defaults), def resolved to the game's default, written for every preset"""
        rows = build(BOTW, 'nvn', fixups=('RENDER_SCALE',), mods=('fps',))
        fps, scale, up, aa, sharpen = (rows[v]['preset'] for v in ('DM_FPS_TARGET', 'DM_RENDER_SCALE', 'DM_PRESENT_UPSCALE', 'DM_POST_AA', 'DM_PRESENT_SHARPEN'))
        self.assertEqual(fps, {'battery': '30', 'quality': rows['DM_FPS_TARGET']['default'], 'performance': rows['DM_FPS_TARGET']['default']})   # 120 where not offered: the default   # Quality keeps the tested frame rate
        self.assertEqual((scale, up, aa), ({'battery': '0.75', 'quality': '1.0', 'performance': '1.0'}, {'battery': 'off', 'quality': 'metalfx', 'performance': 'off'}, {'battery': 'edge', 'quality': 'edge', 'performance': 'off'}))
        self.assertEqual(sharpen, {'battery': '0', 'quality': rows['DM_PRESENT_SHARPEN']['default'], 'performance': rows['DM_PRESENT_SHARPEN']['default']})
        self.assertNotIn('preset', rows['DM_MOD_FPS'], 'the High frame rate mod is a quick tile (P2)')
        lp = rows['DM_LOW_POWER_CAP']   # Low Power Mode at 30 fps: off by default; automatic (greyed, shown on) at 30 fps, which the Battery preset sets
        self.assertEqual(lp['default'], '0')
        self.assertNotIn('preset', lp)
        self.assertIn('DM_FPS_TARGET=30', str(lp.get('inactive')))
        self.assertIn('1', str(lp.get('shows')))
        for v in ('DM_OPMODE', 'DM_LANG', 'DM_RUMBLE', 'DM_PRESENT_SNAP', 'DM_PSO_MTL4', 'DM_METAL_HUD'):
            self.assertNotIn('preset', rows.get(v, {}), f'{v}: no preset touches it')
        dr = build('010056B015FE8000', 'nvn', fixups=('DYNAMIC_RESOLUTION',))['DM_DYNAMIC_RESOLUTION']['preset']   # NieR:Automata's dynamic resolution
        self.assertEqual(dr, {'battery': '1', 'quality': '0', 'performance': '1'})
        oot = build('0400486024DEC000', 'nvn', fixups=('DYNAMIC_RESOLUTION',))['DM_DYNAMIC_RESOLUTION']   # the profile's preset row: off in Performance only; on in Balanced (the default) and Battery Saver
        self.assertEqual((oot['default'], oot['preset']), ('1', {'battery': '1', 'quality': '0', 'performance': '0'}))
        hades = build('0100A00019DE0000', 'nvn', fixups=('RENDER_SCALE',))['DM_RENDER_SCALE']['preset']   # Hades II: its HUD scales with it
        self.assertEqual((hades['battery'], hades['performance']), ('1.0', '1.0'))
        with self.assertRaises(SystemExit) as e:
            build_table(row('DM_X', meta='level=basic;preset=battery:1'))
        self.assertIn('quick tile', str(e.exception))
        t = build_table(row('DM_A', 'choice', '1=One,2=Two?platform:mac', '1', 'preset=quality:2') + row('DM_B', 'toggle', 'on/off', '1', 'preset=battery:off')
                        + row('DM_C', 'range', '0.5:1:0.05', '1', 'preset=battery:0.5'))
        self.assertEqual(t['DM_A']['preset'], {'battery': '1', 'quality': '1', 'performance': '1'}, 'an option this game does not offer, and a preset not named: the default')
        self.assertEqual((t['DM_B']['preset'], t['DM_C']['preset']), ({'battery': 'off', 'quality': 'on', 'performance': 'on'}, {'battery': '0.5', 'quality': '1', 'performance': '1'}))
        for bad, why in [(row('DM_X', meta='preset=eco:1'), 'unknown preset'), (row('DM_X', meta='preset=battery:1,battery:0'), 'twice'),
                         (row('DM_X', meta='preset=battery:2'), 'never takes'), (row('DM_X', 'range', '0.5:1:0.05', '1', 'preset=battery:0.25'), 'never takes'),
                         (row('DM_X', 'range', '0.5:1:0.05', '1', 'preset=battery:low'), 'not a number'), (row('DM_X', 'choice', 'languages', 'en-US', 'preset=battery:ja'), 'only def')]:
            with self.subTest(why=why), self.assertRaises(SystemExit) as e:
                build_table(bad)
            self.assertIn(why, str(e.exception))

    def test_meta_is_strict(self):
        self.assertEqual(settings.meta('level=basic; needs=DM_RUMBLE=1', 1), {'level': 'basic', 'needs': 'DM_RUMBLE=1'})
        self.assertEqual(settings.meta('', 1), {})
        for bad, why in [('colour=red', 'unknown meta key'), ('level', 'unknown meta key'), ('level=basic;level=basic', 'twice'),
                         ('level=advanced', 'does not match'), ('needs=DM_RUMBLE', 'does not match'), ('needs=rumble=1', 'does not match'),
                         ('preset=battery', 'does not match'), ('preset=battery:1;preset=quality:0', 'twice'), ('preset=Battery:1', 'does not match')]:
            with self.subTest(bad=bad), self.assertRaises(SystemExit) as e:
                settings.meta(bad, 1)
            self.assertIn(why, str(e.exception))

    def test_meta_keys_agree_with_the_docs_and_the_schema(self):
        """A key is added in settings.py's META, docs/frontends.md and docs/launcher.schema.json together"""
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        fields = schema['$defs']['setting']['properties']
        docs = (ROOT / 'docs/frontends.md').read_text(encoding='utf-8')
        for key in settings.META:
            with self.subTest(key=key):
                self.assertIn(key, fields)
                self.assertNotIn(key, schema['$defs']['setting']['required'], 'a meta field is optional')
                self.assertRegex(docs, rf'- `{key}` \(optional\)')
        self.assertEqual(schema['properties']['schema']['const'], settings.SCHEMA)

    def test_written_lists_follow_the_schema(self):
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        for gid, api, platform in [(BOTW, 'nvn', None), (BOTW, 'nvn', 'mac'), (WONDER, 'nvn', None), ('0100535012974000', 'vulkan', 'mac')]:
            for fixups, mods in (((), ()), (('FPS_STATE_OFF', 'RENDER_SCALE'), ('fps', 'ultrawide'))):   # with the rows the rewriter table and the mods bring, and their rules
                with self.subTest(gid=gid, platform=platform, fixups=fixups), tempfile.TemporaryDirectory() as tmp, \
                        patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': api, **({'SETTINGS_PLATFORM': platform} if platform else {})}):
                    (Path(tmp) / 'main.fixups.tsv').write_text(''.join(f'# {k}\t1\n' for k in fixups))
                    (Path(tmp) / 'mods.tsv').write_text('# header\n' + ''.join(f'{r}\tsome mod\t3\n' for r in mods))
                    self.assertEqual(conforms(settings.build(gid, tmp, Path(tmp) / 'control.nacp'), schema, schema), [])
        rule = {'option': 'metalfx', 'when': ['DM_PICTURE_FIT=stretch'], 'why': 'x'}
        row = {'env': 'DM_X', 'kind': 'toggle', 'section': 'Game', 'label': 'X', 'note': '', 'default': '1', 'on': '1', 'off': '0'}
        self.assertEqual(conforms({'game': BOTW, 'settings': [{**row, 'inactive': [rule], 'hint': [rule], 'hide': [{'when': ['device:ipad']}], 'shows': [{'option': '1', 'when': ['device:ipad']}]}]}, schema, schema), [])
        for bad in ({'inactive': [{'when': ['device:ipad']}]}, {'hint': [{'why': 'x'}]}, {'hide': [{}]}, {'inactive': rule}, {'shows': [{'when': ['device:ipad']}]}, {'shows': [{'option': 1, 'when': ['device:ipad']}]}):
            with self.subTest(bad=bad):
                self.assertNotEqual(conforms({'game': BOTW, 'settings': [{**row, **bad}]}, schema, schema), [])

    def test_schema_1_takes_new_sections_but_not_new_kinds(self):
        """A section is a heading a reader draws by its name, so a new one stays schema 1; a new kind would not"""
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        row = {'env': 'DM_X', 'kind': 'toggle', 'section': 'Picture', 'label': 'X', 'note': '', 'default': '1', 'on': '1', 'off': '0'}
        self.assertEqual(conforms({'schema': 1, 'game': BOTW, 'settings': [row]}, schema, schema), [])
        self.assertNotEqual(conforms({'schema': 1, 'game': BOTW, 'settings': [{**row, 'kind': 'slider'}]}, schema, schema), [])

    def test_a_preset_switch_no_row_sets_draws_its_chip(self):   # Donkey Kong Bananza: Battery Saver holds its own controller at 30 (DM_FPS_CTL=hold30, hle_fctl.c), no row
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        def listed(gid):
            with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                os.environ.pop('SETTINGS_PLATFORM', None)
                return settings.build(gid, tmp, Path(tmp) / 'control.nacp')
        bz = listed('040074A01BF12000')
        self.assertIn('battery', bz['presets'])
        self.assertEqual(bz['preset_env'], {'battery': {'DM_FPS_CTL': 'hold30', 'DM_DRS_LOWEST': '1', 'DM_BNZ_NDSR_RATE': '1', 'DM_BNZ_CUBE_INTERVAL': '16'}, 'quality': {'DM_NVN_PASS_ALT': '0', 'DM_NVN_CUBE_ALT': '0', 'DM_NVN_UP_BILINEAR': '0', 'DM_DRS_GPU_SCALE': '0', 'DM_NVN_LOSSY': '0'}})   # Battery Saver holds 30; Quality draws the visibility view and the environment cube every frame (no stale-depth keep), its upscaler by MetalFX (no bilinear stretch), and every render target lossless (every game's Quality)
        for sw in ('DM_NVN_UP_BILINEAR', 'DM_NVN_CUBE_ALT'): self.assertNotIn(sw, {r['env'] for r in bz['settings']})   # no new row: the profile key turns it on, the Quality preset off
        self.assertEqual(sorted(e for e in bz['moves']['battery'] if not any(r['env'] == e for r in bz['settings'])), ['DM_BNZ_CUBE_INTERVAL', 'DM_BNZ_NDSR_RATE', 'DM_DRS_LOWEST', 'DM_FPS_CTL'])   # it moves only those switches beside the rows
        for sw in ('DM_FPS_CTL', 'DM_DRS_LOWEST', 'DM_BNZ_NDSR_RATE', 'DM_BNZ_CUBE_INTERVAL'):
            self.assertNotIn(sw, {r['env'] for r in bz['settings']})   # no new row
            self.assertNotIn(sw, bz['moves'].get('quality', []))
        self.assertEqual(conforms(bz, schema, schema), [])
        self.assertNotIn('balanced', bz['preset_env'])   # Balanced is the tested defaults: the headroom rules, no hold
        self.assertEqual(listed(WONDER).get('preset_env'), {'quality': {'DM_NVN_LOSSY': '0'}})   # a game without one of its own: only every game's Quality switch (HOST_PRESET_ENV)
        self.assertEqual(listed(BOTW)['preset_env'], {'battery': {'DM_BOTW_SHADOW': '720', 'DM_BOTW_TEX_LODBIAS': '1'}, 'quality': {'DM_NVN_LOSSY': '0'}})   # Breath of the Wild: Battery Saver's picture trades (its patches.py); GPU headroom off (2026-11-23), so Quality has only every game's switch (HOST_PRESET_ENV)

    def test_battery_saver_holds_the_lowest_resolution(self):   # open list item 7: Battery Saver = 30 fps + the lowest resolution (nvn_drs_gpu.h hold, DM_DRS_LOWEST=1)
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        def listed(gid, fixups=()):
            with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                os.environ.pop('SETTINGS_PLATFORM', None)
                (Path(tmp) / 'main.fixups.tsv').write_text(''.join(f'# {k}\t1\n' for k in fixups))
                return settings.build(gid, tmp, Path(tmp) / 'control.nacp')
        oot = listed('0400486024DEC000', ('DYNAMIC_RESOLUTION',))
        self.assertEqual(oot['preset_env'], {'battery': {'DM_DRS_LOWEST': '1', 'DM_OOT_CROWD': '63'}, 'quality': {'DM_NVN_CUBE_ALT': '0', 'DM_NVN_LOSSY': '0', 'DM_NVN_UP_RCAS': '0', 'DM_OOT_CROWD': '0'}})   # Battery Saver holds the lowest level and max crowd throttle; Quality restores full cube, lossless targets, MetalFX, and stock crowds
        self.assertIn('battery', oot['presets'])
        self.assertIn('DM_DRS_LOWEST', oot['moves']['battery'])
        for p in ('quality', 'performance', 'balanced'): self.assertNotIn('DM_DRS_LOWEST', oot['moves'].get(p, []))
        self.assertNotIn('DM_DRS_LOWEST', {r['env'] for r in oot['settings']})   # no new row (few settings)
        dr = next(r for r in oot['settings'] if r['env'] == 'DM_DYNAMIC_RESOLUTION')   # the hold needs the game's dynamic resolution, which Battery Saver keeps on
        self.assertEqual((dr['default'], dr['preset']['battery']), ('1', '1'))
        self.assertEqual(conforms(oot, schema, schema), [])
        bz = listed('040074A01BF12000')
        self.assertEqual(bz['preset_env']['battery'].get('DM_DRS_LOWEST'), '1')
        self.assertEqual(bz['preset_env']['quality'].get('DM_DRS_GPU_SCALE'), '0')   # Quality: the controller off, so no hold either
        # negative controls: games without the line give no hold; a profile may not ask the hold off (only 1), nor give it to another preset's value set
        for gid in (WONDER, BOTW): self.assertNotIn('DM_DRS_LOWEST', str(listed(gid).get('preset_env', {})))
        self.assertEqual(settings.PRESET_ENV['DM_DRS_LOWEST'], {'1'})

    def test_upscaler_rcas_and_oot_crowd_presets(self):   # DM_NVN_UP_RCAS=0 (Quality restores MetalFX) and DM_OOT_CROWD=63/0 (Battery Saver / Quality)
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        self.assertEqual(settings.PRESET_ENV['DM_NVN_UP_RCAS'], {'0'})
        self.assertEqual(settings.PRESET_ENV['DM_OOT_CROWD'], {'0', '63'})

        def listed(gid, fixups=(), extra=''):
            with tempfile.TemporaryDirectory() as tmp:
                d = Path(tmp) / gid; d.mkdir()
                (d / 'game.tsv').write_text((ROOT / 'dm/games' / gid / 'game.tsv').read_text(encoding='utf-8') + extra, encoding='utf-8')
                with patch.object(settings.game, 'load', return_value=settings.game.Game(d)), patch.object(settings.nacp, 'languages', return_value=['en-US']), \
                        patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                    os.environ.pop('SETTINGS_PLATFORM', None)
                    (Path(tmp) / 'main.fixups.tsv').write_text(''.join(f'# {k}\t1\n' for k in fixups))
                    return settings.build(gid, tmp, Path(tmp) / 'control.nacp')

        oot = listed('0400486024DEC000', ('DYNAMIC_RESOLUTION',))
        self.assertEqual(conforms(oot, schema, schema), [])
        self.assertEqual(oot['preset_env']['battery'].get('DM_OOT_CROWD'), '63')
        self.assertEqual(oot['preset_env']['quality'].get('DM_OOT_CROWD'), '0')
        self.assertEqual(oot['preset_env']['quality'].get('DM_NVN_UP_RCAS'), '0')
        self.assertNotIn('DM_NVN_UP_RCAS', oot['preset_env'].get('battery', {}))
        oot_envs = {r['env'] for r in oot['settings']}
        self.assertNotIn('DM_NVN_UP_RCAS', oot_envs)
        self.assertNotIn('DM_OOT_CROWD', oot_envs)

        for gid in ('0400C3F00006E000', '0400E88025B1A000'):   # Mario Kart World and Star Fox
            out = listed(gid)
            self.assertEqual(conforms(out, schema, schema), [], gid)
            self.assertEqual(out['preset_env']['quality'].get('DM_NVN_UP_RCAS'), '0', gid)
            self.assertNotIn('DM_NVN_UP_RCAS', out['preset_env'].get('battery', {}), gid)
            self.assertNotIn('DM_NVN_UP_RCAS', {r['env'] for r in out['settings']}, gid)

        for bad in ('preset\tquality\tDM_NVN_UP_RCAS=1\n', 'preset\tbattery\tDM_OOT_CROWD=55\n', 'preset\tbattery\tDM_OOT_CROWD=99\n'):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                listed('0400486024DEC000', ('DYNAMIC_RESOLUTION',), bad)

    def test_battery_saver_may_draw_call_site_passes_every_other_frame(self):   # DM_NVN_PASS_ALT_LR=1, a preset's switch alone: off unless a profile's preset row sets it (pass_alternate_sites)
        self.assertEqual(settings.PRESET_ENV['DM_NVN_PASS_ALT_LR'], {'1'})
        OOT = '0400486024DEC000'
        def listed(extra):
            with tempfile.TemporaryDirectory() as tmp:
                d = Path(tmp) / OOT; d.mkdir()
                (d / 'game.tsv').write_text((ROOT / 'dm/games' / OOT / 'game.tsv').read_text(encoding='utf-8') + extra, encoding='utf-8')
                with patch.object(settings.game, 'load', return_value=settings.game.Game(d)), patch.object(settings.nacp, 'languages', return_value=['en-US']), \
                        patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                    os.environ.pop('SETTINGS_PLATFORM', None)
                    (Path(tmp) / 'main.fixups.tsv').write_text('# DYNAMIC_RESOLUTION\t1\n')
                    return settings.build(OOT, tmp, Path(tmp) / 'control.nacp')
        on = listed('preset\tbattery\tDM_NVN_PASS_ALT_LR=1\n')
        self.assertEqual(on['preset_env']['battery'].get('DM_NVN_PASS_ALT_LR'), '1')
        for p in ('quality', 'balanced'): self.assertNotIn('DM_NVN_PASS_ALT_LR', on['preset_env'].get(p, {}))
        self.assertNotIn('DM_NVN_PASS_ALT_LR', {r['env'] for r in on['settings']})   # no new row (few settings)
        with self.assertRaises(SystemExit): listed('preset\tbattery\tDM_NVN_PASS_ALT_LR=0\n')   # only 1: off is the host's default

    def test_luigis_mansion_3_quality_keeps_the_30_fps_budgets(self):   # DM_LM3_DRS60=0 (its patches.py drs60): Quality's full picture at 60; Balanced and Battery Saver take the default, 1
        self.assertEqual(settings.PRESET_ENV['DM_LM3_DRS60'], {'0'})
        with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
            os.environ.pop('SETTINGS_PLATFORM', None)
            out = settings.build('0100DCA0064A6000', tmp, Path(tmp) / 'control.nacp')
        self.assertEqual(out['preset_env']['quality'].get('DM_LM3_DRS60'), '0')
        self.assertNotIn('DM_LM3_DRS60', str({p: v for p, v in out['preset_env'].items() if p != 'quality'}))
        self.assertNotIn('DM_LM3_DRS60', {r['env'] for r in out['settings']})   # no new row (few settings)
        self.assertEqual(out['presets'], ['battery', 'balanced', 'quality'])

    def test_battery_saver_may_move_console_mode_to_handheld(self):   # settings.py TILE_PRESETS: the one quick tile a profile's preset row may move (NX18-X2.0 s1-ghidra P1)
        self.assertEqual(settings.TILE_PRESETS, {'DM_OPMODE': {'battery': {'0'}}})
        def listed(gid, extra=''):
            with tempfile.TemporaryDirectory() as tmp:
                d = Path(tmp) / gid; d.mkdir()
                (d / 'game.tsv').write_text((ROOT / 'dm/games' / gid / 'game.tsv').read_text(encoding='utf-8') + extra, encoding='utf-8')
                with patch.object(settings.game, 'load', return_value=settings.game.Game(d)), patch.object(settings.nacp, 'languages', return_value=['en-US']), \
                        patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                    os.environ.pop('SETTINGS_PLATFORM', None)
                    return settings.build(gid, tmp, Path(tmp) / 'control.nacp')
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        for gid in ('01006A800016E000', '0100152000022000', '010074F013262000', '010069C01AB82000', '0100B04011742000'):   # Smash, MK8D, XC3, SMT V, MHR
            with self.subTest(gid=gid):
                out = listed(gid); rows = {r['env']: r for r in out['settings']}
                op = rows['DM_OPMODE']
                self.assertEqual((op['default'], op['preset'], op.get('level')), ('1', {'battery': '0', 'quality': '1', 'performance': '1'}, 'basic'))   # Handheld in Battery Saver; Balanced, Quality docked; still a quick tile
                self.assertIn('battery', out['presets']); self.assertIn('DM_OPMODE', out['moves']['battery'])
                self.assertNotIn('DM_OPMODE', out['moves'].get('quality', []))
                self.assertNotIn('DM_OPMODE', str(out.get('preset_env', {})))   # the row itself moves: no host switch beside it
                self.assertEqual(conforms(out, schema, schema), [])
        lm3 = {r['env']: r for r in listed('0100DCA0064A6000')['settings']}
        self.assertNotIn('preset', lm3['DM_OPMODE'], 'a game without the profile row: no preset touches Console mode')
        smash = '01006A800016E000'
        for bad in ('preset\tquality\tDM_OPMODE=0\n', 'preset\tbattery\tDM_OPMODE=1\n', 'preset\tbattery\tDM_LANG=ja\n', 'preset\tbattery\tDM_RUMBLE=0\n'):
            with self.subTest(bad=bad), self.assertRaises(SystemExit) as e: listed(smash, bad)   # only Handheld, only in Battery Saver, only Console mode
            self.assertIn('a row no preset moves', str(e.exception))

    def test_quality_never_gets_lossy_compression(self):   # DM_NVN_LOSSY (nvn_mtl.m lossy_why): on by default (Battery Saver, Balanced, Custom), 0 in every game's Quality (HOST_PRESET_ENV)
        self.assertEqual(settings.HOST_PRESET_ENV, {'quality': {'DM_NVN_LOSSY': '0'}})
        self.assertEqual(settings.PRESET_ENV['DM_NVN_LOSSY'], {'0'})   # a profile may only take it off, never on: on is the host's default
        def listed(gid, host_env=None):
            with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}), \
                    patch.dict(settings.HOST_PRESET_ENV, host_env if host_env is not None else settings.HOST_PRESET_ENV, clear=host_env is not None):
                os.environ.pop('SETTINGS_PLATFORM', None)
                (Path(tmp) / 'main.fixups.tsv').write_text('# DYNAMIC_RESOLUTION\t1\n')
                return settings.build(gid, tmp, Path(tmp) / 'control.nacp')
        seen_quality = 0
        for g in settings.game.all_games():
            gid = g.id
            try: out = listed(gid)
            except SystemExit: continue   # a profile this list cannot be written for here (its own tests cover it)
            penv = out.get('preset_env', {})
            if 'quality' in out['presets']:
                seen_quality += 1
                self.assertEqual(penv['quality'].get('DM_NVN_LOSSY'), '0', f'{gid}: Quality keeps every render target lossless')
                self.assertIn('DM_NVN_LOSSY', out['moves']['quality'])
            for p in ('battery', 'balanced', 'performance'): self.assertNotIn('DM_NVN_LOSSY', penv.get(p, {}), f'{gid}: {p} keeps the host default, lossy where the rule allows')
            self.assertNotIn('DM_NVN_LOSSY', {r['env'] for r in out['settings']}, 'no new row (few settings)')
            self.assertEqual(out['presets'], listed(gid, {})['presets'], f'{gid}: the switch draws no chip of its own')
        self.assertGreater(seen_quality, 0)

    def test_battery_saver_takes_the_720p_display_class(self):   # Fire Emblem Fortune's Weave: DM_VI_BUFMAX=720 (hle_vi.c buf_max_cap), a preset's switch alone, no row (s2-ghidra P1)
        def listed(gid):
            with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                os.environ.pop('SETTINGS_PLATFORM', None)
                (Path(tmp) / 'main.fixups.tsv').write_text('')
                return settings.build(gid, tmp, Path(tmp) / 'control.nacp')
        fe = listed('04007EF01F8AE000')
        self.assertEqual(fe['preset_env']['battery'].get('DM_VI_BUFMAX'), '720')
        self.assertIn('DM_VI_BUFMAX', fe['moves']['battery'])
        self.assertNotIn('DM_VI_BUFMAX', {r['env'] for r in fe['settings']})   # no new row (few settings)
        self.assertNotIn('DM_VI_BUFMAX', str(listed('040074A01BF12000').get('preset_env', {})))   # a game without the line keeps the host's answer
        self.assertIn('720', settings.PRESET_ENV['DM_VI_BUFMAX'])
        # Balanced (the defaults): the host's 1920x1080 answer with the game rendering 640x360 into it (its patches.py DM_FE_DLSS_3X, on by default) and MetalFX's spatial scaler
        # for the stretch (present_upscale metalfx); Quality takes 960x540 again (DM_FE_DLSS_3X=0) with no cap
        self.assertEqual(fe['preset_env']['quality'].get('DM_VI_BUFMAX'), '0')
        self.assertEqual(fe['preset_env']['quality'].get('DM_FE_DLSS_3X'), '0')
        for p in ('battery', 'balanced'): self.assertNotIn('DM_FE_DLSS_3X', fe['preset_env'].get(p, {}))
        self.assertNotIn('DM_FE_DLSS_3X', {r['env'] for r in fe['settings']})   # no new row (few settings)
        self.assertEqual(settings.game.Game(settings.game.find_dir('04007EF01F8AE000')).get('vi_bufmax', 'off'), 'off', 'Balanced keeps the host\'s answer')
        up = next(r for r in fe['settings'] if r['env'] == 'DM_PRESENT_UPSCALE')
        self.assertEqual((up['default'], up['preset']['battery'], up['preset']['quality']), ('metalfx', 'off', 'metalfx'))
        bz = next(r for r in listed('040074A01BF12000')['settings'] if r['env'] == 'DM_PRESENT_UPSCALE')
        self.assertEqual(bz['default'], 'off')   # every other game: Standard by default, as before

    def test_render_base_goes_into_the_render_scale_row(self):
        schema = json.loads((ROOT / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        for gid, base in [(BOTW, {'docked': [1600, 900], 'handheld': [1280, 720]}), (WONDER, None)]:   # Breath of the Wild's note; Wonder's profile has none
            with self.subTest(gid=gid), tempfile.TemporaryDirectory() as tmp, \
                    patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                (Path(tmp) / 'main.fixups.tsv').write_text('# RENDER_SCALE\t1\n')   # the render scale row's condition
                listed = settings.build(gid, tmp, Path(tmp) / 'control.nacp')
            self.assertEqual({s['env']: s for s in listed['settings']}['DM_RENDER_SCALE'].get('base'), base)
            self.assertEqual(conforms(listed, schema, schema), [])
        for bad in ('1600x900', '1600x900 1280', 'big small', '1600x900x3 1280x720', 'a1600x900 1280x720', '1600x900 1280x720 640x360'):
            with self.subTest(bad=bad):
                profile = type('Profile', (), {'id': BOTW, 'get': lambda self, key, default='', bad=bad: bad})()
                with self.assertRaises(SystemExit): settings.render_base(profile)

    def test_render_scale_reaches_the_stubs_largest_scale(self):
        """The rewriter writes a render-scale stub's largest scale as RENDER_SCALE: 1 keeps the table's range (a stub that only lowers the size), 3 raises its top (Hades II)"""
        for value, top in (('1', 1.0), ('3', 3.0)):
            with self.subTest(value=value), tempfile.TemporaryDirectory() as tmp, \
                    patch.object(settings.nacp, 'languages', return_value=['en-US']), patch.dict(os.environ, {'GFXAPI': 'nvn'}):
                (Path(tmp) / 'main.fixups.tsv').write_text(f'# RENDER_SCALE\t{value}\n')
                row = {s['env']: s for s in settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')['settings']}['DM_RENDER_SCALE']
            self.assertEqual((row['min'], row['max']), (0.5, top))

    def test_game_upscaler_defaults_to_metalfx_on_both_platforms(self):
        for gid in ('040074A01BF12000', '0400486024DEC000'):
            for platform in ('ios', 'mac'):
                with self.subTest(gid=gid, platform=platform):
                    s = build(gid, 'nvn', platform)['DM_UPSCALER']
                    self.assertEqual((s['kind'], s['section'], s['label'], s['default']), ('choice', 'Game', "Game's upscaler", 'metalfx'))
                    self.assertEqual(s['options'], [['game', "Game's own"], ['metalfx', 'MetalFX']])
                    self.assertEqual(s['preset'], {'battery': 'metalfx', 'quality': 'metalfx', 'performance': 'metalfx'})

    def test_auto_hdr_is_choice_with_off_neural_and_curve(self):
        for gid in (BOTW, '0400486024DEC000', '040074A01BF12000'):
            for platform in ('ios', 'mac'):
                with self.subTest(gid=gid, platform=platform):
                    s = build(gid, 'nvn', platform)['DM_AUTO_HDR']
                    self.assertEqual((s['kind'], s['section'], s['label'], s['default']), ('choice', 'Game', 'HDR & Display P3', '0'))
                    self.assertEqual(s['options'], [['0', 'Off'], ['2', 'Neural'], ['1', 'Curve']])
                    self.assertIn('HDR10', s['note'])
                    self.assertIn('Neural', s['note'])
                    self.assertIn('Curve', s['note'])
                    self.assertNotIn('preset', s)
                    self.assertNotIn('level', s)
        for api, gid in [('vulkan', '0100535012974000'), ('gl', '010014E00DB56000')]:
            with self.subTest(api=api):
                self.assertNotIn('DM_AUTO_HDR', build(gid, api))

    def test_table_format_is_strict(self):
        good = 'DM_X\ttoggle\t-\t0\talways\tGame\tX\n'
        for bad, why in [('DM_X\ttoggle\t-\t0\talways\tGame\tX\t\tlevel=basic\textra\n', 'columns'),
                         ('DM_X\ttoggle\t-\t0\talways\tGame\tX\t\tneeds=DM_NOPE=1\n', 'no row sets'),
                         ('DM_Y\ttoggle\t-\t0\talways\tGame\tY\t\tneeds=DM_X=on\n', 'never takes'),
                         ('DM_X\ttoggle\t-\t0\talways\tX\n', 'columns'), ('DM_X\ttoggle\t-\t0\talways\tsecret\tX\n', 'section'),
                         ('DM_X\ttoggle\ton\t0\talways\tGame\tX\n', 'toggle values'), ('DM_X\ttoggle\t-\t2\talways\tGame\tX\n', 'defaults to 0 or 1')]:
            with self.subTest(why=why), tempfile.TemporaryDirectory() as tmp:
                (Path(tmp) / 'settings.tsv').write_text('# header\n' + good + bad, encoding='utf-8')
                with patch.object(settings, 'HERE', Path(tmp)), \
                        patch.object(settings.nacp, 'languages', return_value=['en-US']), self.assertRaises(SystemExit) as e:
                    settings.build(BOTW, tmp, Path(tmp) / 'control.nacp')
                self.assertIn(why, str(e.exception))


def real_inactive():   # (variable, inactive value, table) for every row of the real settings.tsv with inactive rules
    table = {r[1][0]: (r[1][1], r[1][2]) for r in settings.rows()}
    for n, c in settings.rows():
        m = settings.meta(c[8], n)
        if 'inactive' in m: yield c[0], m['inactive'], table


def conforms(value, node, root, at='$'):
    """The JSON Schema keywords launcher.schema.json uses (type, required, properties, items, enum, const, pattern, $ref, allOf with
    if / then), as a list of problems: enough to hold the written lists to the contract without a jsonschema package"""
    if '$ref' in node: return conforms(value, root['$defs'][node['$ref'].rsplit('/', 1)[1]], root, at)
    problems = []
    kinds = {'object': dict, 'array': list, 'string': str, 'integer': int, 'number': (int, float)}
    if 'type' in node and not isinstance(value, kinds[node['type']]): return [f'{at}: not a {node["type"]}']
    if 'const' in node and value != node['const']: problems.append(f'{at}: not {node["const"]!r}')
    if 'enum' in node and value not in node['enum']: problems.append(f'{at}: not one of {node["enum"]}')
    if 'pattern' in node and not re.search(node['pattern'], value): problems.append(f'{at}: does not match {node["pattern"]}')
    if isinstance(value, dict):
        problems += [f'{at}: no {k}' for k in node.get('required', []) if k not in value]
        for k, v in value.items():
            if k in node.get('properties', {}): problems += conforms(v, node['properties'][k], root, f'{at}.{k}')
        for rule in node.get('allOf', []):
            if not conforms(value, rule['if'], root, at): problems += conforms(value, rule['then'], root, at)
    if isinstance(value, list) and 'items' in node:
        for i, v in enumerate(value): problems += conforms(v, node['items'], root, f'{at}[{i}]')
    return problems


if __name__ == '__main__':
    unittest.main()
