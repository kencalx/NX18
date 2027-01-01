// Customizable physical Switch 1 / Switch 2 Virtual Cartridge model, Art/<TITLE_ID>/ store,
// 2D card renderer, PNG/Clipboard exporter, and two-column macOS Cart Designer Studio for Mac Beam.
// Uses the exact same JSON schema (`cart_design.json` + `cart_label.jpg` + `cart_banner.png`) as iOS Beam
// so custom designs seal directly into `.nx` Virtual Carts and transfer seamlessly between Mac and iOS.
import AppKit
import ImageIO
import Observation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum CartBannerStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case switch2
    case switch2Key
    case switch1
    case nx18
    case minimal
    case customImage

    var id: String { rawValue }

    var label: String {
        switch self {
        case .switch2: "Switch 2"
        case .switch2Key: "Switch 2 Key"
        case .switch1: "Switch 1"
        case .nx18: "NX 18"
        case .minimal: "Minimal"
        case .customImage: "Custom"
        }
    }
}

struct VirtualCartDesign: Codable, Equatable, Sendable {
    var shellColorHex: String
    var bannerStyle: CartBannerStyle
    var bannerColorHex: String
    var customBannerText: String
    var usesCustomLabelArt: Bool
    var showLogoOnLabel: Bool
    var labelZoom: Double
    var labelOffsetX: Double
    var labelOffsetY: Double
    var bottomCode: String
    var lightBottomStrip: Bool

    static func defaultCode(titleID: String, bannerStyle: CartBannerStyle) -> String {
        let tid = titleID.uppercased()
        let mid = String(tid.suffix(5).padding(toLength: 5, withPad: "0", startingAt: 0))
        switch bannerStyle {
        case .switch2:
            return "LB-\(mid)-USA-0"
        case .switch2Key:
            return "LP-\(mid)-USA-0"
        case .switch1:
            return "LA-H-\(mid)-USA"
        case .nx18, .minimal, .customImage:
            return "NX-\(mid)-X3-0"
        }
    }

    static func defaultDesign(titleID: String, isSwitch2: Bool) -> VirtualCartDesign {
        let banner: CartBannerStyle = isSwitch2 ? .switch2 : .switch1
        return VirtualCartDesign(
            shellColorHex: isSwitch2 ? "#E60012" : "#2B2D32",
            bannerStyle: banner,
            bannerColorHex: "#E60012",
            customBannerText: "",
            usesCustomLabelArt: false,
            showLogoOnLabel: true,
            labelZoom: 1.0,
            labelOffsetX: 0.0,
            labelOffsetY: 0.0,
            bottomCode: defaultCode(titleID: titleID, bannerStyle: banner),
            lightBottomStrip: false
        )
    }

    static let shellPresets: [(name: String, hex: String)] = [
        ("Switch 2 Red", "#E60012"),
        ("Switch 1 Charcoal", "#2B2D32"),
        ("Matte Black", "#14161A"),
        ("Pearl White", "#E6E8ED"),
        ("Electric Cyan", "#00B4DF"),
        ("Coral", "#FF6B5A"),
        ("Indigo", "#4A4E9E"),
        ("Gold", "#C79C36"),
    ]

    static let bannerPresets: [(name: String, hex: String)] = [
        ("Nintendo Red", "#E60012"),
        ("Obsidian", "#15171E"),
        ("Cyan", "#009FC7"),
        ("Coral", "#E85648"),
        ("Cobalt", "#2858B8"),
        ("Emerald", "#1D8F63"),
        ("Violet", "#6D4EC9"),
        ("Gold", "#B88924"),
    ]
}

@Observable @MainActor
final class MacCartDesignRevisionStore {
    static let shared = MacCartDesignRevisionStore()
    var revision: Int = 0
    private init() {}
    func bump() { revision &+= 1 }
}

enum MacVirtualCartExportStyle: String, Identifiable {
    case transparentPNG
    case squareIconCard

    var id: String { rawValue }
    var filenameSuffix: String { self == .transparentPNG ? "Cart" : "Icon1024" }
}

extension NSColor {
    convenience init(cartHex hex: String, fallback: NSColor = .darkGray) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            self.init(cgColor: fallback.cgColor)!
            return
        }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

