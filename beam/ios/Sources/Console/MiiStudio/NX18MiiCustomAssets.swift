// Per-Mii custom outfit textures (shirt decal/wrap, bottoms, hat, backdrop) and attachable 3D props
// (.usdz, .obj, .dae, .scn) loaded via SceneKit + ModelIO and stored under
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

private actor NX18MiiCustomAssetICloudPusher {
    static let shared = NX18MiiCustomAssetICloudPusher()

    private struct Key: Hashable {
        let folderPath: String
        let localRootPath: String
        let safeID: String
    }

    private struct PendingJob {
        let folder: URL
        let store: NX18MiiCustomAssetStore
        let safeID: String
    }

    private var pending: [Key: PendingJob] = [:]
    private var isDraining = false

    func enqueue(folder: URL, store: NX18MiiCustomAssetStore, safeID: String) {
        let key = Key(
            folderPath: folder.standardizedFileURL.path,
            localRootPath: store.customAssetsRoot().standardizedFileURL.path,
            safeID: safeID
        )
        pending[key] = PendingJob(folder: folder, store: store, safeID: safeID)
        guard !isDraining else { return }
        isDraining = true
        Task.detached(priority: .utility) {
            await self.drain()
        }
    }

    private func nextJob() -> PendingJob? {
        guard let (key, job) = pending.first else {
            isDraining = false
            return nil
        }
        pending.removeValue(forKey: key)
        return job
    }

    private func drain() async {
        while let job = nextJob() {
            job.store.pushSingleAssetDirectoryToICloud(folder: job.folder, safeID: job.safeID)
        }
    }
}

public final class NX18MiiCustomAssetStore: @unchecked Sendable {
    public static let shared = NX18MiiCustomAssetStore()
    public static let maxTextureDimension = 2048
    public static let maxPropBytes = 64 * 1024 * 1024
    public static let allowedPropExtensions: Set<String> = ["usdz", "obj", "dae", "scn"]

    public let miisRoot: URL
    public let allowsImplicitICloudSync: Bool
    private let lock = NSLock()

    private struct PropCacheKey: Hashable {
        let path: String
        let mtime: TimeInterval
    }

    private struct CachedPropTemplate {
        let contentNode: SCNNode
        let minB: SCNVector3
        let maxB: SCNVector3
    }

