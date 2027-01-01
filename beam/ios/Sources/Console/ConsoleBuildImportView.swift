// Build & Import screen:
// - Virtual-Cart-Only (.nx) architecture with App Packaging choice (Combine into Beam Single App vs. Separate Per-Game App).
// - Mac-Free On-Device Builder (.nx / .nsp / .xci / .nsz — raw archives auto-convert to .nx) with Offline, Split-Mac, or Staging shaders.
// - Beam Link Wi-Fi / Tailscale Mac discovery, 6-digit pairing, and single-tap Install Cart transfer.
// - Import from Files / USB-C drive.
// - SideStore / AltStore 1-Slot Multi-Cartridge Self-Refresh + Separate Per-Game IPA export.
import SwiftUI
import UniformTypeIdentifiers

enum ConsoleAddCartMode: String, CaseIterable, Identifiable, Sendable {
    case fromMac
    case importCart
    case buildOnDevice

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fromMac: "From Mac"
        case .importCart: "Import .NX / USB"
        case .buildOnDevice: "Build on Device"
        }
    }

    var subtitle: String {
        switch self {
        case .fromMac: "Beam Link & QR"
        case .importCart: "No keys needed"
        case .buildOnDevice: "NSP / XCI → .NX"
        }
    }

    var systemImage: String {
        switch self {
        case .fromMac: "laptopcomputer.and.iphone"
        case .importCart: "sdcard.fill"
        case .buildOnDevice: "hammer.fill"
        }
    }
}

struct ConsoleBuildImportView: View {
    let library: CartridgeLibrary
    let beamLink: BeamLinkClient
    let packaging: PackagingManager
    var initialMode: ConsoleAddCartMode? = nil
    var autoOpenQRScanner: Bool = false

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var onDeviceBuilder = OnDeviceBuilder.shared
    @State private var signingEnv = SigningEnvironment.shared
    @State private var activeMode: ConsoleAddCartMode = .importCart
    @State private var showAllSections: Bool = false
    @State private var didPickInitialMode: Bool = false
    @State private var packagingMode: AppPackagingPreference = .singleAppBeam
    @State private var manualHost: String = ""
    @State private var manualPort: String = "41818"
    @State private var pairingCode: String = ""
    @State private var showShareSheet: Bool = false
    @State private var importFeedback: String?
    @State private var linkedFolders: [ExternalCartFolderRecord] = []
    @State private var connectedFolderIDs: Set<String> = []
    @State private var discoveredExternalCarts: [DiscoveredExternalCart] = []
    @State private var isScanningFolders: Bool = false
    @State private var folderStatusMessage: String?
    @State private var showBeamLinkQRScanner: Bool = false
    @State private var sharedDocumentsNXFiles: [URL] = []
    @State private var sharedDocumentsIPAFiles: [URL] = []
    @State private var sharedFileToExport: SharedDocumentFileItem?
    @Environment(\.dismiss) private var dismiss
    @State private var padToken: UUID?

    private struct SharedDocumentFileItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private enum BuildImportFilePickerKind: String, Identifiable {
        case importCartFile
        case linkExternalNXInPlace
        case baseArchive
        case updateArchive
        case dlcArchives

        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                addCartModePicker

                if let transfer = beamLink.activeTransfer, !transfer.isFinished {
                    ConsoleLiveBuildTelemetryCard(
                        source: .beamLink(
                            transfer,
                            onAction: {
                                if transfer.isFailed || transfer.isFinished {
                                    beamLink.dismissTransferBanner()
                                } else {
                                    beamLink.cancelActiveTransfer()
                                }
                            }
                        )
                    )
                } else if onDeviceBuilder.isBuilding && (showAllSections || activeMode != .buildOnDevice) {
                    ConsoleLiveBuildTelemetryCard(source: .onDevice(onDeviceBuilder))
                }

                if showAllSections {
                    preferencesSection
                    externalCartFoldersSection
                    onDeviceBuilderSection
                    beamLinkSection
                    localImportSection
                    packagingSection
                } else {
                    switch activeMode {
                    case .fromMac:
                        scanMacQRBanner
                        beamLinkSection
                        packagingSection
                    case .importCart:
                        nxZeroFrictionBanner
                        localImportSection
                        externalCartFoldersSection
                        packagingSection
                    case .buildOnDevice:
                        onDeviceBuilderSection
                        preferencesSection
                        packagingSection
                    }
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
            .padding(.top, 12)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            packaging.refreshVaultStatus()
            if !beamLink.isBrowsing {
                beamLink.startDiscovery()
            }
            if beamLink.isPaired && beamLink.remoteGames.isEmpty {
                Task { await beamLink.fetchRemoteGames() }
            }
            if !didPickInitialMode {
                didPickInitialMode = true
                if let initialMode {
                    activeMode = initialMode
                } else {
                    activeMode = (beamLink.isPaired || !beamLink.discoveredMacs.isEmpty) ? .fromMac : .importCart
                }
                if autoOpenQRScanner {
                    showBeamLinkQRScanner = true
                }
            }
            scanExternalCartFolders()
            scanSharedDocumentsInbox()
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
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if !beamLink.isBrowsing {
                    beamLink.startDiscovery()
                }
                scanExternalCartFolders()
                scanSharedDocumentsInbox()
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = packaging.shareItemURL {
                BeamActivityShareSheet(items: [url])
            }
        }
        .sheet(item: $sharedFileToExport) { item in
            BeamActivityShareSheet(items: [item.url])
        }
        .sheet(isPresented: $showBeamLinkQRScanner) {
            ConsoleQRScannerView(
                title: "Pair Beam Link",
                subtitle: "Scan the Beam Link QR code shown on your Mac."
            ) { payload in
                switch payload {
                case .beamLink(let host, let port, let code):
                    manualHost = host
                    manualPort = String(port)
                    pairingCode = code
                    beamLink.selectManualEndpoint(host: host, port: Int(port))
                    Task { _ = await beamLink.pair(code: code) }
                case .joinRoom(let url):
                    ConsoleRouter.shared.handleIncomingURL(url)
                case .friendLink(let parsed):
                    Task { _ = await ConsoleSocialManager.shared.addFriend(parsed: parsed) }
                case .friendCode(let code):
                    Task { _ = await ConsoleSocialManager.shared.addFriend(codeOrLink: code) }
                case .unknown:
                    break
                }
            }
        }
    }

    private var hasChildModalOpen: Bool {
        showBeamLinkQRScanner || NX18IOSDocumentPicker.isPresenting || showShareSheet
    }

