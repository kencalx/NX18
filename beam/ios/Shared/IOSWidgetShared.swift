// Shared data model, dual-path snapshot store, Switch 2 x Liquid Glass X3.0 theme tokens,
// vector NX 18 mark, and AppIntent configuration compiled into NX18BeamIOS, NX18IOSWidget,
// and NX18BuildActivity.
import AppIntents
import CoreText
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

// MARK: - Snapshot Contract

enum IOSInstallKind: String, Codable, Sendable, Equatable, CaseIterable {
    case cartridge
    case separate

    var badgeTitle: String {
        switch self {
        case .cartridge: return "In Beam"
        case .separate: return "Separate App"
        }
    }
}

struct IOSWidgetGame: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let titleID: String
    let isSwitch2: Bool
    let installKind: IOSInstallKind
    let iconFile: String?
    let heroArtFile: String?
    let lastPlayed: Date?

    init(
        id: String,
        title: String,
        titleID: String,
        isSwitch2: Bool,
        installKind: IOSInstallKind = .cartridge,
        iconFile: String?,
        heroArtFile: String?,
        lastPlayed: Date?
    ) {
        self.id = id
        self.title = title
        self.titleID = titleID
        self.isSwitch2 = isSwitch2
        self.installKind = installKind
        self.iconFile = iconFile
        self.heroArtFile = heroArtFile
        self.lastPlayed = lastPlayed
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, titleID, isSwitch2, installKind, iconFile, heroArtFile, lastPlayed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        titleID = try c.decode(String.self, forKey: .titleID)
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? false
        installKind = try c.decodeIfPresent(IOSInstallKind.self, forKey: .installKind) ?? .cartridge
        iconFile = try c.decodeIfPresent(String.self, forKey: .iconFile)
        heroArtFile = try c.decodeIfPresent(String.self, forKey: .heroArtFile)
        lastPlayed = try c.decodeIfPresent(Date.self, forKey: .lastPlayed)
    }

    /// Deep link used by the Home Screen Widget:
    /// - `.cartridge` -> `nx18beam://play/<TITLE_ID>` (direct boot inside Beam, zero bounce)
    /// - `.separate`  -> `nx18beam://relay/<TITLE_ID>` (Beam relays straight to `nx18-<id>://play`)
    var widgetTapURL: URL? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { return nil }
        switch installKind {
        case .cartridge:
            return URL(string: "nx18beam://play/\(tid)")
        case .separate:
            return URL(string: "nx18beam://relay/\(tid)")
        }
    }

    /// Deep link that opens the game's settings / Gate inside Beam or relays for separate apps.
    var widgetLaunchURL: URL? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { return nil }
        switch installKind {
        case .cartridge:
            return URL(string: "nx18beam://play/\(tid)?gate=1")
        case .separate:
            return URL(string: "nx18beam://relay/\(tid)")
        }
    }

    func directSeparateAppURL(directPlay: Bool) -> URL? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { return nil }
        return URL(string: directPlay ? "nx18-\(tid.lowercased())://play" : "nx18-\(tid.lowercased())://")
    }
}

struct IOSWidgetSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let deviceName: String?
    let games: [IOSWidgetGame]

    var lastThreePlayedGames: [IOSWidgetGame] {
        Array(
            games
                .filter { $0.lastPlayed != nil }
                .sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
                .prefix(3)
        )
    }
}

enum IOSWidgetFriendPresence: String, Codable, Sendable, Equatable {
    case inGame
    case online
    case offline
}

struct IOSWidgetFriend: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let friendCode: String
    let displayName: String
    let initials: String
    let presence: IOSWidgetFriendPresence
    let currentTitleID: String?
    let currentGameName: String?
    let unreadCount: Int
    let lastSeen: Date?

    var statusLine: String {
        switch presence {
        case .inGame:
            if let game = currentGameName, !game.isEmpty {
                return "Playing \(game)"
            }
            return "In Game"
        case .online:
            return "Online"
        case .offline:
            return "Offline"
        }
    }

    var deepLinkURL: URL? {
        URL(string: "nx18beam://friends/\(friendCode)")
    }
}

