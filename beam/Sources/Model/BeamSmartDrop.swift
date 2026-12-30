// Universal Smart Drop routing for Mac Beam: classifies dropped files (games/.nx, prod.keys, .p12,
// .mobileprovision, or Amiibo .bin) and routes them straight to the right importer or library entry.
import Foundation

enum BeamDroppedItemKind: Equatable, Sendable {
    case consoleKeys(URL)
    case certificate(URL)
    case provisioningProfile(URL)
    case amiibo(URL)
    case game(URL)
}

enum BeamSmartDrop {
    nonisolated static func classify(_ url: URL, fileSize: Int? = nil) -> BeamDroppedItemKind {
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()

        if name == "prod.keys" || (ext == "keys" && name.contains("prod")) {
            return .consoleKeys(url)
        }
        if ext == "p12" || ext == "pfx" {
            return .certificate(url)
        }
        if ext == "mobileprovision" || ext == "provisionprofile" {
            return .provisioningProfile(url)
        }
        if ext == "bin" {
            let size: Int?
            if let fileSize {
                size = fileSize
            } else {
                let rv = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                size = (rv?.isRegularFile == true) ? rv?.fileSize : nil
            }
            if let size, AmiiboShelf.validByteRange.contains(size) {
                return .amiibo(url)
            }
        }
        return .game(url)
    }

    @MainActor static func handleDrop(
        urls: [URL],
        library: Library,
        openSettings: (() -> Void)? = nil
    ) -> UUID? {
        guard !urls.isEmpty else { return nil }
        var lastGameID: UUID?
        var addedGames: [String] = []
        var statusMessages: [String] = []
        var pendingSecurityImports: [BeamDroppedItemKind] = []

        for url in urls {
            switch classify(url) {
            case .consoleKeys(let u):
                library.settings.keys = u
                statusMessages.append("Linked console keys (\(u.lastPathComponent))")
            case .certificate(let u):
                pendingSecurityImports.append(.certificate(u))
                statusMessages.append("Importing signing certificate (\(u.lastPathComponent))…")
            case .provisioningProfile(let u):
                pendingSecurityImports.append(.provisioningProfile(u))
                statusMessages.append("Importing provisioning profile (\(u.lastPathComponent))…")
            case .amiibo(let u):
                do {
                    let item = try AmiiboShelf.defaultShelf().importFile(from: u)
                    statusMessages.append("Added Amiibo to Shelf: \(item.name)")
                } catch {
                    statusMessages.append("Could not import Amiibo (\(u.lastPathComponent))")
                }
            case .game(let u):
                let id = library.add(u)
                library.settings.welcomed = true
                if u.pathExtension.lowercased() == "nx" {
                    library.openPage(id, tab: .overview)
                }
                lastGameID = id
                addedGames.append(u.deletingPathExtension().lastPathComponent)
            }
        }

        if let lastMessage = statusMessages.last {
            library.flashSmartDropToast(lastMessage)
        } else if addedGames.count == 1, let first = addedGames.first {
            library.flashSmartDropToast("Added \(first)")
        } else if addedGames.count > 1 {
            library.flashSmartDropToast("Added \(addedGames.count) games to Library")
        }

        if !pendingSecurityImports.isEmpty {
            Task { @MainActor in
                var shouldOpenSettings = false
                for item in pendingSecurityImports {
                    switch item {
                    case .certificate(let u):
                        library.lastError = nil
                        await library.addCertificate(u)
                        if let err = library.lastError {
                            library.flashSmartDropToast("Could not import signing certificate (\(u.lastPathComponent)): \(err)")
                        } else {
                            shouldOpenSettings = true
                            library.flashSmartDropToast("Imported signing certificate (\(u.lastPathComponent))")
                        }
                    case .provisioningProfile(let u):
                        library.lastError = nil
                        await library.addProfile(u)
                        if let err = library.lastError {
                            library.flashSmartDropToast("Could not import provisioning profile (\(u.lastPathComponent)): \(err)")
                        } else {
                            shouldOpenSettings = true
                            library.flashSmartDropToast("Imported provisioning profile (\(u.lastPathComponent))")
                        }
                    default:
                        break
                    }
                }
                if shouldOpenSettings {
                    library.requestedSettingsTab = .signing
                    openSettings?()
                }
            }
        }
        return lastGameID
    }
}
