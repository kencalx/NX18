// Per-game Management Sheet:
// - Virtual Cartridge version switching, offloading, integrity verification, export & storage breakdown
// - Atmosphère Cheats & RomFS Mod Layers reading Documents/Games/<TITLE_ID>/cheats/ and mods/
// - Manuals & Companion documents browser
import SwiftUI
import UniformTypeIdentifiers

private struct CheatEntry: Identifiable, Hashable {
    var id: String { "\(fileURL.lastPathComponent)::\(name)" }
    let fileURL: URL
    let name: String
    var enabled: Bool
}

private enum GameSheetTab: String, CaseIterable, Identifiable {
    case cart = "Cart & Saves"
    case cheats = "Cheats & Mods"
    case docs = "Manuals"

    var id: String { rawValue }
}

struct ConsoleGameSheetView: View {
    let game: ConsoleGameItem
    let library: CartridgeLibrary
    let packaging: PackagingManager
    let beamLink: BeamLinkClient

    @Environment(\.dismiss) private var dismiss
    @State private var onDeviceBuilder = OnDeviceBuilder.shared
    @State private var tab: GameSheetTab = .cart
    @State private var cheatsMasterEnabled: Bool = true
    @State private var cheats: [CheatEntry] = []
    @State private var docFiles: [URL] = []
    @State private var selectedDocPreview: String?
    @State private var selectedDocName: String?
    private enum GameSheetFilePickerKind: String, Identifiable {
        case cheats, psoSeed, relocateExternalNX, appendUpdate, appendDLC
        var id: String { rawValue }
    }

    @State private var activeFilePicker: GameSheetFilePickerKind?
    @State private var showDeleteConfirm: Bool = false
    @State private var iCloudSyncStatus: String = "Checking iCloud save status…"
    @State private var iCloudSyncDetail: String?
    @State private var iCloudConnected: Bool = false
    @State private var iCloudConflict: Bool = false
    @State private var showNX18FolderPicker: Bool = false
    @State private var selectedTargetNXVersion: UInt32 = 0
    @State private var nxSwitchSummary: String?
    @State private var nxSwitchError: String?
    @State private var exportedNXURL: URL?
    @State private var showExportShareSheet: Bool = false
    @State private var showMoveExternalPicker: Bool = false
    @State private var showAddModFolderPicker: Bool = false
    @State private var modLayers: [GameModLayer] = []
    @State private var diagExportURL: URL?
    @State private var showDiagShareSheet: Bool = false
    @State private var diagExportError: String?
    @State private var psoSeedStatus: String?
    @State private var psoSeedError: String?
    @State private var psoExportReady: Bool = false
    @State private var isSyncingSaveWithMac: Bool = false
    @State private var macSaveSyncStatus: String?
    @State private var macSaveSyncError: String?
    @State private var discoveredPrograms: [NXProgramInspection] = []
    @State private var discoveredHasSwitch2Edition: Bool = false
    @State private var selectedProgramIndex: UInt32 = 0
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedRowIdx: Int = 0

    private var currentGame: ConsoleGameItem {
        library.game(for: game.titleID) ?? game
    }

    private var effectivePrograms: [NXProgramInspection] {
        if !currentGame.programs.isEmpty { return currentGame.programs }
        return discoveredPrograms
    }

    private var effectiveHasSwitch2Edition: Bool {
        currentGame.hasSwitch2Edition || discoveredHasSwitch2Edition
    }

    private var showsNXVirtualInfo: Bool {
        currentGame.storageMode == .nxVirtualCartridge
            || !currentGame.nxAvailableVersions.isEmpty
            || currentGame.dlcCount > 0
            || effectivePrograms.count > 1
            || effectiveHasSwitch2Edition
    }