struct IOSWidgetFriendsSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let myDisplayName: String
    let myFriendCode: String
    let onlineCount: Int
    let inGameCount: Int
    let unreadTotal: Int
    let pendingRequestsCount: Int
    let friends: [IOSWidgetFriend]

    func hasSameContent(as other: IOSWidgetFriendsSnapshot) -> Bool {
        myDisplayName == other.myDisplayName
            && myFriendCode == other.myFriendCode
            && onlineCount == other.onlineCount
            && inGameCount == other.inGameCount
            && unreadTotal == other.unreadTotal
            && pendingRequestsCount == other.pendingRequestsCount
            && friends == other.friends
    }
}

// MARK: - Dual-Path Snapshot Store (App Group -> Documents -> Bundled WidgetSeed)

enum IOSWidgetStore {
    static let widgetKind = "NX18IOSGamesWidget"
    static let friendsWidgetKind = "NX18IOSFriendsWidget"
    static let folderName = "NX18Widget"
    static let snapshotFileName = "snapshot.json"
    static let friendsSnapshotFileName = "friends_snapshot.json"
    static let fontFileName = "ui_font.ttf"

    private static var appGroupID: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "NX18AppGroup") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    static func appGroupDirectory() -> URL? {
        guard let group = appGroupID,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return container.appending(path: folderName, directoryHint: .isDirectory)
    }

    static func documentsDirectory() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appending(path: folderName, directoryHint: .isDirectory)
    }

    static func seedDirectory() -> URL? {
        Bundle.main.url(forResource: "WidgetSeed", withExtension: nil)
    }

    private static func snapshot(in dir: URL) -> IOSWidgetSnapshot? {
        let url = dir.appending(path: snapshotFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(IOSWidgetSnapshot.self, from: data) {
            return decoded
        }
        return try? JSONDecoder().decode(IOSWidgetSnapshot.self, from: data)
    }

    /// Selects the newest readable snapshot across App Group, Documents/NX18Widget, and bundled WidgetSeed.
    static func activeDirectory() -> URL? {
        let candidates = [appGroupDirectory(), documentsDirectory(), seedDirectory()].compactMap { $0 }
        var bestDir: URL?
        var bestDate: Date = .distantPast
        for dir in candidates {
            if let snap = snapshot(in: dir) {
                if bestDir == nil || snap.updatedAt > bestDate {
                    bestDir = dir
                    bestDate = snap.updatedAt
                }
            }
        }
        return bestDir ?? seedDirectory()
    }

    static func read() -> IOSWidgetSnapshot? {
        guard let dir = activeDirectory() else { return nil }
        return snapshot(in: dir)
    }

    private static func friendsSnapshot(in dir: URL) -> IOSWidgetFriendsSnapshot? {
        let url = dir.appending(path: friendsSnapshotFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(IOSWidgetFriendsSnapshot.self, from: data) {
            return decoded
        }
        return try? JSONDecoder().decode(IOSWidgetFriendsSnapshot.self, from: data)
    }

    static func readFriends() -> IOSWidgetFriendsSnapshot? {
        let candidates = [appGroupDirectory(), documentsDirectory()].compactMap { $0 }
        var best: IOSWidgetFriendsSnapshot?
        for dir in candidates {
            if let snap = friendsSnapshot(in: dir) {
                if best == nil || snap.updatedAt > best!.updatedAt {
                    best = snap
                }
            }
        }
        return best
    }

    static func writeFriends(_ snapshot: IOSWidgetFriendsSnapshot) {
        guard let docs = documentsDirectory() else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        if let existing = friendsSnapshot(in: docs), existing.hasSameContent(as: snapshot) {
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        let docsURL = docs.appending(path: friendsSnapshotFileName)
        try? data.write(to: docsURL, options: .atomic)
        if let groupDir = appGroupDirectory() {
            try? fm.createDirectory(at: groupDir, withIntermediateDirectories: true)
            try? data.write(to: groupDir.appending(path: friendsSnapshotFileName), options: .atomic)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: friendsWidgetKind)
    }

    private struct AssetSourceStamp: Codable, Equatable, Sendable {
        let srcPath: String
        let srcSize: Int64
        let srcMtime: TimeInterval
        let maxPixelSize: Int
    }

    static let assetsMetaFileName = "assets_meta.json"
    static let widgetIconMaxPixels = 180
    static let widgetHeroMaxPixels = 640

    private static func readAssetsMeta(in dir: URL) -> [String: AssetSourceStamp] {
        let url = dir.appending(path: assetsMetaFileName)
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: AssetSourceStamp].self, from: data)) ?? [:]
    }

    private static func writeAssetsMeta(_ meta: [String: AssetSourceStamp], in dir: URL) {
        let url = dir.appending(path: assetsMetaFileName)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(meta) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func sourceStamp(for url: URL, maxPixelSize: Int) -> AssetSourceStamp? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return AssetSourceStamp(
            srcPath: url.standardizedFileURL.path,
            srcSize: size,
            srcMtime: mtime,
            maxPixelSize: maxPixelSize
        )
    }

    private static func destinationIsValid(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return size > 0
    }

    /// Writes a downscaled thumbnail using ImageIO without caching the full bitmap immediately.
    private static func writeDownscaledAsset(from src: URL, to dst: URL, maxPixelSize: Int) -> Bool {
        let fm = FileManager.default
        if let imageSource = CGImageSourceCreateWithURL(src as CFURL, nil),
           CGImageSourceGetCount(imageSource) > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary),
               cgImage.width > 0, cgImage.height > 0 {
                let ext = dst.pathExtension.lowercased()
                let uti: CFString = (ext == "png" ? UTType.png.identifier : UTType.jpeg.identifier) as CFString
                let tmp = dst.deletingLastPathComponent().appending(path: ".\(dst.lastPathComponent).\(UUID().uuidString).tmp")
                defer { try? fm.removeItem(at: tmp) }
                if let dest = CGImageDestinationCreateWithURL(tmp as CFURL, uti, 1, nil) {
                    let props: [CFString: Any] = ext == "png" ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.85]
                    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
                    if CGImageDestinationFinalize(dest) {
                        try? fm.removeItem(at: dst)
                        if (try? fm.moveItem(at: tmp, to: dst)) != nil {
                            return true
                        }
                    }
                }
            }
        }
        // Reject undecodable/corrupt files rather than copying invalid bytes into the WidgetKit container.
        try? fm.removeItem(at: dst)
        return false
    }

    /// Bounded ImageIO downsampled loader for WidgetKit so large assets never trigger jetsam.
    static func loadDownsampledImage(from url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    static func write(_ snapshot: IOSWidgetSnapshot, iconSources: [String: URL] = [:], heroSources: [String: URL] = [:]) {
        guard let docs = documentsDirectory() else { return }
        let fm = FileManager.default
        let iconsDir = docs.appending(path: "icons", directoryHint: .isDirectory)
        let heroesDir = docs.appending(path: "heroes", directoryHint: .isDirectory)
        try? fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: heroesDir, withIntermediateDirectories: true)

        var oldMeta = readAssetsMeta(in: docs)
        var newMeta: [String: AssetSourceStamp] = [:]
        var didChangeAssets = false

        func syncAssets(_ sources: [String: URL], into dir: URL, kind: String, maxPixelSize: Int) {
            var keepNames = Set<String>()
            for (name, src) in sources {
                keepNames.insert(name)
                let dst = dir.appending(path: name)
                let metaKey = "\(kind)/\(name)"
                if src.standardizedFileURL == dst.standardizedFileURL {
                    if let stamp = sourceStamp(for: src, maxPixelSize: maxPixelSize) {
                        newMeta[metaKey] = stamp
                    }
                    continue
                }
                guard fm.fileExists(atPath: src.path),
                      let stamp = sourceStamp(for: src, maxPixelSize: maxPixelSize) else {
                    continue
                }
                if destinationIsValid(at: dst), oldMeta[metaKey] == stamp {
                    newMeta[metaKey] = stamp
                    continue
                }
                if writeDownscaledAsset(from: src, to: dst, maxPixelSize: maxPixelSize) {
                    newMeta[metaKey] = stamp
                    didChangeAssets = true
                }
            }
            if let existing = try? fm.contentsOfDirectory(atPath: dir.path) {
                for fileName in existing where !fileName.hasPrefix(".") && !keepNames.contains(fileName) {
                    try? fm.removeItem(at: dir.appending(path: fileName))
                    didChangeAssets = true
                }
            }
        }

        syncAssets(iconSources, into: iconsDir, kind: "icons", maxPixelSize: widgetIconMaxPixels)
        syncAssets(heroSources, into: heroesDir, kind: "heroes", maxPixelSize: widgetHeroMaxPixels)

        let metaChanged = oldMeta != newMeta
        if metaChanged {
            writeAssetsMeta(newMeta, in: docs)
        }

        let existingSnap = self.snapshot(in: docs)
        let contentChanged = existingSnap?.deviceName != snapshot.deviceName || existingSnap?.games != snapshot.games
        if !contentChanged && !didChangeAssets {
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: docs.appending(path: snapshotFileName), options: .atomic)
        }
        mirrorDocumentsToAppGroupIfNeeded()
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func iconURL(fileName: String) -> URL? {
        guard let dir = activeDirectory() else { return nil }
        let url = dir.appending(path: "icons", directoryHint: .isDirectory).appending(path: fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func heroArtURL(fileName: String) -> URL? {
        guard let dir = activeDirectory() else { return nil }
        let url = dir.appending(path: "heroes", directoryHint: .isDirectory).appending(path: fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func fontURL() -> URL? {
        let candidates = [activeDirectory(), appGroupDirectory(), documentsDirectory(), seedDirectory()].compactMap { $0 }
        for dir in candidates {
            let url = dir.appending(path: fontFileName)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    static func mirrorDocumentsToAppGroupIfNeeded() {
        guard let docs = documentsDirectory(),
              let groupDir = appGroupDirectory(),
              let docSnap = snapshot(in: docs) else { return }
        if let groupSnap = snapshot(in: groupDir), groupSnap.updatedAt >= docSnap.updatedAt {
            return
        }
        let fm = FileManager.default
        let tmp = groupDir.deletingLastPathComponent().appending(path: ".\(folderName)-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        let backup = groupDir.deletingLastPathComponent().appending(path: ".\(folderName)-old-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fm.copyItem(at: docs, to: tmp)
            if fm.fileExists(atPath: groupDir.path) {
                try fm.moveItem(at: groupDir, to: backup)
            }
            try fm.moveItem(at: tmp, to: groupDir)
            try? fm.removeItem(at: backup)
        } catch {
            try? fm.removeItem(at: tmp)
            if !fm.fileExists(atPath: groupDir.path), fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: groupDir)
            }
        }
    }
}

// MARK: - Optional Local Switch UI Font

enum IOSWidgetFont {
    private static let postScriptName: String? = {
        if let envName = ProcessInfo.processInfo.environment["DM_UI_FONT_NAME"], !envName.isEmpty {
            return envName
        }
        guard let url = IOSWidgetStore.fontURL() else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        guard let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descs.first,
              let name = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
              !name.isEmpty else { return nil }
        return name
    }()

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if let name = postScriptName {
            return .custom(name, fixedSize: size * 0.9)
        }
        return .system(size: size, weight: weight, design: .rounded)
    }
}

// MARK: - Adaptive Theme Tokens (Light / Dark / Clear / Tinted / Vibrant)

struct IOSWidgetTheme {
    let scheme: ColorScheme
    let renderingMode: WidgetRenderingMode

    var isFullColor: Bool { renderingMode == .fullColor }
    var isLight: Bool { scheme == .light && isFullColor }

    static let cyan = Color(red: 0x36 / 255.0, green: 0xD1 / 255.0, blue: 0xF5 / 255.0)
    static let coral = Color(red: 0xF0 / 255.0, green: 0x5A / 255.0, blue: 0x45 / 255.0)
    static let switchRed = Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0)
    static let violet = Color(red: 0x7E / 255.0, green: 0x6B / 255.0, blue: 0xFA / 255.0)

    var accent: Color {
        if !isFullColor { return .primary }
        return isLight ? Color(red: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xB8 / 255.0) : Self.cyan
    }

    var primaryText: Color {
        isFullColor ? (isLight ? Color.black.opacity(0.88) : Color.white.opacity(0.94)) : .primary
    }

    var secondaryText: Color {
        isFullColor ? (isLight ? Color.black.opacity(0.60) : Color.white.opacity(0.72)) : .secondary
    }

    var trayFill: Color {
        if !isFullColor { return Color.primary.opacity(0.08) }
        return isLight ? Color.white.opacity(0.55) : Color.black.opacity(0.38)
    }

    var pillFill: Color {
        if !isFullColor { return Color.primary.opacity(0.12) }
        return isLight ? Color.white.opacity(0.68) : Color.black.opacity(0.42)
    }

    var hairline: Color {
        if !isFullColor { return Color.primary.opacity(0.18) }
        return isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.15)
    }

    var tileBorder: Color {
        if !isFullColor { return Color.primary.opacity(0.22) }
        return isLight ? Color.black.opacity(0.12) : Color.white.opacity(0.16)
    }

    var ringGradient: AngularGradient {
        if !isFullColor {
            return AngularGradient(colors: [.primary.opacity(0.85), .primary.opacity(0.45), .primary.opacity(0.85)], center: .center)
        }
        return AngularGradient(
            colors: [
                Color(red: 0.36, green: 0.85, blue: 1.00),
                Color(red: 0.54, green: 0.44, blue: 0.98),
                Color(red: 0.94, green: 0.46, blue: 0.78),
                Color(red: 0.36, green: 0.85, blue: 1.00),
            ],
            center: .center
        )
    }

    static let x3MarkImage: UIImage? = {
        guard let url = Bundle.main.url(forResource: "x3-mark", withExtension: "png") else { return nil }
        return UIImage(contentsOfFile: url.path)
    }()
}

