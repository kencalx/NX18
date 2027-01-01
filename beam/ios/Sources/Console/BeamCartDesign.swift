// Customizable physical Virtual Cartridge model, media importer, renderer, and Designer Sheet
// for NX 18 Beam iOS Console Mode.
// Designs persist in <gameDir>/dm/cart_design.json alongside optional dm/cart_label.jpg & dm/cart_banner.png.
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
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

enum BeamCartMediaKind: String, Identifiable {
    case heroArt
    case heroVideo
    case logo
    case gameIcon

    var id: String { rawValue }

    var title: String {
        switch self {
        case .heroArt: "Hero Art"
        case .heroVideo: "Hero Video (.mp4)"
        case .logo: "Logo (PNG)"
        case .gameIcon: "Game Icon"
        }
    }

    var contentTypes: [UTType] {
        switch self {
        case .heroArt, .logo, .gameIcon:
            return [.image]
        case .heroVideo:
            return [.mpeg4Movie, .movie, .quickTimeMovie]
        }
    }
}

enum BeamMediaPickSource: String, Identifiable, Sendable {
    case photos
    case files

    var id: String { rawValue }
}

/// UIKit document picker using `asCopy: true` so iOS coordinates and materializes
/// local, external drive, and iCloud Drive files into our app's temp inbox synchronously
/// before `didPickDocumentsAt` runs (avoiding `.fileImporter` dismissal races and
/// expired security-scoped grants across async Tasks).
struct BeamMediaDocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onComplete: @MainActor @Sendable (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: @MainActor @Sendable (URL?) -> Void
        private var finished = false

        init(onComplete: @escaping @MainActor @Sendable (URL?) -> Void) {
            self.onComplete = onComplete
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            let picked = urls.first
            let done = onComplete
            Task { @MainActor in done(picked) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            let done = onComplete
            Task { @MainActor in done(nil) }
        }
    }
}

/// System Photos picker (`PHPickerViewController`, zero permission prompt or Info.plist key required).
/// Copies the selected image or video representation synchronously into a temporary file before
/// `loadFileRepresentation` returns.
struct BeamMediaPhotoPicker: UIViewControllerRepresentable {
    let isVideo: Bool
    let onComplete: @MainActor @Sendable (Result<URL?, Error>) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = isVideo ? .videos : .images
        // Preserve original PNG/alpha for images; prefer AVPlayer-compatible container for videos.
        config.preferredAssetRepresentationMode = isVideo ? .compatible : .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(isVideo: isVideo, onComplete: onComplete)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let isVideo: Bool
        let onComplete: @MainActor @Sendable (Result<URL?, Error>) -> Void
        private var finished = false

        init(isVideo: Bool, onComplete: @escaping @MainActor @Sendable (Result<URL?, Error>) -> Void) {
            self.isVideo = isVideo
            self.onComplete = onComplete
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !finished else { return }
            finished = true
            let done = onComplete
            guard let item = results.first?.itemProvider else {
                Task { @MainActor in done(.success(nil)) }
                return
            }

            let candidateTypes: [String] = isVideo
                ? [UTType.mpeg4Movie.identifier, UTType.quickTimeMovie.identifier, UTType.movie.identifier]
                : [UTType.png.identifier, UTType.image.identifier]
            guard let typeID = candidateTypes.first(where: { item.hasItemConformingToTypeIdentifier($0) }) else {
                let err = NSError(
                    domain: "BeamMediaPhotoPicker",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: isVideo
                        ? "The selected item is not a supported video."
                        : "The selected item is not a supported image."]
                )
                Task { @MainActor in done(.failure(err)) }
                return
            }

            let fallbackExt = isVideo ? "mp4" : "png"
            item.loadFileRepresentation(forTypeIdentifier: typeID) { url, error in
                if let error {
                    Task { @MainActor in done(.failure(error)) }
                    return
                }
                guard let url else {
                    let err = NSError(
                        domain: "BeamMediaPhotoPicker",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "Could not read the selected item from Photos."]
                    )
                    Task { @MainActor in done(.failure(err)) }
                    return
                }
                let ext = url.pathExtension.isEmpty ? fallbackExt : url.pathExtension.lowercased()
                let dst = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nx18-pick-\(UUID().uuidString).\(ext)")
                do {
                    try? FileManager.default.removeItem(at: dst)
                    try FileManager.default.copyItem(at: url, to: dst)
                    Task { @MainActor in done(.success(dst)) }
                } catch {
                    Task { @MainActor in done(.failure(error)) }
                }
            }
        }
    }
}

enum VirtualCartDesignStore {
    nonisolated static func dmDir(in gameDir: URL) -> URL {
        gameDir.appending(path: "dm", directoryHint: .isDirectory)
    }

