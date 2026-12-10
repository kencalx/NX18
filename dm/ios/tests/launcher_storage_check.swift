// The launcher's storage (LauncherSettings.swift LauncherModel), run by test_launcher_storage.py on macOS: only choices that differ from the game's default are
// stored, Reset to tested defaults followed by Play forgets the choices, an env file's values are kept; the rules grey, explain and hide rows as the values and the device say, and
// leave every value as it is. Arguments: the iOS and the Mac launcher.json of Breath of the Wild, the iOS one of Super Mario Bros. Wonder (settings.py, GFXAPI=nvn; the iOS
// lists with the Ultrawide mod), and the iOS one of Ocarina of Time (Switch 2), its render scale row given Breath of the Wild's base size
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
@main struct Check {
    static func main() {
        var failed = 0
        func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
        let file = try! JSONDecoder().decode(SettingsFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let suite = "nxnative.launcher-test." + UUID().uuidString
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set("1", forKey: "launcher.DM_PRESENT_SNAP")   // stored by the old launcher, equal to the default
        d.set("30", forKey: "launcher.DM_FPS_TARGET")    // a changed game setting
        d.set("0", forKey: "launcher.DM_NVN_ENC_THREAD")  // a changed performance setting
        d.set("1", forKey: "launcher.DM_FPS_HOLD")       // a value the toggle does not take (on / off): the default
        d.set("0", forKey: "launcher.DM_PSO_MTL4")       // a retired switch (Metal 4 pipelines are the only path): forgotten
        setenv("DM_ENV_FILE_KEYS", "DM_METAL_HUD", 1); setenv("DM_METAL_HUD", "1", 1)   // set by Documents/env.txt
        let m = LauncherModel(file.settings, defaults: d)
        expect(d.object(forKey: "launcher.DM_PSO_MTL4") == nil && m.values["DM_PSO_MTL4"] != "0", "a retired saved choice is forgotten and not used")
        let scale = file.settings.first { $0.env == "DM_RENDER_SCALE" }!
        expect(["nan", "inf", "-inf", "0.49", "1.01", "invalid", "0x1p-1", "0X1", " 0.75"].allSatisfy { !scale.accepts($0) } && scale.accepts("0.5") && scale.accepts("1.00"), "saved ranges reject nonfinite, out-of-range, hex and padded values, as launcher.c does")
        d.set("nan", forKey: "launcher.DM_RENDER_SCALE")
        expect(LauncherModel(file.settings, defaults: d).values["DM_RENDER_SCALE"] == scale.def, "an invalid saved range loads the default")
        expect(m.values["DM_FPS_TARGET"] == "30" && m.values["DM_NVN_ENC_THREAD"] == "0" && m.values["DM_FPS_HOLD"] == "on" && m.values["DM_METAL_HUD"] == "1", "stored choices and the env file are read")
        expect(m.changed, "Reset is offered with changed settings")
        m.values["DM_RENDER_SCALE"] = "1.00"   // the slider's format of the default
        m.apply()
        expect(d.string(forKey: "launcher.DM_PRESENT_SNAP") == nil, "a value equal to the default is not stored (and an old one is dropped)")
        expect(d.string(forKey: "launcher.DM_RENDER_SCALE") == nil && d.string(forKey: "launcher.DM_OPMODE") == nil && d.string(forKey: "launcher.DM_FPS_HOLD") == nil, "defaults are not stored")
        expect(d.string(forKey: "launcher.DM_FPS_TARGET") == "30" && d.string(forKey: "launcher.DM_NVN_ENC_THREAD") == "0", "changed choices are stored")
        expect(d.string(forKey: "launcher.DM_METAL_HUD") == nil && String(cString: getenv("DM_METAL_HUD")) == "1", "the env file's value is kept and not stored")
        expect(String(cString: getenv("DM_NVN_ENC_THREAD")) == "0" && String(cString: getenv("DM_PRESENT_SNAP")) == "1" && String(cString: getenv("DM_FPS_HOLD")) == "on", "the environment gets every value")
        m.reset()
        expect(m.values["DM_NVN_ENC_THREAD"] == "1" && m.values["DM_FPS_TARGET"] == file.settings.first { $0.env == "DM_FPS_TARGET" }!.def, "Reset shows the defaults")
        expect(d.string(forKey: "launcher.DM_NVN_ENC_THREAD") == "0" && d.string(forKey: "launcher.DM_FPS_TARGET") == "30", "Reset alone forgets nothing: Quit after it keeps the choices")
        expect(m.values["DM_METAL_HUD"] == "1" && !m.changed, "Reset leaves the env file's value; nothing left to reset")
        m.apply()
        expect(d.string(forKey: "launcher.DM_NVN_ENC_THREAD") == nil && d.string(forKey: "launcher.DM_FPS_TARGET") == nil, "Play after Reset forgets the choices")
        d.set(30, forKey: "launcher.DM_FPS_TARGET"); d.set(false, forKey: "launcher.DM_RUMBLE")   // a number and a boolean, as defaults write -int / -bool stores them
        let typed = LauncherModel(file.settings, defaults: d)
        expect(typed.values["DM_FPS_TARGET"] == file.settings.first { $0.env == "DM_FPS_TARGET" }!.def && typed.values["DM_RUMBLE"] == "1", "a saved value that is not a string is ignored, as launcher.c ignores it")
        d.removeObject(forKey: "launcher.DM_FPS_TARGET"); d.removeObject(forKey: "launcher.DM_RUMBLE")
        // Sub-settings: a row with "needs" is drawn only while the setting it names has that value
        m.values["DM_RUMBLE"] = "1"
        expect(m.rows(in: "Controls").contains { $0.env == "DM_RUMBLE_GAIN" }, "a sub-setting is drawn while its setting is on")
        m.values["DM_RUMBLE"] = "0"
        expect(!m.rows(in: "Controls").contains { $0.env == "DM_RUMBLE_GAIN" }, "a sub-setting is hidden while its setting is off")
        expect(m.rows(in: "Controls").contains { $0.env == "DM_RUMBLE" }, "the setting it depends on stays drawn")
        m.values["DM_RUMBLE"] = "1"
        // DM_LAUNCHER=0 skips the screen, not the saved choices; DM_SAVED_CHOICES=0 ignores them and leaves them stored
        let fps = file.settings.first { $0.env == "DM_FPS_TARGET" }!
        d.set("30", forKey: "launcher.DM_FPS_TARGET"); unsetenv("DM_FPS_TARGET"); d.set("1", forKey: LauncherModel.customKey)   // a hand change: made in Custom (a fixed preset sets its rows)
        LauncherModel(file.settings, defaults: d).applySaved()
        expect(String(cString: getenv("DM_FPS_TARGET")) == "30" && d.string(forKey: "launcher.DM_FPS_TARGET") == "30", "without the screen, a saved choice goes into the environment and stays saved")
        setenv("DM_SAVED_CHOICES", "0", 1); unsetenv("DM_FPS_TARGET")
        let plain = LauncherModel(file.settings, defaults: d)
        expect(plain.values["DM_FPS_TARGET"] == fps.def, "DM_SAVED_CHOICES=0 starts from the defaults")
        plain.applySaved()
        expect(getenv("DM_FPS_TARGET") == nil, "DM_SAVED_CHOICES=0: nothing saved goes into the environment")
        plain.apply()
        expect(String(cString: getenv("DM_FPS_TARGET")) == fps.def && d.string(forKey: "launcher.DM_FPS_TARGET") == "30", "DM_SAVED_CHOICES=0: Play uses the screen's values and leaves the saved choices")
        plain.reset()
        expect(d.string(forKey: "launcher.DM_FPS_TARGET") == "30", "DM_SAVED_CHOICES=0: Reset leaves the saved choices too")
        unsetenv("DM_SAVED_CHOICES")
        // The Mac window's list (second argument): Basic first, then Advanced in the list's sections; Display mode; the render scale in pixels; values set at launch are fixed
        let mac = try! JSONDecoder().decode(SettingsFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        setenv("DM_ENV_FILE_KEYS", "", 1); unsetenv("DM_FULLSCREEN"); unsetenv("DM_OPMODE")
        let mm = LauncherModel(mac.settings, defaults: d)
        expect(mm.sections(basic: true) == ["Game", "Controls"] && mm.sections(basic: false) == ["Game", "Controls", "Troubleshooting"], "Basic and Advanced keep the list's sections")
        expect(mm.rows(in: "Game", basic: true).map(\.env) == ["DM_OPMODE", "DM_LANG", "DM_FULLSCREEN"], "Basic rows in the list's order: the quick tiles (Frame rate and Render scale moved behind Customize)")
        expect(!file.settings.contains { $0.env == "DM_FULLSCREEN" } && mm.values["DM_FULLSCREEN"] == "0", "Display mode is the Mac's, Window by default")
        mm.values["DM_FULLSCREEN"] = "1"; mm.apply()
        expect(String(cString: getenv("DM_FULLSCREEN")) == "1" && d.string(forKey: "launcher.DM_FULLSCREEN") == "1", "Fullscreen goes into the environment and is saved")
        mm.values["DM_FULLSCREEN"] = "0"; mm.apply()
        expect(String(cString: getenv("DM_FULLSCREEN")) == "0" && d.string(forKey: "launcher.DM_FULLSCREEN") == nil, "Window is the default: set to 0, not saved")
        let macScale = mac.settings.first { $0.env == "DM_RENDER_SCALE" }!
        mm.values["DM_OPMODE"] = "1"
        expect(mm.rangeLabel(macScale, 1) == "1600 × 900 (100 %)" && mm.rangeLabel(macScale, 0.5) == "800 × 450 (50 %)", "docked size in pixels at 1.0 and 0.5")
        mm.values["DM_OPMODE"] = "0"
        expect(mm.rangeLabel(macScale, 0.75) == "960 × 540 (75 %)", "handheld size in pixels")
        let plainScale = try! JSONDecoder().decode(Setting.self, from: Data(#"{"env":"DM_X","kind":"range","label":"X","note":"","default":"1.0","min":0.5,"max":1.0,"step":0.05,"level":"expert"}"#.utf8))
        expect(mm.rangeLabel(plainScale, 0.5) == "50 %" && !plainScale.basic, "no base size: the percentage; an unknown level decodes as Advanced")
        d.set("1", forKey: "launcher.DM_OPMODE"); setenv("DM_ENV_LAUNCH_KEYS", "DM_OPMODE", 1); setenv("DM_OPMODE", "0", 1)   // a front end's launch override over a saved choice
        let launched = LauncherModel(mac.settings, defaults: d)
        expect(launched.values["DM_OPMODE"] == "0" && launched.fixed.contains("DM_OPMODE") && launched.fromLaunch.contains("DM_OPMODE"), "a variable set at launch is shown fixed, over the saved choice")
        launched.apply()
        expect(String(cString: getenv("DM_OPMODE")) == "0" && d.string(forKey: "launcher.DM_OPMODE") == "1", "Play keeps the launch value and leaves the saved choice")
        launched.reset(); launched.apply()
        expect(launched.values["DM_OPMODE"] == "0" && d.string(forKey: "launcher.DM_OPMODE") == "1", "Reset then Play keeps the saved choice of a setting fixed at launch")
        unsetenv("DM_OPMODE"); setenv("DM_ENV_LAUNCH_KEYS", "", 1); d.removeObject(forKey: "launcher.DM_OPMODE")
        // A range an env file or the launch sets to nan, inf, a value out of its range or no number is shown as written, with no meter, and nothing traps (upstream 52471c9c4)
        expect(mm.rangeLabel(macScale, .nan) == "nan" && mm.rangeLabel(macScale, .infinity) == "inf" && mm.rangeLabel(macScale, 1e100) == String(1e100), "rangeLabel writes nan, inf and 1e100 as numbers, without trapping")
        let badBounds = try! JSONDecoder().decode(Setting.self, from: Data(#"{"env":"DM_X","kind":"range","label":"X","note":"","default":"1.0","min":1.0,"max":0.5,"step":0.05}"#.utf8))
        let badStep = try! JSONDecoder().decode(Setting.self, from: Data(#"{"env":"DM_X","kind":"range","label":"X","note":"","default":"1.0","min":0.5,"max":1.0,"step":0}"#.utf8))
        expect(badBounds.rangeSpec == nil && badStep.rangeSpec == nil && !badBounds.accepts("0.75") && !badStep.accepts("0.75") && macScale.accepts("0.75") && !macScale.accepts("nan"), "a range with bounds or a step it cannot use takes no value; nan is not a value")
        d.set("0.80", forKey: "launcher.DM_RENDER_SCALE")
        for (sourceKey, isLaunch) in [("DM_ENV_LAUNCH_KEYS", true), ("DM_ENV_FILE_KEYS", false)] {
            setenv("DM_ENV_LAUNCH_KEYS", "", 1); setenv("DM_ENV_FILE_KEYS", "", 1); setenv(sourceKey, "DM_RENDER_SCALE", 1)
            for raw in ["nan", "inf", "-inf", "1e100", "0.25", "2.0", "invalid", "0.75"] {
                setenv("DM_RENDER_SCALE", raw, 1)
                let lm = LauncherModel(mac.settings, defaults: d)
                lm.values["DM_OPMODE"] = "1"
                let valid = raw == "0.75"
                expect(lm.gateValue(macScale) == (valid ? "1200 × 675 (75 %)" : raw) && (macScale.validRangeValue(lm.shown(macScale)) != nil) == valid,
                       valid ? "a locked range of 0.75 (\(sourceKey)) reads 75 % (1200 × 675 docked) with its meter" : "a locked range of \(raw) (\(sourceKey)) reads as written, with no meter")
                expect(lm.fixed.contains("DM_RENDER_SCALE") && lm.fromLaunch.contains("DM_RENDER_SCALE") == isLaunch && lm.values["DM_RENDER_SCALE"] == raw && !lm.advance(macScale, by: 1),
                       "a locked range of \(raw) (\(sourceKey)) stays fixed with its value; a step does not move it")
                lm.reset(); lm.apply()
                expect(String(cString: getenv("DM_RENDER_SCALE")) == raw && d.string(forKey: "launcher.DM_RENDER_SCALE") == "0.80", "a locked range of \(raw) (\(sourceKey)): Reset and Play keep the variable and the saved choice")
                if isLaunch && ["nan", "inf", "1e100", "2.0", "0.75"].contains(raw) { failed += checkLockedRangeLayout(lm, defaults: d, label: raw) }
            }
        }
        unsetenv("DM_RENDER_SCALE"); setenv("DM_ENV_LAUNCH_KEYS", "", 1); setenv("DM_ENV_FILE_KEYS", "", 1); d.removeObject(forKey: "launcher.DM_RENDER_SCALE")
        // The cloud-save dialog's answers name the cloud's save (save_sync.c read_choice), whichever side the player keeps
        let lh = String(repeating: "a", count: 32), ch = String(repeating: "b", count: 32)
        let both = SaveSyncReport(line: "sync=1 cloud=1 local=\(lh) saved=1 files=1 size=1 chash=\(ch) csaved=2 cfiles=1 csize=1 cdevice=iPhone17,1 sametitle=1 conflict=1 pull=0")!
        expect(SaveSyncReport.step(both) == .choose && both.localChoice == "local:" + ch && both.cloudChoice == "cloud:" + ch, "both changed: local:<cloud's hash> and cloud:<cloud's hash>")
        let none = SaveSyncReport(line: "sync=1 cloud=0 local=\(lh) saved=1 files=1 size=1 chash=- csaved=0 cfiles=0 csize=0 cdevice=- sametitle=1 conflict=0 pull=0")!
        expect(none.localChoice == "local:none", "no cloud save: local:none")
        let wonder = try! JSONDecoder().decode(SettingsFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3])))
        failed += checkRules(ios: file.settings, mac: mac.settings, wonder: wonder.settings, defaults: d)
        failed += checkLauncherLayout(LauncherModel(mac.settings, defaults: d), defaults: d)
        failed += checkPresetsAndLook(ios: file.settings)
        let sw2 = try! JSONDecoder().decode(SettingsFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4])))
        failed += checkSwitch2ConsoleMode(sw2.settings, defaults: d)
        failed += checkControlsForAllGames(ios: file.settings)
        failed += checkTouchLayout()
        failed += checkGameControlsSeed(ios: file.settings, defaults: UserDefaults(suiteName: "launcher-storage-game-seed-check")!)
        print("launcher storage: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

// The rules (docs/frontends.md, The settings list; settings.tsv's inactive, hint and hide): decided on the screen's values and the device facts as they are now, and never
// changing a value, so a greyed or hidden row's choice is saved and passed to the game as before
@MainActor func checkRules(ios: [Setting], mac: [Setting], wonder: [Setting], defaults d: UserDefaults) -> Int {
    var failed = 0
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    func row(_ m: LauncherModel, _ env: String) -> Setting { m.settings.first { $0.env == env }! }
    func drawn(_ m: LauncherModel, _ env: String) -> Bool { m.sections.contains { m.rows(in: $0).contains { $0.env == env } } }
    let iphone = DeviceFacts(kind: .iphone, screen: 2.17, window: 2.17, hz: 120, haptics: true, controller: false, tv: false, metalFX: true)   // an iPhone 18 Pro Max
    var ipad = DeviceFacts(kind: .ipad, screen: 1.45, window: 1.45, hz: 120, haptics: false, controller: false, tv: false, metalFX: true)   // an iPad Pro M4, 13 inch
    setenv("DM_ENV_FILE_KEYS", "", 1); unsetenv("DM_METAL_HUD")
    d.set("0.3", forKey: "launcher.DM_RUMBLE_MIN"); d.set("0", forKey: "launcher.DM_TOUCH_HAPTICS"); d.set("1", forKey: "launcher.DM_MOD_ULTRAWIDE")

    let m = LauncherModel(ios, defaults: d)
    m.applyPreset(.custom, tapped: false)   // the rules below pick preset rows by hand: Custom, where they can change
    expect(drawn(m, "DM_MOD_ULTRAWIDE") && drawn(m, "DM_TOUCH_HAPTICS") && m.reason(row(m, "DM_RUMBLE")) == nil, "nothing is hidden or explained while the device is not known")
    m.follow({ iphone }, on: [])
    expect(m.facts == iphone, "follow takes the facts at once")
    let cutoff = row(m, "DM_RUMBLE_MIN")
    expect(m.inactiveWhy(cutoff) == nil, "Rumble cutoff works at the default strength")
    m.values["DM_RUMBLE_GAIN"] = "0.00"   // the slider's format
    expect(m.inactiveWhy(cutoff) == "Rumble strength is 0 %" && m.reason(cutoff)?.inactive == true, "Rumble cutoff is greyed at 0 % strength, the slider's 0.00 compared as a number")
    expect(m.values["DM_RUMBLE_MIN"] == "0.3", "greying keeps the saved choice")
    m.values["DM_RUMBLE_GAIN"] = "0.10"
    expect(m.inactiveWhy(cutoff) == nil, "and the row comes back as the strength does")
    m.values["DM_RUMBLE_GAIN"] = "0.00"
    let hold = row(m, "DM_FPS_HOLD")
    m.values["DM_FPS_TARGET"] = "30"
    expect(m.inactiveWhy(hold) == "Only matters at 60 fps", "Hold frames when late is greyed at 30 fps")
    m.values["DM_FPS_TARGET"] = "60"
    expect(m.inactiveWhy(hold) == nil, "and works at 60")
    // MetalFX's spatial scaler keeps the picture's shape (nvn_mtl.m fx_why), so MetalFX is greyed where Stretch changes it, the saved choice kept: Fit or Fill brings it back.
    // Breath of the Wild has Picture shape, and on Match screen Stretch changes the picture's shape only where the window is 16:9 or wider (the picture is the window's own
    // shape on an iPad)
    let upscale = row(m, "DM_PRESENT_UPSCALE")
    let notStretch = "Not with Stretch: pick Fit or Fill"
    m.values["DM_PRESENT_UPSCALE"] = "metalfx"; m.values["DM_PICTURE_FIT"] = "stretch"; m.values["DM_MOD_ULTRAWIDE"] = "0"
    expect(m.values["DM_SCREEN_ASPECT"] == "auto" && m.optionInactive(upscale, "metalfx") == notStretch && m.inactiveWhy(upscale) == nil
           && m.reason(upscale)?.why == notStretch && m.reason(upscale)?.inactive == true, "MetalFX with Stretch on an iPhone: greyed, the row itself not")
    expect(m.values["DM_PRESENT_UPSCALE"] == "metalfx" && m.shown(upscale) == "metalfx", "greying MetalFX keeps the saved choice, and the row shows it")
    expect(m.pick(upscale, "off") && m.values["DM_PRESENT_UPSCALE"] == "off", "Standard can be picked")
    expect(!m.pick(upscale, "metalfx") && m.values["DM_PRESENT_UPSCALE"] == "off", "and MetalFX then cannot be picked again under Stretch")
    m.values["DM_PRESENT_UPSCALE"] = "metalfx"
    m.facts.tv = true
    expect(m.reason(upscale) == nil, "with a TV connected the picture is shown there whole, and MetalFX runs")
    m.facts = ipad
    expect(m.reason(upscale) == nil, "an iPad on Match screen: Stretch stretches nothing, MetalFX works")
    m.values["DM_SCREEN_ASPECT"] = "0"
    expect(m.optionInactive(upscale, "metalfx") == notStretch, "an iPad with the 16:9 picture: greyed")
    m.values["DM_SCREEN_ASPECT"] = "1.43"
    expect(m.optionInactive(upscale, "metalfx") == notStretch, "and with the Duo's 1.43:1 in a 1.45:1 window, 1.4 % off its shape")
    m.facts.window = 1.43
    expect(m.optionInactive(upscale, "metalfx") == nil, "an iPhone Duo's window: the picture's own shape, MetalFX works")
    m.facts.window = 1.78; m.values["DM_SCREEN_ASPECT"] = "0"
    expect(m.optionInactive(upscale, "metalfx") == nil, "a 16:9 window with the 16:9 picture: MetalFX works")
    m.values["DM_SCREEN_ASPECT"] = "auto"; m.facts = iphone
    expect(m.optionInactive(upscale, "metalfx") == notStretch, "the iPhone again: greyed")
    m.values["DM_PICTURE_FIT"] = "fit"
    expect(m.reason(upscale) == nil && m.optionInactive(upscale, "metalfx") == nil && m.values["DM_PRESENT_UPSCALE"] == "metalfx",
           "Fit brings MetalFX back, the saved choice as it was")
    m.values["DM_PICTURE_FIT"] = "fill"
    expect(m.reason(upscale) == nil, "and so does Fill")
    m.values["DM_PICTURE_FIT"] = "fit"
    m.values["DM_MOD_ULTRAWIDE"] = "1"
    // Ultrawide on a screen wider than 16:9 stretches the picture: Picture greyed, and on a 16:9 screen Ultrawide itself
    let picture = row(m, "DM_PICTURE_FIT"), ultrawide = row(m, "DM_MOD_ULTRAWIDE")
    expect(m.values["DM_MOD_ULTRAWIDE"] == "1" && m.inactiveWhy(picture) == "Ultrawide always stretches the picture" && m.inactiveWhy(ultrawide) == nil, "Ultrawide greys Picture on a 2.17:1 screen")
    expect(m.hintWhy(upscale) == "With Ultrawide, only when the game draws a smaller picture", "and gives MetalFX its hint")
    // Greyed, Picture shows the Stretch the game is held at, and Picture shape the 16:9 picture (settings.tsv's shows), while the player's choices stay as they are
    let shape = row(m, "DM_SCREEN_ASPECT")
    m.values["DM_PICTURE_FIT"] = "fill"; m.values["DM_SCREEN_ASPECT"] = "1.43"
    expect(m.shown(picture) == "stretch" && m.shown(picture) == "stretch" && m.shown(shape) == "0", "Ultrawide: Picture shows Stretch, Picture shape 16:9")
    expect(m.values["DM_PICTURE_FIT"] == "fill" && m.values["DM_SCREEN_ASPECT"] == "1.43", "and the saved choices are not changed")
    m.pick(picture, "fit")
    expect(!m.pick(picture, "fit") && !m.choose(picture, "stretch") && !m.advance(picture, by: 1) && m.values["DM_PICTURE_FIT"] == "fill", "the greyed row refuses every pick, the shown value too")
    m.facts.screen = 1.78
    expect(m.inactiveWhy(ultrawide) == "This screen isn't wider than 16:9" && m.inactiveWhy(picture) == nil, "a 16:9 screen greys Ultrawide and gives Picture back")
    expect(m.shown(picture) == "fill" && m.shown(shape) == "1.43", "with the player's choices shown again")
    m.facts.screen = 2.17
    m.apply()
    expect(d.string(forKey: "launcher.DM_PICTURE_FIT") == "fill" && String(cString: getenv("DM_PICTURE_FIT")) == "fill" && d.string(forKey: "launcher.DM_SCREEN_ASPECT") == "1.43",
           "Play saves and passes the player's Fill, not the Stretch shown (front_ios.m holds Stretch itself)")
    d.removeObject(forKey: "launcher.DM_PICTURE_FIT"); d.removeObject(forKey: "launcher.DM_SCREEN_ASPECT"); unsetenv("DM_PICTURE_FIT"); unsetenv("DM_SCREEN_ASPECT")
    m.values["DM_PICTURE_FIT"] = "fit"; m.values["DM_SCREEN_ASPECT"] = "auto"
    m.facts.screen = 1.78
    m.facts = iphone
    m.values["DM_MOD_ULTRAWIDE"] = "0"
    expect(m.inactiveWhy(picture) == nil, "Ultrawide off: Picture works")
    m.values["DM_MOD_ULTRAWIDE"] = "1"
    // An iPad: Ultrawide and Touch feedback can never work there and are not drawn; rumble needs a controller
    m.facts = ipad
    expect(!drawn(m, "DM_MOD_ULTRAWIDE") && !drawn(m, "DM_TOUCH_HAPTICS") && drawn(m, "DM_TOUCH_SIZE"), "the iPad hides Ultrawide and Touch feedback")
    expect(m.values["DM_MOD_ULTRAWIDE"] == "1" && m.values["DM_TOUCH_HAPTICS"] == "0", "hiding keeps the values")
    expect(m.hintWhy(row(m, "DM_RUMBLE")) == "Rumble needs a controller on this device" && m.hintWhy(row(m, "DM_RUMBLE_GAIN")) != nil, "rumble on an iPad without a controller: a hint")
    ipad.controller = true; m.facts = ipad
    expect(m.hintWhy(row(m, "DM_RUMBLE")) == nil, "with a controller connected, none")
    m.facts = iphone
    expect(drawn(m, "DM_MOD_ULTRAWIDE") && drawn(m, "DM_TOUCH_HAPTICS") && m.hintWhy(row(m, "DM_RUMBLE")) == nil, "the iPhone draws them, and its haptic engine plays rumble")
    m.facts = ipad
    m.apply()
    expect(d.string(forKey: "launcher.DM_RUMBLE_MIN") == "0.3" && d.string(forKey: "launcher.DM_TOUCH_HAPTICS") == "0" && d.string(forKey: "launcher.DM_MOD_ULTRAWIDE") == "1",
           "Play saves the choices of greyed and hidden rows")
    expect(String(cString: getenv("DM_RUMBLE_MIN")) == "0.3" && String(cString: getenv("DM_TOUCH_HAPTICS")) == "0" && String(cString: getenv("DM_MOD_ULTRAWIDE")) == "1",
           "and passes them to the game")
    expect(m.changed, "a greyed or hidden row's choice counts for Reset")
    m.reset()
    expect(m.values["DM_RUMBLE_MIN"] == cutoff.def && m.values["DM_TOUCH_HAPTICS"] == row(m, "DM_TOUCH_HAPTICS").def, "Reset resets greyed and hidden rows too")
    for k in ["DM_RUMBLE_MIN", "DM_TOUCH_HAPTICS", "DM_MOD_ULTRAWIDE"] { d.removeObject(forKey: "launcher." + k) }
    unsetenv("DM_RUMBLE_MIN"); unsetenv("DM_TOUCH_HAPTICS"); unsetenv("DM_MOD_ULTRAWIDE")

    // Switches no row sets, from the environment (an env file): all controllers as player 1, GPU capture
    setenv("DM_PAD_MERGE", "1", 1); setenv("DM_GPU_CAPTURE", "1", 1)
    let e = LauncherModel(ios, defaults: d)
    expect(e.inactiveWhy(row(e, "DM_PAD_PRESS_TO_JOIN")) == "All controllers are player 1 (env.txt)", "DM_PAD_MERGE=1 greys Press a button to join")
    expect(!e.settings.contains { $0.env == "DM_PSO_MTL4" }, "no Metal 4 pipelines row: every pipeline is built through MTL4Compiler")
    expect(e.inactiveWhy(row(e, "DM_PSO_PREBUILD")) == "Off while GPU capture is on", "GPU capture set to anything greys the pipeline prebuild (the capture profile opens no archive)")
    unsetenv("DM_PAD_MERGE"); unsetenv("DM_GPU_CAPTURE")
    let plain = LauncherModel(ios, defaults: d)
    expect(plain.inactiveWhy(row(plain, "DM_PAD_PRESS_TO_JOIN")) == nil && plain.inactiveWhy(row(plain, "DM_PSO_PREBUILD")) == nil, "without them, neither")

    // Super Mario Bros. Wonder has no Picture shape: Stretch stretches its 16:9 picture on an iPhone and on a 4:3 iPad, so MetalFX is greyed there; in a 16:9 window it works
    let w = LauncherModel(wonder, defaults: d)
    w.facts = iphone
    let wu = row(w, "DM_PRESENT_UPSCALE")
    w.values["DM_PICTURE_FIT"] = "stretch"
    expect(w.optionInactive(wu, "metalfx") == "Not with Stretch: pick Fit or Fill" && w.optionHint(wu, "metalfx") == nil && w.inactiveWhy(wu) == nil,
           "MetalFX with Stretch: greyed, Standard still selectable")
    w.facts.window = 1.33
    expect(w.optionInactive(wu, "metalfx") == "Not with Stretch: pick Fit or Fill", "a 4:3 window: greyed")
    w.facts.window = 1.77
    expect(w.optionInactive(wu, "metalfx") == nil, "a window within 1 % of 16:9: the picture keeps its shape, MetalFX works")
    w.facts = iphone; w.facts.tv = true
    expect(w.optionInactive(wu, "metalfx") == nil && w.optionHint(wu, "metalfx") == nil, "with a TV connected the picture is shown there whole, and MetalFX runs")
    w.facts = iphone; w.values["DM_PICTURE_FIT"] = "fit"; w.values["DM_MOD_ULTRAWIDE"] = "1"
    expect(w.optionHint(wu, "metalfx") == "With Ultrawide, only when the game draws a smaller picture", "Ultrawide gives MetalFX its hint too")
    w.values["DM_MOD_ULTRAWIDE"] = "0"; w.facts.metalFX = false
    expect(w.optionInactive(wu, "metalfx") == "This device has no MetalFX scaler", "a device without the scaler greys MetalFX")
    // A greyed option cannot be picked, whatever the control drawing it lets through (a menu picker's selectionDisabled): the model refuses it, on the settings screen and in the menu
    w.values["DM_PRESENT_UPSCALE"] = "off"
    w.pick(wu, "metalfx")
    expect(w.values["DM_PRESENT_UPSCALE"] == "off" && !w.pick(wu, "metalfx") && !w.choose(wu, "metalfx"), "a greyed option is refused")
    expect(w.pick(wu, "off"), "the value the row has stays pickable")
    w.values["DM_PRESENT_UPSCALE"] = "metalfx"
    expect(w.pick(wu, "metalfx") && w.values["DM_PRESENT_UPSCALE"] == "metalfx", "and so does a greyed option already chosen (a saved choice)")
    w.values["DM_PRESENT_UPSCALE"] = "off"; w.facts.metalFX = nil
    expect(w.optionInactive(wu, "metalfx") == nil, "not known (the iPhone before the game's Metal device): not greyed")
    w.pick(wu, "metalfx")
    expect(w.values["DM_PRESENT_UPSCALE"] == "metalfx", "and the pick goes through")
    w.values["DM_PRESENT_UPSCALE"] = "off"

    // The Mac: the packer writes the Bluetooth key with every list (pack_app.py info_plist), so nothing greys Switch 2 controllers
    let mm = LauncherModel(mac, defaults: d)
    mm.facts = DeviceFacts(kind: .mac, hz: 60, haptics: false, controller: false, tv: false, metalFX: true)
    expect(mm.inactiveWhy(row(mm, "DM_SW2")) == nil && mm.reason(row(mm, "DM_SW2")) == nil, "Switch 2 controllers: no rule")

    // Terms on their own: an option greyed by the display's rate, a value's other spelling, and terms a reader cannot decide
    let rules = try! JSONDecoder().decode(SettingsFile.self, from: Data(#"""
        {"settings": [
         {"env": "DM_PRESENT_UPSCALE", "kind": "choice", "label": "U", "note": "", "default": "off", "options": [["off", "Standard"], ["metalfx", "MetalFX"]]},
         {"env": "DM_FPS_TARGET", "kind": "choice", "label": "F", "note": "", "default": "60", "options": [["30", "30 fps"], ["60", "60 fps"], ["120", "120 fps"]],
          "inactive": [{"option": "120", "when": ["hz<120"], "why": "This display can't show 120 Hz"}]},
         {"env": "DM_X", "kind": "toggle", "label": "X", "note": "n", "default": "0", "hint": [{"when": ["DM_PRESENT_UPSCALE=metalfx/1"], "why": "a"}],
          "inactive": [{"when": ["future:thing"], "why": "b"}, {"when": ["DM_NOT_HERE!=1"], "why": "c"}, {"when": [], "why": "d"}, {"when": ["DM_PRESENT_UPSCALE=metalfx", "device:mac/ipad"], "why": "e"}],
          "hide": [{"when": ["device:mac", "hz>=120"]}]}]}
        """#.utf8))
    let r = LauncherModel(rules.settings, defaults: d)
    let fps = row(r, "DM_FPS_TARGET"), x = row(r, "DM_X")
    expect(r.optionInactive(fps, "120") == nil, "the display's rate not known: 120 fps offered")
    r.facts = DeviceFacts(kind: .mac, hz: 60)
    expect(r.optionInactive(fps, "120") == "This display can't show 120 Hz" && r.optionInactive(fps, "60") == nil && r.inactiveWhy(fps) == nil, "a 60 Hz display greys 120 fps alone")
    r.values["DM_PRESENT_UPSCALE"] = "1"   // nvn_upscale_pick.h's other spelling of metalfx, as an env file can set it
    expect(r.hintWhy(x) == "a" && r.reason(x)?.inactive == false, "a term matches a value's other spelling")
    expect(r.inactiveWhy(x) == nil, "an unknown term, a variable no row or environment has (with != too) and an empty rule never hold")
    r.values["DM_PRESENT_UPSCALE"] = "metalfx"
    expect(r.inactiveWhy(x) == "e", "device:mac/ipad holds on a Mac")
    expect(!r.hidden(x), "hide needs every term: a 60 Hz Mac draws the row")
    r.facts.hz = 120
    expect(r.hidden(x) && r.values["DM_X"] == "0", "a 120 Hz Mac hides it, value kept")
    expect(DeviceFacts().device("DM_X=1") == nil && DeviceFacts(screen: 2).device("screen>=1.85") == true && DeviceFacts(screen: 2).device("screen<1.85") == false
           && DeviceFacts().device("screen>=1.85") == false && DeviceFacts(haptics: false).device("haptics:none") == true && DeviceFacts().device("mfx:none") == false
           && DeviceFacts(metalFX: false).device("mfx:none") == true && DeviceFacts().device("plist:-K") == false
           && DeviceFacts().device("capture:on") == false && DeviceFacts(gpuCapture: true).device("capture:on") == true, "device terms, and a fact not known (or a term not known) is false")
    return failed
}

// The NX 18 screen's model and shared pieces: presets (settings.tsv's preset meta) applied through pick, the basic / Advanced split, a controller's step on a row, "Skip this screen
// next time", the mark's geometry, the status line and the art's average colour
@MainActor func checkPresetsAndLook(ios: [Setting]) -> Int {
    var failed = 0
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    let suite = "nxnative.launcher-test." + UUID().uuidString
    let d = UserDefaults(suiteName: suite)!
    defer { d.removePersistentDomain(forName: suite) }
    setenv("DM_ENV_FILE_KEYS", "", 1); setenv("DM_ENV_LAUNCH_KEYS", "", 1); unsetenv("DM_SAVED_CHOICES"); unsetenv("DM_PRESET")   // the main checks' Play set DM_PRESET: unset, as at a launch
    let iphone = DeviceFacts(kind: .iphone, screen: 2.17, window: 2.17, hz: 120, haptics: true, controller: false, tv: false, metalFX: true)
    func row(_ m: LauncherModel, _ env: String) -> Setting { m.settings.first { $0.env == env }! }
    let m = LauncherModel(ios, defaults: d)
    m.facts = iphone
    let fpsDef = row(m, "DM_FPS_TARGET").def
    expect(row(m, "DM_RENDER_SCALE").preset == ["battery": "0.75", "quality": "1.0", "performance": "1.0"] && row(m, "DM_OPMODE").preset == nil, "presets decode; a row without one has none")
    expect(m.hasPresets && m.activePreset == .balanced, "the tested defaults are Balanced")
    m.values["DM_OPMODE"] = "0"; m.values["DM_LANG"] = "ja"
    m.applyPreset(.battery)
    expect(m.values["DM_FPS_TARGET"] == "30" && m.values["DM_RENDER_SCALE"] == "0.75" && m.values["DM_PRESENT_UPSCALE"] == "off" && m.values["DM_POST_AA"] == "edge"
           && m.values["DM_PRESENT_SHARPEN"] == "0", "Battery: 30 fps, a lower render scale, no MetalFX or sharpening, edge smoothing (cheap at its low resolution)")
    expect(m.values["DM_OPMODE"] == "0" && m.values["DM_LANG"] == "ja" && m.activePreset == .battery, "a preset leaves the other rows; Battery is the chosen chip")
    m.applyPreset(.quality)
    expect(m.values["DM_FPS_TARGET"] == fpsDef && m.values["DM_PRESENT_UPSCALE"] == "metalfx" && m.values["DM_POST_AA"] == "edge" && m.values["DM_RENDER_SCALE"] == "1.0"
           && m.activePreset == .quality, "Quality: the tested frame rate, MetalFX, edge smoothing, full render scale")
    let paa = row(m, "DM_POST_AA")
    expect(m.locked(paa) && !m.pick(paa, "edge-sharp") && !m.advance(paa, by: 1) && !m.choose(paa, "edge-sharp") && m.values["DM_POST_AA"] == "edge" && m.activePreset == .quality
           && m.reason(paa)?.why == "Set by Quality", "a fixed preset's row does not change by hand (a pick, a step, the in-game menu), and says why")
    expect(!m.locked(row(m, "DM_LANG")) && m.pick(row(m, "DM_LANG"), "en"), "a row no preset touches stays the player's in a preset"); m.values["DM_LANG"] = "ja"
    m.applyPreset(.balanced)
    expect(m.activePreset == .balanced && m.values["DM_PRESENT_UPSCALE"] == "off" && m.values["DM_OPMODE"] == "0", "Balanced brings the preset rows back to their defaults, and only those")
    m.facts.metalFX = false
    m.applyPreset(.quality)
    expect(m.values["DM_PRESENT_UPSCALE"] == "off" && m.values["DM_POST_AA"] == "edge" && m.activePreset == .quality, "a greyed option is not picked; the preset still counts as chosen")
    m.facts = iphone
    setenv("DM_ENV_FILE_KEYS", "DM_FPS_TARGET", 1); setenv("DM_FPS_TARGET", "60", 1)
    let fixed = LauncherModel(ios, defaults: d)
    fixed.applyPreset(.battery)
    expect(fixed.values["DM_FPS_TARGET"] == "60" && fixed.values["DM_POST_AA"] == "edge" && fixed.activePreset == .battery && !fixed.locked(row(fixed, "DM_FPS_TARGET")),
           "a preset never changes an env file's value, and does not count that row as its own")
    setenv("DM_ENV_FILE_KEYS", "", 1); unsetenv("DM_FPS_TARGET")
    // The base preset, the Custom chip, Undo, L / R, the start's re-apply and Reset (presets-first §7, §10, §11, W9; X2.0's fixed presets and Custom)
    m.facts = iphone
    m.applyPreset(.balanced)
    m.applyPreset(.battery)
    expect(m.basePreset == .battery && m.presetTapped && m.presetLabel == "Battery Saver" && !m.isCustom, "a chip tap sets the base and marks it chosen")
    expect(m.offeredPresets == [.battery, .balanced, .quality, .custom], "the chips: Battery Saver, Balanced, Quality, then Custom")
    m.applyPreset(.custom)
    let rs = row(m, "DM_RENDER_SCALE")
    expect(m.isCustom && m.activePreset == .custom && m.presetLabel == "Custom" && m.values["DM_RENDER_SCALE"] == "0.75" && !m.locked(rs),
           "Custom the first time starts from the preset's values, and its rows can change")
    expect(m.pick(rs, "0.90") && m.changedFromBase(rs) && !m.changedFromBase(row(m, "DM_FPS_TARGET")), "a hand change in Custom: the changed row marked against Battery Saver")
    m.values["DM_OPMODE"] = "1"
    m.applyPreset(.battery)
    expect(m.activePreset == .battery && m.values["DM_RENDER_SCALE"] == "0.75" && m.values["DM_OPMODE"] == "1" && m.locked(rs), "back to Battery Saver: only the preset rows change, locked again")
    expect((d.dictionary(forKey: LauncherModel.customValuesKey) as? [String: String])?["DM_RENDER_SCALE"] == "0.90", "Custom's values are kept")
    m.applyPreset(.custom)
    expect(m.isCustom && m.values["DM_RENDER_SCALE"] == "0.90", "Custom again: the player's own values come back")
    expect(m.presetSwitches.allSatisfy { $0.value.isEmpty } && m.presetEnvValue == "custom", "Custom gives none of the presets' hidden switches")
    m.applyPreset(.quality)
    expect(m.activePreset == .quality && m.undoState != nil, "a preset change keeps the state before for Undo")
    m.undo()
    expect(m.activePreset == .custom && m.basePreset == .battery && m.values["DM_RENDER_SCALE"] == "0.90" && m.undoState == nil, "Undo puts back the values, the base and Custom")
    m.stepPreset(1)
    expect(m.activePreset == .battery, "R from Custom wraps to the first chip")
    m.stepPreset(1)
    expect(m.activePreset == .balanced, "R steps to the next chip")
    m.stepPreset(-1); m.stepPreset(-1)
    expect(m.activePreset == .custom, "L steps back with wrap, to Custom")
    m.stepPreset(-1)
    expect(m.activePreset == .quality, "L from Custom: Quality")
    expect(!m.offeredPresets.contains(.performance), "Performance's chip waits for A9b (P12)")
    let pq = row(m, "DM_PRESENT_UPSCALE")
    m.facts.metalFX = false
    expect(m.presetValue(pq, "metalfx") == "off", "a preset's option a rule greys falls back to the highest option not greyed (P9)")
    m.facts = iphone
    m.applyPreset(.battery)
    m.apply()
    let stored = d.dictionary(forKey: LauncherModel.presetValuesKey) as? [String: String]
    expect(d.string(forKey: LauncherModel.presetKey) == "battery" && d.bool(forKey: LauncherModel.tappedKey) && stored?["DM_RENDER_SCALE"] == "0.75" && stored?["_v"] != nil,
           "Play stores the base, the tap and the values it set")
    // DM_PRESET, the preset for the host (frame generation steps aside in Battery Saver), only with frame generation on (DM_FRAMEGEN=1, its only reader): Play sets it, and so does
    // a start without the screen (applySaved: Skip this screen next time, DM_LAUNCHER=0, a home screen shortcut, a program handing over) from the saved choices; an env file's
    // stays; values matching no preset are custom. Without DM_FRAMEGEN=1 neither sets it (nor logs it): a player who leaves frame generation off starts as before it
    func env(_ k: String) -> String? { getenv(k).map { String(cString: $0) } }
    unsetenv("DM_FRAMEGEN")
    expect(env("DM_PRESET") == nil && !LauncherModel.framegenOn, "frame generation off (no DM_FRAMEGEN): Play sets no DM_PRESET")
    let skippedOff = LauncherModel(ios, defaults: d); skippedOff.facts = iphone; skippedOff.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    skippedOff.applySaved()
    expect(env("DM_PRESET") == nil && env("DM_FPS_TARGET") == "30", "frame generation off: a start without the screen applies the saved choices and sets no DM_PRESET")
    setenv("DM_FRAMEGEN", "0", 1); skippedOff.applySaved()
    expect(env("DM_PRESET") == nil, "DM_FRAMEGEN=0: no DM_PRESET either (only 1 turns frame generation on)")
    // The Frame generation row (settings.tsv DM_FRAMEGEN) is where DM_FRAMEGEN comes from now: Play puts the row's value in before the preset, so the preset follows it
    m.values["DM_FRAMEGEN"] = "1"; setenv("DM_PRESENT_REPEAT", "1", 1)
    m.apply()
    let skippedRepeat = LauncherModel(ios, defaults: d); skippedRepeat.facts = iphone; skippedRepeat.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    skippedRepeat.applySaved()
    expect(env("DM_FRAMEGEN") == "1" && d.string(forKey: "launcher.DM_FRAMEGEN") == "1" && env("DM_PRESET") == nil && !LauncherModel.framegenOn,
           "the Frame generation row on with DM_PRESENT_REPEAT=1: saved and set, but off (fg_on), so no DM_PRESET at Play or a start without the screen")
    unsetenv("DM_PRESENT_REPEAT")
    m.apply()
    expect(env("DM_PRESET") == "battery", "Play with the Frame generation row on sets DM_PRESET to the preset the values are: battery")
    m.values["DM_FRAMEGEN"] = "0"; unsetenv("DM_PRESET"); m.apply()
    expect(env("DM_FRAMEGEN") == "0" && env("DM_PRESET") == nil && d.object(forKey: "launcher.DM_FRAMEGEN") == nil, "the row off again: DM_FRAMEGEN=0, no DM_PRESET, nothing saved (its default)")
    m.values["DM_FRAMEGEN"] = "1"; m.apply(); unsetenv("DM_FRAMEGEN")   // saved on for the starts without the screen below
    unsetenv("DM_PRESET")
    let skipped = LauncherModel(ios, defaults: d); skipped.facts = iphone; skipped.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    skipped.applySaved()
    expect(env("DM_FRAMEGEN") == "1" && env("DM_PRESET") == "battery" && env("DM_FPS_TARGET") == "30", "a start without the screen sets the saved Frame generation and DM_PRESET from the saved choices (Battery Saver), as Play does")
    setenv("DM_PRESET", "balanced", 1)   // from an env file, read at launch
    let pinned = LauncherModel(ios, defaults: d); pinned.facts = iphone; pinned.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    pinned.applySaved(); pinned.apply()
    expect(env("DM_PRESET") == "balanced" && pinned.presetEnvValue == nil, "a DM_PRESET set at launch or by an env file stays")
    unsetenv("DM_PRESET"); unsetenv("DM_FRAMEGEN"); d.removeObject(forKey: "launcher.DM_FRAMEGEN"); m.values["DM_FRAMEGEN"] = "0"
    let hand = LauncherModel(ios, defaults: d); hand.facts = iphone; hand.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    expect(hand.presetEnvValue == "battery", "the saved Battery Saver is the preset the values are")
    hand.applyPreset(.custom)
    expect(hand.presetEnvValue == "custom", "Custom: custom")
    hand.applyPreset(.battery)
    var olderTune = stored!; olderTune["DM_RENDER_SCALE"] = "0.80"   // the values a build that tuned Battery Saver at 0.80 set, nobody edited since
    d.set(olderTune, forKey: LauncherModel.presetValuesKey); d.set("0.80", forKey: "launcher.DM_RENDER_SCALE")
    let next = LauncherModel(ios, defaults: d); next.facts = iphone; next.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    expect(next.basePreset == .battery && !next.isCustom && next.activePreset == .battery, "the next start: the stored chip, Battery Saver")
    next.apply()
    expect(next.values["DM_RENDER_SCALE"] == "0.75" && next.activePreset == .battery, "a fixed preset's values are set again at start (a later build retuned them)")
    d.set(olderTune, forKey: LauncherModel.presetValuesKey); d.set("0.90", forKey: "launcher.DM_RENDER_SCALE")
    let edited = LauncherModel(ios, defaults: d); edited.facts = iphone; edited.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    edited.apply()
    expect(edited.values["DM_RENDER_SCALE"] == "0.75" && edited.activePreset == .battery, "a value saved elsewhere for a row the preset locks is set back to the preset's")
    d.set("performance", forKey: LauncherModel.presetKey)
    let gone = LauncherModel(ios, defaults: d); gone.takeList(SettingsFile(settings: ios, console: nil, presets: ["battery", "balanced", "quality"], moves: nil))
    expect(gone.basePreset == .balanced, "a stored base this build does not draw moves to Balanced")
    for k in [LauncherModel.presetKey, LauncherModel.tappedKey, LauncherModel.presetValuesKey, LauncherModel.customKey, LauncherModel.customValuesKey] { d.removeObject(forKey: k) }
    d.set("30", forKey: "launcher.DM_FPS_TARGET"); d.set("0.80", forKey: "launcher.DM_RENDER_SCALE")   // an install from before the Custom chip with hand changes: off every preset
    let migrated = LauncherModel(ios, defaults: d); migrated.facts = iphone; migrated.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    expect(migrated.basePreset == .battery && !migrated.presetTapped && migrated.isCustom && migrated.values["DM_RENDER_SCALE"] == "0.80"
           && (d.dictionary(forKey: LauncherModel.customValuesKey) as? [String: String])?["DM_RENDER_SCALE"] == "0.80",
           "an old install's hand changes become Custom with those values, from the nearest preset; nothing the player set is lost")
    d.removeObject(forKey: "launcher.DM_FPS_TARGET"); d.removeObject(forKey: "launcher.DM_RENDER_SCALE"); d.removeObject(forKey: LauncherModel.customKey); d.removeObject(forKey: LauncherModel.customValuesKey)
    for k in d.dictionaryRepresentation().keys where k.hasPrefix("launcher.DM_") { d.removeObject(forKey: k) }   // the earlier Plays' saved preset values
    let plain = LauncherModel(ios, defaults: d); plain.facts = iphone; plain.takeList(SettingsFile(settings: ios, console: nil, presets: nil, moves: nil))
    expect(!plain.isCustom && plain.activePreset == .balanced, "an old install whose values match a preset: that preset, not Custom")
    migrated.reset()
    expect(migrated.basePreset == .balanced && !migrated.presetTapped && migrated.activePreset == .balanced, "Reset all settings: Balanced, the base and the tap cleared")
    d.removeObject(forKey: "launcher.DM_FPS_TARGET"); d.removeObject(forKey: "launcher.DM_RENDER_SCALE"); d.removeObject(forKey: LauncherModel.presetKey); d.removeObject(forKey: LauncherModel.tappedKey); d.removeObject(forKey: LauncherModel.presetValuesKey)
    d.removeObject(forKey: LauncherModel.customKey); d.removeObject(forKey: LauncherModel.customValuesKey)
    m.applyPreset(.balanced)

    let gain = row(m, "DM_RUMBLE_GAIN")
    expect(gain.preset == nil && gain.target(.battery) == nil && row(m, "DM_POST_AA").target(.balanced) == row(m, "DM_POST_AA").def, "a row without a preset has no target; Balanced is the default")

    // Basic first, the others under Advanced; a list without basic rows shows every row first
    let basic = m.groups(basic: true), advanced = m.groups(basic: false)
    expect(m.hasBasicRows && basic.map(\.section) == ["Game", "Controls"] && basic.allSatisfy { $0.rows.allSatisfy(\.basic) }, "basic rows first, in their sections")
    expect(advanced.contains { $0.section == "Troubleshooting" } && advanced.allSatisfy { !$0.rows.isEmpty && $0.rows.allSatisfy { !$0.basic } }, "the others under Advanced, no empty section")
    let flat = LauncherModel(ios.filter { !$0.basic }, defaults: d)
    expect(!flat.hasBasicRows && flat.groups(basic: true).map(\.section) == flat.sections && flat.groups(basic: false).isEmpty, "no basic rows: everything first, nothing under Advanced")

    // A controller's step: options cycle, greyed ones skipped; a range by its step; a toggle flips; a fixed or greyed row stays (in Custom: a fixed preset's rows do not step)
    m.applyPreset(.custom, tapped: false)
    m.values["DM_POST_AA"] = "off"
    let aa = row(m, "DM_POST_AA"), scale = row(m, "DM_RENDER_SCALE"), rumble = row(m, "DM_RUMBLE"), up = row(m, "DM_PRESENT_UPSCALE")
    expect(m.advance(aa, by: 1) && m.values["DM_POST_AA"] == "edge" && m.advance(aa, by: -1) && m.advance(aa, by: -1) && m.values["DM_POST_AA"] == "edge-sharp", "a choice steps and wraps")
    m.values["DM_RENDER_SCALE"] = "1.0"
    expect(!m.advance(scale, by: 1) && m.advance(scale, by: -1) && m.values["DM_RENDER_SCALE"] == "0.95", "a range moves by its step and stops at its end")
    let wasRumble = m.values["DM_RUMBLE"]
    expect(m.advance(rumble, by: 1) && m.values["DM_RUMBLE"] != wasRumble, "a toggle flips")
    m.values["DM_PRESENT_UPSCALE"] = "off"; m.facts.metalFX = false
    expect(!m.advance(up, by: 1) && m.values["DM_PRESENT_UPSCALE"] == "off", "a greyed option is skipped (nothing else to pick)")
    m.facts = iphone
    m.values["DM_RUMBLE"] = "1"; m.values["DM_RUMBLE_GAIN"] = "0"
    expect(!m.editable(row(m, "DM_RUMBLE_MIN")) && !m.advance(row(m, "DM_RUMBLE_MIN"), by: 1), "a greyed row does not move")
    expect(!fixed.editable(row(fixed, "DM_FPS_TARGET")) && !fixed.advance(row(fixed, "DM_FPS_TARGET"), by: 1), "nor does a fixed one")

    // Skip this screen next time; DM_LAUNCHER wins both ways
    expect(!m.skipAtStart && LauncherShortcuts.start(shortcut: nil, environment: [:], skipChosen: m.skipAtStart, cloudSaves: false).start == .show(guide: false), "the screen shows by default")
    m.skipAtStart = true
    expect(d.bool(forKey: "launcher.skip") && LauncherModel(ios, defaults: d).skipAtStart && LauncherShortcuts.start(shortcut: nil, environment: [:], skipChosen: true, cloudSaves: false).start == .playerSkip, "skip is stored at once and read back; the start is the player's skip")
    // The start rule the app runs (LauncherShortcuts.start, dmShowLauncher): DM_LAUNCHER from an env file or the launch decides while set, both ways
    let envKeys = ["DM_ENV_FILE_KEYS": "DM_LAUNCHER"]
    expect(LauncherShortcuts.start(shortcut: nil, environment: envKeys.merging(["DM_LAUNCHER": "1"]) { $1 }, skipChosen: true, cloudSaves: false).start == .show(guide: false)
           && LauncherShortcuts.start(shortcut: nil, environment: envKeys.merging(["DM_LAUNCHER": "0"]) { $1 }, skipChosen: false, cloudSaves: false).start == .skip("off (DM_LAUNCHER=0)"), "DM_LAUNCHER decides while set")
    m.skipAtStart = false
    expect(d.object(forKey: "launcher.skip") == nil && LauncherShortcuts.start(shortcut: nil, environment: envKeys.merging(["DM_LAUNCHER": "0"]) { $1 }, skipChosen: m.skipAtStart, cloudSaves: false).start == .skip("off (DM_LAUNCHER=0)"), "off removes the key; DM_LAUNCHER=0 still skips")
    // The rest of the rule: main.m's program record (a DM_LAUNCHER no env file or launch set) skips over everything; Exit and return to Gate shows the screen once; the shortcuts;
    // the player's skip with cloud saves on, and the answer after the wait for a held button (afterWait). Before, only the old rule above was checked, not the one the app runs
    let record = ["DM_LAUNCHER": "0", "DM_ENV_FILE_KEYS": "", "DM_ENV_LAUNCH_KEYS": ""]
    let r0 = LauncherShortcuts.start(shortcut: .launcher, environment: record, skipChosen: false, cloudSaves: true, gateNext: true)
    expect(r0.start == .skip("off (DM_LAUNCHER=0)") && r0.notes.count == 1, "a program record's DM_LAUNCHER=0 skips, whatever the shortcut or gateNext, with a line for the shortcut")
    expect(LauncherShortcuts.start(shortcut: .guide, environment: [:], skipChosen: true, cloudSaves: false, gateNext: true).start == .show(guide: true), "Exit and return to Gate shows the screen once (a Guide shortcut keeps the guide open)")
    let r1 = LauncherShortcuts.start(shortcut: .game, environment: envKeys.merging(["DM_LAUNCHER": "0"]) { $1 }, skipChosen: false, cloudSaves: true)
    expect(r1.start == .skip("off (DM_LAUNCHER=0)") && r1.notes == [LauncherShortcuts.notChecked], "an env DM_LAUNCHER=0 with cloud saves on says the save was not checked")
    expect(LauncherShortcuts.start(shortcut: .launcher, environment: envKeys.merging(["DM_LAUNCHER": "0"]) { $1 }, skipChosen: false, cloudSaves: false).notes.first?.contains("ignored") == true, "a Launcher shortcut against an env DM_LAUNCHER=0 is ignored with a line")
    expect(LauncherShortcuts.start(shortcut: .game, environment: [:], skipChosen: false, cloudSaves: false).start == .skip("shortcut Game: the game starts at once with the saved choices (this time only)")
           && LauncherShortcuts.start(shortcut: .game, environment: [:], skipChosen: false, cloudSaves: true).start == .check("shortcut Game, this time only"), "Game skips, or checks the cloud save first")
    expect(LauncherShortcuts.start(shortcut: .launcher, environment: [:], skipChosen: true, cloudSaves: false).start == .show(guide: false)
           && LauncherShortcuts.start(shortcut: .guide, environment: [:], skipChosen: false, cloudSaves: false).start == .show(guide: true), "Launcher shows the screen over the player's skip; Guide with the guide open")
    expect(LauncherShortcuts.afterWait(held: true, late: nil, cloudSaves: true).start == .show(guide: false) && LauncherShortcuts.afterWait(held: false, late: .guide, cloudSaves: false).start == .show(guide: true)
           && LauncherShortcuts.afterWait(held: false, late: nil, cloudSaves: true).start == .check("Skip this screen next time is on")
           && LauncherShortcuts.afterWait(held: false, late: .game, cloudSaves: true).start == .check("Skip this screen next time is on; shortcut Game"), "after the wait: a held button or a late Launcher / Guide shows the screen; cloud saves check")
    if case .skip = LauncherShortcuts.afterWait(held: false, late: nil, cloudSaves: false).start {} else { expect(false, "after the wait with nothing held and no cloud saves: no screen") }
    expect(LauncherShortcuts.cloudSavesOn(saveSync: "/x") && !LauncherShortcuts.cloudSavesOn(saveSync: "0") && !LauncherShortcuts.cloudSavesOn(saveSync: "icloud") && !LauncherShortcuts.cloudSavesOn(saveSync: nil), "cloud saves: a folder is on; 0, icloud and unset are off")
    // DM_LAUNCHER fixes the choice only when an env file or the launch set it, not when main.m's program record did (that skips one start)
    expect(!LauncherModel.launcherSetByEnv(environment: [:]) && LauncherModel.launcherSetByEnv(environment: ["DM_LAUNCHER": "0"]), "no DM_LAUNCHER decides nothing; one without the key lists decides")
    expect(LauncherModel.launcherSetByEnv(environment: ["DM_LAUNCHER": "0", "DM_ENV_FILE_KEYS": "DM_FOO DM_LAUNCHER", "DM_ENV_LAUNCH_KEYS": ""]), "an env file's DM_LAUNCHER decides")
    expect(LauncherModel.launcherSetByEnv(environment: ["DM_LAUNCHER": "1", "DM_ENV_FILE_KEYS": "", "DM_ENV_LAUNCH_KEYS": "DM_LAUNCHER"]), "the launch's DM_LAUNCHER decides")
    expect(!LauncherModel.launcherSetByEnv(environment: ["DM_LAUNCHER": "0", "DM_ENV_FILE_KEYS": "DM_FOO", "DM_ENV_LAUNCH_KEYS": "DM_LAUNCHERX"]), "a program record's DM_LAUNCHER=0 leaves the player's choice")

    // The Mac's about.json reader: a field of another type is none, the others still show (dm/mac/Launcher.swift LauncherExtras.About)
    let about = try? JSONDecoder().decode(LauncherExtras.About.self, from: Data(#"{"name": " Game ", "intro": "  ", "description": "Text", "publisher": ["Nintendo"], "releaseDate": 20191031, "source": "titledb"}"#.utf8))
    expect(about?.name == "Game" && about?.intro == nil && about?.description == "Text" && about?.publisher == nil && about?.releaseDate == nil && about?.hasText == true, "the Mac reads about.json leniently")

    // The mark: make_logo.py's geometry fitted into the rect
    let box = CGRect(x: 0, y: 0, width: 291.6, height: 130)
    let pill = NX18MarkShape(part: .pill).path(in: box).boundingRect, cyan = NX18MarkShape(part: .cyan).path(in: box).boundingRect
    let coral = NX18MarkShape(part: .coral).path(in: box).boundingRect, digits = NX18MarkShape(part: .digits).path(in: box).boundingRect
    func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.05 }
    expect(near(NX18MarkShape.aspect, 291.6 / 130) && near(pill.minX, 206) && near(pill.minY, 0) && near(pill.width, 85.6) && near(pill.height, 65.52), "the 18's pill")
    expect(near(cyan.minX, 0) && near(cyan.maxX, 186) && near(cyan.maxY, 130) && near(cyan.minY, 26), "the N and X span the letters, below the pill's rise")
    expect(near(coral.minX, 104) && near(coral.maxX, 186) && digits.minX > pill.minX && digits.maxX < pill.maxX && digits.maxY < pill.maxY, "the X's under stroke; the digits inside the pill")
    let half = NX18MarkShape(part: .cyan).path(in: CGRect(x: 10, y: 10, width: 400, height: 65)).boundingRect
    expect(near(half.height, 52) && near(half.minY, 10 + 13), "scaled to the rect's height, aspect kept")

    // The status line: the parts known, in order
    let now = Date()
    let st = LauncherStatus(lastPlayed: now.addingTimeInterval(-7200), cloud: .synced, memoryFree: 3 << 30, console: .switch2)
    let parts = st.parts(now: now)
    expect(parts.map(\.id) == ["console", "played", "cloud", "memory"] && parts[0].text == "Switch 2" && parts[0].dot == NX18Palette.coral
           && parts[1].text.hasPrefix("Last played ") && parts[2].text == "Save synced" && parts[3].text == "\(3.0.formatted(.number.precision(.fractionLength(1)))) GB free", "status parts")
    expect(LauncherStatus(console: .switch1).parts().map(\.text) == ["Switch 1"] && LauncherStatus.Console.switch1.dot == NX18Palette.cyan
           && LauncherStatus.Console(rawValue: "switch3") == nil
           && LauncherStatus().parts().isEmpty && LauncherStatus(cloud: .on).parts().map(\.text) == ["Cloud saves on"], "unknown parts are left out")
    let withConsole = try! JSONDecoder().decode(SettingsFile.self, from: Data(#"{"game": "0400486024DEC000", "console": "switch2", "settings": []}"#.utf8))
    let without = try! JSONDecoder().decode(SettingsFile.self, from: Data(#"{"game": "0100DCA0064A6000", "settings": []}"#.utf8))
    expect(withConsole.console == "switch2" && without.console == nil, "launcher.json's console, optional")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try? FileManager.default.createDirectory(at: dir.appendingPathComponent("a"), withIntermediateDirectories: true)
    let older = Date(timeIntervalSince1970: 1_700_000_000), newer = Date(timeIntervalSince1970: 1_800_000_000)
    for (name, date) in [("x", older), ("a/y", newer)] {
        let u = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: u.path, contents: Data([1]))
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
    }
    expect(LauncherStatus.lastModified(under: dir) == newer && LauncherStatus.lastModified(under: dir.appendingPathComponent("none")) == nil, "last played: the newest file under the save folder")
    try? FileManager.default.removeItem(at: dir)

    // The art's average colour on the CPU, mixed at most 12 % into the background
    let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 2, width: 4, height: 2))
    let avg = NX18Palette.average(of: ctx.makeImage()!)
    expect(avg.map { abs($0.r - 0.5) < 0.05 && $0.g < 0.02 && abs($0.b - 0.5) < 0.05 } == true, "the average of half red, half blue")
    expect(NX18Palette.background(tint: nil) == NX18Palette.background && NX18Palette.background(tint: NX18RGB(r: 1, g: 1, b: 1), amount: 0.5) == NX18Palette.mix(0x1E1E21, NX18RGB(r: 1, g: 1, b: 1), 0.12),
           "no tint: the background; a tint is capped at 12 %")

    // The game's logo (dm/logo.png): found beside the art, decoded on the CPU with its transparency, shown at a size that keeps its shape; a file that is not an image leaves the name
    let res = FileManager.default.temporaryDirectory.appendingPathComponent(suite + "-logo")
    let dm = res.appendingPathComponent("dm")
    try? FileManager.default.createDirectory(at: dm, withIntermediateDirectories: true)
    let wordmark = CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 1600, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    wordmark.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); wordmark.fill(CGRect(x: 20, y: 20, width: 360, height: 60))   // white on transparent, as a wordmark is
    let png = dm.appendingPathComponent("logo.png")
    if let dest = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) { CGImageDestinationAddImage(dest, wordmark.makeImage()!, nil); _ = CGImageDestinationFinalize(dest) }
    let decoded = NX18Logo.decode(png)
    expect(decoded?.width == 364 && decoded?.height == 64 && [.premultipliedLast, .premultipliedFirst, .last, .first].contains(decoded?.alphaInfo),
           "a logo decodes on the CPU keeping its transparency, trimmed to its visible pixels with 2 to spare")
    let found = LauncherExtras.load(resources: res)
    expect(found.logo.map { $0.size == NSSize(width: 364, height: 64) } == true && !found.logoDark, "the Mac window finds dm/logo.png; a white logo is not dark")
    // a wordmark centred in a padded square canvas (a common --logo or SteamGridDB export) is trimmed to the wordmark, so it fits and aligns by itself; one filling its canvas is kept whole
    let padded = CGContext(data: nil, width: 1200, height: 1200, bitsPerComponent: 8, bytesPerRow: 4800, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    padded.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); padded.fill(CGRect(x: 0, y: 450, width: 1200, height: 300))
    let paddedTrim = NX18Logo.trimmed(padded.makeImage()!)
    let full = CGContext(data: nil, width: 40, height: 10, bitsPerComponent: 8, bytesPerRow: 160, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    full.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); full.fill(CGRect(x: 0, y: 0, width: 40, height: 10))
    expect(paddedTrim?.width == 1200 && paddedTrim?.height == 304 && NX18Logo.trimmed(full.makeImage()!).map { $0.width == 40 && $0.height == 10 } == true,
           "a padded canvas is trimmed to its wordmark; an image with no margin is kept whole")
    let black = CGContext(data: nil, width: 40, height: 10, bitsPerComponent: 8, bytesPerRow: 160, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    black.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1)); black.fill(CGRect(x: 4, y: 2, width: 20, height: 6))   // a black wordmark on mostly transparent pixels
    expect(NX18Logo.isDark(black.makeImage()!) && decoded.map { !NX18Logo.isDark($0) } == true, "a black logo is dark (its transparent pixels do not count), a white one is not")
    func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGImage {
        let c = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8)); return c.makeImage()!
    }
    expect(!NX18Logo.isDark(solid(1, 0, 0)) && !NX18Logo.isDark(solid(0.902, 0, 0.07)) && !NX18Logo.isDark(solid(0, 0, 1)) && !NX18Logo.isDark(solid(0.1, 0.2, 0.9)),
           "a saturated red or blue logo is not dark: it keeps the dark shadow")
    expect(NX18Logo.fitted(CGSize(width: 400, height: 100), maxWidth: 360, maxHeight: 96) == CGSize(width: 360, height: 90)
           && NX18Logo.fitted(CGSize(width: 200, height: 200), maxWidth: 360, maxHeight: 72) == CGSize(width: 72, height: 72)
           && NX18Logo.fitted(.zero, maxWidth: 360, maxHeight: 72) == .zero, "a wide logo is held by the width, a square one by the height, keeping its shape")
    let clear = CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 1600, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if let dest = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) { CGImageDestinationAddImage(dest, clear.makeImage()!, nil); _ = CGImageDestinationFinalize(dest) }
    expect(NX18Logo.decode(png) == nil && LauncherExtras.load(resources: res).logo == nil, "a logo with no visible pixels is none: the name shows")
    try? Data("not a picture".utf8).write(to: png)
    expect(NX18Logo.decode(png) == nil && LauncherExtras.load(resources: res).logo == nil, "a logo that cannot be decoded is none: the name shows")
    try? FileManager.default.removeItem(at: png)
    expect(NX18Logo.decode(png) == nil && LauncherExtras.load(resources: res).logo == nil, "no dm/logo.png: no logo")
    try? FileManager.default.removeItem(at: res)
    return failed
}

// Console mode on iOS: a Switch 2 game's list defaults to Handheld (settings.tsv), while the host's own default, DM_GAME_OPMODE, stays docked. The screen, the render scale's size
// and a start without the screen (applySaved) all take the list's default; a saved Docked wins over it
@MainActor func checkSwitch2ConsoleMode(_ sw2: [Setting], defaults d: UserDefaults) -> Int {
    var failed = 0
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    setenv("DM_ENV_FILE_KEYS", "", 1); setenv("DM_ENV_LAUNCH_KEYS", "", 1); unsetenv("DM_OPMODE"); d.removeObject(forKey: "launcher.DM_OPMODE")
    let m = LauncherModel(sw2, defaults: d)
    let mode = sw2.first { $0.env == "DM_OPMODE" }!, scale = sw2.first { $0.env == "DM_RENDER_SCALE" }!
    expect(mode.def == "0" && m.values["DM_OPMODE"] == "0", "a Switch 2 game starts in Handheld on iOS")
    expect(m.rangeLabel(scale, 1.0) == "1280 × 720 (100 %)", "the render scale shows the handheld size at the default console mode")
    expect(m.gateValue(scale) == m.rangeLabel(scale, scale.validRangeValue(m.shown(scale)) ?? 1) && m.gateValue(scale).contains(" × "), "the Gate's render scale row shows the size in pixels (owner, 2026-12-01)")
    m.applySaved()
    expect(getenv("DM_OPMODE").map { String(cString: $0) } == "0" && d.object(forKey: "launcher.DM_OPMODE") == nil, "without the screen, the default Handheld goes into the environment, unsaved")
    unsetenv("DM_OPMODE"); d.set("1", forKey: "launcher.DM_OPMODE")
    let docked = LauncherModel(sw2, defaults: d)
    expect(docked.values["DM_OPMODE"] == "1" && docked.rangeLabel(scale, 1.0) == "1600 × 900 (100 %)", "a saved Docked wins over the default")
    docked.applySaved()
    expect(getenv("DM_OPMODE").map { String(cString: $0) } == "1" && d.string(forKey: "launcher.DM_OPMODE") == "1", "and goes into the environment without the screen, still saved")
    docked.values["DM_OPMODE"] = "0"; docked.apply()
    expect(d.object(forKey: "launcher.DM_OPMODE") == nil, "picking Handheld again forgets the choice: it is the default")
    unsetenv("DM_OPMODE")
    // Frame generation on an NDSR game (Ocarina of Time: its upscaler gives no motion): on, the row also gives DM_FRAMEGEN_MOTION=zero (settings.tsv also), at Play and at a start
    // without the screen; off, nothing; never over an env file's or the launch's value, and not when an env file sets the row itself (an env.txt test runs as written)
    func env(_ k: String) -> String? { getenv(k).map { String(cString: $0) } }
    let fg = sw2.first { $0.env == "DM_FRAMEGEN" }!
    expect(fg.also == ["DM_FRAMEGEN_MOTION": "zero"] && fg.caution == "Not tested on this game yet: moving scenes may ghost.", "Ocarina of Time's row: zero motion and the untested caution")
    unsetenv("DM_FRAMEGEN"); unsetenv("DM_FRAMEGEN_MOTION"); d.removeObject(forKey: "launcher.DM_FRAMEGEN")
    let off = LauncherModel(sw2, defaults: d); off.apply()
    expect(env("DM_FRAMEGEN") == "0" && env("DM_FRAMEGEN_MOTION") == nil && off.alsoSwitches.isEmpty, "off (the default): no zero motion")
    let on = LauncherModel(sw2, defaults: d); on.values["DM_FRAMEGEN"] = "1"; on.apply()
    expect(env("DM_FRAMEGEN") == "1" && env("DM_FRAMEGEN_MOTION") == "zero" && d.object(forKey: "launcher.DM_FRAMEGEN_MOTION") == nil, "on at Play: DM_FRAMEGEN_MOTION=zero too, never saved as a choice")
    unsetenv("DM_FRAMEGEN"); unsetenv("DM_FRAMEGEN_MOTION")
    LauncherModel(sw2, defaults: d).applySaved()
    expect(env("DM_FRAMEGEN") == "1" && env("DM_FRAMEGEN_MOTION") == "zero", "on, a start without the screen: the saved row and its zero motion")
    unsetenv("DM_FRAMEGEN"); setenv("DM_FRAMEGEN_MOTION", "none", 1); setenv("DM_ENV_FILE_KEYS", "DM_FRAMEGEN_MOTION", 1)
    let kept = LauncherModel(sw2, defaults: d); kept.apply()
    expect(env("DM_FRAMEGEN") == "1" && env("DM_FRAMEGEN_MOTION") == "none", "an env file's DM_FRAMEGEN_MOTION stays")
    unsetenv("DM_FRAMEGEN_MOTION"); setenv("DM_FRAMEGEN", "1", 1); setenv("DM_ENV_FILE_KEYS", "DM_FRAMEGEN", 1)
    let test = LauncherModel(sw2, defaults: d); test.apply()
    expect(env("DM_FRAMEGEN") == "1" && env("DM_FRAMEGEN_MOTION") == nil && test.fixed.contains("DM_FRAMEGEN"), "an env file's DM_FRAMEGEN=1 fixes the row and gives no zero motion: the test runs as written")
    unsetenv("DM_FRAMEGEN"); unsetenv("DM_FRAMEGEN_MOTION"); setenv("DM_ENV_FILE_KEYS", "", 1); d.removeObject(forKey: "launcher.DM_FRAMEGEN")
    // VoiceOver reads what the Gate draws: the note under the name whole, then the caution, each a sentence
    let spoken = LauncherModel(sw2, defaults: d)
    expect(spoken.gateToggleHint(fg) == "\(fg.note) Not tested on this game yet: moving scenes may ghost.", "VoiceOver: the note and the caution (\(spoken.gateToggleHint(fg)))")
    // One-toggle preset Frame Generation (DM_FRAMEGEN + DM_FRAMEGEN_MODE + automatic DM_FPS_TARGET lock/export across presets and Custom)
    do {
        let hz120 = DeviceFacts(kind: .iphone, screen: 19.5 / 9, window: 19.5 / 9, hz: 120, haptics: true, controller: false, nintendo: false, tv: false, metalFX: true, gpuCapture: false)
        let hz60 = DeviceFacts(kind: .iphone, screen: 19.5 / 9, window: 19.5 / 9, hz: 60, haptics: true, controller: false, nintendo: false, tv: false, metalFX: true, gpuCapture: false)
        let fgm = sw2.first { $0.env == "DM_FRAMEGEN_MODE" }!
        let fps = sw2.first { $0.env == "DM_FPS_TARGET" }!
        let pm = LauncherModel(sw2, defaults: d); pm.facts = hz120
        pm.takeList(SettingsFile(settings: sw2, console: "switch2", presets: ["battery", "balanced", "quality"], moves: nil))
        expect(!pm.visible(fgm), "Frame generation mode stays hidden while Frame generation is off")
        // Quality + single toggle ON -> Standard (30 -> 60), locks and exports 30 fps while keeping saved 60 fps intact
        pm.applyPreset(.quality)
        pm.values["DM_FRAMEGEN"] = "1"
        expect(pm.visible(fgm) && pm.values["DM_FRAMEGEN_MODE"] == "60" && pm.locked(fgm), "Quality selects and locks Standard (30 to 60)")
        expect(pm.inactiveWhy(fps) == "Frame generation sets 30 fps" && pm.shown(fps) == "30" && !pm.editable(fps), "Quality + Frame generation ON locks Frame rate at 30 fps")
        expect(pm.reason(fps)?.why == "Frame generation sets 30 fps", "reason explains Frame generation locked Frame rate even inside a fixed preset")
        pm.apply()
        expect(env("DM_FPS_TARGET") == "30" && env("DM_FRAMEGEN_MODE") == "60" && pm.values["DM_FPS_TARGET"] == "60", "Play exports forced 30 fps without clobbering underlying 60 fps")
        // Single toggle OFF -> Frame rate immediately returns to 60 fps without flipping a second toggle
        pm.values["DM_FRAMEGEN"] = "0"; pm.apply()
        expect(!pm.visible(fgm) && pm.inactiveWhy(fps) == nil && pm.shown(fps) == "60" && env("DM_FPS_TARGET") == "60", "toggling Frame generation OFF immediately restores 60 fps")
        // Battery Saver + single toggle ON -> Eco (30 -> 60), locks and exports 30 fps
        pm.applyPreset(.battery); pm.values["DM_FRAMEGEN"] = "1"; pm.apply()
        expect(pm.values["DM_FRAMEGEN_MODE"] == "eco" && pm.shown(fps) == "30" && env("DM_FPS_TARGET") == "30" && env("DM_FRAMEGEN_MODE") == "eco", "Battery Saver + Frame generation ON activates Eco-60 at 30 fps")
        // Balanced + single toggle ON on 120 Hz -> ProMotion (60 -> 120), locks and exports 60 fps
        pm.applyPreset(.balanced); pm.apply()
        expect(pm.values["DM_FRAMEGEN_MODE"] == "120" && pm.shown(fps) == "60" && env("DM_FPS_TARGET") == "60" && env("DM_FRAMEGEN_MODE") == "120", "Balanced on 120 Hz + Frame generation ON activates ProMotion 60 -> 120 at 60 fps")
        // Balanced + single toggle ON on 60 Hz -> falls back to 30 fps
        pm.facts = hz60; pm.applyPreset(.balanced); pm.apply()
        expect(pm.values["DM_FRAMEGEN_MODE"] == "60" && pm.shown(fps) == "30" && env("DM_FPS_TARGET") == "30", "Balanced on 60 Hz + Frame generation ON falls back to 30 -> 60 at 30 fps")
        // Custom + single toggle ON -> user can pick any of the 3 modes (ProMotion greyed on 60 Hz), Frame rate follows automatically
        pm.facts = hz120; pm.applyPreset(.custom)
        expect(!pm.locked(fgm) && pm.canPick(fgm, "eco") && pm.canPick(fgm, "60") && pm.canPick(fgm, "120"), "Custom unlocks all 3 Frame generation modes on 120 Hz")
        expect(pm.pick(fgm, "120") && pm.shown(fps) == "60", "Custom ProMotion locks Frame rate to 60 fps")
        expect(pm.pick(fgm, "eco") && pm.shown(fps) == "30", "Custom Eco locks Frame rate to 30 fps")
        pm.facts = hz60
        expect(pm.optionInactive(fgm, "120") != nil && !pm.canPick(fgm, "120"), "Custom greys ProMotion on 60 Hz displays")
        // Clean up prefs & env
        for k in ["DM_FRAMEGEN", "DM_FRAMEGEN_MODE", "DM_FRAMEGEN_MOTION", "DM_FPS_TARGET", "DM_PRESET"] { unsetenv(k); d.removeObject(forKey: "launcher." + k) }
        for k in [LauncherModel.presetKey, LauncherModel.tappedKey, LauncherModel.presetValuesKey, LauncherModel.customKey, LauncherModel.customValuesKey] { d.removeObject(forKey: k) }
    }
    if let rumble = sw2.first(where: { $0.kind == "toggle" && $0.caution == nil && $0.env != "DM_FRAMEGEN" }) {
        expect(spoken.gateToggleHint(rumble) == spoken.gateBrief(rumble), "another toggle reads the strip's line, as before")
    }
    return failed
}

// The controls for all my games (remap-design §5; LauncherSettings.swift NX18Controls, NX18ControlsSync, LauncherModel.base): the controls file round-trips with its stamp line, the
// NX 18 folder's copy moves by the higher stamp (the device id breaking a tie) as the Profile's does, Beam's seed goes in only when newer, and a game's value comes from an env
// file, then its own choice, then the controls for all my games, then its tested default; the Profile off for the game ignores them. Temporary folders only: no real copy is read
@MainActor func checkControlsForAllGames(ios: [Setting]) -> Int {
    var failed = 0
    let suite = "nxnative.launcher-test.controls." + UUID().uuidString, d = UserDefaults(suiteName: suite)!   // a game with no other choices
    defer { d.removePersistentDomain(forName: suite) }
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    func env(_ k: String) -> String? { getenv(k).map { String(cString: $0) } }
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("controls-check-" + UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: tmp) }
    let a = tmp.appendingPathComponent("a/Controls"), b = tmp.appendingPathComponent("b/Controls"), folder = tmp.appendingPathComponent("NX 18"), seed = tmp.appendingPathComponent("seed")
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
    setenv("DM_ENV_FILE_KEYS", "", 1); setenv("DM_ENV_LAUNCH_KEYS", "", 1)
    for k in NX18Controls.keys { unsetenv(k); d.removeObject(forKey: "launcher." + k) }

    // The file: key=value lines and the stamp line, read back as written; unknown keys, comments and an empty value are skipped
    let s1 = NX18Controls.write(["DM_PAD_LAYOUT": "printed", "DM_STICK_DEAD": "0.08", "DM_OTHER": "1"], root: a, device: "aaaa")
    let doc = NX18Controls.read(a)
    expect(s1 == NX18Stamp(generation: 1, device: "aaaa") && doc?.stamp == s1 && doc?.values == ["DM_PAD_LAYOUT": "printed", "DM_STICK_DEAD": "0.08"], "the controls file round-trips: the six keys only, stamp 1 of this device")
    let text = (try? String(contentsOf: a.appendingPathComponent("controls.txt"), encoding: .utf8)) ?? ""
    expect(text.contains("DM_PAD_LAYOUT=printed\n") && text.hasSuffix("stamp=1 aaaa\n"), "plain KEY=value lines, the stamp line last")
    expect(NX18Controls.parse("# note\nDM_STICK_SWAP = 1\nDM_MOTION=\nstray\nstamp=7 zz\n") == NX18Controls.Doc(values: ["DM_STICK_SWAP": "1"], stamp: NX18Stamp(generation: 7, device: "zz")),
           "a comment, a stray line and an empty value are skipped; spaces around = are not part of the key or value")
    let s2 = NX18Controls.write(["DM_STICK_SWAP": "1"], root: a, device: "aaaa")
    expect(s2.generation == 2 && NX18Controls.read(a)?.values == ["DM_PAD_LAYOUT": "printed", "DM_STICK_DEAD": "0.08", "DM_STICK_SWAP": "1"], "a second write keeps the keys it does not name, generation 2")

    // The NX 18 folder (the Profile's rules): a push when the folder has none, a pull only of a higher stamp, the device id breaking a tie
    NX18ControlsSync.lastSeen = nil
    NX18ControlsSync.push(local: a, folder: folder)
    expect(NX18Controls.readFile(folder.appendingPathComponent("Controls/controls.txt"))?.stamp == s2, "a push puts this device's copy in the folder's Controls/")
    NX18ControlsSync.lastSeen = nil
    expect(NX18ControlsSync.pull(local: b, folder: folder) && NX18Controls.read(b) == NX18Controls.read(a), "another device with none takes the folder's")
    expect(!NX18ControlsSync.pull(local: b, folder: folder), "the cheap look: nothing changed, no read")
    NX18ControlsSync.lastSeen = nil
    expect(!NX18ControlsSync.pull(local: a, folder: folder), "an equal stamp is not taken again")
    NX18Controls.write(["DM_STICK_DEAD": "0.15"], root: b, device: "bbbb")   // 3 bbbb
    NX18ControlsSync.push(local: b, folder: folder)
    NX18ControlsSync.lastSeen = nil
    expect(NX18ControlsSync.pull(local: a, folder: folder) && NX18Controls.read(a)?.values["DM_STICK_DEAD"] == "0.15" && NX18Controls.read(a)?.stamp?.device == "bbbb", "the higher generation wins")
    try? NX18Controls.render(NX18Controls.Doc(values: ["DM_STICK_DEAD": "0"], stamp: NX18Stamp(generation: 3, device: "aaab"))).write(to: a.appendingPathComponent("controls.txt"), atomically: true, encoding: .utf8)
    NX18ControlsSync.push(local: a, folder: folder)   // 3 aaab < 3 bbbb: refused
    expect(NX18Controls.readFile(folder.appendingPathComponent("Controls/controls.txt"))?.stamp == NX18Stamp(generation: 3, device: "bbbb"), "a tie goes to the higher device id: the lower one's push is refused")
    try? NX18Controls.render(NX18Controls.Doc(values: ["DM_STICK_DEAD": "0"], stamp: NX18Stamp(generation: 3, device: "cccc"))).write(to: a.appendingPathComponent("controls.txt"), atomically: true, encoding: .utf8)
    NX18ControlsSync.push(local: a, folder: folder)
    expect(NX18Controls.readFile(folder.appendingPathComponent("Controls/controls.txt"))?.values["DM_STICK_DEAD"] == "0", "and the higher one's goes")
    NX18ControlsSync.lastSeen = nil
    expect(NX18ControlsSync.look(local: b, folder: folder) && NX18Controls.read(b)?.stamp?.device == "cccc", "a look brings the folder's newer copy")
    NX18Controls.write(["DM_MOTION": "0"], root: b, device: "bbbb")   // 4 bbbb, only here (the Mac's in-game menu)
    expect(!NX18ControlsSync.look(local: b, folder: folder) && NX18Controls.readFile(folder.appendingPathComponent("Controls/controls.txt"))?.stamp == NX18Stamp(generation: 4, device: "bbbb"), "a look sends a newer local copy on")

    // Beam's seed (NX18ControlsSeed): taken when the app has none, or the seed is newer; never over a newer change here
    let app = tmp.appendingPathComponent("app/Controls")
    NX18Controls.write(["DM_PAD_LAYOUT": "printed"], root: seed, device: "beam")   // 1 beam
    expect(NX18Controls.applySeed(seed, to: app) && NX18Controls.read(app)?.values == ["DM_PAD_LAYOUT": "printed"], "an app with none takes the seed")
    expect(!NX18Controls.applySeed(seed, to: app), "the same seed again: nothing")
    NX18Controls.write(["DM_PAD_LAYOUT": "switch"], root: app, device: "phone")   // 2 phone
    expect(!NX18Controls.applySeed(seed, to: app) && NX18Controls.read(app)?.values["DM_PAD_LAYOUT"] == "switch", "an older seed never overwrites a newer change here")
    NX18Controls.write(["DM_PAD_LAYOUT": "printed"], root: seed, device: "beam"); NX18Controls.write([:], root: seed, device: "beam")   // 3 beam
    expect(NX18Controls.applySeed(seed, to: app) && NX18Controls.read(app)?.values["DM_PAD_LAYOUT"] == "printed", "a newer seed (a reinstall) is taken")
    expect(!NX18Controls.applySeed(tmp.appendingPathComponent("none"), to: app), "no seed in the app: nothing")

    // The order a game's value comes from
    let root = tmp.appendingPathComponent("game/Controls")
    let layout = ios.first { $0.env == "DM_PAD_LAYOUT" }!, dead = ios.first { $0.env == "DM_STICK_DEAD" }!
    expect(layout.def == "switch" && dead.def == "0", "the tested defaults: Switch layout, no dead zone")
    expect(LauncherModel(ios, defaults: d, controlsRoot: root).values["DM_PAD_LAYOUT"] == "switch", "no controls for all my games: the tested default")
    NX18Controls.write(["DM_PAD_LAYOUT": "printed", "DM_STICK_DEAD": "0.15", "DM_STICK_SWAP": "sideways"], root: root, device: "aaaa")
    let m = LauncherModel(ios, defaults: d, controlsRoot: root)
    expect(m.values["DM_PAD_LAYOUT"] == "printed" && m.values["DM_STICK_DEAD"] == "0.15" && m.values["DM_STICK_SWAP"] == "0", "the controls for all my games over the tested default; a value the game does not offer is not taken")
    expect(!m.changed && m.gateControlsValue == "Customized", "following them is no change of this game's (Reset stays off), and the Controls tile says Customized")
    m.applySaved()
    expect(env("DM_PAD_LAYOUT") == "printed" && env("DM_STICK_DEAD") == "0.15" && d.object(forKey: "launcher.DM_PAD_LAYOUT") == nil, "a start without the screen gives them to the game, storing nothing")
    for k in NX18Controls.keys { unsetenv(k) }
    d.set("switch", forKey: "launcher.DM_PAD_LAYOUT")   // the player's own choice for this game: the tested default, picked
    let own = LauncherModel(ios, defaults: d, controlsRoot: root)
    expect(own.values["DM_PAD_LAYOUT"] == "switch" && own.values["DM_STICK_DEAD"] == "0.15", "this game's own choice wins over the controls for all my games")
    own.apply()
    expect(d.string(forKey: "launcher.DM_PAD_LAYOUT") == "switch" && env("DM_PAD_LAYOUT") == "switch", "and stays its own: equal to the tested default, it is still stored")
    own.values["DM_PAD_LAYOUT"] = "printed"; own.apply()
    expect(d.object(forKey: "launcher.DM_PAD_LAYOUT") == nil, "picking the controls for all my games' value again follows them: no own choice stored")
    setenv("DM_ENV_FILE_KEYS", "DM_PAD_LAYOUT", 1); setenv("DM_PAD_LAYOUT", "switch", 1)
    expect(LauncherModel(ios, defaults: d, controlsRoot: root).values["DM_PAD_LAYOUT"] == "switch", "an env file's value wins over everything")
    setenv("DM_ENV_FILE_KEYS", "", 1); for k in NX18Controls.keys { unsetenv(k) }
    d.set(false, forKey: NX18Controls.profileKey)
    let off = LauncherModel(ios, defaults: d, controlsRoot: root)
    expect(off.values["DM_PAD_LAYOUT"] == "switch" && off.controlsShare == .off && !off.controlsButton, "the Profile off for this game: the controls for all my games are ignored, and no button")
    d.removeObject(forKey: NX18Controls.profileKey)

    // Use for all my games: this game's rows become the controls file, its own choices of them go; another game takes them at its next start, unless it has its own
    UserDefaults.standard.set("dddd", forKey: NX18FolderSync.deviceKey)
    defer { UserDefaults.standard.removeObject(forKey: NX18FolderSync.deviceKey) }
    d.set("1", forKey: "launcher.DM_STICK_SWAP")   // this game's own choice
    let g = LauncherModel(ios, defaults: d, controlsRoot: root)
    expect(g.controlsShare == .ready && g.controlsButton, "on the Mac the button writes the Mac's copy (no NX 18 folder needed)")
    g.values["DM_PAD_LAYOUT"] = "switch"; g.values["DM_STICK_DEAD"] = "0.08"
    expect(g.useControlsForAllGames() && g.controlsNote != nil, "Use for all my games writes, and says so")
    let w = NX18Controls.read(root)
    expect(w?.values["DM_PAD_LAYOUT"] == "switch" && w?.values["DM_STICK_DEAD"] == "0.08" && w?.values["DM_STICK_SWAP"] == "1" && w?.stamp == NX18Stamp(generation: 2, device: "dddd"),
           "every Controller row's value, with the next generation of this device")
    expect(d.object(forKey: "launcher.DM_STICK_SWAP") == nil && !g.changed, "this game's own choice went: it follows the controls for all my games now")
    let otherSuite = "nxnative.launcher-test.other." + UUID().uuidString, other = UserDefaults(suiteName: otherSuite)!
    defer { other.removePersistentDomain(forName: otherSuite) }
    other.set("0.15", forKey: "launcher.DM_STICK_DEAD")   // the other game's own choice
    let next = LauncherModel(ios, defaults: other, controlsRoot: root)
    expect(next.values["DM_PAD_LAYOUT"] == "switch" && next.values["DM_STICK_SWAP"] == "1" && next.values["DM_STICK_DEAD"] == "0.15", "another game takes them at its next start, keeping its own choice")
    NX18Controls.write(["DM_STICK_SWAP": "0", "DM_STICK_DEAD": "0"], root: root, device: "eeee")
    next.values["DM_PAD_LAYOUT"] = "printed"   // moved on this screen, not stored yet
    next.takeControlsDefault()
    expect(next.values["DM_STICK_SWAP"] == "0" && next.values["DM_STICK_DEAD"] == "0.15" && next.values["DM_PAD_LAYOUT"] == "printed",
           "new controls after the folder's look: an untouched row follows, an own choice and a row moved on the screen stay")
    next.reset()
    expect(next.values["DM_STICK_DEAD"] == "0" && next.values["DM_PAD_LAYOUT"] == "switch", "Reset all settings brings the controls for all my games back")
    for k in NX18Controls.keys { unsetenv(k); d.removeObject(forKey: "launcher." + k) }
    return failed
}

// The touch layout file (TouchLayout.swift NX18TouchLayout, NX18TouchLayoutSync; the touch layout editor): one per game, a layout per device class and kind; the text round-trips
// (places as fractions of the safe area, sizes, hidden controls, combo buttons and their modes), a layout left at the game's own writes nothing and Reset removes it, numbers out
// of range are clamped and unknown lines skipped, and the NX 18 folder's copy (<NX 18>/<title ID>/Controls) moves by the higher stamp as the controls file does. Temporary folders
// only
@MainActor func checkTouchLayout() -> Int {
    var failed = 0
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    typealias T = NX18TouchLayout
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("touch-layout-check-" + UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: tmp) }
    let a = tmp.appendingPathComponent("a/Controls"), b = tmp.appendingPathComponent("b/Controls"), folder = tmp.appendingPathComponent("NX 18")
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

    // Defaults: nothing read is the default layout, and a default layout writes no section
    expect(T.read(a) == nil && T.Doc().layout(device: "iphone", kind: "3d").isDefault, "no file: every layout is the game's own")
    expect(!T.render(T.Doc(layouts: ["iphone 3d": T.Layout()])).contains("[iphone 3d]"), "a layout left at the game's own writes no section")

    // A layout: moved, resized, hidden, a control at its default place but larger, combo buttons; read back as written
    var lay = T.Layout()
    lay.items["abxy"] = T.Item(x: 0.8712, y: 0.7302, scale: 1.1)
    lay.items["dpad"] = T.Item(hidden: true)
    lay.items["lstick"] = T.Item(scale: 0.8)
    lay.combos = [T.Combo(buttons: 1 << 6 | 1 << 7, mode: .hold, x: 0.62, y: 0.7, scale: 1),
                  T.Combo(buttons: 1 << 8 | 1 << 9, mode: .turboFast, x: 0.66, y: 0.62, scale: 1.2),
                  T.Combo(buttons: 1 << 0, mode: .toggle, x: 0.3, y: 0.2, scale: 0.9)]
    let st = T.write(["3d": lay], device: "iphone", root: a, stampDevice: "aaaa")
    let text = (try? String(contentsOf: a.appendingPathComponent(T.fileName), encoding: .utf8)) ?? ""
    expect(st == NX18Stamp(generation: 1, device: "aaaa") && text.contains("stamp=1 aaaa\n[iphone 3d]\n"), "the stamp line, then the layout's section")
    expect(text.contains("abxy 0.8712 0.7302 1.10\n") && text.contains("dpad - - 1.00 hidden\n") && text.contains("lstick - - 0.80\n"), "a control's line: place, size, hidden")
    expect(text.contains("combo l+r hold 0.6200 0.7000 1.00\n") && text.contains("combo zl+zr turbo-fast 0.6600 0.6200 1.20\n") && text.contains("combo a toggle 0.3000 0.2000 0.90\n"),
           "a combo's line: its buttons, mode, place, size")
    expect(!text.contains("zl ") && !text.contains("menu"), "a control at its default is not written; the menu button is no control of the layout")
    let back = T.read(a)?.layout(device: "iphone", kind: "3d")
    expect(back == lay, "the layout round-trips")
    expect(T.read(a)?.layout(device: "ipad", kind: "3d").isDefault == true && T.read(a)?.layout(device: "iphone", kind: "2d").isDefault == true, "the iPad's and the other kinds' stay the game's own")

    // Another kind and the iPad: written beside it, the stamp's generation going up, nothing else touched
    var two = T.Layout(); two.items["zl"] = T.Item(x: 0.1, y: 0.1)
    T.write(["2d": two], device: "iphone", root: a, stampDevice: "aaaa")
    T.write(["3d": two], device: "ipad", root: a, stampDevice: "aaaa")
    let doc = T.read(a)
    expect(doc?.stamp?.generation == 3 && doc?.layout(device: "iphone", kind: "3d") == lay && doc?.layout(device: "iphone", kind: "2d") == two && doc?.layout(device: "ipad", kind: "3d") == two,
           "layouts by device class and kind, each written alone")
    // Reset: the layout of the game's own again, its section gone
    T.write(["3d": T.Layout()], device: "iphone", root: a, stampDevice: "aaaa")
    let reset = (try? String(contentsOf: a.appendingPathComponent(T.fileName), encoding: .utf8)) ?? ""
    expect(!reset.contains("[iphone 3d]") && reset.contains("[iphone 2d]") && T.read(a)?.layout(device: "iphone", kind: "3d").isDefault == true, "Reset removes the layout")

    // Lenient reading: unknown names, sections and lines skipped; numbers clamped; at most 8 combos; a combo with no known button dropped
    var junk = "# note\nstamp=4 zz\n[iphone tap]\nabxy 1.7 -2 9 hidden\nfoo 0.1 0.1 1\nzr nan 0.5 1\ncombo zl+bogus turbo-slow 0.5 0.5 1\ncombo bogus hold 0.5 0.5 1\ncombo a mash 0.5 0.5 1\n"
    for _ in 0..<10 { junk += "combo b hold 0.5 0.5 1\n" }
    junk += "[pc 3d]\nabxy 0.5 0.5 1\n"
    let j = T.parse(junk), tap = j.layout(device: "iphone", kind: "tap")
    expect(j.stamp == NX18Stamp(generation: 4, device: "zz") && tap.items["abxy"] == T.Item(x: 1, y: 0, scale: 1.6, hidden: true), "a control's numbers clamped to the safe area and the size range")
    expect(tap.items["foo"] == nil && tap.items["zr"] == nil && j.layouts.count == 1, "an unknown control, a number that is none and an unknown section are skipped")
    expect(tap.combos.count == 8 && tap.combos[0] == T.Combo(buttons: 1 << 8, mode: .turboSlow, x: 0.5, y: 0.5, scale: 1), "8 combos at most; unknown buttons and modes dropped")

    // The NX 18 folder: <NX 18>/<title ID>/Controls/touch_layout.txt, the higher stamp wins, the device id breaks a tie
    let tid = "0100abc000def000"
    NX18TouchLayoutSync.lastSeen = nil
    NX18TouchLayoutSync.push(local: a, folder: folder, titleID: tid)
    let inFolder = folder.appendingPathComponent("0100ABC000DEF000/Controls/touch_layout.txt")
    expect(T.readFile(inFolder)?.stamp == T.read(a)?.stamp, "a push puts this game's layout in its title's Controls folder")
    NX18TouchLayoutSync.lastSeen = nil
    expect(NX18TouchLayoutSync.pull(local: b, folder: folder, titleID: tid) && T.read(b) == T.read(a), "another device with none takes the folder's")
    expect(!NX18TouchLayoutSync.pull(local: b, folder: folder, titleID: tid), "the cheap look: nothing changed, no read")
    NX18TouchLayoutSync.lastSeen = nil
    expect(!NX18TouchLayoutSync.pull(local: a, folder: folder, titleID: tid), "an equal stamp is not taken again")
    T.write(["3d": lay], device: "iphone", root: b, stampDevice: "bbbb")   // 5 bbbb
    NX18TouchLayoutSync.push(local: b, folder: folder, titleID: tid)
    NX18TouchLayoutSync.lastSeen = nil
    expect(NX18TouchLayoutSync.pull(local: a, folder: folder, titleID: tid) && T.read(a)?.layout(device: "iphone", kind: "3d") == lay && T.read(a)?.stamp?.device == "bbbb", "the higher generation wins")
    var lower = T.read(a)!; lower.stamp = NX18Stamp(generation: 5, device: "aaab")
    try? T.render(lower).write(to: a.appendingPathComponent(T.fileName), atomically: true, encoding: .utf8)
    NX18TouchLayoutSync.push(local: a, folder: folder, titleID: tid)
    expect(T.readFile(inFolder)?.stamp == NX18Stamp(generation: 5, device: "bbbb"), "a tie goes to the higher device id: the lower one's push is refused")
    NX18TouchLayoutSync.push(local: a, folder: tmp.appendingPathComponent("gone"), titleID: tid)
    expect(!fm.fileExists(atPath: tmp.appendingPathComponent("gone").path), "a folder no longer there is not made again")
    expect(!NX18TouchLayoutSync.pull(local: a, folder: folder, titleID: "0100000000000999"), "another game's title has no layout here")

    // Beam's seed (<App>.app/NX18GameControlsSeed/touch_layout.txt): taken when the app has none or the seed's stamp is higher; never over a newer change made on the device
    let seed = tmp.appendingPathComponent("seed/NX18GameControlsSeed"), app = tmp.appendingPathComponent("app/Controls")
    expect(!T.applySeed(seed, to: app), "no seed in the app: nothing")
    var beamLay = T.Layout(); beamLay.items["abxy"] = T.Item(x: 0.7, y: 0.6, scale: 1.2)
    T.write(["3d": beamLay], device: "iphone", root: seed, stampDevice: "beam")   // 1 beam
    expect(T.applySeed(seed, to: app) && T.read(app)?.layout(device: "iphone", kind: "3d") == beamLay, "an app with none takes Beam's layout")
    expect(!T.applySeed(seed, to: app), "the same seed again (a rebuild with the same file): nothing")
    T.write(["3d": lay], device: "iphone", root: app, stampDevice: "phone")   // 2 phone: the player edits on the phone
    expect(!T.applySeed(seed, to: app) && T.read(app)?.layout(device: "iphone", kind: "3d") == lay, "an older seed never overwrites a newer change on the device")
    T.write(["3d": beamLay], device: "iphone", root: seed, stampDevice: "beam"); T.write(["2d": two], device: "iphone", root: seed, stampDevice: "beam")   // 3 beam
    expect(T.applySeed(seed, to: app) && T.read(app)?.layout(device: "iphone", kind: "2d") == two && T.read(app)?.stamp == NX18Stamp(generation: 3, device: "beam"), "a newer seed (Beam edited it since) is taken whole")
    try? "[iphone 3d]\nabxy 0.5 0.5 1\n".write(to: seed.appendingPathComponent(T.fileName), atomically: true, encoding: .utf8)
    expect(!T.applySeed(seed, to: app), "a seed without a stamp is none")
    return failed
}

// This game's own Controller choices from Beam (<App>.app/NX18GameControlsSeed/controls.txt): the app's saved choices (launcher.<KEY>), once per stamp
@MainActor func checkGameControlsSeed(ios: [Setting], defaults d: UserDefaults) -> Int {
    var failed = 0
    func expect(_ c: Bool, _ what: String) { print((c ? "PASS " : "FAIL ") + what); if !c { failed += 1 } }
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("game-controls-check-" + UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: tmp) }
    let seed = tmp.appendingPathComponent("NX18GameControlsSeed"), root = tmp.appendingPathComponent("game/Controls")
    for k in NX18Controls.keys { d.removeObject(forKey: "launcher." + k) }; d.removeObject(forKey: NX18Controls.gameSeedStampKey)
    expect(NX18Controls.gameSeedFolder == "NX18GameControlsSeed" && !NX18Controls.applyGameSeed(seed, defaults: d), "no seed: nothing")
    func seedWith(_ text: String) { try? fm.createDirectory(at: seed, withIntermediateDirectories: true); try? text.write(to: seed.appendingPathComponent(NX18Controls.fileName), atomically: true, encoding: .utf8) }
    seedWith("DM_PAD_LAYOUT=printed\nDM_STICK_DEAD=0.15\n")
    expect(!NX18Controls.applyGameSeed(seed, defaults: d), "a seed without a stamp is none")
    seedWith("DM_PAD_LAYOUT=printed\nDM_STICK_DEAD=0.15\nstamp=1 beam\n")
    expect(NX18Controls.applyGameSeed(seed, defaults: d) && d.string(forKey: "launcher.DM_PAD_LAYOUT") == "printed" && d.string(forKey: "launcher.DM_STICK_DEAD") == "0.15",
           "Beam's choices become this game's own saved choices")
    let m = LauncherModel(ios, defaults: d, controlsRoot: root)
    expect(m.values["DM_PAD_LAYOUT"] == "printed" && m.values["DM_STICK_DEAD"] == "0.15", "the Gate shows them as this game's own")
    d.set("switch", forKey: "launcher.DM_PAD_LAYOUT")   // the player changes it on the device
    expect(!NX18Controls.applyGameSeed(seed, defaults: d) && d.string(forKey: "launcher.DM_PAD_LAYOUT") == "switch", "the same seed again (a rebuild): the device's change stays")
    seedWith("DM_STICK_SWAP=1\nstamp=2 beam\n")
    expect(NX18Controls.applyGameSeed(seed, defaults: d) && d.string(forKey: "launcher.DM_STICK_SWAP") == "1" && d.object(forKey: "launcher.DM_PAD_LAYOUT") == nil
           && d.object(forKey: "launcher.DM_STICK_DEAD") == nil, "a newer seed is taken whole: a key it leaves out follows the controls for all my games again")
    seedWith("DM_STICK_SWAP=0\nstamp=1 zzzz\n")
    expect(!NX18Controls.applyGameSeed(seed, defaults: d) && d.string(forKey: "launcher.DM_STICK_SWAP") == "1", "an older stamp is never taken")
    for k in NX18Controls.keys { d.removeObject(forKey: "launcher." + k) }; d.removeObject(forKey: NX18Controls.gameSeedStampKey)
    return failed
}