/// Exact official NX 18 vector mark with true `.destinationOut` cutout `18` digits for Full Color, Dark, Clear, and Tinted modes.
struct WidgetNX18Mark: View {
    let theme: IOSWidgetTheme
    var height: CGFloat = 17

    var body: some View {
        ZStack {
            WidgetNX18MarkShape(part: .cyan)
                .fill(theme.accent)
                .widgetAccentable()
            WidgetNX18MarkShape(part: .coral)
                .fill(theme.isFullColor ? IOSWidgetTheme.coral : Color.primary.opacity(0.62))
            ZStack {
                WidgetNX18MarkShape(part: .pill)
                    .fill(theme.isFullColor ? IOSWidgetTheme.coral : Color.primary.opacity(0.88))
                WidgetNX18MarkShape(part: .digits)
                    .fill(.black, style: FillStyle(eoFill: true))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        }
        .frame(width: height * WidgetNX18MarkShape.aspect, height: height)
        .accessibilityLabel("NX 18")
    }
}

struct WidgetNX18MarkShape: Shape {
    enum Part: Sendable { case cyan, coral, pill, digits }
    let part: Part

    private static let box = CGRect(x: 0, y: -3, width: 377, height: 110)
    static let aspect = box.width / box.height

    private static let nPts: [(CGFloat, CGFloat, CGFloat)] = [
        (0, 104, 4.5), (0, 0, 4.5), (22, 0, 4.0), (87, 75, 1.4), (87, 0, 4.5),
        (108, 0, 4.5), (108, 104, 4.5), (86, 104, 4.0), (21, 29, 1.4), (21, 104, 4.5),
    ]
    private static let xBackPts: [(CGFloat, CGFloat, CGFloat)] = [
        (124, 0, 4.2), (147, 0, 4.2), (221, 104, 4.2), (198, 104, 4.2),
    ]
    private static let xLowPts: [(CGFloat, CGFloat, CGFloat)] = [
        (123, 104, 4.2), (146, 104, 4.2), (166.4, 76.1, 3.8), (155.0, 60.2, 3.8),
    ]
    private static let xCoralPts: [(CGFloat, CGFloat, CGFloat)] = [
        (199, 0, 4.2), (222, 0, 4.2), (190.0, 43.8, 3.8), (178.6, 27.9, 3.8),
    ]
    private static let pillPts: [(CGFloat, CGFloat, CGFloat)] = [
        (250, -3, 16.0), (377, -3, 24.0), (377, 107, 24.0), (250, 107, 16.0), (210, 52, 13.0),
    ]
    private static let onePts: [(CGFloat, CGFloat, CGFloat)] = [
        (275.5, 17.0, 2.2), (289.0, 17.0, 2.2), (289.0, 87.0, 2.2), (275.5, 87.0, 2.2),
        (275.5, 31.0, 1.4), (263.5, 39.2, 2.0), (260.5, 28.0, 2.0),
    ]

