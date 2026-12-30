// NX 18 Beam iOS & iPadOS 27 Friends Home Screen Widget: Switch 2 × Liquid Glass X3.0 aesthetic.
import AppIntents
import SwiftUI
import WidgetKit

struct IOSFriendsWidgetEntry: TimelineEntry {
    let date: Date
    let myDisplayName: String
    let myFriendCode: String
    let onlineCount: Int
    let inGameCount: Int
    let unreadTotal: Int
    let pendingRequestsCount: Int
    let friends: [IOSWidgetFriend]
    let showMyFriendCode: Bool
    let isPlaceholder: Bool
}

struct IOSFriendsWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> IOSFriendsWidgetEntry {
        Self.sampleEntry(showMyFriendCode: true)
    }

    func snapshot(for configuration: SelectIOSFriendsIntent, in context: Context) async -> IOSFriendsWidgetEntry {
        guard let snap = IOSWidgetStore.readFriends(), !snap.friends.isEmpty else {
            if context.isPreview {
                return Self.sampleEntry(showMyFriendCode: configuration.showMyFriendCode)
            }
            return Self.emptyEntry(from: IOSWidgetStore.readFriends(), config: configuration)
        }
        return Self.resolve(snapshot: snap, config: configuration)
    }

    func timeline(for configuration: SelectIOSFriendsIntent, in context: Context) async -> Timeline<IOSFriendsWidgetEntry> {
        let snap = IOSWidgetStore.readFriends()
        let entry: IOSFriendsWidgetEntry
        if let snap {
            entry = Self.resolve(snapshot: snap, config: configuration)
        } else {
            entry = Self.emptyEntry(from: nil, config: configuration)
        }
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: .now) ?? .now.addingTimeInterval(900)
        return Timeline(entries: [entry], policy: .after(next))
    }

    private static func emptyEntry(from snap: IOSWidgetFriendsSnapshot?, config: SelectIOSFriendsIntent) -> IOSFriendsWidgetEntry {
        IOSFriendsWidgetEntry(
            date: .now,
            myDisplayName: snap?.myDisplayName ?? "Player",
            myFriendCode: snap?.myFriendCode ?? "",
            onlineCount: 0,
            inGameCount: 0,
            unreadTotal: snap?.unreadTotal ?? 0,
            pendingRequestsCount: snap?.pendingRequestsCount ?? 0,
            friends: [],
            showMyFriendCode: config.showMyFriendCode,
            isPlaceholder: false
        )
    }

    private static func resolve(snapshot: IOSWidgetFriendsSnapshot, config: SelectIOSFriendsIntent) -> IOSFriendsWidgetEntry {
        let filtered: [IOSWidgetFriend]
        if let picked = config.selectedFriends, !picked.isEmpty {
            let byID = Dictionary(snapshot.friends.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let chosen = picked.compactMap { byID[$0.id] }
            filtered = chosen.isEmpty ? applyFilter(snapshot.friends, filter: config.filter) : chosen
        } else {
            filtered = applyFilter(snapshot.friends, filter: config.filter)
        }
        return IOSFriendsWidgetEntry(
            date: .now,
            myDisplayName: snapshot.myDisplayName,
            myFriendCode: snapshot.myFriendCode,
            onlineCount: snapshot.onlineCount,
            inGameCount: snapshot.inGameCount,
            unreadTotal: snapshot.unreadTotal,
            pendingRequestsCount: snapshot.pendingRequestsCount,
            friends: filtered,
            showMyFriendCode: config.showMyFriendCode,
            isPlaceholder: false
        )
    }

    private static func applyFilter(_ friends: [IOSWidgetFriend], filter: IOSFriendsWidgetFilter) -> [IOSWidgetFriend] {
        switch filter {
        case .all:
            return friends
        case .onlineOnly:
            return friends.filter { $0.presence != .offline }
        }
    }

    private static func sampleEntry(showMyFriendCode: Bool) -> IOSFriendsWidgetEntry {
        let samples: [IOSWidgetFriend] = [
            IOSWidgetFriend(id: "NX-4821-1094-7732", friendCode: "NX-4821-1094-7732", displayName: "Alex Rivera", initials: "AR", presence: .inGame, currentTitleID: "0400000000000001", currentGameName: "Mario Kart World", unreadCount: 2, lastSeen: .now),
            IOSWidgetFriend(id: "NX-9012-4431-5520", friendCode: "NX-9012-4431-5520", displayName: "Maya Chen", initials: "MC", presence: .inGame, currentTitleID: "0100000000000002", currentGameName: "Metroid Prime 4", unreadCount: 0, lastSeen: .now),
            IOSWidgetFriend(id: "NX-3305-8812-6149", friendCode: "NX-3305-8812-6149", displayName: "Kenji Sato", initials: "KS", presence: .online, currentTitleID: nil, currentGameName: nil, unreadCount: 1, lastSeen: .now),
            IOSWidgetFriend(id: "NX-7710-2048-3911", friendCode: "NX-7710-2048-3911", displayName: "Jordan Lee", initials: "JL", presence: .offline, currentTitleID: nil, currentGameName: nil, unreadCount: 0, lastSeen: .now.addingTimeInterval(-7200)),
        ]
        return IOSFriendsWidgetEntry(
            date: .now,
            myDisplayName: "Player",
            myFriendCode: "NX-1800-2027-0001",
            onlineCount: 3,
            inGameCount: 2,
            unreadTotal: 3,
            pendingRequestsCount: 0,
            friends: samples,
            showMyFriendCode: showMyFriendCode,
            isPlaceholder: true
        )
    }
}