    private func handlePad(_ action: BeamPadAction) {
        if hasChildModalOpen {
            if action == .cancel {
                if showBeamLinkQRScanner { showBeamLinkQRScanner = false }
                else if NX18IOSDocumentPicker.isPresenting { NX18IOSDocumentPicker.dismissActive() }
                else if showShareSheet { showShareSheet = false }
            }
            return
        }
        let modes = ConsoleAddCartMode.allCases
        switch action {
        case .cancel:
            dismiss()
        case .shoulderLeft, .left:
            let cur = modes.firstIndex(of: activeMode) ?? 0
            activeMode = modes[(cur - 1 + modes.count) % modes.count]
        case .shoulderRight, .right:
            let cur = modes.firstIndex(of: activeMode) ?? 0
            activeMode = modes[(cur + 1) % modes.count]
        case .actionX:
            if activeMode == .fromMac {
                showBeamLinkQRScanner = true
            } else {
                openFilePicker(.importCartFile)
            }
        case .actionY:
            if activeMode == .fromMac && beamLink.isPaired {
                Task { await beamLink.fetchRemoteGames() }
            } else {
                openExternalCartFolderLinkPicker()
            }
        case .confirm:
            switch activeMode {
            case .fromMac:
                if !beamLink.isPaired {
                    showBeamLinkQRScanner = true
                } else {
                    Task { await beamLink.fetchRemoteGames() }
                }
            case .importCart:
                openFilePicker(.importCartFile)
            case .buildOnDevice:
                openFilePicker(.baseArchive)
            }
        default:
            break
        }
    }

    // MARK: - Header

    private var header: some View {
        let route = signingEnv.activeSigningSummary(packaging: packaging, beamLink: beamLink)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Build & Import")
                    .font(IOSWidgetFont.font(21, weight: .bold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                HStack(spacing: 5) {
                    Image(systemName: route.isZeroTouch ? "checkmark.seal.fill" : "bolt.circle.fill")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(route.label)
                        .font(IOSWidgetFont.font(10.5, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundStyle(route.isZeroTouch ? .green : .orange)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill((route.isZeroTouch ? Color.green : Color.orange).opacity(0.16)))
                .overlay(Capsule().strokeBorder((route.isZeroTouch ? Color.green : Color.orange).opacity(0.4), lineWidth: 0.9))
            }
            Text("Pull cartridges from NX 18 Beam on your Mac, build directly on device, or refresh your 1-slot library.")
                .font(IOSWidgetFont.font(12.5))
                .foregroundStyle(.white.opacity(0.68))
        }
    }

    private var addCartModePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ForEach(ConsoleAddCartMode.allCases) { mode in
                    let isOn = !showAllSections && activeMode == mode
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showAllSections = false
                            activeMode = mode
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Image(systemName: mode.systemImage)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(isOn ? .black : IOSWidgetTheme.cyan)
                            Text(mode.title)
                                .font(IOSWidgetFont.font(12.5, weight: .bold))
                                .foregroundStyle(isOn ? .black : .white)
                                .lineLimit(1)
                            Text(mode.subtitle)
                                .font(IOSWidgetFont.font(10))
                                .foregroundStyle(isOn ? Color.black.opacity(0.72) : .white.opacity(0.6))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isOn ? IOSWidgetTheme.cyan : Color.white.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(isOn ? Color.white.opacity(0.45) : Color.white.opacity(0.12), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showAllSections.toggle()
                    }
                } label: {
                    Label(showAllSections ? "Guided View" : "Show All Sections", systemImage: showAllSections ? "rectangle.split.3x1" : "list.bullet")
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var scanMacQRBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(IOSWidgetTheme.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("Fastest Way to Pair")
                    .font(IOSWidgetFont.font(13.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("Point your camera at the Beam Link QR code in Mac Beam › Settings › iOS & Signing (or Multiplayer & LAN).")
                    .font(IOSWidgetFont.font(11))
                    .foregroundStyle(.white.opacity(0.68))
            }
            Spacer(minLength: 8)
            Button {
                showBeamLinkQRScanner = true
            } label: {
                Text("Scan QR")
                    .font(IOSWidgetFont.font(12, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(IOSWidgetTheme.cyan))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(IOSWidgetTheme.cyan.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.38), lineWidth: 1))
    }

    private var nxZeroFrictionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Text("Virtual Carts (.nx) run immediately — no prod.keys required.")
                .font(IOSWidgetFont.font(12.5, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.green.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
    }

    // MARK: - External Cart Folders ("Cartridge Case" Mode)

    private var externalCartFoldersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("External Cart Folders", systemImage: "externaldrive.fill.badge.plus")
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                Button {
                    scanExternalCartFolders()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(IOSWidgetTheme.cyan.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .disabled(isScanningFolders)

                Button {
                    openExternalCartFolderLinkPicker()
                } label: {
                    Label("Link Folder…", systemImage: "folder.badge.plus")
                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.32)))
                }
                .buttonStyle(.plain)
            }

            Text("Link a /Carts folder on a USB-C SSD or SD card. Beam auto-discovers every .nx cart inside when plugged in and keeps saves, shaders, and logs on internal storage.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))

            if !linkedFolders.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(linkedFolders) { folder in
                            let connected = connectedFolderIDs.contains(folder.id)
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(connected ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text("\(folder.volumeName ?? "External") / \(folder.folderName)")
                                    .font(IOSWidgetFont.font(11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Button {
                                    ExternalCartFolderStore.removeFolder(id: folder.id, gamesRoot: library.gamesRootURL)
                                    scanExternalCartFolders()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                        }
                    }
                }
            }

            if isScanningFolders {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(IOSWidgetTheme.cyan)
                    Text("Scanning linked external folders…")
                        .font(IOSWidgetFont.font(11.5))
                        .foregroundStyle(.white.opacity(0.7))
                }
            } else if !discoveredExternalCarts.isEmpty {
                VStack(spacing: 8) {
                    ForEach(discoveredExternalCarts) { cart in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cart.name)
                                        .font(IOSWidgetFont.font(13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    if cart.isSwitch2 {
                                        Text("SW2")
                                            .font(IOSWidgetFont.font(9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(RoundedRectangle(cornerRadius: 4).fill(IOSWidgetTheme.switchRed))
                                    }
                                }
                                Text("\(cart.volumeName) · \(ByteCountFormatter.string(fromByteCount: cart.fileSizeBytes, countStyle: .file))\(cart.dlcCount > 0 ? " · \(cart.dlcCount) DLC" : "")")
                                    .font(IOSWidgetFont.font(10.5))
                                    .foregroundStyle(.white.opacity(0.62))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if cart.isInstalled {
                                Text("Installed")
                                    .font(IOSWidgetFont.font(10.5, weight: .bold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.green.opacity(0.16)))
                            } else {
                                Button("Mount") {
                                    guard let folder = linkedFolders.first(where: { $0.id == cart.folderID }) else { return }
                                    Task {
                                        await onDeviceBuilder.installFromExternalCartFolder(
                                            folder: folder,
                                            fileName: cart.fileName,
                                            library: library,
                                            packaging: packaging,
                                            beamLink: beamLink
                                        )
                                        scanExternalCartFolders()
                                    }
                                }
                                .font(IOSWidgetFont.font(11.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.36)))
                                .disabled(onDeviceBuilder.isBuilding)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.24)))
                    }
                }
            } else if !linkedFolders.isEmpty {
                Text(connectedFolderIDs.isEmpty ? "Reconnect your external drive to see its .nx carts." : "No .nx Virtual Carts found in the linked folder(s).")
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(.white.opacity(0.55))
            }

            if let msg = folderStatusMessage {
                Text(msg)
                    .font(IOSWidgetFont.font(11))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
    }

    private func scanExternalCartFolders() {
        let gamesRoot = library.gamesRootURL
        let installed = Set(library.games.filter { $0.installKind == .cartridge }.map { $0.titleID.uppercased() })
        linkedFolders = ExternalCartFolderStore.load(gamesRoot: gamesRoot)
        guard !linkedFolders.isEmpty else {
            connectedFolderIDs = []
            discoveredExternalCarts = []
            return
        }
        isScanningFolders = true
        Task {
            let result = await Task.detached(priority: .utility) {
                ExternalCartFolderStore.scanConnectedFolders(gamesRoot: gamesRoot, installedTitleIDs: installed)
            }.value
            connectedFolderIDs = result.connectedFolderIDs
            discoveredExternalCarts = result.carts
            isScanningFolders = false
        }
    }

    // MARK: - App Packaging Preference (Virtual-Cart-Only .nx)

    private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("App Packaging")
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                Label("Virtual-Cart (.nx)", systemImage: "cube.box.fill")
                    .font(IOSWidgetFont.font(10, weight: .bold))
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.green.opacity(0.16)))
            }

