// Builds, signs, installs, and live-syncs the standalone NX 18 iOS & iPadOS 27 companion Hub and Home Screen widget.
// Supports Route A1 (Xcode paid-team automatic signing with App Group + no-App-Group fallback),
// Route A2 (wildcard certificate + provisioning profile signing), and Route B (unsigned IPA export).
import Foundation
import Observation

struct IOSWidgetSeedGame: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let titleID: String
    let isSwitch2: Bool
    let iconFile: String?
    let heroArtFile: String?
    let lastPlayed: Date?
}

struct IOSWidgetSeedSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let deviceName: String?
    let games: [IOSWidgetSeedGame]
}

struct IOSWidgetPendingGame: Sendable {
    let entry: IOSWidgetSeedGame
    let iconPaths: [String]
    let artPaths: [String]
    let focus: ArtFocus
}

enum IOSWidgetInstaller {
    static var buildRoot: URL {
        Library.defaultFolder.appending(path: "IOSWidgetBuild", directoryHint: .isDirectory)
    }

    /// Resolves and orders games for a target iOS device (or all iOS-installed games for a generic IPA export).
    static func pendingGames(
        for device: DeviceInfo?,
        liveApps: [DeviceApp]?,
        games: [LibraryGame],
        installs: [InstallRecord],
        deviceApps: [String: [DeviceApp]]
    ) -> [IOSWidgetPendingGame] {
        let ordered = HomeShelf.order(games, installs: installs)
        if let device {
            let apps = liveApps ?? deviceApps[device.id] ?? []
            let installedTIDs = Set(apps.compactMap { $0.titleID?.uppercased() })
            let installedGameIDs = Set(installs.filter { $0.deviceID == device.id && !$0.removed }.map(\.gameID))

            var result: [IOSWidgetPendingGame] = []
            var seenTIDs = Set<String>()

            for g in ordered {
                let tid = g.identity?.titleId.uppercased()
                let matchesTID = tid.map { installedTIDs.contains($0) } ?? false
                let matchesRecord = installedGameIDs.contains(g.id)
                guard matchesTID || matchesRecord else { continue }
                let resolvedTID = tid ?? installs.first(where: { $0.deviceID == device.id && $0.gameID == g.id && !$0.removed })?.titleID.uppercased() ?? ""
                guard !resolvedTID.isEmpty else { continue }
                guard seenTIDs.insert(resolvedTID).inserted else { continue }
                result.append(makePending(game: g, titleID: resolvedTID, installs: installs))
            }

            // Include NX 18 apps present on the device that are not tracked in Beam's local library.
            for app in apps {
                guard let tid = app.titleID?.uppercased(), seenTIDs.insert(tid).inserted else { continue }
                let entry = IOSWidgetSeedGame(
                    id: tid,
                    title: app.name?.isEmpty == false ? app.name! : tid,
                    titleID: tid,
                    isSwitch2: tid.hasPrefix("0400"),
                    iconFile: nil,
                    heroArtFile: nil,
                    lastPlayed: nil
                )
                result.append(IOSWidgetPendingGame(entry: entry, iconPaths: [], artPaths: [], focus: .centre))
            }
            return result
        }

        let iosGameIDs = Set(installs.filter { !$0.removed }.map(\.gameID))
        let chosen = iosGameIDs.isEmpty ? ordered : ordered.filter { iosGameIDs.contains($0.id) }
        var seenTIDs = Set<String>()
        return chosen.compactMap { g in
            guard let tid = g.identity?.titleId.uppercased() ?? installs.first(where: { $0.gameID == g.id && !$0.removed })?.titleID.uppercased(),
                  !tid.isEmpty,
                  seenTIDs.insert(tid).inserted else { return nil }
            return makePending(game: g, titleID: tid, installs: installs)
        }
    }