    private static func roundedPolygon(_ pts: [(CGFloat, CGFloat, CGFloat)]) -> Path {
        var path = Path()
        let n = pts.count
        for i in 0..<n {
            let p = pts[(i - 1 + n) % n]
            let c = pts[i]
            let q = pts[(i + 1) % n]
            let ux = p.0 - c.0, uy = p.1 - c.1
            let vx = q.0 - c.0, vy = q.1 - c.1
            let lu = (ux * ux + uy * uy).squareRoot()
            let lv = (vx * vx + vy * vy).squareRoot()
            let curr = CGPoint(x: c.0, y: c.1)
            if c.2 <= 0 || lu < 1e-6 || lv < 1e-6 {
                if i == 0 { path.move(to: curr) } else { path.addLine(to: curr) }
                continue
            }
            let dot = Swift.max(-1.0, Swift.min(1.0, (ux / lu) * (vx / lv) + (uy / lu) * (vy / lv)))
            let half = acos(dot) / 2.0
            let t = tan(half)
            if t < 1e-6 {
                if i == 0 { path.move(to: curr) } else { path.addLine(to: curr) }
                continue
            }
            let d = Swift.min(c.2 / t, 0.45 * lu, 0.45 * lv)
            let rEff = d * t
            let a = CGPoint(x: c.0 + (ux / lu) * d, y: c.1 + (uy / lu) * d)
            let b = CGPoint(x: c.0 + (vx / lv) * d, y: c.1 + (vy / lv) * d)
            if i == 0 { path.move(to: a) } else { path.addLine(to: a) }
            path.addArc(tangent1End: curr, tangent2End: b, radius: rEff)
        }
        path.closeSubpath()
        return path
    }

