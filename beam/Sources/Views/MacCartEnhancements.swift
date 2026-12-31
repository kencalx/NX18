// Mac Beam Virtual Cart enhancements:
// - External Cartridge Case watched folders (auto-discover .nx carts on external drives)
// - RomFS Mod Layers manager sharing the exact `mods/<id>/mod.json` + `romfs/` schema with iOS GameModManager
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MacExternalCartFolder: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    var addedAt: TimeInterval
}

struct MacDiscoveredCart: Identifiable, Equatable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let sizeBytes: Int64
    let folderName: String
}

enum MacExternalCartFolderStore {
    private static let key = "nx18.mac.externalCartFolders"

    static func load() -> [MacExternalCartFolder] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([MacExternalCartFolder].self, from: data) else {
            return []
        }
        return list
    }

    static func save(_ list: [MacExternalCartFolder]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    @discardableResult
    static func add(folderURL: URL) -> [MacExternalCartFolder] {
        var list = load()
        let path = folderURL.standardizedFileURL.path
        if !list.contains(where: { $0.path == path }) {
            list.append(MacExternalCartFolder(name: folderURL.lastPathComponent, path: path, addedAt: Date().timeIntervalSince1970))
            save(list)
        }
        return list
    }

    @discardableResult
    static func remove(path: String) -> [MacExternalCartFolder] {
        var list = load()
        list.removeAll { $0.path == path }
        save(list)
        return list
    }

    static func scanDiscoveredCarts() -> [MacDiscoveredCart] {
        let fm = FileManager.default
        var found: [MacDiscoveredCart] = []
        for folder in load() {
            let folderURL = URL(fileURLWithPath: folder.path, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items where item.pathExtension.lowercased() == "nx" {
                let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard vals?.isRegularFile == true else { continue }
                found.append(MacDiscoveredCart(
                    url: item,
                    name: item.deletingPathExtension().lastPathComponent,
                    sizeBytes: Int64(vals?.fileSize ?? 0),
                    folderName: folder.name
                ))
            }
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

struct MacModLayer: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var description: String
    var enabled: Bool
}

private struct MacModMetaFile: Codable {
    var name: String?
    var description: String?
    var enabled: Bool?
}

enum MacGameModStore {
    static func modsRoot(forTitleID titleID: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/nxnative", isDirectory: true)
            .appendingPathComponent(titleID.uppercased(), isDirectory: true)
            .appendingPathComponent("mods", isDirectory: true)
    }

    static func load(titleID: String) -> [MacModLayer] {
        let root = modsRoot(forTitleID: titleID)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var layers: [MacModLayer] = []
        for entry in entries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let romfsURL = entry.appendingPathComponent("romfs", isDirectory: true)
            var romIsDir: ObjCBool = false
            guard fm.fileExists(atPath: romfsURL.path, isDirectory: &romIsDir), romIsDir.boolValue else {
                continue
            }
            let id = entry.lastPathComponent
            let metaURL = entry.appendingPathComponent("mod.json")
            let meta = (try? Data(contentsOf: metaURL))
                .flatMap { try? JSONDecoder().decode(MacModMetaFile.self, from: $0) }
            let name = (meta?.name?.isEmpty == false) ? meta!.name! : id
            layers.append(MacModLayer(
                id: id,
                name: name,
                description: meta?.description ?? "",
                enabled: meta?.enabled ?? true
            ))
        }
        return layers.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func setEnabled(_ enabled: Bool, id: String, titleID: String) {
        guard isSafeModID(id) else { return }
        let dir = modsRoot(forTitleID: titleID).appendingPathComponent(id, isDirectory: true)
        let metaURL = dir.appendingPathComponent("mod.json")
        var meta = (try? Data(contentsOf: metaURL))
            .flatMap { try? JSONDecoder().decode(MacModMetaFile.self, from: $0) }
            ?? MacModMetaFile(name: id, description: nil, enabled: enabled)
        meta.enabled = enabled
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    private static func isSafeModID(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("/") && !id.contains("\\") && id != "." && id != ".."
    }

    private static func sanitizeFolderName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "..", with: "_")
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mod-\(UUID().uuidString.prefix(6))" : name
    }

    static func importModFolder(from src: URL, titleID: String) throws -> [MacModLayer] {
        let root = modsRoot(forTitleID: titleID)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let rawName = src.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = sanitizeFolderName(rawName)
        var dst = root.appendingPathComponent(folderName, isDirectory: true)
        var counter = 2
        while fm.fileExists(atPath: dst.path) {
            dst = root.appendingPathComponent("\(folderName)-\(counter)", isDirectory: true)
            counter += 1
        }
        let srcRomfs = src.appendingPathComponent("romfs", isDirectory: true)
        var srcRomfsIsDir: ObjCBool = false
        if fm.fileExists(atPath: srcRomfs.path, isDirectory: &srcRomfsIsDir), srcRomfsIsDir.boolValue {
            try fm.copyItem(at: src, to: dst)
        } else {
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            try fm.copyItem(at: src, to: dst.appendingPathComponent("romfs", isDirectory: true))
        }
        let metaURL = dst.appendingPathComponent("mod.json")
        if !fm.fileExists(atPath: metaURL.path) {
            let meta = MacModMetaFile(
                name: rawName.isEmpty ? dst.lastPathComponent : rawName,
                description: "RomFS overlay mod",
                enabled: true
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(meta) {
                try data.write(to: metaURL, options: .atomic)
            }
        }
        return load(titleID: titleID)
    }

    static func removeMod(id: String, titleID: String) {
        guard isSafeModID(id) else { return }
        let root = modsRoot(forTitleID: titleID)
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }
}

struct MacCartEnhancementsPanel: View {
    let titleID: String?
    @State private var folders: [MacExternalCartFolder] = []
    @State private var discovered: [MacDiscoveredCart] = []
    @State private var mods: [MacModLayer] = []
    @State private var modError: String?
    @State private var importingMod = false
    @State private var scanGeneration: UInt64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("External Cartridge Case Folders") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Watch external SSD/USB folders for sealed .nx Virtual Carts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh") { reloadFolders() }
                            .controlSize(.small)
                        Button("Add Folder…") { pickExternalFolder() }
                            .controlSize(.small)
                    }
                    if folders.isEmpty {
                        Text("No external cart folders added yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(folders) { folder in
                            HStack {
                                Image(systemName: "externaldrive.fill")
                                    .foregroundStyle(NX18Palette.cyan)
                                Text(folder.name)
                                    .font(.callout.weight(.medium))
                                Text(folder.path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) {
                                    folders = MacExternalCartFolderStore.remove(path: folder.path)
                                    refreshDiscoveredCartsAsync()
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if !discovered.isEmpty {
                        Divider()
                        Text("Discovered Virtual Carts (\(discovered.count))")
                            .font(.caption.weight(.semibold))
                        ForEach(discovered) { cart in
                            HStack {
                                Image(systemName: "opticaldiscdrive.fill")
                                    .foregroundStyle(.green)
                                Text(cart.name)
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                Text("\(cart.folderName) · \(ByteCountFormatter.string(fromByteCount: cart.sizeBytes, countStyle: .file))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Button("Reveal") {
                                    NSWorkspace.shared.activateFileViewerSelecting([cart.url])
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(6)
            }

            if let tid = titleID, !tid.isEmpty {
                GroupBox("RomFS Mod Layers") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Stage RomFS overlay folders in iOS Beam's mods schema (standalone Mac apps use build-time mods).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if importingMod {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button("Add Mod Folder…") { pickModFolder(titleID: tid) }
                                .controlSize(.small)
                                .disabled(importingMod)
                        }
                        if mods.isEmpty {
                            Text("No mod layers staged for this game.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach($mods) { $mod in
                                HStack {
                                    Toggle(mod.name, isOn: $mod.enabled)
                                        .onChange(of: mod.enabled) { _, newValue in
                                            let modID = mod.id
                                            Task.detached(priority: .userInitiated) {
                                                MacGameModStore.setEnabled(newValue, id: modID, titleID: tid)
                                            }
                                        }
                                    Spacer()
                                    Button(role: .destructive) {
                                        let modID = mod.id
                                        Task {
                                            let updated = await Task.detached(priority: .userInitiated) {
                                                MacGameModStore.removeMod(id: modID, titleID: tid)
                                                return MacGameModStore.load(titleID: tid)
                                            }.value
                                            if self.titleID == tid {
                                                mods = updated
                                            }
                                        }
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if let modError {
                            Text(modError)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(6)
                }
            }
        }
        .task(id: titleID) {
            modError = nil
            reloadFolders()
            if let tid = titleID, !tid.isEmpty {
                mods = await Task.detached(priority: .userInitiated) {
                    MacGameModStore.load(titleID: tid)
                }.value
            } else {
                mods = []
            }
        }
    }

    private func reloadFolders() {
        folders = MacExternalCartFolderStore.load()
        refreshDiscoveredCartsAsync()
    }

    private func refreshDiscoveredCartsAsync() {
        scanGeneration &+= 1
        let gen = scanGeneration
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                MacExternalCartFolderStore.scanDiscoveredCarts()
            }.value
            if scanGeneration == gen {
                discovered = found
            }
        }
    }

    private func pickExternalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            folders = MacExternalCartFolderStore.add(folderURL: url)
            refreshDiscoveredCartsAsync()
        }
    }

    private func pickModFolder(titleID: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            importingMod = true
            modError = nil
            Task {
                defer { importingMod = false }
                do {
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        try MacGameModStore.importModFolder(from: url, titleID: titleID)
                    }.value
                    if self.titleID == titleID {
                        mods = loaded
                    }
                } catch {
                    if self.titleID == titleID {
                        modError = error.localizedDescription
                    }
                }
            }
        }
    }
}
