// X3 Switch 2 Liquid Glass Mii Studio UI (shared across Mac Beam and iOS/iPadOS Beam).
// Includes the Player Settings Dashboard Card (shelf, Primary badge, Import/Create, MiiModel 3D Asset status)
// and the full split-stage 9-category Mii Studio Editor Sheet with 3D/2D live preview and avatar export.
import Foundation
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum NX18MiiStudioEditorCategory: String, CaseIterable, Identifiable, Sendable {
    case profile, face, hair, eyes, brows, nose, mouth, facialHair, glassesMole

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .profile: "Profile"
        case .face: "Face"
        case .hair: "Hair"
        case .eyes: "Eyes"
        case .brows: "Brows"
        case .nose: "Nose"
        case .mouth: "Mouth"
        case .facialHair: "Facial Hair"
        case .glassesMole: "Glasses & Mole"
        }
    }

    public var symbol: String {
        switch self {
        case .profile: "person.text.rectangle"
        case .face: "face.smiling"
        case .hair: "comb"
        case .eyes: "eye"
        case .brows: "eyebrow"
        case .nose: "nose"
        case .mouth: "mouth"
        case .facialHair: "mustache"
        case .glassesMole: "eyeglasses"
        }
    }
}

public enum NX18MiiStudioEditorBounds {
    public static let height: ClosedRange<Int> = 0...127
    public static let build: ClosedRange<Int> = 0...127
    public static let facelineType: ClosedRange<Int> = 0...11
    public static let facelineWrinkle: ClosedRange<Int> = 0...11
    public static let facelineMake: ClosedRange<Int> = 0...11
    public static let hairType: ClosedRange<Int> = 0...131
    public static let eyeType: ClosedRange<Int> = 0...61
    public static let eyeScale: ClosedRange<Int> = 0...7
    public static let eyeAspect: ClosedRange<Int> = 0...6
    public static let eyeRotate: ClosedRange<Int> = 0...7
    public static let eyeX: ClosedRange<Int> = 0...12
    public static let eyeY: ClosedRange<Int> = 0...18
    public static let eyebrowType: ClosedRange<Int> = 0...23
    public static let eyebrowScale: ClosedRange<Int> = 0...7
    public static let eyebrowAspect: ClosedRange<Int> = 0...6
    public static let eyebrowRotate: ClosedRange<Int> = 0...11
    public static let eyebrowX: ClosedRange<Int> = 0...12
    public static let eyebrowY: ClosedRange<Int> = 3...18
    public static let noseType: ClosedRange<Int> = 0...17
    public static let noseScale: ClosedRange<Int> = 0...8
    public static let noseY: ClosedRange<Int> = 0...18
    public static let mouthType: ClosedRange<Int> = 0...36
    public static let mouthScale: ClosedRange<Int> = 0...8
    public static let mouthAspect: ClosedRange<Int> = 0...6
    public static let mouthY: ClosedRange<Int> = 0...18
    public static let beardType: ClosedRange<Int> = 0...5
    public static let mustacheType: ClosedRange<Int> = 0...5
    public static let mustacheScale: ClosedRange<Int> = 0...8
    public static let mustacheY: ClosedRange<Int> = 0...16
    public static let glassType: ClosedRange<Int> = 0...19
    public static let glassScale: ClosedRange<Int> = 0...7
    public static let glassY: ClosedRange<Int> = 0...20
    public static let moleScale: ClosedRange<Int> = 0...8
    public static let moleX: ClosedRange<Int> = 0...16
    public static let moleY: ClosedRange<Int> = 0...30
}

// MARK: - Player Settings Dashboard Card (Mac & iOS)

public struct NX18MiiStudioDashboardCard: View {
    @State private var store = NX18MiiStore.shared
    @State private var editingMii: NX18MiiCharInfo?
    @State private var viewingMii: NX18MiiCharInfo?
    @State private var showImportSheet = false
    @State private var showMiiFileImporter = false
    @State private var showModelImporter = false
    @State private var studioCodeInput = ""
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var isSyncingMac = false

    public var showHeaderTitle: Bool

    #if os(iOS)
    public var onSyncMiisFromMac: (() async -> (Bool, String))?
    public var onPullMiiModelFromMac: (() async -> (Bool, String))?
    public var macPaired: Bool
    public var prodKeysProvider: (() -> URL?)?

