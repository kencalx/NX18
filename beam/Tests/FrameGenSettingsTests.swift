// Beam's Game Settings draw a Mac app's own dm/launcher.json with the Gate panel (GameSettingsView.swift): the Frame generation row (settings.tsv DM_FRAMEGEN) reads its caution,
// shows its note under its name, is saved as a personal row (no preset moves it), and its zero motion (also) is the game's to give at its start, never a saved choice
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct FrameGenSettingsTests {
    static let list = #"""
    {"schema": 1, "game": "0400486024DEC000", "console": "switch2", "presets": ["battery", "balanced", "quality"], "settings": [
     {"env": "DM_FPS_TARGET", "kind": "choice", "section": "Game", "label": "Frame rate", "note": "", "default": "60", "options": [["30", "30 fps"], ["60", "60 fps"]],
      "preset": {"battery": "30", "quality": "60", "performance": "60"}},
     {"env": "DM_FRAMEGEN", "kind": "toggle", "section": "Game", "label": "Frame generation", "note": "Shows 60 pictures a second when the game runs at 30. Adds a little input delay and uses more battery.",
      "default": "0", "on": "1", "off": "0", "hint": [{"when": ["DM_FPS_TARGET=60/120"], "why": "Works at 30 fps: set Frame rate to 30"}],
      "caution": "Not tested on this game yet: moving scenes may ghost.", "also": {"DM_FRAMEGEN_MOTION": "zero"}}]}
    """#

    @Test func theRowAsBeamDrawsAndSavesIt() throws {
        let file = try JSONDecoder().decode(SettingsFile.self, from: Data(Self.list.utf8))
        let suite = "org.nx18.beam.test.fg.\(UUID().uuidString.prefix(8).lowercased())"
        defer { ScratchPrefs.clean(suite) }
        let d = try #require(UserDefaults(suiteName: suite))
        let m = LauncherModel(file.settings, defaults: d)
        m.takeList(file)
        let fg = try #require(m.settings.first { $0.env == "DM_FRAMEGEN" })
        #expect(fg.caution == "Not tested on this game yet: moving scenes may ghost." && fg.also == ["DM_FRAMEGEN_MOTION": "zero"])
        #expect(m.gateSubline(fg) == fg.note, "its note under its name, not only in the strip")
        #expect(m.values["DM_FRAMEGEN"] == "0" && m.alsoSwitches.isEmpty, "off by default: no zero motion")
        #expect(m.reason(fg)?.why == "Works at 30 fps: set Frame rate to 30" && m.reason(fg)?.inactive == false, "at 60 fps: a hint, still selectable")
        #expect(m.gateCustomizeGroups.first { $0.title == "Other choices" }?.rows.contains { $0.env == "DM_FRAMEGEN" } == true, "under Customize › Other choices")
        m.applyPreset(.battery)
        #expect(m.values["DM_FRAMEGEN"] == "0", "a preset leaves it as it is")
        #expect(m.reason(fg) == nil, "at 30 fps the hint goes")
        m.values["DM_FRAMEGEN"] = "1"
        #expect(m.alsoSwitches.map(\.env) == ["DM_FRAMEGEN_MOTION"] || ProcessInfo.processInfo.environment["DM_FRAMEGEN_MOTION"] != nil, "on: the zero motion the game gives at its start")
        m.save()
        #expect(d.string(forKey: "launcher.DM_FRAMEGEN") == "1" && d.object(forKey: "launcher.DM_FRAMEGEN_MOTION") == nil, "saved as the game's own window saves it; its switch is not a choice")
        m.applyPreset(.balanced)
        #expect(m.values["DM_FRAMEGEN"] == "1", "Balanced keeps it too: a personal row")
        m.reset()
        #expect(m.values["DM_FRAMEGEN"] == "0", "Reset all settings turns it off")
    }
}

@MainActor @Suite struct MacGameSettingsX3Tests {
    static let macLauncherJSON = #"""
    {"schema": 1, "game": "010015100B514000", "console": "switch1", "presets": ["battery", "balanced", "quality"], "settings": [
      {"env": "DM_OPMODE", "kind": "choice", "section": "Game", "label": "Console mode", "note": "", "default": "1", "level": "basic", "options": [["1", "Docked"], ["0", "Handheld"]]},
      {"env": "DM_LANG", "kind": "choice", "section": "Game", "label": "Game language", "note": "", "default": "en-US", "level": "basic", "options": [["en-US", "American English"], ["ja", "Japanese"], ["fr", "French"]]},
      {"env": "DM_FULLSCREEN", "kind": "choice", "section": "Game", "label": "Display mode", "note": "", "default": "0", "level": "basic", "options": [["0", "Window"], ["1", "Fullscreen"]]},
      {"env": "DM_SHOW_FPS", "kind": "toggle", "section": "Game", "label": "Vitals", "note": "", "default": "0", "level": "basic", "on": "1", "off": "0"},
      {"env": "DM_RUMBLE", "kind": "toggle", "section": "Controls", "label": "Game rumble", "note": "", "default": "1", "level": "basic", "on": "1", "off": "0"},
      {"env": "DM_SW2", "kind": "toggle", "section": "Controls", "label": "Switch 2 controllers", "note": "", "default": "0", "level": "basic", "on": "1", "off": "0"},
      {"env": "DM_PAD_LAYOUT", "kind": "choice", "section": "Controls", "label": "Button layout", "note": "", "default": "switch", "options": [["switch", "Switch"], ["printed", "As printed"]]},
      {"env": "DM_FPS_TARGET", "kind": "choice", "section": "Game", "label": "Frame rate", "note": "", "default": "60", "options": [["30", "30 fps"], ["60", "60 fps"]], "preset": {"battery": "30", "quality": "60"}}
    ]}
    """#

    @Test func embeddedMacMainIDsAndTabMapping() throws {
        let file = try JSONDecoder().decode(SettingsFile.self, from: Data(Self.macLauncherJSON.utf8))
        let suite = "org.nx18.beam.test.x3.\(UUID().uuidString.prefix(8).lowercased())"
        defer { ScratchPrefs.clean(suite) }
        let d = try #require(UserDefaults(suiteName: suite))
        let m = LauncherModel(file.settings, defaults: d)
        m.takeList(file)

        #expect(m.gateEmbeddedMainIDs == ["DM_OPMODE", "DM_FULLSCREEN", "DM_SHOW_FPS", "DM_LANG"], "DM_RUMBLE and DM_SW2 stay in Controls; Game language sits last")
        #expect(MacSettingsTab.allCases == [.presets, .audioVisuals, .controls, .cloud])
        #expect(MacSettingsTab.presets.switch2Tab.gatePages == [])
        #expect(MacSettingsTab.audioVisuals.switch2Tab.gatePages == [.customize])
        #expect(MacSettingsTab.controls.switch2Tab.gatePages == [.controls])
        #expect(MacSettingsTab.cloud.switch2Tab.gatePages == [.cloud])
    }

    @Test func controllerNavigationSubpagePopAndClose() throws {
        let file = try JSONDecoder().decode(SettingsFile.self, from: Data(Self.macLauncherJSON.utf8))
        let suite = "org.nx18.beam.test.x3nav.\(UUID().uuidString.prefix(8).lowercased())"
        defer { ScratchPrefs.clean(suite) }
        let d = try #require(UserDefaults(suiteName: suite))
        let m = LauncherModel(file.settings, defaults: d)
        m.takeList(file)

        let ctrl = MacGameSettingsController()
        var closed = 0
        var actions: [GateAction] = []
        func send(_ p: PadEdges.Press) {
            ctrl.handlePress(p, model: m, cloud: .on, act: { actions.append($0) }, close: { closed += 1 })
        }

        // First directional press focuses preset bar; Up reaches category tab bar, Right steps to Audio/Visuals.
        send(.down)
        #expect(ctrl.focus == .preset(.battery))
        send(.up)
        #expect(ctrl.focus == MacSettingsTab.presets.focusToken)
        send(.right)
        #expect(ctrl.activeTab == .audioVisuals && ctrl.pages == [.customize] && ctrl.focus == MacSettingsTab.audioVisuals.focusToken)

        // Step to Controls and verify DM_RUMBLE is included in its focus map.
        ctrl.stepTab(by: 1)
        #expect(ctrl.activeTab == .controls && ctrl.pages == [.controls])
        let controlsMap = ctrl.focusMap(for: m, cloud: .on)
        #expect(controlsMap.contains(.row("DM_RUMBLE")) && controlsMap.contains(.row("DM_SW2")) && controlsMap.contains(.row("DM_PAD_LAYOUT")))

        // Return to Presets, open Game language options tick list on A, pop on B without closing, then B again closes.
        ctrl.selectTab(.presets)
        ctrl.focus = .tile("DM_LANG")
        send(.a)
        #expect(ctrl.pages == [.options("DM_LANG")] && ctrl.isOnOptionSubpage && closed == 0)
        send(.b)
        #expect(ctrl.pages.isEmpty && !ctrl.isOnOptionSubpage && ctrl.focus == .tile("DM_LANG") && closed == 0)
        send(.b)
        #expect(closed == 1)

        // Cloud tab actions trigger GateAction callbacks.
        ctrl.selectTab(.cloud)
        ctrl.focus = .action("cloud.choose")
        send(.a)
        #expect(actions == [.chooseCloudFolder])
    }
}
