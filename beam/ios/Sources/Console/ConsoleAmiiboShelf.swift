// Reusable Amiibo .bin shelf (Documents/amiibo) + iPhone CoreNFC NTAG215 physical scanner for iOS Beam.
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(CoreNFC)
import CoreNFC
#endif

struct ConsoleAmiiboItem: Identifiable, Sendable, Equatable {
    var id: String { url.lastPathComponent.lowercased() }
    var name: String
    var url: URL
    var sizeBytes: Int
}

enum ConsoleAmiiboShelfStore {
    static let validByteRange = 520...572

    static var dirURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appending(path: "amiibo", directoryHint: .isDirectory)
    }

    static func list() -> [ConsoleAmiiboItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let entries = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return []
        }
        return entries.compactMap { url -> ConsoleAmiiboItem? in
            guard url.pathExtension.lowercased() == "bin",
                  let rv = try? url.resourceValues(forKeys: Set(keys)),
                  rv.isRegularFile == true else { return nil }
            return ConsoleAmiiboItem(
                name: url.deletingPathExtension().lastPathComponent,
                url: url,
                sizeBytes: rv.fileSize ?? 0
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    static func saveDump(_ data: Data, suggestedName: String) throws -> ConsoleAmiiboItem {
        guard validByteRange.contains(data.count) else {
            throw NSError(domain: "NX18Amiibo", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected a 520–572 byte raw amiibo dump (got \(data.count) bytes)."
            ])
        }
        let fm = FileManager.default
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let base = sanitizeName(suggestedName)
        let safeBase = base.isEmpty ? "Amiibo" : base
        var dst = dirURL.appending(path: "\(safeBase).bin")
        var idx = 2
        while fm.fileExists(atPath: dst.path) {
            dst = dirURL.appending(path: "\(safeBase) (\(idx)).bin")
            idx += 1
        }
        try data.write(to: dst, options: .atomic)
        return ConsoleAmiiboItem(name: dst.deletingPathExtension().lastPathComponent, url: dst, sizeBytes: data.count)
    }

    static func delete(_ item: ConsoleAmiiboItem) {
        try? FileManager.default.removeItem(at: item.url)
    }

    private static func sanitizeName(_ raw: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return String(raw.components(separatedBy: disallowed).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
    }
}

#if canImport(CoreNFC)
private final class ConsoleNTAGReadContext: @unchecked Sendable {
    let session: NFCTagReaderSession
    let tag: NFCMiFareTag
    let bridge: ConsoleNFCDelegateBridge
    var buffer = Data()

    init(session: NFCTagReaderSession, tag: NFCMiFareTag, bridge: ConsoleNFCDelegateBridge) {
        self.session = session
        self.tag = tag
        self.bridge = bridge
    }

    func readPage(_ page: UInt8) {
        if page >= 135 {
            let dump = Data(buffer.prefix(540))
            session.alertMessage = "Amiibo scanned!"
            session.invalidate()
            let cb = bridge.onResult
            bridge.onResult = nil
            cb?(.success(dump))
            return
        }
        let cmd = Data([0x30, page])
        tag.sendMiFareCommand(commandPacket: cmd) { [self] resp, cmdErr in
            if let cmdErr {
                session.invalidate(errorMessage: "Read failed: \(cmdErr.localizedDescription)")
                return
            }
            let remaining = 540 - buffer.count
            buffer.append(resp.prefix(min(resp.count, remaining)))
            readPage(page &+ 4)
        }
    }
}

private final class ConsoleNFCDelegateBridge: NSObject, NFCTagReaderSessionDelegate, @unchecked Sendable {
    var onResult: (@Sendable (Result<Data, Error>) -> Void)?

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let ns = error as NSError
        // Ignore user cancel
        if ns.domain == NFCErrorDomain && ns.code == NFCReaderError.readerSessionInvalidationErrorUserCanceled.rawValue {
            let cb = onResult
            onResult = nil
            cb?(.failure(CancellationError()))
            return
        }
        let cb = onResult
        onResult = nil
        cb?(.failure(error))
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let first = tags.first else {
            session.restartPolling()
            return
        }
        guard case .miFare(let tag) = first else {
            session.invalidate(errorMessage: "Not an NTAG215 amiibo tag.")
            return
        }
        let ctx = ConsoleNTAGReadContext(session: session, tag: tag, bridge: self)
        session.connect(to: first) { err in
            if let err {
                ctx.session.invalidate(errorMessage: err.localizedDescription)
                return
            }
            // Read 135 NTAG215 pages (540 bytes) in 16-byte chunks using READ command 0x30.
            ctx.readPage(0)
        }
    }
}
#endif

@MainActor
@Observable
final class ConsoleNFCScanner {
    var isScanning = false
    var statusText: String?

    var isSupported: Bool {
        #if canImport(CoreNFC)
        return NFCTagReaderSession.readingAvailable
        #else
        return false
        #endif
    }

