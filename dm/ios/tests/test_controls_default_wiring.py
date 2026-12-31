"""The controls for all my games (NX18-X2.0 remap-design §5, §6), checked in the sources where the storage check (launcher_storage_check.swift, which runs the model) cannot
reach: the six Controller keys are the same list everywhere, the Gate and the Mac window take the NX 18 folder's newer copy before the screen and the game, the Mac's start
without the window reads the Mac's copy after the saved choices (launcher.c), Use for all my games sits at the foot of the Controller group on every panel, the reads stay
event-driven (no timer), and Beam carries the copy as the Profile seed's neighbour."""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]
KEYS = ['DM_PAD_LAYOUT', 'DM_STICK_SWAP', 'DM_STICK_INVERT', 'DM_STICK_DEAD', 'DM_MOTION', 'DM_MOTION_SCALE']


def read(rel):
    return (REPO / rel).read_text(encoding='utf-8')


def body(src, header):
    """The text of the function whose definition starts with header, through its closing brace"""
    i = src.index(header); j = src.index('{', i); depth = 0
    for k in range(j, len(src)):
        depth += {'{': 1, '}': -1}.get(src[k], 0)
        if not depth: return src[j:k + 1]
    raise AssertionError(header)


def quoted(line):
    return re.findall(r'"(DM_[A-Z_]+)"', line)


