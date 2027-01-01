"""Regression tests for NX 18 iOS/macOS Gate & runtime audit fixes:
(a) DuoHarness symbol completeness & hle_bigstack -fno-lto wiring,
(b) Vitals peek/benchmark view attachment when DM_SHOW_FPS=0 & no VoiceOver timer loop,
(c) Switch 2 BLE input blocking/slot zeroing & info-bar chord masking,
(d) GameMenu More IDs ('discord.help') & promoted Beam 'Exit to Overview' deduplication,
(e) Separated-layout top-bar double-tap hit-testing (inTopBarArea:)."""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]


def read(rel: str) -> str:
    return (REPO / rel).read_text(encoding='utf-8')


def body(src: str, header: str) -> str:
    i = src.index(header)
    j = src.index('{', i)
    depth = 0
    for k in range(j, len(src)):
        depth += {'{': 1, '}': -1}.get(src[k], 0)
        if not depth:
            return src[j:k + 1]
    raise AssertionError(header)


class X3AuditRegressions(unittest.TestCase):
    def test_a_duoharness_symbols_and_bigstack_nolto(self):
        duo_yml = read('dm/ios/tests/duo/project.yml')
        stubs = read('dm/ios/tests/duo/Sources/DuoRuntimeStubs.m')
        vitals = read('dm/ios/Sources/DmVitals.m')
        self.assertIn('../../Sources/NX18GameContext.swift', duo_yml)
        # Strong dm_vitals_bench_* live in DmVitals.m and must not be duplicated in DuoRuntimeStubs.m
        self.assertIn('void dm_vitals_bench_start(void)', vitals)
        self.assertIn('int dm_vitals_bench_status(', vitals)
        self.assertNotIn('dm_vitals_bench_start', stubs)
        self.assertNotIn('dm_vitals_bench_status', stubs)
        # Required non-weak runtime stubs in DuoRuntimeStubs.m
        self.assertIn('bool dm_replay_clip_available(void)', stubs)
        self.assertIn('bool dm_replay_clip_save(const char *out_mp4_path, void (*done)(void *ctx, const char *path, int ok), void *ctx)', stubs)
        self.assertIn('int dm_audio_io_effective_ms(void)', stubs)
        # hle_bigstack.c must be routed out of ThinLTO matching dm/host/Makefile LTO_SKIP
        ios_yml = read('dm/ios/project.yml')
        gen_build = read('dm/ios/tools/gen_build.py')
        self.assertIn('Gen/nolto/hle_bigstack.c', ios_yml)
        self.assertIn('compilerFlags: "-fno-lto"', ios_yml)
        self.assertIn("want_nolto['hle_bigstack.c'] = s", gen_build)

    def test_b_vitals_peek_when_off_and_no_voiceover_timer_loop(self):
        front = read('dm/ios/Sources/front_ios.m')
        vitals = read('dm/ios/Sources/DmVitals.m')
        apply_v = body(front, '- (void)applyVitals:(int)level {')
        self.assertIn('if (!self.vitals) { self.vitals = dm_vitals_view(); [self.view addSubview:self.vitals]; }', apply_v)
        self.assertNotIn('if (level && !self.vitals)', apply_v)
        peek = body(vitals, 'void dm_vitals_peek(int force_if_off)')
        self.assertIn('[g_view.superview setNeedsLayout]', peek)
        arm = body(vitals, 'static void vit_arm_peek_timer(void)')
        self.assertIn('if (UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) return;', arm)
        fire = body(vitals, 'static void vit_peek_fire(void)')
        self.assertNotIn('vit_arm_peek_timer();', fire)

    def test_c_switch2_ble_input_blocking_slot_zeroing_and_info_chord_mask(self):
        pad = read('dm/ios/Sources/DmGamepad.m')
        blocked = body(pad, 'static int s2pad_blocked(void)')
        self.assertIn('g_menu_block', blocked)
        self.assertIn('g_editing', blocked)
        s2read = body(pad, 'static void s2pad_read(s2_pad *d) {')
        self.assertIn('if (g_s2_off || g_editing) return;', s2read)
        self.assertIn('if (g_menu_block == 1 || (g_menu_block == 2 && (m || pads_any_pressed()))) return;', s2read)
        any_pressed = body(pad, 'static BOOL pads_any_pressed(void)')
        self.assertIn('dm_switch2_pads()', any_pressed)
        release = body(pad, 'static void pads_release_game(void) {')
        self.assertIn('pad_slot_mask(&g_slots)', release)
        prompt = body(pad, 'int front_ctrl_support(int min, int max)')
        self.assertIn('pad_slot_mask(&g_slots)', prompt)
        # Info-bar controller chords must be masked out of buttons sent to the game
        self.assertIn('INFO_CHORD_L3R3', pad)
        self.assertIn('INFO_CHORD_MINUSL', pad)
        rp = body(pad, 'static void read_pad(GCController *c)')
        self.assertIn('uint64_t info_mask = g ? pad_info_bar_toggle(g) : 0;', rp)
        self.assertIn('pad_chord(c, pad_buttons(c)) & ~info_mask', rp)

    def test_d_game_menu_discord_and_no_duplicate_exit_id(self):
        menu = read('dm/ios/Sources/GameMenu.swift')
        more_defs = re.findall(r'let gameMenuMoreIDs: Set<String> = \[([^\]]+)\]', menu)
        self.assertEqual(len(more_defs), 2, 'iOS and macOS gameMenuMoreIDs definitions')
        for items in more_defs:
            self.assertIn('"discord.help"', items)
        home = body(menu, '@MainActor func gameMenuHome() -> GameMenuHome')
        self.assertIn('(!promotedExit || $0.id != GameMenuExit.rowID)', home)

    def test_e_separated_layout_top_bar_hit_test(self):
        pad = read('dm/ios/Sources/DmGamepad.m')
        hit = body(pad, '- (BOOL)inTopBarArea:(CGPoint)p')
        self.assertIn('if (_layout.separated)', hit)
        self.assertIn('CGRectGetMinY(self.safe)', hit)
        self.assertIn('MAX(self.safeAreaInsets.top, 12.0)', hit)
        # Verify menuShow refreshes superview layout so expanded Vitals avoids _menu
        show = body(pad, '- (void)menuShow')
        self.assertIn('if (wasHidden) [self.superview setNeedsLayout];', show)

    def test_f_game_panel_shown_is_off_main_thread_safe(self):
        panel = read('dm/ios/Sources/GameMenuPanel.swift')
        shown = body(panel, 'public func dmGamePanelShown() -> Bool')
        self.assertNotIn('MainActor.assumeIsolated', shown)
        self.assertIn('gameMenuPanelShownAtomic.load', shown)
        open_fn = body(panel, 'public func dmGamePanelOpen(_ anchor: UnsafeMutableRawPointer) -> Bool')
        self.assertIn('gameMenuPanelShownAtomic.store(true', open_fn)
        close_fn = body(panel, '@MainActor func gameMenuPanelClose()')
        self.assertIn('gameMenuPanelShownAtomic.store(false', close_fn)

    def test_g_iphone_duo_companion_deck_wiring(self):
        hdr = read('dm/ios/Sources/DmGameMenu.h')
        pad = read('dm/ios/Sources/DmGamepad.m')
        front = read('dm/ios/Sources/front_ios.m')
        deck = read('dm/ios/Sources/DuoCompanionDeck.swift')
        hinge = read('beam/ios/Sources/Console/BeamDuoHinge.swift')
        root = read('beam/ios/Sources/Console/BeamIOSConsoleRootView.swift')
        stream = read('beam/ios/Sources/Console/BeamStreamView.swift')
        settings = read('beam/ios/Sources/Console/ConsoleSettingsView.swift')
        for sym in ('dm_duo_touch_set', 'dm_duo_shake_set', 'dm_duo_turbo_mask_set',
                    'dm_duo_companion_sync', 'dm_duo_companion_teardown'):
            self.assertIn(sym, hdr)
        self.assertIn('g_duo_btn = 0;', body(pad, 'void dm_gamepad_reset(void) {'))
        self.assertIn('__attribute__((weak)) void dm_duo_companion_sync', front)
        self.assertIn('__attribute__((weak)) void dm_duo_companion_teardown', front)
        self.assertIn('@_cdecl("dm_duo_companion_sync")', deck)
        self.assertIn('@_cdecl("dm_duo_companion_teardown")', deck)
        self.assertIn('UIHingeInteraction', hinge)
        self.assertIn('reservedRegions(kind: .division', hinge)
        self.assertIn('BeamDuoConsoleSplitView', root)
        self.assertIn('BeamStreamDuoDeckView', stream)
        self.assertIn('NX18DuoCompanionEnabled', settings)

    def test_h_ios_file_pickers_avoid_folder_mixing_and_file_importer(self):
        # iOS Beam, Gate, and Ray views must present UIDocumentPickerViewController directly via
        # UIKit (never via SwiftUI .fileImporter or a SwiftUI .sheet-wrapped UIViewControllerRepresentable,
        # which leaves folder pickers stuck open when tapping Open inside nested sheets), and must
        # never mix UTType.folder with file types.
        for rel in (
            'dm/ios/Sources/NX18ProfileFlow.swift',
            'dm/ios/Sources/Launcher.swift',
            'beam/ios/Sources/Console/BeamIOSConsoleRootView.swift',
            'beam/ios/Sources/Console/ConsoleSettingsView.swift',
            'beam/ios/Sources/Console/ConsoleBuildImportView.swift',
            'beam/ios/Sources/Console/ConsoleAmiiboShelf.swift',
            'beam/ios/Sources/Console/ConsoleGameSheetView.swift',
            'ray/ios/Sources/RayIOSRootView.swift',
        ):
            src = read(rel)
            self.assertNotIn('.fileImporter(', src, f'Unexpected .fileImporter in {rel}')
            for legacy in ('NX18FolderPicker', 'ConsoleFolderPicker', 'ConsoleFilePicker', 'RayIOSFilePicker'):
                self.assertIsNone(re.search(rf'\b{legacy}\b', src), f'Unexpected sheet-wrapped {legacy} in {rel}')

        flow = read('dm/ios/Sources/NX18ProfileFlow.swift')
        picker = body(flow, 'enum NX18IOSDocumentPicker')
        self.assertIn('$0 != .folder && $0 != .directory', picker)
        self.assertIn('UIDocumentPickerViewController(forOpeningContentTypes: resolvedTypes, asCopy: asCopy)', picker)
        self.assertIn('presenter.present(picker, animated: true)', picker)
        self.assertIn('controller.dismiss(animated: true)', picker)
        self.assertIn('fm.moveItem(at: src, to: dst)', picker)
        after_read = body(flow, 'private func afterRead(_ found: NX18ProfileSync.Found?, folder: URL)')
        self.assertIn('NX18IOSDocumentPicker.whenIdle', after_read)

        ray = read('ray/ios/Sources/RayIOSRootView.swift')
        ray_picker = body(ray, 'private enum RayIOSDocumentPicker')
        self.assertIn('presenter.present(picker, animated: true)', ray_picker)
        self.assertIn('controller.dismiss(animated: true)', ray_picker)

        mii = read('beam/ios/Sources/Console/MiiStudio/NX18MiiStudioView.swift')
        self.assertIn('NX18IOSDocumentPicker.presentFiles(', mii)
        self.assertIn('NX18IOSDocumentPicker.presentFolder', mii)
        self.assertNotIn('ConsoleFilePicker', mii)
        self.assertNotIn('ConsoleFolderPicker', mii)
        # Ensure .fileImporter in shared MiiStudio is only in the macOS (#if os(macOS)) branch.
        self.assertIn('#if os(macOS)\n        .fileImporter(', mii)

        cart_lib = read('beam/ios/Sources/Console/CartridgeLibrary.swift')
        is_ext = body(cart_lib, 'nonisolated static func isExternalURL(_ url: URL, documentsURL: URL) -> Bool')
        self.assertIn('FileManager.default.temporaryDirectory', is_ext)
        self.assertIn('NSHomeDirectory()', is_ext)

    def test_bundle_identity_mismatch_detection_and_profile_import_fallback(self):
        signing = read('beam/ios/Sources/Console/SigningEnvironment.swift')
        self.assertIn('enum BundleIdentityStatus', signing)
        self.assertIn('nonisolated static func stripTeamPrefix(', signing)
        self.assertIn('nonisolated static func evaluate(\n        bundleID:', signing)
        self.assertIn('private(set) var bundleIdentityStatus: BundleIdentityStatus = .readFromMainBundle()', signing)

        settings = read('beam/ios/Sources/Console/ConsoleSettingsView.swift')
        self.assertIn('signingEnv.bundleIdentityStatus.mismatchBannerText', settings)
        self.assertIn('diagRow(\n                "Bundle ID Match"', settings)
        self.assertIn('Import Profile Files…', settings)
        picker_fn = body(settings, 'private func presentProfileFilesPicker()')
        self.assertIn('NX18IOSDocumentPicker.presentFiles(', picker_fn)
        self.assertIn('allowsMultipleSelection: true', picker_fn)
        self.assertIn('asCopy: true', picker_fn)

        diag = read('beam/ios/Sources/Console/BeamDiagnosticsExporter.swift')
        self.assertIn('BundleIdentityStatus.readFromMainBundle().isMismatch', diag)

        build_sh = read('beam/ios/build_beam_ios.sh')
        self.assertIn('NFC_ON="${NX18_IOS_NFC:-}"', build_sh)
        self.assertIn('if [[ -z "$NFC_ON" ]]; then', build_sh)
        self.assertIn('NFC_ON="0"', build_sh)
        self.assertIn('<dict/>', build_sh)

    def test_user_seed_hygiene_hydration_and_beaming_progress_bars(self):
        gitignore = read('.gitignore')
        self.assertIn('beam/ios/Resources/NX18UserSeed/', gitignore)

        ios_proj = read('beam/ios/project.yml')
        self.assertIn('path: Resources/NX18UserSeed', ios_proj)
        # NX18UserSeed must only appear once (on NX18BeamIOS target, never on widget/activity extensions).
        self.assertEqual(ios_proj.count('Resources/NX18UserSeed'), 1)

        build_sh = read('beam/ios/build_beam_ios.sh')
        self.assertIn('USER_SEED_DIR="$RES_DIR/NX18UserSeed"', build_sh)
        self.assertIn('"populated": false', build_sh)

        main_m = read('beam/ios/Sources/Boot/BeamIOSMain.m')
        self.assertIn('[BeamIOSConsoleHosting applyBundledUserSeedIfNeeded];', main_m)
        self.assertLess(
            main_m.index('[BeamIOSConsoleHosting applyBundledUserSeedIfNeeded];'),
            main_m.index('try_boot_active_cartridge();'),
        )

        hydrator = read('beam/ios/Sources/Console/BeamUserSeedHydrator.swift')
        self.assertIn('appliedSeedIDDefaultsKey', hydrator)
        self.assertIn('NX18Profile.applySeed', hydrator)
        self.assertIn('NX18Controls.applySeed', hydrator)
        self.assertIn('ConsoleSocialCrypto.seedKeyBundleIfAbsent', hydrator)
        self.assertIn('ConsoleSaveSnapshotManager.create', hydrator)

        packaging = read('beam/ios/Sources/Console/PackagingManager.swift')
        self.assertGreaterEqual(packaging.count('BeamUserSeedHydrator.folderName'), 2)
        self.assertIn('var progressFraction: Double? = nil', packaging)

        mac_installer = read('beam/Sources/Model/IOSWidgetInstaller.swift')
        self.assertIn('struct BeamTransferTelemetry', mac_installer)
        self.assertIn('BeamUserSeedBuilder.stagePersonalSeed', mac_installer)
        self.assertIn('BeamUserSeedBuilder.writeEmpty', mac_installer)

        mac_server = read('beam/Sources/Model/BeamLinkServer.swift')
        self.assertIn('var activeOutgoingTransfers: [OutgoingBeamTransfer]', mac_server)
        self.assertIn('func issuePreauthorizedPairing(', mac_server)

        import_view = read('beam/ios/Sources/Console/ConsoleBuildImportView.swift')
        self.assertIn('ProgressView(value: min(max(active.fraction, 0), 1))', import_view)

        stream_view = read('beam/ios/Sources/Console/BeamStreamView.swift')
        self.assertIn('client.connectFraction', stream_view)

    def test_missing_icon_hardening_launch_loop_guard_and_nx_media_export(self):
        # 1. Unified Beam Console Deck disables AppIcon fallback on LauncherArtwork.load;
        #    LauncherArtwork validates ImageIO decodes and normalizes appIcon().
        art = read('dm/ios/Sources/LauncherArt.swift')
        self.assertIn('useAppIconFallback: Bool = true', art)
        self.assertIn('private static func decodeImageFile(', art)
        self.assertIn('let locations: [CGFloat] = [0, 1]', art)
        self.assertIn('if let cg = image?.cgImage, cg.width > 0, cg.height > 0', art)

        deck = read('beam/ios/Sources/Console/BeamGamePageView.swift')
        self.assertIn('LauncherArtwork.load(content, focusDefaults: ctx.userDefaults, useAppIconFallback: false)', deck)

        # 2. WidgetKit asset sync must reject undecodable files rather than copying raw bytes.
        widget_shared = read('beam/ios/Shared/IOSWidgetShared.swift')
        downscale = body(widget_shared, 'private static func writeDownscaledAsset(from src: URL, to dst: URL, maxPixelSize: Int) -> Bool')
        self.assertIn('cgImage.width > 0, cgImage.height > 0', downscale)
        self.assertNotIn('fm.copyItem(at: src, to: dst)', downscale)

        # 3. PendingNXFastLoadRecord circuit breaker prevents startup crash loops.
        link_client = read('beam/ios/Sources/Console/BeamLinkClient.swift')
        self.assertIn('case attemptCount = "attempt_count"', link_client)
        self.assertIn('if isAutomaticStartup && record.attemptCount >= 1 {', link_client)
        self.assertIn('record.attemptCount += 1', link_client)
        root_view = read('beam/ios/Sources/Console/BeamIOSConsoleRootView.swift')
        self.assertIn('isAutomaticStartup: true', root_view)

        # 4. Finder File Sharing Documents/ inbox surfaces .nx and gives clear .ipa guidance.
        import_view = read('beam/ios/Sources/Console/ConsoleBuildImportView.swift')
        self.assertIn('Shared via Finder / Files (Documents)', import_view)
        self.assertIn('if ext == "ipa" {', import_view)
        self.assertIn('FlareStore, SideStore, or Feather', import_view)

        # 5. Weak stubs for Simulator/standalone builds match save_sync.h signatures.
        weak_c = read('beam/ios/Sources/Boot/HostBridgeWeak.c')
        self.assertIn('#include "save_sync.h"', weak_c)
        self.assertIn('const char *dm_save_title(void)', weak_c)
        self.assertIn('int save_sync_move(const char *save, const char *from, const char *to, const char *title, ss_move how, int wait_ms, char *out, size_t n)', weak_c)

        # 6. iOS exportPlayableVirtualCart stages dm/ user-imported media & cart designs.
        odb = read('beam/ios/Sources/Console/OnDeviceBuilder.swift')
        self.assertIn('gameDirURL.appending(path: "dm/\\(name)")', odb)
        self.assertIn('"art.jpg", "art.png"', odb)
        self.assertIn('"cart_design.json", "cart_label.jpg", "cart_banner.png"', odb)

        # 7. Mac VirtualCartManager.startPacking enriches Data-Only .nx exports with media/fallback icon.
        vcm = read('beam/Sources/Model/VirtualCartManager.swift')
        start_pack = body(vcm, 'func startPacking(')
        self.assertIn('"enrich-cart"', start_pack)
        self.assertIn('Self.mediaArguments(for: currentGame', start_pack)

    def test_virtual_cart_tool_collect_media_preserves_settled_icon_and_fallback(self):
        import importlib.util
        import tempfile

        spec = importlib.util.spec_from_file_location('virtual_cart_tool_under_test', REPO / 'dm/tools/virtual_cart_tool.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        with tempfile.TemporaryDirectory() as td:
            work_dir = Path(td) / 'work'
            art_dir = work_dir / 'art'
            art_dir.mkdir(parents=True)
            icon_jpg = art_dir / 'icon.jpg'
            icon_jpg.write_bytes(b'\xff\xd8\xff\xe0FAKEICON')
            art_png = art_dir / 'art.png'
            art_png.write_bytes(b'\x89PNG\r\n\x1a\nFAKEART')

            got = mod._collect_media_sources(work_dir, extract_dir=None, title_id='04007EF01F8AE000')
            self.assertEqual(got.get('icon.jpg'), icon_jpg)
            self.assertEqual(got.get('art.png'), art_png)

        with tempfile.TemporaryDirectory() as td2:
            work_dir2 = Path(td2) / 'work'
            work_dir2.mkdir(parents=True)
            got2 = mod._collect_media_sources(work_dir2, extract_dir=None, title_id='04007EF01F8AE000')
            self.assertIn('icon.png', got2)
            self.assertTrue(got2['icon.png'].is_file())

    def test_android_ray_dual_screen_home_default_keeps_gameplay_unchanged(self):
        main_kt = read('ray/android/app/src/main/java/org/nx18/ray/MainActivity.kt')
        # Gameplay routing must stay stream-on-primary / deck-on-secondary by default.
        self.assertIn('if (swapDualScreens) deckContent() else streamContent()', main_kt)
        self.assertIn('if (swapDualScreens) streamContent() else deckContent()', main_kt)
        # Home routing defaults to Companion library on primary (top) / hero showcase on secondary (bottom).
        self.assertIn('if (swapDualScreens) heroShowcase() else wrappedShell()', main_kt)
        self.assertIn('if (swapDualScreens) wrappedShell() else heroShowcase()', main_kt)

        dual_kt = read('ray/android/app/src/main/java/org/nx18/ray/RayDualScreen.kt')
        hero = body(dual_kt, 'fun DualScreenHeroShowcase(')
        self.assertIn('BoxWithConstraints(', hero)
        self.assertIn('val compact = maxWidth < 600.dp', hero)

    def test_nx18_card_vertical_scroll_fallback_and_beam_link_qr_generator(self):
        card = read('dm/ios/Sources/NX18Card.swift')
        self.assertIn('ViewThatFits(in: .vertical)', card)
        self.assertIn('private var scrollingCardBody: some View', card)
        self.assertIn('.scrollBounceBehavior(.basedOnSize)', card)

        launcher = read('dm/ios/Sources/Launcher.swift')
        self.assertIn('maxHeight: max(220, g.size.height - topPad - bottomPad)', launcher)

        server = read('beam/Sources/Model/BeamLinkServer.swift')
        self.assertIn('func pairingQRURL(', server)
        self.assertIn('comps.scheme = "nx18beam"', server)
        self.assertIn('comps.host = "pair"', server)

        ios_sec = read('beam/Sources/Views/BeamIOSConsoleSection.swift')
        self.assertIn('struct BeamLinkPairingQRCard: View', ios_sec)
        self.assertIn('BeamQRCodeRenderer.image(for: qrURL.absoluteString)', ios_sec)
        self.assertIn('Pair iPhone / iPad via QR…', ios_sec)

        devices_sec = read('beam/Sources/Views/DevicesSection.swift')
        self.assertIn('BeamLinkPairingQRCard(inline: false)', devices_sec)

        import_view = read('beam/ios/Sources/Console/ConsoleBuildImportView.swift')
        self.assertNotIn('iOS & Widgets', import_view)
        self.assertIn('iOS & Signing (or Multiplayer & LAN)', import_view)

        signing = read('beam/ios/Sources/Console/SigningEnvironment.swift')
        self.assertIn('Fix File Import', signing)

    def test_i_stream_p1_default_touch_gamepad_and_controller_reconnect(self):
        hub = read('beam/ios/Sources/Console/BeamStreamHubSheet.swift')
        self.assertIn('@AppStorage("nx18.stream.gameShareHostP1") private var hostPlaysP1: Bool = false', hub)
        self.assertNotIn('@AppStorage("nx18.stream.hostPlaysP1") private var hostPlaysP1: Bool = true', hub)

        stream_view = read('beam/ios/Sources/Console/BeamStreamView.swift')
        self.assertIn('struct BeamStreamTouchGamepadView: UIViewRepresentable', stream_view)
        self.assertIn('try? await Task.sleep(for: .seconds(5))', stream_view)
        self.assertIn('private func fittedVideoRect() -> CGRect', stream_view)
        self.assertNotIn('guard touchEnabled', stream_view)

        duo_hinge = read('beam/ios/Sources/Console/BeamDuoHinge.swift')
        self.assertIn('case gamepad = "Gamepad"', duo_hinge)

        stream_client = read('beam/ios/Sources/Console/BeamStreamClient.swift')
        self.assertIn('let pads = GCController.controllers().compactMap(\\.extendedGamepad)', stream_client)
        self.assertIn('func setVirtualRightStick(x: Int32, y: Int32)', stream_client)
        self.assertIn('func resetVirtualInput()', stream_client)

        ray_player = read('ray/ios/Sources/IOSRayStreamPlayer.swift')
        self.assertIn('let pads = GCController.controllers().compactMap(\\.extendedGamepad)', ray_player)

        pad = read('dm/ios/Sources/DmGamepad.m')
        listen_body = body(pad, 'static BOOL pad_listen(GCController *c) {')
        self.assertIn('g_listening', listen_body)
        self.assertNotIn('if (g.valueChangedHandler) return NO;', listen_body)
        changed_body = body(pad, '- (void)padsChanged:(NSNotification *)note {')
        self.assertIn('if (!NSThread.isMainThread)', changed_body)

        launcher_ctrl = read('dm/ios/Sources/LauncherController.swift')
        self.assertIn('@_cdecl("dm_launcher_pad_wake")', launcher_ctrl)
        self.assertIn('@_cdecl("dm_launcher_pad_claimed")', launcher_ctrl)

        panel = read('dm/ios/Sources/GameMenuPanel.swift')
        self.assertIn('LauncherGamepad.handBack()', body(panel, '@MainActor func gameMenuPanelClose() {'))

        root = read('beam/ios/Sources/Console/BeamIOSConsoleRootView.swift')
        self.assertIn('LauncherGamepad.handBack()', body(root, 'private func releaseAllUIResourcesForGameplay() {'))

        cart_lib = read('beam/ios/Sources/Console/CartridgeLibrary.swift')
        self.assertIn('LauncherGamepad.handBack()', body(cart_lib, 'private func performCartridgeLaunch('))

    def test_j_beaming_progress_streaming_and_unfolded_duo_toolbar(self):
        devctl = read('beam/Sources/Model/DeviceCtl.swift')
        self.assertIn('usePTYForProgress: Bool = false', devctl)
        self.assertIn('Darwin.openpty(', devctl)
        self.assertIn('PROC_PIDFDVNODEPATHINFO', devctl)
        self.assertIn('DeviceCtl.listFiles(of: bundleID, on: device, subdirectory: destParentDir)', devctl)

        bg = read('beam/ios/Sources/Console/BeamBackgroundTransfer.swift')
        self.assertIn('var progressHeartbeat: DispatchSourceTimer?', bg)
        self.assertIn('private func pollProgressHeartbeat(active: ActiveDownload)', bg)
        self.assertIn('max(task.countOfBytesReceived, task.progress.completedUnitCount)', bg)

        link_client = read('beam/ios/Sources/Console/BeamLinkClient.swift')
        self.assertIn('private static func formatTransferBytePair(received: Int64, total: Int64) -> String', link_client)
        self.assertIn('Starting · ', link_client)

        launcher = read('dm/ios/Sources/Launcher.swift')
        self.assertIn('var alwaysExpanded: Bool = false', launcher)
        self.assertIn('let expanded = alwaysExpanded || isExpanded', launcher)
        self.assertIn('@State private var topBarAlwaysExpanded: Bool = false', launcher)
        self.assertIn('ViewThatFits(in: .horizontal)', launcher)

        overview = read('beam/ios/Sources/Console/BeamOverviewGridView.swift')
        self.assertIn('@State private var toolsAlwaysExpanded: Bool = false', overview)
        self.assertIn('alwaysExpanded: expandAlways', overview)

        root = read('beam/ios/Sources/Console/BeamIOSConsoleRootView.swift')
        self.assertIn('@State private var emptyToolsAlwaysExpanded: Bool = false', root)
        self.assertIn('alwaysExpanded: expandAlways', root)

        stream_view = read('beam/ios/Sources/Console/BeamStreamView.swift')
        self.assertIn('private func streamHUDRow(', stream_view)
        self.assertIn('let isUnfolded = hudGeo.size.width >= 660', stream_view)


if __name__ == '__main__':
    unittest.main()
