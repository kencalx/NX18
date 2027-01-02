// Global ⌘K Quick Jump command palette for Mac Beam (Library and Beam Home).
// Fuzzy-searches games (Play / Load / Convert / Cart Designer / 3D Cart), Friends chats,
// tools, themes, and deep-linked Settings tabs.
import AppKit
import SwiftUI

struct BeamQuickJumpItem: Identifiable, Equatable, Sendable {
    enum Category: String, Sendable {
        case games = "Games"
        case friends = "Friends"
        case tools = "Tools & Settings"
    }

    enum Action: Equatable, Sendable {
        case playGame(UUID)
        case loadCartOnMac(UUID)
        case convertGameToNX(UUID)
        case openGamePage(UUID, GameDetailTab)
        case openCartDesigner(UUID)
        case openCart3D(UUID)
        case openFriendChat(String)
        case addGame
        case toggleHome
        case openFriends
        case openStorage
        case renewAll
        case openSettings(BeamSettingsTab)
        case setTheme(BeamTheme)
        case openHelp
    }

    let id: String
    let category: Category
    let title: String
    let subtitle: String
    let symbol: String
    let keywords: [String]
    let badge: String?
    let isPrimaryGame: Bool
    let action: Action

    init(
        id: String,
        category: Category,
        title: String,
        subtitle: String,
        symbol: String,
        keywords: [String] = [],
        badge: String? = nil,
        isPrimaryGame: Bool = false,
        action: Action
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.keywords = keywords
        self.badge = badge
        self.isPrimaryGame = isPrimaryGame
        self.action = action
    }
}