    nonisolated static func artDir(in gameDir: URL) -> URL {
        gameDir.appending(path: "art", directoryHint: .isDirectory)
    }

    nonisolated static func designURL(in gameDir: URL) -> URL {
        dmDir(in: gameDir).appending(path: "cart_design.json")
    }

    nonisolated static func customLabelURL(in gameDir: URL) -> URL {
        dmDir(in: gameDir).appending(path: "cart_label.jpg")
    }

    nonisolated static func customBannerURL(in gameDir: URL) -> URL {
        dmDir(in: gameDir).appending(path: "cart_banner.png")
    }

    nonisolated private static func isNonEmptyRegularFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
    }

    nonisolated static func resolvedCustomLabelURL(in gameDir: URL) -> URL? {
        let primary = customLabelURL(in: gameDir)
        if isNonEmptyRegularFile(primary) { return primary }
        let fallback = artDir(in: gameDir).appending(path: "cart_label.jpg")
        return isNonEmptyRegularFile(fallback) ? fallback : nil
    }

    nonisolated static func resolvedCustomBannerURL(in gameDir: URL) -> URL? {
        let primary = customBannerURL(in: gameDir)
        if isNonEmptyRegularFile(primary) { return primary }
        let fallback = artDir(in: gameDir).appending(path: "cart_banner.png")
        return isNonEmptyRegularFile(fallback) ? fallback : nil
    }

    nonisolated static func load(gameDir: URL?, titleID: String, isSwitch2: Bool) -> VirtualCartDesign {
        guard let gameDir else {
            return .defaultDesign(titleID: titleID, isSwitch2: isSwitch2)
        }
        let fm = FileManager.default
        let primary = designURL(in: gameDir)
        let fallback = artDir(in: gameDir).appending(path: "cart_design.json")
        let url = fm.fileExists(atPath: primary.path) ? primary : fallback
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(VirtualCartDesign.self, from: data) else {
            return .defaultDesign(titleID: titleID, isSwitch2: isSwitch2)
        }
        decoded.labelZoom = min(max(decoded.labelZoom, 1.0), 2.4)
        decoded.labelOffsetX = min(max(decoded.labelOffsetX, -1.0), 1.0)
        decoded.labelOffsetY = min(max(decoded.labelOffsetY, -1.0), 1.0)
        return decoded
    }

    nonisolated static func save(_ design: VirtualCartDesign, in gameDir: URL) throws {
        let fm = FileManager.default
        let dir = dmDir(in: gameDir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(design)
        try data.write(to: designURL(in: gameDir), options: .atomic)
    }

    nonisolated static func resetDesign(in gameDir: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: designURL(in: gameDir))
        try? fm.removeItem(at: customLabelURL(in: gameDir))
        try? fm.removeItem(at: customBannerURL(in: gameDir))
    }

    // MARK: - Media Importers (Security-Scoped Safe & Atomic)

    nonisolated static func hasCustomFile(_ kind: BeamCartMediaKind, in gameDir: URL) -> Bool {
        let dm = dmDir(in: gameDir)
        switch kind {
        case .heroArt:
            return isNonEmptyRegularFile(dm.appending(path: "art.jpg"))
                || isNonEmptyRegularFile(dm.appending(path: "art.png"))
        case .heroVideo:
            return isNonEmptyRegularFile(dm.appending(path: "art_video.mp4"))
                || isNonEmptyRegularFile(dm.appending(path: "art_video.mov"))
                || isNonEmptyRegularFile(dm.appending(path: "art.mp4"))
        case .logo:
            return isNonEmptyRegularFile(dm.appending(path: "logo.png"))
        case .gameIcon:
            return isNonEmptyRegularFile(dm.appending(path: "icon.jpg"))
                || isNonEmptyRegularFile(dm.appending(path: "icon.png"))
                || isNonEmptyRegularFile(dm.appending(path: "icon.jpeg"))
        }
    }

    nonisolated static func importMedia(_ kind: BeamCartMediaKind, from url: URL, into gameDir: URL) throws {
        switch kind {
        case .heroArt: try importHeroArt(from: url, into: gameDir)
        case .heroVideo: try importHeroVideo(from: url, into: gameDir)
        case .logo: try importLogo(from: url, into: gameDir)
        case .gameIcon: try importGameIcon(from: url, into: gameDir)
        }
    }

    nonisolated static func clearMedia(_ kind: BeamCartMediaKind, in gameDir: URL) {
        let fm = FileManager.default
        let dm = dmDir(in: gameDir)
        switch kind {
        case .heroArt:
            try? fm.removeItem(at: dm.appending(path: "art.jpg"))
            try? fm.removeItem(at: dm.appending(path: "art.png"))
        case .heroVideo:
            try? fm.removeItem(at: dm.appending(path: "art_video.mp4"))
            try? fm.removeItem(at: dm.appending(path: "art_video.mov"))
            try? fm.removeItem(at: dm.appending(path: "art.mp4"))
        case .logo:
            try? fm.removeItem(at: dm.appending(path: "logo.png"))
        case .gameIcon:
            try? fm.removeItem(at: dm.appending(path: "icon.jpg"))
            try? fm.removeItem(at: dm.appending(path: "icon.png"))
            try? fm.removeItem(at: dm.appending(path: "icon.jpeg"))
        }
    }

    nonisolated static func importHeroArt(from url: URL, into gameDir: URL) throws {
        try writeDownsampledJPEG(from: url, to: dmDir(in: gameDir).appending(path: "art.jpg"), maxSide: 1920, quality: 0.90) { fm, dm in
            try? fm.removeItem(at: dm.appending(path: "art.png"))
        }
    }

    nonisolated static func importGameIcon(from url: URL, into gameDir: URL) throws {
        try writeDownsampledJPEG(from: url, to: dmDir(in: gameDir).appending(path: "icon.jpg"), maxSide: 1024, quality: 0.92) { fm, dm in
            try? fm.removeItem(at: dm.appending(path: "icon.png"))
            try? fm.removeItem(at: dm.appending(path: "icon.jpeg"))
        }
    }

    nonisolated static func importCustomCartLabel(from url: URL, into gameDir: URL) throws {
        try writeDownsampledJPEG(from: url, to: customLabelURL(in: gameDir), maxSide: 1024, quality: 0.90)
    }

    nonisolated static func importLogo(from url: URL, into gameDir: URL) throws {
        try writeDownsampledPNG(from: url, to: dmDir(in: gameDir).appending(path: "logo.png"), maxSide: 1200)
    }

    nonisolated static func importCustomCartBanner(from url: URL, into gameDir: URL) throws {
        try writeDownsampledPNG(from: url, to: customBannerURL(in: gameDir), maxSide: 1024)
    }

    nonisolated static func importHeroVideo(from url: URL, into gameDir: URL) throws {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dm = dmDir(in: gameDir)
        try fm.createDirectory(at: dm, withIntermediateDirectories: true)
        let isMov = url.pathExtension.lowercased() == "mov"
        let dstName = isMov ? "art_video.mov" : "art_video.mp4"
        let staleName = isMov ? "art_video.mp4" : "art_video.mov"
        let dst = dm.appending(path: dstName)
        let tmp = dm.appending(path: "\(dstName).tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: url, to: tmp)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dst)
        }
        try? fm.removeItem(at: dm.appending(path: staleName))
        try? fm.removeItem(at: dm.appending(path: "art.mp4"))
    }

    nonisolated private static func loadPickedImage(from url: URL, maxSide: CGFloat) throws -> UIImage {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }

        // Prefer ImageIO thumbnail decoding to downsample high-res iPhone photos in-flight
        // with EXIF orientation applied and alpha preserved (avoiding large RAM spikes).
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let pw = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let ph = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let needsResize = max(pw, ph) > Double(maxSide)
            let cgImg: CGImage?
            if !needsResize && orientation == 1 && pw > 0 && ph > 0 {
                cgImg = CGImageSourceCreateImageAtIndex(
                    src,
                    0,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                )
            } else {
                let targetMax = Int(max(1, min(maxSide, max(pw, ph) > 0 ? max(pw, ph) : Double(maxSide))).rounded())
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: targetMax,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }
            if let cgImg {
                return UIImage(cgImage: cgImg)
            }
        }

        let data = try Data(contentsOf: url)
        guard let raw = UIImage(data: data) else {
            throw NSError(
                domain: "VirtualCartDesignStore",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "The selected file could not be decoded as an image."]
            )
        }
        let sz = raw.size
        let longest = max(sz.width, sz.height)
        guard longest > maxSide || raw.imageOrientation != .up, longest > 0 else { return raw }
        let scale = longest > maxSide ? (maxSide / longest) : 1.0
        let target = CGSize(width: (sz.width * scale).rounded(), height: (sz.height * scale).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            raw.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    nonisolated private static func writeDownsampledJPEG(
        from src: URL,
        to dst: URL,
        maxSide: CGFloat,
        quality: CGFloat,
        cleanup: ((FileManager, URL) -> Void)? = nil
    ) throws {
        let img = try loadPickedImage(from: src, maxSide: maxSide)
        guard let jpeg = img.jpegData(compressionQuality: quality) else {
            throw NSError(
                domain: "VirtualCartDesignStore",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Could not encode image as JPEG."]
            )
        }
        let fm = FileManager.default
        let dm = dst.deletingLastPathComponent()
        try fm.createDirectory(at: dm, withIntermediateDirectories: true)
        try jpeg.write(to: dst, options: .atomic)
        cleanup?(fm, dm)
    }

    nonisolated private static func writeDownsampledPNG(from src: URL, to dst: URL, maxSide: CGFloat) throws {
        let img = try loadPickedImage(from: src, maxSide: maxSide)
        guard let png = img.pngData() else {
            throw NSError(
                domain: "VirtualCartDesignStore",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Could not encode image as PNG."]
            )
        }
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: dst, options: .atomic)
    }
}

