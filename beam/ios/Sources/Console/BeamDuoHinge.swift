// iPhone Duo hinge/fold observer and dual-screen SwiftUI shells for NX 18 Beam Console Home and Beam Stream.
// Uses iOS 27.1 UIHingeInteraction + UIView.reservedRegions(kind: .division, options: [.includeInactive]).
import Foundation
import Observation
import SwiftUI
import UIKit

@Observable
@MainActor
final class DuoHingeObserver {
    var isPartiallyOpen: Bool = false
    var hingeAngle: Double = .pi
    var divisionRect: CGRect = .null
    var containerSize: CGSize = .zero

    var isFoldSplit: Bool {
        guard isPartiallyOpen, !divisionRect.isNull, containerSize.height > 200 else { return false }
        let isHorizontal = divisionRect.width > divisionRect.height
        return isHorizontal
            && divisionRect.minY > 80
            && divisionRect.maxY < containerSize.height - 80
    }
}

final class DuoHingeSensorView: UIView {
    weak var observer: DuoHingeObserver?
    private var hingeInteraction: UIHingeInteraction?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        let interaction = UIHingeInteraction { [weak self] _, update in
            guard let self else { return }
            let hinge = update.hinge
            self.observer?.isPartiallyOpen = (hinge?.status == .partiallyOpen)
            if let angle = hinge?.angle {
                self.observer?.hingeAngle = Double(angle)
            }
            self.refreshDivision()
        }
        hingeInteraction = interaction
        addInteraction(interaction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        refreshDivision()
    }

    private func refreshDivision() {
        guard let observer else { return }
        observer.containerSize = bounds.size
        let regions = reservedRegions(kind: .division, options: [.includeInactive])
        if let first = regions.first(where: { $0.frame.width > $0.frame.height }) {
            observer.divisionRect = first.frame
        } else {
            observer.divisionRect = .null
        }
    }
}

struct DuoHingeSensorOverlay: UIViewRepresentable {
    let observer: DuoHingeObserver

    func makeUIView(context: Context) -> DuoHingeSensorView {
        let v = DuoHingeSensorView()
        v.observer = observer
        return v
    }

    func updateUIView(_ uiView: DuoHingeSensorView, context: Context) {
        uiView.observer = observer
    }
}

// MARK: - Pre-Game 3DS-Style Dual-Screen Console Split (Beam Home)

struct BeamDuoConsoleSplitView: View {
    let games: [ConsoleGameItem]
    let activeGame: ConsoleGameItem?
    let division: CGRect
    let onSelectGame: (ConsoleGameItem) -> Void
    let onPlayGame: (ConsoleGameItem) -> Void
    let onOpenAllGames: () -> Void
    let onOpenAddCart: () -> Void
    let onOpenStream: () -> Void
    let onOpenFriends: () -> Void
    let onOpenAlbum: () -> Void
    let onOpenSettings: () -> Void
    let onDisableDualScreen: () -> Void