    #if canImport(CoreNFC)
    @ObservationIgnored private var session: NFCTagReaderSession?
    @ObservationIgnored private var bridge: ConsoleNFCDelegateBridge?
    #endif

    func scan(onSaved: @escaping @MainActor (ConsoleAmiiboItem) -> Void) {
        #if canImport(CoreNFC)
        guard NFCTagReaderSession.readingAvailable else {
            statusText = "NFC scanning is not available on this device."
            return
        }
        let bridge = ConsoleNFCDelegateBridge()
        bridge.onResult = { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanning = false
                self.session = nil
                self.bridge = nil
                switch result {
                case .success(let data):
                    do {
                        let uidHex = data.prefix(7).map { String(format: "%02X", $0) }.joined()
                        let item = try ConsoleAmiiboShelfStore.saveDump(data, suggestedName: "Amiibo-\(uidHex.suffix(6))")
                        self.statusText = "Saved \(item.name).bin (\(item.sizeBytes) B)"
                        onSaved(item)
                    } catch {
                        self.statusText = error.localizedDescription
                    }
                case .failure(let err):
                    if !(err is CancellationError) {
                        self.statusText = err.localizedDescription
                    }
                }
            }
        }
        guard let sess = NFCTagReaderSession(pollingOption: .iso14443, delegate: bridge) else {
            statusText = "Could not start NFC reader session (requires CoreNFC entitlement)."
            return
        }
        self.bridge = bridge
        self.session = sess
        isScanning = true
        statusText = "Hold the base of an amiibo near the top of your iPhone…"
        sess.alertMessage = "Hold your amiibo near the top of your iPhone."
        sess.begin()
        #else
        statusText = "CoreNFC is unavailable in this build."
        #endif
    }
}

struct ConsoleAmiiboShelfSection: View {
    @State private var items: [ConsoleAmiiboItem] = []
    @State private var scanner = ConsoleNFCScanner()
    @State private var statusNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Amiibo Shelf", systemImage: "wave.3.right.circle.fill")
                    .nxFont(.subheadline, weight: .bold)
                    .foregroundStyle(GateColor.text)
                Spacer()
                Text("\(items.count)")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.muted)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    amiiboActionButtons(fixedHorizontal: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    amiiboActionButtons(fixedHorizontal: false)
                }
            }

            if let msg = statusNote ?? scanner.statusText {
                Text(msg)
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.line)
            }

            if items.isEmpty {
                Text("Add .bin dumps (520–572 bytes) or scan a physical amiibo on iPhone. They appear in the in-game menu for amiibo-compatible games.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
            } else {
                ForEach(items) { item in
                    HStack {
                        Image(systemName: "wave.3.right")
                            .foregroundStyle(GateColor.line)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(GateColor.text)
                            Text("\(item.sizeBytes) bytes")
                                .nxFont(.caption2)
                                .foregroundStyle(GateColor.muted)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            ConsoleAmiiboShelfStore.delete(item)
                            reload()
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(IOSWidgetTheme.coral)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
        .onAppear { reload() }
    }

    @ViewBuilder
    private func amiiboActionButtons(fixedHorizontal: Bool) -> some View {
        Button {
            NX18IOSDocumentPicker.presentFiles(allowsMultipleSelection: true, asCopy: true) { urls in
                defer {
                    let stagingRoot = NX18IOSDocumentPicker.fileStagingRootURL.standardizedFileURL.path + "/"
                    for u in urls {
                        let std = u.standardizedFileURL
                        guard std.path.hasPrefix(stagingRoot) else { continue }
                        let parent = std.deletingLastPathComponent()
                        if parent.standardizedFileURL.path.hasPrefix(stagingRoot) {
                            try? FileManager.default.removeItem(at: parent)
                        } else {
                            try? FileManager.default.removeItem(at: std)
                        }
                    }
                }
                var added = 0
                for u in urls {
                    let scoped = u.startAccessingSecurityScopedResource()
                    defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: u) {
                        do {
                            _ = try ConsoleAmiiboShelfStore.saveDump(data, suggestedName: u.deletingPathExtension().lastPathComponent)
                            added += 1
                        } catch {
                            statusNote = error.localizedDescription
                        }
                    }
                }
                if added > 0 { statusNote = "Imported \(added) amiibo file\(added == 1 ? "" : "s")." }
                reload()
            }
        } label: {
            Label("Import .bin", systemImage: "square.and.arrow.down")
                .nxFont(.caption, weight: .bold)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: fixedHorizontal, vertical: false)
                .foregroundStyle(GateColor.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(GateColor.well))
                .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)

        if scanner.isSupported {
            Button {
                scanner.scan { _ in reload() }
            } label: {
                Label("Scan Physical Amiibo", systemImage: "sensor.tag.radiowaves.forward")
                    .nxFont(.caption, weight: .bold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: fixedHorizontal, vertical: false)
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GateColor.chosen))
            }
            .buttonStyle(.plain)
            .disabled(scanner.isScanning)
        }
    }

    private func reload() {
        items = ConsoleAmiiboShelfStore.list()
    }
}