// MARK: - Hex Color Helpers

extension UIColor {
    convenience init(cartHex hex: String, fallback: UIColor = .darkGray) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            self.init(cgColor: fallback.cgColor)
            return
        }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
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
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            if let srgb = CGColorSpace(name: CGColorSpace.sRGB),
               let converted = ui.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
               let comps = converted.components, comps.count >= 3 {
                r = comps[0]; g = comps[1]; b = comps[2]
            } else {
                return "#2B2D32"
            }
        }
        let ri = Int((min(max(r, 0), 1) * 255.0).rounded())
        let gi = Int((min(max(g, 0), 1) * 255.0).rounded())
        let bi = Int((min(max(b, 0), 1) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

enum VirtualCartExportStyle: String, Identifiable {
    case transparentPNG
    case squareIconCard

    var id: String { rawValue }
    var filenameSuffix: String { self == .transparentPNG ? "Cart" : "Icon1024" }
}

extension VirtualCartDesignStore {
    nonisolated static func resolvedLogoURL(for game: ConsoleGameItem) -> URL? {
        if let dir = game.directoryURL {
            for sub in ["dm", "art"] {
                let u = dir.appending(path: "\(sub)/logo.png")
                if isNonEmptyRegularFile(u) { return u }
            }
        }
        return game.logoURL.flatMap { isNonEmptyRegularFile($0) ? $0 : nil }
    }

    nonisolated static func resolvedFallbackLabelArtURL(for game: ConsoleGameItem) -> URL? {
        if let dir = game.directoryURL {
            for sub in ["dm", "art"] {
                for name in ["art.jpg", "art.png", "hero.jpg", "hero.png"] {
                    let u = dir.appending(path: "\(sub)/\(name)")
                    if isNonEmptyRegularFile(u) { return u }
                }
            }
        }
        if let hero = game.heroArtURL, isNonEmptyRegularFile(hero) { return hero }
        if let dir = game.directoryURL {
            for sub in ["dm", "art"] {
                for name in ["icon.jpg", "icon.png", "icon.jpeg"] {
                    let u = dir.appending(path: "\(sub)/\(name)")
                    if isNonEmptyRegularFile(u) { return u }
                }
            }
        }
        return game.iconURL.flatMap { isNonEmptyRegularFile($0) ? $0 : nil }
    }

    @MainActor
    private static let decodedImageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    @MainActor
    static func purgeMemoryCache() {
        decodedImageCache.removeAllObjects()
    }

    @MainActor
    private static func cachedImage(at url: URL) -> UIImage? {
        guard isNonEmptyRegularFile(url) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let key = "\(url.path)|\(mtime)|\(size)" as NSString
        if let hit = decodedImageCache.object(forKey: key) {
            return hit
        }
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        if let cg = img.cgImage {
            guard cg.width > 0, cg.height > 0 else { return nil }
        } else {
            guard img.size.width > 0, img.size.height > 0 else { return nil }
        }
        let cost = img.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        decodedImageCache.setObject(img, forKey: key, cost: cost)
        return img
    }

    @MainActor
    static func renderLabelTexture(
        game: ConsoleGameItem,
        design: VirtualCartDesign,
        size: CGSize = CGSize(width: 640, height: 906)
    ) -> UIImage? {
        let labelURL: URL? = {
            if design.usesCustomLabelArt, let dir = game.directoryURL,
               let custom = resolvedCustomLabelURL(in: dir) {
                return custom
            }
            return resolvedFallbackLabelArtURL(for: game)
        }()
        let bannerURL: URL? = {
            guard design.bannerStyle == .customImage, let dir = game.directoryURL else { return nil }
            return resolvedCustomBannerURL(in: dir)
        }()
        let labelImg = labelURL.flatMap { cachedImage(at: $0) }
        let bannerImg = bannerURL.flatMap { cachedImage(at: $0) }
        let logoImg = design.showLogoOnLabel ? resolvedLogoURL(for: game).flatMap { cachedImage(at: $0) } : nil

        let view = VirtualCartCardView(
            game: game,
            design: design,
            preloadedLabelArt: labelImg,
            preloadedBannerArt: bannerImg,
            preloadedLogo: logoImg,
            stickerOnly: true
        )
        .frame(width: size.width, height: size.height)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1.0
        renderer.isOpaque = true
        return renderer.uiImage
    }

    @MainActor
    static func exportCartImage(
        game: ConsoleGameItem,
        design: VirtualCartDesign,
        style: VirtualCartExportStyle
    ) throws -> URL {
        let fm = FileManager.default
        let labelURL: URL? = {
            if design.usesCustomLabelArt, let dir = game.directoryURL,
               let custom = resolvedCustomLabelURL(in: dir) {
                return custom
            }
            return resolvedFallbackLabelArtURL(for: game)
        }()
        let bannerURL: URL? = {
            guard design.bannerStyle == .customImage, let dir = game.directoryURL else { return nil }
            return resolvedCustomBannerURL(in: dir)
        }()
        let labelImg = labelURL.flatMap { cachedImage(at: $0) }
        let bannerImg = bannerURL.flatMap { cachedImage(at: $0) }
        let logoImg = design.showLogoOnLabel ? resolvedLogoURL(for: game).flatMap { cachedImage(at: $0) } : nil

        let card = VirtualCartCardView(
            game: game,
            design: design,
            preloadedLabelArt: labelImg,
            preloadedBannerArt: bannerImg,
            preloadedLogo: logoImg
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
        guard let image = renderer.uiImage, let png = image.pngData() else {
            throw NSError(
                domain: "VirtualCartDesignStore",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "Failed to render cartridge image."]
            )
        }
        let safeTID = game.titleID.uppercased()
        let outURL = fm.temporaryDirectory.appending(path: "NX18-\(safeTID)-\(style.filenameSuffix).png")
        try? fm.removeItem(at: outURL)
        try png.write(to: outURL, options: .atomic)
        return outURL
    }
}

// MARK: - Authentic Physical Switch 1 / Switch 2 Cartridge Card

struct VirtualCartCardView: View {
    let game: ConsoleGameItem
    let design: VirtualCartDesign
    var revision: Int = 0
    var preloadedLabelArt: UIImage? = nil
    var preloadedBannerArt: UIImage? = nil
    var preloadedLogo: UIImage? = nil
    var stickerOnly: Bool = false

    private var labelArtURL: URL? {
        if design.usesCustomLabelArt, let dir = game.directoryURL,
           let custom = VirtualCartDesignStore.resolvedCustomLabelURL(in: dir) {
            return custom
        }
        return VirtualCartDesignStore.resolvedFallbackLabelArtURL(for: game)
    }

    private var customBannerURL: URL? {
        guard design.bannerStyle == .customImage, let dir = game.directoryURL else { return nil }
        return VirtualCartDesignStore.resolvedCustomBannerURL(in: dir)
    }

    private var resolvedLogoURL: URL? {
        VirtualCartDesignStore.resolvedLogoURL(for: game)
    }

    var body: some View {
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
                // Molded plastic cartridge shell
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
                    CartDownChevron()
                        .fill(Color.black.opacity(0.26))
                        .frame(width: w * 0.145, height: h * 0.042)
                        .overlay(
                            CartDownChevron()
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
        ZStack {
            if design.bannerStyle == .customImage, let preloadedBannerArt {
                Image(uiImage: preloadedBannerArt)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else if design.bannerStyle == .customImage, let bannerURL = customBannerURL {
                CachedFileImage(url: bannerURL, contentMode: .fill) {
                    bColor
                }
                .id("\(bannerURL.path)-\(revision)")
            } else if design.bannerStyle == .nx18 {
                let uiBanner = UIColor(
                    cartHex: design.bannerColorHex,
                    fallback: UIColor(red: 0.90, green: 0.0, blue: 0.07, alpha: 1.0)
                )
                let topColor: Color = {
                    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    if uiBanner.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
                        return Color(uiColor: UIColor(hue: h, saturation: s, brightness: min(max(b + 0.04, 0.02), 1.0), alpha: a))
                    }
                    return bColor
                }()
                let bottomColor: Color = {
                    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    if uiBanner.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
                        return Color(uiColor: UIColor(hue: h, saturation: s, brightness: min(max(b - 0.10, 0.02), 1.0), alpha: a))
                    }
                    return bColor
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
                            MiniJoyConGlyph()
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
                    MiniJoyConGlyph()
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
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.14, blue: 0.19), Color(red: 0.07, green: 0.08, blue: 0.11)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let preloadedLabelArt {
                Image(uiImage: preloadedLabelArt)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .scaleEffect(design.labelZoom)
                    .offset(
                        x: design.labelOffsetX * width * 0.45,
                        y: design.labelOffsetY * height * 0.45
                    )
            } else if let artURL = labelArtURL {
                CachedFileImage(url: artURL, contentMode: .fill) {
                    Color.clear
                }
                .id("\(artURL.path)-\(revision)")
                .frame(width: width, height: height)
                .scaleEffect(design.labelZoom)
                .offset(
                    x: design.labelOffsetX * width * 0.45,
                    y: design.labelOffsetY * height * 0.45
                )
            } else {
                Text(game.name)
                    .font(.system(size: max(7, width * 0.11), weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(width * 0.08)
            }

            if design.showLogoOnLabel, let preloadedLogo {
                VStack {
                    Spacer()
                    Image(uiImage: preloadedLogo)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: width * 0.78, maxHeight: height * 0.40)
                        .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
                        .padding(.bottom, height * 0.07)
                }
                .frame(width: width, height: height)
            } else if design.showLogoOnLabel, let logoURL = resolvedLogoURL {
                VStack {
                    Spacer()
                    CachedFileImage(url: logoURL, contentMode: .fit) {
                        Color.clear
                    }
                    .id("\(logoURL.path)-\(revision)")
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

private struct CartDownChevron: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct MiniJoyConGlyph: View {
    var body: some View {
        HStack(spacing: 1.5) {
            // Left Joy-Con outline with filled dot
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .strokeBorder(.white, lineWidth: 1.3)
                .overlay(alignment: .top) {
                    Circle().fill(.white).frame(width: 2.8, height: 2.8).padding(.top, 2.5)
                }
            // Right solid Joy-Con with cutout dot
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

// MARK: - Interactive Virtual Cart Designer Sheet

struct VirtualCartDesignerSheet: View {
    let game: ConsoleGameItem
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var design: VirtualCartDesign
    @State private var shellColor: Color
    @State private var bannerColor: Color
    @State private var activePick: DesignerPickRequest?
    @State private var previewRevision: Int = 0
    @State private var exportedImageURL: URL?
    @State private var previewMode: DesignerPreviewMode = .card2D
    @State private var show3DShowcase: Bool = false
    @State private var arQuickLookURL: URL?
    @State private var errorMessage: String?

    private enum DesignerPreviewMode: String, CaseIterable, Identifiable {
        case card2D = "2D Card"
        case model3D = "3D Model"
        var id: String { rawValue }
    }

    private enum DesignerImageTarget: Identifiable, Sendable {
        case labelArt
        case bannerImage
        var id: Self { self }
    }

    private struct DesignerPickRequest: Identifiable {
        let id = UUID()
        let target: DesignerImageTarget
        let source: BeamMediaPickSource
    }

    init(game: ConsoleGameItem, onSaved: @escaping () -> Void) {
        self.game = game
        self.onSaved = onSaved
        let loaded = VirtualCartDesignStore.load(
            gameDir: game.directoryURL,
            titleID: game.titleID,
            isSwitch2: game.isSwitch2
        )
        _design = State(initialValue: loaded)
        _shellColor = State(initialValue: Color(cartHex: loaded.shellColorHex))
        _bannerColor = State(initialValue: Color(cartHex: loaded.bannerColorHex))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Live physical cartridge preview (2D Card / Interactive 3D Model)
                    VStack(spacing: 10) {
                        Picker("Preview Mode", selection: $previewMode) {
                            ForEach(DesignerPreviewMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)

                        if previewMode == .card2D {
                            VirtualCartCardView(game: game, design: design, revision: previewRevision)
                                .frame(width: 196)
                                .shadow(color: .black.opacity(0.55), radius: 18, y: 10)
                        } else {
                            VirtualCart3DView(
                                game: game,
                                design: design,
                                revision: previewRevision,
                                cameraPreset: .hero,
                                autoSpin: true
                            )
                            .frame(height: 280)
                            .frame(maxWidth: .infinity)
                        }

                        HStack(spacing: 8) {
                            Button {
                                launchARQuickLook()
                            } label: {
                                Label("View in AR", systemImage: "arkit")
                                    .nxFont(.caption, weight: .bold)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(NX18Palette.cyan))
                            }
                            .buttonStyle(.plain)

                            Button {
                                show3DShowcase = true
                            } label: {
                                Label("Full 3D", systemImage: "arrow.up.left.and.arrow.down.right")
                                    .nxFont(.caption, weight: .bold)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.white.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        }

                        Text(game.name)
                            .nxFont(.caption, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 8)

                    if let errorMessage {
                        Text(errorMessage)
                            .nxFont(.caption)
                            .foregroundStyle(IOSWidgetTheme.coral)
                    }

                    // Shell color
                    designerCard("Cartridge Shell Color") {
                        swatchRow(VirtualCartDesign.shellPresets, selectedHex: design.shellColorHex) { hex in
                            design.shellColorHex = hex
                            shellColor = Color(cartHex: hex)
                        }
                        ColorPicker("Custom Shell Color", selection: $shellColor, supportsOpacity: false)
                            .onChange(of: shellColor) { _, next in
                                design.shellColorHex = next.toCartHex()
                            }
                    }

                    // Top Banner
                    designerCard("Top Header Banner") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(CartBannerStyle.allCases) { style in
                                    let active = design.bannerStyle == style
                                    Button {
                                        let prevDefault = VirtualCartDesign.defaultCode(titleID: game.titleID, bannerStyle: design.bannerStyle)
                                        design.bannerStyle = style
                                        if design.bottomCode == prevDefault {
                                            design.bottomCode = VirtualCartDesign.defaultCode(titleID: game.titleID, bannerStyle: style)
                                        }
                                    } label: {
                                        Text(style.label)
                                            .nxFont(.caption, weight: active ? .bold : .medium)
                                            .foregroundStyle(active ? .black : .white)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(Capsule().fill(active ? NX18Palette.cyan : Color.white.opacity(0.10)))
                                    }
                                    .buttonStyle(.plain)
                                }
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
                        ColorPicker("Custom Banner Color", selection: $bannerColor, supportsOpacity: false)
                            .onChange(of: bannerColor) { _, next in
                                design.bannerColorHex = next.toCartHex()
                            }

                        Menu {
                            Button {
                                activePick = DesignerPickRequest(target: .bannerImage, source: .photos)
                            } label: {
                                Label("Choose from Photos…", systemImage: "photo.on.rectangle")
                            }
                            Button {
                                activePick = DesignerPickRequest(target: .bannerImage, source: .files)
                            } label: {
                                Label("Choose from Files…", systemImage: "folder")
                            }
                        } label: {
                            Label("Import Custom Banner Image…", systemImage: "photo.badge.plus")
                                .nxFont(.caption, weight: .bold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(NX18Palette.cyan)
                    }

                    // Label Artwork
                    designerCard("Label Artwork & Framing") {
                        Toggle("Use Custom Label Art", isOn: $design.usesCustomLabelArt)
                        Menu {
                            Button {
                                activePick = DesignerPickRequest(target: .labelArt, source: .photos)
                            } label: {
                                Label("Choose from Photos…", systemImage: "photo.on.rectangle")
                            }
                            Button {
                                activePick = DesignerPickRequest(target: .labelArt, source: .files)
                            } label: {
                                Label("Choose from Files…", systemImage: "folder")
                            }
                        } label: {
                            Label("Import Custom Cart Art…", systemImage: "photo.on.rectangle.angled")
                                .nxFont(.caption, weight: .bold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(NX18Palette.cyan)

                        Toggle("Show Game Logo Overlay", isOn: $design.showLogoOnLabel)

                        VStack(spacing: 8) {
                            HStack {
                                Text("Zoom")
                                    .nxFont(.caption)
                                Spacer()
                                Text(String(format: "%.2fx", design.labelZoom))
                                    .nxFont(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $design.labelZoom, in: 1.0...2.4)

                            HStack {
                                Text("Horizontal")
                                    .nxFont(.caption)
                                Spacer()
                                Button("Center") {
                                    design.labelOffsetX = 0
                                    design.labelOffsetY = 0
                                    design.labelZoom = 1.0
                                }
                                .nxFont(.caption2, weight: .bold)
                            }
                            Slider(value: $design.labelOffsetX, in: -1.0...1.0)

                            HStack {
                                Text("Vertical")
                                    .nxFont(.caption)
                                Spacer()
                            }
                            Slider(value: $design.labelOffsetY, in: -1.0...1.0)
                        }
                    }

                    // Bottom Code
                    designerCard("Bottom Product Code") {
                        HStack {
                            TextField("LB-XXXXX-USA-0", text: $design.bottomCode)
                                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                            Button("Auto") {
                                design.bottomCode = VirtualCartDesign.defaultCode(
                                    titleID: game.titleID,
                                    bannerStyle: design.bannerStyle
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Toggle("Light Code Strip", isOn: $design.lightBottomStrip)
                    }

                    Button(role: .destructive) {
                        if let dir = game.directoryURL {
                            VirtualCartDesignStore.resetDesign(in: dir)
                        }
                        let def = VirtualCartDesign.defaultDesign(titleID: game.titleID, isSwitch2: game.isSwitch2)
                        design = def
                        shellColor = Color(cartHex: def.shellColorHex)
                        bannerColor = Color(cartHex: def.bannerColorHex)
                        previewRevision += 1
                    } label: {
                        Label("Reset Cart Design to Default", systemImage: "arrow.counterclockwise")
                            .nxFont(.caption, weight: .bold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(IOSWidgetTheme.coral)
                }
                .padding(16)
            }
            .navigationTitle("Cart Designer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Menu {
                            Button {
                                exportPreview(.transparentPNG)
                            } label: {
                                Label("Export Transparent PNG", systemImage: "square.dashed")
                            }
                            Button {
                                exportPreview(.squareIconCard)
                            } label: {
                                Label("Export 1024×1024 Icon / Showcase", systemImage: "square.fill")
                            }
                            Divider()
                            Button {
                                exportUSDZModel()
                            } label: {
                                Label("Export 3D Model (.usdz)", systemImage: "cube.transparent")
                            }
                            Button {
                                launchARQuickLook()
                            } label: {
                                Label("View in AR Quick Look", systemImage: "arkit")
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Export Cart Image")

                        Button("Save") {
                            saveAndClose()
                        }
                        .fontWeight(.bold)
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { exportedImageURL != nil },
                set: { if !$0 { exportedImageURL = nil } }
            )) {
                if let url = exportedImageURL {
                    BeamActivityShareSheet(items: [url])
                }
            }
            .sheet(isPresented: $show3DShowcase) {
                VirtualCart3DShowcaseSheet(
                    game: game,
                    designOverride: design,
                    revision: previewRevision
                )
            }
            .fullScreenCover(isPresented: Binding(
                get: { arQuickLookURL != nil },
                set: { if !$0 { arQuickLookURL = nil } }
            )) {
                if let url = arQuickLookURL {
                    VirtualCartARQuickLookSheet(url: url)
                        .ignoresSafeArea()
                }
            }
            .sheet(item: $activePick) { req in
                switch req.source {
                case .photos:
                    BeamMediaPhotoPicker(isVideo: false) { result in
                        activePick = nil
                        switch result {
                        case .success(let pickedURL):
                            if let pickedURL {
                                importDesignerImage(target: req.target, from: pickedURL)
                            }
                        case .failure(let err):
                            errorMessage = err.localizedDescription
                        }
                    }
                    .ignoresSafeArea()
                case .files:
                    BeamMediaDocumentPicker(contentTypes: [.image]) { pickedURL in
                        activePick = nil
                        if let pickedURL {
                            importDesignerImage(target: req.target, from: pickedURL)
                        }
                    }
                    .ignoresSafeArea()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func importDesignerImage(target: DesignerImageTarget, from src: URL) {
        let dir = game.directoryURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(NX18_GAMES_REL_DIR)/\(game.titleID.uppercased())", directoryHint: .isDirectory)
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        errorMessage = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    defer {
                        if src.standardizedFileURL.path.hasPrefix(tempRoot) {
                            try? FileManager.default.removeItem(at: src)
                        }
                    }
                    switch target {
                    case .labelArt:
                        try VirtualCartDesignStore.importCustomCartLabel(from: src, into: dir)
                    case .bannerImage:
                        try VirtualCartDesignStore.importCustomCartBanner(from: src, into: dir)
                    }
                }.value
                switch target {
                case .labelArt:
                    design.usesCustomLabelArt = true
                case .bannerImage:
                    design.bannerStyle = .customImage
                }
                previewRevision += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func designerCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .nxFont(.caption2, weight: .bold)
                .tracking(0.8)
                .foregroundStyle(NX18Palette.cyan)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
    }

    private func swatchRow(
        _ presets: [(name: String, hex: String)],
        selectedHex: String,
        onPick: @escaping (String) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(presets, id: \.hex) { item in
                    let isSelected = selectedHex.uppercased() == item.hex.uppercased()
                    Button {
                        onPick(item.hex)
                    } label: {
                        Circle()
                            .fill(Color(cartHex: item.hex))
                            .frame(width: 28, height: 28)
                            .overlay(
                                Circle()
                                    .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.25), lineWidth: isSelected ? 2.5 : 1)
                            )
                            .padding(2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.name)
                }
            }
        }
    }

    private func exportPreview(_ style: VirtualCartExportStyle) {
        do {
            errorMessage = nil
            exportedImageURL = try VirtualCartDesignStore.exportCartImage(
                game: game,
                design: design,
                style: style
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportUSDZModel() {
        do {
            errorMessage = nil
            exportedImageURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func launchARQuickLook() {
        do {
            errorMessage = nil
            arQuickLookURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveAndClose() {
        guard let dir = game.directoryURL else {
            dismiss()
            return
        }
        do {
            try VirtualCartDesignStore.save(design, in: dir)
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