enum BeamQuickJumpBuilder {
    @MainActor static func buildItems(library: Library, social: SocialManager) -> [BeamQuickJumpItem] {
        var items: [BeamQuickJumpItem] = []

        let orderedGames = HomeShelf.order(library.games, installs: library.installs)
        for g in orderedGames {
            let hasMac = library.macApp(g.id) != nil
            let tid = g.identity?.titleId
            let baseKeywords = [g.title, tid ?? "", g.source.lastPathComponent, g.isVirtualCart ? "nx cart" : "archive"]

            let primaryAction: BeamQuickJumpItem.Action
            let subtitle: String
            let symbol: String
            let badge: String?
            if hasMac {
                primaryAction = .playGame(g.id)
                subtitle = "Play on this Mac"
                symbol = "play.circle.fill"
                badge = "Play"
            } else if g.isVirtualCart {
                primaryAction = .loadCartOnMac(g.id)
                subtitle = "Virtual Cart · Load on this Mac"
                symbol = "laptopcomputer.and.arrow.down"
                badge = ".NX"
            } else if g.canConvertToVirtualCart {
                primaryAction = .convertGameToNX(g.id)
                subtitle = "Convert \(g.sourceFormatBadge) to Playable .NX"
                symbol = "opticaldiscdrive.fill"
                badge = "Convert"
            } else {
                primaryAction = .openGamePage(g.id, .overview)
                subtitle = "Open Game Page"
                symbol = "rectangle.on.rectangle"
                badge = nil
            }

            items.append(BeamQuickJumpItem(
                id: "game.primary.\(g.id.uuidString)",
                category: .games,
                title: g.title,
                subtitle: subtitle,
                symbol: symbol,
                keywords: baseKeywords + ["play", "open", "launch", "load", "convert"],
                badge: badge,
                isPrimaryGame: true,
                action: primaryAction
            ))

            if g.isVirtualCart || g.identity != nil {
                items.append(BeamQuickJumpItem(
                    id: "game.design.\(g.id.uuidString)",
                    category: .games,
                    title: "Cart Designer — \(g.title)",
                    subtitle: "Customize label, banner, color & bottom code",
                    symbol: "paintbrush.fill",
                    keywords: baseKeywords + ["cart designer", "design", "label", "banner", "color", "export"],
                    action: .openCartDesigner(g.id)
                ))
                items.append(BeamQuickJumpItem(
                    id: "game.3d.\(g.id.uuidString)",
                    category: .games,
                    title: "3D Cart Showcase — \(g.title)",
                    subtitle: "Inspect and export 3D cartridge model",
                    symbol: "cube.transparent",
                    keywords: baseKeywords + ["3d", "showcase", "model", "cartridge", "ar"],
                    action: .openCart3D(g.id)
                ))
            }
        }

        for f in social.acceptedFriends {
            let status: String = switch f.presence {
            case .inGame:
                f.currentGameName.map { "Playing \($0)" } ?? "In-Game"
            case .online:
                "Online"
            case .offline:
                "Offline"
            }
            items.append(BeamQuickJumpItem(
                id: "friend.\(f.friendCode)",
                category: .friends,
                title: f.displayName,
                subtitle: "\(status) · \(f.friendCode)",
                symbol: "person.circle.fill",
                keywords: [f.displayName, f.friendCode, status, "friend", "chat", "message", "invite"],
                badge: f.unreadCount > 0 ? "\(f.unreadCount)" : (f.presence != .offline ? "Live" : nil),
                action: .openFriendChat(f.friendCode)
            ))
        }

        items.append(BeamQuickJumpItem(
            id: "tool.addGame",
            category: .tools,
            title: "Add a Game or .NX Cart…",
            subtitle: "Import .nx, .nsp, .xci, .nup, or dump folder",
            symbol: "plus.rectangle.on.folder",
            keywords: ["add", "import", "game", "nx", "nsp", "xci", "nup", "cart"],
            badge: "⌘O",
            action: .addGame
        ))

        items.append(BeamQuickJumpItem(
            id: "tool.toggleHome",
            category: .tools,
            title: library.showingHome ? "Show Library View" : "Open Beam Home",
            subtitle: library.showingHome ? "Return to split library sidebar" : "Full-screen console deck with controller support",
            symbol: library.showingHome ? "sidebar.left" : "gamecontroller.fill",
            keywords: ["home", "console", "library", "deck", "controller"],
            badge: "⌃⌘H",
            action: .toggleHome
        ))

        let unread = social.totalUnreadCount
        let online = social.onlineFriendsCount
        items.append(BeamQuickJumpItem(
            id: "tool.friends",
            category: .tools,
            title: "Friends Hub",
            subtitle: unread > 0 ? "\(unread) unread message(s)" : (online > 0 ? "\(online) friend(s) online" : "Messages, invites & friend codes"),
            symbol: "person.2.fill",
            keywords: ["friends", "social", "chat", "messages", "invites", "gamechat", "voice"],
            badge: unread > 0 ? "\(unread)" : nil,
            action: .openFriends
        ))

        items.append(BeamQuickJumpItem(
            id: "tool.storage",
            category: .tools,
            title: "Storage Manager",
            subtitle: "Inspect game files, build folders & cleanup",
            symbol: "internaldrive.fill",
            keywords: ["storage", "disk", "space", "clean", "cache", "trash"],
            action: .openStorage
        ))

        if library.renewDue(now: library.statusClock) {
            items.append(BeamQuickJumpItem(
                id: "tool.renewAll",
                category: .tools,
                title: "Renew All Expiring Installs",
                subtitle: "Refresh iPhone & iPad installs expiring within 2 days",
                symbol: "arrow.clockwise.circle.fill",
                keywords: ["renew", "refresh", "expire", "ios", "iphone", "ipad"],
                badge: "Due",
                action: .renewAll
            ))
        }

        let settingsItems: [(BeamSettingsTab, String, [String])] = [
            (.player, "Player profile, Mii Studio, 3D MiiModel assets, iCloud folder & appearance", ["settings", "player", "profile", "mii", "mii studio", "miimodel", "3d", "icloud", "sync", "avatar", "discord", "saves", "theme", "startup", "home"]),
            (.multiplayerLAN, "Beam Sync toggle & test, LAN / Wi-Fi, AWDL & ZeroTier rooms", ["settings", "multiplayer", "lan", "awdl", "p2p", "zerotier", "beam sync", "beam link", "test", "pair", "qr", "rooms", "radar"]),
            (.storageAmiibo, "Storage breakdown, build cache cleanup, build space & Amiibo Shelf", ["settings", "storage", "disk", "space", "clean", "cache", "build space", "amiibo", "bin", "shelf"]),
            (.statsDiagnostics, "Library & playtime stats, LAN/Bridge diagnostics & NX 18 toolchain", ["settings", "stats", "diagnostics", "playtime", "network", "toolchain", "setup", "developer", "logs"]),
            (.controlsAndGames, "Global controller mapping, default languages, mod sources & art key", ["settings", "controls", "languages", "mods", "sources", "art", "steamgriddb"]),
            (.iosAndSigning, "Install Beam for iOS, Desktop Widget, certificates (.p12) & prod.keys", ["settings", "ios", "iphone", "ipad", "widget", "signing", "certificate", "p12", "mobileprovision", "prod.keys", "keys", "team"]),
        ]
        for (tab, sub, kws) in settingsItems {
            items.append(BeamQuickJumpItem(
                id: "settings.\(tab.rawValue)",
                category: .tools,
                title: "Settings › \(tab.title)",
                subtitle: sub,
                symbol: tab.systemImage,
                keywords: kws,
                action: .openSettings(tab)
            ))
        }

        for t in BeamTheme.allCases {
            items.append(BeamQuickJumpItem(
                id: "theme.\(t.rawValue)",
                category: .tools,
                title: "Theme: \(t.title)",
                subtitle: t.subtitle,
                symbol: t.systemImage,
                keywords: ["theme", "appearance", "look", t.rawValue],
                badge: library.settings.theme == t ? "Active" : nil,
                action: .setTheme(t)
            ))
        }

        items.append(BeamQuickJumpItem(
            id: "tool.help",
            category: .tools,
            title: "NX 18 Beam Help",
            subtitle: "Searchable offline guide and troubleshooting",
            symbol: "questionmark.circle.fill",
            keywords: ["help", "guide", "manual", "docs", "troubleshoot"],
            badge: "⌘?",
            action: .openHelp
        ))

        return items
    }