    private let propCacheLock = NSLock()
    private var propTemplateCache: [PropCacheKey: CachedPropTemplate] = [:]
    private var propTemplateOrder: [PropCacheKey] = []
    private static let maxCachedPropTemplates = 16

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
        return loadLoadoutUnlocked(dir: dir)
    }

    private func loadLoadoutUnlocked(dir: URL) -> NX18MiiCustomLoadout {
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode(NX18MiiCustomLoadout.self, from: data) else {
            return NX18MiiCustomLoadout()
        }
        return decoded
    }

    private func decodeManifestIfPresentUnlocked(dir: URL) -> NX18MiiCustomLoadout? {
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode(NX18MiiCustomLoadout.self, from: data) else {
            return nil
        }
        return decoded
    }

    /// Validates a single-component child filename within `dir`, rejecting empty strings, `.`, `..`,
    /// path separators (`/` and `\`), and any path escaping `dir.standardizedFileURL.path + "/"`.
    public static func safeChildURL(named filename: String, in dir: URL) -> URL? {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\") else {
            return nil
        }
        let candidate = dir.appendingPathComponent(filename)
        let stdDir = dir.standardizedFileURL.path
        let stdCandidate = candidate.standardizedFileURL.path
        guard stdCandidate.hasPrefix(stdDir + "/") else { return nil }
        return candidate
    }

    @discardableResult
    private func saveLoadoutUnlocked(
        _ rawLoadout: NX18MiiCustomLoadout,
        safeID: String,
        dir: URL
    ) throws -> NX18MiiCustomLoadout {
        var loadout = rawLoadout
        loadout.updatedAt = Date().timeIntervalSince1970

        let fm = FileManager.default
        // Retain an empty manifest.json with updatedAt when a loadout is cleared by user action
        // so other devices see the newer timestamp and never resurrect cleared assets.
        // The directory itself is only removed when the Mii is tombstoned (removeAllAssets / syncAllAssets).
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(loadout)
        try data.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        syncAssetDirectoryToICloudInBackground(safeID: safeID)
        return loadout
    }

    public func saveLoadout(_ rawLoadout: NX18MiiCustomLoadout, for createIDHex: String) throws {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        lock.lock()
        defer { lock.unlock() }
        _ = try saveLoadoutUnlocked(rawLoadout, safeID: safe, dir: dir)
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

        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let filename = slot.storedFilename
            try pngData.write(to: dir.appendingPathComponent(filename), options: .atomic)

            var loadout = loadLoadoutUnlocked(dir: dir)
            switch slot {
            case .shirt: loadout.shirtTextureFilename = filename
            case .bottoms: loadout.bottomsTextureFilename = filename
            case .hat: loadout.hatTextureFilename = filename
            case .backdrop: loadout.backdropImageFilename = filename
            }
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    @discardableResult
    public func clearTexture(slot: NX18MiiTextureSlot, for createIDHex: String) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            var loadout = loadLoadoutUnlocked(dir: dir)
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
            if let oldName, let target = Self.safeChildURL(named: oldName, in: dir) {
                try? FileManager.default.removeItem(at: target)
            }
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    /// Atomically clears both the custom texture file AND custom color hex for an outfit slot in one locked transaction.
    @discardableResult
    public func resetOutfitSlot(_ slot: NX18MiiTextureSlot, for createIDHex: String) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            var loadout = loadLoadoutUnlocked(dir: dir)
            let oldName: String?
            switch slot {
            case .shirt:
                oldName = loadout.shirtTextureFilename
                loadout.shirtTextureFilename = nil
                loadout.customShirtHex = nil
                loadout.shirtTextureMode = .chestDecal
            case .bottoms:
                oldName = loadout.bottomsTextureFilename
                loadout.bottomsTextureFilename = nil
                loadout.customBottomsHex = nil
            case .hat:
                oldName = loadout.hatTextureFilename
                loadout.hatTextureFilename = nil
            case .backdrop:
                oldName = loadout.backdropImageFilename
                loadout.backdropImageFilename = nil
            }
            if let oldName, let target = Self.safeChildURL(named: oldName, in: dir) {
                try? FileManager.default.removeItem(at: target)
            }
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    private func propSocketDirectory(socket: NX18MiiPropSocket, in dir: URL) -> URL {
        dir.appendingPathComponent("prop_\(socket.rawValue)", isDirectory: true)
    }

    private func removePropStorageUnlocked(prev: NX18MiiPropAttachment?, socket: NX18MiiPropSocket, dir: URL) {
        let fm = FileManager.default
        let socketDir = propSocketDirectory(socket: socket, in: dir)
        try? fm.removeItem(at: socketDir)
        if let prev, let target = Self.safeChildURL(named: prev.filename, in: dir) {
            try? fm.removeItem(at: target)
        }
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

        let displayName = sourceURL.deletingPathExtension().lastPathComponent
        let socketDirName = "prop_\(socket.rawValue)"
        let storedFilename = "\(socketDirName)/\(socketDirName).\(ext)"

        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            var loadout = loadLoadoutUnlocked(dir: dir)
            removePropStorageUnlocked(prev: loadout.props[socket], socket: socket, dir: dir)

            let socketDir = propSocketDirectory(socket: socket, in: dir)
            try fm.createDirectory(at: socketDir, withIntermediateDirectories: true)
            let dstURL = socketDir.appendingPathComponent("\(socketDirName).\(ext)")
            try fm.copyItem(at: sourceURL, to: dstURL)

            // Copy sibling .mtl and referenced textures into the per-socket subdirectory so they are cleaned up together.
            if ext == "obj" {
                copySiblingOBJMaterials(from: sourceURL, toDir: socketDir)
            }

            loadout.props[socket] = NX18MiiPropAttachment(
                filename: storedFilename,
                displayName: displayName.isEmpty ? socket.title : displayName
            )
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    @discardableResult
    public func updateProp(
        _ attachment: NX18MiiPropAttachment,
        socket: NX18MiiPropSocket,
        for createIDHex: String
    ) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            var loadout = loadLoadoutUnlocked(dir: dir)
            loadout.props[socket] = attachment
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    @discardableResult
    public func removeProp(socket: NX18MiiPropSocket, for createIDHex: String) throws -> NX18MiiCustomLoadout {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else {
            throw NX18MiiCustomAssetError.invalidCreateID
        }
        let saved: NX18MiiCustomLoadout = try {
            lock.lock()
            defer { lock.unlock() }
            var loadout = loadLoadoutUnlocked(dir: dir)
            let prev = loadout.props.removeValue(forKey: socket)
            removePropStorageUnlocked(prev: prev, socket: socket, dir: dir)
            return try saveLoadoutUnlocked(loadout, safeID: safe, dir: dir)
        }()
        Task { @MainActor in NX18MiiPortraitCache.invalidateAll() }
        return saved
    }

    public func removeAllAssets(for createIDHex: String) {
        guard let safe = Self.sanitizedID(createIDHex),
              let dir = assetDirectory(for: safe) else { return }
        lock.lock()
        try? FileManager.default.removeItem(at: dir)
        lock.unlock()
        syncAssetDirectoryToICloudInBackground(safeID: safe)
    }

    public func loadCGImage(filename: String, for createIDHex: String) -> CGImage? {
        guard let dir = assetDirectory(for: createIDHex),
              let url = Self.safeChildURL(named: filename, in: dir),
              let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public func propFileURL(filename: String, for createIDHex: String) -> URL? {
        guard let dir = assetDirectory(for: createIDHex) else { return nil }
        let components = filename.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              components.count <= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
            return nil
        }
        var url = dir
        for comp in components {
            url = url.appendingPathComponent(comp)
        }
        let stdDir = dir.standardizedFileURL.path
        let stdURL = url.standardizedFileURL.path
        guard stdURL.hasPrefix(stdDir + "/") else { return nil }
        return FileManager.default.fileExists(atPath: stdURL) ? url : nil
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

    private func loadOrCachePropTemplate(from fileURL: URL) -> CachedPropTemplate? {
        let stdPath = fileURL.standardizedFileURL.path
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: stdPath)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0
        let key = PropCacheKey(path: stdPath, mtime: mtime)

        propCacheLock.lock()
        if let hit = propTemplateCache[key] {
            propCacheLock.unlock()
            return hit
        }
        propCacheLock.unlock()

        guard let scene = Self.loadRawPropScene(from: fileURL),
              Self.hasRenderableGeometry(scene.rootNode) else {
            return nil
        }
        let templateNode = SCNNode()
        for child in scene.rootNode.childNodes {
            let cloned = child.clone()
            cloned.enumerateHierarchy { node, _ in
                guard let geo = node.geometry else { return }
                if geo.materials.isEmpty {
                    let mat = SCNMaterial()
                    mat.diffuse.contents = NX18MiiRGB.platformColor(r: 0.92, g: 0.78, b: 0.28)
                    mat.lightingModel = .lambert
                    mat.isDoubleSided = true
                    geo.materials = [mat]
                } else {
                    for mat in geo.materials {
                        mat.isDoubleSided = true
                    }
                }
            }
            templateNode.addChildNode(cloned)
        }
        let (minB, maxB) = templateNode.boundingBox
        let spanX = Double(maxB.x - minB.x)
        let spanY = Double(maxB.y - minB.y)
        let spanZ = Double(maxB.z - minB.z)
        let maxSpan = max(spanX, max(spanY, spanZ))
        guard maxSpan.isFinite && maxSpan > 1e-6 else { return nil }

        let entry = CachedPropTemplate(contentNode: templateNode, minB: minB, maxB: maxB)
        propCacheLock.lock()
        if propTemplateCache[key] == nil {
            propTemplateOrder.append(key)
            if propTemplateOrder.count > Self.maxCachedPropTemplates {
                let oldest = propTemplateOrder.removeFirst()
                propTemplateCache.removeValue(forKey: oldest)
            }
        }
        propTemplateCache[key] = entry
        propCacheLock.unlock()
        return entry
    }

    public func buildPropNode(
        socket: NX18MiiPropSocket,
        attachment: NX18MiiPropAttachment,
        createIDHex: String
    ) -> SCNNode? {
        guard let fileURL = propFileURL(filename: attachment.filename, for: createIDHex),
              let template = loadOrCachePropTemplate(from: fileURL) else {
            return nil
        }

        let contentNode = template.contentNode.clone()
        contentNode.name = "prop_content_\(socket.rawValue)"

        let minB = template.minB
        let maxB = template.maxB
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

    /// Updates a live attached prop node's uniform scale in-place on `rigRoot` without rebuilding the scene.
    @MainActor
    public static func updateLivePropScale(
        in rigRoot: SCNNode,
        socket: NX18MiiPropSocket,
        scale: Double
    ) -> Bool {
        guard let wrapper = rigRoot.childNode(withName: "prop_\(socket.rawValue)", recursively: true),
              let contentNode = wrapper.childNode(withName: "prop_content_\(socket.rawValue)", recursively: true) else {
            return false
        }
        let (minB, maxB) = contentNode.boundingBox
        let maxSpan = max(Double(maxB.x - minB.x), max(Double(maxB.y - minB.y), Double(maxB.z - minB.z)))
        guard maxSpan.isFinite && maxSpan > 1e-6 else { return false }
        let clampedUserScale = Double(max(0.15, min(3.0, scale)))
        let normScale = Float((Double(socket.targetSpan) / maxSpan) * clampedUserScale)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        wrapper.scale = SCNVector3(normScale, normScale, normScale)
        SCNTransaction.commit()
        return true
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
                copySiblingMTLTextures(from: mtlSrc, toDir: toDir)
            }
        }
    }

    private func copySiblingMTLTextures(from mtlURL: URL, toDir: URL) {
        guard let text = try? String(contentsOf: mtlURL, encoding: .utf8) else { return }
        let fm = FileManager.default
        let srcDir = mtlURL.deletingLastPathComponent()
        let mapPrefixes = ["map_kd ", "map_ka ", "map_ks ", "map_ke ", "map_d ", "map_bump ", "bump ", "norm "]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            guard let prefix = mapPrefixes.first(where: { lower.hasPrefix($0) }) else { continue }
            let remainder = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            guard let lastToken = remainder.split(whereSeparator: \.isWhitespace).last else { continue }
            let safeName = URL(fileURLWithPath: String(lastToken)).lastPathComponent
            guard !safeName.isEmpty else { continue }
            let texSrc = srcDir.appendingPathComponent(safeName)
            let texDst = toDir.appendingPathComponent(safeName)
            if fm.fileExists(atPath: texSrc.path) && !fm.fileExists(atPath: texDst.path) {
                try? fm.copyItem(at: texSrc, to: texDst)
            }
        }
    }

    /// Symmetric bidirectional iCloud sync for `Miis/CustomAssets/<createIDHex>/` using `manifest.json` `updatedAt`.
    /// Returns `true` if any local asset directory was pulled/updated from iCloud.
    @discardableResult
    public func syncAllAssets(withICloudFolder folder: URL, tombstonedIDs: Set<String> = []) -> Bool {
        let fm = FileManager.default
        let localRoot = customAssetsRoot()
        let remoteRoot = folder.appendingPathComponent("Miis/CustomAssets", isDirectory: true)
        let coord = NSFileCoordinator()

        func listHexSubdirs(in root: URL) -> Set<String> {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var ids = Set<String>()
            for url in items {
                let name = url.lastPathComponent
                guard let safe = Self.sanitizedID(name), safe == name.lowercased() else { continue }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { ids.insert(safe) }
            }
            return ids
        }

        lock.lock()
        let localIDs = listHexSubdirs(in: localRoot)
        lock.unlock()

        var remoteIDs = Set<String>()
        var listErr: NSError?
        coord.coordinate(readingItemAt: remoteRoot, options: [], error: &listErr) { dir in
            remoteIDs = listHexSubdirs(in: dir)
        }

        let allIDs = localIDs.union(remoteIDs)
        var pulledAny = false

        for safeID in allIDs {
            let localDir = localRoot.appendingPathComponent(safeID, isDirectory: true)
            let remoteDir = remoteRoot.appendingPathComponent(safeID, isDirectory: true)

            if tombstonedIDs.contains(safeID) {
                lock.lock()
                if fm.fileExists(atPath: localDir.path) {
                    try? fm.removeItem(at: localDir)
                    pulledAny = true
                }
                lock.unlock()
                var delErr: NSError?
                coord.coordinate(writingItemAt: remoteDir, options: .forDeleting, error: &delErr) { dst in
                    if fm.fileExists(atPath: dst.path) {
                        try? fm.removeItem(at: dst)
                    }
                }
                continue
            }

            lock.lock()
            let localLoadout = decodeManifestIfPresentUnlocked(dir: localDir)
            lock.unlock()

            var remoteLoadout: NX18MiiCustomLoadout?
            var rErr: NSError?
            coord.coordinate(readingItemAt: remoteDir.appendingPathComponent("manifest.json"), options: [], error: &rErr) { url in
                if let data = try? Data(contentsOf: url),
                   let decoded = try? JSONDecoder().decode(NX18MiiCustomLoadout.self, from: data) {
                    remoteLoadout = decoded
                }
            }

            if let rv = remoteLoadout, (localLoadout == nil || rv.updatedAt > localLoadout!.updatedAt) {
                // Pull remote -> local atomically via temp staging dir
                try? fm.createDirectory(at: localRoot, withIntermediateDirectories: true)
                let stage = localRoot.appendingPathComponent(".nx18-pull-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: stage) }
                var copied = false
                var pullErr: NSError?
                coord.coordinate(readingItemAt: remoteDir, options: [], error: &pullErr) { src in
                    if fm.fileExists(atPath: src.path) {
                        do {
                            try fm.copyItem(at: src, to: stage)
                            copied = true
                        } catch {
                            copied = false
                        }
                    }
                }
                guard copied,
                      let stagedData = try? Data(contentsOf: stage.appendingPathComponent("manifest.json")),
                      let stagedManifest = try? JSONDecoder().decode(NX18MiiCustomLoadout.self, from: stagedData) else {
                    continue
                }
                lock.lock()
                let latestLocal = decodeManifestIfPresentUnlocked(dir: localDir)
                if latestLocal == nil || stagedManifest.updatedAt > latestLocal!.updatedAt {
                    if fm.fileExists(atPath: localDir.path) {
                        if (try? fm.replaceItemAt(localDir, withItemAt: stage, backupItemName: nil, options: .usingNewMetadataOnly)) == nil {
                            try? fm.removeItem(at: localDir)
                            try? fm.moveItem(at: stage, to: localDir)
                        }
                    } else {
                        try? fm.moveItem(at: stage, to: localDir)
                    }
                    pulledAny = true
                }
                lock.unlock()
            } else if let lv = localLoadout, (remoteLoadout == nil || lv.updatedAt > remoteLoadout!.updatedAt) {
                pushSingleAssetDirectoryToICloud(folder: folder, safeID: safeID)
            }
        }

        return pulledAny
    }

    fileprivate func pushSingleAssetDirectoryToICloud(folder: URL, safeID: String) {
        let fm = FileManager.default
        let localDir = customAssetsRoot().appendingPathComponent(safeID, isDirectory: true)
        let snapshotDir = fm.temporaryDirectory.appendingPathComponent("nx18-mii-asset-push-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: snapshotDir) }

        var hasLocalSnapshot = false
        lock.lock()
        if fm.fileExists(atPath: localDir.path) {
            do {
                try fm.copyItem(at: localDir, to: snapshotDir)
                hasLocalSnapshot = true
            } catch {
                hasLocalSnapshot = false
            }
        }
        lock.unlock()

        let remoteDir = folder.appendingPathComponent("Miis/CustomAssets/\(safeID)", isDirectory: true)
        let coord = NSFileCoordinator()
        var err: NSError?
        coord.coordinate(writingItemAt: remoteDir, options: .forMerging, error: &err) { dst in
            try? fm.removeItem(at: dst)
            if hasLocalSnapshot && fm.fileExists(atPath: snapshotDir.path) {
                try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: snapshotDir, to: dst)
            }
        }
    }

    private func syncAssetDirectoryToICloudInBackground(safeID: String) {
        guard allowsImplicitICloudSync, let folder = NX18Profile.folderURL() else { return }
        Task.detached(priority: .utility) { [self] in
            await NX18MiiCustomAssetICloudPusher.shared.enqueue(folder: folder, store: self, safeID: safeID)
        }
    }
}