            if horizontalSizeClass == .regular {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(AppPackagingPreference.allCases) { mode in
                        packagingChoiceCard(mode)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(AppPackagingPreference.allCases) { mode in
                        packagingChoiceCard(mode)
                    }
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func packagingChoiceCard(_ mode: AppPackagingPreference) -> some View {
        choiceCard(
            title: mode.title,
            badge: mode == .singleAppBeam ? "1-Slot" : "Standalone",
            subtitle: mode.subtitle,
            selected: packagingMode == mode,
            accent: mode == .singleAppBeam ? IOSWidgetTheme.cyan : IOSWidgetTheme.coral
        ) {
            packagingMode = mode
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choiceCard(
        title: String,
        badge: String,
        subtitle: String,
        selected: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(selected ? accent : .white.opacity(0.4))
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(IOSWidgetFont.font(13.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(badge)
                            .font(IOSWidgetFont.font(10, weight: .bold))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(accent.opacity(0.18)))
                    }
                    Text(subtitle)
                        .font(IOSWidgetFont.font(11.5))
                        .foregroundStyle(.white.opacity(0.68))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(selected ? accent.opacity(0.14) : Color.white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(selected ? accent : Color.white.opacity(0.10), lineWidth: selected ? 1.4 : 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Mac-Free On-Device Builder (.nx / .nsp / .xci / .nsz)

    private var onDeviceBuilderSection: some View {
        let keysPillText: String = onDeviceBuilder.isBaseNXArchive
            ? "NX Ready (No Keys)"
            : (packaging.hasProdKeys ? "Keys Ready" : "Needs prod.keys")
        let keysPillColor: Color = (onDeviceBuilder.isBaseNXArchive || packaging.hasProdKeys)
            ? .green
            : IOSWidgetTheme.coral

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Mac-Free On-Device Builder (.nx / .nsp / .xci / .nsz)", systemImage: "hammer.fill")
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Text(keysPillText)
                    .font(IOSWidgetFont.font(10.5, weight: .bold))
                    .foregroundStyle(keysPillColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(keysPillColor.opacity(0.18)))
            }

            Text(
                onDeviceBuilder.isBaseNXArchive
                    ? "Mounts deduplicated .nx Virtual Cartridges with all snapshots & DLCs directly on device — no prod.keys required."
                    : "Automatically converts Switch archives into a deduplicated .nx Virtual Cartridge, rewrites NSOs, and signs directly on device."
            )
            .font(IOSWidgetFont.font(12))
            .foregroundStyle(.white.opacity(0.68))

            // Archive file pickers (Base, plus NX Inspector OR manual Update/DLC pickers)
            VStack(spacing: 8) {
                archivePickerRow(
                    label: "Base Archive",
                    badge: "Required",
                    url: onDeviceBuilder.baseArchiveURL,
                    chooseTitle: "Choose .nx / .nsp / .xci / .nsz",
                    onChoose: {
                        openFilePicker(.baseArchive)
                    },
                    onClear: {
                        onDeviceBuilder.setBaseArchive(nil)
                        onDeviceBuilder.clearNXInspection()
                    }
                )

                if onDeviceBuilder.isBaseNXArchive {
                    nxInspectorCard
                } else {
                    archivePickerRow(
                        label: "Update Archive",
                        badge: "Optional",
                        url: onDeviceBuilder.updateArchiveURL,
                        chooseTitle: "Add Update",
                        onChoose: {
                            openFilePicker(.updateArchive)
                        },
                        onClear: {
                            onDeviceBuilder.setUpdateArchive(nil)
                        }
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("DLC Archives")
                                        .font(IOSWidgetFont.font(13, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text(onDeviceBuilder.dlcArchiveURLs.isEmpty ? "Optional" : "\(onDeviceBuilder.dlcArchiveURLs.count) selected")
                                        .font(IOSWidgetFont.font(10, weight: .bold))
                                        .foregroundStyle(IOSWidgetTheme.violet)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.18)))
                                }
                                if onDeviceBuilder.dlcArchiveURLs.isEmpty {
                                    Text("No DLC packages selected")
                                        .font(IOSWidgetFont.font(11))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                            }
                            Spacer()
                            Button("Add DLC") {
                                openFilePicker(.dlcArchives)
                            }
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.30)))
                            .foregroundStyle(.white)
                            .disabled(onDeviceBuilder.isBuilding)
                        }

                        ForEach(onDeviceBuilder.dlcArchiveURLs, id: \.self) { dlcURL in
                            HStack(spacing: 8) {
                                Image(systemName: "doc.zipper")
                                    .font(.caption)
                                    .foregroundStyle(IOSWidgetTheme.violet)
                                Text(dlcURL.lastPathComponent)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    onDeviceBuilder.removeDLC(at: dlcURL)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                                .buttonStyle(.plain)
                                .disabled(onDeviceBuilder.isBuilding)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.25)))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.05)))
                }
            }

            // Shader Compile Backend selector
            VStack(alignment: .leading, spacing: 7) {
                Text("Shader Compile Backend")
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                ForEach(ShaderCompileBackend.allCases) { backend in
                    let statusBadge: String = {
                        switch backend {
                        case .offlineOnDevice:
                            return nx18_offline_shaders_available() != 0 ? backend.badge : "Not Linked"
                        case .pairedMacBeamLink:
                            return beamLink.isPaired ? "Mac Paired" : backend.badge
                        case .stageRawShadersOnly:
                            return backend.badge
                        }
                    }()
                    let accent: Color = {
                        switch backend {
                        case .offlineOnDevice: return .green
                        case .pairedMacBeamLink: return IOSWidgetTheme.cyan
                        case .stageRawShadersOnly: return .orange
                        }
                    }()
                    choiceCard(
                        title: backend.title,
                        badge: statusBadge,
                        subtitle: backend.subtitle,
                        selected: onDeviceBuilder.shaderBackend == backend,
                        accent: accent
                    ) {
                        onDeviceBuilder.shaderBackend = backend
                    }
                    .disabled(onDeviceBuilder.isBuilding)
                }
            }

            if onDeviceBuilder.isBuilding {
                ConsoleLiveBuildTelemetryCard(source: .onDevice(onDeviceBuilder))
            }

            Button {
                Task {
                    await onDeviceBuilder.startBuild(
                        packagingMode: packagingMode,
                        library: library,
                        packaging: packaging,
                        beamLink: beamLink
                    )
                    if packagingMode == .separatePerGameApp,
                       onDeviceBuilder.lastError == nil,
                       packaging.shareItemURL != nil {
                        showShareSheet = true
                    }
                }
            } label: {
                Label(
                    onDeviceBuilder.isBuilding ? "Building Cartridge on Device..." : "Build on Device",
                    systemImage: onDeviceBuilder.isBuilding ? "gearshape.2.fill" : "bolt.fill"
                )
                .font(IOSWidgetFont.font(14, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            (onDeviceBuilder.baseArchiveURL != nil && !onDeviceBuilder.isBuilding)
                                ? IOSWidgetTheme.switchRed
                                : Color.white.opacity(0.12)
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(onDeviceBuilder.isBuilding || onDeviceBuilder.baseArchiveURL == nil)

            if let summary = onDeviceBuilder.lastSummary {
                Text(summary)
                    .font(IOSWidgetFont.font(12))
                    .foregroundStyle(IOSWidgetTheme.cyan)

                if !onDeviceBuilder.isBuilding,
                   let builtTID = onDeviceBuilder.lastBuiltTitleID,
                   let builtGame = library.game(for: builtTID) {
                    Button {
                        library.launchGame(builtGame, skipGate: true)
                    } label: {
                        Label(
                            builtGame.isReadyForDirectPlay
                                ? "Play \(builtGame.name) Now"
                                : "Activate & Play \(builtGame.name)",
                            systemImage: builtGame.isReadyForDirectPlay ? "play.fill" : "bolt.circle.fill"
                        )
                        .font(IOSWidgetFont.font(13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(builtGame.isReadyForDirectPlay ? Color.green.opacity(0.32) : IOSWidgetTheme.cyan.opacity(0.30))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(builtGame.isReadyForDirectPlay ? Color.green : IOSWidgetTheme.cyan, lineWidth: 1.1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            if let err = onDeviceBuilder.lastError {
                Text(err)
                    .font(IOSWidgetFont.font(12))
                    .foregroundStyle(IOSWidgetTheme.coral)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func archivePickerRow(
        label: String,
        badge: String,
        url: URL?,
        chooseTitle: String,
        onChoose: @escaping () -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(IOSWidgetFont.font(13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(badge)
                        .font(IOSWidgetFont.font(10, weight: .bold))
                        .foregroundStyle(badge == "Required" ? IOSWidgetTheme.cyan : .white.opacity(0.65))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((badge == "Required" ? IOSWidgetTheme.cyan : Color.white).opacity(0.15)))
                }
                Text(url?.lastPathComponent ?? "Not selected")
                    .font(url != nil ? .system(size: 11.5, design: .monospaced) : IOSWidgetFont.font(11))
                    .foregroundStyle(url != nil ? IOSWidgetTheme.cyan.opacity(0.95) : .white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if url != nil {
                Button {
                    onClear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .disabled(onDeviceBuilder.isBuilding)
            }
            Button(url != nil ? "Change" : chooseTitle, action: onChoose)
                .font(IOSWidgetFont.font(12, weight: .bold))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.28)))
                .foregroundStyle(.white)
                .disabled(onDeviceBuilder.isBuilding)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.05)))
    }

    private var nxInspectorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("NX Virtual Cartridge Inspector", systemImage: "cube.box.fill")
                    .font(IOSWidgetFont.font(13, weight: .bold))
                    .foregroundStyle(.green)
                Spacer()
                if let inspection = onDeviceBuilder.inspectedNX {
                    HStack(spacing: 6) {
                        if inspection.playablePayload != nil {
                            Text("Playable Ready")
                                .font(IOSWidgetFont.font(10, weight: .bold))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.18)))
                        }
                        Text("NXFormat v\(inspection.formatVersion)")
                            .font(IOSWidgetFont.font(10, weight: .bold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                    }
                }
            }

            if onDeviceBuilder.isInspectingNX {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.green)
                    Text("Inspecting .nx Virtual Cartridge...")
                        .font(IOSWidgetFont.font(12))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else if let inspectErr = onDeviceBuilder.nxInspectionError {
                VStack(alignment: .leading, spacing: 6) {
                    Text(inspectErr)
                        .font(IOSWidgetFont.font(11.5))
                        .foregroundStyle(IOSWidgetTheme.coral)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Retry Inspection") {
                        Task { await onDeviceBuilder.inspectSelectedBaseArchiveIfNeeded() }
                    }
                    .font(IOSWidgetFont.font(11.5, weight: .bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .foregroundStyle(.white)
                    .buttonStyle(.plain)
                }
            } else if let inspection = onDeviceBuilder.inspectedNX {
                if inspection.applications.count > 1 {
                    HStack {
                        Text("Application")
                            .font(IOSWidgetFont.font(12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.78))
                        Spacer()
                        Picker(
                            "Application",
                            selection: Binding(
                                get: { onDeviceBuilder.selectedNXTitleID ?? inspection.applications.first?.titleID ?? "" },
                                set: { onDeviceBuilder.selectNXApplication(titleID: $0) }
                            )
                        ) {
                            ForEach(inspection.applications) { app in
                                Text("\(app.name) (\(app.titleID))").tag(app.titleID)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.green)
                        .disabled(onDeviceBuilder.isBuilding)
                    }
                }

                if let app = onDeviceBuilder.selectedNXApp {
                    let sortedVersions = app.versions.sorted { $0.version > $1.version }

                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                                .font(IOSWidgetFont.font(13, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(app.titleID)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                if app.isSwitch2 {
                                    Text("Switch 2")
                                        .font(IOSWidgetFont.font(9.5, weight: .bold))
                                        .foregroundStyle(IOSWidgetTheme.cyan)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.18)))
                                }
                                Text(ByteCountFormatter.string(fromByteCount: inspection.archiveSize, countStyle: .file))
                                    .font(IOSWidgetFont.font(10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.62))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        Spacer(minLength: 6)
                        Text("\(app.dlcs.count) DLCs auto-mounted")
                            .font(IOSWidgetFont.font(10, weight: .bold))
                            .foregroundStyle(IOSWidgetTheme.violet)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.22)))
                    }

                    if !sortedVersions.isEmpty {
                        HStack(spacing: 8) {
                            Text("Snapshot Version")
                                .font(IOSWidgetFont.font(12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 6)
                            Picker(
                                "Snapshot Version",
                                selection: Binding(
                                    get: { onDeviceBuilder.selectedNXVersion ?? sortedVersions.first?.version ?? 0 },
                                    set: { onDeviceBuilder.selectedNXVersion = $0 }
                                )
                            ) {
                                ForEach(sortedVersions) { ver in
                                    Text(nxSnapshotLabel(ver)).tag(ver.version)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .tint(IOSWidgetTheme.cyan)
                            .disabled(onDeviceBuilder.isBuilding)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
                    }

                    if onDeviceBuilder.isSelectedBaseExternal(documentsURL: library.documentsURL) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Cartridge Storage")
                                .font(IOSWidgetFont.font(12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.78))
                            Picker(
                                "Cartridge Storage",
                                selection: Binding(
                                    get: { onDeviceBuilder.keepExternalNXInPlace },
                                    set: { onDeviceBuilder.keepExternalNXInPlace = $0 }
                                )
                            ) {
                                Text("Copy to Internal").tag(false)
                                Text("Play from External").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .disabled(onDeviceBuilder.isBuilding)
                            Text(
                                onDeviceBuilder.keepExternalNXInPlace
                                    ? "Plays directly off external storage. Shaders, saves, logs, and metadata stay on internal storage."
                                    : "Copies the .nx cart into NX 18 Beam/Games/Carts for offline play without the drive."
                            )
                            .font(IOSWidgetFont.font(10.5))
                            .foregroundStyle(.white.opacity(0.65))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
                    }
                } else {
                    Text("No applications found in this .nx archive.")
                        .font(IOSWidgetFont.font(11.5))
                        .foregroundStyle(IOSWidgetTheme.coral)
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.green.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
    }

    private func nxSnapshotLabel(_ ver: NXSnapshotVersionInspection) -> String {
        let raw = ver.displayVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionStr: String
        if raw.isEmpty {
            versionStr = "v\(ver.version)"
        } else if raw.hasPrefix("v") || raw.hasPrefix("V") {
            versionStr = raw
        } else {
            versionStr = "v\(raw)"
        }
        let kindStr = ver.snapshotType.lowercased() == "base" ? "Base" : "Update"
        let sizeStr = ByteCountFormatter.string(fromByteCount: ver.logicalSize, countStyle: .file)
        return "\(versionStr) · \(kindStr) · \(sizeStr)"
    }

    private func openFilePicker(_ kind: BuildImportFilePickerKind) {
        NX18IOSDocumentPicker.presentFiles(
            allowsMultipleSelection: kind == .dlcArchives,
            asCopy: kind != .linkExternalNXInPlace
        ) { urls in
            handlePickedFiles(urls, kind: kind)
        }
    }

    private func openImportCartFolderPicker() {
        NX18IOSDocumentPicker.presentFolder { url in
            handleCartridgeFolderImport(url)
        }
    }

    private func openExternalCartFolderLinkPicker() {
        NX18IOSDocumentPicker.presentFolder { url in
            do {
                let added = try ExternalCartFolderStore.addFolder(url, gamesRoot: library.gamesRootURL)
                folderStatusMessage = "Linked \"\(added.folderName)\" on \(added.volumeName ?? "External Storage")."
                scanExternalCartFolders()
            } catch {
                folderStatusMessage = "Could not link folder: \(error.localizedDescription)"
            }
        }
    }

    private func handlePickedFiles(_ urls: [URL], kind: BuildImportFilePickerKind) {
        guard !urls.isEmpty else { return }
        switch kind {
        case .importCartFile:
            guard let url = urls.first else { return }
            handleImportedArchiveFile(url, inPlaceExternal: false)
        case .linkExternalNXInPlace:
            guard let url = urls.first else { return }
            handleImportedArchiveFile(url, inPlaceExternal: true)
        case .baseArchive:
            guard let picked = urls.first else { return }
            onDeviceBuilder.setBaseArchive(picked)
            onDeviceBuilder.lastError = nil
            Task {
                await onDeviceBuilder.inspectSelectedBaseArchiveIfNeeded()
            }
        case .updateArchive:
            guard let picked = urls.first else { return }
            onDeviceBuilder.setUpdateArchive(picked)
            onDeviceBuilder.lastError = nil
        case .dlcArchives:
            onDeviceBuilder.addDLCArchives(urls)
            onDeviceBuilder.lastError = nil
        }
    }

    private func handleImportedArchiveFile(_ url: URL, inPlaceExternal: Bool) {
        let ext = url.pathExtension.lowercased()
        if ext == "ipa" {
            importFeedback = ".ipa files are standalone iOS apps — install them with FlareStore, SideStore, or Feather. To add games inside NX 18 Beam, export or beam an .nx Virtual Cart from Mac Beam."
            return
        }
        let supportedArchives: Set<String> = ["nx", "nsp", "xci", "nsz", "xcz"]
        guard supportedArchives.contains(ext) else {
            importFeedback = "Select a .nx, .nsp, .xci, or .nsz file — or tap \"Import Cartridge Folder…\" for an unpacked cartridge directory."
            return
        }
        onDeviceBuilder.keepExternalNXInPlace = inPlaceExternal && (ext == "nx")
        onDeviceBuilder.setBaseArchive(url)
        onDeviceBuilder.lastError = nil
        withAnimation(.easeOut(duration: 0.16)) {
            showAllSections = false
            activeMode = .buildOnDevice
        }
        if ext == "nx" {
            importFeedback = inPlaceExternal
                ? "Linked external \(url.lastPathComponent) in place. Tap \"Build on Device\" to mount."
                : "Loaded \(url.lastPathComponent) into On-Device Builder as an NX Virtual Cartridge (no prod.keys needed)."
            Task {
                await onDeviceBuilder.inspectSelectedBaseArchiveIfNeeded()
            }
        } else {
            importFeedback = "Loaded \(url.lastPathComponent) into On-Device Builder. Tap \"Build on Device\" to convert and install."
        }
    }

    private func handleCartridgeFolderImport(_ url: URL) {
        Task {
            do {
                let tid = try await library.importCartridgeFolder(from: url)
                importFeedback = "Imported cartridge \(tid) into NX 18 Beam."
            } catch {
                importFeedback = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Beam Link (Mac Discovery, Pairing, Remote Builds & Transfers)

    private var beamLinkSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Beam Link (Mac over Wi-Fi / Tailscale)", systemImage: "laptopcomputer.and.iphone")
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    showBeamLinkQRScanner = true
                } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .font(IOSWidgetFont.font(11, weight: .bold))
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                if beamLink.isPaired {
                    Text("Paired")
                        .font(IOSWidgetFont.font(10.5, weight: .bold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.green.opacity(0.18)))
                }
            }

            if !beamLink.discoveredMacs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nearby Macs (_nx18beam._tcp)")
                        .font(IOSWidgetFont.font(11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                    ForEach(beamLink.discoveredMacs) { mac in
                        Button {
                            Task { await beamLink.selectDiscoveredMac(mac) }
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer")
                                    .foregroundStyle(IOSWidgetTheme.cyan)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(mac.name)
                                        .font(IOSWidgetFont.font(13, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text(mac.host.map { "\($0):\(mac.port ?? 41818)" } ?? mac.endpointDescription)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Manual IP / Tailscale entry
            HStack(spacing: 8) {
                TextField("Mac IP or Tailscale hostname", text: $manualHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.32)))
                    .foregroundStyle(.white)
                TextField("Port", text: $manualPort)
                    .keyboardType(.numberPad)
                    .frame(width: 72)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.32)))
                    .foregroundStyle(.white)
                Button("Set") {
                    beamLink.selectManualEndpoint(host: manualHost, port: Int(manualPort) ?? 41818)
                }
                .font(IOSWidgetFont.font(13, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 11).fill(IOSWidgetTheme.cyan.opacity(0.3)))
            }

            if !beamLink.connectedBaseURLString.isEmpty {
                Text("Target: \(beamLink.connectedMacName) (\(beamLink.connectedBaseURLString))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.9))
            }

            if !beamLink.isPaired {
                HStack(spacing: 10) {
                    TextField("6-digit pairing code", text: $pairingCode)
                        .keyboardType(.numberPad)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.35)))
                        .foregroundStyle(.white)
                    Button("Pair Mac") {
                        Task { _ = await beamLink.pair(code: pairingCode) }
                    }
                    .font(IOSWidgetFont.font(13.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.35)))
                    .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                }
            } else {
                HStack {
                    Button {
                        Task { await beamLink.fetchRemoteGames() }
                    } label: {
                        Label(beamLink.isLoadingGames ? "Refreshing..." : "Refresh Mac Library", systemImage: "arrow.clockwise")
                            .font(IOSWidgetFont.font(12.5, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(IOSWidgetTheme.cyan)
                    Spacer()
                    Button("Unpair", role: .destructive) {
                        beamLink.unpair()
                    }
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                }

                if !beamLink.remoteGames.isEmpty {
                    let transferRunning = beamLink.activeTransfer.map { !$0.isFinished && !$0.isFailed } ?? false
                    VStack(spacing: 8) {
                        ForEach(beamLink.remoteGames) { remote in
                            let rowTransfer: ActiveTransferState? = {
                                guard let t = beamLink.activeTransfer,
                                      !t.isFinished,
                                      t.titleID.uppercased() == remote.titleID.uppercased() else {
                                    return nil
                                }
                                return t
                            }()
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(remote.title)
                                                .font(IOSWidgetFont.font(13.5, weight: .bold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            if remote.hasNXCart {
                                                Text(remote.nxPlayableReady ? "Playable .NX" : ".NX")
                                                    .font(IOSWidgetFont.font(9.5, weight: .bold))
                                                    .foregroundStyle(remote.nxPlayableReady ? IOSWidgetTheme.cyan : .green)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill((remote.nxPlayableReady ? IOSWidgetTheme.cyan : Color.green).opacity(0.18)))
                                            } else {
                                                Text("Converts to .NX")
                                                    .font(IOSWidgetFont.font(9.5, weight: .bold))
                                                    .foregroundStyle(.orange)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                                            }
                                        }
                                        HStack(spacing: 6) {
                                            Text("\(remote.titleID) · v\(remote.version)")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.55))
                                            if let nxSize = remote.nxSizeBytes, nxSize > 0 {
                                                Text("· \(ByteCountFormatter.string(fromByteCount: nxSize, countStyle: .file))")
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(.white.opacity(0.5))
                                            }
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if let active = rowTransfer {
                                        Button(active.isFailed ? "Dismiss" : "Cancel") {
                                            if active.isFailed {
                                                beamLink.dismissTransferBanner()
                                            } else {
                                                beamLink.cancelActiveTransfer()
                                            }
                                        }
                                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(IOSWidgetTheme.coral.opacity(0.28)))
                                        .foregroundStyle(.white)
                                    } else {
                                        Button("Install Cart") {
                                            beamLink.installRemoteVirtualCart(
                                                game: remote,
                                                packagingMode: packagingMode,
                                                library: library,
                                                packaging: packaging
                                            )
                                        }
                                        .font(IOSWidgetFont.font(12, weight: .bold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Capsule().fill((remote.hasNXCart ? Color.green : IOSWidgetTheme.cyan).opacity(0.32)))
                                        .overlay(Capsule().strokeBorder((remote.hasNXCart ? Color.green : IOSWidgetTheme.cyan).opacity(0.55), lineWidth: 0.9))
                                        .foregroundStyle(.white)
                                        .disabled(transferRunning || onDeviceBuilder.isBuilding)
                                    }
                                }

                                if let active = rowTransfer {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ProgressView(value: min(max(active.fraction, 0), 1))
                                            .tint(active.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                                        HStack(spacing: 8) {
                                            Text(active.stage)
                                                .font(IOSWidgetFont.font(10.5, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.78))
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            Text("\(Int((active.fraction * 100).rounded()))% · \(active.speedText) · \(active.etaText)")
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(active.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .padding(11)
                            .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.05)))
                        }
                    }
                }
            }

            if let err = beamLink.lastError {
                Text(err)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.coral)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    // MARK: - Files & USB-C Drive Import

    private var localImportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Import from Files or USB-C Drive", systemImage: "externaldrive.fill.badge.plus")
                .font(IOSWidgetFont.font(15, weight: .bold))
                .foregroundStyle(.white)
            Text("Select an `.nx` Virtual Cartridge or a game cartridge folder (`cartridge.json` + `Game_<ID>.framework` + `romfs.img`) directly from iOS Files or an attached USB-C SSD.")
                .font(IOSWidgetFont.font(12))
                .foregroundStyle(.white.opacity(0.68))

            Button {
                openFilePicker(.importCartFile)
            } label: {
                Label("Choose .NX / Game File…", systemImage: "doc.badge.plus")
                    .font(IOSWidgetFont.font(14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(IOSWidgetTheme.cyan.opacity(0.25)))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1.2))
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Button {
                    openImportCartFolderPicker()
                } label: {
                    Label("Import Cartridge Folder…", systemImage: "folder.badge.plus")
                        .font(IOSWidgetFont.font(12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.9))
                }
                .buttonStyle(.plain)

                Button {
                    openFilePicker(.linkExternalNXInPlace)
                } label: {
                    Label("Mount USB-C .NX In-Place…", systemImage: "externaldrive.fill")
                        .font(IOSWidgetFont.font(12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.9))
                }
                .buttonStyle(.plain)
            }

            if !sharedDocumentsNXFiles.isEmpty || !sharedDocumentsIPAFiles.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                        Text("Shared via Finder / Files (Documents)")
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .foregroundStyle(.white)
                        Spacer()
                        Button {
                            scanSharedDocumentsInbox()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(sharedDocumentsNXFiles, id: \.self) { fileURL in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fileURL.lastPathComponent)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(Self.formattedFileSize(fileURL))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer(minLength: 6)
                            Button("Load Cart") {
                                handleImportedArchiveFile(fileURL, inPlaceExternal: false)
                            }
                            .font(IOSWidgetFont.font(11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.36)))
                            Button {
                                try? FileManager.default.removeItem(at: fileURL)
                                scanSharedDocumentsInbox()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(9)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.24)))
                    }

                    ForEach(sharedDocumentsIPAFiles, id: \.self) { ipaURL in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ipaURL.lastPathComponent)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("\(Self.formattedFileSize(ipaURL)) · Standalone iOS App (.ipa)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.orange.opacity(0.9))
                                }
                                Spacer(minLength: 6)
                                Button("Share") {
                                    sharedFileToExport = SharedDocumentFileItem(url: ipaURL)
                                }
                                .font(IOSWidgetFont.font(11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                                Button {
                                    try? FileManager.default.removeItem(at: ipaURL)
                                    scanSharedDocumentsInbox()
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(IOSWidgetTheme.coral)
                                }
                                .buttonStyle(.plain)
                            }
                            Text(".ipa files are standalone iOS apps — install them with FlareStore, SideStore, or Feather. To add games inside NX 18 Beam, export or beam an .nx Virtual Cart from Mac Beam.")
                                .font(IOSWidgetFont.font(10.5))
                                .foregroundStyle(.white.opacity(0.70))
                        }
                        .padding(9)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Color.orange.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.9))
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.05)))
            }

            if let fb = importFeedback {
                Text(fb)
                    .font(IOSWidgetFont.font(12))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func scanSharedDocumentsInbox() {
        let fm = FileManager.default
        let docs = library.documentsURL
        let entries = (try? fm.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var nxList: [URL] = []
        var ipaList: [URL] = []
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name.hasPrefix("._") { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let ext = url.pathExtension.lowercased()
            if ext == "nx" {
                nxList.append(url)
            } else if ext == "ipa" {
                ipaList.append(url)
            }
        }
        sharedDocumentsNXFiles = nxList.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        sharedDocumentsIPAFiles = ipaList.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func formattedFileSize(_ url: URL) -> String {
        let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - SideStore Self-Refresh & Standalone IPA Export

    private var packagingSection: some View {
        let directLoader = signingEnv.primaryDirectSideloader
        let refreshLabel = directLoader.map { "Refresh in \($0.displayName)" } ?? "Refresh in SideStore"
        return VStack(alignment: .leading, spacing: 12) {
            Label("1-Slot Sideloader Refresh & Export", systemImage: "shippingbox.fill")
                .font(IOSWidgetFont.font(15, weight: .bold))
                .foregroundStyle(.white)
            Text("Packages NX 18 Beam + all installed cartridge frameworks (code only, omitting multi-GB RomFS) into a slim 1-slot IPA and hands it straight to \(directLoader?.displayName ?? "your sideloader") or Share Sheet.")
                .font(IOSWidgetFont.font(12))
                .foregroundStyle(.white.opacity(0.68))

            HStack(spacing: 10) {
                Button {
                    Task {
                        await packaging.startSideStoreSelfRefresh(
                            library: library,
                            targetSideloader: directLoader,
                            openSideloader: directLoader != nil
                        )
                        if directLoader == nil && packaging.shareItemURL != nil {
                            showShareSheet = true
                        }
                    }
                } label: {
                    Label(refreshLabel, systemImage: "arrow.triangle.2.circlepath")
                        .font(IOSWidgetFont.font(13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 14).fill(IOSWidgetTheme.switchRed))
                }
                .buttonStyle(.plain)
                .disabled(packaging.isBusy)

                Button {
                    Task {
                        await packaging.startSideStoreSelfRefresh(
                            library: library,
                            targetSideloader: nil,
                            openSideloader: false
                        )
                        if packaging.shareItemURL != nil {
                            showShareSheet = true
                        }
                    }
                } label: {
                    Label("Share IPA", systemImage: "square.and.arrow.up")
                        .font(IOSWidgetFont.font(13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.12)))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(packaging.isBusy)
            }

            if !library.games.filter({ $0.installKind == .cartridge }).isEmpty {
                Divider().overlay(Color.white.opacity(0.12))
                Text("Per-Cartridge Actions")
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                ForEach(library.games.filter { $0.installKind == .cartridge }) { game in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(game.name)
                                .font(IOSWidgetFont.font(13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(game.isReadyForDirectPlay ? "Ready to Play" : "Needs Activation")
                                .font(IOSWidgetFont.font(10.5, weight: .medium))
                                .foregroundStyle(game.isReadyForDirectPlay ? .green : .orange)
                        }
                        Spacer()
                        Button(game.isReadyForDirectPlay ? "Re-Sign" : "Sign") {
                            Task { _ = await packaging.signCartridge(for: game, library: library, beamLink: beamLink) }
                        }
                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.25)))
                        .foregroundStyle(.white)

                        Button("Export IPA") {
                            Task {
                                await packaging.exportSeparateIPA(for: game, library: library)
                                if packaging.shareItemURL != nil {
                                    showShareSheet = true
                                }
                            }
                        }
                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(IOSWidgetTheme.coral.opacity(0.28)))
                        .foregroundStyle(.white)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
                }
            }

            if let status = packaging.statusText {
                Text(status)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
            if let err = packaging.lastError {
                Text(err)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.coral)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

// MARK: - Live Cart Build & Transfer Telemetry Card

enum ConsoleLiveTelemetrySource {
    case onDevice(OnDeviceBuilder)
    case beamLink(ActiveTransferState, onAction: () -> Void)
}

struct ConsoleLiveBuildTelemetryCard: View {
    let source: ConsoleLiveTelemetrySource
    @State private var showDetails: Bool = false
    @State private var pulse: Bool = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
            let now = ctx.date
            switch source {
            case .onDevice(let builder):
                onDeviceBody(builder: builder, now: now)
            case .beamLink(let transfer, let onAction):
                beamLinkBody(transfer: transfer, onAction: onAction, now: now)
            }
        }
        .onAppear { pulse = true }
    }

    private func onDeviceBody(builder: OnDeviceBuilder, now: Date) -> some View {
        let pct = min(max(Int((builder.progress * 100).rounded()), 0), 100)
        let started = builder.buildStartedAt ?? now
        let elapsedStr = OnDeviceBuilder.formatDuration(now.timeIntervalSince(started))
        let etaStr: String = {
            if !builder.etaText.isEmpty { return builder.etaText }
            let el = now.timeIntervalSince(started)
            if el >= 4, builder.progress >= 0.04, builder.progress < 0.985 {
                let proj = el * (1.0 - builder.progress) / builder.progress
                if proj.isFinite, proj >= 1, proj < 6 * 3600 {
                    return "~\(OnDeviceBuilder.formatDuration(proj)) left"
                }
            }
            return ""
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(IOSWidgetTheme.cyan)
                    .frame(width: 7, height: 7)
                    .opacity(pulse ? 1.0 : 0.35)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)

                if builder.phaseCount > 0 && builder.phaseIndex > 0 {
                    Text("Stage \(builder.phaseIndex)/\(builder.phaseCount)")
                        .font(IOSWidgetFont.font(10, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(IOSWidgetTheme.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.18)))
                }

                Text(builder.stageText.isEmpty ? "Building on device..." : builder.stageText)
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(2)

                Spacer(minLength: 6)

                Text("\(pct)%")
                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }

            ProgressView(value: builder.progress)
                .tint(IOSWidgetTheme.cyan)

            HStack(spacing: 8) {
                if !builder.metricsText.isEmpty {
                    Text(builder.metricsText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if builder.liveDiskBytes > 0 {
                    Text("Disk: \(OnDeviceBuilder.formatBytes(builder.liveDiskBytes))")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.92))
                }
                if !builder.metricsText.isEmpty && builder.liveDiskBytes > 0 {
                    Text("· Disk \(OnDeviceBuilder.formatBytes(builder.liveDiskBytes))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(etaStr.isEmpty ? "\(elapsedStr) elapsed" : "\(elapsedStr) · \(etaStr)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }

            if !builder.completedPhases.isEmpty || !builder.recentActivityLog.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { showDetails.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(showDetails ? "Hide Details" : "Details")
                            .font(IOSWidgetFont.font(10.5, weight: .semibold))
                        Spacer()
                    }
                    .foregroundStyle(.white.opacity(0.68))
                }
                .buttonStyle(.plain)

                if showDetails {
                    VStack(alignment: .leading, spacing: 6) {
                        if !builder.completedPhases.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(builder.completedPhases) { phase in
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(IOSWidgetTheme.cyan)
                                        Text("\(phase.id). \(phase.name)")
                                            .font(IOSWidgetFont.font(10.5, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.82))
                                        Spacer()
                                        Text(String(format: "%.1fs", phase.duration))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.58))
                                    }
                                }
                            }
                        }

                        if !builder.recentActivityLog.isEmpty {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(builder.recentActivityLog.enumerated()), id: \.offset) { _, line in
                                        Text(line)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.68))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                            .frame(maxHeight: 110)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(Color.black.opacity(0.36)))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.38), lineWidth: 1))
    }

    private func beamLinkBody(transfer: ActiveTransferState, onAction: @escaping () -> Void, now: Date) -> some View {
        let pct = min(max(Int((transfer.fraction * 100).rounded()), 0), 100)
        let elapsedStr = OnDeviceBuilder.formatDuration(now.timeIntervalSince(transfer.startedAt))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                    .frame(width: 7, height: 7)
                    .opacity(transfer.isFailed ? 1.0 : (pulse ? 1.0 : 0.35))
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)

                Text(transfer.operationKind)
                    .font(IOSWidgetFont.font(10, weight: .bold))
                    .foregroundStyle(transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill((transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan).opacity(0.18)))

                Text(transfer.gameTitle)
                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text("\(pct)%")
                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)

                Button(action: onAction) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(transfer.isFailed ? "Dismiss transfer" : "Cancel transfer")
            }

            ProgressView(value: transfer.fraction)
                .tint(transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)

            HStack(spacing: 8) {
                Text(transfer.stage)
                    .font(IOSWidgetFont.font(11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                let tailParts = [transfer.speedText, transfer.etaText, elapsedStr].filter { !$0.isEmpty }
                Text(tailParts.joined(separator: " · "))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.88))
                    .lineLimit(1)
            }

            if !transfer.recentLog.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { showDetails.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(showDetails ? "Hide Details" : "Details")
                            .font(IOSWidgetFont.font(10.5, weight: .semibold))
                        Spacer()
                    }
                    .foregroundStyle(.white.opacity(0.68))
                }
                .buttonStyle(.plain)

                if showDetails {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(transfer.recentLog.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.68))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 100)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(Color.black.opacity(0.36)))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder((transfer.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan).opacity(0.42), lineWidth: 1)
        )
    }
}

// MARK: - Native UIActivityViewController Wrapper

struct BeamActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
