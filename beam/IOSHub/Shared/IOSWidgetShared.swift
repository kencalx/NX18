// Shared data model, dual-path snapshot store, Switch 2 x Liquid Glass theme tokens, vector NX 18 mark,
// and AppIntent configuration compiled into BOTH NX18Hub and NX18IOSWidget.
import AppIntents
import CoreText
import Foundation
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Snapshot Contract

struct IOSWidgetGame: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let titleID: String
    let isSwitch2: Bool
    let iconFile: String?
    let heroArtFile: String?
    let lastPlayed: Date?

    var hubLaunchURL: URL? {
        guard !titleID.isEmpty else { return nil }
        return URL(string: "nx18hub://launch/\(titleID.uppercased())")
    }

    var hubPlayURL: URL? {
        guard !titleID.isEmpty else { return nil }
        return URL(string: "nx18hub://play/\(titleID.uppercased())")
    }

    func directGameURL(directPlay: Bool) -> URL? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { return nil }
        return URL(string: directPlay ? "nx18-\(tid.lowercased())://game" : "nx18-\(tid.lowercased())://")
    }
}

struct IOSWidgetSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let deviceName: String?
    let games: [IOSWidgetGame]
}

// MARK: - Dual-Path Snapshot Store (App Group -> Documents -> Bundled WidgetSeed)

enum IOSWidgetStore {
    static let widgetKind = "NX18IOSGamesWidget"
    static let folderName = "NX18Widget"
    static let snapshotFileName = "snapshot.json"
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

    /// Mirrors a newer snapshot pushed by Beam via `devicectl` into Documents/NX18Widget over to the shared App Group container
    /// so the sandboxed `NX18IOSWidget` extension picks up the latest library immediately.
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
            return .custom(name, fixedSize: size * 1.05)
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

/// Exact NX 18 vector mark with true `.destinationOut` cutout `18` digits for Full Color, Dark, Clear, and Tinted modes.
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
                    .fill(.black)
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

    private static let w: CGFloat = 18, top: CGFloat = 9, bottom: CGFloat = 95, gap: CGFloat = 6
    private static let s2: CGFloat = 0.38, padX: CGFloat = 20, padY: CGFloat = 13
    private static let pillX: CGFloat = 186 + 20, pillY: CGFloat = -26
    private static let pillW = (36 + 18 + 66) * s2 + 2 * padX, pillH = 104 * s2 + 2 * padY
    private static let box = CGRect(x: 0, y: pillY, width: pillX + pillW, height: 104 - pillY)
    static let aspect = box.width / box.height

    private static let gapEnds: (CGPoint, CGPoint) = {
        let dx: CGFloat = 64, dy: CGFloat = -86, len = (dx * dx + dy * dy).squareRoot()
        let ux = dx / len, uy = dy / len, t = (w + gap) / abs((64 * 86 * 2) / (len * len))
        return (CGPoint(x: 41 - ux * t, y: 52 - uy * t), CGPoint(x: 41 + ux * t, y: 52 + uy * t))
    }()

    func path(in rect: CGRect) -> Path {
        let b = Self.box
        let scale = Swift.min(rect.width / b.width, rect.height / b.height)
        let fit = CGAffineTransform(
            translationX: rect.minX + (rect.width - b.width * scale) / 2 - b.minX * scale,
            y: rect.minY + (rect.height - b.height * scale) / 2 - b.minY * scale
        ).scaledBy(x: scale, y: scale)
        let stroke = StrokeStyle(lineWidth: Self.w, lineCap: .round, lineJoin: .round)
        var p = Path()
        switch part {
        case .cyan:
            var n = Path()
            n.move(to: CGPoint(x: 9, y: Self.bottom)); n.addLine(to: CGPoint(x: 9, y: Self.top))
            n.addLine(to: CGPoint(x: 73, y: Self.bottom)); n.addLine(to: CGPoint(x: 73, y: Self.top))
            var x = Path()
            x.move(to: CGPoint(x: 9, y: Self.top)); x.addLine(to: CGPoint(x: 73, y: Self.bottom))
            p.addPath(n.strokedPath(stroke))
            p.addPath(x.strokedPath(stroke), transform: CGAffineTransform(translationX: 104, y: 0))
        case .coral:
            var u = Path()
            u.move(to: CGPoint(x: 9, y: Self.bottom)); u.addLine(to: Self.gapEnds.0)
            u.move(to: Self.gapEnds.1); u.addLine(to: CGPoint(x: 73, y: Self.top))
            p.addPath(u.strokedPath(stroke), transform: CGAffineTransform(translationX: 104, y: 0))
        case .pill:
            p.addPath(Path(roundedRect: CGRect(x: Self.pillX, y: Self.pillY, width: Self.pillW, height: Self.pillH), cornerRadius: Self.pillH / 2))
        case .digits:
            var d = Path()
            d.move(to: CGPoint(x: 9, y: 30)); d.addLine(to: CGPoint(x: 27, y: 9)); d.addLine(to: CGPoint(x: 27, y: 95))
            d.addEllipse(in: CGRect(x: 54 + 33 - 19, y: 28 - 19, width: 38, height: 38))
            d.addEllipse(in: CGRect(x: 54 + 33 - 24, y: 71 - 24, width: 48, height: 48))
            p.addPath(d.strokedPath(stroke), transform: CGAffineTransform(translationX: Self.pillX + Self.padX, y: Self.pillY + Self.padY).scaledBy(x: Self.s2, y: Self.s2))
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

// MARK: - AppIntent Configuration (compiled into both NX18Hub and NX18IOSWidget)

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

    @Parameter(title: "Direct Play from Hero Card", default: false)
    var directPlayHero: Bool

    @Parameter(title: "Pinned Games")
    var selectedGames: [IOSWidgetGameEntity]?
}
