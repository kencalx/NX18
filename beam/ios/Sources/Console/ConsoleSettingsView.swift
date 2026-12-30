// Console Settings View:
// - Real NX 18 Profile + NX 18 Folder sync (NX18Profile + NX18ProfileFlow)
// - .p12 / .mobileprovision / prod.keys Keychain vault
// - Beam Link Mac pairing status
// - Aggregate storage breakdown
// - Home Screen Widget sync & diagnostics
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

enum ConsoleSettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case profileCloud
    case socialMultiplayer
    case signingKeys
    case storageDevices
    case widgetsTV

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .profileCloud: "Profile & Cloud"
        case .socialMultiplayer: "Multiplayer & Social"
        case .signingKeys: "Signing & Keys"
        case .storageDevices: "Storage & Amiibo"
        case .widgetsTV: "Widgets & TV"
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.grid.2x2.fill"
        case .profileCloud: "person.crop.circle.fill"
        case .socialMultiplayer: "person.2.wave.2.fill"
        case .signingKeys: "key.fill"
        case .storageDevices: "internaldrive.fill"
        case .widgetsTV: "tv.and.mediabox.fill"
        }
    }
}

struct ConsoleSettingsView: View {
    let library: CartridgeLibrary
    let beamLink: BeamLinkClient
    let packaging: PackagingManager
    var initialCategory: ConsoleSettingsCategory = .all
    var onOpenFriends: (() -> Void)? = nil
    var onOpenBeamLinkQR: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("nx18.widget.directPlayDefault") private var widgetDirectPlayDefault: Bool = true
    @AppStorage("nx18.tv.autoDocked") private var tvAutoDocked: Bool = true

    @State private var selectedCategory: ConsoleSettingsCategory = .all
    @State private var searchText: String = ""
    @State private var didApplyInitialCategory: Bool = false

    @ObservedObject private var profile = NX18Profile.shared
    @StateObject private var profileFlow = NX18ProfileFlow()
    @State private var appearance: NX18Appearance = NX18Appearance.current
    @State private var p12Password: String = ""
    @State private var pendingP12Data: Data?
    @State private var pendingP12Filename: String = ""
    @State private var showP12PasswordSheet: Bool = false
    @State private var isVerifyingP12: Bool = false
    @State private var p12SheetError: String?
    @State private var showResignShareSheet: Bool = false
    @State private var importTarget: VaultImportKind?
    @State private var showVaultPicker: Bool = false
    @State private var feedbackMessage: String?

    @State private var signingEnv = SigningEnvironment.shared
    @State private var discordImporting: Bool = false
    @State private var discordNote: String?
    @State private var offloadTargetGame: ConsoleGameItem?
    @State private var storageActionNote: String?
    @State private var showDiagnosticsForGame: ConsoleGameItem?

    private enum VaultImportKind {
        case p12, mobileprovision, prodKeys
    }