class ControlsDefaultWiring(unittest.TestCase):
    def setUp(self):
        self.settings = read('dm/ios/Sources/LauncherSettings.swift'); self.panel = read('dm/ios/Sources/LauncherPanel.swift')
        self.menu = read('dm/ios/Sources/GameMenu.swift'); self.c = read('dm/mac/launcher.c'); self.mac = read('dm/mac/Launcher.swift')
        self.ios = read('dm/ios/Sources/Launcher.swift'); self.profile = read('dm/ios/Sources/NX18Profile.swift')

    def test_one_list_of_keys(self):
        for name, src, marker in (('NX18Controls.keys', self.settings, 'static let keys = ['), ('gateController', self.panel, 'static let gateController = ['),
                                  ('controllerEnvs', self.menu, 'private let controllerEnvs: Set<String> = ['), ('controls_keys', self.c, 'controls_keys[] = {')):
            line = src[src.index(marker):].split('\n', 1)[0]
            self.assertEqual(quoted(line), KEYS, name)
        rows = [l.split('\t')[0] for l in read('dm/games/settings.tsv').splitlines() if l.split('\t')[0] in KEYS]
        self.assertEqual(rows, KEYS, 'settings.tsv has the six rows, in this order')

    def test_the_gate_takes_the_folders_copy_after_its_look(self):
        appear = self.ios[self.ios.index('NX18Profile.shared.lookAtFolder()   // the NX 18 folder\'s Profile at Gate open'):].split('\n')
        self.assertIn('m.takeControlsDefault()', appear[1], 'the line after the Gate\'s look')
        look = body(self.profile, 'func lookAtFolder(')
        self.assertIn('NX18ControlsSync.pull(local: NX18Controls.localRoot(), folder: folder)', look, 'the same background read as the Profile, within its budget')
        self.assertIn('guard enabled', look, 'only with the Profile and NX 18 folder on')
        for src in (self.ios, self.mac):
            self.assertIn('.onChange(of: cardOpen) { if !cardOpen { m.takeControlsDefault() } }', src, 'the card (Profile switch, a folder) is followed when it closes')

    def test_the_mac_window_looks_before_its_model(self):
        launcher = body(self.mac, 'public func dmMacLauncher()')
        self.assertLess(launcher.index('NX18ControlsSync.look('), launcher.index('let model = LauncherModel(file.settings)'))
        self.assertIn('NX18Controls.profileOn(.standard)', launcher)

    def test_launcher_c_reads_the_macs_copy_without_the_window(self):
        self.assertIn('if (shown == 2) { saved_choices(); controls_env(); dm_mac_preset_env(); }', self.c, 'after the saved choices, before the preset')
        env = body(self.c, 'static void controls_env(void)')
        self.assertIn('nxnative/Controls/controls.txt', env)
        self.assertIn('profile_on(domain)', env)
        self.assertIn('getenv(k)) continue', env, 'an env file, the launch or an own choice wins')
        self.assertIn('saved_accepted(rule, cv, v)', env, 'only a value this build offers')

    def test_the_button_on_every_panel(self):
        page = body(self.panel, 'private var controlsPage: some View')
        self.assertIn('let controllerAll = m.gateControllerRows', page)
        self.assertLess(page.index('ForEach(Array(controllerAll.enumerated())'), page.index('controlsForAll'))
        self.assertLess(page.index('controlsForAll'), page.index('Touch controls'), 'the foot of the Controller group')
        self.assertIn('useControlsForAllGames()', body(self.panel, 'private var controlsForAll: some View'))
        self.assertIn('controlsForAllRow(m)', self.menu, 'the in-game menu')
        for src in (self.ios, self.mac):
            self.assertIn('[.action("controls.all")]', src, 'a controller reaches it')
            self.assertIn('case .action("controls.all"): if m.controlsShare == .ready { m.useControlsForAllGames() }', src)

    def test_reads_are_event_driven(self):
        part = self.settings[self.settings.index('// MARK: - The controls for all my games'):]
        for word in ('Timer', 'asyncAfter', 'NotificationCenter'):
            self.assertNotIn(word, part, 'no timer or polling: reads at a start, the Gate, the card, the window')

    def test_beam_carries_the_seed(self):
        dev = read('beam/Sources/Model/DeviceInstalls.swift'); sign = read('beam/Sources/Model/Signing.swift'); co = read('beam/Sources/Model/NX18Checkout.swift')
        self.assertIn('BeamControls.seed()', dev)
        self.assertIn('controlsSeed: controls', dev)
        self.assertIn('BeamControls.writeSeed(from: controls, to: stagedApp.appending(path: NX18Controls.seedFolder))', dev, 'the certificate route')
        self.assertIn('DM_CONTROLS_SEED=', sign)
        self.assertIn('a += ["--controls-seed", controlsSeed.path]', co)
        self.assertIn('BeamControls.seed()', read('beam/Sources/Model/Library.swift'), 'the IPA for other tools')
        self.assertIn('ControlsSettingsSection()', read('beam/Sources/Views/SettingsView.swift'))

    def test_beam_carries_the_games_own_controls(self):
        # The game page's Controls… (touch layout and this game's own Controller choices) rides with every iPhone or iPad build as NX18GameControlsSeed, on every route
        dev = read('beam/Sources/Model/DeviceInstalls.swift'); sign = read('beam/Sources/Model/Signing.swift'); co = read('beam/Sources/Model/NX18Checkout.swift')
        lib = read('beam/Sources/Model/Library.swift')
        self.assertIn('BeamGameControls.seed(titleID: ident.titleId)', dev)
        self.assertIn('gameControlsSeed: gameControls', dev, 'the Xcode route')
        self.assertIn('BeamGameControls.copySeed(gameControls, into: stagedApp)', dev, 'the certificate route')
        self.assertIn('DM_GAME_CONTROLS_SEED=', sign)
        self.assertIn('a += ["--game-controls-seed", gameControlsSeed.path]', co)
        self.assertIn('req.gameControlsSeed = await BeamGameControls.seed(titleID: ident.titleId)', lib, 'the IPA for other tools')
        self.assertIn('if let seed = req.gameControlsSeed { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) }', lib, 'the temporary folder removed')
        self.assertIn('GameControlsView(title: game.title, titleID: tid, devices: library.devices)', read('beam/Sources/Views/GameDetailView.swift'))

    def test_the_app_takes_the_games_seed_before_its_first_read(self):
        init = body(self.settings, 'init(_ settings: [Setting], defaults: UserDefaults = .standard, controlsRoot: URL? = NX18Controls.localRoot())')
        self.assertLess(init.index('NX18Controls.bundledGameSeed'), init.index('defaults.object(forKey: "launcher." + s.env)'), 'the seed before the saved choices are read')
        self.assertIn('if defaults === UserDefaults.standard { _ = NX18Controls.bundledGameSeed }', init, 'the app\'s own preferences only')
        seed = body(self.settings, 'static func applyGameSeed(')
        self.assertIn('mine >= st { return false }', seed, 'once per stamp, never an older one')
        touch = read('dm/ios/Sources/TouchLayout.swift')
        local_root = body(touch, 'static func localRoot() -> URL')
        self.assertIn('_ = bundledSeed', local_root, 'every read of the touch layout file goes through localRoot')
        self.assertIn('return localRoot(forTitleID: activeTID)', local_root)
        self.assertIn('NX18Controls.gameSeedFolder', body(touch, 'static let bundledSeed: Bool = {'))
        self.assertIn('NX18TouchLayout.read(NX18TouchLayout.localRoot())', read('dm/ios/Sources/TouchLayoutEditor.swift'), 'the pad\'s read (dm_touch_layout_load)')
        part = touch[touch.index('static func localRoot()'):touch.index('// This game\'s touch layout file and the NX 18 folder')]
        for word in ('Timer', 'asyncAfter', 'NotificationCenter'):
            self.assertNotIn(word, part)


if __name__ == '__main__':
    unittest.main()