extension Color {
    init(cartHex hex: String, fallback: Color = .gray) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            self = fallback
            return
        }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        self = Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    func toCartHex() -> String {
        guard let srgb = NSColor(self).usingColorSpace(.sRGB) else {
            return "#2B2D32"
        }
        let ri = Int((min(max(srgb.redComponent, 0), 1) * 255.0).rounded())
        let gi = Int((min(max(srgb.greenComponent, 0), 1) * 255.0).rounded())
        let bi = Int((min(max(srgb.blueComponent, 0), 1) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

enum MacVirtualCartDesignStore {
    nonisolated static var defaultArtRoot: URL {
        Library.defaultFolder.appending(path: "Art", directoryHint: .isDirectory)
    }

    nonisolated static func artDir(for titleID: String, root: URL = defaultArtRoot) -> URL {
        root.appending(path: titleID.uppercased(), directoryHint: .isDirectory)
    }

    nonisolated static func designURL(for titleID: String, root: URL = defaultArtRoot) -> URL {
        artDir(for: titleID, root: root).appending(path: "cart_design.json")
    }

    nonisolated static func customLabelURL(for titleID: String, root: URL = defaultArtRoot) -> URL {
        artDir(for: titleID, root: root).appending(path: "cart_label.jpg")
    }

    nonisolated static func customBannerURL(for titleID: String, root: URL = defaultArtRoot) -> URL {
        artDir(for: titleID, root: root).appending(path: "cart_banner.png")
    }

    nonisolated static func effectiveTitleID(for game: LibraryGame) -> String {
        if let tid = game.identity?.titleId, !tid.isEmpty {
            return tid.uppercased()
        }
        return game.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16).uppercased()
    }

    nonisolated static func isSwitch2(for game: LibraryGame) -> Bool {
        game.identity?.isSwitch2 == true || game.identity?.titleId.uppercased().hasPrefix("0400") == true
    }

    nonisolated static func load(titleID: String?, isSwitch2: Bool, root: URL = defaultArtRoot) -> VirtualCartDesign {
        guard let titleID, !titleID.isEmpty else {
            return .defaultDesign(titleID: "00000", isSwitch2: isSwitch2)
        }
        let url = designURL(for: titleID, root: root)
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(VirtualCartDesign.self, from: data) else {
            return .defaultDesign(titleID: titleID, isSwitch2: isSwitch2)
        }
        decoded.labelZoom = min(max(decoded.labelZoom, 1.0), 2.4)
        decoded.labelOffsetX = min(max(decoded.labelOffsetX, -1.0), 1.0)
        decoded.labelOffsetY = min(max(decoded.labelOffsetY, -1.0), 1.0)
        return decoded
    }

    nonisolated static func load(for game: LibraryGame, root: URL = defaultArtRoot) -> VirtualCartDesign {
        load(titleID: effectiveTitleID(for: game), isSwitch2: isSwitch2(for: game), root: root)
    }

    nonisolated static func save(_ design: VirtualCartDesign, titleID: String, root: URL = defaultArtRoot) throws {
        let fm = FileManager.default
        let dir = artDir(for: titleID, root: root)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(design)
        try data.write(to: designURL(for: titleID, root: root), options: .atomic)
    }

    nonisolated static func resetDesign(titleID: String, root: URL = defaultArtRoot) {
        let fm = FileManager.default
        try? fm.removeItem(at: designURL(for: titleID, root: root))
        try? fm.removeItem(at: customLabelURL(for: titleID, root: root))
        try? fm.removeItem(at: customBannerURL(for: titleID, root: root))
    }

    nonisolated static func importCustomCartLabel(from src: URL, titleID: String, root: URL = defaultArtRoot) throws {
        let cg = try loadDownsampledCGImage(from: src, maxSide: 1600)
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) else {
            throw ModError.refused("Could not encode cart art as JPEG.")
        }
        let dir = artDir(for: titleID, root: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try jpeg.write(to: customLabelURL(for: titleID, root: root), options: .atomic)
    }

    nonisolated static func importCustomCartBanner(from src: URL, titleID: String, root: URL = defaultArtRoot) throws {
        let cg = try loadDownsampledCGImage(from: src, maxSide: 1200)
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw ModError.refused("Could not encode banner image as PNG.")
        }
        let dir = artDir(for: titleID, root: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: customBannerURL(for: titleID, root: root), options: .atomic)
    }

    nonisolated private static func loadDownsampledCGImage(from src: URL, maxSide: CGFloat) throws -> CGImage {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        guard let imgSrc = CGImageSourceCreateWithURL(src as CFURL, nil) else {
            throw ModError.refused("The selected file could not be read as an image.")
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(imgSrc, 0, opts as CFDictionary) else {
            throw ModError.refused("The selected image could not be decoded.")
        }
        return cg
    }

    nonisolated static func labelSources(for game: LibraryGame, design: VirtualCartDesign, root: URL = defaultArtRoot) -> [PictureCache.Source] {
        let tid = effectiveTitleID(for: game)
        var out: [PictureCache.Source] = []
        if design.usesCustomLabelArt {
            let custom = customLabelURL(for: tid, root: root)
            if FileManager.default.fileExists(atPath: custom.path) {
                out.append(PictureCache.Source(path: custom.path))
            }
        }
        out += HomeBackdrop.artSources(for: game)
        out += GameIcon.sources(for: game)
        return out
    }

    nonisolated static func bannerSources(for game: LibraryGame, design: VirtualCartDesign, root: URL = defaultArtRoot) -> [PictureCache.Source] {
        guard design.bannerStyle == .customImage else { return [] }
        let tid = effectiveTitleID(for: game)
        let custom = customBannerURL(for: tid, root: root)
        guard FileManager.default.fileExists(atPath: custom.path) else { return [] }
        return [PictureCache.Source(path: custom.path)]
    }

    private final class DecodedImageCacheBox: @unchecked Sendable {
        let cache: NSCache<NSString, NSImage> = {
            let c = NSCache<NSString, NSImage>()
            c.countLimit = 24
            return c
        }()
    }

    private static let decodedImageCache = DecodedImageCacheBox()

    nonisolated private static func cachedImage(at path: String) -> NSImage? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let key = "\(path)|\(mtime)|\(size)" as NSString
        if let hit = decodedImageCache.cache.object(forKey: key) {
            return hit
        }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        decodedImageCache.cache.setObject(img, forKey: key)
        return img
    }

    nonisolated static func preloadImages(for game: LibraryGame, design: VirtualCartDesign, root: URL = defaultArtRoot) -> (label: NSImage?, banner: NSImage?, logo: NSImage?) {
        func firstImage(in sources: [PictureCache.Source]) -> NSImage? {
            for s in sources {
                if let img = cachedImage(at: s.path) { return img }
            }
            return nil
        }
        let label = firstImage(in: labelSources(for: game, design: design, root: root))
        let banner = firstImage(in: bannerSources(for: game, design: design, root: root))
        let logo = design.showLogoOnLabel ? firstImage(in: HomeLogo.sources(for: game)) : nil
        return (label, banner, logo)
    }

    @MainActor
    static func renderLabelTexture(
        game: LibraryGame,
        design: VirtualCartDesign,
        size: CGSize = CGSize(width: 704, height: 992)
    ) -> NSImage? {
        let pre = preloadImages(for: game, design: design)
        let view = MacVirtualCartCardView(
            game: game,
            design: design,
            preloadedLabelArt: pre.label,
            preloadedBannerArt: pre.banner,
            preloadedLogo: pre.logo,
            stickerOnly: true
        )
        .frame(width: size.width, height: size.height)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1.0
        renderer.isOpaque = true
        return renderer.nsImage
    }

    @MainActor
    static func renderExportNSImage(
        game: LibraryGame,
        design: VirtualCartDesign,
        style: MacVirtualCartExportStyle
    ) throws -> NSImage {
        let pre = preloadImages(for: game, design: design)
        let card = MacVirtualCartCardView(
            game: game,
            design: design,
            preloadedLabelArt: pre.label,
            preloadedBannerArt: pre.banner,
            preloadedLogo: pre.logo
        )

        let exportView: AnyView = {
            switch style {
            case .transparentPNG:
                return AnyView(
                    card
                        .frame(width: 828, height: 1200)
                        .shadow(color: .black.opacity(0.45), radius: 28, y: 18)
                        .padding(96)
                        .background(Color.clear)
                )
            case .squareIconCard:
                return AnyView(
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(red: 0.10, green: 0.12, blue: 0.18),
                                Color(red: 0.04, green: 0.05, blue: 0.08),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        RadialGradient(
                            colors: [NX18Palette.cyan.opacity(0.20), Color.clear],
                            center: UnitPoint(x: 0.22, y: 0.20),
                            startRadius: 20,
                            endRadius: 560
                        )
                        RadialGradient(
                            colors: [NX18Palette.coral.opacity(0.18), Color.clear],
                            center: UnitPoint(x: 0.80, y: 0.82),
                            startRadius: 20,
                            endRadius: 560
                        )
                        card
                            .frame(width: 600)
                            .shadow(color: .black.opacity(0.62), radius: 34, y: 20)
                    }
                    .frame(width: 1024, height: 1024)
                )
            }
        }()

        let renderer = ImageRenderer(content: exportView)
        renderer.scale = 1.0
        renderer.isOpaque = (style == .squareIconCard)
        guard let nsImage = renderer.nsImage else {
            throw ModError.refused("Failed to render Virtual Cart image.")
        }
        return nsImage
    }

    @MainActor
    static func renderExportPNGData(
        game: LibraryGame,
        design: VirtualCartDesign,
        style: MacVirtualCartExportStyle
    ) throws -> Data {
        let img = try renderExportNSImage(game: game, design: design, style: style)
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw ModError.refused("Failed to encode Virtual Cart PNG.")
        }
        return png
    }

    @MainActor
    static func saveExportPNGPanel(game: LibraryGame, design: VirtualCartDesign, style: MacVirtualCartExportStyle) {
        do {
            let png = try renderExportPNGData(game: game, design: design, style: style)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "NX18-\(effectiveTitleID(for: game))-\(style.filenameSuffix).png"
            panel.title = style == .transparentPNG ? "Export Transparent Cart PNG" : "Export 1024×1024 Icon Card"
            if panel.runModal() == .OK, let url = panel.url {
                try png.write(to: url, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @MainActor
    static func copyCartImageToPasteboard(game: LibraryGame, design: VirtualCartDesign) {
        do {
            let img = try renderExportNSImage(game: game, design: design, style: .transparentPNG)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([img])
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

// MARK: - Authentic Physical Switch 1 / Switch 2 Cartridge Card (macOS)

struct MacVirtualCartCardView: View {
    let game: LibraryGame
    let design: VirtualCartDesign
    var revision: Int = 0
    var preloadedLabelArt: NSImage? = nil
    var preloadedBannerArt: NSImage? = nil
    var preloadedLogo: NSImage? = nil
    var stickerOnly: Bool = false

    @State private var loadedLabel: (key: String, image: CGImage?)?
    @State private var loadedBanner: (key: String, image: CGImage?)?
    @State private var loadedLogo: (key: String, image: CGImage?)?

    var body: some View {
        Group {
            if stickerOnly {
                GeometryReader { geo in
                    let labelW = max(1, geo.size.width)
                    let labelH = max(1, geo.size.height)
                    VStack(spacing: 0) {
                        bannerView(width: labelW, height: labelH * 0.255)
                            .frame(width: labelW, height: labelH * 0.255)
                            .clipped()

                        artworkWindow(width: labelW, height: labelH * 0.595)
                            .frame(width: labelW, height: labelH * 0.595)
                            .clipped()

                        codeStrip(width: labelW, height: labelH * 0.15)
                            .frame(width: labelW, height: labelH * 0.15)
                    }
                    .frame(width: labelW, height: labelH)
                }
            } else {
                fullCardBody
            }
        }
        .task(id: "\(game.id)-\(design.usesCustomLabelArt)-\(design.bannerStyle.rawValue)-\(design.showLogoOnLabel)-\(revision)-\(game.art?.path ?? "")-\(game.icon?.path ?? "")-\(game.logo?.path ?? "")") {
            guard preloadedLabelArt == nil else { return }
            let lSrc = MacVirtualCartDesignStore.labelSources(for: game, design: design)
            let lKey = PictureCache.key(lSrc, pixels: 640)
            let lImg = await PictureCache.load(lSrc, pixels: 640)
            if !Task.isCancelled { loadedLabel = (lKey, lImg) }

            let bSrc = MacVirtualCartDesignStore.bannerSources(for: game, design: design)
            if !bSrc.isEmpty {
                let bKey = PictureCache.key(bSrc, pixels: 512)
                let bImg = await PictureCache.load(bSrc, pixels: 512)
                if !Task.isCancelled { loadedBanner = (bKey, bImg) }
            } else {
                loadedBanner = nil
            }

            if design.showLogoOnLabel {
                let gSrc = HomeLogo.sources(for: game)
                if !gSrc.isEmpty {
                    let gKey = PictureCache.key(gSrc, pixels: 512)
                    let gImg = await PictureCache.load(gSrc, pixels: 512)
                    if !Task.isCancelled { loadedLogo = (gKey, gImg) }
                } else {
                    loadedLogo = nil
                }
            } else {
                loadedLogo = nil
            }
        }
    }

    private var fullCardBody: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let shellColor = Color(cartHex: design.shellColorHex, fallback: Color(red: 0.17, green: 0.18, blue: 0.20))
            let shellRadius = w * 0.105
            let insetX = w * 0.08
            let insetTop = h * 0.068
            let insetBottom = h * 0.115
            let labelW = max(1, w - insetX * 2)
            let labelH = max(1, h - insetTop - insetBottom)
            let labelRadius = w * 0.048

            ZStack {
                RoundedRectangle(cornerRadius: shellRadius, style: .continuous)
                    .fill(shellColor)
                    .overlay {
                        RoundedRectangle(cornerRadius: shellRadius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.24),
                                        Color.white.opacity(0.04),
                                        Color.black.opacity(0.18),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: shellRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: max(0.8, w * 0.01))
                    }

                // Top recessed thumb slot
                VStack {
                    RoundedRectangle(cornerRadius: w * 0.02, style: .continuous)
                        .fill(Color.black.opacity(0.22))
                        .frame(width: w * 0.28, height: h * 0.024)
                        .overlay(
                            RoundedRectangle(cornerRadius: w * 0.02, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                        .padding(.top, h * 0.024)
                    Spacer()
                }

                // Recessed inner sticker label
                VStack(spacing: 0) {
                    bannerView(width: labelW, height: labelH * 0.255)
                        .frame(width: labelW, height: labelH * 0.255)
                        .clipped()

                    artworkWindow(width: labelW, height: labelH * 0.595)
                        .frame(width: labelW, height: labelH * 0.595)
                        .clipped()

                    codeStrip(width: labelW, height: labelH * 0.15)
                        .frame(width: labelW, height: labelH * 0.15)
                }
                .frame(width: labelW, height: labelH)
                .clipShape(RoundedRectangle(cornerRadius: labelRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: labelRadius, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.32), lineWidth: max(0.75, w * 0.008))
                )
                .position(x: w / 2, y: insetTop + labelH / 2)

                // Bottom embossed downward triangle chevron
                VStack {
                    Spacer()
                    MacCartDownChevron()
                        .fill(Color.black.opacity(0.26))
                        .frame(width: w * 0.145, height: h * 0.042)
                        .overlay(
                            MacCartDownChevron()
                                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                        .padding(.bottom, h * 0.032)
                }
            }
        }
        .aspectRatio(0.69, contentMode: .fit)
    }

    @ViewBuilder
    private func bannerView(width: CGFloat, height: CGFloat) -> some View {
        let bColor = Color(cartHex: design.bannerColorHex, fallback: Color(red: 0.90, green: 0.0, blue: 0.07))
        let bSrc = MacVirtualCartDesignStore.bannerSources(for: game, design: design)
        let bKey = PictureCache.key(bSrc, pixels: 512)
        let cachedBanner = loadedBanner?.key == bKey ? loadedBanner?.image : PictureCache.cached(bSrc, pixels: 512)

        ZStack {
            if design.bannerStyle == .customImage, let preloadedBannerArt {
                Image(nsImage: preloadedBannerArt)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else if design.bannerStyle == .customImage, let cachedBanner {
                Image(decorative: cachedBanner, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else if design.bannerStyle == .nx18 {
                let nsBanner = NSColor(
                    cartHex: design.bannerColorHex,
                    fallback: NSColor(srgbRed: 0.90, green: 0.0, blue: 0.07, alpha: 1.0)
                )
                let topColor: Color = {
                    guard let rgb = nsBanner.usingColorSpace(.sRGB) else { return bColor }
                    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                    return Color(nsColor: NSColor(hue: h, saturation: s, brightness: min(max(b + 0.04, 0.02), 1.0), alpha: a))
                }()
                let bottomColor: Color = {
                    guard let rgb = nsBanner.usingColorSpace(.sRGB) else { return bColor }
                    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                    return Color(nsColor: NSColor(hue: h, saturation: s, brightness: min(max(b - 0.10, 0.02), 1.0), alpha: a))
                }()
                LinearGradient(
                    colors: [topColor, bottomColor],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                bColor
            }

            switch design.bannerStyle {
            case .switch2, .switch2Key:
                ZStack {
                    VStack(spacing: max(1, height * 0.02)) {
                        HStack(spacing: width * 0.025) {
                            MacMiniJoyConGlyph()
                                .frame(width: height * 0.44, height: height * 0.44)
                            Text("2")
                                .font(.system(size: height * 0.50, weight: .black, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        Text("SWITCH")
                            .font(.system(size: max(4, height * 0.17), weight: .heavy, design: .rounded))
                            .tracking(width * 0.008)
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    if design.bannerStyle == .switch2Key {
                        HStack {
                            Spacer()
                            VStack {
                                Image(systemName: "key.fill")
                                    .font(.system(size: max(7, height * 0.30), weight: .bold))
                                    .foregroundStyle(.white)
                                    .rotationEffect(.degrees(45))
                                    .padding(.top, height * 0.14)
                                    .padding(.trailing, width * 0.07)
                                Spacer()
                            }
                        }
                    }
                }
            case .switch1:
                HStack(spacing: width * 0.03) {
                    MacMiniJoyConGlyph()
                        .frame(width: height * 0.46, height: height * 0.46)
                    Text("SWITCH")
                        .font(.system(size: max(5, height * 0.30), weight: .heavy, design: .rounded))
                        .tracking(width * 0.006)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
            case .nx18:
                NX18Mark(height: max(8, height * 0.46), light: false)
                    .shadow(color: .black.opacity(0.42), radius: 2, y: 1)
            case .minimal:
                if !design.customBannerText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(design.customBannerText)
                        .font(.system(size: max(5, height * 0.30), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.45)
                        .padding(.horizontal, width * 0.06)
                }
            case .customImage:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func artworkWindow(width: CGFloat, height: CGFloat) -> some View {
        let lSrc = MacVirtualCartDesignStore.labelSources(for: game, design: design)
        let lKey = PictureCache.key(lSrc, pixels: 640)
        let cachedLabel = loadedLabel?.key == lKey ? loadedLabel?.image : PictureCache.cached(lSrc, pixels: 640)

        let gSrc = HomeLogo.sources(for: game)
        let gKey = PictureCache.key(gSrc, pixels: 512)
        let cachedLogo = loadedLogo?.key == gKey ? loadedLogo?.image : PictureCache.cached(gSrc, pixels: 512)

        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.14, blue: 0.19), Color(red: 0.07, green: 0.08, blue: 0.11)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let preloadedLabelArt {
                Image(nsImage: preloadedLabelArt)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .scaleEffect(design.labelZoom)
                    .offset(
                        x: design.labelOffsetX * width * 0.45,
                        y: design.labelOffsetY * height * 0.45
                    )
            } else if let cachedLabel {
                Image(decorative: cachedLabel, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .scaleEffect(design.labelZoom)
                    .offset(
                        x: design.labelOffsetX * width * 0.45,
                        y: design.labelOffsetY * height * 0.45
                    )
            } else {
                Text(game.title)
                    .font(.system(size: max(7, width * 0.11), weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(width * 0.08)
            }

            if design.showLogoOnLabel, let preloadedLogo {
                VStack {
                    Spacer()
                    Image(nsImage: preloadedLogo)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: width * 0.78, maxHeight: height * 0.40)
                        .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
                        .padding(.bottom, height * 0.07)
                }
                .frame(width: width, height: height)
            } else if design.showLogoOnLabel, let cachedLogo {
                VStack {
                    Spacer()
                    Image(decorative: cachedLogo, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: width * 0.78, maxHeight: height * 0.40)
                        .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
                        .padding(.bottom, height * 0.07)
                }
                .frame(width: width, height: height)
            }
        }
        .frame(width: width, height: height)
    }

    private func codeStrip(width: CGFloat, height: CGFloat) -> some View {
        let isLight = design.lightBottomStrip
        return ZStack {
            (isLight ? Color(red: 0.94, green: 0.95, blue: 0.96) : Color(red: 0.07, green: 0.07, blue: 0.09))
            Text(design.bottomCode.isEmpty ? "NX-00000-X3-0" : design.bottomCode)
                .font(.system(size: max(4, height * 0.48), weight: .bold, design: .monospaced))
                .tracking(width * 0.004)
                .foregroundStyle(isLight ? Color.black.opacity(0.88) : Color.white.opacity(0.95))
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .padding(.horizontal, width * 0.04)
        }
    }
}

private struct MacCartDownChevron: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct MacMiniJoyConGlyph: View {
    var body: some View {
        HStack(spacing: 1.5) {
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .strokeBorder(.white, lineWidth: 1.3)
                .overlay(alignment: .top) {
                    Circle().fill(.white).frame(width: 2.8, height: 2.8).padding(.top, 2.5)
                }
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .fill(.white)
                .overlay(alignment: .bottom) {
                    Circle()
                        .fill(.black)
                        .frame(width: 2.8, height: 2.8)
                        .blendMode(.destinationOut)
                        .padding(.bottom, 2.5)
                }
        }
        .compositingGroup()
    }
}

// MARK: - Virtual Cart Design Card (Embedded in VirtualCartSection on Game Page)

struct MacVirtualCartDesignCard: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    @State private var loadedDesign: VirtualCartDesign?

    private struct LoadKey: Equatable {
        let gameID: UUID
        let titleID: String
        let isSwitch2: Bool
        let revision: Int
    }

    var body: some View {
        let rev = MacCartDesignRevisionStore.shared.revision
        let tid = MacVirtualCartDesignStore.effectiveTitleID(for: game)
        let isSw2 = MacVirtualCartDesignStore.isSwitch2(for: game)
        let design = loadedDesign ?? .defaultDesign(titleID: tid, isSwitch2: isSw2)

        GroupBox {
            HStack(spacing: 16) {
                Button {
                    library.cart3DRequest = game.id
                } label: {
                    MacVirtualCartCardView(game: game, design: design, revision: rev)
                        .frame(width: 78)
                        .shadow(color: .black.opacity(0.45), radius: 10, y: 5)
                }
                .buttonStyle(.plain)
                .help("Click to inspect this Virtual Cart in interactive 3D")

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Virtual Cart Design & Media")
                            .font(.headline)
                        Text(design.bannerStyle.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NX18Palette.cyan)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(NX18Palette.cyan.opacity(0.15), in: Capsule())
                    }

                    Text(design.bottomCode)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)

                    Text("Customize shell color, banner, label art, product code, hero art/video, and export 2D PNGs or 3D USDZ models. Sealing into .nx carries your design to Beam for iOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button("Design Virtual Cart…", systemImage: "paintpalette.fill") {
                                library.cartDesignerRequest = game.id
                            }
                            .buttonStyle(.glassProminent)
                            .tint(NX18Palette.cyan)
                            .controlSize(.small)

                            Button("3D Preview…", systemImage: "cube.transparent") {
                                library.cart3DRequest = game.id
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)

                            Button("Copy Image", systemImage: "doc.on.doc") {
                                MacVirtualCartDesignStore.copyCartImageToPasteboard(game: game, design: design)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)

                            Menu {
                                Button("Transparent PNG…", systemImage: "square.dashed") {
                                    MacVirtualCartDesignStore.saveExportPNGPanel(game: game, design: design, style: .transparentPNG)
                                }
                                Button("1024×1024 Icon Card…", systemImage: "square.fill") {
                                    MacVirtualCartDesignStore.saveExportPNGPanel(game: game, design: design, style: .squareIconCard)
                                }
                                Divider()
                                Button("3D PNG Snapshot…", systemImage: "photo") {
                                    MacVirtualCart3DBuilder.saveSnapshotPNGPanel(game: game, design: design)
                                }
                                Button("3D Model (.usdz)…", systemImage: "cube.transparent") {
                                    MacVirtualCart3DBuilder.saveUSDZPanel(game: game, design: design)
                                }
                            } label: {
                                Label("Export", systemImage: "square.and.arrow.up")
                            }
                            .menuStyle(.button)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 2)
                }

                Spacer(minLength: 0)
            }
            .padding(8)
        }
        .task(id: LoadKey(gameID: game.id, titleID: tid, isSwitch2: isSw2, revision: rev)) {
            let g = game
            let fetched = await Task.detached(priority: .userInitiated) {
                MacVirtualCartDesignStore.load(for: g)
            }.value
            if !Task.isCancelled {
                loadedDesign = fetched
            }
        }
    }
}

// MARK: - Interactive Two-Column macOS Virtual Cart Designer Studio

struct MacVirtualCartDesignerSheet: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    let gameID: UUID

    @State private var design: VirtualCartDesign = .defaultDesign(titleID: "00000", isSwitch2: false)
    @State private var loaded = false
    @State private var shellColor: Color = Color(cartHex: "#2B2D32")
    @State private var bannerColor: Color = Color(cartHex: "#E60012")
    @State private var previewMode: PreviewMode = .card2D
    @State private var angle3D: MacVirtualCart3DAngle = .hero
    @State private var autoSpin3D: Bool = true
    @State private var previewRevision: Int = 0
    @State private var showFull3D = false
    @State private var quickLookURL: URL?
    @State private var importTarget: ImportTarget?
    @State private var importOpen = false   // separate from importTarget: SwiftUI sets isPresented=false before calling onCompletion
    @State private var framingSource: FramingWrapper?
    @State private var statusBanner: String?
    @State private var errorMessage: String?
    @State private var canFrameArt = false
    @State private var canFrameVideo = false

    private struct MediaCheckKey: Equatable {
        let gameID: UUID
        let artPath: String?
        let builtArt: String?
        let videoPath: String?
        let revision: Int
    }

    private enum PreviewMode: String, CaseIterable, Identifiable {
        case card2D = "2D Card"
        case model3D = "3D Model"
        var id: String { rawValue }
    }

    private enum ImportTarget: Identifiable {
        case cartLabel
        case cartBanner
        case heroArt
        case heroVideo
        case logo
        case gameIcon

        var id: Self { self }

        var contentTypes: [UTType] {
            switch self {
            case .cartLabel, .cartBanner: [.image]
            case .heroArt, .gameIcon: [.png, .jpeg]
            case .logo: [.png, .webP]
            case .heroVideo: [.mpeg4Movie, .quickTimeMovie]
            }
        }
    }

    private struct FramingWrapper: Identifiable {
        let id = UUID()
        let source: ArtFramingSheet.Source
    }

    private var game: LibraryGame? {
        library.games.first { $0.id == gameID }
    }

    var body: some View {
        if let g = game {
            let tid = MacVirtualCartDesignStore.effectiveTitleID(for: g)
            let isSw2 = MacVirtualCartDesignStore.isSwitch2(for: g)
            let vcManager = VirtualCartManager.shared
            let isBusy = (library.jobs[g.id]?.isActive ?? false) || (vcManager.jobs[g.id]?.isActive == true)
            let isPlayingThis = library.playing == g.id

            VStack(spacing: 0) {
                // Header
                HStack(spacing: 12) {
                    Image(systemName: "sdcard.fill")
                        .font(.title2)
                        .foregroundStyle(NX18Palette.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Virtual Cart Manager & Designer")
                            .font(.title3.weight(.semibold))
                        Text("\(g.title) · \(tid)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NX18Palette.cyan)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(NX18Palette.cyan.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                Divider()

                // Two-column studio body
                HStack(spacing: 0) {
                    // Left live stage
                    VStack(spacing: 14) {
                        Picker("Preview", selection: $previewMode) {
                            ForEach(PreviewMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)

                        Spacer(minLength: 4)

                        if previewMode == .card2D {
                            MacVirtualCartCardView(game: g, design: design, revision: previewRevision)
                                .frame(width: 212)
                                .shadow(color: .black.opacity(0.55), radius: 20, y: 12)
                        } else {
                            VStack(spacing: 10) {
                                MacVirtualCart3DView(
                                    game: g,
                                    design: design,
                                    revision: previewRevision,
                                    cameraPreset: angle3D,
                                    autoSpin: autoSpin3D
                                )
                                .frame(width: 290, height: 310)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [Color(red: 0.09, green: 0.11, blue: 0.17), Color(red: 0.04, green: 0.05, blue: 0.09)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                )

                                HStack(spacing: 6) {
                                    ForEach(MacVirtualCart3DAngle.allCases) { a in
                                        let active = angle3D == a
                                        Button(a.label) {
                                            angle3D = a
                                            autoSpin3D = false
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(active ? NX18Palette.cyan : .secondary)
                                        .controlSize(.small)
                                    }
                                    Button {
                                        autoSpin3D.toggle()
                                    } label: {
                                        Image(systemName: autoSpin3D ? "pause.fill" : "arrow.triangle.2.circlepath")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(autoSpin3D ? NX18Palette.cyan : .secondary)
                                    .controlSize(.small)
                                    .help(autoSpin3D ? "Pause spin" : "Auto-spin")
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        VStack(spacing: 8) {
                            HStack(spacing: 8) {
                                Button("Quick Look 3D", systemImage: "arkit") {
                                    openQuickLook3D(game: g)
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .help("Preview 1:1 3D USDZ cartridge in macOS Quick Look (or AirDrop to iPhone for AR)")

                                Button("Full 3D…", systemImage: "arrow.up.left.and.arrow.down.right") {
                                    showFull3D = true
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                            }

                            HStack(spacing: 8) {
                                Button("Copy Image", systemImage: "doc.on.doc") {
                                    MacVirtualCartDesignStore.copyCartImageToPasteboard(game: g, design: design)
                                    flashStatus("Copied cart PNG to clipboard")
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)

                                Menu {
                                    Button("Transparent PNG…", systemImage: "square.dashed") {
                                        MacVirtualCartDesignStore.saveExportPNGPanel(game: g, design: design, style: .transparentPNG)
                                    }
                                    Button("1024×1024 Icon Card…", systemImage: "square.fill") {
                                        MacVirtualCartDesignStore.saveExportPNGPanel(game: g, design: design, style: .squareIconCard)
                                    }
                                    Divider()
                                    Button("3D PNG Snapshot…", systemImage: "photo") {
                                        MacVirtualCart3DBuilder.saveSnapshotPNGPanel(game: g, design: design, angle: angle3D)
                                    }
                                    Button("3D Model (.usdz)…", systemImage: "cube.transparent") {
                                        MacVirtualCart3DBuilder.saveUSDZPanel(game: g, design: design)
                                    }
                                } label: {
                                    Label("Export…", systemImage: "square.and.arrow.up")
                                }
                                .menuStyle(.button)
                                .buttonStyle(.glass)
                                .controlSize(.small)
                            }
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(NX18Palette.coral)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                        }
                    }
                    .padding(20)
                    .frame(width: 330)
                    .background(Color.primary.opacity(0.03))

                    Divider()

                    // Right scrollable controls
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            // 1. Shell Color
                            inspectorSection("Cartridge Shell Color") {
                                swatchRow(VirtualCartDesign.shellPresets, selectedHex: design.shellColorHex) { hex in
                                    design.shellColorHex = hex
                                    shellColor = Color(cartHex: hex)
                                }
                                ColorPicker("Custom Shell Color", selection: $shellColor, supportsOpacity: false)
                                    .onChange(of: shellColor) { _, next in
                                        design.shellColorHex = next.toCartHex()
                                    }
                            }

                            // 2. Top Header Banner
                            inspectorSection("Top Header Banner") {
                                HStack(spacing: 6) {
                                    ForEach(CartBannerStyle.allCases) { style in
                                        let active = design.bannerStyle == style
                                        Button(style.label) {
                                            let prevDefault = VirtualCartDesign.defaultCode(titleID: tid, bannerStyle: design.bannerStyle)
                                            design.bannerStyle = style
                                            if design.bottomCode == prevDefault {
                                                design.bottomCode = VirtualCartDesign.defaultCode(titleID: tid, bannerStyle: style)
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(active ? NX18Palette.cyan : .secondary)
                                        .controlSize(.small)
                                    }
                                }

                                if design.bannerStyle == .minimal {
                                    TextField("Banner Text", text: $design.customBannerText)
                                        .textFieldStyle(.roundedBorder)
                                }

                                swatchRow(VirtualCartDesign.bannerPresets, selectedHex: design.bannerColorHex) { hex in
                                    design.bannerColorHex = hex
                                    bannerColor = Color(cartHex: hex)
                                }
                                HStack {
                                    ColorPicker("Custom Banner Color", selection: $bannerColor, supportsOpacity: false)
                                        .onChange(of: bannerColor) { _, next in
                                            design.bannerColorHex = next.toCartHex()
                                        }
                                    Spacer()
                                    Button("Import Banner Image…", systemImage: "photo.badge.plus") {
                                        beginImport(.cartBanner)
                                    }
                                    .controlSize(.small)
                                }
                            }

                            // 3. Label Artwork & Framing
                            inspectorSection("Label Artwork & Framing") {
                                HStack {
                                    Toggle("Use Custom Label Art", isOn: $design.usesCustomLabelArt)
                                    Spacer()
                                    Button("Import Custom Cart Art…", systemImage: "photo.on.rectangle.angled") {
                                        beginImport(.cartLabel)
                                    }
                                    .controlSize(.small)
                                }
                                Toggle("Show Game Logo Overlay", isOn: $design.showLogoOnLabel)

                                VStack(spacing: 6) {
                                    HStack {
                                        Text("Zoom").font(.caption)
                                        Spacer()
                                        Text(String(format: "%.2fx", design.labelZoom))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Slider(value: $design.labelZoom, in: 1.0...2.4)

                                    HStack {
                                        Text("Horizontal").font(.caption)
                                        Spacer()
                                        Button("Center") {
                                            design.labelOffsetX = 0
                                            design.labelOffsetY = 0
                                            design.labelZoom = 1.0
                                        }
                                        .controlSize(.mini)
                                    }
                                    Slider(value: $design.labelOffsetX, in: -1.0...1.0)

                                    HStack {
                                        Text("Vertical").font(.caption)
                                        Spacer()
                                    }
                                    Slider(value: $design.labelOffsetY, in: -1.0...1.0)
                                }
                            }

                            // 4. Bottom Product Code
                            inspectorSection("Bottom Product Code") {
                                HStack(spacing: 8) {
                                    TextField("LB-XXXXX-USA-0", text: $design.bottomCode)
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .textFieldStyle(.roundedBorder)
                                    Button("Auto") {
                                        design.bottomCode = VirtualCartDesign.defaultCode(titleID: tid, bannerStyle: design.bannerStyle)
                                    }
                                    .controlSize(.small)
                                    Toggle("Light Strip", isOn: $design.lightBottomStrip)
                                }
                            }

                            // 5. Hero Art, Video & Branding Quick Controls
                            inspectorSection("Hero Art, Video & Branding") {
                                mediaControlRow(
                                    title: "Hero Key Art",
                                    detail: g.art?.lastPathComponent ?? (g.builtArt != nil ? "Default build art" : "None"),
                                    hasCustom: g.art != nil,
                                    canFrame: canFrameArt,
                                    onImport: { beginImport(.heroArt) },
                                    onFrame: {
                                        if let img = HomeBackdrop.packedArt(for: g) {
                                            framingSource = FramingWrapper(source: .image(img))
                                        }
                                    },
                                    onReset: {
                                        library.setArt(nil, .keyArt, for: g.id)
                                        previewRevision &+= 1
                                    }
                                )
                                mediaControlRow(
                                    title: "Hero Video (.mp4 / .mov)",
                                    detail: g.artVideo?.lastPathComponent ?? "None",
                                    hasCustom: g.artVideo != nil,
                                    canFrame: canFrameVideo,
                                    onImport: { beginImport(.heroVideo) },
                                    onFrame: {
                                        if let v = g.artVideo {
                                            framingSource = FramingWrapper(source: .video(v))
                                        }
                                    },
                                    onReset: {
                                        library.setArtVideo(nil, for: g.id)
                                    }
                                )
                                mediaControlRow(
                                    title: "Game Logo (PNG / WebP)",
                                    detail: g.logo?.lastPathComponent ?? (g.builtLogo != nil ? "Default build logo" : "None"),
                                    hasCustom: g.logo != nil,
                                    canFrame: false,
                                    onImport: { beginImport(.logo) },
                                    onFrame: {},
                                    onReset: {
                                        library.setArt(nil, .logo, for: g.id)
                                        previewRevision &+= 1
                                    }
                                )
                                mediaControlRow(
                                    title: "Game Icon",
                                    detail: g.icon?.lastPathComponent ?? (g.builtIcon != nil ? "Default build icon" : "None"),
                                    hasCustom: g.icon != nil,
                                    canFrame: false,
                                    onImport: { beginImport(.gameIcon) },
                                    onFrame: {},
                                    onReset: {
                                        library.setArt(nil, .icon, for: g.id)
                                        previewRevision &+= 1
                                    }
                                )
                            }
                        }
                        .padding(18)
                    }
                }

                Divider()

                // Footer
                HStack(spacing: 10) {
                    Button("Reset Design", role: .destructive) {
                        MacVirtualCartDesignStore.resetDesign(titleID: tid)
                        let def = VirtualCartDesign.defaultDesign(titleID: tid, isSwitch2: isSw2)
                        design = def
                        shellColor = Color(cartHex: def.shellColorHex)
                        bannerColor = Color(cartHex: def.bannerColorHex)
                        previewRevision &+= 1
                        MacCartDesignRevisionStore.shared.bump()
                        flashStatus("Reset to default")
                    }

                    Spacer()

                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)

                    if g.isVirtualCart {
                        Button("Save & Seal into .NX", systemImage: "sparkles") {
                            if saveDesign(titleID: tid) {
                                vcManager.refreshOrRebuildCart(gameID: g.id, library: library)
                                dismiss()
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(isBusy || isPlayingThis)
                        .help("Save this Virtual Cart design and seal it into the .nx file so it transfers to Beam for iOS.")
                    }

                    Button("Save") {
                        if saveDesign(titleID: tid) {
                            dismiss()
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(minWidth: 860, idealWidth: 920, minHeight: 620, idealHeight: 680)
            .task(id: gameID) {
                if !loaded {
                    let initial = await Task.detached(priority: .userInitiated) {
                        MacVirtualCartDesignStore.load(for: g)
                    }.value
                    if !Task.isCancelled {
                        design = initial
                        shellColor = Color(cartHex: initial.shellColorHex)
                        bannerColor = Color(cartHex: initial.bannerColorHex)
                        loaded = true
                    }
                }
            }
            .task(id: MediaCheckKey(
                gameID: g.id,
                artPath: g.art?.path,
                builtArt: g.builtArt,
                videoPath: g.artVideo?.path,
                revision: previewRevision
            )) {
                let artPaths = [g.art?.path, g.builtArt].compactMap { $0 }
                let videoPath = g.artVideo?.path
                let (hasArt, hasVideo) = await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let artOK = artPaths.contains { fm.fileExists(atPath: $0) }
                    let vidOK = videoPath.map { fm.fileExists(atPath: $0) } ?? false
                    return (artOK, vidOK)
                }.value
                if !Task.isCancelled {
                    canFrameArt = hasArt
                    canFrameVideo = hasVideo
                }
            }
            .sheet(isPresented: $showFull3D) {
                MacVirtualCart3DShowcaseSheet(
                    game: g,
                    designOverride: design,
                    revision: previewRevision
                )
            }
            .sheet(item: $framingSource) { wrap in
                ArtFramingSheet(source: wrap.source, start: g.artFocus ?? .centre) {
                    library.setArtFocus($0, for: g.id)
                }
            }
            .quickLookPreview($quickLookURL)
            .fileImporter(
                isPresented: $importOpen,
                allowedContentTypes: importTarget?.contentTypes ?? [.image],
                allowsMultipleSelection: false
            ) { result in
                guard let target = importTarget else { return }
                importTarget = nil
                guard case .success(let urls) = result, let src = urls.first else { return }
                handleImport(target: target, src: src, game: g, titleID: tid)
            }
        }
    }

    private func beginImport(_ target: ImportTarget) {
        importTarget = target
        importOpen = true
    }

    private func inspectorSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(title.uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(0.8)
                    .foregroundStyle(NX18Palette.cyan)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private func swatchRow(
        _ presets: [(name: String, hex: String)],
        selectedHex: String,
        onPick: @escaping (String) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            ForEach(presets, id: \.hex) { item in
                let isSelected = selectedHex.uppercased() == item.hex.uppercased()
                Button {
                    onPick(item.hex)
                } label: {
                    Circle()
                        .fill(Color(cartHex: item.hex))
                        .frame(width: 24, height: 24)
                        .overlay(
                            Circle()
                                .strokeBorder(isSelected ? Color.white : Color.primary.opacity(0.25), lineWidth: isSelected ? 2.5 : 1)
                        )
                        .padding(1)
                }
                .buttonStyle(.plain)
                .help(item.name)
                .accessibilityLabel(item.name)
            }
        }
    }

    private func mediaControlRow(
        title: String,
        detail: String,
        hasCustom: Bool,
        canFrame: Bool,
        onImport: @escaping () -> Void,
        onFrame: @escaping () -> Void,
        onReset: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(hasCustom ? NX18Palette.cyan : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if canFrame {
                Button("Frame…", action: onFrame).controlSize(.small)
            }
            if hasCustom {
                Button("Reset", action: onReset).controlSize(.small)
            }
            Button(hasCustom ? "Replace…" : "Import…", action: onImport).controlSize(.small)
        }
    }

    private func handleImport(target: ImportTarget, src: URL, game: LibraryGame, titleID: String) {
        errorMessage = nil
        do {
            switch target {
            case .cartLabel:
                try MacVirtualCartDesignStore.importCustomCartLabel(from: src, titleID: titleID)
                design.usesCustomLabelArt = true
                previewRevision &+= 1
                flashStatus("Imported custom cart art")
            case .cartBanner:
                try MacVirtualCartDesignStore.importCustomCartBanner(from: src, titleID: titleID)
                design.bannerStyle = .customImage
                previewRevision &+= 1
                flashStatus("Imported custom banner")
            case .heroArt:
                let saved = try SteamGrid.importFile(src, kind: .keyArt, titleID: titleID)
                library.setArt(saved, .keyArt, for: game.id)
                previewRevision &+= 1
                flashStatus("Updated Hero Key Art")
            case .logo:
                let saved = try SteamGrid.importFile(src, kind: .logo, titleID: titleID)
                library.setArt(saved, .logo, for: game.id)
                previewRevision &+= 1
                flashStatus("Updated Game Logo")
            case .gameIcon:
                let saved = try SteamGrid.importFile(src, kind: .icon, titleID: titleID)
                library.setArt(saved, .icon, for: game.id)
                previewRevision &+= 1
                flashStatus("Updated Game Icon")
            case .heroVideo:
                let ext = src.pathExtension.lowercased()
                guard ["mp4", "m4v", "mov"].contains(ext) else {
                    errorMessage = "Hero video must be an .mp4 or .mov file."
                    return
                }
                let dir = MacVirtualCartDesignStore.artDir(for: titleID)
                let dst = dir.appending(path: "art_video.\(ext == "mov" ? "mov" : "mp4")")
                let gameID = game.id
                Task {
                    let res: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                        let scoped = src.startAccessingSecurityScopedResource()
                        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                        let fm = FileManager.default
                        let temp = dir.appending(path: ".art_video-\(UUID().uuidString).\(ext == "mov" ? "mov" : "mp4")")
                        do {
                            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                            try fm.copyItem(at: src, to: temp)
                            for old in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where old.deletingPathExtension().lastPathComponent == "art_video" && old.standardizedFileURL != temp.standardizedFileURL {
                                try? fm.removeItem(at: old)
                            }
                            try fm.moveItem(at: temp, to: dst)
                            return .success(dst)
                        } catch {
                            try? fm.removeItem(at: temp)
                            return .failure(error)
                        }
                    }.value
                    switch res {
                    case .success(let savedURL):
                        library.setArtVideo(savedURL, for: gameID)
                        flashStatus("Updated Hero Video")
                    case .failure(let err):
                        errorMessage = err.localizedDescription
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openQuickLook3D(game: LibraryGame) {
        do {
            errorMessage = nil
            quickLookURL = try MacVirtualCart3DBuilder.writeTempUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func saveDesign(titleID: String) -> Bool {
        do {
            errorMessage = nil
            try MacVirtualCartDesignStore.save(design, titleID: titleID)
            MacCartDesignRevisionStore.shared.bump()
            library.statusRevision &+= 1
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func flashStatus(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if statusBanner == text { statusBanner = nil }
        }
    }
}
