"""The touch layout editor (dm/ios/Sources/TouchLayout.h, TouchLayout.swift, TouchLayoutEditor.swift; DmGamepad.m). touch_layout_check.c runs the layout data and the combo
buttons' presses on the Mac (defaults equal to the old constants, places relative to the safe area, reset, Hold, Toggle, Turbo's rates); launcher_storage_check.swift runs the file
(test_launcher_storage). Here, in the sources: combos bypass the controller map, the touch path reads the layout only at a pick and when the editor closes, Turbo's one timer and
no other, the two Edit layout buttons, the NX 18 folder's look, the names agreeing between C and Swift, and the Duo harness compiling the new files."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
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


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS toolchain')
class TouchLayoutCheck(unittest.TestCase):
    def test_layout_data_and_combos(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / 'touch_layout_check'
            r = subprocess.run(['xcrun', '-sdk', 'macosx', 'clang', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-I', str(REPO / 'dm/ios/Sources'), '-I', str(REPO / 'dm/host'),
                                '-o', str(exe), str(Path(__file__).with_name('touch_layout_check.c')), '-framework', 'CoreGraphics'], capture_output=True, text=True, timeout=300)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            r = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('touch layout: 0 failed', r.stdout)


class TouchLayoutWiring(unittest.TestCase):
    def setUp(self):
        self.pad = read('dm/ios/Sources/DmGamepad.m'); self.h = read('dm/ios/Sources/TouchLayout.h'); self.swift = read('dm/ios/Sources/TouchLayout.swift')
        self.editor = read('dm/ios/Sources/TouchLayoutEditor.swift'); self.menu = read('dm/ios/Sources/GameMenu.swift'); self.panel = read('dm/ios/Sources/LauncherPanel.swift')

    def test_combos_bypass_the_controller_map(self):
        # A combo's presses join the touch gamepad's (g_touch_btn, handed to dm_input_set), which no controller map touches: the map applies to physical controllers only
        rec = body(self.pad, '- (void)recompute {')
        self.assertIn('combo = tl_combos_buttons(&_tl, _comboState, now);', rec)
        self.assertIn('g_touch_btn = face | dpad | btn | combo;', rec)
        self.assertNotIn('pad_map', rec)
        self.assertIn('dm_input_set(g_touch_btn | g_shake_btn,', body(self.pad, 'static void publish(void) {'))
        self.assertNotIn('pad_map', body(read('dm/host/hle_hid.c'), 'void dm_input_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {'))
        self.assertIn('& 0xffffu', body(self.h, 'static inline uint64_t tl_combos_buttons('), 'a combo names the 16 Switch buttons only')

    def test_touch_path_reads_the_layout_once(self):
        load = body(self.pad, '- (void)loadTouchLayout {')
        self.assertIn('dm_touch_layout_load(', load)
        callers = [m.start() for m in re.finditer(r'\[self loadTouchLayout\]', self.pad)]
        self.assertEqual(len(callers), 4, 'the start, a layout pick, docked mode taking Tap away, the editor closing')
        for hot in ('- (void)touchesBegan:', '- (void)touchesMoved:', '- (void)endTouches:', '- (void)recompute {', '- (BOOL)menuTakes:', '- (int)btnAt:'):
            self.assertNotIn('dm_touch_layout_load', body(self.pad, hot))
            self.assertNotIn('loadTouchLayout', body(self.pad, hot))
        self.assertIn('if (_tl.ncombo) {', body(self.pad, '- (void)recompute {'), 'no combo: the recompute does what it did')

    def test_one_turbo_timer_only_while_held(self):
        arm = body(self.pad, '- (void)turboArm:(double)now {')
        self.assertIn('tl_combos_next_edge(&_tl, _comboState, now)', arm)
        self.assertIn('dispatch_source_cancel(_turbo); _turbo = nil;', arm, 'none held: the timer goes')
        self.assertIn('DISPATCH_TIME_FOREVER', arm, 'one shot, armed again for each edge')
        self.assertEqual(self.pad.count('dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER'), 1)
        self.assertIn('memset(_comboState, 0, sizeof _comboState);', body(self.pad, '- (void)reset {'), 'a reset releases a Toggle that is on')
        for t in ('Timer(', 'Timer.', 'CADisplayLink', 'asyncAfter'):
            self.assertNotIn(t, self.editor, 'the editor runs no timer')

    def test_names_agree(self):
        c_names = re.findall(r'\[TL_[A-Z0-9]+\]\s*=\s*\{"([a-z0-9]+)"', self.h)
        swift_items = re.findall(r'"([a-z0-9]+)"', self.swift[self.swift.index('static let items = ['):].split('\n', 1)[0])
        self.assertEqual(c_names[:-1], swift_items, 'the file\'s control names, in TL_ order')
        self.assertEqual(c_names[-1], 'menu')
        buttons = re.findall(r'"([a-z0-9]+)"', self.swift[self.swift.index('static let buttons = ['):].split('\n', 1)[0])
        self.assertEqual(buttons, ['a', 'b', 'x', 'y', 'l3', 'r3', 'l', 'r', 'zl', 'zr', 'plus', 'minus', 'left', 'up', 'right', 'down'], 'dm_input.h bit order')
        self.assertIn('enum { TL_COMBOS = 8 };', self.h); self.assertIn('static let maxCombos = 8', self.swift)
        self.assertIn('#define TL_SCALE_MIN 0.5', self.h); self.assertIn('#define TL_SCALE_MAX 1.6', self.h); self.assertIn('static let scaleRange = 0.5...1.6', self.swift)
        self.assertIn('#define TOUCH_QUADS 32', read('dm/host/touch_draw.h'))
        self.assertIn('S_N = S_COMBO + TL_COMBOS', self.pad, 'every combo has its picture in the game\'s frame (26 quads of 32)')

    def test_entry_points(self):
        self.assertIn('id: "controls.touch.edit", title: "Edit layout"', self.menu)
        self.assertIn('TouchLayoutEditor.openInGame(from: anchor)', self.menu)
        self.assertIn('closesMenu: true', self.menu[self.menu.index('id: "controls.touch.edit"'):].split('\n', 1)[0], 'the panel closes first')
        self.assertIn('actionRow(.action("touch.edit"), name: "Edit layout"', self.panel)
        self.assertIn('(.controls, .action("touch.edit"))', self.panel)
        ios = read('dm/ios/Sources/Launcher.swift')
        self.assertIn('case .action("touch.edit"): TouchLayoutEditor.openAtGate(m, titleID: gameContext.titleID)', ios, 'A on it with a controller')
        self.assertIn('lines.append([.action("touch.edit")])', ios)
        self.assertNotIn('touch.edit', read('dm/mac/Launcher.swift'), 'the Mac has no touch controls')
        # the game paused behind the editor, the controls hidden, the layout read again on close
        begin = body(self.pad, 'void dm_gamepad_edit_begin(void) {'); end = body(self.pad, 'void dm_gamepad_edit_end(void) {')
        self.assertIn('dm_applet_enter("touch layout editor");', begin); self.assertIn('pads_release_game();', begin); self.assertIn('dm_stall_menu(1);', begin)
        self.assertIn('dm_applet_leave();', end); self.assertIn('[g_view editEnd];', end)
        self.assertIn('[self loadTouchLayout];', body(self.pad, '- (void)editEnd {'))
        self.assertIn('if (_editing) ready = NO;', body(self.pad, '- (void)touchPublish {'), 'no controls in the game\'s frame under the editor')

    def test_menu_button_stays(self):
        # The menu button is no item of the layout: never moved, resized or hidden
        self.assertIn('- (CGPoint)menuCenter { CGRect s = self.safe; return CGPointMake(CGRectGetMidX(s), CGRectGetMinY(s) + MAX(K_PILL_Y * self.u, _layout.separated ? 14 : 0)); }', self.pad)
        self.assertNotIn('"menu"', self.swift[self.swift.index('static let items = ['):].split('\n', 1)[0])

    def test_folder_sync(self):
        prof = read('dm/ios/Sources/NX18Profile.swift')
        self.assertIn('NX18TouchLayoutSync.pull(local: NX18TouchLayout.localRoot(), folder: folder, titleID: tid)', prof, 'the Gate\'s look at the NX 18 folder')
        done = body(self.editor, 'private func finish() {')
        self.assertIn('NX18Controls.profileOn(.standard)', done, 'only with the Profile and NX 18 folder on for the game')
        self.assertIn('NX18TouchLayoutSync.push(local: root, folder: folder, titleID: tid)', done)
        self.assertIn('DispatchQueue.global(qos: .utility).async', done, 'off the main thread')
        self.assertIn('folder.appendingPathComponent(titleID.uppercased(), isDirectory: true).appendingPathComponent("Controls", isDirectory: true)', self.swift)

    def test_accessible(self):
        self.assertIn('accessibilityCustomActions', self.editor)
        for name in ('"Undo"', '"Reset to the game\'s layout"', '"Add button"', '"Done"', '"Size"'):
            self.assertIn(name, self.editor)
        self.assertIn('view.accessibilityViewIsModal = true', self.editor)

    def test_beam_draws_by_the_same_table(self):
        # Beam's canvas (the game page's Controls…) places every control by TouchLayout.h itself, through its bridging header, so it matches the phone exactly; it compiles
        # TouchLayout.swift for the file and its sync rather than a copy
        bridge = read('beam/Config/BeamBridging.h'); xc = read('beam/Config/Beam.xcconfig'); yml = read('beam/project.yml')
        canvas = read('beam/Sources/Views/TouchLayoutCanvas.swift')
        self.assertIn('#include "../../dm/ios/Sources/TouchLayout.h"', bridge)
        self.assertIn('SWIFT_OBJC_BRIDGING_HEADER = Config/BeamBridging.h', xc)
        self.assertIn('- path: ../dm/ios/Sources/TouchLayout.swift', yml)
        self.assertFalse((REPO / 'beam/Sources/Model/TouchLayout.swift').exists(), 'no copy of the file\'s code in Beam')
        self.assertIn('tl_geo_make(CGRect(x: 0, y: 0, width: width, height: height), top, left, bottom, right, 1)', canvas)
        for fn in ('tl_default_center(', 'tl_default_at(', 'tl_point(', 'tl_fraction(', 'tl_full_only('):
            self.assertIn(fn, canvas)
        for number in ('44, 40', '81, 82', '231, 64', '102, 40'):   # the table's distances stay in TouchLayout.h
            self.assertNotIn(number, canvas)
        # the iPhone Pro Max screen class (the iPhone 18 Pro Max, as front_ios.m names it) (2868 x 1320 pixels at 3x)
        self.assertIn('2868x1320', read('dm/ios/Sources/front_ios.m'))
        self.assertIn('name: "iPhone Pro Max", device: "iphone", width: 956, height: 440', canvas)
        for name in ('Move left', 'Move right', 'Move up', 'Move down', 'Larger', 'Smaller', '"Show" : "Hide"', '"Edit"', '"Remove"', 'onKeyPress', '.focusable('):
            self.assertIn(name, canvas, 'the canvas\'s VoiceOver actions and keyboard')
        for word in ('Timer', 'asyncAfter', 'NotificationCenter'):
            self.assertNotIn(word, canvas + read('beam/Sources/Model/BeamGameControls.swift') + read('beam/Sources/Views/GameControlsView.swift'), 'read on open, written on close')

    def test_duo_harness_compiles_the_new_files(self):
        yml = read('dm/ios/tests/duo/project.yml')
        for f in ('TouchLayout.swift', 'TouchLayoutEditor.swift'): self.assertIn(f'../../Sources/{f}', yml)
        stubs = read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m')
        self.assertIn('void dm_applet_enter(const char *name)', stubs); self.assertIn('void dm_applet_leave(void)', stubs)


if __name__ == '__main__':
    unittest.main()