    func path(in rect: CGRect) -> Path {
        let b = Self.box
        let scale = Swift.min(rect.width / b.width, rect.height / b.height)
        let fit = CGAffineTransform(
            translationX: rect.minX + (rect.width - b.width * scale) / 2 - b.minX * scale,
            y: rect.minY + (rect.height - b.height * scale) / 2 - b.minY * scale
        ).scaledBy(x: scale, y: scale)
        var p = Path()
        switch part {
        case .cyan:
            p.addPath(Self.roundedPolygon(Self.nPts))
            p.addPath(Self.roundedPolygon(Self.xBackPts))
            p.addPath(Self.roundedPolygon(Self.xLowPts))
        case .coral:
            p.addPath(Self.roundedPolygon(Self.xCoralPts))
        case .pill:
            p.addPath(Self.roundedPolygon(Self.pillPts))
        case .digits:
            p.addPath(Self.roundedPolygon(Self.onePts))
            var eight = Path()
            eight.move(to: CGPoint(x: 327.5, y: 17))
            eight.addCurve(to: CGPoint(x: 351, y: 34.5), control1: CGPoint(x: 342.5, y: 17), control2: CGPoint(x: 351, y: 24.2))
            eight.addCurve(to: CGPoint(x: 343.5, y: 50.8), control1: CGPoint(x: 351, y: 43), control2: CGPoint(x: 346.5, y: 47.8))
            eight.addCurve(to: CGPoint(x: 354, y: 68.5), control1: CGPoint(x: 350, y: 54.2), control2: CGPoint(x: 354, y: 59.8))
            eight.addCurve(to: CGPoint(x: 327.5, y: 87), control1: CGPoint(x: 354, y: 79.8), control2: CGPoint(x: 343.8, y: 87))
            eight.addCurve(to: CGPoint(x: 301, y: 68.5), control1: CGPoint(x: 311.2, y: 87), control2: CGPoint(x: 301, y: 79.8))
            eight.addCurve(to: CGPoint(x: 311.5, y: 50.8), control1: CGPoint(x: 301, y: 59.8), control2: CGPoint(x: 305, y: 54.2))
            eight.addCurve(to: CGPoint(x: 304, y: 34.5), control1: CGPoint(x: 308.5, y: 47.8), control2: CGPoint(x: 304, y: 43))
            eight.addCurve(to: CGPoint(x: 327.5, y: 17), control1: CGPoint(x: 304, y: 24.2), control2: CGPoint(x: 312.5, y: 17))
            eight.closeSubpath()
            eight.addEllipse(in: CGRect(x: 327.5 - 10.6, y: 35.0 - 8.0, width: 21.2, height: 16.0))
            eight.addEllipse(in: CGRect(x: 327.5 - 12.8, y: 68.0 - 10.2, width: 25.6, height: 20.4))
            p.addPath(eight)
        }
        return p.applying(fit)
    }
}

struct WidgetGameCardGlyph: View {
    let theme: IOSWidgetTheme

