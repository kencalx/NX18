"""The in-game menu's live settings and its Share log (front_ios.m dm_setting_live, DmGamepad.m, GameMenu.swift, LauncherSettings.swift, nvn_mtl.m), checked in the sources off the
device: Touch control size and opacity, Upscaling, Sharpening and Anti-aliasing while the game runs, why a row does nothing at the moment (front_ios.m dm_setting_why, fed by the
present's outcomes in nvn_mtl.m), and Share log.

Their plain-C rule runs in dm/gfx/tests (make live-menu: t_upscale_pick), and the gear's Duo tests in the Simulator. What none of them runs: which rows the menu offers, the Duo
harness's stubs of the host calls front_ios.m makes, the gamepad's colours made again on a change, a pick reaching the environment under the lock the present thread reads it
under, the present's outcomes written by the live present alone and read by the menu's notes, and the share sheet's snapshot copies and its iPad popover."""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]


def read(rel):
    return (REPO / rel).read_text(encoding='utf-8')


def body(src, header):
    """The text of the function whose definition starts with header, through its closing brace"""
    i = src.index(header); j = src.index('{', i); depth = 0
    for k in range(j, len(src)):
        depth += {'{': 1, '}': -1}.get(src[k], 0)
        if not depth: return src[j:k + 1]
    raise AssertionError(header)


def settings_rows():
    rows = {}
    for line in read('dm/games/settings.tsv').splitlines():
        if line.startswith('DM_'):
            c = line.split('\t'); rows[c[0]] = c
    return rows