    nonisolated static func filter(items: [BeamQuickJumpItem], query: String) -> [BeamQuickJumpItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let topGames = Array(items.filter { $0.category == .games && $0.isPrimaryGame }.prefix(4))
            let topFriends = Array(
                items.filter { $0.category == .friends }
                    .sorted { a, b in (a.badge != nil ? 0 : 1) < (b.badge != nil ? 0 : 1) }
                    .prefix(3)
            )
            let tools = items.filter { $0.category == .tools }
            return topGames + topFriends + tools
        }

        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return items }

        var scored: [(score: Int, index: Int, item: BeamQuickJumpItem)] = []
        for (idx, item) in items.enumerated() {
            let titleLower = item.title.lowercased()
            let subtitleLower = item.subtitle.lowercased()
            let keywordsLower = item.keywords.map { $0.lowercased() }.joined(separator: " ")
            let words = titleLower.split { !$0.isLetter && !$0.isNumber }.map(String.init)

            var totalScore = 0
            var allMatched = true
            for tok in tokens {
                if titleLower.hasPrefix(tok) {
                    totalScore += 100
                } else if words.contains(where: { $0.hasPrefix(tok) }) {
                    totalScore += 75
                } else if titleLower.contains(tok) {
                    totalScore += 50
                } else if keywordsLower.contains(tok) {
                    totalScore += 25
                } else if subtitleLower.contains(tok) {
                    totalScore += 15
                } else {
                    allMatched = false
                    break
                }
            }
            if allMatched {
                if item.isPrimaryGame { totalScore += 10 }
                scored.append((totalScore, idx, item))
            }
        }

        return scored
            .sorted { a, b in a.score != b.score ? a.score > b.score : a.index < b.index }
            .map(\.item)
    }
}