    var body: some View {
        let showProfile = shouldShow(.profileCloud, keywords: ["profile", "name", "photo", "avatar", "discord", "icloud", "cloud", "sync", "appearance", "theme", "light", "dark", "immersive", "saves"])
        let showVault = shouldShow(.signingKeys, keywords: ["signing", "certificate", "p12", "mobileprovision", "profile", "prod.keys", "keys", "keychain", "vault", "sidestore", "altstore"])
        let showMultiplayer = shouldShow(.socialMultiplayer, keywords: ["multiplayer", "lan", "wifi", "wi-fi", "awdl", "p2p", "zerotier", "rooms", "radar", "ldn", "online"])
        let showAmiibo = shouldShow(.storageDevices, keywords: ["amiibo", "nfc", "bin", "figure", "shelf"])
        let showBeamLink = shouldShow(.signingKeys, keywords: ["beam link", "mac", "pair", "pairing", "qr", "tailscale", "wifi", "unpair"])
        let showStorage = shouldShow(.storageDevices, keywords: ["storage", "disk", "space", "offload", "cache", "temp", "romfs", "saves", "snapshots", "album"])
        let showTV = shouldShow(.widgetsTV, keywords: ["tv", "hdmi", "displayport", "usb-c", "docked", "external", "display", "oled"])
        let showFriends = shouldShow(.socialMultiplayer, keywords: ["friends", "social", "friend code", "cloudkit", "relay", "cloudflare", "p2p", "awdl", "zerotier", "chat", "voice"])
        let showWidget = shouldShow(.widgetsTV, keywords: ["widget", "home screen", "shortcuts", "sync", "direct play"])
        let showDiagnostics = shouldShow(.widgetsTV, keywords: ["diagnostics", "logs", "version", "engine", "core", "team", "schema"])
        let anyVisible = showProfile || showVault || showMultiplayer || showAmiibo || showBeamLink || showStorage || showTV || showFriends || showWidget || showDiagnostics

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("System Settings")
                    .font(IOSWidgetFont.font(21, weight: .bold))
                    .foregroundStyle(.white)

                settingsSearchAndFilterBar

                if showProfile { profileSection }
                if showVault { vaultSection }
                if showMultiplayer { ConsoleMultiplayerSectionView() }
                if showAmiibo { ConsoleAmiiboShelfSection() }
                if showBeamLink { beamLinkStatusSection }
                if showStorage { storageSection }
                if showTV { tvModeSection }
                if showFriends { friendsSocialSection }
                if showWidget { widgetSection }
                if showDiagnostics { diagnosticsSection }

                if !anyVisible {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.white.opacity(0.45))
                        Text("No matching settings")
                            .font(IOSWidgetFont.font(15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Button("Show All Settings") {
                            selectedCategory = .all
                            searchText = ""
                        }
                        .font(IOSWidgetFont.font(12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.32)))
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
            .padding(.top, 12)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .nx18ProfileFlow(profileFlow)
        .onAppear {
            if !didApplyInitialCategory {
                didApplyInitialCategory = true
                selectedCategory = initialCategory
            }
            profile.migrateLegacyBeamConsoleProfileIfNeeded()
            profile.refreshFolderState()
            profileFlow.cloudShared = dm_nx18_cloud_shared()
            profileFlow.capturesShared = dm_nx18_captures_shared()
            appearance = NX18Appearance.current
            packaging.refreshVaultStatus()
        }
        .fileImporter(
            isPresented: $showVaultPicker,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleVaultImport(result)
        }
        .sheet(isPresented: $showP12PasswordSheet) {
            p12PasswordVerificationSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showResignShareSheet) {
            if let url = packaging.shareItemURL {
                BeamActivityShareSheet(items: [url])
            }
        }
        .sheet(item: $showDiagnosticsForGame) { g in
            ConsoleDiagnosticsSheet(game: g)
        }
    }

    // MARK: - Real NX 18 Profile & NX 18 iCloud Folder Sync

    private var profileSection: some View {
        settingsCard(title: "NX 18 Player Profile & iCloud Sync", icon: "person.crop.circle.fill") {
            HStack(spacing: 14) {
                Button {
                    profileFlow.choosePicture(pad: false)
                } label: {
                    VStack(spacing: 4) {
                        NX18ProfilePictureView(
                            version: profile.pictureVersion,
                            has: profile.hasPicture,
                            url: profile.pictureURL
                        )
                        .frame(width: 60, height: 60)
                        .overlay(Circle().strokeBorder(IOSWidgetTheme.cyan.opacity(0.6), lineWidth: 1.5))
                        Text("Edit Photo")
                            .font(IOSWidgetFont.font(10.5, weight: .semibold))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Player Name (1–10 Switch-valid characters)")
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Button {
                        profileFlow.editName(pad: false)
                    } label: {
                        HStack {
                            Text(profile.name)
                                .font(IOSWidgetFont.font(16, weight: .bold))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.32)))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                Button {
                    guard !discordImporting else { return }
                    discordImporting = true
                    discordNote = nil
                    Task { @MainActor in
                        let res = await NX18Discord.importProfile()
                        discordImporting = false
                        switch res {
                        case .success(let imported):
                            discordNote = "Imported \(imported) from Discord."
                        case .failure(let err):
                            discordNote = err.localizedDescription
                        }
                    }
                } label: {
                    Label(discordImporting ? "Importing…" : "Import from Discord", systemImage: "bubble.left.and.bubble.right.fill")
                        .font(IOSWidgetFont.font(12, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.3)))
                        .overlay(Capsule().strokeBorder(IOSWidgetTheme.violet, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(discordImporting)

                if profile.hasPicture {
                    Button("Remove Photo", role: .destructive) {
                        profile.clearPicture()
                    }
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                }
            }

            if let note = discordNote ?? profileFlow.note {
                Text(note)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }

            Divider().overlay(Color.white.opacity(0.1))

            HStack {
                Text("Appearance")
                    .font(IOSWidgetFont.font(13, weight: .medium))
                    .foregroundStyle(.white)
                Spacer()
                Picker("Appearance", selection: $appearance) {
                    ForEach(NX18Appearance.allCases, id: \.self) { opt in
                        Text(opt.title).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 230)
                .onChange(of: appearance) { _, next in
                    NX18Appearance.current = next
                }
            }

            Divider().overlay(Color.white.opacity(0.1))

            Text("Connect the same NX 18 folder in iCloud Drive used by NX 18 Beam on Mac to sync your Player Profile, game saves (`<folder>/<TITLE_ID>/save.dmsync`), touch layouts, and captures across all devices.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))

            HStack(spacing: 8) {
                switch profile.folderState {
                case .chosen(let folderName):
                    cloudStatusPill(label: "Connected: \(folderName)", ok: true)
                    if profileFlow.cloudShared {
                        cloudStatusPill(label: "Saves On", ok: true)
                    }
                case .stale:
                    cloudStatusPill(label: "Reconnect Required (re-signed)", ok: false)
                case .unreachable:
                    cloudStatusPill(label: "Unreachable", ok: false)
                case .none:
                    cloudStatusPill(label: "Not Connected", ok: false)
                }
            }

            HStack(spacing: 10) {
                Button {
                    profileFlow.chooseFolder(pad: false)
                } label: {
                    let buttonLabel: String = {
                        switch profile.folderState {
                        case .chosen: return "Change NX 18 Folder…"
                        case .stale: return "Reconnect NX 18 Folder…"
                        case .none, .unreachable: return "Choose NX 18 Folder in iCloud Drive…"
                        }
                    }()
                    Label(buttonLabel, systemImage: "folder.badge.plus")
                        .font(IOSWidgetFont.font(12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.3)))
                        .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                }
                .buttonStyle(.plain)

                if profile.folderState != .none {
                    Button("Disconnect", role: .destructive) {
                        dm_clear_nx18_folder()
                        profile.refreshFolderState()
                        profileFlow.cloudShared = dm_nx18_cloud_shared()
                        profileFlow.capturesShared = dm_nx18_captures_shared()
                    }
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                }
            }

            if case .chosen = profile.folderState {
                Toggle("Sync Game Saves via NX 18 Folder", isOn: Binding(
                    get: { profileFlow.cloudShared },
                    set: { on in
                        dm_set_nx18_cloud_shared(on)
                        profileFlow.cloudShared = dm_nx18_cloud_shared()
                    }
                ))
                .tint(IOSWidgetTheme.cyan)
                .font(IOSWidgetFont.font(13, weight: .medium))
                .foregroundStyle(.white)

                Toggle("Sync Captures to NX 18 Folder", isOn: Binding(
                    get: { profileFlow.capturesShared },
                    set: { on in
                        dm_set_nx18_captures_shared(on)
                        profileFlow.capturesShared = dm_nx18_captures_shared()
                    }
                ))
                .tint(IOSWidgetTheme.cyan)
                .font(IOSWidgetFont.font(13, weight: .medium))
                .foregroundStyle(.white)

                Toggle("Pre-warm Shaders While Charging", isOn: Binding(
                    get: { BeamBackgroundPSOPrewarm.shared.isEnabled },
                    set: { BeamBackgroundPSOPrewarm.shared.isEnabled = $0 }
                ))
                .tint(IOSWidgetTheme.cyan)
                .font(IOSWidgetFont.font(13, weight: .medium))
                .foregroundStyle(.white)
            }
        }
    }

    // MARK: - Keychain Vault (.p12 / .mobileprovision / prod.keys)

    private var vaultSection: some View {
        let hostTeam = signingEnv.hostSignature.teamID
        return settingsCard(title: "Signing & Keys Vault (Keychain)", icon: "key.fill") {
            Text("Credentials are verified immediately, stored encrypted in the iOS Keychain, and never printed to logs.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))

            vaultRow("Signing Certificate (.p12)", loaded: packaging.hasP12) {
                importTarget = .p12
                showVaultPicker = true
            }

            if let info = packaging.p12Info {
                let teamMatches = info.matchesHostTeam(hostTeam)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: teamMatches && !info.isExpired ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(teamMatches && !info.isExpired ? .green : .orange)
                        Text(info.commonName.isEmpty ? "Verified Certificate" : info.commonName)
                            .font(IOSWidgetFont.font(12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Spacer()
                    }

                    HStack(spacing: 12) {
                        if !info.teamID.isEmpty {
                            Label("Team \(info.teamID)", systemImage: "person.badge.key.fill")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                        }
                        Text("Expires \(info.formattedExpiry)")
                            .font(IOSWidgetFont.font(10.5, weight: .medium))
                            .foregroundStyle(info.isExpired ? IOSWidgetTheme.coral : .white.opacity(0.7))
                        Spacer()
                        Text(info.shortFingerprint)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                    }

                    if teamMatches && !info.isExpired {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                            Text("Matches Beam App Team — cartridges sign silently on device for instant play.")
                                .font(IOSWidgetFont.font(11))
                        }
                        .foregroundStyle(.green)
                    } else if !teamMatches {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Team Mismatch: certificate Team (\(info.teamID)) differs from Beam's Team (\(hostTeam ?? "unknown")). Re-sign NX 18 Beam with this .p12 so iOS allows instant play.")
                                .font(IOSWidgetFont.font(11))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                Task {
                                    await packaging.exportCleanBeamIPAForResigning(library: library)
                                    if packaging.shareItemURL != nil {
                                        showResignShareSheet = true
                                    }
                                }
                            } label: {
                                Label(
                                    packaging.isBusy ? "Packing Beam IPA..." : "Export Beam IPA to Re-Sign",
                                    systemImage: "square.and.arrow.up"
                                )
                                .font(IOSWidgetFont.font(12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.orange.opacity(0.32)))
                                .overlay(Capsule().strokeBorder(Color.orange, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(packaging.isBusy)
                        }
                    }
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 13)
                        .fill((teamMatches && !info.isExpired ? Color.green : Color.orange).opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 13)
                        .strokeBorder((teamMatches && !info.isExpired ? Color.green : Color.orange).opacity(0.35), lineWidth: 1)
                )
            }

            vaultRow("Provisioning Profile (.mobileprovision)", loaded: packaging.hasMobileProvision) {
                importTarget = .mobileprovision
                showVaultPicker = true
            }
            vaultRow(
                "Console Keys (prod.keys)",
                subtitle: "Optional for .nx carts — only needed to convert NSP/XCI/NSZ on device.",
                loaded: packaging.hasProdKeys
            ) {
                importTarget = .prodKeys
                showVaultPicker = true
            }

            if packaging.hasP12 || packaging.hasMobileProvision || packaging.hasProdKeys {
                Button("Clear Keychain Vault", role: .destructive) {
                    packaging.clearVault()
                }
                .font(IOSWidgetFont.font(12, weight: .semibold))
            }

            if let fb = feedbackMessage {
                Text(fb)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
        }
    }

    private var p12PasswordVerificationSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "key.viewfinder")
                        .font(.title2)
                        .foregroundStyle(IOSWidgetTheme.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Unlock Signing Certificate")
                            .font(IOSWidgetFont.font(17, weight: .bold))
                            .foregroundStyle(.white)
                        Text(pendingP12Filename)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Text("Enter the export password for this .p12 certificate. Beam verifies the identity and Team ID before saving it to Keychain.")
                    .font(IOSWidgetFont.font(12.5))
                    .foregroundStyle(.white.opacity(0.75))

                SecureField("Certificate password (leave blank if none)", text: $p12Password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(IOSWidgetTheme.cyan.opacity(0.4), lineWidth: 1))
                    .foregroundStyle(.white)
                    .submitLabel(.done)
                    .onSubmit { verifyAndSavePendingP12() }

                if let err = p12SheetError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(err)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(IOSWidgetTheme.coral)
                }

                Button {
                    verifyAndSavePendingP12()
                } label: {
                    HStack(spacing: 8) {
                        if isVerifyingP12 {
                            ProgressView()
                                .tint(.white)
                        }
                        Text(isVerifyingP12 ? "Verifying Certificate..." : "Verify & Save Certificate")
                            .font(IOSWidgetFont.font(14, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(IOSWidgetTheme.cyan.opacity(0.35)))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1.2))
                }
                .buttonStyle(.plain)
                .disabled(isVerifyingP12)

                Spacer()
            }
            .padding(20)
            .background(Color(red: 0.05, green: 0.06, blue: 0.10).ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        pendingP12Data = nil
                        p12Password = ""
                        p12SheetError = nil
                        showP12PasswordSheet = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func verifyAndSavePendingP12() {
        guard let data = pendingP12Data, !isVerifyingP12 else { return }
        isVerifyingP12 = true
        p12SheetError = nil
        let passwordToTry = p12Password
        Task {
            do {
                let info = try await packaging.importAndVerifyP12(data: data, password: passwordToTry)
                isVerifyingP12 = false
                pendingP12Data = nil
                p12Password = ""
                showP12PasswordSheet = false
                feedbackMessage = "Verified \(info.commonName) (Team \(info.teamID)). Signing pending games in background..."
                Task {
                    await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
                }
            } catch {
                isVerifyingP12 = false
                p12SheetError = error.localizedDescription
            }
        }
    }

    private func vaultRow(_ label: String, subtitle: String? = nil, loaded: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: loaded ? "checkmark.shield.fill" : "shield")
                .foregroundStyle(loaded ? .green : .white.opacity(0.45))
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(IOSWidgetFont.font(13, weight: .medium))
                    .foregroundStyle(.white)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(IOSWidgetFont.font(11))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer()
            Button(loaded ? "Replace" : "Import", action: action)
                .font(IOSWidgetFont.font(12, weight: .bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.24)))
                .foregroundStyle(.white)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
    }

    private func cloudStatusPill(label: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .font(.caption2)
            Text(label)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(ok ? .green : .white.opacity(0.55))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill((ok ? Color.green : Color.white).opacity(0.14)))
    }

    // MARK: - Beam Link Pairing Status

    private var beamLinkStatusSection: some View {
        settingsCard(title: "Beam Link Mac Pairing", icon: "wifi") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(beamLink.isPaired ? (beamLink.connectedMacName.isEmpty ? "Paired Mac" : beamLink.connectedMacName) : "Not Paired")
                        .font(IOSWidgetFont.font(14, weight: .bold))
                        .foregroundStyle(.white)
                    Text(beamLink.connectedBaseURLString.isEmpty ? "Open Build & Import to pair over Wi-Fi or Tailscale." : beamLink.connectedBaseURLString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                if beamLink.isPaired {
                    Button("Unpair", role: .destructive) {
                        beamLink.unpair()
                    }
                    .font(IOSWidgetFont.font(12, weight: .bold))
                }
            }
        }
    }

    // MARK: - Storage Breakdown

    private var storageSection: some View {
        let summary = library.storageSummary()
        let cartridgeGames = library.games.filter { $0.installKind == .cartridge }
        return settingsCard(title: "Storage Breakdown", icon: "internaldrive.fill") {
            HStack {
                Text("Total Managed by NX 18 Beam")
                    .font(IOSWidgetFont.font(13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file))
                    .font(IOSWidgetFont.font(13.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }

            storageRow("Internal Virtual Carts", bytes: summary.internalCartsBytes, color: IOSWidgetTheme.cyan)
            storageRow("Cartridge Code Frameworks", bytes: summary.cartridgeCodeBytes, color: .mint)
            storageRow("RomFS & DLC Images", bytes: summary.romfsBytes, color: IOSWidgetTheme.violet)
            storageRow("Shader & PSO Caches", bytes: summary.shadersBytes, color: .orange)
            storageRow("Save Snapshots", bytes: summary.snapshotsBytes, color: .teal)
            storageRow("Game Saves", bytes: summary.savesBytes, color: .green)
            storageRow("Album Captures", bytes: summary.capturesBytes, color: IOSWidgetTheme.coral)
            storageRow("Temp & Staging Caches", bytes: summary.tempCachesBytes, color: .yellow)

            HStack(spacing: 10) {
                Button {
                    let freed = library.clearTempAndStagingCaches()
                    storageActionNote = freed > 0
                        ? "Cleared \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) of temp & staging caches."
                        : "Temp & staging caches are already clean."
                } label: {
                    Label("Clear Temp & Staging Caches", systemImage: "sparkles")
                        .font(IOSWidgetFont.font(12, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.orange.opacity(0.28)))
                        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.75), lineWidth: 1))
                }
                .buttonStyle(.plain)
                Spacer()
            }

            if let storageActionNote {
                Text(storageActionNote)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }

            if !cartridgeGames.isEmpty {
                Divider().overlay(Color.white.opacity(0.10))
                Text("Per-Game Offload (Keep Saves & Art)")
                    .font(IOSWidgetFont.font(11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                ForEach(cartridgeGames) { g in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(g.name)
                                .font(IOSWidgetFont.font(12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(g.formattedSize)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                        Button("Offload") {
                            offloadTargetGame = g
                        }
                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                        .foregroundStyle(IOSWidgetTheme.coral)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(IOSWidgetTheme.coral.opacity(0.16)))
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .confirmationDialog(
            "Offload \(offloadTargetGame?.name ?? "game")?",
            isPresented: Binding(get: { offloadTargetGame != nil }, set: { if !$0 { offloadTargetGame = nil } }),
            titleVisibility: .visible
        ) {
            Button("Offload (Keep Saves & Art)", role: .destructive) {
                if let g = offloadTargetGame {
                    do {
                        let freed = try library.offloadCartridge(g)
                        storageActionNote = "Offloaded \(g.name) (\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) freed). Saves, snapshots, and custom art were kept."
                    } catch {
                        storageActionNote = "Offload failed: \(error.localizedDescription)"
                    }
                }
                offloadTargetGame = nil
            }
            Button("Cancel", role: .cancel) { offloadTargetGame = nil }
        } message: {
            Text("Removes the internal .nx cart, extracted RomFS, and PSO caches. Saves, Save Snapshots, and custom art/cart design stay intact.")
        }
    }

    private func storageRow(_ title: String, bytes: Int64, color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
                .font(IOSWidgetFont.font(12.5))
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(IOSWidgetFont.font(12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.65))
        }
    }

    // MARK: - USB-C TV Mode

    private var tvModeSection: some View {
        let tvScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowExternalDisplayNonInteractive }
        let tvStatus: String = {
            guard let tvScene else { return "Not Connected" }
            let nb = tvScene.screen.nativeBounds
            return "Connected · \(Int(nb.width))×\(Int(nb.height)) @ \(tvScene.screen.maximumFramesPerSecond) Hz"
        }()
        return settingsCard(title: "USB-C TV Mode", icon: "tv.fill") {
            HStack {
                Text("External Display")
                    .font(IOSWidgetFont.font(12.5))
                    .foregroundStyle(.white.opacity(0.72))
                Spacer()
                Text(tvStatus)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tvScene != nil ? IOSWidgetTheme.cyan : .white.opacity(0.6))
            }
            Toggle("Auto-Switch to Docked on External Display", isOn: $tvAutoDocked)
                .tint(IOSWidgetTheme.cyan)
                .font(IOSWidgetFont.font(13, weight: .medium))
                .foregroundStyle(.white)
            Text("When plugged into HDMI/DisplayPort via USB-C, cold launches start in Docked mode and your phone can act as an OLED-dimmed companion screen.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))
        }
    }

    // MARK: - Search & Category Filter

    private var settingsSearchAndFilterBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(IOSWidgetTheme.cyan)
                TextField("Search settings (ZeroTier, iCloud, .p12, Amiibo, TV…)", text: $searchText)
                    .font(IOSWidgetFont.font(13.5))
                    .foregroundStyle(.white)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ConsoleSettingsCategory.allCases) { cat in
                        let isOn = selectedCategory == cat
                        Button {
                            selectedCategory = cat
                        } label: {
                            Label(cat.title, systemImage: cat.systemImage)
                                .font(IOSWidgetFont.font(11.5, weight: isOn ? .bold : .semibold))
                                .foregroundStyle(isOn ? .black : .white.opacity(0.82))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(isOn ? IOSWidgetTheme.cyan : Color.white.opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func shouldShow(_ category: ConsoleSettingsCategory, keywords: [String]) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return selectedCategory == .all || selectedCategory == category
        }
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        let hay = ([category.title.lowercased()] + keywords).joined(separator: " ")
        return tokens.allSatisfy { hay.contains($0) }
    }

    // MARK: - Friends & Social Transports

    private var friendsSocialSection: some View {
        let social = ConsoleSocialManager.shared
        return settingsCard(title: "Friends & Social Transports", icon: "person.2.fill") {
            diagRow("Friend Code", value: social.identity.friendCode)
            diagRow("CloudKit (Same Team)", value: social.cloudKitStatus.label)
            diagRow("P2P (LAN / AWDL / ZT)", value: social.p2pStatus.label)
            diagRow("Optional Relay", value: social.relayStatus.label)
            if onOpenFriends != nil || onOpenBeamLinkQR != nil {
                HStack(spacing: 8) {
                    if let onOpenFriends {
                        Button(action: onOpenFriends) {
                            Label("Open Friends Hub", systemImage: "person.2.fill")
                                .font(IOSWidgetFont.font(12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.28)))
                                .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    if let onOpenBeamLinkQR {
                        Button(action: onOpenBeamLinkQR) {
                            Label("Scan Mac QR", systemImage: "qrcode.viewfinder")
                                .font(IOSWidgetFont.font(12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.white.opacity(0.12)))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
            Text("Sideloaded friends on separate Apple IDs automatically connect over LAN/AWDL/ZeroTier P2P or an optional Cloudflare Worker Relay.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))
        }
    }

    // MARK: - Home Screen Widget

    private var widgetSection: some View {
        settingsCard(title: "Home Screen Widget", icon: "square.grid.2x2.fill") {
            Toggle("Direct-Play In-Beam Cartridges", isOn: $widgetDirectPlayDefault)
                .tint(IOSWidgetTheme.cyan)
                .font(IOSWidgetFont.font(13, weight: .medium))
                .foregroundStyle(.white)
            Text("In-Beam cartridges launch via `nx18beam://play/<TITLE_ID>` with zero bounce. Separate standalone apps relay via `nx18beam://relay/<TITLE_ID>`.")
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.65))

            HStack {
                Button {
                    library.syncWidgetSnapshot()
                    feedbackMessage = "Synced \(library.games.count) game(s) to Home Screen Widget."
                } label: {
                    Label("Sync Widget Now", systemImage: "arrow.triangle.2.circlepath")
                        .font(IOSWidgetFont.font(13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.3)))
                        .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Spacer()
                if let synced = library.lastWidgetSyncDate {
                    Text(synced, style: .time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        let route = signingEnv.activeSigningSummary(packaging: packaging, beamLink: beamLink)
        let hostTeamLabel = signingEnv.hostSignature.teamID
            ?? (signingEnv.hostSignature.isAdhoc ? "Ad-Hoc" : "Unknown")
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "X3.0"
        return settingsCard(title: "Engine Diagnostics", icon: "cpu.fill") {
            diagRow("App Version", value: "NX 18 Beam \(appVersion) (iOS)")
            diagRow("Signing Route", value: route.label)
            diagRow("Host App Team", value: hostTeamLabel)
            diagRow("Core Engine", value: packaging.coreVersion)
            diagRow("Dynamic Host Linked", value: beam_ios_has_real_host() != 0 ? "Yes" : "Preview (Weak Bridge)")
            diagRow("Cartridge Schema", value: "v\(NX18_CARTRIDGE_SCHEMA)")

            if let recent = library.games.first(where: { $0.installKind == .cartridge }) {
                Button {
                    showDiagnosticsForGame = recent
                } label: {
                    Label("Session Diagnostics & Logs…", systemImage: "doc.text.magnifyingglass")
                        .font(IOSWidgetFont.font(12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
    }

    private func diagRow(_ k: String, value: String) -> some View {
        HStack {
            Text(k)
                .font(IOSWidgetFont.font(12.5))
                .foregroundStyle(.white.opacity(0.72))
            Spacer()
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.9))
        }
    }

    // MARK: - Card Container

    private func settingsCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(title, systemImage: icon)
                .font(IOSWidgetFont.font(15, weight: .bold))
                .foregroundStyle(.white)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    // MARK: - Helpers

    private func handleVaultImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first, let target = importTarget else { return }
        do {
            switch target {
            case .p12:
                let data = try PackagingManager.readSecurityScopedData(from: url)
                pendingP12Data = data
                pendingP12Filename = url.lastPathComponent
                p12Password = ""
                p12SheetError = nil
                showP12PasswordSheet = true
            case .mobileprovision:
                try packaging.importMobileProvision(from: url)
                feedbackMessage = "Imported .mobileprovision into Keychain."
            case .prodKeys:
                try packaging.importProdKeys(from: url)
                feedbackMessage = "Imported prod.keys into Keychain."
            }
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }
}

/// Live folder picker (`asCopy: false`) so iOS grants a persistent security-scoped bookmark on the user's iCloud Drive folder.
struct ConsoleFolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) } else { onCancel() }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