    var body: some View {
        GeometryReader { geo in
            let upperH = max(120, min(geo.size.height - 140, division.minY))
            let lowerY = max(upperH, min(geo.size.height - 120, division.maxY))
            let lowerH = max(120, geo.size.height - lowerY)

            ZStack(alignment: .topLeading) {
                Color.black.ignoresSafeArea()

                // Upper Half: Full-bleed Hero Showcase
                heroUpper(game: activeGame)
                    .frame(width: geo.size.width, height: upperH)
                    .clipped()

                // Lower Half: Thumb Console Deck
                deckLower
                    .frame(width: geo.size.width, height: lowerH)
                    .offset(y: lowerY)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func heroUpper(game: ConsoleGameItem?) -> some View {
        ZStack(alignment: .bottomLeading) {
            if let artURL = game?.heroArtURL ?? game?.iconURL {
                CachedFileImage(url: artURL, contentMode: .fill, maxPixelSize: 1280) {
                    GateColor.page
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            } else {
                GateColor.page
            }

            LinearGradient(
                colors: [Color.black.opacity(0.45), Color.clear, Color.black.opacity(0.88)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(spacing: 0) {
                HStack {
                    Image("BeamTitle")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 24)
                    Spacer()
                    Button("1-Screen", action: onDisableDualScreen)
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.5), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                Spacer()
            }

            if let game {
                HStack(alignment: .bottom, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let logoURL = game.logoURL {
                            CachedFileImage(url: logoURL, contentMode: .fit, maxPixelSize: 640) {
                                Text(game.name)
                                    .nxFont(.title2, weight: .heavy)
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: 260, maxHeight: 74, alignment: .leading)
                        } else {
                            Text(game.name)
                                .nxFont(.title2, weight: .heavy)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        HStack(spacing: 6) {
                            Text(game.isSwitch2 ? "Switch 2" : "Switch")
                                .nxFont(.caption2, weight: .bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((game.isSwitch2 ? IOSWidgetTheme.switchRed : GateColor.line).opacity(0.85), in: Capsule())
                            if !game.version.isEmpty {
                                Text(game.version)
                                    .nxFont(.caption2, weight: .semibold)
                                    .foregroundStyle(.white.opacity(0.85))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                            }
                        }
                    }
                    Spacer()
                    Button {
                        onPlayGame(game)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(IOSWidgetTheme.switchRed, in: Capsule())
                    }
                    .buttonStyle(NX18PressStyle())
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
    }

    private var deckLower: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(games) { g in
                        let selected = g.id == activeGame?.id
                        Button {
                            onSelectGame(g)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                CachedFileImage(url: g.iconURL ?? g.heroArtURL, contentMode: .fill, maxPixelSize: 256) {
                                    RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.08))
                                }
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(selected ? GateColor.line : Color.white.opacity(0.14), lineWidth: selected ? 2.5 : 1)
                                )
                                Text(g.name)
                                    .nxFont(.caption2, weight: selected ? .bold : .medium)
                                    .foregroundStyle(selected ? .white : .white.opacity(0.72))
                                    .lineLimit(1)
                                    .frame(width: 96, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 10) {
                quickButton("All", symbol: "square.grid.2x2.fill", action: onOpenAllGames)
                quickButton("Add", symbol: "plus.circle.fill", action: onOpenAddCart)
                quickButton("Stream", symbol: "dot.radiowaves.left.and.right", action: onOpenStream)
                quickButton("Friends", symbol: "person.2.fill", action: onOpenFriends)
                quickButton("Album", symbol: "photo.on.rectangle.angled", action: onOpenAlbum)
                quickButton("Settings", symbol: "gearshape.fill", action: onOpenSettings)
            }
            .padding(.horizontal, 14)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GateColor.page)
    }

    private func quickButton(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text(label)
                    .nxFont(.caption2, weight: .medium)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(NX18PressStyle())
    }
}

// MARK: - In-Game Beam Stream Duo Companion Deck

private enum BeamStreamDeckTab: String, CaseIterable, Identifiable {
    case gamepad = "Gamepad"
    case touch = "Touch"
    case vitals = "Vitals"
    case notes = "Notes"
    case dark = "Dark"
    var id: String { rawValue }
}

struct BeamStreamDuoDeckView: View {
    let client: BeamStreamClient
    let titleID: String
    let gameTitle: String
    var onToggleHUD: (() -> Void)? = nil
    let onOverview: () -> Void
    let onEndStream: () -> Void

    @State private var activeTab: BeamStreamDeckTab = .gamepad
    @State private var relativeMode = UserDefaults.standard.bool(forKey: "NX18DuoRelativeTrackpad")
    @State private var copiedJoinCode = false

    var body: some View {
        Group {
            if activeTab == .dark {
                DuoBlackoutView { activeTab = client.hasPhysicalController ? .touch : .gamepad }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        ForEach(BeamStreamDeckTab.allCases) { tab in
                            let selected = activeTab == tab
                            Button {
                                activeTab = tab
                            } label: {
                                Text(tab.rawValue)
                                    .nxFont(.caption2, weight: selected ? .bold : .medium)
                                    .foregroundStyle(selected ? MenuColor.text : MenuColor.muted)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(selected ? MenuColor.line.opacity(0.24) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(4)
                    .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Group {
                        switch activeTab {
                        case .gamepad: streamGamepadTab
                        case .touch: streamTouchTab
                        case .vitals: streamVitalsTab
                        case .notes: DuoNotesSketchView(titleID: titleID, gameTitle: gameTitle)
                        case .dark: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MenuColor.slab.ignoresSafeArea())
            }
        }
        .onAppear {
            activeTab = client.hasPhysicalController ? .touch : .gamepad
        }
        .onChange(of: activeTab) { oldTab, newTab in
            if oldTab == .gamepad && newTab != .gamepad {
                client.resetVirtualInput()
            }
            if oldTab == .touch && newTab != .touch {
                client.updateTouches([])
            }
        }
        .onChange(of: relativeMode) { _, val in
            UserDefaults.standard.set(val, forKey: "NX18DuoRelativeTrackpad")
        }
        .onDisappear {
            client.resetVirtualInput()
            client.updateTouches([])
        }
    }

    private var streamGamepadTab: some View {
        VStack(spacing: 6) {
            BeamStreamTouchGamepadView(
                isSeparatedDeck: true,
                showsTopMenuButton: false,
                onButtonsMask: { client.setVirtualButtonsMask($0) },
                onLeftStick: { x, y in client.setVirtualLeftStick(x: x, y: y) },
                onRightStick: { x, y in client.setVirtualRightStick(x: x, y: y) },
                onTapMenu: { onToggleHUD?() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 8) {
                if let onToggleHUD {
                    Button(action: onToggleHUD) {
                        Label("Menu", systemImage: "line.3.horizontal")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(MenuColor.text)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onOverview) {
                    Label("Overview", systemImage: "square.grid.2x2.fill")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(MenuColor.text)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: onEndStream) {
                    Label("End Stream", systemImage: "xmark.circle.fill")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(IOSWidgetTheme.coral, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var streamTouchTab: some View {
        VStack(spacing: 8) {
            HStack {
                Text(gameTitle)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(MenuColor.muted)
                    .lineLimit(1)
                Spacer()
                Button(relativeMode ? "Trackpad" : "Direct 1:1") {
                    relativeMode.toggle()
                    client.updateTouches([])
                }
                .nxFont(.caption2, weight: .bold)
                .foregroundStyle(MenuColor.line)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(MenuColor.line.opacity(0.18), in: Capsule())
            }

            DuoSharedTouchpad(relativeMode: $relativeMode) { pts in
                var touches: [BeamStreamTouchPoint] = []
                var i = 0
                while i + 2 < pts.count {
                    let id = UInt8(max(0, min(255, Int(pts[i]))))
                    touches.append(BeamStreamTouchPoint(id: id, x: pts[i + 1], y: pts[i + 2]))
                    i += 3
                }
                client.updateTouches(touches)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Button(action: onOverview) {
                    Label("Overview", systemImage: "square.grid.2x2.fill")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(MenuColor.text)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: onEndStream) {
                    Label("End Stream", systemImage: "xmark.circle.fill")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(IOSWidgetTheme.coral, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var streamVitalsTab: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                streamMetric("FPS", client.fpsText, .green)
                streamMetric("RTT", client.rttText, MenuColor.line)
                streamMetric("Decode", client.decodeText, .purple)
            }
            HStack(spacing: 6) {
                streamMetric("Jitter", client.jitterText, MenuColor.line)
                streamMetric("Loss", client.lossText, MenuColor.text)
                streamMetric("Queue", client.queueText, .orange)
            }
            HStack(spacing: 6) {
                streamMetric("Codec", client.codecLabel, MenuColor.line)
                streamMetric("Res", client.resolutionText, MenuColor.text)
                streamMetric("Stalls", "\(client.stallCount)", client.stallCount > 0 ? IOSWidgetTheme.coral : .green)
            }
            if let code = client.joinCode, !code.isEmpty {
                Button {
                    UIPasteboard.general.string = code
                    copiedJoinCode = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedJoinCode = false
                    }
                } label: {
                    HStack {
                        Text("GameShare P\(client.assignedPlayer + 1) · \(code)")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(.white)
                        Spacer()
                        Text(copiedJoinCode ? "Copied!" : "Copy Code")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(MenuColor.line)
                    }
                    .padding(10)
                    .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    private func streamMetric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).nxFont(.caption2).foregroundStyle(MenuColor.muted)
            Text(value).nxFont(.caption, weight: .bold).foregroundStyle(color).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
