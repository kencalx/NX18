// Per-Mii custom outfit textures (shirt decal/wrap, bottoms, hat, backdrop) and attachable 3D props
// (.usdz, .usz, .obj, .dae, .scn) loaded via SceneKit + ModelIO and stored under
// Miis/CustomAssets/<createIDHex>/ without touching Nintendo's 88-byte CharInfoDB.bin.
import CoreGraphics
import Foundation
import ImageIO
import ModelIO
import SceneKit
import SceneKit.ModelIO
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum NX18MiiShirtTextureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case chestDecal
    case fullWrap

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chestDecal: "Chest Logo"
        case .fullWrap: "Full Wrap"
        }
    }
}

public enum NX18MiiPropSocket: String, Codable, CodingKeyRepresentable, CaseIterable, Identifiable, Sendable {
    case head
    case rightHand
    case leftHand
    case back

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .head: "Head / Hat"
        case .rightHand: "Right Hand"
        case .leftHand: "Left Hand"
        case .back: "Back"
        }
    }

    public var symbol: String {
        switch self {
        case .head: "crown"
        case .rightHand: "hand.raised"
        case .leftHand: "hand.raised.fill"
        case .back: "backpack"
        }
    }

    /// Canonical SceneKit node name on the articulated Mii rig.
    public var socketNodeName: String {
        switch self {
        case .head: "socket_head"
        case .rightHand: "socket_rightHand"
        case .leftHand: "socket_leftHand"
        case .back: "socket_back"
        }
    }

    /// Normalized target largest-dimension span in rig world units (head height ≈ 1.55).
    public var targetSpan: Float {
        switch self {
        case .head: 1.45
        case .rightHand: 0.85
        case .leftHand: 0.85
        case .back: 1.35
        }
    }
}

public enum NX18MiiTextureSlot: String, CaseIterable, Sendable {
    case shirt
    case bottoms
    case hat
    case backdrop

    public var storedFilename: String {
        switch self {
        case .shirt: "shirt.png"
        case .bottoms: "bottoms.png"
        case .hat: "hat.png"
        case .backdrop: "backdrop.png"
        }
    }
}

public struct NX18MiiPropAttachment: Codable, Equatable, Hashable, Sendable {
    public var filename: String
    public var displayName: String
    public var scale: Float
    public var rotXQuarterTurns: Int
    public var rotYQuarterTurns: Int
    public var rotZQuarterTurns: Int

    public init(
        filename: String,
        displayName: String,
        scale: Float = 1.0,
        rotXQuarterTurns: Int = 0,
        rotYQuarterTurns: Int = 0,
        rotZQuarterTurns: Int = 0
    ) {
        self.filename = filename
        self.displayName = displayName
        self.scale = scale
        self.rotXQuarterTurns = rotXQuarterTurns
        self.rotYQuarterTurns = rotYQuarterTurns
        self.rotZQuarterTurns = rotZQuarterTurns
    }
}

public struct NX18MiiCustomLoadout: Codable, Equatable, Sendable {
    public var shirtTextureFilename: String?
    public var shirtTextureMode: NX18MiiShirtTextureMode
    public var customShirtHex: String?
    public var bottomsTextureFilename: String?
    public var customBottomsHex: String?
    public var hatTextureFilename: String?
    public var backdropImageFilename: String?
    public var props: [NX18MiiPropSocket: NX18MiiPropAttachment]
    public var updatedAt: TimeInterval

