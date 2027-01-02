// Virtual Cart (.nx) inspector and Switch package -> .nx packer studio on a game's Library page.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VirtualCartSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let gameID: UUID
    @Binding var selectedVersion: String?
    let onOpenDevicesTab: () -> Void

    @State private var showRepackDisclosure = false

    var body: some View {
        let manager = VirtualCartManager.shared
        if let game = library.games.first(where: { $0.id == gameID }) {
            let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game)
            VStack(alignment: .leading, spacing: 16) {
                if let nxURL {
                    VirtualCartInspectorCard(
                        game: game,
                        nxURL: nxURL,
                        inspection: manager.inspections[gameID],
                        inspectionError: manager.inspectionErrors[gameID],
                        job: manager.jobs[gameID],
                        selectedVersion: $selectedVersion,
                        onOpenDevicesTab: onOpenDevicesTab
                    )
                    GroupBox {
                        DisclosureGroup("Repack or Create a New Virtual Cart (.nx)", isExpanded: $showRepackDisclosure) {
                            VirtualCartPackerCard(
                                game: game,
                                embeddedInDisclosure: true,
                                scan: manager.scans[gameID],
                                scanError: manager.scanErrors[gameID],
                                job: manager.jobs[gameID]
                            )
                            .padding(.top, 10)
                        }
                        .padding(6)
                    }
                } else {
                    VirtualCartPackerCard(
                        game: game,
                        embeddedInDisclosure: false,
                        scan: manager.scans[gameID],
                        scanError: manager.scanErrors[gameID],
                        job: manager.jobs[gameID]
                    )
                }
                MacVirtualCartDesignCard(game: game)
                MacCartEnhancementsPanel(titleID: game.identity?.titleId)
            }
            .task(id: VirtualCartTaskKey(gameID: gameID, sourcePath: game.source.path, kind: game.identity?.kind)) {
                if nxURL != nil {
                    _ = await manager.inspect(game: game, checkout: settings.checkout, verifyIntegrity: false)
                    _ = await manager.refreshReclaimableBuildBytes(gameID: gameID, library: library)
                } else if game.canConvertToVirtualCart {
                    _ = await manager.scanSourcePackages(game: game, settings: settings)
                    _ = await manager.refreshReclaimableBuildBytes(gameID: gameID, library: library)
                }
            }
        }
    }

    private struct VirtualCartTaskKey: Equatable {
        let gameID: UUID
        let sourcePath: String
        let kind: String?
    }
}