    public init(
        showHeaderTitle: Bool = true,
        macPaired: Bool = false,
        onSyncMiisFromMac: (() async -> (Bool, String))? = nil,
        onPullMiiModelFromMac: (() async -> (Bool, String))? = nil,
        prodKeysProvider: (() -> URL?)? = nil
    ) {
        self.showHeaderTitle = showHeaderTitle
        self.macPaired = macPaired
        self.onSyncMiisFromMac = onSyncMiisFromMac
        self.onPullMiiModelFromMac = onPullMiiModelFromMac
        self.prodKeysProvider = prodKeysProvider
    }
    #else
    public var prodKeysProvider: (() -> URL?)?

    public init(showHeaderTitle: Bool = true, prodKeysProvider: (() -> URL?)? = nil) {
        self.showHeaderTitle = showHeaderTitle
        self.prodKeysProvider = prodKeysProvider
    }
    #endif

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            shelfRow
            actionButtonsRow
            Divider().opacity(0.35)
            miiModelAssetsRow
            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(feedbackIsError ? NX18Palette.coral : NX18Palette.cyan)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            store.reload()
            Task { await store.syncWithICloudFolder() }
        }
        .sheet(item: $editingMii) { target in
            NX18MiiStudioEditorSheet(initialMii: target, isNew: !store.miis.contains(where: { $0.createIDHex == target.createIDHex }))
        }
        .sheet(item: $viewingMii) { target in
            NX18MiiPhotoStudioSheet(initialMii: target)
        }
        .sheet(isPresented: $showImportSheet) {
            importMiiCodeSheet
        }
        #if os(macOS)
        .fileImporter(
            isPresented: $showMiiFileImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleMiiFileImport(result)
        }
        .fileImporter(
            isPresented: $showModelImporter,
            allowedContentTypes: [.folder, .zip, .data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleMiiModelImport(result)
        }
        #endif
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            if showHeaderTitle {
                Image(systemName: "person.crop.rectangle.stack.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 30, height: 30)
                    .background(NX18Palette.cyan.opacity(0.16), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mii Studio & 3D Assets")
                        .font(.headline)
                    Text("\(store.miis.count) / \(NX18MiiStore.maxActiveMiis) Miis · Primary Mii also signs scanned Amiibos")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("\(store.miis.count) / \(NX18MiiStore.maxActiveMiis) Miis · Primary Mii also signs scanned Amiibos")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(store.hasMiiModelAssets ? "3D Ready" : "2D Mode")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((store.hasMiiModelAssets ? Color.green : NX18Palette.cyan).opacity(0.18), in: Capsule())
                .foregroundStyle(store.hasMiiModelAssets ? Color.green : NX18Palette.cyan)
        }
    }

    @ViewBuilder
    private var shelfRow: some View {
        if store.miis.isEmpty {
            HStack(spacing: 12) {
                NX18MiiPortraitView(mii: .defaultMii(index: 0), size: 52)
                    .opacity(0.65)
                VStack(alignment: .leading, spacing: 3) {
                    Text("No Miis created yet")
                        .font(.subheadline.weight(.semibold))
                    Text("Create a Mii with zero firmware required, or import .charinfo, .mii, or Mii Studio codes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(store.miis) { mii in
                        let isPrimary = store.primaryCreateID == mii.createIDHex
                        Button {
                            editingMii = mii
                        } label: {
                            VStack(spacing: 5) {
                                ZStack(alignment: .topTrailing) {
                                    NX18MiiPortraitView(mii: mii, size: 58)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(isPrimary ? NX18Palette.cyan : Color.primary.opacity(0.12), lineWidth: isPrimary ? 2 : 1)
                                        )
                                    if isPrimary {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(4)
                                            .background(NX18Palette.cyan, in: Circle())
                                            .offset(x: 4, y: -4)
                                    }
                                }
                                Text(mii.nickname)
                                    .font(.caption.weight(isPrimary ? .semibold : .regular))
                                    .lineLimit(1)
                                    .frame(maxWidth: 64)
                            }
                            .padding(6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                viewingMii = mii
                            } label: {
                                Label("Open in 3D Viewer…", systemImage: "camera.viewfinder")
                            }
                            Button {
                                editingMii = mii
                            } label: {
                                Label("Edit Mii…", systemImage: "pencil")
                            }
                            if !isPrimary {
                                Button {
                                    store.setPrimary(createIDHex: mii.createIDHex)
                                } label: {
                                    Label("Set as Primary Mii", systemImage: "star")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                store.delete(createIDHex: mii.createIDHex)
                            } label: {
                                Label("Delete Mii", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    #if os(iOS)
    private func iosChipLabel(
        _ title: String,
        systemImage: String,
        prominent: Bool = false,
        expand: Bool = true
    ) -> some View {
        Label(title, systemImage: systemImage)
            .nxFont(.caption, weight: .bold)
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(prominent ? GateColor.ink : GateColor.text)
            .frame(maxWidth: expand ? .infinity : nil)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Capsule().fill(prominent ? GateColor.chosen : GateColor.well))
            .overlay(Capsule().strokeBorder(prominent ? Color.clear : GateColor.hairline, lineWidth: 1))
    }
    #endif

    @ViewBuilder
    private var actionButtonsRow: some View {
        #if os(iOS)
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        LazyVGrid(columns: cols, spacing: 8) {
            Button {
                let fresh = NX18MiiCharInfo.random(nickname: "Player")
                editingMii = fresh
            } label: {
                iosChipLabel("Create Mii", systemImage: "plus.circle.fill", prominent: true)
            }
            .buttonStyle(.plain)

            Button {
                showImportSheet = true
            } label: {
                iosChipLabel("Import Code / File…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.plain)

            if let primary = store.primaryMii {
                Button {
                    viewingMii = primary
                } label: {
                    iosChipLabel("3D Viewer", systemImage: "camera.viewfinder")
                }
                .buttonStyle(.plain)

                Button {
                    let model3D = store.hasMiiModelAssets
                        ? (NX18MiiModel3D.cachedDefaultModel() ?? NX18MiiModel3D.load(from: store.modelRoot))
                        : nil
                    let ok = NX18MiiAvatarExporter.applyToProfile(primary, prefer3D: model3D != nil, model3D: model3D)
                    feedbackIsError = !ok
                    feedback = ok ? "Applied \(primary.nickname) as your NX 18 Profile avatar." : "Could not export Mii avatar JPEG."
                } label: {
                    iosChipLabel("Use as Avatar", systemImage: "person.crop.circle.badge.checkmark")
                }
                .buttonStyle(.plain)
            }
        }
        #else
        HStack(spacing: 8) {
            Button {
                let fresh = NX18MiiCharInfo.random(nickname: "Player")
                editingMii = fresh
            } label: {
                Label("Create Mii", systemImage: "plus.circle.fill")
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(NX18Palette.cyan)

            Button {
                showImportSheet = true
            } label: {
                Label("Import Code / File…", systemImage: "square.and.arrow.down")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)

            if let primary = store.primaryMii {
                Button {
                    viewingMii = primary
                } label: {
                    Label("3D Viewer", systemImage: "camera.viewfinder")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)

                Button {
                    let model3D = store.hasMiiModelAssets
                        ? (NX18MiiModel3D.cachedDefaultModel() ?? NX18MiiModel3D.load(from: store.modelRoot))
                        : nil
                    let ok = NX18MiiAvatarExporter.applyToProfile(primary, prefer3D: model3D != nil, model3D: model3D)
                    feedbackIsError = !ok
                    feedback = ok ? "Applied \(primary.nickname) as your NX 18 Profile avatar." : "Could not export Mii avatar JPEG."
                } label: {
                    Label("Use as Avatar", systemImage: "person.crop.circle.badge.checkmark")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
            }
        }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private func iosMiiModelAssetChips(expand: Bool) -> some View {
        Menu {
            Button {
                NX18IOSDocumentPicker.presentFiles(asCopy: true) { urls in
                    handleMiiModelImport(.success(urls))
                }
            } label: {
                Label("Choose File (.zip / .nca)…", systemImage: "zipper.page")
            }
            Button {
                NX18IOSDocumentPicker.presentFolder { url in
                    handleMiiModelImport(.success([url]))
                }
            } label: {
                Label("Choose MiiModel Folder…", systemImage: "folder")
            }
        } label: {
            iosChipLabel(
                store.hasMiiModelAssets ? "Re-import MiiModel…" : "Import MiiModel…",
                systemImage: "cube.transparent",
                expand: expand
            )
            .fixedSize(horizontal: !expand, vertical: false)
        }
        .buttonStyle(.plain)
        .disabled(store.isImportingModel)

        if macPaired {
            Button {
                guard !isSyncingMac else { return }
                isSyncingMac = true
                Task {
                    defer { isSyncingMac = false }
                    if let syncFn = onSyncMiisFromMac {
                        let (ok, msg) = await syncFn()
                        feedbackIsError = !ok
                        feedback = msg
                    }
                }
            } label: {
                iosChipLabel("Sync Miis", systemImage: "arrow.trianglehead.2.clockwise.rotate.90", expand: expand)
                    .fixedSize(horizontal: !expand, vertical: false)
            }
            .buttonStyle(.plain)
            .disabled(isSyncingMac)

            if !store.hasMiiModelAssets, let pullFn = onPullMiiModelFromMac {
                Button {
                    guard !isSyncingMac else { return }
                    isSyncingMac = true
                    Task {
                        defer { isSyncingMac = false }
                        let (ok, msg) = await pullFn()
                        if ok {
                            NX18MiiModel3D.invalidateCachedDefaultModel()
                            NX18MiiPortraitCache.invalidateAll()
                        }
                        feedbackIsError = !ok
                        feedback = msg
                    }
                } label: {
                    iosChipLabel("Pull 3D from Mac", systemImage: "desktopcomputer.and.arrow.down", prominent: true, expand: expand)
                        .fixedSize(horizontal: !expand, vertical: false)
                }
                .buttonStyle(.plain)
                .disabled(isSyncingMac)
            }
        }
    }
    #endif

    private var miiModelAssetsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("3D MiiModel System Data (0100000000000802)")
                        .font(.subheadline.weight(.semibold))
                    Text(store.hasMiiModelAssets
                         ? "Installed — games render authentic 3D Mii heads and Mii Studio unlocks live 3D preview."
                         : "Optional: import a 6-.dat MiiModel folder, .nca, or Switch firmware .zip (uses prod.keys) for in-game 3D Mii heads.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if store.isImportingModel || isSyncingMac {
                    ProgressView().controlSize(.small)
                }
            }
            #if os(iOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    iosMiiModelAssetChips(expand: false)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    iosMiiModelAssetChips(expand: true)
                }
            }
            #else
            HStack(spacing: 8) {
                Button {
                    showModelImporter = true
                } label: {
                    Label(store.hasMiiModelAssets ? "Re-import MiiModel…" : "Import MiiModel / Firmware…", systemImage: "cube.transparent")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .disabled(store.isImportingModel)
            }
            #endif
        }
    }

    private var importMiiCodeSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Import Mii")
                    .font(.title3.weight(.bold))
                Spacer()
                Button("Close") { showImportSheet = false }
            }
            Text("Paste a 92- or 94-character Mii Studio hex code, or pick a .charinfo (88B), Switch StoreData (68B), or 3DS/Wii U .mii/.cfsd (96B) file.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Mii Studio hex code…", text: $studioCodeInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
            HStack {
                Button("Choose File…") {
                    #if os(iOS)
                    NX18IOSDocumentPicker.presentFiles(asCopy: true) { urls in
                        showImportSheet = false
                        handleMiiFileImport(.success(urls))
                    }
                    #else
                    showImportSheet = false
                    showMiiFileImporter = true
                    #endif
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Import Code") {
                    do {
                        let mii = try NX18MiiCodec.importStudioCode(studioCodeInput)
                        let saved = try store.upsert(mii)
                        studioCodeInput = ""
                        showImportSheet = false
                        feedbackIsError = false
                        feedback = "Imported \(saved.nickname) into your Mii Database."
                    } catch {
                        feedbackIsError = true
                        feedback = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(NX18Palette.cyan)
                .disabled(studioCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 460)
        #endif
    }

    #if os(iOS)
    private func cleanupStagedPickedURL(_ url: URL) {
        let stagingRoot = NX18IOSDocumentPicker.fileStagingRootURL.standardizedFileURL.path + "/"
        let std = url.standardizedFileURL
        guard std.path.hasPrefix(stagingRoot) else { return }
        let parent = std.deletingLastPathComponent()
        if parent.standardizedFileURL.path.hasPrefix(stagingRoot) {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: std)
        }
    }
    #endif

    private func handleMiiFileImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        #if os(iOS)
        defer { cleanupStagedPickedURL(url) }
        #endif
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let fallback = url.deletingPathExtension().lastPathComponent
            let mii = try NX18MiiCodec.importAny(data: data, fallbackName: fallback)
            let saved = try store.upsert(mii)
            feedbackIsError = false
            feedback = "Imported \(saved.nickname) from \(url.lastPathComponent)."
        } catch {
            feedbackIsError = true
            feedback = error.localizedDescription
        }
    }

    private func handleMiiModelImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let keysURL = prodKeysProvider?()
        Task {
            defer {
                if let u = keysURL,
                   u.lastPathComponent.hasPrefix("nx18_mii_vault_keys_") || u.lastPathComponent == "nx18_mii_vault_keys.tmp" {
                    try? FileManager.default.removeItem(at: u)
                }
                #if os(iOS)
                cleanupStagedPickedURL(url)
                #endif
            }
            do {
                try await store.importMiiModel(from: url, prodKeysURL: keysURL)
                NX18MiiModel3D.invalidateCachedDefaultModel()
                NX18MiiPortraitCache.invalidateAll()
                feedbackIsError = false
                feedback = "Installed validated MiiModel (0100000000000802) 3D assets."
            } catch {
                feedbackIsError = true
                feedback = error.localizedDescription
            }
        }
    }
}

// MARK: - Split-Stage X3 Mii Studio Editor Sheet

public struct NX18MiiStudioEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = NX18MiiStore.shared
    @State private var draft: NX18MiiCharInfo
    @State private var category: NX18MiiStudioEditorCategory = .profile
    @State private var use3DPreview: Bool = false
    @State private var model3D: NX18MiiModel3D?
    @State private var showPhotoStudio = false
    @State private var didSave = false
    @State private var bannerMessage: String?
    @State private var bannerIsError = false
    public let isNew: Bool
    public var onSaveCallback: ((NX18MiiCharInfo) -> Void)?

    public init(initialMii: NX18MiiCharInfo, isNew: Bool = false, onSaveCallback: ((NX18MiiCharInfo) -> Void)? = nil) {
        self._draft = State(initialValue: initialMii.sanitized())
        self.isNew = isNew
        self.onSaveCallback = onSaveCallback
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().opacity(0.25)
            editorContent
            if let bannerMessage {
                Text(bannerMessage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(bannerIsError ? NX18Palette.coral : NX18Palette.cyan)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            Divider().opacity(0.25)
            bottomBar
        }
        #if os(macOS)
        .frame(width: 780, height: 560)
        #endif
        .onAppear {
            if store.hasMiiModelAssets {
                model3D = NX18MiiModel3D.cachedDefaultModel() ?? NX18MiiModel3D.load(from: store.modelRoot)
                use3DPreview = model3D != nil
            }
        }
        .onDisappear {
            if isNew && !didSave && !store.miis.contains(where: { $0.createIDHex == draft.createIDHex }) {
                NX18MiiCustomAssetStore.shared.removeAllAssets(for: draft.createIDHex)
            }
        }
        .sheet(isPresented: $showPhotoStudio) {
            NX18MiiPhotoStudioSheet(initialMii: draft)
        }
    }

    private var topBar: some View {
        #if os(macOS)
        HStack(spacing: 12) {
            Text(isNew ? "Create Mii" : "Edit Mii — \(draft.nickname)")
                .font(.title3.weight(.bold))
                .lineLimit(1)
            Spacer()
            if model3D != nil {
                Picker("Preview", selection: $use3DPreview) {
                    Text("3D").tag(true)
                    Text("2D").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 108)
            }
            Button {
                draft = NX18MiiCharInfo.random(
                    gender: Int(draft.gender),
                    preserveID: draft.createIDBytes,
                    nickname: draft.nickname
                )
            } label: {
                Label("Randomize", systemImage: "dice.fill")
            }
            .buttonStyle(.bordered)
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        #else
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(isNew ? "Create Mii" : "Edit \(draft.nickname)")
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                Button("Cancel") { dismiss() }
                    .font(.subheadline.weight(.medium))
            }
            HStack(spacing: 10) {
                if model3D != nil {
                    Picker("Preview", selection: $use3DPreview) {
                        Text("3D").tag(true)
                        Text("2D").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 96)
                }
                Spacer(minLength: 0)
                Button {
                    draft = NX18MiiCharInfo.random(
                        gender: Int(draft.gender),
                        preserveID: draft.createIDBytes,
                        nickname: draft.nickname
                    )
                } label: {
                    Label("Randomize", systemImage: "dice.fill")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        #endif
    }

    @ViewBuilder
    private var editorContent: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            previewColumn
                .frame(width: 260)
                .padding(16)
            Divider().opacity(0.25)
            VStack(spacing: 0) {
                categoryStrip
                Divider().opacity(0.2)
                ScrollView {
                    categoryControls
                        .padding(16)
                }
            }
        }
        #else
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                NX18MiiPortraitView(mii: draft, use3D: use3DPreview, model3D: model3D, interactiveOrbit: true, size: 112)
                VStack(alignment: .leading, spacing: 6) {
                    Text(draft.nickname)
                        .font(.headline)
                    Text(use3DPreview ? "Drag to orbit 3D Mii" : "2D Mii Studio Composer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    quickExportButtons
                }
                Spacer()
            }
            .padding(14)
            categoryStrip
            Divider().opacity(0.2)
            ScrollView {
                categoryControls
                    .padding(14)
            }
        }
        #endif
    }

    private var previewColumn: some View {
        VStack(spacing: 14) {
            NX18MiiPortraitView(
                mii: draft,
                use3D: use3DPreview,
                model3D: model3D,
                interactiveOrbit: true,
                size: 210
            )
            .shadow(color: .black.opacity(0.25), radius: 14, y: 6)

            Text(use3DPreview ? "Drag to orbit live 3D MiiModel head" : "2D stylized composer (import MiiModel for live 3D)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            quickExportButtons
            Spacer()
        }
    }

    private var quickExportButtons: some View {
        VStack(spacing: 6) {
            Button {
                showPhotoStudio = true
            } label: {
                Label("3D Viewer & Pose…", systemImage: "camera.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(NX18Palette.cyan)

            Button {
                let ok = NX18MiiAvatarExporter.applyToProfile(draft, prefer3D: use3DPreview, model3D: model3D)
                bannerIsError = !ok
                bannerMessage = ok ? "Updated your NX 18 Profile picture (256×256 JPEG)." : "Failed to export profile avatar."
            } label: {
                Label("Use as Profile Avatar", systemImage: "person.crop.circle.badge.checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                let code = NX18MiiCodec.exportStudioCode(draft, obfuscated: false)
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                #else
                UIPasteboard.general.string = code
                #endif
                bannerIsError = false
                bannerMessage = "Copied 92-char Mii Studio share code to clipboard."
            } label: {
                Label("Copy Studio Code", systemImage: "document.on.document")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    private var categoryStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(NX18MiiStudioEditorCategory.allCases) { cat in
                    let active = category == cat
                    Button {
                        category = cat
                    } label: {
                        Label(cat.title, systemImage: cat.symbol)
                            .font(.caption.weight(active ? .semibold : .medium))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(active ? NX18Palette.cyan.opacity(0.22) : Color.primary.opacity(0.06), in: Capsule())
                            .overlay(Capsule().strokeBorder(active ? NX18Palette.cyan : Color.clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var categoryControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch category {
            case .profile:
                profileTabControls
            case .face:
                faceTabControls
            case .hair:
                hairTabControls
            case .eyes:
                eyesTabControls
            case .brows:
                browsTabControls
            case .nose:
                noseTabControls
            case .mouth:
                mouthTabControls
            case .facialHair:
                facialHairTabControls
            case .glassesMole:
                glassesMoleTabControls
            }
        }
    }

    private var profileTabControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Nickname").frame(width: 90, alignment: .leading)
                TextField("Nickname (max 10)", text: $draft.nickname)
                    .textFieldStyle(.roundedBorder)
            }
            Picker("Gender", selection: Binding(get: { Int(draft.gender) }, set: { draft.gender = UInt8($0) })) {
                Text("Male").tag(0)
                Text("Female").tag(1)
            }
            .pickerStyle(.segmented)
            miiSlider("Height", value: $draft.height, range: NX18MiiStudioEditorBounds.height)
            miiSlider("Build", value: $draft.build, range: NX18MiiStudioEditorBounds.build)
            Text("Favorite Color").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 32), spacing: 8)], spacing: 8) {
                ForEach(0..<12, id: \.self) { idx in
                    swatchCircle(
                        color: NX18MiiPalette.favoriteColors[idx].rgb.swiftUIColor,
                        selected: Int(draft.favoriteColor) == idx
                    ) { draft.favoriteColor = UInt8(idx) }
                }
            }
        }
    }

    private var faceTabControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Skin Tone").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(0..<NX18MiiPalette.skinColors.count, id: \.self) { idx in
                    swatchCircle(
                        color: NX18MiiPalette.skinColors[idx].swiftUIColor,
                        selected: Int(draft.facelineColor) == idx
                    ) { draft.facelineColor = UInt8(idx) }
                }
            }
            miiSlider("Face Shape", value: $draft.facelineType, range: NX18MiiStudioEditorBounds.facelineType)
            miiSlider("Makeup / Blush", value: $draft.facelineMake, range: NX18MiiStudioEditorBounds.facelineMake)
            miiSlider("Wrinkles", value: $draft.facelineWrinkle, range: NX18MiiStudioEditorBounds.facelineWrinkle)
        }
    }

    private var hairTabControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            miiSlider("Hairstyle", value: $draft.hairType, range: NX18MiiStudioEditorBounds.hairType)
            Toggle("Flip Hairstyle", isOn: Binding(get: { draft.hairFlip == 1 }, set: { draft.hairFlip = $0 ? 1 : 0 }))
            commonColorGrid(title: "Hair Color", selection: $draft.hairColor)
        }
    }

    private var eyesTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Eye Style", value: $draft.eyeType, range: NX18MiiStudioEditorBounds.eyeType)
            miiSlider("Scale", value: $draft.eyeScale, range: NX18MiiStudioEditorBounds.eyeScale)
            miiSlider("Aspect", value: $draft.eyeAspect, range: NX18MiiStudioEditorBounds.eyeAspect)
            miiSlider("Rotation", value: $draft.eyeRotate, range: NX18MiiStudioEditorBounds.eyeRotate)
            miiSlider("Spacing", value: $draft.eyeX, range: NX18MiiStudioEditorBounds.eyeX)
            miiSlider("Height", value: $draft.eyeY, range: NX18MiiStudioEditorBounds.eyeY)
            commonColorGrid(title: "Eye Color", selection: $draft.eyeColor)
        }
    }

    private var browsTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Eyebrow Style", value: $draft.eyebrowType, range: NX18MiiStudioEditorBounds.eyebrowType)
            miiSlider("Scale", value: $draft.eyebrowScale, range: NX18MiiStudioEditorBounds.eyebrowScale)
            miiSlider("Aspect", value: $draft.eyebrowAspect, range: NX18MiiStudioEditorBounds.eyebrowAspect)
            miiSlider("Rotation", value: $draft.eyebrowRotate, range: NX18MiiStudioEditorBounds.eyebrowRotate)
            miiSlider("Spacing", value: $draft.eyebrowX, range: NX18MiiStudioEditorBounds.eyebrowX)
            miiSlider("Height", value: $draft.eyebrowY, range: NX18MiiStudioEditorBounds.eyebrowY)
            commonColorGrid(title: "Eyebrow Color", selection: $draft.eyebrowColor)
        }
    }

    private var noseTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Nose Style", value: $draft.noseType, range: NX18MiiStudioEditorBounds.noseType)
            miiSlider("Scale", value: $draft.noseScale, range: NX18MiiStudioEditorBounds.noseScale)
            miiSlider("Height", value: $draft.noseY, range: NX18MiiStudioEditorBounds.noseY)
        }
    }

    private var mouthTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Mouth Style", value: $draft.mouthType, range: NX18MiiStudioEditorBounds.mouthType)
            miiSlider("Scale", value: $draft.mouthScale, range: NX18MiiStudioEditorBounds.mouthScale)
            miiSlider("Aspect", value: $draft.mouthAspect, range: NX18MiiStudioEditorBounds.mouthAspect)
            miiSlider("Height", value: $draft.mouthY, range: NX18MiiStudioEditorBounds.mouthY)
            commonColorGrid(title: "Lip Color", selection: $draft.mouthColor)
        }
    }

    private var facialHairTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Beard Style", value: $draft.beardType, range: NX18MiiStudioEditorBounds.beardType)
            miiSlider("Mustache Style", value: $draft.mustacheType, range: NX18MiiStudioEditorBounds.mustacheType)
            miiSlider("Mustache Scale", value: $draft.mustacheScale, range: NX18MiiStudioEditorBounds.mustacheScale)
            miiSlider("Mustache Height", value: $draft.mustacheY, range: NX18MiiStudioEditorBounds.mustacheY)
            commonColorGrid(title: "Facial Hair Color", selection: $draft.beardColor)
        }
    }

    private var glassesMoleTabControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            miiSlider("Glasses Style", value: $draft.glassType, range: NX18MiiStudioEditorBounds.glassType)
            miiSlider("Glasses Scale", value: $draft.glassScale, range: NX18MiiStudioEditorBounds.glassScale)
            miiSlider("Glasses Height", value: $draft.glassY, range: NX18MiiStudioEditorBounds.glassY)
            commonColorGrid(title: "Glasses Color", selection: $draft.glassColor)
            Divider().opacity(0.25)
            Toggle("Beauty Mark / Mole", isOn: Binding(get: { draft.moleType == 1 }, set: { draft.moleType = $0 ? 1 : 0 }))
            if draft.moleType == 1 {
                miiSlider("Mole Size", value: $draft.moleScale, range: NX18MiiStudioEditorBounds.moleScale)
                miiSlider("Mole X", value: $draft.moleX, range: NX18MiiStudioEditorBounds.moleX)
                miiSlider("Mole Y", value: $draft.moleY, range: NX18MiiStudioEditorBounds.moleY)
            }
        }
    }

    private func miiSlider(_ title: String, value: Binding<UInt8>, range: ClosedRange<Int>) -> some View {
        let current = Int(value.wrappedValue)
        return HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(width: 110, alignment: .leading)
            Button {
                value.wrappedValue = UInt8((current - 1).clamped(to: range))
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(current <= range.lowerBound)
            .accessibilityLabel("Decrease \(title)")

            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = UInt8(Int($0.rounded()).clamped(to: range)) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            )
            .tint(NX18Palette.cyan)

            Button {
                value.wrappedValue = UInt8((current + 1).clamped(to: range))
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(current >= range.upperBound)
            .accessibilityLabel("Increase \(title)")

            Text("\(value.wrappedValue)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .trailing)
        }
    }

    private func commonColorGrid(title: String, selection: Binding<UInt8>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(title) (#\(selection.wrappedValue))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 10)
            LazyVGrid(columns: cols, spacing: 6) {
                ForEach(0..<NX18MiiPalette.commonColors.count, id: \.self) { idx in
                    swatchCircle(
                        color: NX18MiiPalette.commonColors[idx].swiftUIColor,
                        selected: Int(selection.wrappedValue) == idx,
                        diameter: 22
                    ) { selection.wrappedValue = UInt8(idx) }
                }
            }
        }
    }

    private func swatchCircle(color: Color, selected: Bool, diameter: CGFloat = 26, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: diameter, height: diameter)
                .overlay(
                    Circle()
                        .strokeBorder(selected ? Color.white : Color.primary.opacity(0.20), lineWidth: selected ? 2.5 : 1)
                )
                .shadow(color: selected ? NX18Palette.cyan.opacity(0.75) : .clear, radius: 4)
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            if !isNew {
                Button(role: .destructive) {
                    store.delete(createIDHex: draft.createIDHex)
                    dismiss()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .buttonStyle(.bordered)

                if store.primaryCreateID != draft.createIDHex {
                    Button {
                        store.setPrimary(createIDHex: draft.createIDHex)
                        bannerIsError = false
                        bannerMessage = "\(draft.nickname) is now your Primary Mii."
                    } label: {
                        Label("Set Primary", systemImage: "star")
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
            Button("Save Mii") {
                do {
                    let saved = try store.upsert(draft, makePrimary: isNew && store.miis.isEmpty)
                    didSave = true
                    onSaveCallback?(saved)
                    dismiss()
                } catch {
                    bannerIsError = true
                    bannerMessage = error.localizedDescription
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(NX18Palette.cyan)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