private struct IOSFriendsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: IOSFriendsWidgetEntry

    private var theme: IOSWidgetTheme { IOSWidgetTheme(scheme: scheme, renderingMode: renderingMode) }
    private static let friendsRootURL = URL(string: "nx18beam://friends")!
    private static let onlineGreen = Color(red: 0x39 / 255.0, green: 0xD3 / 255.0, blue: 0x53 / 255.0)

    var body: some View {
        Group {
            if entry.friends.isEmpty {
                emptyState
            } else {
                switch family {
                case .systemSmall:
                    smallLayout
                case .systemMedium:
                    mediumLayout
                case .systemLarge:
                    largeLayout
                case .systemExtraLarge:
                    extraLargeLayout
                default:
                    mediumLayout
                }
            }
        }
        .padding(13)
        .containerBackground(for: .widget) {
            if theme.isFullColor {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    Circle()
                        .fill(IOSWidgetTheme.cyan.opacity(theme.isLight ? 0.16 : 0.22))
                        .frame(width: 220, height: 220)
                        .blur(radius: 50)
                        .offset(x: -70, y: -60)
                    Circle()
                        .fill(IOSWidgetTheme.violet.opacity(theme.isLight ? 0.14 : 0.20))
                        .frame(width: 220, height: 220)
                        .blur(radius: 52)
                        .offset(x: 80, y: 70)
                    LinearGradient(
                        stops: theme.isLight ? [
                            .init(color: Color.white.opacity(0.45), location: 0),
                            .init(color: Color.white.opacity(0.70), location: 1.0),
                        ] : [
                            .init(color: Color.black.opacity(0.24), location: 0),
                            .init(color: Color.black.opacity(0.62), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            } else {
                Color.clear
            }
        }
    }

    private var emptyState: some View {
        let content = VStack(spacing: 7) {
            header(compact: family == .systemSmall)
            Spacer(minLength: 2)
            ZStack {
                Circle()
                    .fill(theme.trayFill)
                    .frame(width: family == .systemSmall ? 36 : 44, height: family == .systemSmall ? 36 : 44)
                    .overlay(Circle().strokeBorder(theme.ringGradient, lineWidth: 1.6).widgetAccentable())
                Image(systemName: "person.2.fill")
                    .font(.system(size: family == .systemSmall ? 15 : 19, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .widgetAccentable()
            }
            Text("No friends yet")
                .font(IOSWidgetFont.font(family == .systemSmall ? 11.5 : 13, weight: .bold))
                .foregroundStyle(theme.primaryText)
            if entry.showMyFriendCode && !entry.myFriendCode.isEmpty && family != .systemSmall {
                Text(entry.myFriendCode)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.accent)
                    .widgetAccentable()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Capsule(style: .continuous).fill(theme.pillFill))
                    .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
            } else {
                Text("Open Friends Hub")
                    .font(IOSWidgetFont.font(10, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
            }
            Spacer(minLength: 2)
        }
        return Group {
            if family == .systemSmall {
                content.widgetURL(Self.friendsRootURL)
            } else {
                Link(destination: Self.friendsRootURL) { content }
            }
        }
    }

    private func header(compact: Bool = false) -> some View {
        HStack(spacing: 5) {
            WidgetNX18Mark(theme: theme, height: compact ? 14 : 16)
            if !compact {
                Text("FRIENDS")
                    .font(IOSWidgetFont.font(10.5, weight: .heavy))
                    .tracking(0.6)
                    .foregroundStyle(theme.primaryText)
            }
            Spacer(minLength: 4)
            if entry.unreadTotal > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "bubble.left.fill")
                        .font(.system(size: 7.5, weight: .bold))
                    Text(entry.unreadTotal > 99 ? "99+" : "\(entry.unreadTotal)")
                        .font(IOSWidgetFont.font(9, weight: .bold))
                        .monospacedDigit()
                }
                .foregroundStyle(theme.isFullColor ? .white : .primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(theme.isFullColor ? IOSWidgetTheme.coral : Color.primary.opacity(0.20))
                )
            }
            HStack(spacing: 3.5) {
                Circle()
                    .fill(theme.isFullColor ? (entry.onlineCount > 0 ? Self.onlineGreen : theme.secondaryText.opacity(0.5)) : .primary)
                    .frame(width: 6, height: 6)
                Text("\(entry.onlineCount)")
                    .font(IOSWidgetFont.font(9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.primaryText)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(theme.pillFill))
            .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
        }
    }

    private var identityBar: some View {
        Link(destination: Self.friendsRootURL) {
            HStack(spacing: 8) {
                Circle()
                    .fill(theme.pillFill)
                    .frame(width: 24, height: 24)
                    .overlay {
                        Text(initials(for: entry.myDisplayName))
                            .font(IOSWidgetFont.font(9.5, weight: .bold))
                            .foregroundStyle(theme.accent)
                            .widgetAccentable()
                    }
                    .overlay(Circle().strokeBorder(theme.ringGradient, lineWidth: 1.4).widgetAccentable())
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.myDisplayName)
                        .font(IOSWidgetFont.font(10.5, weight: .bold))
                        .foregroundStyle(theme.primaryText)
                        .lineLimit(1)
                    if entry.showMyFriendCode && !entry.myFriendCode.isEmpty {
                        Text(entry.myFriendCode)
                            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    } else {
                        Text("\(entry.inGameCount) in game · \(entry.onlineCount) online")
                            .font(IOSWidgetFont.font(8.5))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                Spacer(minLength: 4)
                if entry.pendingRequestsCount > 0 {
                    Text("\(entry.pendingRequestsCount) Req")
                        .font(IOSWidgetFont.font(8.5, weight: .bold))
                        .foregroundStyle(theme.accent)
                        .widgetAccentable()
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Capsule(style: .continuous).fill(theme.pillFill))
                        .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.trayFill))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.85))
        }
    }

    private var smallLayout: some View {
        let top = entry.friends[0]
        return VStack(alignment: .leading, spacing: 7) {
            header(compact: true)
            VStack(alignment: .leading, spacing: 5.5) {
                HStack(spacing: 8) {
                    friendAvatar(top, size: 32)
                    Spacer(minLength: 2)
                    if top.unreadCount > 0 {
                        unreadBadge(top.unreadCount)
                    }
                }
                Text(top.displayName)
                    .font(IOSWidgetFont.font(11.5, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                statusBadge(top, compact: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(theme.trayFill))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(top.presence == .inGame ? AnyShapeStyle(theme.ringGradient) : AnyShapeStyle(theme.hairline), lineWidth: top.presence == .inGame ? 1.8 : 0.9)
                    .widgetAccentable()
            )
            if entry.showMyFriendCode && !entry.myFriendCode.isEmpty {
                Text(entry.myFriendCode)
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .widgetURL(top.deepLinkURL ?? Self.friendsRootURL)
    }

    private var mediumLayout: some View {
        let shown = Array(entry.friends.prefix(4))
        let cols = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]
        return VStack(alignment: .leading, spacing: 7) {
            Link(destination: Self.friendsRootURL) { header() }
            LazyVGrid(columns: cols, spacing: 7) {
                ForEach(shown) { friend in
                    linked(friend) {
                        friendTile(friend)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var largeLayout: some View {
        let shown = Array(entry.friends.prefix(6))
        return VStack(alignment: .leading, spacing: 7) {
            Link(destination: Self.friendsRootURL) { header() }
            identityBar
            VStack(spacing: 6) {
                ForEach(shown) { friend in
                    linked(friend) {
                        friendRow(friend)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.trayFill))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
        }
    }

    private var extraLargeLayout: some View {
        let shown = Array(entry.friends.prefix(10))
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return VStack(alignment: .leading, spacing: 8) {
            Link(destination: Self.friendsRootURL) { header() }
            identityBar
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(shown) { friend in
                    linked(friend) {
                        friendRow(friend)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(theme.trayFill))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
        }
    }

    private func friendTile(_ friend: IOSWidgetFriend) -> some View {
        HStack(spacing: 6.5) {
            friendAvatar(friend, size: 28)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 4) {
                    Text(friend.displayName)
                        .font(IOSWidgetFont.font(10.5, weight: .bold))
                        .foregroundStyle(theme.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if friend.unreadCount > 0 {
                        unreadBadge(friend.unreadCount)
                    }
                }
                statusBadge(friend, compact: true)
            }
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 6.5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.trayFill))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(friend.presence == .inGame ? AnyShapeStyle(theme.ringGradient) : AnyShapeStyle(theme.tileBorder), lineWidth: friend.presence == .inGame ? 1.5 : 0.85)
                .widgetAccentable()
        )
    }

    private func friendRow(_ friend: IOSWidgetFriend) -> some View {
        HStack(spacing: 8.5) {
            friendAvatar(friend, size: 30)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(friend.displayName)
                    .font(IOSWidgetFont.font(11.5, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                statusBadge(friend, compact: false)
            }
            Spacer(minLength: 4)
            if friend.unreadCount > 0 {
                unreadBadge(friend.unreadCount)
            } else {
                Image(systemName: "bubble.left")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.secondaryText.opacity(0.8))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.pillFill.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
    }

    private func friendAvatar(_ friend: IOSWidgetFriend, size: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Circle()
                .fill(theme.pillFill)
                .frame(width: size, height: size)
                .overlay {
                    Text(friend.initials)
                        .font(IOSWidgetFont.font(size * 0.37, weight: .bold))
                        .foregroundStyle(friend.presence == .inGame ? theme.accent : theme.primaryText)
                        .widgetAccentable()
                }
                .overlay {
                    if friend.presence == .inGame {
                        Circle()
                            .strokeBorder(theme.ringGradient, lineWidth: 1.8)
                            .widgetAccentable()
                    } else {
                        Circle()
                            .strokeBorder(theme.tileBorder, lineWidth: 0.85)
                    }
                }
            Circle()
                .fill(presenceColor(friend.presence))
                .frame(width: size * 0.30, height: size * 0.30)
                .overlay(Circle().strokeBorder(theme.isLight ? Color.white : Color.black.opacity(0.8), lineWidth: 1.2))
                .widgetAccentable()
        }
    }

    private func statusBadge(_ friend: IOSWidgetFriend, compact: Bool) -> some View {
        HStack(spacing: 3.5) {
            if friend.presence == .inGame {
                WidgetGameCardGlyph(theme: theme)
                    .scaleEffect(compact ? 0.76 : 0.86)
            }
            Text(friend.statusLine)
                .font(IOSWidgetFont.font(compact ? 8.6 : 9.6, weight: friend.presence == .inGame ? .semibold : .regular))
                .foregroundStyle(friend.presence == .inGame ? theme.accent : (friend.presence == .online ? (theme.isFullColor ? Self.onlineGreen : .primary) : theme.secondaryText))
                .widgetAccentable()
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func unreadBadge(_ count: Int) -> some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(IOSWidgetFont.font(8.5, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(theme.isFullColor ? .white : .primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(theme.isFullColor ? IOSWidgetTheme.coral : Color.primary.opacity(0.22)))
    }

    private func presenceColor(_ presence: IOSWidgetFriendPresence) -> Color {
        guard theme.isFullColor else {
            return presence == .offline ? Color.primary.opacity(0.35) : .primary
        }
        switch presence {
        case .inGame: return IOSWidgetTheme.cyan
        case .online: return Self.onlineGreen
        case .offline: return Color.gray.opacity(0.55)
        }
    }

    private func initials(for name: String) -> String {
        let parts = name.split(separator: " ")
        if parts.count >= 2 {
            return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }

    @ViewBuilder
    private func linked<Content: View>(_ friend: IOSWidgetFriend, @ViewBuilder content: () -> Content) -> some View {
        if let url = friend.deepLinkURL {
            Link(destination: url) { content() }
        } else {
            content()
        }
    }
}

struct NX18IOSFriendsWidget: Widget {
    let kind: String = IOSWidgetStore.friendsWidgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectIOSFriendsIntent.self, provider: IOSFriendsWidgetProvider()) { entry in
            IOSFriendsWidgetView(entry: entry)
        }
        .configurationDisplayName("NX 18 Friends")
        .description("See which friends are online or in-game, check unread messages, and jump straight into Friends Hub.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