private struct VirtualCartInspectorCard: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let game: LibraryGame
    let nxURL: URL
    let inspection: NXCartInspection?
    let inspectionError: String?
    let job: VirtualCartJobState?
    @Binding var selectedVersion: String?
    let onOpenDevicesTab: () -> Void

    @State private var mountMode: VirtualCartMountMode = .virtual
    @State private var showEnrichOptions = false
    @State private var pendingEnrichUpdates: [URL] = []
    @State private var pendingEnrichDLCs: [URL] = []
    @State private var pickingEnrichUpdates = false
    @State private var pickingEnrichDLCs = false
    @State private var pickingUpgradeDrop = false
    @State private var isUpgradeDropTargeted = false
    @State private var stagedUpgradeItems: [StagedUpgradePackage] = []
    @State private var showUpgradeConfirm = false
    @State private var pickingPSOImport = false
    @State private var psoBusy = false
    @State private var psoStatusMessage: String?
    @State private var psoStatusIsError = false

    private struct StagedUpgradePackage: Identifiable, Hashable {
        let id = UUID()
        let url: URL
        var isDLC: Bool
    }

    var body: some View {
        let manager = VirtualCartManager.shared
        let primaryApp = inspection?.primaryApp(matching: game.identity?.titleId)
        let verifying = job == .verifying
        let isBusy = job?.isActive == true
        let isPlayingThis = library.playing == game.id
        let hasMacApp = library.macApp(game.id) != nil
        let currentChain = VirtualCartManager.currentDMSHChain(checkout: settings.checkout)
        let payload = inspection?.playablePayload
        let isPlayableReady = payload?.isCurrent(for: currentChain) == true
        let isStale = payload != nil && !isPlayableReady
        let hasKeys = settings.keys.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let chosenVersion = selectedVersion ?? payload?.defaultVersion ?? game.identity?.packs
        let reclaimableBytes = manager.reclaimableBuildBytes[game.id] ?? 0
        let lastCleanedBytes = manager.lastCleanedBuildBytes[game.id] ?? 0
        let isCleaning = manager.cleaningBuildFiles.contains(game.id)

        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill((isStale ? NX18Palette.coral : NX18Palette.cyan).opacity(0.16))
                            Image(systemName: isPlayableReady ? "opticaldiscdrive.fill" : "opticaldiscdrive")
                                .font(.title2)
                                .foregroundStyle(isStale ? NX18Palette.coral : NX18Palette.cyan)
                        }
                        .frame(width: 44, height: 44)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text("NX Virtual Cart")
                                    .font(.headline)
                                if let inspection {
                                    Text("NXFormat \(inspection.formatVersion) · Gen \(inspection.generation)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if inspection?.hasSwitch2Edition == true {
                                    Text("Switch 2 Edition")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(NX18Palette.coral)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(NX18Palette.coral.opacity(0.16), in: Capsule())
                                }
                            }
                            Text(nxURL.lastPathComponent)
                                .font(.callout.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }

                        Spacer()

                        if let inspection {
                            playableStatusBadge(
                                inspection: inspection,
                                payload: payload,
                                isPlayableReady: isPlayableReady,
                                isStale: isStale
                            )
                        }
                    }

                    if let payload {
                        VirtualCartComponentsStrip(payload: payload, currentChain: currentChain)
                    }

                    if let inspection {
                        VirtualCartMetricsStrip(inspection: inspection)
                        if let vcPrograms = inspection.programs, vcPrograms.count > 1 {
                            HStack(spacing: 10) {
                                Label("Program", systemImage: "square.stack.3d.up")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Picker("Program", selection: Binding(
                                    get: { game.selectedProgramIndex ?? Int(vcPrograms[0].programIndex) },
                                    set: { library.setSelectedProgramIndex($0, for: game.id) }
                                )) {
                                    ForEach(vcPrograms) { prog in
                                        let kind = prog.isSwitch2 ? "Switch 2" : "Switch"
                                        Text("Program \(prog.programIndex) · \(kind) (\(prog.titleId.uppercased()))")
                                            .tag(Int(prog.programIndex))
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .controlSize(.small)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    } else if let inspectionError {
                        Label(inspectionError, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(NX18Palette.coral)
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Reading Virtual Cart catalog…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let progress = job?.activeProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            NX18Bar(value: progress.fraction)
                            HStack {
                                Text("\(progress.step) · \(Int((progress.fraction * 100).rounded()))%")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Cancel", role: .cancel) { manager.cancelJob(gameID: game.id) }
                                    .controlSize(.small)
                            }
                        }
                    } else if case .failed(let msg) = job {
                        Label(msg, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(NX18Palette.coral)
                            .textSelection(.enabled)
                    } else if case .completed(let res, let switched) = job {
                        VirtualCartPackBanner(result: res, switchedSource: switched, gameID: game.id)
                    } else if case .loadedMac(let appURL) = job {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(NX18Palette.cyan)
                            Text("Loaded on this Mac — \(appURL.lastPathComponent)")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Show App") { NSWorkspace.shared.activateFileViewerSelecting([appURL]) }
                                .controlSize(.small)
                            if hasMacApp {
                                Button("Play", systemImage: "play.fill") { library.play(game.id) }
                                    .buttonStyle(.glassProminent)
                                    .tint(NX18Palette.coral)
                                    .controlSize(.small)
                                    .disabled(library.playing != nil)
                            }
                        }
                        .padding(10)
                        .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.32), lineWidth: 1))
                    } else if case .enriched(let updatedURL) = job {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles").foregroundStyle(NX18Palette.cyan)
                            Text("Cart refreshed in place (Gen \(inspection?.generation ?? 0)) — \(updatedURL.lastPathComponent)")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Dismiss") { manager.clearCompletedState(gameID: game.id) }
                                .controlSize(.small)
                        }
                        .padding(10)
                        .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.32), lineWidth: 1))
                    }

                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button(verifying ? "Verifying…" : "Verify Integrity", systemImage: "checkmark.shield") {
                                Task {
                                    _ = await manager.inspect(game: game, checkout: settings.checkout, verifyIntegrity: true, force: true)
                                }
                            }
                            .buttonStyle(.glass)
                            .disabled(isBusy)

                            Button("Refresh / Enrich Cart", systemImage: "sparkles") {
                                pendingEnrichUpdates = []
                                pendingEnrichDLCs = []
                                manager.refreshOrRebuildCart(gameID: game.id, library: library)
                            }
                            .buttonStyle(.glass)
                            .disabled(isBusy || isPlayingThis)
                            .help(isPlayingThis
                                  ? VirtualCartManager.activeGameplayErrorMessage
                                  : "Seal current Beam art, video, framing, logo, icon, manual, cheats, and iOS signature into this .nx (Gen + 1), or rebuild automatically if mods/shaders changed.")

                            Button("Show .nx in Finder", systemImage: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([nxURL])
                            }
                            .buttonStyle(.glass)

                            Spacer()

                            Button("Send to Beam for iOS", systemImage: "iphone.and.arrow.forward") {
                                onOpenDevicesTab()
                            }
                            .buttonStyle(.glassProminent)
                        }
                    }

                    if reclaimableBytes > 0 && !isBusy {
                        let sizeLabel = ByteCountFormatter.string(fromByteCount: reclaimableBytes, countStyle: .file)
                        HStack(spacing: 10) {
                            Image(systemName: "trash")
                                .foregroundStyle(NX18Palette.coral)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Old build files can be cleaned (\(sizeLabel))")
                                    .font(.callout.weight(.semibold))
                                Text("Removes unneeded build caches and staging folders. Keeps your .nx cart, Mac app, source packages, art, profiles, logs, and saves.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(isCleaning ? "Cleaning…" : "Clean Old Build Files (\(sizeLabel))", systemImage: "trash") {
                                Task {
                                    _ = await manager.cleanOldBuildFiles(gameID: game.id, library: library)
                                }
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(isCleaning)
                        }
                        .padding(10)
                        .background(NX18Palette.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.coral.opacity(0.26), lineWidth: 1))
                    } else if lastCleanedBytes > 0 && reclaimableBytes == 0 {
                        let freedLabel = ByteCountFormatter.string(fromByteCount: lastCleanedBytes, countStyle: .file)
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(NX18Palette.cyan)
                            Text("Cleaned \(freedLabel) of old build files.")
                                .font(.callout.weight(.medium))
                            Spacer()
                            Button("Dismiss") {
                                manager.clearLastCleanedNotice(gameID: game.id)
                            }
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.32), lineWidth: 1))
                    }

                    let tidForPSO = (game.identity?.titleId ?? primaryApp?.titleId ?? "").uppercased()
                    let localPSO = tidForPSO.isEmpty ? nil : VirtualCartManager.localPSOSeedURL(for: tidForPSO)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("PSO Seed")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if let localPSO {
                                Button("Embed Local PSO Seed", systemImage: "tray.and.arrow.down.fill") {
                                    runEmbedPSO(localPSO)
                                }
                                .controlSize(.small)
                                .disabled(isBusy || psoBusy || isPlayingThis)
                            }
                            Button("Import PSO Seed (.tsv)…", systemImage: "square.and.arrow.down") {
                                pickingPSOImport = true
                            }
                            .controlSize(.small)
                            .disabled(isBusy || psoBusy || isPlayingThis)
                            Button("Export PSO Seed (.tsv)…", systemImage: "square.and.arrow.up") {
                                runExportPSO(titleID: tidForPSO)
                            }
                            .controlSize(.small)
                            .disabled(isBusy || psoBusy)
                            if psoBusy {
                                ProgressView().controlSize(.small)
                            }
                            Spacer()
                        }
                        if let psoStatusMessage {
                            Text(psoStatusMessage)
                                .font(.caption)
                                .foregroundStyle(psoStatusIsError ? NX18Palette.coral : NX18Palette.cyan)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 2)

                    DisclosureGroup("Add Update or DLC to This Cart (Gen + 1)", isExpanded: $showEnrichOptions) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Drop or choose new Update or DLC .nsp / .xci / .nsz / .xcz files to append directly into this sealed .nx archive alongside your current Beam media, cheats, mods, and saves.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if !hasKeys {
                                Label("Adding Update or DLC NSP files needs prod.keys configured in Settings.", systemImage: "key.fill")
                                    .font(.caption)
                                    .foregroundStyle(NX18Palette.coral)
                            }

                            HStack(spacing: 8) {
                                Button("Add Update / DLC…", systemImage: "plus.circle.fill") { pickingUpgradeDrop = true }
                                    .buttonStyle(.glassProminent)
                                    .tint(NX18Palette.cyan)
                                    .controlSize(.small)
                                    .disabled(isBusy || isPlayingThis)
                                Button("Choose Update .nsp…", systemImage: "plus") { pickingEnrichUpdates = true }
                                    .controlSize(.small)
                                    .disabled(isBusy)
                                Button("Choose DLC .nsp…", systemImage: "plus.square.on.square") { pickingEnrichDLCs = true }
                                    .controlSize(.small)
                                    .disabled(isBusy)
                                Spacer()
                                Button("Enrich Cart Now", systemImage: "arrow.up.doc.on.clipboard") {
                                    let updates = pendingEnrichUpdates
                                    let dlcs = pendingEnrichDLCs
                                    manager.enrichCart(gameID: game.id, library: library, addUpdateURLs: updates, addDLCURLs: dlcs)
                                    pendingEnrichUpdates = []
                                    pendingEnrichDLCs = []
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                                .disabled(isBusy || isPlayingThis || ((pendingEnrichUpdates.isEmpty && pendingEnrichDLCs.isEmpty) ? false : !hasKeys))
                            }

                            if !pendingEnrichUpdates.isEmpty || !pendingEnrichDLCs.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(pendingEnrichUpdates, id: \.self) { u in
                                        HStack {
                                            Text("Update: \(u.lastPathComponent)").font(.caption.monospaced()).lineLimit(1)
                                            Spacer()
                                            Button { pendingEnrichUpdates.removeAll { $0 == u } } label: {
                                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    ForEach(pendingEnrichDLCs, id: \.self) { d in
                                        HStack {
                                            Text("DLC: \(d.lastPathComponent)").font(.caption.monospaced()).lineLimit(1)
                                            Spacer()
                                            Button { pendingEnrichDLCs.removeAll { $0 == d } } label: {
                                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.top, 8)
                    }
                    .font(.callout)
                }
                .padding(8)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NX18Palette.cyan, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(NX18Palette.cyan.opacity(0.08)))
                    .overlay {
                        if isUpgradeDropTargeted {
                            Label("Drop Update or DLC (.nsp / .xci) to Upgrade Cart", systemImage: "arrow.down.doc.fill")
                                .font(.headline)
                                .foregroundStyle(NX18Palette.cyan)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                    .opacity(isUpgradeDropTargeted ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .onDrop(of: [.fileURL], isTargeted: $isUpgradeDropTargeted) { providers in
                handleDroppedPackages(providers)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Image(systemName: "macbook")
                                    .foregroundStyle(NX18Palette.cyan)
                                Text("Load on This Mac")
                                    .font(.headline)
                                if isPlayableReady {
                                    Text("Instant Fast Path")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(NX18Palette.cyan)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
                                }
                            }
                            Text(mountMode.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Picker("Mount Mode", selection: $mountMode) {
                            ForEach(VirtualCartMountMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 230)
                        .disabled(isBusy)

                        Button(hasMacApp ? "Reload on Mac" : "Load on This Mac", systemImage: "laptopcomputer.and.arrow.down") {
                            manager.loadCartOnMac(
                                gameID: game.id,
                                library: library,
                                mountMode: mountMode,
                                version: chosenVersion
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                        .disabled(isBusy || isPlayingThis)
                    }
                }
                .padding(8)
            }
            .fileImporter(isPresented: $pickingEnrichUpdates, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
                if case .success(let urls) = r { pendingEnrichUpdates.append(contentsOf: urls) }
            }
            .fileImporter(isPresented: $pickingEnrichDLCs, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
                if case .success(let urls) = r { pendingEnrichDLCs.append(contentsOf: urls) }
            }
            .fileImporter(isPresented: $pickingUpgradeDrop, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
                if case .success(let urls) = r { stageUpgradePackages(urls) }
            }
            .fileImporter(isPresented: $pickingPSOImport, allowedContentTypes: [.tabSeparatedText, .plainText, .data], allowsMultipleSelection: false) { r in
                if case .success(let urls) = r, let url = urls.first {
                    runEmbedPSO(url)
                }
            }
            .sheet(isPresented: $showUpgradeConfirm) {
                upgradeConfirmSheet(hasKeys: hasKeys, isBusy: isBusy, isPlayingThis: isPlayingThis)
            }

            if let app = primaryApp, !app.versions.isEmpty {
                GroupBox("Bundled Snapshots (\(app.versions.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(app.versions.sorted { $0.version > $1.version }) { snap in
                            let tag = snap.versionTag
                            let isChosen = (selectedVersion ?? game.identity?.packs) == tag
                            Button {
                                selectedVersion = tag
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(NX18Palette.coral)
                                    Text(snap.isBase ? "Base" : "Update")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(snap.isBase ? NX18Palette.cyan : NX18Palette.coral)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((snap.isBase ? NX18Palette.cyan : NX18Palette.coral).opacity(0.15), in: Capsule())
                                    Text(snap.displayVersion)
                                        .font(.body.weight(.medium))
                                        .frame(minWidth: 72, alignment: .leading)
                                    Text(tag)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if !snap.buildId.isEmpty {
                                        Text("build \(snap.buildId.prefix(16).uppercased())")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(snap.logicalSize), countStyle: .file))
                                        .font(.callout.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if isChosen {
                                        Text("Selected")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(NX18Palette.coral)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isChosen ? .isSelected : [])
                        }
                    }
                    .padding(6)
                }
            }

            if let app = primaryApp, !app.dlcs.isEmpty {
                GroupBox("Bundled Add-On Content (\(app.dlcs.count) DLC)") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(app.dlcs.sorted { $0.index < $1.index }) { dlc in
                            HStack(spacing: 10) {
                                Text("#\(dlc.index)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(NX18Palette.cyan)
                                    .frame(minWidth: 34, alignment: .leading)
                                Text(dlc.addonTitleId.isEmpty ? "Add-On Content" : dlc.addonTitleId)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                Text("v\(dlc.version)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: dlc.logicalSize), countStyle: .file))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
    }

    private func handleDroppedPackages(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        let collected = LockedValue<[URL]>([])
        let group = DispatchGroup()
        for provider in matching {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let ns = item as? NSURL {
                    resolved = ns as URL
                } else {
                    resolved = nil
                }
                if let resolved, VirtualCartUpgradeClassifier.isUpgradePackage(resolved) {
                    collected.withValue { $0.append(resolved) }
                }
            }
        }
        group.notify(queue: .main) {
            let urls = collected.get()
            if !urls.isEmpty {
                stageUpgradePackages(urls)
            }
        }
        return true
    }

    private func stageUpgradePackages(_ urls: [URL]) {
        let classified = VirtualCartUpgradeClassifier.classify(urls)
        let items: [StagedUpgradePackage] =
            classified.updates.map { StagedUpgradePackage(url: $0, isDLC: false) }
            + classified.dlcs.map { StagedUpgradePackage(url: $0, isDLC: true) }
        guard !items.isEmpty else { return }
        stagedUpgradeItems = items
        showUpgradeConfirm = true
    }

    private func upgradeConfirmSheet(hasKeys: Bool, isBusy: Bool, isPlayingThis: Bool) -> some View {
        let manager = VirtualCartManager.shared
        let updateCount = stagedUpgradeItems.filter { !$0.isDLC }.count
        let dlcCount = stagedUpgradeItems.filter(\.isDLC).count
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "arrow.up.doc.on.clipboard")
                    .font(.title2)
                    .foregroundStyle(NX18Palette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Upgrade Virtual Cart (Gen + 1)")
                        .font(.headline)
                    Text("Appends \(updateCount) update(s) and \(dlcCount) DLC(s) into \(nxURL.lastPathComponent) as a sealed N18C cart. Custom art, video, cheats, mods, and saves are kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !hasKeys {
                Label("Adding Update or DLC NSP files needs prod.keys configured in Settings.", systemImage: "key.fill")
                    .font(.callout)
                    .foregroundStyle(NX18Palette.coral)
            }

            List {
                ForEach($stagedUpgradeItems) { $item in
                    HStack(spacing: 10) {
                        Image(systemName: item.isDLC ? "plus.square.on.square" : "arrow.up.circle.fill")
                            .foregroundStyle(item.isDLC ? NX18Palette.coral : NX18Palette.cyan)
                        Text(item.url.lastPathComponent)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Picker("Type", selection: $item.isDLC) {
                            Text("Update").tag(false)
                            Text("DLC").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 300)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    stagedUpgradeItems = []
                    showUpgradeConfirm = false
                }
                Button("Upgrade Cart Now") {
                    let updates = stagedUpgradeItems.filter { !$0.isDLC }.map(\.url)
                    let dlcs = stagedUpgradeItems.filter(\.isDLC).map(\.url)
                    stagedUpgradeItems = []
                    showUpgradeConfirm = false
                    showEnrichOptions = true
                    manager.enrichCart(gameID: game.id, library: library, addUpdateURLs: updates, addDLCURLs: dlcs)
                }
                .buttonStyle(.glassProminent)
                .tint(NX18Palette.cyan)
                .disabled(isBusy || isPlayingThis || !hasKeys || stagedUpgradeItems.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 520)
    }

    private func playableStatusBadge(
        inspection: NXCartInspection,
        payload: NXPlayableManifest?,
        isPlayableReady: Bool,
        isStale: Bool
    ) -> some View {
        let label: String
        let icon: String
        let tint: Color
        if isPlayableReady {
            label = inspection.verifiedIntegrity ? "Playable Cart · Ready · Verified" : "Playable Cart · Ready"
            icon = "checkmark.seal.fill"
            tint = NX18Palette.cyan
        } else if isStale {
            label = "Stale Shaders (Rebuild Recommended)"
            icon = "exclamationmark.triangle.fill"
            tint = NX18Palette.coral
        } else {
            label = "Data Cart (Shaders Generated on Load)"
            icon = "opticaldiscdrive"
            tint = .secondary
        }
        return Label(label, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tint == .secondary ? Color.primary.opacity(0.07) : tint.opacity(0.14), in: Capsule())
    }

    private func runEmbedPSO(_ psoURL: URL) {
        psoBusy = true
        psoStatusMessage = nil
        psoStatusIsError = false
        let checkout = settings.checkout
        let targetNX = nxURL
        let gameID = game.id
        Task {
            defer { psoBusy = false }
            do {
                let res = try await VirtualCartManager.shared.embedPSOSeed(
                    nxURL: targetNX,
                    psoURL: psoURL,
                    checkout: checkout,
                    gameID: gameID,
                    library: library
                )
                psoStatusIsError = false
                psoStatusMessage = "Embedded \(res.psoSeedRows) PSO row(s) (+\(res.psoAddedRows) new) · Gen \(res.generation)"
            } catch {
                psoStatusIsError = true
                psoStatusMessage = error.localizedDescription
            }
        }
    }

    private func runExportPSO(titleID: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.tabSeparatedText, .plainText]
        panel.nameFieldStringValue = titleID.isEmpty ? "pso_user.tsv" : "\(titleID)-pso_user.tsv"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }
        psoBusy = true
        psoStatusMessage = nil
        psoStatusIsError = false
        let checkout = settings.checkout
        let targetNX = nxURL
        Task {
            defer { psoBusy = false }
            do {
                let res = try await VirtualCartManager.shared.extractPSOSeed(nxURL: targetNX, outURL: outURL, checkout: checkout)
                psoStatusIsError = false
                if res.found {
                    psoStatusMessage = "Exported \(res.rows) PSO row(s) to \(outURL.lastPathComponent)"
                } else {
                    psoStatusMessage = "No embedded PSO seed found in this Virtual Cart."
                }
            } catch {
                psoStatusIsError = true
                psoStatusMessage = error.localizedDescription
            }
        }
    }
}

private struct VirtualCartComponentsStrip: View {
    let payload: NXPlayableManifest
    let currentChain: String?

    var body: some View {
        let isCurrent = payload.isCurrent(for: currentChain)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if payload.hasMacShaders {
                    chip("Mac Shaders", systemImage: "macbook", tint: isCurrent ? NX18Palette.cyan : NX18Palette.coral)
                }
                if payload.hasIosShaders {
                    chip("iOS Shaders", systemImage: "iphone", tint: isCurrent ? NX18Palette.cyan : NX18Palette.coral)
                }
                if payload.hasPatched {
                    chip("Patched Code", systemImage: "cpu", tint: NX18Palette.cyan)
                }
                if payload.hasProfile {
                    chip("Profile", systemImage: "slider.horizontal.3", tint: .secondary)
                }
                if payload.hasJit {
                    chip("JIT Capture", systemImage: "bolt.fill", tint: NX18Palette.cyan)
                }
                if payload.hasMedia {
                    chip("Art/Media", systemImage: "photo", tint: .secondary)
                }
                if payload.hasCheats {
                    chip("Cheats", systemImage: "wand.and.stars", tint: .secondary)
                }
                if !payload.signedTeamIDs.isEmpty {
                    let count = payload.signedTeamIDs.count
                    chip(
                        count == 1 ? "iOS Signed" : "iOS Signed (\(count) teams)",
                        systemImage: "checkmark.seal.fill",
                        tint: NX18Palette.cyan
                    )
                }
                chip(
                    "Chain \(payload.dmshChain.prefix(8))",
                    systemImage: isCurrent ? "link" : "exclamationmark.triangle",
                    tint: isCurrent ? .secondary : NX18Palette.coral
                )
            }
        }
    }

    private func chip(_ label: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).font(.caption2)
            Text(label).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint == .secondary ? Color.primary.opacity(0.06) : tint.opacity(0.13), in: Capsule())
    }
}

private struct VirtualCartMetricsStrip: View {
    let inspection: NXCartInspection

    var body: some View {
        HStack(spacing: 12) {
            metricTile(
                label: "Virtual Cart Size",
                value: ByteCountFormatter.string(fromByteCount: Int64(clamping: inspection.archiveSize), countStyle: .file),
                detail: "\(inspection.uniqueBlocks.formatted()) deduplicated blocks",
                accent: NX18Palette.cyan
            )
            metricTile(
                label: "Logical Content",
                value: ByteCountFormatter.string(fromByteCount: Int64(clamping: inspection.totalLogicalBytes), countStyle: .file),
                detail: "\(inspection.applications.reduce(0) { $0 + $1.versions.count }) snapshot(s) · \(inspection.applications.reduce(0) { $0 + $1.dlcs.count }) DLC",
                accent: .primary
            )
            metricTile(
                label: "Space Saved",
                value: inspection.savedBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: Int64(inspection.savedBytes), countStyle: .file)
                    : "Deduplicated",
                detail: inspection.savingsPercent.map { "\($0)% smaller than raw files" } ?? "256 KiB SHA-256 chunks",
                accent: inspection.savedBytes > 0 ? NX18Palette.coral : .secondary
            )
        }
    }

    private func metricTile(label: String, value: String, detail: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(accent)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

private struct VirtualCartPackerCard: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let game: LibraryGame
    let embeddedInDisclosure: Bool
    let scan: SwitchPackageScan?
    let scanError: String?
    let job: VirtualCartJobState?

    @State private var baseOverride: URL?
    @State private var disabledUpdateIDs: Set<String> = []
    @State private var extraUpdateURLs: [URL] = []
    @State private var disabledDLCIDs: Set<String> = []
    @State private var extraDLCURLs: [URL] = []
    @State private var buildTarget: VirtualCartBuildTarget = .universal
    @State private var compressZstd = true
    @State private var switchSourceWhenDone = true
    @State private var customOutputURL: URL?
    @State private var showDLCList = false
    @State private var pickingBase = false
    @State private var pickingUpdates = false
    @State private var pickingDLCs = false
    @State private var pickingExistingNX = false
    @State private var adoptingSibling = false

    private var isNupOrDump: Bool {
        baseOverride == nil && (game.identity?.kind == "nup" || game.identity?.kind == "folder")
    }

    private var resolvedBaseURL: URL? {
        baseOverride ?? scan?.base?.url
    }

    private var allUpdates: [ScannedSwitchPackage] {
        var list = scan?.updates ?? []
        let existing = Set(list.map(\.path))
        for url in extraUpdateURLs where !existing.contains(url.path) {
            let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
            list.append(ScannedSwitchPackage(
                path: url.path,
                fileName: url.lastPathComponent,
                role: "update",
                titleId: game.identity?.titleId ?? "",
                version: 0,
                displayVersion: "Added file",
                fileSize: sz
            ))
        }
        return list
    }

    private var selectedUpdates: [ScannedSwitchPackage] {
        allUpdates.filter { !disabledUpdateIDs.contains($0.id) }
    }

    private var selectedUpdateURLs: [URL] {
        selectedUpdates.map(\.url)
    }

    private var allDLCs: [ScannedSwitchPackage] {
        var list = scan?.dlcs ?? []
        let existing = Set(list.map(\.path))
        for url in extraDLCURLs where !existing.contains(url.path) {
            let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
            list.append(ScannedSwitchPackage(
                path: url.path,
                fileName: url.lastPathComponent,
                role: "dlc",
                titleId: "",
                version: 0,
                displayVersion: nil,
                fileSize: sz
            ))
        }
        return list
    }

    private var selectedDLCs: [ScannedSwitchPackage] {
        allDLCs.filter { !disabledDLCIDs.contains($0.id) }
    }

    private var selectedDLCURLs: [URL] {
        selectedDLCs.map(\.url)
    }

    private var outputURL: URL {
        customOutputURL ?? VirtualCartManager.defaultOutputURL(for: game)
    }

    var body: some View {
        let content = packerBody
        if embeddedInDisclosure {
            content
        } else {
            GroupBox {
                content.padding(8)
            }
        }
    }

    private var packerBody: some View {
        let manager = VirtualCartManager.shared
        let siblingNX = embeddedInDisclosure ? nil : VirtualCartManager.siblingVirtualCartURL(for: game)
        let isPacking = job?.isActive == true
        let hasKeys = settings.keys.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        return VStack(alignment: .leading, spacing: 14) {
            if !embeddedInDisclosure {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(NX18Palette.cyan.opacity(0.16))
                        Image(systemName: "opticaldiscdrive")
                            .font(.title2)
                            .foregroundStyle(NX18Palette.cyan)
                    }
                    .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pack into an NX Virtual Cart (.nx)")
                            .font(.headline)
                        Text("Combine Base + Updates + DLCs into one Zstandard-compressed, SHA-256 block-deduplicated .nx Virtual Cart — key-free for future Mac and Beam for iOS builds, with every update version preserved.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if game.canConvertToVirtualCart {
                        Button("Rescan", systemImage: "arrow.clockwise") {
                            Task { _ = await manager.scanSourcePackages(game: game, settings: settings, force: true) }
                        }
                        .controlSize(.small)
                        .disabled(isPacking)
                    }
                }
            }

            if let siblingNX {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(NX18Palette.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Existing Virtual Cart Found")
                            .font(.callout.weight(.semibold))
                        Text("\(siblingNX.lastPathComponent) is already in this game's folder.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(adoptingSibling ? "Switching…" : "Use This .nx Virtual Cart") {
                        adoptingSibling = true
                        Task {
                            _ = await library.switchGameSource(game.id, to: siblingNX)
                            if let updated = library.games.first(where: { $0.id == game.id }) {
                                _ = await manager.inspect(game: updated, checkout: settings.checkout, force: true)
                            }
                            adoptingSibling = false
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(adoptingSibling || isPacking)
                }
                .padding(10)
                .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.32), lineWidth: 1))
            }

            let needsKeys = (game.identity?.needsKeys ?? (game.identity?.kind == "nsp")) || (baseOverride != nil && !isNupOrDump)

            if needsKeys && !hasKeys {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(NX18Palette.coral)
                    Text("Packing .nsp or .xci files into a key-free Virtual Cart needs your console's prod.keys once.")
                        .font(.callout)
                        .foregroundStyle(NX18Palette.coral)
                    Spacer()
                    SettingsLink {
                        Text("Open Settings…")
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(NX18Palette.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isNupOrDump {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(NX18Palette.cyan)
                    Text("Key-free \(game.sourceFormatBadge) source — packs directly into a deduplicated .nx Virtual Cart without prod.keys.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Attach Existing .nx…") { pickingExistingNX = true }
                        .controlSize(.small)
                        .disabled(isPacking)
                }
            }

            if job == .scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning Switch packages in \(game.source.lastPathComponent)…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let scanError {
                Label(scanError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(NX18Palette.coral)
            }

            // Package inputs grid
            VStack(alignment: .leading, spacing: 10) {
                // Base package
                HStack(spacing: 10) {
                    Text("Base Game")
                        .font(.callout.weight(.semibold))
                        .frame(width: 96, alignment: .leading)
                    if let baseURL = resolvedBaseURL {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(baseURL.lastPathComponent)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let scannedBase = scan?.base, baseOverride == nil {
                                Text("\(scannedBase.versionLabel) · \(ByteCountFormatter.string(fromByteCount: Int64(scannedBase.fileSize), countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if isNupOrDump && !allUpdates.isEmpty {
                        Text("Standalone Update (no v0 base package)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No Base .nsp / .xci detected yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !isNupOrDump {
                        Button(resolvedBaseURL == nil ? "Choose Base…" : "Change…") { pickingBase = true }
                            .controlSize(.small)
                            .disabled(isPacking)
                    }
                }

                Divider()

                // Updates checklist
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Updates (\(selectedUpdates.count)/\(allUpdates.count))")
                            .font(.callout.weight(.semibold))
                        Text("All updates are deduplicated into one file, preserving profile versions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !isNupOrDump {
                            Button("Add Update…", systemImage: "plus") { pickingUpdates = true }
                                .controlSize(.small)
                                .disabled(isPacking)
                        }
                    }
                    if allUpdates.isEmpty {
                        Text("No update packages detected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(allUpdates) { upd in
                            Toggle(isOn: Binding(
                                get: { !disabledUpdateIDs.contains(upd.id) },
                                set: { on in
                                    if on { disabledUpdateIDs.remove(upd.id) } else { disabledUpdateIDs.insert(upd.id) }
                                }
                            )) {
                                HStack {
                                    Text(upd.fileName).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(upd.versionLabel)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(upd.fileSize), countStyle: .file))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isPacking)
                        }
                    }
                }

                Divider()

                // DLCs summary & expandable checklist
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("DLC (\(selectedDLCs.count)/\(allDLCs.count))")
                            .font(.callout.weight(.semibold))
                        if !allDLCs.isEmpty {
                            let totalDLCBytes = selectedDLCs.reduce(UInt64(0)) { $0 &+ $1.fileSize }
                            Text(ByteCountFormatter.string(fromByteCount: Int64(totalDLCBytes), countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !allDLCs.isEmpty {
                            Button(showDLCList ? "Hide List" : "Show List") { showDLCList.toggle() }
                                .controlSize(.small)
                        }
                        if !isNupOrDump {
                            Button("Add DLCs…", systemImage: "plus") { pickingDLCs = true }
                                .controlSize(.small)
                                .disabled(isPacking)
                        }
                    }
                    if showDLCList && !allDLCs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(allDLCs) { dlc in
                                Toggle(isOn: Binding(
                                    get: { !disabledDLCIDs.contains(dlc.id) },
                                    set: { on in
                                        if on { disabledDLCIDs.remove(dlc.id) } else { disabledDLCIDs.insert(dlc.id) }
                                    }
                                )) {
                                    HStack {
                                        Text(dlc.fileName).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if !dlc.titleId.isEmpty {
                                            Text(dlc.titleId).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                        }
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(dlc.fileSize), countStyle: .file))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .disabled(isPacking)
                            }
                        }
                        .padding(.leading, 8)
                    }
                }

                Divider()

                // Build target picker
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("Cart Mode")
                            .font(.callout.weight(.semibold))
                            .frame(width: 96, alignment: .leading)
                        Picker("Cart Mode", selection: $buildTarget) {
                            ForEach(VirtualCartBuildTarget.allCases) { target in
                                Text(target.label).tag(target)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .disabled(isPacking)
                        Spacer()
                    }
                    Text(buildTarget.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 106)
                }

                Divider()

                // Packing options & output destination
                Toggle("Compress blocks with Zstandard (smaller file, fast random-access streaming)", isOn: $compressZstd)
                    .disabled(isPacking)
                Toggle("Switch this library entry to the new .nx Virtual Cart when finished", isOn: $switchSourceWhenDone)
                    .disabled(isPacking)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Clean old, unneeded build files after conversion", isOn: Binding(
                        get: { settings.cleanAfterCartConversion },
                        set: { settings.cleanAfterCartConversion = $0 }
                    ))
                    .disabled(isPacking)
                    Text("Removes per-game build caches and staging folders once the .nx cart is ready. Keeps the .nx cart, Mac app, source packages, art, profiles, logs, and saves.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 22)
                }

                HStack(spacing: 10) {
                    Text("Output File")
                        .font(.callout.weight(.semibold))
                        .frame(width: 96, alignment: .leading)
                    Text(outputURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Choose…") { chooseOutputPath() }
                        .controlSize(.small)
                        .disabled(isPacking)
                }
            }

            if let warnings = scan?.warnings, !warnings.isEmpty {
                DisclosureGroup("Scan Notes (\(warnings.count))") {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(warnings, id: \.self) { w in
                            Text(w).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.caption)
            }

            // Active progress / result / action footer
            if let progress = job?.activeProgress {
                VStack(alignment: .leading, spacing: 8) {
                    NX18Bar(value: progress.fraction)
                    HStack {
                        Text("\(progress.step) · \(Int((progress.fraction * 100).rounded()))%")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel", role: .cancel) { manager.cancelJob(gameID: game.id) }
                    }
                }
            } else {
                if case .failed(let why) = job {
                    Label(why, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(NX18Palette.coral)
                        .textSelection(.enabled)
                } else if case .completed(let res, let switched) = job {
                    VirtualCartPackBanner(result: res, switchedSource: switched, gameID: game.id)
                }

                HStack {
                    if !embeddedInDisclosure, game.identity?.kind == "nsp" {
                        Button("Attach Existing .nx…") { pickingExistingNX = true }
                            .disabled(isPacking)
                    }
                    Spacer()
                    let hasKeysOrKeyFree = !needsKeys || hasKeys
                    let hasAnyVersion = resolvedBaseURL != nil || (isNupOrDump && !selectedUpdates.isEmpty)
                    let canBuild: Bool = {
                        if isPacking { return false }
                        if buildTarget == .dataOnly {
                            return hasAnyVersion && hasKeysOrKeyFree
                        }
                        if game.isVirtualCart { return true }
                        return hasAnyVersion && hasKeysOrKeyFree
                    }()
                    Button(
                        buildTarget == .dataOnly ? "Pack Data Cart (.nx)" : "Build Playable Cart (.nx)",
                        systemImage: "opticaldiscdrive.fill"
                    ) {
                        let includeVersions: [UInt32]? = (isNupOrDump && !disabledUpdateIDs.isEmpty)
                            ? selectedUpdates.map(\.version)
                            : nil
                        let includeDLCIDs: [String]? = (isNupOrDump && !disabledDLCIDs.isEmpty)
                            ? selectedDLCs.map(\.titleId)
                            : nil
                        let useCustom = baseOverride != nil
                            || !disabledUpdateIDs.isEmpty
                            || !extraUpdateURLs.isEmpty
                            || !disabledDLCIDs.isEmpty
                            || !extraDLCURLs.isEmpty
                        if buildTarget == .dataOnly {
                            guard let baseURL = isNupOrDump ? game.source : resolvedBaseURL else { return }
                            manager.startPacking(
                                gameID: game.id,
                                library: library,
                                basePath: baseURL,
                                updatePaths: isNupOrDump ? [] : selectedUpdateURLs,
                                dlcPaths: isNupOrDump ? [] : selectedDLCURLs,
                                outputURL: outputURL,
                                compressZstd: compressZstd,
                                switchSourceWhenDone: switchSourceWhenDone,
                                includeVersions: includeVersions,
                                includeDLCIDs: includeDLCIDs,
                                cleanBuildFilesAfter: settings.cleanAfterCartConversion
                            )
                        } else {
                            manager.buildPlayableCart(
                                gameID: game.id,
                                library: library,
                                outputURL: outputURL,
                                target: buildTarget,
                                package: nil,
                                compressZstd: compressZstd,
                                switchSourceWhenDone: switchSourceWhenDone,
                                basePath: isNupOrDump ? game.source : resolvedBaseURL,
                                updatePaths: isNupOrDump ? [] : selectedUpdateURLs,
                                dlcPaths: isNupOrDump ? [] : selectedDLCURLs,
                                useCustomSelection: useCustom,
                                includeVersions: includeVersions,
                                includeDLCIDs: includeDLCIDs,
                                cleanBuildFilesAfter: settings.cleanAfterCartConversion
                            )
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canBuild)
                }
            }
        }
        .fileImporter(isPresented: $pickingBase, allowedContentTypes: [.data], allowsMultipleSelection: false) { r in
            if case .success(let urls) = r, let u = urls.first { baseOverride = u }
        }
        .fileImporter(isPresented: $pickingUpdates, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { extraUpdateURLs.append(contentsOf: urls) }
        }
        .fileImporter(isPresented: $pickingDLCs, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { extraDLCURLs.append(contentsOf: urls) }
        }
        .fileImporter(isPresented: $pickingExistingNX, allowedContentTypes: [.data], allowsMultipleSelection: false) { r in
            if case .success(let urls) = r, let u = urls.first, u.pathExtension.lowercased() == "nx" {
                Task {
                    _ = await library.switchGameSource(game.id, to: u)
                    if let updated = library.games.first(where: { $0.id == game.id }) {
                        _ = await VirtualCartManager.shared.inspect(game: updated, checkout: settings.checkout, force: true)
                    }
                }
            }
        }
    }

    private func chooseOutputPath() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "nx") ?? .data]
        panel.directoryURL = outputURL.deletingLastPathComponent()
        panel.nameFieldStringValue = outputURL.lastPathComponent
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let u = panel.url {
            customOutputURL = u
        }
    }
}

private struct VirtualCartPackBanner: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let result: VirtualCartPackResult
    let switchedSource: Bool
    let gameID: UUID

    var body: some View {
        let manager = VirtualCartManager.shared
        let reclaimable = manager.reclaimableBuildBytes[gameID] ?? 0
        let isCleaning = manager.cleaningBuildFiles.contains(gameID)
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(result.archiveSize), countStyle: .file)
        let savedTotal = result.logicalTotalBytes > result.archiveSize
            ? (result.logicalTotalBytes - result.archiveSize)
            : result.dedupSavedBytes
        let savedText = savedTotal > 0
            ? " · \(ByteCountFormatter.string(fromByteCount: Int64(savedTotal), countStyle: .file)) saved"
            : ""
        let cleanedText = result.cleanedBuildBytes > 0
            ? " · Cleaned \(ByteCountFormatter.string(fromByteCount: Int64(result.cleanedBuildBytes), countStyle: .file)) old build files"
            : ""

        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(NX18Palette.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("Virtual Cart Ready — \(result.outputURL.lastPathComponent)")
                    .font(.callout.weight(.semibold))
                Text("\(sizeText)\(savedText) · \(result.versionCount) version(s), \(result.dlcCount) DLC · \(result.zstdCompressed ? "Zstandard" : "Deduplicated RAW")\(cleanedText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if result.cleanedBuildBytes == 0 && reclaimable > 0 {
                let reclaimText = ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file)
                Button(isCleaning ? "Cleaning…" : "Clean Build Files (\(reclaimText))") {
                    Task {
                        _ = await manager.cleanOldBuildFiles(
                            gameID: gameID,
                            library: library,
                            extraKeepOutputs: [result.outputURL]
                        )
                    }
                }
                .controlSize(.small)
                .disabled(isCleaning)
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
            }
            .controlSize(.small)
            if !switchedSource {
                Button("Use in Library") {
                    Task {
                        _ = await library.switchGameSource(gameID, to: result.outputURL)
                        if let updated = library.games.first(where: { $0.id == gameID }) {
                            _ = await VirtualCartManager.shared.inspect(game: updated, checkout: settings.checkout, force: true)
                        }
                    }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.32), lineWidth: 1))
    }
}