    private var isSwitchingThisGame: Bool {
        onDeviceBuilder.isBuilding
            && onDeviceBuilder.switchingTitleID?.uppercased() == currentGame.titleID.uppercased()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $tab) {
                    ForEach(GameSheetTab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch tab {
                        case .cart:
                            cartStorageView
                        case .cheats:
                            cheatsView
                        case .docs:
                            manualsCompanionView
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle(currentGame.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                        library.launchGame(currentGame, skipGate: true, program: Int(selectedProgramIndex))
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .fontWeight(.bold)
                    }
                    .tint(IOSWidgetTheme.switchRed)
                }
            }
            .onAppear {
                selectedTargetNXVersion = currentGame.nxActiveVersion
                    ?? currentGame.nxAvailableVersions.max(by: { $0.version < $1.version })?.version
                    ?? 0
                if let firstProg = effectivePrograms.first {
                    selectedProgramIndex = firstProg.programIndex
                }
                cheatsMasterEnabled = loadCheatsMasterEnabled()
                loadCheats()
                loadMods()
                loadDocs()
                refreshICloudStatus()
                refreshPSOExportAvailability()
                inspectProgramsIfNeeded()
                padToken = BeamConsoleGamepad.shared.pushHandler { action in
                    handlePad(action)
                }
            }
            .onDisappear {
                if let tok = padToken {
                    BeamConsoleGamepad.shared.popHandler(tok)
                    padToken = nil
                }
            }
            .onChange(of: currentGame.nxActiveVersion) { _, newVersion in
                if let newVersion {
                    selectedTargetNXVersion = newVersion
                }
            }
            .sheet(isPresented: $showExportShareSheet) {
                if let url = exportedNXURL {
                    BeamActivityShareSheet(items: [url])
                }
            }
            .sheet(isPresented: $showDiagShareSheet) {
                if let url = diagExportURL {
                    BeamActivityShareSheet(items: [url])
                }
            }
            .sheet(isPresented: $showNX18FolderPicker) {
                ConsoleFolderPicker { url in
                    showNX18FolderPicker = false
                    if dm_store_nx18_folder(url) {
                        dm_set_nx18_cloud_shared(true)
                        refreshICloudStatus()
                    } else {
                        iCloudSyncStatus = "Could not bookmark that folder. Choose a folder inside iCloud Drive."
                    }
                } onCancel: {
                    showNX18FolderPicker = false
                }
            }
            .sheet(item: $activeFilePicker) { kind in
                switch kind {
                case .cheats:
                    ConsoleFilePicker(
                        contentTypes: [.plainText, .item, .data],
                        allowsMultipleSelection: true,
                        asCopy: true
                    ) { urls in
                        activeFilePicker = nil
                        importCheats(.success(urls))
                    } onCancel: {
                        activeFilePicker = nil
                    }
                case .psoSeed:
                    ConsoleFilePicker(
                        contentTypes: [.tabSeparatedText, .plainText, .item, .data],
                        allowsMultipleSelection: false,
                        asCopy: true
                    ) { urls in
                        activeFilePicker = nil
                        importPSOSeed(.success(urls))
                    } onCancel: {
                        activeFilePicker = nil
                    }
                case .relocateExternalNX:
                    ConsoleFilePicker(
                        contentTypes: [.item, .data],
                        allowsMultipleSelection: false,
                        asCopy: false
                    ) { urls in
                        activeFilePicker = nil
                        guard let picked = urls.first else { return }
                        nxSwitchSummary = nil
                        nxSwitchError = nil
                        Task {
                            do {
                                try await onDeviceBuilder.relocateExternalCart(
                                    for: currentGame,
                                    to: picked,
                                    library: library
                                )
                                nxSwitchSummary = onDeviceBuilder.lastSummary
                            } catch {
                                nxSwitchError = error.localizedDescription
                            }
                        }
                    } onCancel: {
                        activeFilePicker = nil
                    }
                case .appendUpdate:
                    ConsoleFilePicker(
                        contentTypes: [.item, .data],
                        allowsMultipleSelection: false,
                        asCopy: true
                    ) { urls in
                        activeFilePicker = nil
                        guard !urls.isEmpty else { return }
                        nxSwitchSummary = nil
                        nxSwitchError = nil
                        Task {
                            defer { urls.forEach { OnDeviceBuilder.removeTemporaryPickedFileIfNeeded($0) } }
                            do {
                                try await onDeviceBuilder.appendUpdatesOrDLCsToCart(
                                    for: currentGame,
                                    updateURLs: urls,
                                    dlcURLs: [],
                                    library: library,
                                    packaging: packaging
                                )
                                nxSwitchSummary = onDeviceBuilder.lastSummary
                            } catch {
                                nxSwitchError = error.localizedDescription
                            }
                        }
                    } onCancel: {
                        activeFilePicker = nil
                    }
                case .appendDLC:
                    ConsoleFilePicker(
                        contentTypes: [.item, .data],
                        allowsMultipleSelection: true,
                        asCopy: true
                    ) { urls in
                        activeFilePicker = nil
                        guard !urls.isEmpty else { return }
                        nxSwitchSummary = nil
                        nxSwitchError = nil
                        Task {
                            defer { urls.forEach { OnDeviceBuilder.removeTemporaryPickedFileIfNeeded($0) } }
                            do {
                                try await onDeviceBuilder.appendUpdatesOrDLCsToCart(
                                    for: currentGame,
                                    updateURLs: [],
                                    dlcURLs: urls,
                                    library: library,
                                    packaging: packaging
                                )
                                nxSwitchSummary = onDeviceBuilder.lastSummary
                            } catch {
                                nxSwitchError = error.localizedDescription
                            }
                        }
                    } onCancel: {
                        activeFilePicker = nil
                    }
                }
            }
            .sheet(isPresented: $showMoveExternalPicker) {
                ConsoleFolderPicker { folderURL in
                    showMoveExternalPicker = false
                    nxSwitchSummary = nil
                    nxSwitchError = nil
                    Task {
                        do {
                            try await onDeviceBuilder.moveInternalCartToExternal(
                                for: currentGame,
                                destinationFolder: folderURL,
                                library: library
                            )
                            nxSwitchSummary = onDeviceBuilder.lastSummary
                        } catch {
                            nxSwitchError = error.localizedDescription
                        }
                    }
                } onCancel: {
                    showMoveExternalPicker = false
                }
            }
            .sheet(isPresented: $showAddModFolderPicker) {
                ConsoleFolderPicker { folderURL in
                    showAddModFolderPicker = false
                    guard let dir = currentGame.directoryURL else { return }
                    do {
                        _ = try GameModManager.importModFolder(from: folderURL, into: dir)
                        loadMods()
                    } catch {
                        nxSwitchError = error.localizedDescription
                    }
                } onCancel: {
                    showAddModFolderPicker = false
                }
            }
            .confirmationDialog("Remove \(currentGame.name)?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Remove Game (Keep Saves)", role: .destructive) {
                    try? library.deleteCartridge(currentGame, keepSaves: true)
                    dismiss()
                }
                Button("Remove Everything Including Saves", role: .destructive) {
                    try? library.deleteCartridge(currentGame, keepSaves: false)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    // MARK: - Atmosphère Cheats Toggler

    private var cheatsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Enable Atmosphère Cheats", isOn: $cheatsMasterEnabled)
                .tint(IOSWidgetTheme.cyan)
                .onChange(of: cheatsMasterEnabled) { _, on in
                    setCheatsMasterEnabled(on)
                    if let dir = currentGame.directoryURL {
                        let ctx = NX18GameContext.forCartridge(
                            titleID: currentGame.titleID,
                            name: currentGame.name,
                            version: currentGame.version,
                            gameDir: dir
                        )
                        NX18GameSettingsSync.push(
                            titleID: currentGame.titleID,
                            defaults: ctx.userDefaults,
                            enabledMods: modLayers.filter(\.enabled).map(\.id),
                            cheatsEnabled: on
                        )
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
                .beamControllerFocus(padActive && tab == .cheats && focusedRowIdx == 0, cornerRadius: 14)

            HStack {
                Text("Build ID: \(currentGame.buildID.isEmpty ? "Unknown" : currentGame.buildID)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    activeFilePicker = .cheats
                } label: {
                    Label("Add .txt", systemImage: "plus")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.bordered)
                .tint(IOSWidgetTheme.cyan)
            }

            if cheats.isEmpty {
                Text("No cheat files found under Documents/Games/\(game.titleID)/cheats/. Drop an Atmosphère `<build_id>.txt` file to toggle cheats here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
            } else {
                ForEach(Array($cheats.enumerated()), id: \.element.id) { idx, $entry in
                    Toggle(isOn: $entry.enabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).font(.subheadline.weight(.semibold))
                            Text(entry.fileURL.lastPathComponent).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    .tint(IOSWidgetTheme.cyan)
                    .onChange(of: entry.enabled) { _, _ in
                        persistEnabledCheats()
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
                    .beamControllerFocus(padActive && tab == .cheats && focusedRowIdx == 1 + idx, cornerRadius: 14)
                }
            }

            Divider()
                .padding(.vertical, 4)

            HStack {
                Text("Mod Layers (RomFS Overlay)")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Button {
                    showAddModFolderPicker = true
                } label: {
                    Label("Add Mod Folder…", systemImage: "folder.badge.plus")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.bordered)
                .tint(IOSWidgetTheme.cyan)
            }

            if modLayers.isEmpty {
                Text("No mod layers installed. Add a folder containing a romfs/ overlay (or raw replacement files) to toggle mods on or off before play.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
            } else {
                ForEach(Array(modLayers.enumerated()), id: \.element.id) { idx, mod in
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { mod.enabled },
                            set: { newVal in
                                guard let dir = currentGame.directoryURL else { return }
                                GameModManager.setEnabled(newVal, modID: mod.id, in: dir)
                                loadMods()
                                let ctx = NX18GameContext.forCartridge(
                                    titleID: currentGame.titleID,
                                    name: currentGame.name,
                                    version: currentGame.version,
                                    gameDir: dir
                                )
                                NX18GameSettingsSync.push(
                                    titleID: currentGame.titleID,
                                    defaults: ctx.userDefaults,
                                    enabledMods: modLayers.filter(\.enabled).map(\.id),
                                    cheatsEnabled: cheatsMasterEnabled
                                )
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mod.name)
                                    .font(.subheadline.weight(.semibold))
                                Text("\(mod.fileCount) file\(mod.fileCount == 1 ? "" : "s")\(mod.description.isEmpty ? "" : " · \(mod.description)")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(IOSWidgetTheme.cyan)

                        Button(role: .destructive) {
                            guard let dir = currentGame.directoryURL else { return }
                            try? GameModManager.removeMod(modID: mod.id, in: dir)
                            loadMods()
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(IOSWidgetTheme.coral)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
                    .beamControllerFocus(padActive && tab == .cheats && focusedRowIdx == 1 + cheats.count + idx, cornerRadius: 14)
                }
            }
        }
    }

    private func loadMods() {
        guard let dir = currentGame.directoryURL else {
            modLayers = []
            return
        }
        modLayers = GameModManager.listMods(in: dir)
    }

    // MARK: - Manuals & Companion Documents

    private var manualsCompanionView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Companion files from Documents/Games/\(game.titleID)/Companion/ and offline game manuals.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if docFiles.isEmpty {
                Text("No manuals or companion notes found for this game yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
            } else {
                ForEach(Array(docFiles.enumerated()), id: \.element.path) { idx, url in
                    Button {
                        selectedDocName = url.lastPathComponent
                        selectedDocPreview = (try? String(contentsOf: url, encoding: .utf8)) ?? "Binary document (\(url.lastPathComponent))"
                    } label: {
                        HStack {
                            Image(systemName: "doc.text.fill")
                                .foregroundStyle(IOSWidgetTheme.cyan)
                            Text(url.lastPathComponent)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
                        .beamControllerFocus(padActive && tab == .docs && focusedRowIdx == idx, cornerRadius: 14)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let text = selectedDocPreview {
                VStack(alignment: .leading, spacing: 6) {
                    Text(selectedDocName ?? "Preview").font(.caption.weight(.bold)).foregroundStyle(IOSWidgetTheme.cyan)
                    Text(text.prefix(4000))
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.35)))
            }
        }
    }

    // MARK: - Cartridge, iCloud Sync & Storage Breakdown

    private var nxVirtualCartridgeCard: some View {
        let sortedVersions = currentGame.nxAvailableVersions.sorted { $0.version > $1.version }
        let activeSummary = sortedVersions.first { $0.version == currentGame.nxActiveVersion }
        let activeVersionLabel: String = {
            if let active = activeSummary {
                let disp = CartridgeLibrary.formattedVersion(active.displayVersion, fallback: active.version)
                let kind = active.snapshotType.lowercased() == "base" ? "Base" : "Update"
                return "\(disp) (\(kind))"
            }
            return CartridgeLibrary.formattedVersion(currentGame.version)
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("NX Virtual Cartridge", systemImage: "cube.box.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.green)
                if effectiveHasSwitch2Edition {
                    Text("Switch 2 Edition")
                        .font(IOSWidgetFont.font(10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(IOSWidgetTheme.switchRed))
                }
                Spacer()
                Text("\(currentGame.dlcCount) DLCs mounted")
                    .font(IOSWidgetFont.font(10.5, weight: .bold))
                    .foregroundStyle(IOSWidgetTheme.violet)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.18)))
            }

            if effectivePrograms.count > 1 {
                HStack(spacing: 10) {
                    Text("Program")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Program", selection: $selectedProgramIndex) {
                        ForEach(effectivePrograms) { prog in
                            Text(programPickerLabel(prog)).tag(prog.programIndex)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(IOSWidgetTheme.cyan)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Storage Backing")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if currentGame.isExternalNX {
                        Label(
                            currentGame.isExternalNXConnected
                                ? "\(currentGame.externalNXVolumeName ?? "External") · Connected"
                                : "\(currentGame.externalNXVolumeName ?? "External") · Drive Disconnected",
                            systemImage: currentGame.isExternalNXConnected ? "externaldrive.fill.badge.checkmark" : "externaldrive.badge.xmark"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(currentGame.isExternalNXConnected ? IOSWidgetTheme.cyan : .orange)
                    } else {
                        Text(
                            (currentGame.storageMode == .nxVirtualCartridge || !currentGame.nxAvailableVersions.isEmpty)
                                ? "Internal (Games/Carts)"
                                : currentGame.storageMode.title
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    }
                }

                HStack {
                    Text("Active Version")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(activeVersionLabel)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                }
            }

            if sortedVersions.count > 1 {
                Divider()

                HStack(spacing: 10) {
                    Text("Target Version")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Target Version", selection: $selectedTargetNXVersion) {
                        ForEach(sortedVersions) { ver in
                            Text(nxVersionPickerLabel(ver)).tag(ver.version)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(IOSWidgetTheme.cyan)
                    .disabled(onDeviceBuilder.isBuilding)
                }

                Button {
                    nxSwitchSummary = nil
                    nxSwitchError = nil
                    Task {
                        await onDeviceBuilder.switchCartridgeNXVersion(
                            game: currentGame,
                            targetVersion: selectedTargetNXVersion,
                            library: library,
                            packaging: packaging,
                            beamLink: beamLink
                        )
                        if let err = onDeviceBuilder.lastError {
                            nxSwitchError = err
                        } else {
                            nxSwitchSummary = onDeviceBuilder.lastSummary
                            cheatsMasterEnabled = loadCheatsMasterEnabled()
                            loadCheats()
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isSwitchingThisGame {
                            ProgressView()
                                .tint(.white)
                                .controlSize(.small)
                            Text("Switching Version...")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("Switch Version")
                        }
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                (onDeviceBuilder.isBuilding || selectedTargetNXVersion == currentGame.nxActiveVersion)
                                    ? Color.secondary.opacity(0.35)
                                    : IOSWidgetTheme.cyan.opacity(0.85)
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(onDeviceBuilder.isBuilding || selectedTargetNXVersion == currentGame.nxActiveVersion)
            }

            if currentGame.isExternalNX {
                HStack(spacing: 8) {
                    Button {
                        nxSwitchSummary = nil
                        nxSwitchError = nil
                        Task {
                            do {
                                try await onDeviceBuilder.copyExternalCartToInternal(
                                    for: currentGame,
                                    library: library
                                )
                                nxSwitchSummary = onDeviceBuilder.lastSummary
                            } catch {
                                nxSwitchError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Copy to Internal", systemImage: "internaldrive.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill((onDeviceBuilder.isBuilding || !currentGame.isExternalNXConnected) ? Color.secondary.opacity(0.35) : IOSWidgetTheme.cyan.opacity(0.85))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(onDeviceBuilder.isBuilding || !currentGame.isExternalNXConnected)

                    Button {
                        activeFilePicker = .relocateExternalNX
                    } label: {
                        Label("Relocate…", systemImage: "folder.badge.questionmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : Color.orange.opacity(0.82))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(onDeviceBuilder.isBuilding)

                    if !currentGame.isExternalNXConnected {
                        Button {
                            Task { await library.reload() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.white.opacity(0.16))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if currentGame.nxArchiveRelpath != nil {
                Button {
                    showMoveExternalPicker = true
                } label: {
                    Label("Move to External Storage…", systemImage: "externaldrive.fill.badge.plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : Color.blue.opacity(0.75))
                        )
                }
                .buttonStyle(.plain)
                .disabled(onDeviceBuilder.isBuilding)
            }

            if currentGame.nxArchiveRelpath != nil {
                HStack(spacing: 8) {
                    Button {
                        nxSwitchSummary = nil
                        nxSwitchError = nil
                        Task {
                            do {
                                _ = try await onDeviceBuilder.verifyVirtualCart(for: currentGame)
                                nxSwitchSummary = onDeviceBuilder.lastSummary
                            } catch {
                                nxSwitchError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Verify Cart", systemImage: "checkmark.shield.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : Color.teal.opacity(0.78))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(onDeviceBuilder.isBuilding)

                    Button {
                        activeFilePicker = .appendUpdate
                    } label: {
                        Label("Add Update…", systemImage: "arrow.up.circle.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : IOSWidgetTheme.cyan.opacity(0.75))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(onDeviceBuilder.isBuilding)

                    Button {
                        activeFilePicker = .appendDLC
                    } label: {
                        Label("Add DLC…", systemImage: "plus.app.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : IOSWidgetTheme.violet.opacity(0.78))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(onDeviceBuilder.isBuilding)
                }
                Button {
                    nxSwitchSummary = nil
                    nxSwitchError = nil
                    Task {
                        do {
                            let url = try await onDeviceBuilder.exportPlayableVirtualCart(
                                for: currentGame,
                                library: library
                            )
                            nxSwitchSummary = onDeviceBuilder.lastSummary
                            exportedNXURL = url
                            showExportShareSheet = true
                        } catch {
                            nxSwitchError = error.localizedDescription
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isSwitchingThisGame {
                            ProgressView()
                                .tint(.white)
                                .controlSize(.small)
                            Text("Working...")
                        } else {
                            Image(systemName: "square.and.arrow.up.on.square.fill")
                            Text("Export Playable Virtual Cart (.nx)")
                        }
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(onDeviceBuilder.isBuilding ? Color.secondary.opacity(0.35) : Color.green.opacity(0.75))
                    )
                }
                .buttonStyle(.plain)
                .disabled(onDeviceBuilder.isBuilding)
            }

            if isSwitchingThisGame {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(onDeviceBuilder.stageText.isEmpty ? "Updating .nx Virtual Cart..." : onDeviceBuilder.stageText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        Text("\(Int((onDeviceBuilder.progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                    ProgressView(value: onDeviceBuilder.progress)
                        .tint(IOSWidgetTheme.cyan)
                }
            }

            if let summary = nxSwitchSummary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
            if let err = nxSwitchError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(IOSWidgetTheme.coral)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
    }

    private func programPickerLabel(_ prog: NXProgramInspection) -> String {
        let edition = prog.isSwitch2 ? "Switch 2" : "Switch 1"
        return "Program \(prog.programIndex) · \(edition) (\(prog.titleID.suffix(4).uppercased()))"
    }

    private func nxVersionPickerLabel(_ ver: NXVersionSummary) -> String {
        let disp = CartridgeLibrary.formattedVersion(ver.displayVersion, fallback: ver.version)
        let kind = ver.snapshotType.lowercased() == "base" ? "Base" : "Update"
        let sizeStr = ByteCountFormatter.string(fromByteCount: ver.logicalSize, countStyle: .file)
        return "\(disp) · \(kind) · \(sizeStr)"
    }

    private var cartStorageView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsNXVirtualInfo {
                nxVirtualCartridgeCard
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("iCloud Save Sync", systemImage: iCloudConnected ? "icloud.fill" : "icloud.slash")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(iCloudConflict ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                    Spacer()
                    Button {
                        refreshICloudStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                    .buttonStyle(.plain)
                }

                Text(iCloudSyncStatus)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iCloudConflict ? IOSWidgetTheme.coral : .primary)

                if let detail = iCloudSyncDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    if !iCloudConnected {
                        Button {
                            showNX18FolderPicker = true
                        } label: {
                            Label("Choose NX 18 Folder…", systemImage: "folder.badge.plus")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(IOSWidgetTheme.cyan)
                    }

                    if currentGame.installKind == .cartridge {
                        Button {
                            dismiss()
                            library.launchGame(currentGame, skipGate: false, program: Int(selectedProgramIndex))
                        } label: {
                            Label(
                                iCloudConflict ? "Open Gate to Choose Save" : "Open Gate (Cloud Options)",
                                systemImage: iCloudConflict ? "exclamationmark.triangle.fill" : "slider.horizontal.3"
                            )
                            .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .tint(iCloudConflict ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                        .beamControllerFocus(padActive && tab == .cart && focusedRowIdx == 0, cornerRadius: 8)
                    }
                }

                if currentGame.installKind == .cartridge, currentGame.directoryURL != nil {
                    Divider()
                    HStack(spacing: 10) {
                        Button {
                            syncSaveWithMac()
                        } label: {
                            HStack(spacing: 6) {
                                if isSyncingSaveWithMac {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(IOSWidgetTheme.cyan)
                                } else {
                                    Image(systemName: "arrow.left.arrow.right.circle.fill")
                                }
                                Text(isSyncingSaveWithMac ? "Syncing with Mac…" : "Sync Save with Mac")
                                    .font(.caption.weight(.bold))
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(IOSWidgetTheme.cyan)
                        .disabled(isSyncingSaveWithMac || !beamLink.isPaired)

                        if !beamLink.isPaired {
                            Text("Pair Mac in Settings")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let macSaveSyncStatus {
                        Text(macSaveSyncStatus)
                            .font(.caption2)
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                    if let macSaveSyncError {
                        Text(macSaveSyncError)
                            .font(.caption2)
                            .foregroundStyle(IOSWidgetTheme.coral)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
            .beamControllerFocus(padActive && tab == .cart && focusedRowIdx == 1, cornerRadius: 14)

            if currentGame.installKind == .cartridge, let gameDir = currentGame.directoryURL {
                let psoURL = gameDir.appending(path: "pso_user.tsv")
                VStack(alignment: .leading, spacing: 8) {
                    Label("PSO Seed Sharing (.tsv)", systemImage: "sparkles.rectangle.stack.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.orange)
                    Text("Import or export pure-descriptor Metal pipeline seeds to reduce first-time shader stutter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        if psoExportReady || FileManager.default.fileExists(atPath: psoURL.path) {
                            ShareLink(item: psoURL) {
                                Label("Export PSO Seed (.tsv)", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                        } else if currentGame.nxArchiveRelpath != nil {
                            Button {
                                extractPSOSeedFromCart()
                            } label: {
                                Label("Extract PSO Seed (.tsv)", systemImage: "tray.and.arrow.down")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                        }

                        Button {
                            activeFilePicker = .psoSeed
                        } label: {
                            Label("Import PSO Seed (.tsv)", systemImage: "square.and.arrow.down")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }

                    if let psoSeedStatus {
                        Text(psoSeedStatus)
                            .font(.caption2)
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                    if let psoSeedError {
                        Text(psoSeedError)
                            .font(.caption2)
                            .foregroundStyle(IOSWidgetTheme.coral)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Storage Breakdown (\(currentGame.formattedSize))")
                    .font(.subheadline.weight(.bold))
                storageRow("Cartridge Code", bytes: currentGame.storage.cartridgeCodeBytes, color: IOSWidgetTheme.cyan)
                storageRow("RomFS & DLC", bytes: currentGame.storage.romfsBytes, color: IOSWidgetTheme.violet)
                storageRow("Shaders & PSO", bytes: currentGame.storage.shadersBytes, color: .orange)
                storageRow("Saves", bytes: currentGame.storage.savesBytes, color: .green)
                storageRow("Captures", bytes: currentGame.storage.capturesBytes, color: IOSWidgetTheme.coral)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))

            if currentGame.installKind == .cartridge {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Button("Clear Shader Cache") {
                            library.clearShaderCache(for: currentGame)
                        }
                        .buttonStyle(.bordered)

                        Button("Remove Game", role: .destructive) {
                            showDeleteConfirm = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(IOSWidgetTheme.switchRed)
                        .beamControllerFocus(padActive && tab == .cart && focusedRowIdx == 2, cornerRadius: 8)
                    }

                    Button {
                        diagExportError = nil
                        let target = currentGame
                        Task {
                            do {
                                let url = try await Task.detached(priority: .userInitiated) {
                                    try BeamDiagnosticsExporter.exportBundle(for: target)
                                }.value
                                diagExportURL = url
                                showDiagShareSheet = true
                            } catch {
                                diagExportError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Export Diagnostic Bundle (.zip)", systemImage: "ladybug.fill")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(IOSWidgetTheme.cyan)

                    if let diagExportError {
                        Text(diagExportError)
                            .font(.caption2)
                            .foregroundStyle(IOSWidgetTheme.coral)
                    }
                }
            }
        }
    }

    private func storageRow(_ label: String, bytes: Int64, color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).font(.caption)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Data Loaders

    private func cheatFlagTitleIDs() -> [String] {
        var ids: [String] = [currentGame.titleID.uppercased()]
        if let dir = currentGame.directoryURL {
            let profileURL = dir.appending(path: "dm/profile.json")
            if let data = try? Data(contentsOf: profileURL),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let pidNum = obj["program_id"] as? NSNumber {
                    let hex = String(format: "%016llX", pidNum.uint64Value)
                    if !ids.contains(hex) { ids.append(hex) }
                } else if let pidStr = obj["program_id"] as? String {
                    let upper = pidStr.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if upper.count == 16, upper.allSatisfy(\.isHexDigit), !ids.contains(upper) {
                        ids.append(upper)
                    }
                }
            }
        }
        return ids
    }

    private func loadCheatsMasterEnabled() -> Bool {
        // Migrate away legacy broken DM_CHEATS_ON=0/1 keys if present.
        let ud = UserDefaults.standard
        for key in ["launcher.\(game.titleID).DM_CHEATS_ON", "launcher.DM_CHEATS_ON"] {
            if let v = ud.string(forKey: key), v == "0" || v == "1" {
                ud.removeObject(forKey: key)
            }
        }
        guard let dir = currentGame.directoryURL else { return true }
        let cheatsDir = dir.appending(path: "cheats", directoryHint: .isDirectory)
        let fm = FileManager.default
        for tid in cheatFlagTitleIDs() {
            let flag = cheatsDir.appending(path: ".cheats-off-\(tid)")
            if fm.fileExists(atPath: flag.path) {
                return false
            }
        }
        return true
    }

    private func setCheatsMasterEnabled(_ enabled: Bool) {
        let ud = UserDefaults.standard
        for key in ["launcher.\(game.titleID).DM_CHEATS_ON", "launcher.DM_CHEATS_ON"] {
            if let v = ud.string(forKey: key), v == "0" || v == "1" {
                ud.removeObject(forKey: key)
            }
        }
        guard let dir = currentGame.directoryURL else { return }
        let cheatsDir = dir.appending(path: "cheats", directoryHint: .isDirectory)
        let fm = FileManager.default
        try? fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        for tid in cheatFlagTitleIDs() {
            let flag = cheatsDir.appending(path: ".cheats-off-\(tid)")
            if enabled {
                try? fm.removeItem(at: flag)
            } else {
                try? Data().write(to: flag, options: .atomic)
            }
        }
    }

    private func loadCheats() {
        guard let dir = game.directoryURL else { return }
        let cheatsDir = dir.appending(path: "cheats", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cheatsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }

        let enabledSet = loadEnabledCheatNames(in: cheatsDir)
        var found: [CheatEntry] = []
        for f in files where f.pathExtension.lowercased() == "txt" && f.lastPathComponent.lowercased() != "readme.txt" {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("[") && line.hasSuffix("]") && line.count > 2 {
                    let name = String(line.dropFirst().dropLast())
                    found.append(CheatEntry(fileURL: f, name: name, enabled: enabledSet.contains(name)))
                }
            }
        }
        cheats = found
    }

    private func enabledCheatsURL(in cheatsDir: URL) -> URL {
        let stem = currentGame.buildID.isEmpty ? currentGame.titleID : String(currentGame.buildID.prefix(16))
        return cheatsDir.appending(path: "\(stem).enabled")
    }

    private func loadEnabledCheatNames(in cheatsDir: URL) -> Set<String> {
        guard let text = try? String(contentsOf: enabledCheatsURL(in: cheatsDir), encoding: .utf8) else { return [] }
        return Set(text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    private func persistEnabledCheats() {
        guard let dir = game.directoryURL else { return }
        let cheatsDir = dir.appending(path: "cheats", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        let enabledLines = cheats.filter(\.enabled).map(\.name).joined(separator: "\n")
        try? enabledLines.write(to: enabledCheatsURL(in: cheatsDir), atomically: true, encoding: .utf8)
    }

    private func importCheats(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let dir = game.directoryURL else { return }
        let cheatsDir = dir.appending(path: "cheats", directoryHint: .isDirectory)
        let fm = FileManager.default
        try? fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        for src in urls {
            let acc = src.startAccessingSecurityScopedResource()
            defer { if acc { src.stopAccessingSecurityScopedResource() } }
            let dst = cheatsDir.appending(path: src.lastPathComponent)
            try? fm.removeItem(at: dst)
            try? fm.copyItem(at: src, to: dst)
        }
        loadCheats()
    }

    private func refreshPSOExportAvailability() {
        guard let dir = currentGame.directoryURL else {
            psoExportReady = false
            return
        }
        psoExportReady = FileManager.default.fileExists(atPath: dir.appending(path: "pso_user.tsv").path)
    }

    private func importPSOSeed(_ result: Result<[URL], Error>) {
        psoSeedStatus = nil
        psoSeedError = nil
        guard let gameDir = currentGame.directoryURL else { return }
        switch result {
        case .failure(let err):
            psoSeedError = err.localizedDescription
        case .success(let urls):
            guard let picked = urls.first else { return }
            Task {
                let res = await Task.detached(priority: .userInitiated) {
                    BeamPSOCloudSync.mergeIncomingSeed(at: picked, intoGameDir: gameDir)
                }.value
                switch res {
                case .success(let count):
                    psoExportReady = count > 0
                    psoSeedStatus = "Merged PSO seed — \(count) descriptor row(s) saved to pso_user.tsv."
                case .failure(let err):
                    psoSeedError = err.localizedDescription
                }
            }
        }
    }

    private func extractPSOSeedFromCart() {
        psoSeedStatus = nil
        psoSeedError = nil
        guard let gameDir = currentGame.directoryURL,
              let rel = currentGame.nxArchiveRelpath, !rel.isEmpty else { return }
        let outURL = gameDir.appending(path: "pso_user.tsv")
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                let access = ExternalNXCartBookmark.load(in: gameDir)?.resolveAccess(in: gameDir)
                defer { access?.stop() }
                let nxURL = access?.url ?? CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDir)
                return BeamPSOCloudSync.extractSeed(fromNX: nxURL, to: outURL)
            }.value
            switch result {
            case .success(let count):
                if count > 0 {
                    psoExportReady = true
                    psoSeedStatus = "Extracted \(count) PSO seed row(s) from cartridge."
                } else {
                    psoSeedStatus = "No pre-bundled PSO seed found in this cartridge."
                }
            case .failure(let err):
                psoSeedError = err.localizedDescription
            }
        }
    }

    private func syncSaveWithMac() {
        guard let gameDir = currentGame.directoryURL else { return }
        isSyncingSaveWithMac = true
        macSaveSyncStatus = nil
        macSaveSyncError = nil
        let tid = currentGame.titleID
        Task {
            defer { isSyncingSaveWithMac = false }
            do {
                let outcome = try await ConsoleSaveSyncManager.syncSave(
                    titleID: tid,
                    gameDir: gameDir,
                    client: beamLink,
                    mode: .smart
                )
                macSaveSyncStatus = outcome.message
                await library.reload()
            } catch {
                macSaveSyncError = error.localizedDescription
            }
        }
    }

    private func inspectProgramsIfNeeded() {
        guard currentGame.programs.isEmpty,
              let gameDir = currentGame.directoryURL,
              let rel = currentGame.nxArchiveRelpath, !rel.isEmpty else {
            return
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> NXArchiveInspection? in
                let access = ExternalNXCartBookmark.load(in: gameDir)?.resolveAccess(in: gameDir)
                defer { access?.stop() }
                let nxURL = access?.url ?? CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDir)
                return try? OnDeviceBuilder.inspectNXArchiveSync(at: nxURL)
            }.value
            if let info = result {
                discoveredPrograms = info.programs
                discoveredHasSwitch2Edition = info.hasSwitch2Edition
                if let first = info.programs.first {
                    selectedProgramIndex = first.programIndex
                }
            }
        }
    }

    private func loadDocs() {
        guard let dir = game.directoryURL else { return }
        let fm = FileManager.default
        var results: [URL] = []
        for sub in ["Companion", "dm/html"] {
            let folder = dir.appending(path: sub)
            if let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                results.append(contentsOf: files)
            }
        }
        docFiles = results.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func refreshICloudStatus() {
        var nxStale = ObjCBool(false)
        var ownStale = ObjCBool(false)
        let nxPath = dm_nx18_cloud_shared() ? dm_nx18_folder_path(&nxStale) : nil
        let ownPath = nxPath == nil ? dm_cloud_saves_path(&ownStale) : nil
        let activeFolder = nxPath ?? ownPath

        guard let folder = activeFolder, !folder.isEmpty else {
            iCloudConnected = false
            iCloudConflict = false
            if nxStale.boolValue || ownStale.boolValue {
                iCloudSyncStatus = "iCloud folder bookmark needs reconnection after re-signing."
                iCloudSyncDetail = "Choose your NX 18 folder again below or in Settings."
            } else {
                iCloudSyncStatus = "Cloud saves are off for Beam on this device."
                iCloudSyncDetail = "Connect your NX 18 folder in iCloud Drive to sync saves with your Mac and other devices."
            }
            return
        }

        let folderName = (folder as NSString).lastPathComponent
        iCloudConnected = true
        iCloudConflict = false
        iCloudSyncStatus = "Checking \(folderName)…"
        iCloudSyncDetail = nil

        guard let gameDir = currentGame.directoryURL else {
            iCloudSyncStatus = "Connected to \(folderName) (NX 18 folder)."
            iCloudSyncDetail = "Saves sync automatically via \(folderName)/\(currentGame.titleID)/save.dmsync."
            return
        }

        let saveDir = gameDir.appending(path: "save", directoryHint: .isDirectory).path
        let titleID = currentGame.titleID
        Task {
            let reportLine = await Task.detached(priority: .userInitiated) { () -> String? in
                var buf = [CChar](repeating: 0, count: 1024)
                let rc = saveDir.withCString { sp in
                    titleID.withCString { tp in
                        folder.withCString { fp in
                            save_sync_report(sp, tp, fp, 3000, &buf, buf.count)
                        }
                    }
                }
                guard rc == 0 else { return nil }
                return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }.value

            guard let line = reportLine else {
                iCloudSyncStatus = "Connected to \(folderName)."
                iCloudSyncDetail = "Saves sync automatically at launch and background."
                return
            }

            var fields: [String: String] = [:]
            for tok in line.split(separator: " ") {
                let parts = tok.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            let cloud = Int(fields["cloud"] ?? "0") ?? 0
            let conflict = fields["conflict"] == "1"
            let localHash = fields["local"] ?? "-"
            let cloudHash = fields["chash"] ?? "-"
            let localFiles = Int(fields["files"] ?? "0") ?? 0
            let cloudFiles = Int(fields["cfiles"] ?? "0") ?? 0
            let localSaved = Int64(fields["saved"] ?? "0") ?? 0
            let cloudSaved = Int64(fields["csaved"] ?? "0") ?? 0
            let cdevice = fields["cdevice"] ?? "-"

            func formatTimestamp(_ secs: Int64) -> String {
                guard secs > 0 else { return "unknown date" }
                let df = DateFormatter()
                df.dateStyle = .medium
                df.timeStyle = .short
                return df.string(from: Date(timeIntervalSince1970: TimeInterval(secs)))
            }

            iCloudConflict = conflict
            if cloud < 0 {
                iCloudSyncStatus = "iCloud save in \(folderName) is still downloading or unreachable."
                iCloudSyncDetail = "Existing saves are protected; launch again once iCloud finishes syncing."
            } else if conflict {
                iCloudSyncStatus = "Both this device and \(cdevice) changed their save."
                iCloudSyncDetail = "This device: \(formatTimestamp(localSaved)) · Cloud (\(cdevice)): \(formatTimestamp(cloudSaved)). Tap Open Gate to choose which to keep."
            } else if cloud == 1 && localHash != "-" && localHash == cloudHash {
                iCloudSyncStatus = "In sync with iCloud (\(folderName))."
                iCloudSyncDetail = "\(cloudFiles) file(s) · last saved \(formatTimestamp(cloudSaved)) (\(cdevice))."
            } else if cloud == 1 && cloudFiles > 0 {
                iCloudSyncStatus = "Cloud save ready in \(folderName) (from \(cdevice))."
                iCloudSyncDetail = "Saved \(formatTimestamp(cloudSaved)) (\(cloudFiles) file(s)). Syncs automatically on next launch."
            } else if localFiles > 0 {
                iCloudSyncStatus = "No cloud save in \(folderName) yet."
                iCloudSyncDetail = "This device's save (\(localFiles) file(s), \(formatTimestamp(localSaved))) will upload automatically on next launch."
            } else {
                iCloudSyncStatus = "Connected to \(folderName) — ready for cloud saves."
                iCloudSyncDetail = "No save data on this device or in iCloud yet."
            }
        }
    }

    private var hasChildModalOpen: Bool {
        showDeleteConfirm || activeFilePicker != nil || showNX18FolderPicker
            || showExportShareSheet || showMoveExternalPicker
            || showAddModFolderPicker || showDiagShareSheet
    }

    private func handlePad(_ action: BeamPadAction) {
        if hasChildModalOpen {
            if action == .cancel {
                if showDeleteConfirm { showDeleteConfirm = false }
                else if activeFilePicker != nil { activeFilePicker = nil }
                else if showNX18FolderPicker { showNX18FolderPicker = false }
                else if showMoveExternalPicker { showMoveExternalPicker = false }
                else if showAddModFolderPicker { showAddModFolderPicker = false }
                else if showExportShareSheet { showExportShareSheet = false }
                else if showDiagShareSheet { showDiagShareSheet = false }
            }
            return
        }
        let tabs = GameSheetTab.allCases
        switch action {
        case .cancel:
            if tab == .docs && selectedDocPreview != nil {
                selectedDocPreview = nil
                selectedDocName = nil
            } else {
                dismiss()
            }
        case .shoulderLeft:
            let cur = tabs.firstIndex(of: tab) ?? 0
            tab = tabs[(cur - 1 + tabs.count) % tabs.count]
            focusedRowIdx = 0
        case .shoulderRight:
            let cur = tabs.firstIndex(of: tab) ?? 0
            tab = tabs[(cur + 1) % tabs.count]
            focusedRowIdx = 0
        case .left:
            if tab == .cart && effectivePrograms.count > 1 {
                let progs = effectivePrograms.map(\.programIndex)
                if let cur = progs.firstIndex(of: selectedProgramIndex) {
                    selectedProgramIndex = progs[(cur - 1 + progs.count) % progs.count]
                }
            } else {
                let cur = tabs.firstIndex(of: tab) ?? 0
                tab = tabs[(cur - 1 + tabs.count) % tabs.count]
                focusedRowIdx = 0
            }
        case .right:
            if tab == .cart && effectivePrograms.count > 1 {
                let progs = effectivePrograms.map(\.programIndex)
                if let cur = progs.firstIndex(of: selectedProgramIndex) {
                    selectedProgramIndex = progs[(cur + 1) % progs.count]
                }
            } else {
                let cur = tabs.firstIndex(of: tab) ?? 0
                tab = tabs[(cur + 1) % tabs.count]
                focusedRowIdx = 0
            }
        case .up:
            padActive = true
            focusedRowIdx = max(0, focusedRowIdx - 1)
        case .down:
            padActive = true
            let maxIdx: Int
            switch tab {
            case .cheats: maxIdx = cheats.count + modLayers.count
            case .docs: maxIdx = max(0, docFiles.count - 1)
            case .cart: maxIdx = 2
            }
            focusedRowIdx = min(maxIdx, focusedRowIdx + 1)
        case .confirm:
            switch tab {
            case .cheats:
                if focusedRowIdx == 0 {
                    cheatsMasterEnabled.toggle()
                } else if focusedRowIdx <= cheats.count {
                    let i = focusedRowIdx - 1
                    cheats[i].enabled.toggle()
                    persistEnabledCheats()
                } else {
                    let j = focusedRowIdx - 1 - cheats.count
                    if modLayers.indices.contains(j), let dir = currentGame.directoryURL {
                        GameModManager.setEnabled(!modLayers[j].enabled, modID: modLayers[j].id, in: dir)
                        loadMods()
                    }
                }
            case .docs:
                if docFiles.indices.contains(focusedRowIdx) {
                    let url = docFiles[focusedRowIdx]
                    selectedDocName = url.lastPathComponent
                    selectedDocPreview = (try? String(contentsOf: url, encoding: .utf8)) ?? "Binary document (\(url.lastPathComponent))"
                }
            case .cart:
                if focusedRowIdx == 0 {
                    dismiss()
                    library.launchGame(currentGame, skipGate: true, program: Int(selectedProgramIndex))
                } else if focusedRowIdx == 1 {
                    showNX18FolderPicker = true
                } else if focusedRowIdx == 2 {
                    showDeleteConfirm = true
                }
            }
        case .menu, .actionY:
            dismiss()
            library.launchGame(currentGame, skipGate: true, program: Int(selectedProgramIndex))
        default:
            break
        }
    }
}
