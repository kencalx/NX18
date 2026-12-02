// A game's own controls in Beam (BeamGameControls.swift, TouchLayoutCanvas.swift): the canvas places the controls by TouchLayout.h itself, as the phone does; the editor's edits
// (move, snap, resize, hide, undo, reset, combos up to 8) write the phone's file; this game's own Controller choices replace the file's; the seed carries only stamped files;
// the NX 18 folder's newer touch layout comes first. Temporary folders stand in for Beam's folder and iCloud Drive. The file's rules on the app side (applySeed,
// applyGameSeed) run in dm/ios/tests/launcher_storage_check.swift
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite(.serialized) struct BeamGameControlsTests {
    init() { UserDefaults.standard.register(defaults: [NX18Profile.deviceKey: "testmac"]) }   // the stamps' device id, in memory: no preferences written
    func temp(_ n: String) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "beam-game-controls-\(n)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func theCanvasPlacesTheControlsAsThePhone() {
        // The iPhone 18 Pro Max in landscape (2868 x 1320 pixels at 3x): u = 1 (440 / 430 capped at 1.3 is 1.023...), the ABXY diamond 81 x 82 u in from the corner rectangle's
        // bottom right, ZL 44 x 40 u in from the safe area's top left: DmGamepad.m's numbers
        let s = TouchDeviceShape.iPhoneProMax, g = s.geo
        #expect(s.width * 3 == 2868 && s.height * 3 == 1320 && s.device == "iphone")
        #expect(abs(g.u - 440.0 / 430.0) < 1e-9)
        let abxy = tl_default_center(Int32(TL_ABXY), g), zl = tl_default_center(Int32(TL_ZL), g)
        #expect(abs(abxy.x - (s.width - s.right * TL_CORNER_IN - 81 * g.u)) < 1e-9 && abs(abxy.y - (s.height - s.bottom - 82 * g.u)) < 1e-9)
        #expect(abs(zl.x - (s.left + 44 * g.u)) < 1e-9 && abs(zl.y - (s.top + 40 * g.u)) < 1e-9)
        for (i, name) in NX18TouchLayout.items.enumerated() { #expect(String(cString: tl_default_at(Int32(i)).name) == name, "TouchLayout.h and TouchLayout.swift name \(name) alike") }
        #expect(TouchDeviceShape.of(model: "iPhone 18 Pro Max")?.device == "iphone" && TouchDeviceShape.of(model: "iPad Pro 13-inch (M4)") == .iPad13 && TouchDeviceShape.of(model: "iPad Air 11-inch (M3)") == .iPad11)
        #expect(TouchDeviceShape.of(model: "Apple TV") == nil, "a device whose screen Beam does not know: the picks")
    }

    @Test func editsWriteThePhonesFile() throws {
        let root = try temp("root"); defer { try? FileManager.default.removeItem(at: root) }
        let ed = TouchLayoutEditing(shape: .iPhoneProMax, doc: NX18TouchLayout.Doc())
        #expect(ed.targets.contains(.item(Int(TL_DPAD))) && ed.changed.isEmpty, "3D: the D-pad is drawn; nothing changed yet")
        let abxy = TouchTarget.item(Int(TL_ABXY))
        ed.remember(); ed.setCenter(abxy, CGPoint(x: 700, y: 300)); ed.resize(abxy, by: 0.2); ed.toggleHidden(.item(Int(TL_DPAD)))
        let p = ed.layout.item("abxy")
        #expect(p.scale == 1.2 && p.x != nil && ed.layout.item("dpad").hidden)
        ed.undo()
        #expect(!ed.layout.item("dpad").hidden, "Undo steps back one change")
        ed.put(NX18TouchLayout.Combo(buttons: 1 << 8 | 1 << 9, mode: .turboFast), editing: nil)
        #expect(ed.layout.combos.count == 1 && ed.selected == .combo(0) && ed.layout.combos[0].x == 0.5)
        for _ in 0..<10 { ed.put(NX18TouchLayout.Combo(buttons: 1, mode: .hold), editing: nil) }
        #expect(ed.layout.combos.count == NX18TouchLayout.maxCombos, "8 combos at most")
        ed.switchKind(0)
        #expect(!ed.targets.contains(.item(Int(TL_DPAD))), "2D: no D-pad, as on the phone")
        ed.switchKind(1)
        #expect(BeamGameControls.saveTouch(ed.changed, titleID: "0100abc000def000", root: root, folder: nil))
        let doc = NX18TouchLayout.read(root)
        #expect(doc?.layout(device: "iphone", kind: "3d") == ed.layout && doc?.stamp?.generation == 1 && doc?.layout(device: "ipad", kind: "3d").isDefault == true)
        ed.markSaved(); ed.reset()
        #expect(ed.layout.isDefault && ed.changed.keys.sorted() == ["iphone 3d"], "Reset: the game's layout, one change to write")
        ed.shape = .iPad13
        #expect(ed.key == "ipad 3d" && ed.layout.isDefault, "the iPad's layouts are its own")
    }

    @Test func snappingLinesUpWithTheMidline() {
        let ed = TouchLayoutEditing(shape: .iPhoneProMax, doc: NX18TouchLayout.Doc())
        let mid = ed.geo.safe.midX, q = ed.snapped(CGPoint(x: mid + 5, y: 200), moving: .item(Int(TL_ABXY)))
        #expect(q.x == mid && ed.guideX == Double(mid), "within 8 points of the midline: on it, with its line")
    }

    @Test func ownChoicesReplaceTheFile() throws {
        let root = try temp("own"); defer { try? FileManager.default.removeItem(at: root) }
        #expect(BeamGameControls.saveChoices(["DM_PAD_LAYOUT": "printed", "DM_FOO": "1"], root: root, device: "mac"))
        #expect(NX18Controls.read(root)?.values == ["DM_PAD_LAYOUT": "printed"] && NX18Controls.read(root)?.stamp == NX18Stamp(generation: 1, device: "mac"))
        #expect(!BeamGameControls.saveChoices(["DM_PAD_LAYOUT": "printed"], root: root, device: "mac"), "no change: no new stamp")
        #expect(BeamGameControls.saveChoices([:], root: root, device: "mac") && NX18Controls.read(root)?.values == [:] && NX18Controls.read(root)?.stamp?.generation == 2,
                "every choice back to the controls for all my games: an empty file with a newer stamp, so the app follows them again")
    }

    @Test func theSeedCarriesOnlyStampedFiles() throws {
        let root = try temp("root"), out = try temp("out"); defer { [root, out].forEach { try? FileManager.default.removeItem(at: $0) } }
        let dir = out.appending(path: NX18Controls.gameSeedFolder)
        #expect(!BeamGameControls.writeSeed(from: root, to: dir) && !FileManager.default.fileExists(atPath: dir.path), "nothing edited: no seed")
        var l = NX18TouchLayout.Layout(); l.items["zl"] = .init(x: 0.1, y: 0.1)
        NX18TouchLayout.write(["3d": l], device: "iphone", root: root, stampDevice: "mac")
        #expect(BeamGameControls.writeSeed(from: root, to: dir))
        #expect(NX18TouchLayout.read(dir) == NX18TouchLayout.read(root) && NX18Controls.read(dir) == nil, "the touch layout alone")
        BeamGameControls.saveChoices(["DM_STICK_SWAP": "1"], root: root, device: "mac")
        #expect(BeamGameControls.writeSeed(from: root, to: dir) && NX18Controls.read(dir)?.values == ["DM_STICK_SWAP": "1"])
        let app = try temp("app")
        defer { try? FileManager.default.removeItem(at: app) }
        #expect(BeamGameControls.copySeed(dir, into: app) && NX18TouchLayout.read(app.appending(path: NX18Controls.gameSeedFolder)) == NX18TouchLayout.read(root), "the certificate route's copy")
    }

    @Test func theFoldersNewerLayoutComesFirst() async throws {
        let base = try temp("base"), folder = try temp("folder"); defer { [base, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let tid = "0100ABC000DEF000", root = BeamGameControls.root(titleID: tid, base: base)
        var phone = NX18TouchLayout.Layout(); phone.items["abxy"] = .init(x: 0.8, y: 0.7)
        NX18TouchLayout.write(["3d": phone], device: "iphone", root: NX18TouchLayout.folderDir(folder, titleID: tid), stampDevice: "phone")   // 1 phone, on the phone
        #expect(await BeamGameControls.lookAtFolder(titleID: tid, root: root, folder: folder, budget: 5))
        #expect(NX18TouchLayout.read(root)?.layout(device: "iphone", kind: "3d") == phone, "the page opens on the phone's layout")
        var mine = phone; mine.items["abxy"] = .init(x: 0.5, y: 0.5)
        BeamGameControls.saveTouch(["iphone 3d": mine], titleID: tid, root: root, folder: nil)   // 2 testmac, Beam only (the folder away)
        #expect(!(await BeamGameControls.lookAtFolder(titleID: tid, root: root, folder: folder, budget: 5)))
        #expect(NX18TouchLayout.readFile(NX18TouchLayout.folderDir(folder, titleID: tid).appending(path: NX18TouchLayout.fileName))?.layout(device: "iphone", kind: "3d") == mine,
                "Beam's newer copy goes to the folder at the next look")
        #expect(!(await BeamGameControls.lookAtFolder(titleID: tid, root: root, folder: nil)), "no NX 18 folder in Beam: no sync")
    }
}