    var body: some View {
        Canvas { ctx, sz in
            let lw: CGFloat = 1.4
            let inset = lw / 2
            let rect = CGRect(x: inset, y: inset, width: sz.width - lw, height: sz.height - lw)
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 1.8, style: .continuous), with: .foreground, lineWidth: lw)
            var tri = Path()
            tri.move(to: CGPoint(x: sz.width * 0.28, y: sz.height * 0.61))
            tri.addLine(to: CGPoint(x: sz.width * 0.72, y: sz.height * 0.61))
            tri.addLine(to: CGPoint(x: sz.width * 0.50, y: sz.height * 0.78))
            tri.closeSubpath()
            ctx.fill(tri, with: .foreground)
        }
        .foregroundStyle(theme.accent)
        .widgetAccentable()
        .frame(width: 9, height: 11)
    }
}

// MARK: - AppIntent Configuration (compiled into NX18BeamIOS and NX18IOSWidget)

struct IOSWidgetGameEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Game"
    static let defaultQuery = IOSWidgetGameQuery()

    let id: String
    let title: String
    let iconFile: String?

    var displayRepresentation: DisplayRepresentation {
        if let iconFile, let url = IOSWidgetStore.iconURL(fileName: iconFile) {
            return DisplayRepresentation(title: "\(title)", image: .init(url: url))
        }
        return DisplayRepresentation(title: "\(title)")
    }
}

