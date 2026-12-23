"""Offer the resolution control only when the rewritten build supports it, and the game's upscaler choice only to games whose shader map holds their own upscaler (an NDSR pack's network: game.py upscaler_keys)."""
from pathlib import Path
import sys,tempfile,unittest
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'games'))
import settings

class ResolutionSetting(unittest.TestCase):
    def test_verified_rewrite_required(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            p=Path(tmp)/'main.fixups.tsv'
            for header,supported in [('# BUILD_ID\t3c10ec35c5ef4c3686b4053afb0e58e7\n',False),
                                     ('# DYNAMIC_RESOLUTION\t1\n',True),('',False)]:
                p.write_text(header)
                rows=settings.build('010056B015FE8000',tmp,'unused')['settings']
                dr=[s for s in rows if s['env']=='DM_DYNAMIC_RESOLUTION']
                self.assertEqual(bool(dr),supported)
                if dr:self.assertEqual((dr[0]['kind'],dr[0]['default']),('toggle','1'))   # on by default: Balanced is 60 fps with dynamic resolution (owner, 2026-11-21)
                fps=next(s for s in rows if s['env']=='DM_FPS_TARGET')
                self.assertEqual(fps['default'],'60')
                self.assertEqual(fps['options'],[['30','30 fps'],['60','60 fps']])

class FrameRateOption(unittest.TestCase):
    def test_120_only_on_the_mac_for_a_game_checked_at_that_speed(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            for gid,platform,has in [('04007EF01F8AE000','mac',True),('04007EF01F8AE000','ios',False),('010056B015FE8000','mac',False)]:   # Fortune's Weave (fps_max 120), NieR:Automata (none)
                with patch.dict(settings.os.environ,{'SETTINGS_PLATFORM':platform}):
                    fps=next(s for s in settings.build(gid,tmp,'unused')['settings'] if s['env']=='DM_FPS_TARGET')
                self.assertEqual(fps['default'],'60',gid)
                self.assertEqual(fps['options'],[['30','30 fps'],['60','60 fps']]+([['120','120 fps']] if has else []),(gid,platform))

class UpscalerSetting(unittest.TestCase):
    def test_only_for_games_naming_their_upscaler(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            for platform in ('ios','mac'):
                with patch.dict(settings.os.environ,{'SETTINGS_PLATFORM':platform}):
                    for gid,shown in [('040074A01BF12000',True),('040077201BE50000',True),('010056B015FE8000',False)]:   # Donkey Kong Bananza (agl's NDSR pack), Kirby Air Riders (the pack under its own name), NieR:Automata (none)
                        up=[s for s in settings.build(gid,tmp,'unused')['settings'] if s['env']=='DM_UPSCALER']
                        self.assertEqual(bool(up),shown,(gid,platform))
                        if up:self.assertEqual((up[0]['default'],up[0]['options']),('metalfx',[['game',"Game's own"],['metalfx','MetalFX']]),(gid,platform))

    def test_mac_defaults_to_metalfx_with_games_own_selectable(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']),patch.dict('os.environ',{'SETTINGS_PLATFORM':'mac'}):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            up=[s for s in settings.build('040074A01BF12000',tmp,'unused')['settings'] if s['env']=='DM_UPSCALER']
            self.assertEqual((up[0]['default'],up[0]['options']),('metalfx',[['game',"Game's own"],['metalfx','MetalFX']]))

class AutoHdrSetting(unittest.TestCase):
    def test_choice_with_off_neural_and_curve_for_nvn(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            for platform in ('ios','mac'):
                with patch.dict(settings.os.environ,{'GFXAPI':'nvn','SETTINGS_PLATFORM':platform}):
                    hdr=[s for s in settings.build('040074A01BF12000',tmp,'unused')['settings'] if s['env']=='DM_AUTO_HDR']
                self.assertEqual(len(hdr),1,platform)
                r=hdr[0]
                self.assertEqual((r['kind'],r['section'],r['label'],r['default']),('choice','Game','HDR & Display P3','0'),platform)
                self.assertEqual(r['options'],[['0','Off'],['2','Neural'],['1','Curve']],platform)
            with patch.dict(settings.os.environ,{'GFXAPI':'vulkan','SETTINGS_PLATFORM':'mac'}):
                self.assertFalse([s for s in settings.build('0100535012974000',tmp,'unused')['settings'] if s['env']=='DM_AUTO_HDR'])

class Phase2GateRefinements(unittest.TestCase):
    def test_native_scale_switch1_only_and_stick_motion_under_controls(self):
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            for platform in ('ios','mac'):
                with patch.dict(settings.os.environ,{'GFXAPI':'nvn','SETTINGS_PLATFORM':platform}):
                    s1=settings.build('010015100B514000',tmp,'unused')['settings']
                    s2=settings.build('040074A01BF12000',tmp,'unused')['settings']
                self.assertTrue([s for s in s1 if s['env']=='DM_NVN_NATIVE_SCALE'],('switch1',platform))
                self.assertFalse([s for s in s2 if s['env']=='DM_NVN_NATIVE_SCALE'],('switch2',platform))
                self.assertTrue([s for s in s2 if s['env']=='DM_AUTO_HDR'],('switch2 hdr',platform))
                sm=[s for s in s1 if s['env']=='DM_STICK_MOTION']
                self.assertEqual(len(sm),1,platform)
                self.assertEqual((sm[0]['kind'],sm[0]['section'],sm[0]['label'],sm[0]['default']),('toggle','Controls','Right-stick motion','0'),platform)
                all_envs={s['env'] for s in s1}|{s['env'] for s in s2}
                for hidden in ('DM_HEAT_STEPS','DM_NVN_DISPLAY_CAP','DM_SDR_SRGB','DM_FRAMEGEN_MAX_1080','DM_POST_AA_MPP'):
                    self.assertNotIn(hidden,all_envs,hidden)

class LowPowerSetting(unittest.TestCase):
    def test_off_by_default_automatic_at_30_on_ios_where_the_host_paces_the_game(self):   # hle_nvn.c thermal_capped: Low Power Mode holds 30 fps only when the player turns this on
        with tempfile.TemporaryDirectory() as tmp,patch.object(settings.nacp,'languages',return_value=['en-US']):
            (Path(tmp)/'main.fixups.tsv').write_text('')
            for gid,platform,shown in [('0100DCA0064A6000','ios',True),('0100F2C0115B6000','ios',True),('04007EF01F8AE000','ios',True),   # Luigi's Mansion 3 (engine limiter), Tears of the Kingdom (frame step), Fortune's Weave (target it steps by)
                                       ('0100DCA0064A6000','mac',False),('01005CA01580E000','ios',False)]:   # the Mac reports no Low Power Mode; Persona 5 Royal's own present interval is not the host's pace
                with patch.dict(settings.os.environ,{'SETTINGS_PLATFORM':platform}):
                    lp=[s for s in settings.build(gid,tmp,'unused')['settings'] if s['env']=='DM_LOW_POWER_CAP']
                self.assertEqual(bool(lp),shown,(gid,platform))
                if lp:
                    r=lp[0]
                    self.assertEqual((r['kind'],r['section'],r['label'],r['default'],r['on'],r['off']),('toggle','Game','Low Power Mode at 30 fps','0','1','0'))
                    self.assertEqual(r['note'],'When iOS Low Power Mode is on, the game runs at 30 fps to save battery.')
                    self.assertNotIn('preset',r)   # no preset value: at 30 fps (the Battery preset) the row is greyed and shown on, automatic
                    self.assertIn('DM_FPS_TARGET=30',str(r.get('inactive')))

if __name__=='__main__':unittest.main()