class LiveMenu(unittest.TestCase):
    def setUp(self):
        self.front = read('dm/ios/Sources/front_ios.m'); self.pad = read('dm/ios/Sources/DmGamepad.m'); self.nvn = read('dm/gfx/nvn/nvn_mtl.m')
        self.live = body(self.front, 'bool dm_setting_live(const char *env, const char *value) {')

    def test_every_live_setting_is_a_menu_row(self):   # GameMenu.swift lists the choice and toggle rows dm_setting_live answers for
        live = set(re.findall(r'!strcmp\(env, "(DM_[A-Z0-9_]+)"\)', self.live))
        self.assertTrue({'DM_TOUCH_SIZE', 'DM_TOUCH_OPACITY', 'DM_PRESENT_UPSCALE', 'DM_PRESENT_SHARPEN', 'DM_POST_AA'} <= live, live)
        rows = settings_rows()
        for env in live:
            with self.subTest(env=env):
                self.assertIn(env, rows)
                self.assertIn(rows[env][1], ('choice', 'toggle'))
        self.assertNotIn('DM_UPSCALER', live, "the game's own upscaler stays a start-time setting")
        self.assertNotIn('DM_SCREEN_ASPECT', live, 'the picture shape is the game\'s, read when it starts')

    def test_low_power_mode_at_30_fps_applies_while_the_game_runs(self):   # the host's 30 fps hold in Low Power Mode (hle_nvn.c thermal_capped, sampled by the heat ladder's heat_sample) takes the pick at its next sample
        self.assertIn('if (!strcmp(env, "DM_LOW_POWER_CAP")) { if (value) dm_low_power_cap_set(atoi(value) != 0); return true; }', self.live)
        decl = 'void dm_low_power_cap_set(int on)'
        nvn = read('dm/gfx/nvn/hle_nvn.c')
        self.assertIn(decl + ';', self.front); self.assertIn(decl + ' {', nvn); self.assertIn(decl + ' {', read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m'))
        self.assertIn('front_env_copy("DM_LOW_POWER_CAP"', body(nvn, 'static int heat_sample(void) {'))   # its first read is under the menu's lock (the heat ladder's sample since the heat core)
        row = settings_rows()['DM_LOW_POWER_CAP']
        self.assertEqual((row[1], row[5]), ('toggle', 'Game'))   # a choice in Customize › Other choices, not Troubleshooting

    def test_frame_generation_is_a_live_row_with_the_hosts_status(self):   # the owner, 2026-11-28: off in game steps aside at once, the row says why it is not generating
        self.assertIn('if (!strcmp(env, "DM_FRAMEGEN"))', self.live)
        fg = read('dm/gfx/nvn/nvn_framegen.inc'); power = body(fg, 'static int fg_power_why(void) {')
        self.assertIn('front_env_copy("DM_FRAMEGEN"', power)   # read under the menu's lock, with the preset, once a second
        self.assertIn('FG_OFF', power)
        self.assertIn('.enabled = power != FG_OFF', fg)   # stepped aside as for Battery Saver: no captures (g_fg_power) and the 30 Hz link (fg_keeps_60hz)
        self.assertIn('fg_now_note(o.why);', body(fg, 'static int fg_present_gen_(const pq_item *it, uint64_t ticket, id<CAMetalDrawable> dr, double target_ts) {'))   # the status is counted where the link decides, not polled
        note = body(fg, 'static void fg_now_note(int why) {')
        self.assertIn('why != FG_MENU', note)   # the menu's own frames do not make the status say "in-game menu"
        self.assertIn('1000000000ull', note)    # published once a second
        front_h = read('dm/host/front.h'); self.assertIn('int mtl_framegen_why(void);', front_h); self.assertIn('int mtl_framegen_why(void) {', fg)
        self.assertIn('int mtl_framegen_why(void) {', read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m'))
        for front in (self.front, read('dm/host/front_mac.m')):   # both menus read it when they build their rows (dm_setting_why), with the row's value under the lock
            why = body(front, 'const char *dm_setting_why(const char *env) {')
            self.assertIn('front_setting_framegen_why(mtl_framegen_why(), want,', why)
            self.assertIn('front_env_copy("DM_FRAMEGEN"', why)
        words = body(read('dm/host/front_setting.h'), 'static inline const char *front_setting_framegen_why(int fg, int want, const char *device) {')
        for w in ('Waiting: the game is at 60 fps', 'Paused: the phone is warm', 'Paused: Low Power Mode', 'Off in menus and movies', 'This game gives no motion data yet', 'Turns on at the next start'):
            with self.subTest(w=w): self.assertIn(f'"{w}"', words)
        self.assertNotIn('DM_', words.replace('DM_FG_', ''), 'plain words: no switch names for the player')
        for line in re.findall(r'return "([^"]+)"', words): self.assertLessEqual(len(line), 60, line)   # one line under the row (settings.py WHY_MAX)
        menu = body(read('dm/ios/Sources/GameMenu.swift'), '@MainActor private func gameMenuRow(')
        self.assertIn('s.preset != nil || s.env == "DM_FRAMEGEN"', menu)   # turned on again in game: the preset for its Battery Saver step-aside
        self.assertIn('s.caution', menu)   # off: its caution, read before turning it on
        row = settings_rows()['DM_FRAMEGEN']
        self.assertEqual((row[1], row[3], row[5]), ('toggle', '0', 'Game'))

    def test_spatial_audio_is_a_live_row_with_the_hosts_status(self):
        self.assertIn('front_spatial_audio_env(env)', self.live)
        self.assertIn('dm_spatial_audio_set(value)', self.live)
        front_h = read('dm/host/front.h')
        stubs = read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m')
        spatial = read('dm/host/hle_spatial.c')
        for decl in ('void dm_spatial_audio_set(const char *mode)', 'int dm_spatial_audio_why(void)', 'void dm_spatial_ios_route_set(int port_kind)'):
            with self.subTest(decl=decl):
                self.assertIn(decl + ';', front_h)
                self.assertIn(decl + ' {', spatial)
                self.assertIn(decl + ' {', stubs)
        self.assertIn('void dm_audio_route_changed(void) {', stubs)
        for front in (self.front, read('dm/host/front_mac.m')):
            why = body(front, 'const char *dm_setting_why(const char *env) {')
            self.assertIn('front_setting_spatial_why(dm_spatial_audio_why(),', why)
        words = body(read('dm/host/front_setting.h'), 'static inline const char *front_setting_spatial_why(int why, const char *device) {')
        self.assertNotIn('DM_', words.replace('DM_SP_WHY_', ''), 'plain words: no switch names for the player')
        for line in re.findall(r'return "([^"]+)"', words):
            self.assertLessEqual(len(line), 60, line)
        row = settings_rows()['DM_SPATIAL_AUDIO']
        self.assertEqual((row[1], row[3], row[5]), ('choice', 'auto', 'Game'))

    def test_stick_motion_is_a_live_row(self):
        for front in (self.front, read('dm/host/front_mac.m')):
            live = body(front, 'bool dm_setting_live(const char *env, const char *value) {')
            self.assertIn('"DM_STICK_MOTION"', live)
            self.assertIn('dm_stick_motion_set(', live)
        self.assertIn('void dm_stick_motion_set(int enabled) {', read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m'))
        row = settings_rows()['DM_STICK_MOTION']
        self.assertEqual((row[1], row[3], row[5]), ('toggle', '0', 'Controls'))

    def test_the_harness_has_the_host_calls_front_ios_makes(self):   # the Duo harness links front_ios.m and DmGamepad.m alone (dm/ios/tests/duo/project.yml)
        stubs = read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m')
        for decl, home in (('void mtl_present_upscale_set(const char *mode)', self.nvn), ('void mtl_present_sharpen_set(const char *level)', self.nvn),
                           ('void mtl_present_aa_set(const char *mode)', self.nvn), ('void mtl_present_stretch(int on)', self.nvn)):
            with self.subTest(decl=decl):
                self.assertIn(decl + ';', self.front)
                self.assertIn(decl + ' {', home)
                self.assertIn(decl + ' {', stubs)
        front_h = read('dm/host/front.h')
        for decl in ('int mtl_present_fx_why(void)', 'int mtl_present_sharp_why(void)', 'int mtl_present_aa_why(void)'):   # the menu's notes (dm_setting_why)
            with self.subTest(decl=decl):
                self.assertIn(decl + ';', front_h)
                self.assertIn(decl + ' {', self.nvn)
                self.assertIn(decl + ' {', stubs)
        self.assertIn('int dm_power_detail_on(void);', front_h)   # front_ios_power_watch: battery monitoring only for the power detail line (hle_nvn.c)
        self.assertIn('int dm_power_detail_on(void) {', read('dm/gfx/nvn/hle_nvn.c')); self.assertIn('int dm_power_detail_on(void) {', stubs)
        self.assertIn('int front_web_touch(void) {', stubs)   # DmGamepad.m calls it; web_apple.m is not in the harness
        # DmGamepad.m tells the host its menu opened and closed (front.h dm_front_menu_set, hle_oe.c: the log line and the long-frame tag); the harness keeps what it was told
        decl = 'void dm_front_menu_set(int open, const char *where)'
        self.assertIn(decl + ';', front_h); self.assertIn(decl + ' {', read('dm/host/hle_oe.c')); self.assertIn(decl + ' {', stubs)
        for header, call in (('- (void)menuOpened {', 'dm_front_menu_set(1, NULL)'), ('- (void)menuClosed {', 'dm_front_menu_set(0, NULL)')):
            self.assertIn(call, body(self.pad, header))
        h = read('dm/ios/Sources/DmGameMenu.h')
        for decl in ('void dm_gamepad_touch_look(const char *env, const char *value);', 'double dm_gamepad_size(void);'):
            self.assertIn(decl, h); self.assertIn(decl[:-1] + ' {', self.pad)

    def test_the_gamepad_remakes_its_colours_and_every_layer_takes_them(self):   # a live change cannot rely on colours made once
        self.assertNotIn('dispatch_once', body(self.pad, '- (instancetype)initWithFrame:(CGRect)f {'))
        opacity = body(self.pad, '- (void)setTouchOpacity:(CGFloat)o {')
        for part in ('make_colors(o)', '_key[b].strokeColor', '_ring.fillColor', '_knob.sublayers', '[self refresh]'): self.assertIn(part, opacity)
        self.assertIn('* g_touch_size', body(self.pad, '- (CGFloat)u {'))   # hit areas and drawing share u
        rows = settings_rows()
        ranges = {'DM_TOUCH_SIZE': (0.5, 1), 'DM_TOUCH_OPACITY': (0.1, 2)}
        for env, (lo, hi) in ranges.items():
            self.assertIn(f'touch_value("{env}", getenv("{env}"), {lo:g}, {hi:g})', self.pad)
            values = [float(v.split('=')[0]) for v in rows[env][2].split(',')]
            self.assertTrue(all(lo <= v <= hi for v in values), env)
            self.assertEqual(rows[env][3], '1', 'the default is the look the controls always had')

    def test_a_pick_is_taken_by_the_live_present_alone(self):   # the main thread posts a pick; the live present takes it, a capture reads the mode in force
        setter = body(self.nvn, 'void mtl_present_upscale_set(const char *mode) {')
        self.assertIn('up_post(&g_fx_req', setter); self.assertNotIn('g_fx_mode', setter)
        self.assertIn('int live = fx == &g_fx_present, mode = fx_mode(live), why = mode != UP_METALFX ? DM_FX_OFF : fx_why(vp, cw, ch);', self.nvn)
        self.assertIn('[MTLFXSpatialScalerDescriptor supportsMetal4FX:g_dev]', body(self.nvn, 'static int fx_mode(int live) {'))   # a pick on a GPU without the scaler stays bilinear
        setter = body(self.nvn, 'void mtl_present_sharpen_set(const char *level) {')   # Sharpening: the same rule, its own mode and pick
        self.assertIn('up_post(&g_sharp_req', setter); self.assertNotIn('g_sharp_mode', setter)
        self.assertIn('sharp_mode(live)', body(self.nvn, 'static float present_sharpen(int live, int metalfx, MTLPixelFormat pf, int has_rcas) {'))
        pres = body(self.nvn, 'static int present_encode_m4_ex(')
        self.assertIn('live = fx == &g_fx_present', pres)
        self.assertIn('present_pipeline_for(dst_pf, hdr_to_sdr)', pres)   # both pipelines are made at the first present: a pick compiles none
        self.assertIn('fs_rcas', body(self.nvn, 'static const present_pso_slot *present_pipeline_for(MTLPixelFormat format, int hdr_to_sdr) {'))
        # Live-menu picks must always be consumed even when is_hdr_src or heat_fx_off overrides execution, publishing truthful outcomes
        self.assertIn('int aam = aa ? aa_mode(live) : AA_OFF;', pres)
        self.assertIn('int fxm = fx ? fx_mode(live) : UP_OFF;', pres)
        self.assertIn('(is_hdr_src || heat_fx_off) ? DM_FX_REFUSED', pres)
        self.assertIn('if (heat_fx_off && live) { (void)present_sharpen(live, 0, tex_pf, 0); }', pres)
        setter = body(self.nvn, 'void mtl_present_aa_set(const char *mode) {')   # Anti-aliasing: the same rule; ab is the environment's only, never a pick
        self.assertIn('up_post(&g_aa_req', setter); self.assertNotIn('g_aa_mode', setter); self.assertIn('AA_AB', setter)
        self.assertIn('aa_pipelines_start()', setter)   # a pick starts making the kernels in the background
        enc = body(self.nvn, 'static id<MTLTexture> aa_encode(')
        self.assertIn('aa_mode(live)', enc)
        self.assertIn('aa_pipelines(!live)', enc)   # the live present never waits for the compiler while it holds a drawable; a capture does
        self.assertIn('dispatch_async', body(self.nvn, 'static int aa_pipelines_start(void) {'))
        self.assertIn('aa_encode(aa, cb, src, tex, r, uvb, live)', pres)
        self.assertIn('&g_aa_present', body(self.nvn, 'static int present_now('))   # the live present's own state; a capture makes its own (present_offscreen_m4)
        self.assertIn('aa_state aa = {0}', body(self.nvn, 'static int present_offscreen_m4(id<MTLTexture> src, const int crop[4], id<MTLTexture> out, void (^done)(int)) {'))

    def test_the_preset_reaches_the_host_at_every_start_and_after_an_in_game_change(self):   # DM_PRESET: frame generation steps aside in Battery Saver (nvn_framegen.inc fg_power_why)
        swift = read('dm/ios/Sources/LauncherSettings.swift'); menu = read('dm/ios/Sources/GameMenu.swift')
        for f in ('func apply() {', 'func applySaved() {'):   # Play, and a start without the screen (Skip this screen next time, DM_LAUNCHER=0, a shortcut, a program handing over)
            self.assertIn('exportPreset()', body(swift, f), f)
        export = body(swift, 'func exportPreset() {')
        self.assertIn('setenv("DM_PRESET", p, 1)', export)   # before the host's threads run
        self.assertIn('guard Self.framegenOn,', export)   # only with frame generation, DM_PRESET's only reader: a player without it starts as before (no line, no variable)
        self.assertIn('guard let e = getenv("DM_FRAMEGEN"), strcmp(e, "1") == 0 else { return false }', swift)   # read as nvn_framegen.inc fg_on reads it: only 1 counts
        self.assertIn('return getenv("DM_PRESENT_REPEAT").map { strcmp($0, "1") != 0 } ?? true', swift)   # and off with the present repeat, as fg_on
        self.assertIn('gameMenuPresetEnv(m)', body(menu, '@MainActor func gameMenuApplyPreset('))   # a chip, L / R, X, Back, Undo
        env = body(menu, '@discardableResult @MainActor func gameMenuPresetEnv(_ m: LauncherModel) -> [String] {')
        self.assertIn('dm_setting_env("DM_PRESET", p)', env); self.assertNotIn('setenv(', env)   # the host's threads run: under front_ios.m's lock
        self.assertIn('guard LauncherModel.framegenOn,', env)
        fg = read('dm/gfx/nvn/nvn_framegen.inc')
        self.assertIn('front_env_copy("DM_PRESET", e, sizeof e)', body(fg, 'static int fg_power_why(void) {'))   # read under the same lock, once a second
        self.assertIn('v = e && !strcmp(e, "1");', body(fg, 'static int fg_on(void) {'))   # the switch the launcher's side reads the same way
        # The Mac's start without its window: the Swift side decides (a settings model, this Mac's screens and controllers only with frame generation on or a preset switch)
        launcher = read('dm/mac/launcher.c')
        self.assertIn('if (shown == 2) { saved_choices(); controls_env(); dm_mac_preset_env(); }', launcher)   # the controls for all my games between them (test_controls_default_wiring)
        mac = body(read('dm/mac/Launcher.swift'), 'public func dmMacPresetEnv() {')
        self.assertIn('model.exportPreset()', mac)
        self.assertLess(mac.index('guard LauncherModel.framegenOn || switches || also else { return }'), mac.index('let model = LauncherModel(file.settings)'))   # nothing built without one
        self.assertIn('s.also != nil && getenv(s.env).map { String(cString: $0) } == s.onValue', mac)   # also: only a saved toggle that is on (launcher.c saved_choices put it there)
        self.assertLess(mac.index('model.exportAlso()'), mac.index('guard model.hasPresets,'))   # its switches whatever the presets
        for f in ('func apply() {', 'func applySaved() {'):   # Play and a start without the screen give a toggle's own switches after the rows, before the preset
            b = body(swift, f); self.assertLess(b.index('exportAlso()'), b.index('exportPreset()'), f)
        also = body(swift, 'var alsoSwitches: [(env: String, value: String)] {')
        self.assertIn('!fixed.contains(s.env)', also); self.assertIn('environment[$0] == nil', also)   # not for an env file's row, never over an env file's or the launch's switch
        self.assertLess(mac.index('guard model.hasPresets, getenv("DM_PRESET") == nil || switches else { return }'), mac.index('model.follow(macDeviceFacts, on: [])'))   # no device facts without presets

    def test_a_preset_switch_reaches_the_host_at_every_start_and_live(self):   # preset_env (Bananza's Battery Saver DM_FPS_CTL=hold30): no row, the host reads it again once a second
        swift = read('dm/ios/Sources/LauncherSettings.swift'); menu = read('dm/ios/Sources/GameMenu.swift')
        export = body(swift, 'func exportPreset() {')
        self.assertLess(export.index('for (e, v) in presetSwitches { setenv(e, v, 1);'), export.index('guard Self.framegenOn,'))   # whatever frame generation does
        self.assertIn('.filter { !fixed.contains($0) }', body(swift, 'var presetSwitches: [(env: String, value: String)] {'))   # an env file's or the launch's value stays
        env = body(menu, '@discardableResult @MainActor func gameMenuPresetEnv(_ m: LauncherModel) -> [String] {')
        self.assertIn('dm_setting_env(e, v)', env); self.assertNotIn('setenv(', env)
        self.assertLess(env.index('for (e, v) in m.presetSwitches'), env.index('guard LauncherModel.framegenOn'))
        fctl = read('dm/host/hle_fctl.c')
        self.assertIn('front_env_copy("DM_FPS_CTL", e, sizeof e)', body(fctl, 'static void fctl_mode_poll(uint64_t now) {'))   # under the menu's lock, once a second
        self.assertNotIn('getenv("DM_FPS_CTL")', fctl)
        nvn = read('dm/gfx/nvn/hle_nvn.c')   # Battery Saver's lowest resolution (DM_DRS_LOWEST=1): read under the menu's lock each 250 ms window, so a preset change applies live
        self.assertIn('front_env_copy("DM_DRS_LOWEST", e, sizeof e)', body(nvn, 'static int drs_lowest(void) {'))
        self.assertNotIn('getenv("DM_DRS_LOWEST")', nvn)

    def test_a_pick_reaches_the_environment_under_the_lock_the_present_thread_reads_it_under(self):   # setenv rewrites or reallocates a value another thread's getenv points at
        swift = read('dm/ios/Sources/LauncherSettings.swift'); menu = read('dm/ios/Sources/GameMenu.swift')
        self.assertNotIn('setenv', body(swift, 'func choose(_ s: Setting, _ v: String) -> Bool {'))   # the model saves; the menu sets the environment
        self.assertIn('func pick(_ v: String) { if m.choose(s, v) { dm_setting_env(s.env, v); if s.preset != nil || s.env == "DM_FRAMEGEN" { gameMenuPresetEnv(m) } }; _ = dm_setting_live(s.env, v) }', menu)
        self.assertIn('void dm_setting_env(const char *env, const char *value);', read('dm/ios/Sources/DmGameMenu.h'))
        setter, copier = body(self.front, 'void dm_setting_env(const char *env, const char *value) {'), body(self.front, 'int front_env_copy(const char *name, char *out, size_t cap) {')
        for b, call in ((setter, 'setenv(env, value, 1)'), (copier, 'getenv(name)')):
            self.assertLess(b.index('pthread_mutex_lock(&g_env_lock)'), b.index(call)); self.assertLess(b.index(call), b.index('pthread_mutex_unlock(&g_env_lock)'))
        self.assertIn('int front_env_copy(const char *name, char *out, size_t cap);', read('dm/host/front.h'))
        self.assertIn('__attribute__((weak)) int front_env_copy(const char *name, char *out, size_t cap) {', self.nvn)   # the Mac and the graphics unit tests link without the iPhone's
        mode = body(self.nvn, 'static int fx_mode(int live) {')
        self.assertIn('front_env_copy("DM_PRESENT_UPSCALE", e, sizeof e)', mode); self.assertNotIn('getenv(', mode)
        sharp = body(self.nvn, 'static int sharp_mode(int live) {')
        self.assertIn('front_env_copy("DM_PRESENT_SHARPEN", e, sizeof e)', sharp); self.assertNotIn('getenv(', sharp)
        aa = body(self.nvn, 'static int aa_mode(int live) {')   # ab goes through sw_mode_of with the copy, not sw_mode, whose getenv would race the menu's setenv
        self.assertIn('front_env_copy("DM_POST_AA", e, sizeof e)', aa); self.assertNotIn('getenv(', aa); self.assertIn('sw_mode_of("DM_POST_AA", e, 0)', aa)
        self.assertNotIn('sw_mode("DM_POST_AA"', self.nvn)
        # the other live settings: read on the main thread before the menu exists, or once and kept (dm_opmode), never by a host thread while the game runs
        live = set(re.findall(r'!strcmp\(env, "(DM_[A-Z0-9_]+)"\)', self.live)) - {'DM_PRESENT_UPSCALE'}
        readers = {}
        for d in ('dm/host', 'dm/gfx', 'dm/gfx/nvn', 'dm/gfx/tex', 'dm/ios/Sources'):
            for p in sorted((REPO / d).glob('*.[cm]')):
                for env in re.findall(r'getenv\("(DM_[A-Z0-9_]+)"\)', p.read_text(encoding='utf-8', errors='replace')):
                    if env in live: readers.setdefault(env, set()).add(p.name)
        self.assertNotIn('DM_PRESENT_SHARPEN', readers)   # the present thread's copy above alone; the drawable does not follow it, so startGame has no reason to read it
        self.assertNotIn('DM_POST_AA', readers)   # the same for Anti-aliasing
        self.assertEqual(readers, {'DM_PICTURE_FIT': {'front_ios.m'}, 'DM_SHOW_FPS': {'front_ios.m'}, 'DM_TOUCH_HAPTICS': {'DmGamepad.m'}, 'DM_TOUCH_SIZE': {'DmGamepad.m'},
                                   'DM_TOUCH_OPACITY': {'DmGamepad.m'}, 'DM_RUMBLE': {'haptics_apple.m'}, 'DM_OPMODE': {'hle_oe.c'}, 'DM_CAPTURE_SYSTEM': {'DmCapture.m'},
                                   'DM_STICK_MOTION': {'hle_hid.c'}})
        self.assertIn('if (m < 0) { const char *e = getenv("DM_OPMODE");', read('dm/host/hle_oe.c'))   # once, then kept; the menu's opening asks it first (dm_pad_layout_offered)
        # Save screenshots to Captures (bcb761db9): read once, on the main thread as startGame makes the game view, before the in-game menu exists, then kept; the menu's pick sets the kept value
        capture = read('dm/ios/Sources/DmCapture.m')
        self.assertIn('if (g_follow < 0) { const char *e = getenv("DM_CAPTURE_SYSTEM");', body(capture, 'void dm_capture_follow_system(UIView *over) {'))
        self.assertIn('dm_capture_follow_system(self.game);', body(self.front, '- (void)startGame {'))
        self.assertIn('if (!strcmp(env, "DM_CAPTURE_SYSTEM")) { if (value) dm_capture_follow_set(atoi(value) != 0); return true; }', self.live)
        self.assertIn('dm_opmode() == 0', body(self.pad, 'bool dm_pad_layout_offered(int layout) {'))

    def test_a_row_that_does_nothing_says_why(self):   # GameMenu.swift greys a held or inactive row and gives every row its reason; front_ios.m knows the running game's
        menu = read('dm/ios/Sources/GameMenu.swift'); row = body(menu, 'private func gameMenuRow(_ m: LauncherModel, _ s: Setting) -> GameMenuItem {')
        for part in ('dm_setting_why(s.env)', 'dm_setting_held(s.env)', 'm.inactiveWhy(s)', 'm.reason(s)', 'm.optionInactive(s, o[0])'):
            self.assertIn(part, row)
        self.assertIn('(dm_setting_working(s.env) ? nil : m.reason(s)?.why)', row, 'MetalFX that upscaled drops the launcher\'s Ultrawide hint')
        self.assertIn('let why = greyed ?? ruled ?? live ??', row, 'a rule greying the choice made (MetalFX under Stretch) gives its reason at once, before the next present can')
        self.assertIn('let off = m.optionInactive(s, o[0])', row, 'the option chosen is greyed too while a rule greys it')
        self.assertIn('gameMenuModel?.refreshFacts()', body(menu, '@MainActor func gameMenuSections() -> [GameMenuSection] {'), 'the window the Stretch rules test, as it is now')
        self.assertIn('mtl_present_fx_why() == DM_FX_UPSCALED', body(self.front, 'bool dm_setting_working(const char *env) {'))
        self.assertNotIn('m.values[s.env] =', row, 'greying changes no choice')
        h = read('dm/ios/Sources/DmGameMenu.h')
        for decl in ('bool dm_setting_held(const char *env);', 'const char *dm_setting_why(const char *env);', 'bool dm_setting_working(const char *env);', 'int dm_gamepad_touch_hidden(void);'):
            self.assertIn(decl, h)
        self.assertIn('int dm_gamepad_touch_hidden(void) {', self.pad)
        why = body(self.front, 'const char *dm_setting_why(const char *env) {')
        live = set(re.findall(r'!strcmp\(env, "(DM_[A-Z0-9_]+)"\)', self.live))
        if 'pad_map_env(env)' in self.live:   # the Controller rows, answered together (pad_map.h pad_map_envs)
            live |= set(re.findall(r'"(DM_[A-Z0-9_]+)"', re.search(r'pad_map_envs\[6\] = \{([^}]*)\}', read('dm/host/pad_map.h'))[1]))
        self.assertLessEqual(set(re.findall(r'!strcmp\(env, "(DM_[A-Z0-9_]+)"\)', why)), live, 'a note only for a row the menu shows')
        for call in ('mtl_present_fx_why()', 'mtl_present_sharp_why()', 'mtl_present_aa_why()', 'dm_gamepad_touch_hidden()', 'g_tv_mode_was', 'g_root.ultrawideStretch', 'g_root.split'):
            self.assertIn(call, why)
        whys = re.findall(r'return (?:[^;]*\? )?"([^"]+)"', why) + re.findall(r': "([^"]+)"', why)
        self.assertTrue(whys)
        for w in whys:
            self.assertLessEqual(len(w), 60, w)   # settings.py WHY_MAX: one short line
        # Picture under Native / Ultrawide: shown (the row's question), held, and a pick refused
        self.assertIn('if (g_root.nativePicture || g_root.ultrawideStretch) return !value;', self.live)
        self.assertIn('g_root.ultrawideStretch', body(self.front, 'bool dm_setting_held(const char *env) {'))

    def test_the_present_outcomes_come_from_the_live_present_alone(self):   # a capture (a screenshot) has its own state and must not change the menu's notes
        enc = body(self.nvn, 'static id<MTLTexture> fx_encode(')
        self.assertIn('int live = fx == &g_fx_present', enc)
        stores = re.findall(r'(.{0,12})atomic_store_explicit\(&g_fx_why', enc)
        self.assertTrue(stores)
        for before in stores: self.assertIn('if (live) ', before)
        self.assertIn('if (why != DM_FX_UPSCALED) { fx->last_rep_ticket = 0; return nil; }', enc)
        self.assertIn('fx_why(vp, cw, ch) == DM_FX_UPSCALED', body(self.nvn, 'static int fx_wanted(MTLViewport vp, NSUInteger cw, NSUInteger ch) {'))
        sharp = body(self.nvn, 'static float present_sharpen(int live, int metalfx, MTLPixelFormat pf, int has_rcas) {')
        self.assertIn('if (live) atomic_store_explicit(&g_sharp_why, why', sharp)
        self.assertLess(sharp.index('g_sharp_why'), sharp.index('if (!level) return 0;'), 'Off says so too')
        self.assertIn('if (live) atomic_store_explicit(&g_aa_why', body(self.nvn, 'static void aa_outcome(int live, int why) {'))
        aa = body(self.nvn, 'static id<MTLTexture> aa_encode(')
        self.assertEqual(aa.count('return nil;') + aa.count('return aa->raw;'), aa.count('aa_outcome(live, '), 'every way out says why, the smoothed one too')
        self.assertIn('aa_outcome(live, DM_AA_RAN);', aa)
        for name in ('DM_FX_OFF', 'DM_SHARP_METALFX', 'DM_AA_RAN'):
            self.assertIn(name, read('dm/host/front.h'))

    def test_the_controller_rows_apply_at_once_under_controls(self):   # controller remapping phase 1 (pad_map.h): the Gate's Controls page in the menu, every row live
        menu = read('dm/ios/Sources/GameMenu.swift'); mac = read('dm/host/front_mac.m'); pad_map = read('dm/host/pad_map.h'); hid = read('dm/host/hle_hid.c')
        envs = ['DM_PAD_LAYOUT', 'DM_STICK_SWAP', 'DM_STICK_INVERT', 'DM_STICK_DEAD', 'DM_MOTION', 'DM_MOTION_SCALE']
        rows = settings_rows()
        for env in envs:
            with self.subTest(env=env):
                self.assertIn(rows[env][1], ('choice', 'toggle'))   # the menu offers choice and toggle rows only
                self.assertEqual(rows[env][5], 'Controls')
                self.assertIn(f'"{env}"', pad_map)   # pad_map_envs: what dm_setting_live answers for
        self.assertIn('static const char *const pad_map_envs[6] = {' + ', '.join(f'"{e}"' for e in envs) + '};', pad_map)
        self.assertIn('LauncherModel.gateController', menu)
        self.assertIn('static let gateController = [' + ', '.join(f'"{e}"' for e in envs + ['DM_STICK_MOTION']) + ']', read('dm/ios/Sources/LauncherPanel.swift'))
        # a pick: the host's map read again under the menu's lock and replaced with one atomic store; the phone's sensors follow Motion controls
        self.assertIn('if (pad_map_env(env)) { if (value) { dm_pad_map_reload(front_env_copy); dm_gamepad_motion_changed(); } return true; }', self.live)
        self.assertIn('if (pad_map_env(env)) { if (value) dm_pad_map_reload(front_env_copy); return true; }', body(mac, 'bool dm_setting_live(const char *env, const char *value) {'))
        self.assertIn('atomic_store_explicit(&g_pad_map, pad_map_pack(m), memory_order_release);', body(hid, 'void dm_pad_map_set(pad_map m) {'))
        self.assertIn('if (!copy(pad_map_envs[i], v[i], sizeof v[i]))', body(hid, 'void dm_pad_map_reload(int (*copy)(const char *name, char *out, size_t cap)) {'))
        # read from the environment once, on the main thread at the start, before the menu exists; the host's motion reads the start's state, not the live variable
        self.assertIn('(void)dm_pad_map();', body(self.front, '- (void)startGame {'))
        self.assertIn('(void)dm_pad_map();', body(mac, 'static void pads_start(void) {'))
        self.assertIn('g_motion_off = dm_pad_map_motion_started_off();', body(hid, 'static void motion_env(void) {'))
        self.assertNotIn('getenv("DM_MOTION")', body(hid, 'static void motion_env(void) {'))
        self.assertIn('!(dm_pad_map().flags & PAD_MAP_MOTION_OFF)', body(self.pad, 'static void sensors_apply(void) {'))
        # Motion controls turned on after a start with motion off waits for the next start, and says so on both menus (front_setting.h)
        self.assertIn('"Turns on at the next start"', body(read('dm/host/front_setting.h'), 'static inline const char *front_setting_motion_why(const char *env, int started_off, int on) {'))
        for front in (self.front, mac): self.assertIn('front_setting_motion_why(env, dm_pad_map_motion_started_off()', body(front, 'const char *dm_setting_why(const char *env) {'))
        # the menu's row: Controls, the Controller group (the customized line first) and the Touch controls group
        group = body(menu, '@MainActor private func controlsRow(_ m: LauncherModel, _ controller: [GameMenuItem], _ touch: [(setting: Setting, item: GameMenuItem)]) -> GameMenuItem {')
        for part in ('title: "Controls"', 'heading: "Controller"', 'heading: "Touch controls"', '"This controller is customized in Settings."', 'm.facts.customized == true', 'm.gateControlsValue', 'summary: true'):
            self.assertIn(part, group)
        self.assertIn('controllerEnvs.contains(s.env)', body(menu, '@MainActor func gameMenuSections() -> [GameMenuSection] {'))
        self.assertIn('name: .GCControllerUserCustomizationsDidChange', read('dm/ios/Sources/GameMenuPanel.swift'))
        # the game alone gets the map: the iPhone's chord, joining and the prompt read the pad first, its in-game panel reads GameController itself
        read_pad = body(self.pad, 'static void read_pad(GCController *c) {')
        self.assertLess(read_pad.index('pad_chord(c, pad_buttons(c))'), read_pad.index('pad_map_apply('))
        self.assertLess(read_pad.index('if (cp_poll()) return;'), read_pad.index('pad_map_apply('))
        self.assertLess(read_pad.index('pad_map_apply('), read_pad.index('dm_pad_set_player('))
        self.assertIn('pad_map_apply(&pm, PAD_MAP_NINTENDO, S2_DEAD_SHARE, &m, st);', body(self.pad, 'static void s2pad_read(s2_pad *d) {'))
        self.assertNotIn('dm_pad_map', read('dm/ios/Sources/GameMenuPanel.swift'))

    def test_the_touch_controls_rows_are_one_row_opening_a_page(self):   # the in-game menu only: the settings screen keeps its three rows
        menu = read('dm/ios/Sources/GameMenu.swift'); panel = read('dm/ios/Sources/GameMenuPanel.swift')
        self.assertIn('private let touchControlEnvs: Set<String> = ["DM_TOUCH_SIZE", "DM_TOUCH_OPACITY", "DM_TOUCH_HAPTICS"]', menu)
        sections = body(menu, '@MainActor func gameMenuSections() -> [GameMenuSection] {')
        self.assertIn('touchControlEnvs.contains(s.env)', sections)
        self.assertIn("touch.count > 1 ? [touchControlsRow(m, touch)] : touch.map(\\.item)", sections, 'one touch row alone stays a plain row')
        self.assertIn('m.rows(in: section)', sections, 'a row the device hides (Touch feedback without haptics) is not in the group, nor in its summary')
        group = body(menu, '@MainActor private func touchControlsRow(_ m: LauncherModel, _ rows: [(setting: Setting, item: GameMenuItem)]) -> GameMenuItem {')
        for part in ('title: "Touch controls"', 'summary: true', 'kind: .submenu(', 'r.item.currentOption', 'parts.joined(separator: " · ")', 'items: rows.map(\\.item)'):
            self.assertIn(part, group)
        self.assertIn('if case .choice = r.item.kind { return r.item.currentOption ?? m.shown(r.setting) }', group,
                      'a choice by its kind: an env file value no option has (DM_TOUCH_SIZE=0.9) is that value, not read as the switch')
        self.assertIn('dm_setting_why("DM_TOUCH_HAPTICS")', group, "hidden touch controls: Touch feedback's own note, in place of the values")
        self.assertIn('if (!dm_gamepad_touch_hidden()) return NULL;', body(self.front, 'const char *dm_setting_why(const char *env) {'))
        settings = read('dm/ios/Sources/LauncherSettings.swift') + read('dm/ios/Sources/Launcher.swift')
        self.assertNotIn('touchControlsRow', settings)
        # the panel: a choice on the page opens its options over it (find goes into submenus), and B goes back one page at a time
        self.assertIn('if case .submenu(let inner) = i.kind, let f = find(id, in: inner) { return f }', panel)
        self.assertIn('guard let last = stack.popLast() else { close(); return }', body(panel, 'func back() {'))
        self.assertIn('if let gone = stack.firstIndex(where: { find($0) == nil }) { stack.removeSubrange(gone...) }', body(panel, 'func refresh() {'),
                      'a page gone takes the pages opened from it too')
        self.assertIn('name: .GCControllerDidConnect', panel, "a controller while the panel is up: the rows again (Touch controls' summary)")
        self.assertIn('name: .GCControllerDidDisconnect', panel)
        self.assertIn('if overview, opens, !item.summary {', panel, 'the summary goes under the name, not beside it')
        self.assertIn('case .submenu where item.summary: return (item.subtitle ?? "").replacingOccurrences(of: " · ", with: ", ")', panel)   # VoiceOver: title, summary, button
        self.assertIn('.accessibilityHint(item.summary ? "" : item.subtitle ?? "")', panel)
        # the UIMenu (DM_GAME_MENU=system): a submenu with the rows in it
        self.assertIn('return UIMenu(title: i.title, subtitle: i.subtitle, image: image, children: uiMenuElements(sections))', body(menu, 'func uiMenuElement(_ i: GameMenuItem) -> UIMenuElement {'))

    def test_share_log_snapshots_and_anchors(self):
        menu = read('dm/ios/Sources/GameMenu.swift'); share = body(menu, 'func dmShareLog(from anchor: UIView?) {')
        for part in ('"log.txt"', '"log.prev.txt"', 'temporaryDirectory', 'copyItem(at: src, to: copy)', 'UIActivityViewController(activityItems: files',
                     'popoverPresentationController', 'pop.sourceView', 'fileExists(atPath: src.path)'):
            self.assertIn(part, share)
        self.assertLess(share.index('copyItem'), share.index('UIActivityViewController'))   # the sheet gets the copies, never the log being written
        self.assertIn('{ anchor in dmShareLog(from: anchor) }', menu)   # the menu button: the UIMenu's sender, the panel's anchor (an iPad's popover points at it)
        self.assertIn('perform?(action.sender as? UIView)', body(menu, 'func uiMenuElement(_ i: GameMenuItem) -> UIMenuElement {'))
        panel = read('dm/ios/Sources/GameMenuPanel.swift')
        self.assertIn('if item.closesMenu { close(); item.perform?(anchor); return }', panel)   # the panel goes first: the share sheet and its alert are the system's
        self.assertIn('GameMenuPanelModel(anchor: button)', panel)


if __name__ == '__main__':
    unittest.main()