struct BeamQuickJumpSheet: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var searchFocused: Bool

    private var allItems: [BeamQuickJumpItem] {
        BeamQuickJumpBuilder.buildItems(library: library, social: SocialManager.shared)
    }

    private var results: [BeamQuickJumpItem] {
        BeamQuickJumpBuilder.filter(items: allItems, query: query)
    }

    var body: some View {
        let shown = results
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(NX18Palette.cyan)
                TextField("Jump to a game, friend, tool, or setting…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit {
                        if shown.indices.contains(selectedIndex) {
                            run(shown[selectedIndex])
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                Text("ESC")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            if shown.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No matches for \"\(query)\"")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(shown.enumerated()), id: \.element.id) { idx, item in
                                let isSelected = idx == selectedIndex
                                Button {
                                    run(item)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: item.symbol)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(isSelected ? .white : accentColor(for: item.category))
                                            .frame(width: 28, height: 28)
                                            .background(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .fill(isSelected ? Color.white.opacity(0.18) : accentColor(for: item.category).opacity(0.14))
                                            )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(isSelected ? .white : .primary)
                                                .lineLimit(1)
                                            Text(item.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(isSelected ? Color.white.opacity(0.8) : .secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        if let badge = item.badge {
                                            Text(badge)
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(isSelected ? .white : accentColor(for: item.category))
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 3)
                                                .background(
                                                    Capsule().fill(isSelected ? Color.white.opacity(0.22) : accentColor(for: item.category).opacity(0.14))
                                                )
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(isSelected ? NX18Palette.cyan.opacity(0.82) : .clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                                .onHover { inside in
                                    if inside { selectedIndex = idx }
                                }
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: selectedIndex) { _, next in
                        if shown.indices.contains(next) {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(shown[next].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 14) {
                Label("↑↓ Move", systemImage: "arrow.up.arrow.down")
                Label("↵ Run", systemImage: "return")
                Spacer()
                Text("\(shown.count) result\(shown.count == 1 ? "" : "s")")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .frame(width: 580, height: 440)
        .background(.ultraThinMaterial)
        .onAppear {
            if !library.quickJumpInitialQuery.isEmpty {
                query = library.quickJumpInitialQuery
                library.quickJumpInitialQuery = ""
            }
            searchFocused = true
            selectedIndex = 0
            placeCaretAtEnd()
        }
        .onChange(of: library.quickJumpInitialQuery) { _, pending in
            guard !pending.isEmpty else { return }
            query += pending
            library.quickJumpInitialQuery = ""
            placeCaretAtEnd()
        }
        .onDisappear {
            library.quickJumpInitialQuery = ""
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            guard !shown.isEmpty else { return .ignored }
            selectedIndex = min(selectedIndex + 1, shown.count - 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !shown.isEmpty else { return .ignored }
            selectedIndex = max(selectedIndex - 1, 0)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func placeCaretAtEnd() {
        let collapseSelection = {
            guard !query.isEmpty,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                  editor.selectedRange().length > 0 else {
                return
            }
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        }
        DispatchQueue.main.async(execute: collapseSelection)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: collapseSelection)
    }

    private func accentColor(for category: BeamQuickJumpItem.Category) -> Color {
        switch category {
        case .games: NX18Palette.cyan
        case .friends: NX18Palette.coral
        case .tools: .secondary
        }
    }

    private func run(_ item: BeamQuickJumpItem) {
        dismiss()
        switch item.action {
        case .playGame(let id):
            library.play(id)
        case .loadCartOnMac(let id):
            VirtualCartManager.shared.loadCartOnMac(gameID: id, library: library, mountMode: .virtual, version: nil)
        case .convertGameToNX(let id):
            VirtualCartManager.shared.convertGameToVirtualCart(gameID: id, library: library)
        case .openGamePage(let id, let tab):
            library.openPage(id, tab: tab)
        case .openCartDesigner(let id):
            library.cartDesignerRequest = id
        case .openCart3D(let id):
            library.cart3DRequest = id
        case .openFriendChat(let code):
            SocialManager.shared.requestedConversationCode = code
            openWindow(id: "friends")
            NSApp.activate(ignoringOtherApps: true)
        case .addGame:
            NotificationCenter.default.post(name: .beamAddGame, object: nil)
        case .toggleHome:
            library.showingHome.toggle()
        case .openFriends:
            openWindow(id: "friends")
            NSApp.activate(ignoringOtherApps: true)
        case .openStorage:
            openWindow(id: "storage")
            NSApp.activate(ignoringOtherApps: true)
        case .renewAll:
            library.renewAll()
        case .openSettings(let tab):
            library.requestedSettingsTab = tab
            openSettings()
        case .setTheme(let theme):
            settings.theme = theme
        case .openHelp:
            openWindow(id: "help")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