    public init(
        shirtTextureFilename: String? = nil,
        shirtTextureMode: NX18MiiShirtTextureMode = .chestDecal,
        customShirtHex: String? = nil,
        bottomsTextureFilename: String? = nil,
        customBottomsHex: String? = nil,
        hatTextureFilename: String? = nil,
        backdropImageFilename: String? = nil,
        props: [NX18MiiPropSocket: NX18MiiPropAttachment] = [:],
        updatedAt: TimeInterval = 0
    ) {
        self.shirtTextureFilename = shirtTextureFilename
        self.shirtTextureMode = shirtTextureMode
        self.customShirtHex = customShirtHex
        self.bottomsTextureFilename = bottomsTextureFilename
        self.customBottomsHex = customBottomsHex
        self.hatTextureFilename = hatTextureFilename
        self.backdropImageFilename = backdropImageFilename
        self.props = props
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        shirtTextureFilename == nil &&
        customShirtHex == nil &&
        bottomsTextureFilename == nil &&
        customBottomsHex == nil &&
        hatTextureFilename == nil &&
        backdropImageFilename == nil &&
        props.isEmpty
    }

    public static func parseHexColor(_ hex: String?) -> NX18MiiRGB? {
        guard let raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return nil }
        return NX18MiiRGB(hex: val)
    }

    public static func formatHexColor(_ rgb: NX18MiiRGB) -> String {
        let r = max(0, min(255, Int((rgb.r * 255.0).rounded())))
        let g = max(0, min(255, Int((rgb.g * 255.0).rounded())))
        let b = max(0, min(255, Int((rgb.b * 255.0).rounded())))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

public enum NX18MiiCustomAssetError: LocalizedError, Sendable {
    case invalidCreateID
    case invalidImage
    case unsupportedPropFormat(String)
    case propTooLarge(Int)
    case invalidPropModel

    public var errorDescription: String? {
        switch self {
        case .invalidCreateID:
            return "Invalid Mii identifier."
        case .invalidImage:
            return "Could not decode image. Use a PNG, JPEG, HEIC, or WebP file."
        case .unsupportedPropFormat(let ext):
            return "Unsupported 3D model format (.\(ext)). Supported formats: .usdz, .obj, .dae, .scn."
        case .propTooLarge(let mb):
            return "3D model file is too large (\(mb) MB; limit is 64 MB)."
        case .invalidPropModel:
            return "Could not load 3D geometry from the selected model file."
        }
    }
}

public final class NX18MiiCustomAssetStore: @unchecked Sendable {
    public static let shared = NX18MiiCustomAssetStore()
    public static let maxTextureDimension = 2048
    public static let maxPropBytes = 64 * 1024 * 1024
    public static let allowedPropExtensions: Set<String> = ["usdz", "usz", "obj", "dae", "scn"]

    public let miisRoot: URL
    public let allowsImplicitICloudSync: Bool
    private let lock = NSLock()

    public init(
        miisRoot: URL = NX18MiiPaths.localMiisRoot(),
        allowsImplicitICloudSync: Bool? = nil
    ) {
        self.miisRoot = miisRoot
        let isDefaultLocalStore =
            miisRoot.standardizedFileURL == NX18MiiPaths.localMiisRoot().standardizedFileURL &&
            !NX18MiiStore.isRunningUnderUnitTests
        self.allowsImplicitICloudSync = allowsImplicitICloudSync ?? isDefaultLocalStore
    }

    public static func sanitizedID(_ createIDHex: String) -> String? {
        let safe = String(createIDHex.lowercased().filter(\.isHexDigit))
        return safe.isEmpty ? nil : safe
    }

    public func customAssetsRoot() -> URL {
        miisRoot.appendingPathComponent("CustomAssets", isDirectory: true)
    }

    public func assetDirectory(for createIDHex: String) -> URL? {
        guard let safe = Self.sanitizedID(createIDHex) else { return nil }
        return customAssetsRoot().appendingPathComponent(safe, isDirectory: true)
    }

    public func loadLoadout(for createIDHex: String) -> NX18MiiCustomLoadout {
        lock.lock()
        defer { lock.unlock() }
        guard let dir = assetDirectory(for: createIDHex) else { return NX18MiiCustomLoadout() }
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode(NX18MiiCustomLoadout.self, from: data) else {
            return NX18MiiCustomLoadout()
        }
        return decoded
    }

    public func saveLoadout(_ rawLoadout: NX18MiiCustomLoadout, for createIDHex: String) throws {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        var loadout = rawLoadout
        loadout.updatedAt = Date().timeIntervalSince1970

        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        if loadout.isEmpty {
            try? fm.removeItem(at: dir)
            syncAssetDirectoryToICloudInBackground(safeID: safe, deleted: true)
            return
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(loadout)
        try data.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        syncAssetDirectoryToICloudInBackground(safeID: safe, deleted: false)
    }

    @discardableResult
    public func importTexture(
        from sourceURL: URL,
        slot: NX18MiiTextureSlot,
        for createIDHex: String
    ) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        guard let imgData = try? Data(contentsOf: sourceURL),
              let decoded = Self.decodeAndNormalizeImage(imgData, maxDimension: Self.maxTextureDimension),
              let pngData = Self.encodePNG(decoded) else {
            throw NX18MiiCustomAssetError.invalidImage
        }

        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = slot.storedFilename
        try pngData.write(to: dir.appendingPathComponent(filename), options: .atomic)

        var loadout = loadLoadout(for: safe)
        switch slot {
        case .shirt: loadout.shirtTextureFilename = filename
        case .bottoms: loadout.bottomsTextureFilename = filename
        case .hat: loadout.hatTextureFilename = filename
        case .backdrop: loadout.backdropImageFilename = filename
        }
        try saveLoadout(loadout, for: safe)
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return loadout
    }

    @discardableResult
    public func clearTexture(slot: NX18MiiTextureSlot, for createIDHex: String) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        var loadout = loadLoadout(for: safe)
        let oldName: String?
        switch slot {
        case .shirt:
            oldName = loadout.shirtTextureFilename
            loadout.shirtTextureFilename = nil
        case .bottoms:
            oldName = loadout.bottomsTextureFilename
            loadout.bottomsTextureFilename = nil
        case .hat:
            oldName = loadout.hatTextureFilename
            loadout.hatTextureFilename = nil
        case .backdrop:
            oldName = loadout.backdropImageFilename
            loadout.backdropImageFilename = nil
        }
        if let oldName {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(oldName))
        }
        try saveLoadout(loadout, for: safe)
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return loadout
    }

    @discardableResult
    public func importProp(
        from sourceURL: URL,
        socket: NX18MiiPropSocket,
        for createIDHex: String
    ) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let ext = sourceURL.pathExtension.lowercased()
        guard Self.allowedPropExtensions.contains(ext) else {
            throw NX18MiiCustomAssetError.unsupportedPropFormat(ext.isEmpty ? "unknown" : ext)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else { throw NX18MiiCustomAssetError.invalidPropModel }
        if size > Self.maxPropBytes {
            throw NX18MiiCustomAssetError.propTooLarge(max(1, size / (1024 * 1024)))
        }

        // Validate the model actually contains renderable geometry before storing.
        guard let testScene = Self.loadRawPropScene(from: sourceURL),
              Self.hasRenderableGeometry(testScene.rootNode) else {
            throw NX18MiiCustomAssetError.invalidPropModel
        }

        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var loadout = loadLoadout(for: safe)
        if let prev = loadout.props[socket] {
            try? fm.removeItem(at: dir.appendingPathComponent(prev.filename))
        }

        let storedFilename = "prop_\(socket.rawValue).\(ext)"
        let dstURL = dir.appendingPathComponent(storedFilename)
        try? fm.removeItem(at: dstURL)
        try fm.copyItem(at: sourceURL, to: dstURL)

        // If an .obj references a sibling .mtl in the same folder, best-effort copy it beside the stored .obj.
        if ext == "obj" {
            copySiblingOBJMaterials(from: sourceURL, toDir: dir)
        }

        let displayName = sourceURL.deletingPathExtension().lastPathComponent
        loadout.props[socket] = NX18MiiPropAttachment(
            filename: storedFilename,
            displayName: displayName.isEmpty ? socket.title : displayName
        )
        try saveLoadout(loadout, for: safe)
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return loadout
    }

    @discardableResult
    public func updateProp(
        _ attachment: NX18MiiPropAttachment,
        socket: NX18MiiPropSocket,
        for createIDHex: String
    ) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        var loadout = loadLoadout(for: safe)
        loadout.props[socket] = attachment
        try saveLoadout(loadout, for: safe)
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return loadout
    }

    @discardableResult
    public func removeProp(socket: NX18MiiPropSocket, for createIDHex: String) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        var loadout = loadLoadout(for: safe)
        if let prev = loadout.props.removeValue(forKey: socket) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(prev.filename))
        }
        try saveLoadout(loadout, for: safe)
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return loadout
    }

    public func removeAllAssets(for createIDHex: String) {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else { return }
        lock.lock()
        try? FileManager.default.removeItem(at: dir)
        lock.unlock()
        syncAssetDirectoryToICloudInBackground(safeID: safe, deleted: true)
    }

    public func loadCGImage(filename: String, for createIDHex: String) -> CGImage? {
        guard let dir = assetDirectory(for: createIDHex) else { return nil }
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let url = dir.appendingPathComponent(safeName)
        guard let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public func propFileURL(filename: String, for createIDHex: String) -> URL? {
        guard let dir = assetDirectory(for: createIDHex) else { return nil }
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let url = dir.appendingPathComponent(safeName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 3D Prop Loading & Socket Normalization

    public static func loadRawPropScene(from url: URL) -> SCNScene? {
        let ext = url.pathExtension.lowercased()
        if ext == "obj" {
            let asset = MDLAsset(url: url)
            asset.loadTextures()
            return SCNScene(mdlAsset: asset)
        }
        if let scn = try? SCNScene(url: url, options: [
            .checkConsistency: false,
            .flattenScene: false,
        ]) {
            return scn
        }
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        return SCNScene(mdlAsset: asset)
    }

    public static func hasRenderableGeometry(_ root: SCNNode) -> Bool {
        var found = false
        root.enumerateHierarchy { node, stop in
            if let geo = node.geometry, !geo.elements.isEmpty {
                let (bMin, bMax) = geo.boundingBox
                let dx = Double(bMax.x - bMin.x)
                let dy = Double(bMax.y - bMin.y)
                let dz = Double(bMax.z - bMin.z)
                if dx.isFinite && dy.isFinite && dz.isFinite && (dx > 0 || dy > 0 || dz > 0) {
                    found = true
                    stop.pointee = true
                }
            }
        }
        return found
    }

    public func buildPropNode(
        socket: NX18MiiPropSocket,
        attachment: NX18MiiPropAttachment,
        createIDHex: String
    ) -> SCNNode? {
        guard let fileURL = propFileURL(filename: attachment.filename, for: createIDHex),
              let scene = Self.loadRawPropScene(from: fileURL),
              Self.hasRenderableGeometry(scene.rootNode) else {
            return nil
        }

        let contentNode = SCNNode()
        contentNode.name = "prop_content_\(socket.rawValue)"
        for child in scene.rootNode.childNodes {
            let cloned = child.clone()
            cloned.enumerateHierarchy { node, _ in
                guard let geo = node.geometry else { return }
                if geo.materials.isEmpty {
                    let mat = SCNMaterial()
                    #if os(macOS)
                    mat.diffuse.contents = NSColor(srgbRed: 0.92, green: 0.78, blue: 0.28, alpha: 1.0)
                    #else
                    mat.diffuse.contents = UIColor(red: 0.92, green: 0.78, blue: 0.28, alpha: 1.0)
                    #endif
                    mat.lightingModel = .lambert
                    mat.isDoubleSided = true
                    geo.materials = [mat]
                } else {
                    for mat in geo.materials {
                        mat.isDoubleSided = true
                    }
                }
            }
            contentNode.addChildNode(cloned)
        }

        let (minB, maxB) = contentNode.boundingBox
        let spanX = Double(maxB.x - minB.x)
        let spanY = Double(maxB.y - minB.y)
        let spanZ = Double(maxB.z - minB.z)
        let maxSpan = max(spanX, max(spanY, spanZ))
        guard maxSpan.isFinite && maxSpan > 1e-6 else { return nil }

        let midX = (Double(minB.x) + Double(maxB.x)) * 0.5
        let midY = (Double(minB.y) + Double(maxB.y)) * 0.5
        let midZ = (Double(minB.z) + Double(maxB.z)) * 0.5
        let anchorY = (socket == .head) ? Double(minB.y) : midY
        contentNode.position = SCNVector3(Float(-midX), Float(-anchorY), Float(-midZ))

        // Apply user 90-degree orientation flips around the normalized anchor
        let rotNode = SCNNode()
        rotNode.name = "prop_orient_\(socket.rawValue)"
        let q = Float.pi * 0.5
        rotNode.eulerAngles = SCNVector3(
            Float(attachment.rotXQuarterTurns % 4) * q,
            Float(attachment.rotYQuarterTurns % 4) * q,
            Float(attachment.rotZQuarterTurns % 4) * q
        )
        rotNode.addChildNode(contentNode)

        let clampedUserScale = Double(max(0.15, min(3.0, attachment.scale)))
        let normScale = Float((Double(socket.targetSpan) / maxSpan) * clampedUserScale)
        let wrapper = SCNNode()
        wrapper.name = "prop_\(socket.rawValue)"
        wrapper.scale = SCNVector3(normScale, normScale, normScale)
        wrapper.addChildNode(rotNode)
        return wrapper
    }

    // MARK: - Private Image & Sync Helpers

    private static func decodeAndNormalizeImage(_ data: Data, maxDimension: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cg.width
        let h = cg.height
        guard w > 0 && h > 0 else { return nil }
        let largest = max(w, h)
        let targetW: Int
        let targetH: Int
        if largest > maxDimension {
            let ratio = Double(maxDimension) / Double(largest)
            targetW = max(1, Int((Double(w) * ratio).rounded()))
            targetH = max(1, Int((Double(h) * ratio).rounded()))
        } else {
            targetW = w
            targetH = h
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? cg
    }

    private static func encodePNG(_ cg: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private func copySiblingOBJMaterials(from objURL: URL, toDir: URL) {
        guard let text = try? String(contentsOf: objURL, encoding: .utf8) else { return }
        let fm = FileManager.default
        let srcDir = objURL.deletingLastPathComponent()
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("mtllib ") else { continue }
            let rel = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            let safeName = URL(fileURLWithPath: rel).lastPathComponent
            guard !safeName.isEmpty else { continue }
            let mtlSrc = srcDir.appendingPathComponent(safeName)
            let mtlDst = toDir.appendingPathComponent(safeName)
            if fm.fileExists(atPath: mtlSrc.path) {
                try? fm.removeItem(at: mtlDst)
                try? fm.copyItem(at: mtlSrc, to: mtlDst)
            }
        }
    }

    private func syncAssetDirectoryToICloudInBackground(safeID: String, deleted: Bool) {
        guard allowsImplicitICloudSync, let folder = NX18Profile.folderURL() else { return }
        let localDir = customAssetsRoot().appendingPathComponent(safeID, isDirectory: true)
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let remoteDir = folder.appendingPathComponent("Miis/CustomAssets/\(safeID)", isDirectory: true)
            let coord = NSFileCoordinator()
            var err: NSError?
            coord.coordinate(writingItemAt: remoteDir, options: .forMerging, error: &err) { dst in
                try? fm.removeItem(at: dst)
                if !deleted && fm.fileExists(atPath: localDir.path) {
                    try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.copyItem(at: localDir, to: dst)
                }
            }
        }
    }
}