struct IOSWidgetGameQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [IOSWidgetGameEntity] {
        let all = IOSWidgetStore.read()?.games ?? []
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return identifiers.compactMap { id in
            byID[id].map { IOSWidgetGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile) }
        }
    }

    func suggestedEntities() async throws -> [IOSWidgetGameEntity] {
        (IOSWidgetStore.read()?.games ?? []).map {
            IOSWidgetGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile)
        }
    }
}

struct SelectIOSGamesIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Edit NX 18 Games"
    static let description = IntentDescription("Choose which NX 18 games appear in this widget and whether tapping the Hero Card skips straight into gameplay.")

    @Parameter(title: "Direct Play from Hero Card", default: true)
    var directPlayHero: Bool

    @Parameter(title: "Pinned Games")
    var selectedGames: [IOSWidgetGameEntity]?
}

// MARK: - Friends Widget Configuration Intent

enum IOSFriendsWidgetFilter: String, AppEnum {
    case all
    case onlineOnly

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friends Filter"
    static let caseDisplayRepresentations: [IOSFriendsWidgetFilter: DisplayRepresentation] = [
        .all: "All Friends",
        .onlineOnly: "Online & In-Game",
    ]
}

struct IOSWidgetFriendEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friend"
    static let defaultQuery = IOSWidgetFriendQuery()

    let id: String
    @Property(title: "Name") var displayName: String
    var statusLine: String

    init(id: String, displayName: String, statusLine: String) {
        self.id = id
        self.statusLine = statusLine
        self.displayName = displayName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(statusLine)")
    }
}

struct IOSWidgetFriendQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [IOSWidgetFriendEntity] {
        let all = IOSWidgetStore.readFriends()?.friends ?? []
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { id in
            byID[id].map { IOSWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine) }
        }
    }

    func entities(matching string: String) async throws -> [IOSWidgetFriendEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = IOSWidgetStore.readFriends()?.friends ?? []
        guard !needle.isEmpty else {
            return all.prefix(12).map {
                IOSWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
            }
        }
        return all.filter {
            $0.displayName.lowercased().contains(needle) || $0.friendCode.lowercased().contains(needle)
        }.map {
            IOSWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
        }
    }

    func suggestedEntities() async throws -> [IOSWidgetFriendEntity] {
        (IOSWidgetStore.readFriends()?.friends ?? []).prefix(12).map {
            IOSWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
        }
    }
}

struct SelectIOSFriendsIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Edit NX 18 Friends"
    static let description = IntentDescription("Choose which friends appear in this widget and whether to display your Friend Code.")

    @Parameter(title: "Show", default: .all)
    var filter: IOSFriendsWidgetFilter

    @Parameter(title: "Show My Friend Code", default: true)
    var showMyFriendCode: Bool

    @Parameter(title: "Pinned Friends")
    var selectedFriends: [IOSWidgetFriendEntity]?
}
