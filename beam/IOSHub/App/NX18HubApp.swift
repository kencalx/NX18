// Lightweight NX 18 iOS Companion Hub app: hosts the NX18IOSWidget extension, relays nx18hub:// widget taps
// straight into standalone per-game nx18-<titleid>:// URL schemes without LSApplicationQueriesSchemes limits,
// and shows a pocket X3.0 shelf when opened directly.
import SwiftUI
import UIKit
import WidgetKit

@main
struct NX18HubApp: App {
    var body: some Scene {
        WindowGroup {
            PocketShelfView()
                .preferredColorScheme(.dark)
        }
    }
}

private struct PocketShelfView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: IOSWidgetSnapshot?
    @State private var needsRenewGameTitle: String?

    private let theme = IOSWidgetTheme(scheme: .dark, renderingMode: .fullColor)

    private var heroImage: UIImage? {
        guard let top = snapshot?.games.first else { return nil }
        if let f = top.heroArtFile, let url = IOSWidgetStore.heroArtURL(fileName: f), let img = UIImage(contentsOfFile: url.path) {
            return img
        }
        if let f = top.iconFile, let url = IOSWidgetStore.iconURL(fileName: f), let img = UIImage(contentsOfFile: url.path) {
            return img
        }
        return nil
    }

    var body: some View {
        ZStack {
            backgroundLayer
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    topBar

                    if let games = snapshot?.games, let top = games.first {
                        featuredSection(top)
                        if games.count > 1 {
                            shelfSection(Array(games.dropFirst()))
                        }
                    } else {
                        emptyCard
                    }

                    helpCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 32)
            }
        }
        .onAppear { reloadSnapshot() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reloadSnapshot() }
        }
        .onOpenURL { url in
            handleIncomingURL(url)
        }
        .alert(
            "Renew Required for Widget Launch",
            isPresented: Binding(
                get: { needsRenewGameTitle != nil },
                set: { if !$0 { needsRenewGameTitle = nil } }
            )
        ) {
            Button("OK", role: .cancel) { needsRenewGameTitle = nil }
        } message: {
            Text("To enable instant widget launch for \(needsRenewGameTitle ?? "this game"), click Renew once on that game in NX 18 Beam on your Mac.")
        }
    }

    private var backgroundLayer: some View {
        ZStack {
            Color(red: 0.05, green: 0.06, blue: 0.08).ignoresSafeArea()
            if let bg = heroImage {
                Image(uiImage: bg)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 44)
                    .opacity(0.32)
                    .scaleEffect(1.25)
                    .ignoresSafeArea()
            }
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.28), location: 0),
                    .init(color: Color.black.opacity(0.62), location: 0.5),
                    .init(color: Color.black.opacity(0.88), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            WidgetNX18Mark(theme: theme, height: 22)
            if let x3 = IOSWidgetTheme.x3MarkImage {
                Image(uiImage: x3)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 17)
            }
            Spacer()
            if let count = snapshot?.games.count {
                HStack(spacing: 5) {
                    Image(systemName: "square.grid.2x2.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                    Text("\(count)")
                        .font(IOSWidgetFont.font(12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.45)))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            }
        }
    }

    private func featuredSection(_ top: IOSWidgetGame) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                WidgetGameCardGlyph(theme: theme)
                Text(top.title)
                    .font(IOSWidgetFont.font(16, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
            }

            Button {
                openGame(top, directPlay: true)
            } label: {
                ZStack(alignment: .bottomLeading) {
                    Color.black.opacity(0.3)
                        .overlay {
                            if let art = heroImage {
                                Image(uiImage: art)
                                    .resizable()
                                    .interpolation(.high)
                                    .scaledToFill()
                            } else {
                                tileImage(top)
                            }
                        }
                        .clipped()

                    HStack(alignment: .bottom) {
                        Text(top.isSwitch2 ? "Switch 2" : "Switch")
                            .font(IOSWidgetFont.font(11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.56)))
                            .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                        Spacer()
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("Play")
                                .font(IOSWidgetFont.font(13, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule(style: .continuous).fill(IOSWidgetTheme.switchRed))
                    }
                    .padding(14)
                }
                .aspectRatio(16 / 10, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .strokeBorder(theme.ringGradient, lineWidth: 2.5)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func shelfSection(_ games: [IOSWidgetGame]) -> some View {
        let cols = [GridItem(.adaptive(minimum: 82, maximum: 110), spacing: 12)]
        return LazyVGrid(columns: cols, spacing: 14) {
            ForEach(games) { game in
                Button {
                    openGame(game, directPlay: false)
                } label: {
                    VStack(spacing: 6) {
                        tileImage(game)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                            }
                        Text(game.title)
                            .font(IOSWidgetFont.font(11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.36)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(theme.accent)
            Text("No NX 18 games synced yet")
                .font(IOSWidgetFont.font(16, weight: .semibold))
                .foregroundStyle(.white)
            Text("Install games on this device in NX 18 Beam, then tap Update Widget in Beam Settings → Widget.")
                .font(IOSWidgetFont.font(13))
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.36)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private var helpCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "plus.square.on.square")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(theme.accent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("Add the Home Screen Widget")
                    .font(IOSWidgetFont.font(13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Touch and hold your Home Screen, tap Edit → Add Widget → NX 18. Long-press the widget and choose Edit Widget to pin or reorder games.")
                    .font(IOSWidgetFont.font(12))
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.32)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
    }

    @ViewBuilder
    private func tileImage(_ game: IOSWidgetGame) -> some View {
        if let f = game.iconFile,
           let url = IOSWidgetStore.iconURL(fileName: f),
           let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                Image(systemName: "gamecontroller.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private func reloadSnapshot() {
        IOSWidgetStore.mirrorDocumentsToAppGroupIfNeeded()
        snapshot = IOSWidgetStore.read()
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "nx18hub" else { return }
        let action = url.host?.lowercased() ?? "launch"
        let titleID = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).uppercased()
        guard titleID.count == 16, titleID.allSatisfy(\.isHexDigit) else { return }
        let directPlay = action == "play"
        let knownTitle = snapshot?.games.first(where: { $0.titleID.uppercased() == titleID })?.title ?? titleID
        guard let target = URL(string: directPlay ? "nx18-\(titleID.lowercased())://game" : "nx18-\(titleID.lowercased())://") else { return }
        UIApplication.shared.open(target, options: [:]) { ok in
            if !ok {
                Task { @MainActor in
                    needsRenewGameTitle = knownTitle
                }
            }
        }
    }

    private func openGame(_ game: IOSWidgetGame, directPlay: Bool) {
        guard let target = game.directGameURL(directPlay: directPlay) else {
            needsRenewGameTitle = game.title
            return
        }
        UIApplication.shared.open(target, options: [:]) { ok in
            if !ok {
                Task { @MainActor in
                    needsRenewGameTitle = game.title
                }
            }
        }
    }
}
