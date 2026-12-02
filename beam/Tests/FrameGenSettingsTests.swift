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