    private static func makePending(game g: LibraryGame, titleID tid: String, installs: [InstallRecord]) -> IOSWidgetPendingGame {
        let iconPaths = [g.icon?.path, g.builtIcon, g.lastBuild?.icon, g.art?.path, g.builtArt].compactMap { $0 }
        let bannerPaths = [g.art?.path, g.builtArt].compactMap { $0 }
            + NXPlayPicture.sources(.banner, titleID: tid).map(\.path)
        let artPaths = bannerPaths + iconPaths
        let entry = IOSWidgetSeedGame(
            id: tid,
            title: g.title,
            titleID: tid,
            isSwitch2: tid.hasPrefix("0400"),
            iconFile: iconPaths.isEmpty ? nil : "\(tid).png",
            heroArtFile: artPaths.isEmpty ? nil : "\(tid).jpg",
            lastPlayed: HomeShelf.lastPlayed(g, installs: installs)
        )
        return IOSWidgetPendingGame(entry: entry, iconPaths: iconPaths, artPaths: artPaths, focus: g.artFocus ?? .centre)
    }

    nonisolated static func writeSeed(
        pending: [IOSWidgetPendingGame],
        deviceName: String?,
        checkoutFolder: URL,
        into seedDir: URL
    ) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: seedDir)
        let iconsDir = seedDir.appending(path: "icons", directoryHint: .isDirectory)
        let heroesDir = seedDir.appending(path: "heroes", directoryHint: .isDirectory)
        try fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: heroesDir, withIntermediateDirectories: true)

        var finalGames: [IOSWidgetSeedGame] = []
        for p in pending.prefix(64) {
            var iconFile: String? = nil
            if let name = p.entry.iconFile, let data = Library.widgetIconPNG(from: p.iconPaths, maxPixels: 180) {
                try data.write(to: iconsDir.appending(path: name), options: .atomic)
                iconFile = name
            }
            var heroFile: String? = nil
            if let name = p.entry.heroArtFile, let data = Library.widgetHeroJPEG(from: p.artPaths, focus: p.focus) {
                try data.write(to: heroesDir.appending(path: name), options: .atomic)
                heroFile = name
            }
            finalGames.append(IOSWidgetSeedGame(
                id: p.entry.id,
                title: p.entry.title,
                titleID: p.entry.titleID,
                isSwitch2: p.entry.isSwitch2,
                iconFile: iconFile,
                heroArtFile: heroFile,
                lastPlayed: p.entry.lastPlayed
            ))
        }

        let fontSource = checkoutFolder.appending(path: "local/fonts/Nintendo_Switch_UI_Font.ttf")
        if fm.fileExists(atPath: fontSource.path) {
            try? fm.copyItem(at: fontSource, to: seedDir.appending(path: "ui_font.ttf"))
        }

        let snapshot = IOSWidgetSeedSnapshot(updatedAt: .now, deviceName: deviceName, games: finalGames)
        let encoded = try JSONEncoder().encode(snapshot)
        try encoded.write(to: seedDir.appending(path: "snapshot.json"), options: .atomic)
    }

    nonisolated static func writeEntitlements(to url: URL, appGroup: String?) throws {
        let dict: [String: Any]
        if let appGroup, !appGroup.isEmpty {
            dict = ["com.apple.security.application-groups": [appGroup]]
        } else {
            dict = [:]
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    nonisolated static func stageTemplate(
        checkoutFolder: URL,
        root: URL,
        pending: [IOSWidgetPendingGame],
        deviceName: String?
    ) async throws {
        let template = checkoutFolder.appending(path: "beam/IOSHub", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard fm.fileExists(atPath: template.appending(path: "project.yml").path) else {
            throw DeviceError.failed("Could not find beam/IOSHub in the NX 18 folder (\(checkoutFolder.path)).")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for item in ["project.yml", "App", "Shared", "Widget"] {
            let src = template.appending(path: item)
            let dst = root.appending(path: item)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
        }

        let x3Src = checkoutFolder.appending(path: "beam/Widget/x3-mark.png")
        let x3Dst = root.appending(path: "x3-mark.png")
        if fm.fileExists(atPath: x3Src.path) {
            try? fm.removeItem(at: x3Dst)
            try fm.copyItem(at: x3Src, to: x3Dst)
        }

        try writeSeed(pending: pending, deviceName: deviceName, checkoutFolder: checkoutFolder, into: root.appending(path: "WidgetSeed", directoryHint: .isDirectory))
        try await generateAppIcon(checkoutFolder: checkoutFolder, assetsDir: root.appending(path: "Assets.xcassets", directoryHint: .isDirectory))
    }

    nonisolated static func generateAppIcon(checkoutFolder: URL, assetsDir: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        let rootContents = assetsDir.appending(path: "Contents.json")
        if !fm.fileExists(atPath: rootContents.path) {
            try Data("{\"info\":{\"author\":\"xcode\",\"version\":1}}\n".utf8).write(to: rootContents)
        }
        let iconSrc = checkoutFolder.appending(path: "docs/images/nx18/nx18-icon-square-1024.png")
        guard fm.fileExists(atPath: iconSrc.path) else { return }
        let appiconset = assetsDir.appending(path: "AppIcon.appiconset", directoryHint: .isDirectory)
        let keyFile = assetsDir.appending(path: ".icon.key")
        let attrs = try? fm.attributesOfItem(atPath: iconSrc.path)
        let key = "\(attrs?[.size] ?? 0)-\(attrs?[.modificationDate] ?? "")"
        if (try? String(contentsOf: keyFile, encoding: .utf8)) == key,
           fm.fileExists(atPath: appiconset.appending(path: "icon.png").path),
           fm.fileExists(atPath: appiconset.appending(path: "icon-tinted.png").path) {
            return
        }
        try fm.createDirectory(at: appiconset, withIntermediateDirectories: true)
        let iconPNG = appiconset.appending(path: "icon.png")
        let darkPNG = appiconset.appending(path: "icon-dark.png")
        let tintedPNG = appiconset.appending(path: "icon-tinted.png")
        _ = try await Tool.run("/usr/bin/sips", ["-s", "format", "png", "-z", "1024", "1024", iconSrc.path, "--out", iconPNG.path])
        try? fm.removeItem(at: darkPNG)
        try? fm.copyItem(at: iconPNG, to: darkPNG)
        _ = try await Tool.run("/usr/bin/sips", ["-m", "/System/Library/ColorSync/Profiles/Generic Gray Gamma 2.2 Profile.icc", iconPNG.path, "--out", tintedPNG.path])
        _ = try await Tool.run("/usr/bin/sips", ["-m", "/System/Library/ColorSync/Profiles/sRGB Profile.icc", tintedPNG.path, "--out", tintedPNG.path])
        let manifest = """
        {"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"},{"appearances":[{"appearance":"luminosity","value":"dark"}],"filename":"icon-dark.png","idiom":"universal","platform":"ios","size":"1024x1024"},{"appearances":[{"appearance":"luminosity","value":"tinted"}],"filename":"icon-tinted.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
        """
        try Data(manifest.utf8).write(to: appiconset.appending(path: "Contents.json"))
        try Data(key.utf8).write(to: keyFile)
    }

    nonisolated static func runXcodeGen(in root: URL, bundleID: String, teamID: String, appGroup: String, buildNumber: String) async throws {
        try writeEntitlements(to: root.appending(path: "Gen/NX18Hub.entitlements"), appGroup: appGroup.isEmpty ? nil : appGroup)
        try writeEntitlements(to: root.appending(path: "Gen/NX18IOSWidget.entitlements"), appGroup: appGroup.isEmpty ? nil : appGroup)
        let xcodegen = ["/opt/homebrew/bin/xcodegen", "/usr/local/bin/xcodegen"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/xcodegen"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xcodegen)
        p.arguments = ["generate", "-q"]
        p.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["NX18_HUB_BUNDLE_ID"] = bundleID
        env["NX18_TEAM_ID"] = teamID
        env["NX18_APP_GROUP"] = appGroup
        env["NX18_BUILD_NUMBER"] = buildNumber
        p.environment = env
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw DeviceError.failed("xcodegen failed for NX18Hub: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    nonisolated static func hubBundleID(on deviceApps: [DeviceApp]) -> String? {
        deviceApps.first(where: { $0.bundleID.hasPrefix("org.nx18.") && $0.bundleID.hasSuffix(".hub") })?.bundleID
    }

    nonisolated static func stripMemoryEntitlements(from dict: [String: Any], bundleID: String, teamID: String) -> [String: Any] {
        var out = dict
        out.removeValue(forKey: MemoryEntitlements.iml)
        out.removeValue(forKey: MemoryEntitlements.eva)
        out["application-identifier"] = "\(teamID).\(bundleID)"
        return out
    }
}

@Observable @MainActor final class IOSWidgetManager {
    static let shared = IOSWidgetManager()

    var isWorking = false
    var statusText = ""
    var lastMessage: String?
    var lastSucceeded = true

    private init() {}

    func installOnDevice(_ device: DeviceInfo, library: Library) async {
        guard !isWorking else { return }
        isWorking = true
        lastMessage = nil
        defer { isWorking = false; statusText = "" }

        let cert = library.certificateSigner()
        let team = library.settings.team
        guard cert != nil || team != nil else {
            lastSucceeded = false
            lastMessage = DeviceError.noTeam.errorDescription
            return
        }
        if cert == nil && team?.free == true {
            lastSucceeded = false
            lastMessage = "A paid Apple Developer account (or wildcard certificate) is recommended for the companion widget app."
            return
        }
        if device.developerMode == false {
            lastSucceeded = false
            lastMessage = DeviceError.developerModeOff(device.name).errorDescription
            return
        }

        do {
            statusText = "Checking games on \(device.name)…"
            let liveApps = try await DeviceCtl.apps(on: device.id)
            library.setDeviceApps(liveApps, on: device.id)

            let pending = IOSWidgetInstaller.pendingGames(
                for: device,
                liveApps: liveApps,
                games: library.games,
                installs: library.installs,
                deviceApps: library.deviceApps
            )
            let root = IOSWidgetInstaller.buildRoot
            let checkoutFolder = library.settings.checkout.folder
            let buildNumber = String(Int(Date.now.timeIntervalSince1970) % 100_000_000)

            statusText = "Preparing widget artwork (\(pending.count) game\(pending.count == 1 ? "" : "s"))…"
            try await IOSWidgetInstaller.stageTemplate(
                checkoutFolder: checkoutFolder,
                root: root,
                pending: pending,
                deviceName: device.name
            )

            let appToInstall: URL
            var note = ""

            if let cert {
                guard cert.profile.wildcard else {
                    throw DeviceError.signing("The selected profile \"\(cert.profile.name)\" is not a wildcard profile, so it cannot sign both the Hub app and its widget extension. Switch Sign with to your Apple account in Xcode or pick a wildcard profile.")
                }
                let hubID = "org.nx18.\(XcodeSigning.teamTag(XcodeTeam(id: cert.profile.teamID, name: cert.profile.name, free: false))).hub"
                statusText = "Building NX 18 Widget…"
                try await IOSWidgetInstaller.runXcodeGen(in: root, bundleID: hubID, teamID: "", appGroup: "", buildNumber: buildNumber)
                let dd = root.appending(path: "dd-unsigned")
                let build = try await Tool.run("/usr/bin/xcrun", [
                    "xcodebuild", "-project", root.appending(path: "NX18Hub.xcodeproj").path,
                    "-scheme", "NX18Hub", "-configuration", "Release",
                    "-destination", "generic/platform=iOS",
                    "-derivedDataPath", dd.path,
                    "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=",
                    "build",
                ])
                guard build.code == 0 else {
                    throw DeviceError.signing(XcodeSigning.signingMessage(build.out + build.err))
                }
                let builtApp = dd.appending(path: "Build/Products/Release-iphoneos/NX18Hub.app")
                let work = root.appending(path: "resign")
                try? FileManager.default.removeItem(at: work)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let copy = work.appending(path: "NX18Hub.app")
                try FileManager.default.copyItem(at: builtApp, to: copy)

                statusText = "Signing NX 18 Widget…"
                let kc = try await BeamKeychain.ready()
                let widgetAppex = copy.appending(path: "PlugIns/NX18IOSWidget.appex")
                try await signBundle(widgetAppex, bundleID: "\(hubID).widget", identity: cert.identity, profile: cert.profile, keychain: kc, tempDir: work, entName: "widget.entitlements")
                try await signBundle(copy, bundleID: hubID, identity: cert.identity, profile: cert.profile, keychain: kc, tempDir: work, entName: "hub.entitlements")
                appToInstall = copy
                note = " (bundled snapshot)"
            } else if let team {
                let tag = XcodeSigning.teamTag(team)
                let hubID = "org.nx18.\(tag).hub"
                let groupID = "group.org.nx18.\(tag)"
                let dd = root.appending(path: "dd-xcode")
                statusText = "Building & signing for \(device.name)…"
                try await IOSWidgetInstaller.runXcodeGen(in: root, bundleID: hubID, teamID: team.id, appGroup: groupID, buildNumber: buildNumber)
                var res = try await Tool.run("/usr/bin/xcrun", [
                    "xcodebuild", "-project", root.appending(path: "NX18Hub.xcodeproj").path,
                    "-scheme", "NX18Hub", "-configuration", "Release",
                    "-destination", "id=\(device.udid ?? device.id)",
                    "-derivedDataPath", dd.path,
                    "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                    "DEVELOPMENT_TEAM=\(team.id)", "CODE_SIGN_STYLE=Automatic",
                    "build",
                ])
                if res.code != 0 {
                    // Fallback without App Group if automatic provisioning rejects group creation.
                    statusText = "Retrying without App Group…"
                    try await IOSWidgetInstaller.runXcodeGen(in: root, bundleID: hubID, teamID: team.id, appGroup: "", buildNumber: buildNumber)
                    res = try await Tool.run("/usr/bin/xcrun", [
                        "xcodebuild", "-project", root.appending(path: "NX18Hub.xcodeproj").path,
                        "-scheme", "NX18Hub", "-configuration", "Release",
                        "-destination", "id=\(device.udid ?? device.id)",
                        "-derivedDataPath", dd.path,
                        "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                        "DEVELOPMENT_TEAM=\(team.id)", "CODE_SIGN_STYLE=Automatic",
                        "build",
                    ])
                    note = " (bundled snapshot)"
                } else {
                    note = " (live sync enabled)"
                }
                guard res.code == 0 else {
                    throw DeviceError.signing(XcodeSigning.signingMessage(res.out + res.err, teamID: team.id, teamName: team.name))
                }
                appToInstall = dd.appending(path: "Build/Products/Release-iphoneos/NX18Hub.app")
            } else {
                throw DeviceError.noTeam
            }

            statusText = "Installing on \(device.name)…"
            try await DeviceCtl.install(appToInstall, on: device.id)
            library.reconcileDeviceApps(on: device.id)
            lastSucceeded = true
            lastMessage = "Installed NX 18 Widget on \(device.name) with \(pending.count) game\(pending.count == 1 ? "" : "s")\(note)."
        } catch {
            lastSucceeded = false
            lastMessage = error.localizedDescription
        }
    }

    func exportIPA(library: Library, to destination: URL) async {
        guard !isWorking else { return }
        isWorking = true
        lastMessage = nil
        defer { isWorking = false; statusText = "" }

        do {
            let pending = IOSWidgetInstaller.pendingGames(
                for: nil,
                liveApps: nil,
                games: library.games,
                installs: library.installs,
                deviceApps: library.deviceApps
            )
            let root = IOSWidgetInstaller.buildRoot
            let buildNumber = String(Int(Date.now.timeIntervalSince1970) % 100_000_000)

            statusText = "Preparing widget IPA (\(pending.count) game\(pending.count == 1 ? "" : "s"))…"
            try await IOSWidgetInstaller.stageTemplate(
                checkoutFolder: library.settings.checkout.folder,
                root: root,
                pending: pending,
                deviceName: nil
            )
            try await IOSWidgetInstaller.runXcodeGen(in: root, bundleID: "org.nx18.hub", teamID: "", appGroup: "", buildNumber: buildNumber)
            let dd = root.appending(path: "dd-unsigned")
            statusText = "Building unsigned Widget IPA…"
            let res = try await Tool.run("/usr/bin/xcrun", [
                "xcodebuild", "-project", root.appending(path: "NX18Hub.xcodeproj").path,
                "-scheme", "NX18Hub", "-configuration", "Release",
                "-destination", "generic/platform=iOS",
                "-derivedDataPath", dd.path,
                "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=",
                "build",
            ])
            guard res.code == 0 else {
                throw DeviceError.signing(XcodeSigning.signingMessage(res.out + res.err))
            }
            let builtApp = dd.appending(path: "Build/Products/Release-iphoneos/NX18Hub.app")
            let stage = root.appending(path: "ipa-stage")
            try? FileManager.default.removeItem(at: stage)
            let payload = stage.appending(path: "Payload", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: builtApp, to: payload.appending(path: "NX18Hub.app"))
            try? FileManager.default.removeItem(at: destination)
            let zip = try await Tool.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", payload.path, destination.path])
            try? FileManager.default.removeItem(at: stage)
            guard zip.code == 0 else {
                throw DeviceError.failed("Could not zip Widget IPA: \(zip.err)")
            }
            lastSucceeded = true
            lastMessage = "Exported \(destination.lastPathComponent) with \(pending.count) game\(pending.count == 1 ? "" : "s")."
        } catch {
            lastSucceeded = false
            lastMessage = error.localizedDescription
        }
    }

    private func signBundle(_ bundle: URL, bundleID: String, identity: SigningIdentity, profile: Profile, keychain: URL, tempDir: URL, entName: String) async throws {
        let infoURL = bundle.appending(path: "Info.plist")
        guard var plist = (try? PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil)) as? [String: Any] else {
            throw DeviceError.signing("Missing Info.plist in \(bundle.lastPathComponent).")
        }
        plist["CFBundleIdentifier"] = bundleID
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: infoURL)
        let embedded = bundle.appending(path: "embedded.mobileprovision")
        try? FileManager.default.removeItem(at: embedded)
        try FileManager.default.copyItem(at: profile.file, to: embedded)
        let entURL = tempDir.appending(path: entName)
        let entDict = IOSWidgetInstaller.stripMemoryEntitlements(from: profile.signingEntitlements(bundleID: bundleID), bundleID: bundleID, teamID: profile.teamID)
        try PropertyListSerialization.data(fromPropertyList: entDict, format: .xml, options: 0).write(to: entURL)
        let r = try await Tool.run("/usr/bin/codesign", [
            "-f", "-s", identity.id, "--keychain", keychain.path,
            "--timestamp=none", "--generate-entitlement-der",
            "--entitlements", entURL.path, bundle.path,
        ])
        guard r.code == 0 else {
            throw DeviceError.signing("Signing \(bundle.lastPathComponent) failed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Best-effort live push of updated library metadata & artwork to any connected device that already has NX18Hub installed.
    static func syncConnectedDevicesInBackground(library: Library) {
        let targets: [(device: DeviceInfo, hubID: String, pending: [IOSWidgetPendingGame])] = library.devices.compactMap { d in
            guard d.connected, let apps = library.deviceApps[d.id], let hubID = IOSWidgetInstaller.hubBundleID(on: apps) else { return nil }
            let pending = IOSWidgetInstaller.pendingGames(for: d, liveApps: apps, games: library.games, installs: library.installs, deviceApps: library.deviceApps)
            return (d, hubID, pending)
        }
        guard !targets.isEmpty else { return }
        let checkout = library.settings.checkout.folder
        Task.detached(priority: .utility) {
            for t in targets {
                let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-ioswidget-\(UUID().uuidString)", directoryHint: .isDirectory)
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard (try? IOSWidgetInstaller.writeSeed(pending: t.pending, deviceName: t.device.name, checkoutFolder: checkout, into: tmp)) != nil else { continue }
                try? await DeviceCtl.copyFile(tmp, of: t.hubID, on: t.device.id, to: "Documents/NX18Widget")
                if t.hubID.hasPrefix("org.nx18.") && t.hubID.hasSuffix(".hub") {
                    let groupID = "group." + t.hubID.dropLast(4)
                    _ = try? await DeviceCtl.json([
                        "device", "copy", "to", "--device", t.device.id,
                        "--domain-type", "appGroupDataContainer", "--domain-identifier", groupID,
                        "--source", tmp.path, "--destination", "NX18Widget",
                    ])
                }
            }
        }
    }
}
