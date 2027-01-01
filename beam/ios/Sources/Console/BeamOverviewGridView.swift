// All-Games Grid Overview for NX 18 Beam for iOS Console Mode.
// Displays all installed Beam Virtual Cartridges in an adaptive 16:9 Switch 2 Gate art grid;
// tapping any card glides directly to that game's full-screen Game Page.
import SwiftUI
import UIKit

enum BeamGridSortMode: String, CaseIterable, Identifiable {
    case recent = "Recently Played"
    case title = "Title"
    case switch2 = "Switch 2 First"
    case size = "Size"

    var id: String { rawValue }
}

enum BeamOverviewDisplayStyle: String, CaseIterable, Identifiable {
    case cartridges
    case posters

    var id: String { rawValue }
    var symbol: String { self == .cartridges ? "sdcard.fill" : "rectangle.grid.2x2.fill" }
    var label: String { self == .cartridges ? "Carts" : "Posters" }
}

struct BeamOverviewGridView: View {
    let games: [ConsoleGameItem]
    let selectedGameID: String?
    var backdropArtwork: LauncherArtwork? = nil
    let onSelectGame: (ConsoleGameItem) -> Void
    let onPlayGame: (ConsoleGameItem) -> Void
    let onManageGame: (ConsoleGameItem) -> Void
    let onDeleteGame: (ConsoleGameItem, Bool) -> Void
    let onOpenAddCart: () -> Void
    var onOpenStream: (() -> Void)? = nil
    let onOpenFriends: () -> Void
    let onOpenAlbum: () -> Void
    let onOpenSettings: () -> Void
    var onOpenQuickHub: (() -> Void)? = nil
    var onDesignChanged: ((ConsoleGameItem) -> Void)? = nil
    var onRefresh: (() async -> Void)? = nil
    let onClose: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject private var profile = NX18Profile.shared
    @AppStorage("nx18.overview.displayStyle") private var displayStyleRaw: String = BeamOverviewDisplayStyle.cartridges.rawValue
    @State private var searchText: String = ""
    @State private var sortMode: BeamGridSortMode = .recent
    @State private var pendingDeleteGame: ConsoleGameItem?
    @State private var designerGame: ConsoleGameItem?
    @State private var showcaseGame: ConsoleGameItem?
    @State private var pendingDesignerGame: ConsoleGameItem?
    @State private var exportedCartImageURL: URL?
    @State private var designRevision: Int = 0
    @State private var designsByTID: [String: VirtualCartDesign] = [:]
    @State private var playMinutesByTID: [String: Double] = [:]
    @State private var focusedIndex: Int = 0
    @State private var headerFocusID: String? = nil
    @State private var toolsChipExpanded: Bool = false
    @State private var toolsAlwaysExpanded: Bool = false
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var currentCols: Int = 3

    private var displayStyle: BeamOverviewDisplayStyle {
        BeamOverviewDisplayStyle(rawValue: displayStyleRaw) ?? .cartridges
    }

    private var filteredGames: [ConsoleGameItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = query.isEmpty ? games : games.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.titleID.localizedCaseInsensitiveContains(query)
        }
        switch sortMode {
        case .recent:
            return base.sorted { lhs, rhs in
                let ld = lhs.lastPlayed ?? lhs.installedAt ?? .distantPast
                let rd = rhs.lastPlayed ?? rhs.installedAt ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        case .title:
            return base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .switch2:
            return base.sorted { lhs, rhs in
                if lhs.isSwitch2 != rhs.isSwitch2 { return lhs.isSwitch2 && !rhs.isSwitch2 }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        case .size:
            return base.sorted { lhs, rhs in
                if lhs.storage.totalBytes != rhs.storage.totalBytes {
                    return lhs.storage.totalBytes > rhs.storage.totalBytes
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private func columnCount(for width: CGFloat) -> Int {
        if displayStyle == .cartridges {
            if width >= 960 { return 5 }
            if width >= 680 { return 4 }
            return 3
        }
        if width >= 960 { return 4 }
        if width >= 560 { return 3 }
        return 2
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 560
            let hPad: CGFloat = wide ? 24 : 16
            let cols = columnCount(for: geo.size.width)
            let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: cols)

            ZStack {
                gridBackdrop.ignoresSafeArea()

                VStack(spacing: 0) {
                    headerBar(wide: wide, availableWidth: geo.size.width)
                        .padding(.horizontal, hPad)
                        .padding(.top, 12)
                        .padding(.bottom, 10)

                    searchAndSortBar
                        .padding(.horizontal, hPad)
                        .padding(.bottom, 10)

                    if filteredGames.isEmpty {
                        emptySearchState
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVGrid(columns: gridColumns, spacing: 18) {
                                    ForEach(Array(filteredGames.enumerated()), id: \.element.id) { idx, game in
                                        overviewCard(game, isPadFocused: padActive && focusedIndex == idx)
                                            .id(game.id)
                                    }
                                }
                                .padding(.horizontal, hPad)
                                .padding(.top, 8)
                                .padding(.bottom, 28)
                            }
                            .refreshable {
                                await onRefresh?()
                            }
                            .onChange(of: focusedIndex) { _, newIdx in
                                guard padActive, filteredGames.indices.contains(newIdx) else { return }
                                withAnimation(.easeOut(duration: 0.16)) {
                                    proxy.scrollTo(filteredGames[newIdx].id, anchor: .center)
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                currentCols = cols
                toolsAlwaysExpanded = wide
                if let sel = selectedGameID, let idx = filteredGames.firstIndex(where: { $0.id == sel }) {
                    focusedIndex = idx
                }
                padToken = BeamConsoleGamepad.shared.pushHandler { action in
                    handlePadAction(action)
                }
            }
            .onChange(of: wide) { _, nextWide in
                toolsAlwaysExpanded = nextWide
            }
            .onChange(of: cols) { _, nextCols in
                currentCols = nextCols
            }
            .onChange(of: filteredGames.count) { _, count in
                if count == 0 { focusedIndex = 0 }
                else if focusedIndex >= count { focusedIndex = count - 1 }
            }
            .onDisappear {
                if let token = padToken {
                    BeamConsoleGamepad.shared.popHandler(token)
                    padToken = nil
                }
            }
        }
        .task(id: games.map(\.titleID)) {
            let tids = games.map(\.titleID)
            let loaded = await Task.detached(priority: .utility) { () -> [String: Double] in
                var map: [String: Double] = [:]
                for tid in tids {
                    let mins = PlayRecord.read(PlayRecord.defaultURL(forTitleID: tid)).totalMinutes
                    if mins >= 1 { map[tid.uppercased()] = mins }
                }
                return map
            }.value
            playMinutesByTID = loaded
        }
        .task(id: "\(games.map(\.titleID).joined(separator: ","))|\(designRevision)") {
            let entries: [(String, URL?, Bool)] = games.map { ($0.titleID.uppercased(), $0.directoryURL, $0.isSwitch2) }
            let loaded = await Task.detached(priority: .utility) { () -> [String: VirtualCartDesign] in
                var map: [String: VirtualCartDesign] = [:]
                map.reserveCapacity(entries.count)
                for (tid, dir, isSwitch2) in entries {
                    map[tid] = VirtualCartDesignStore.load(gameDir: dir, titleID: tid, isSwitch2: isSwitch2)
                }
                return map
            }.value
            designsByTID = loaded
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(NX18Appearance.current.scheme)
        .confirmationDialog(
            pendingDeleteGame.map { "Remove \($0.name)?" } ?? "Remove Cartridge?",
            isPresented: Binding(
                get: { pendingDeleteGame != nil },
                set: { if !$0 { pendingDeleteGame = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteGame
        ) { game in
            Button("Remove Cartridge (Keep Saves)", role: .destructive) {
                onDeleteGame(game, true)
                pendingDeleteGame = nil
            }
            Button("Delete Everything Including Saves", role: .destructive) {
                onDeleteGame(game, false)
                pendingDeleteGame = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteGame = nil
            }
        } message: { _ in
            Text("You can reinstall this game from your Virtual Cart (.nx) or Mac Beam at any time.")
        }
        .sheet(item: $designerGame) { game in
            VirtualCartDesignerSheet(game: game) {
                designRevision += 1
                onDesignChanged?(game)
            }
        }
        .sheet(item: $showcaseGame, onDismiss: {
            if let next = pendingDesignerGame {
                pendingDesignerGame = nil
                designerGame = next
            }
        }) { game in
            VirtualCart3DShowcaseSheet(
                game: game,
                revision: designRevision,
                onEditDesign: {
                    pendingDesignerGame = game
                    showcaseGame = nil
                }
            )
        }
        .sheet(isPresented: Binding(
            get: { exportedCartImageURL != nil },
            set: { if !$0 { exportedCartImageURL = nil } }
        )) {
            if let url = exportedCartImageURL {
                BeamActivityShareSheet(items: [url])
            }
        }
    }

    private var overviewToolItems: [Switch2ToolChipItem] {
        var items: [Switch2ToolChipItem] = [
            Switch2ToolChipItem(id: "tool.add", systemImage: "plus", title: "Add Cart", accessibilityLabel: "Add or Build Virtual Cart", action: onOpenAddCart)
        ]
        if let onOpenStream {
            items.append(Switch2ToolChipItem(id: "tool.stream", systemImage: "play.display", title: "Stream", accessibilityLabel: "Beam Stream", action: onOpenStream))
        }
        items.append(Switch2ToolChipItem(id: "tool.album", systemImage: "photo.on.rectangle.angled", title: "Album", accessibilityLabel: "Captures Album", action: onOpenAlbum))
        items.append(Switch2ToolChipItem(id: "tool.settings", systemImage: "gearshape.fill", title: "Settings", accessibilityLabel: "System Settings", action: onOpenSettings))
        if let onOpenQuickHub {
            items.append(Switch2ToolChipItem(id: "tool.search", systemImage: "magnifyingglass", title: "Search", accessibilityLabel: "Quick Jump", action: onOpenQuickHub))
        }
        return items
    }

    private var hasExternalRefresh: Bool {
        games.contains(where: { $0.isExternalNX && !$0.isExternalNXConnected }) && onRefresh != nil
    }

    private var topHeaderFocusIDs: [String] {
        var ids = ["profile"]
        if hasExternalRefresh { ids.append("refresh") }
        ids.append("friends")
        if toolsAlwaysExpanded || toolsChipExpanded {
            ids.append(contentsOf: overviewToolItems.map(\.id))
        } else {
            ids.append("tools.collapsed")
        }
        ids.append("close")
        return ids
    }

    private var subHeaderFocusIDs: [String] { ["style", "sort"] }

    private var hasChildModalOpen: Bool {
        designerGame != nil || showcaseGame != nil || pendingDeleteGame != nil || exportedCartImageURL != nil
    }

    private func headerBar(wide: Bool, availableWidth: CGFloat) -> some View {
        let activeHeader = padActive ? headerFocusID : nil
        let expandAlways = availableWidth >= 560

        func makeHeaderRow(showToolLabels: Bool) -> some View {
            HStack(spacing: 10) {
                Button(action: onOpenSettings) {
                    NX18ProfilePictureView(
                        version: profile.pictureVersion,
                        has: profile.hasPicture,
                        url: profile.pictureURL
                    )
                    .frame(width: 36, height: 36)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1.5))
                    .beamControllerCircleFocus(activeHeader == "profile")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Profile and System Settings")

                HStack(spacing: 8) {
                    Text("All Games")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Text("\(games.count)")
                        .nxFont(.caption, weight: .bold)
                        .monospacedDigit()
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if games.contains(where: { $0.isExternalNX && !$0.isExternalNXConnected }), let onRefresh {
                        headerPill(title: wide ? "Refresh" : nil, systemImage: "arrow.clockwise") {
                            Task { await onRefresh() }
                        }
                        .beamControllerCapsuleFocus(activeHeader == "refresh")
                        .accessibilityLabel("Refresh External Drives")
                    }
                    friendsHeaderPill(wide: wide)
                        .beamControllerCapsuleFocus(activeHeader == "friends")
                    Switch2CollapsibleToolsChip(
                        items: overviewToolItems,
                        isExpanded: $toolsChipExpanded,
                        pillHeight: 36,
                        iconSize: 13.5,
                        showLabels: showToolLabels,
                        alwaysExpanded: expandAlways,
                        focusedItemID: activeHeader,
                        collapsedFocused: activeHeader == "tools.collapsed"
                    )
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 36, height: 36)
                            .nx18Surface(Circle(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
                            .beamControllerCircleFocus(activeHeader == "close")
                            .contentShape(Circle())
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Close All Games")
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }

        return Group {
            if expandAlways {
                ViewThatFits(in: .horizontal) {
                    makeHeaderRow(showToolLabels: true)
                    makeHeaderRow(showToolLabels: false)
                }
                .frame(maxWidth: .infinity)
            } else {
                makeHeaderRow(showToolLabels: false)
            }
        }
    }

    @ViewBuilder
    private var gridBackdrop: some View {
        if NX18Appearance.current.isImmersive {
            GeometryReader { bg in
                ZStack {
                    NX18PageColor.page(tint: backdropArtwork?.tint)
                    if let wash = backdropArtwork?.wash {
                        Image(uiImage: wash)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: bg.size.width, height: bg.size.height)
                            .clipped()
                            .opacity(0.68)
                    }
                    Color.black.opacity(0.32)
                }
                .frame(width: bg.size.width, height: bg.size.height)
                .clipped()
            }
        } else {
            GateColor.page
        }
    }

    private func friendsHeaderPill(wide: Bool) -> some View {
        let social = ConsoleSocialManager.shared
        let unread = social.totalUnreadCount
        let online = social.onlineFriendsCount
        return Button(action: onOpenFriends) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                if wide {
                    Text("Friends")
                        .nxFont(.caption, weight: .semibold)
                }
            }
            .foregroundStyle(GateColor.text)
            .padding(.horizontal, wide ? 12 : 10)
            .frame(height: 36)
            .nx18Surface(Capsule(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
            .overlay(alignment: .topTrailing) {
                if unread > 0 {
                    Text(unread > 9 ? "9+" : "\(unread)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(IOSWidgetTheme.coral))
                        .offset(x: 6, y: -5)
                } else if online > 0 {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 1))
                        .offset(x: 2, y: -2)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel(unread > 0 ? "Friends (\(unread) unread)" : "Friends")
    }

    private func headerPill(title: String?, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 13.5, weight: .semibold))
                if let title {
                    Text(title)
                        .nxFont(.caption, weight: .semibold)
                }
            }
            .foregroundStyle(GateColor.text)
            .padding(.horizontal, title == nil ? 10 : 12)
            .frame(height: 36)
            .nx18Surface(Capsule(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
            .contentShape(Capsule())
        }
        .buttonStyle(NX18PressStyle())
    }

    private var searchAndSortBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(GateColor.muted)
                TextField("Filter games…", text: $searchText)
                    .nxFont(.subheadline)
                    .foregroundStyle(GateColor.text)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(GateColor.muted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.slab.opacity(0.78)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))

            HStack(spacing: 4) {
                ForEach(BeamOverviewDisplayStyle.allCases) { style in
                    let active = displayStyle == style
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            displayStyleRaw = style.rawValue
                        }
                    } label: {
                        Image(systemName: style.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(active ? GateColor.ink : GateColor.muted)
                            .frame(width: 30, height: 28)
                            .background(Capsule().fill(active ? GateColor.chosen : .clear))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(style.label)
                }
            }
            .padding(4)
            .background(Capsule().fill(GateColor.slab.opacity(0.78)))
            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
            .beamControllerCapsuleFocus(padActive && headerFocusID == "style")

            Menu {
                ForEach(BeamGridSortMode.allCases) { mode in
                    Button {
                        sortMode = mode
                    } label: {
                        if sortMode == mode {
                            Label(mode.rawValue, systemImage: "checkmark")
                        } else {
                            Text(mode.rawValue)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                    Text(sortMode.rawValue)
                        .nxFont(.caption, weight: .semibold)
                        .lineLimit(1)
                }
                .foregroundStyle(GateColor.text)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.slab.opacity(0.78)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                .beamControllerFocus(padActive && headerFocusID == "sort", cornerRadius: 12)
            }
        }
    }

    private func cycleSort(by delta: Int) {
        let all = BeamGridSortMode.allCases
        if let cur = all.firstIndex(of: sortMode) {
            sortMode = all[(cur + delta + all.count) % all.count]
        }
    }

    private func toggleDisplayStyle() {
        withAnimation(.easeInOut(duration: 0.18)) {
            displayStyleRaw = (displayStyle == .cartridges ? BeamOverviewDisplayStyle.posters : .cartridges).rawValue
        }
    }

    private func activateHeader(_ id: String) {
        switch id {
        case "profile": onOpenSettings()
        case "friends": onOpenFriends()
        case "tools.collapsed":
            let tools = overviewToolItems
            if !tools.isEmpty {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = true }
                headerFocusID = tools[0].id
            }
        case "refresh":
            if let onRefresh { Task { await onRefresh() } }
        case "style": toggleDisplayStyle()
        case "sort": cycleSort(by: 1)
        case "close": onClose()
        default:
            if let tool = overviewToolItems.first(where: { $0.id == id }) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = false }
                tool.action()
            }
        }
    }

    private func handlePadAction(_ action: BeamPadAction) {
        if hasChildModalOpen {
            if action == .cancel {
                if pendingDeleteGame != nil { pendingDeleteGame = nil }
                else if exportedCartImageURL != nil { exportedCartImageURL = nil }
                else if showcaseGame != nil { showcaseGame = nil }
                else if designerGame != nil { designerGame = nil }
            }
            return
        }

        let items = filteredGames
        let cols = max(1, currentCols)
        let topIDs = topHeaderFocusIDs
        let subIDs = subHeaderFocusIDs

        switch action {
        case .cancel:
            if !toolsAlwaysExpanded && toolsChipExpanded {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = false }
                if headerFocusID?.hasPrefix("tool.") == true { headerFocusID = "friends" }
            } else {
                onClose()
            }
            return
        case .shoulderLeft:
            cycleSort(by: -1)
            return
        case .shoulderRight:
            cycleSort(by: 1)
            return
        case .actionY:
            cycleSort(by: 1)
            return
        default:
            break
        }

        if let hID = headerFocusID {
            let inSubRow = subIDs.contains(hID)
            let rowIDs = inSubRow ? subIDs : topIDs
            let cur = rowIDs.firstIndex(of: hID) ?? 0
            switch action {
            case .left:
                let nextID = rowIDs[max(0, cur - 1)]
                if !toolsAlwaysExpanded && !nextID.hasPrefix("tool.") && toolsChipExpanded {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = false }
                }
                headerFocusID = nextID
            case .right:
                let nextID = rowIDs[min(rowIDs.count - 1, cur + 1)]
                if nextID == "tools.collapsed" {
                    let tools = overviewToolItems
                    if !tools.isEmpty {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = true }
                        headerFocusID = tools[0].id
                    } else {
                        headerFocusID = nextID
                    }
                } else {
                    if !toolsAlwaysExpanded && !nextID.hasPrefix("tool.") && toolsChipExpanded {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = false }
                    }
                    headerFocusID = nextID
                }
            case .up:
                if inSubRow {
                    headerFocusID = "friends"
                }
            case .down:
                if !toolsAlwaysExpanded && toolsChipExpanded {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { toolsChipExpanded = false }
                }
                if !inSubRow {
                    headerFocusID = "style"
                } else if !items.isEmpty {
                    headerFocusID = nil
                    padActive = true
                    focusedIndex = min(focusedIndex, items.count - 1)
                }
            case .confirm:
                activateHeader(hID)
            default:
                break
            }
            return
        }

        switch action {
        case .left:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = max(0, focusedIndex - 1)
        case .right:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = min(items.count - 1, focusedIndex + 1)
        case .up:
            padActive = true
            if items.isEmpty || focusedIndex < cols {
                headerFocusID = "style"
            } else {
                focusedIndex = max(0, focusedIndex - cols)
            }
        case .down:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = min(items.count - 1, focusedIndex + cols)
        case .confirm:
            guard items.indices.contains(focusedIndex) else { return }
            onSelectGame(items[focusedIndex])
        case .actionX:
            guard items.indices.contains(focusedIndex) else { return }
            onManageGame(items[focusedIndex])
        case .menu:
            guard items.indices.contains(focusedIndex) else { return }
            onPlayGame(items[focusedIndex])
        default:
            break
        }
    }

    private func overviewCard(_ game: ConsoleGameItem, isPadFocused: Bool) -> some View {
        let isSelected = game.id == selectedGameID || isPadFocused
        let playSummary: String? = playMinutesByTID[game.titleID.uppercased()].map {
            PlayRecordText.duration(minutes: $0)
        }
        let verLabel = CartridgeLibrary.formattedVersion(game.version, fallback: game.nxActiveVersion)
        let metaLine: String = {
            var parts = [verLabel, game.formattedSize]
            if game.dlcCount > 0 {
                parts.append("\(game.dlcCount) DLC\(game.dlcCount == 1 ? "" : "s")")
            }
            return parts.joined(separator: " · ")
        }()

        return Button {
            onSelectGame(game)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                if displayStyle == .cartridges {
                    let design = designsByTID[game.titleID.uppercased()]
                        ?? .defaultDesign(titleID: game.titleID, isSwitch2: game.isSwitch2)
                    VirtualCartCardView(game: game, design: design, revision: designRevision)
                        .overlay(alignment: .topTrailing) {
                            if !game.isReadyForDirectPlay {
                                Text("Activate")
                                    .nxFont(.caption2, weight: .bold)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.orange.opacity(0.95)))
                                    .padding(6)
                            } else if game.isExternalNX {
                                Image(systemName: game.isExternalNXConnected ? "externaldrive.fill" : "externaldrive.badge.xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(Circle().fill((game.isExternalNXConnected ? Color.black.opacity(0.65) : Color.orange.opacity(0.95))))
                                    .padding(6)
                            }
                        }
                        .overlay {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                    .padding(-4)
                            }
                        }
                        .shadow(color: Color.black.opacity(0.36), radius: 10, y: 5)
                } else {
                    Color.clear
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            CachedFileImage(url: game.heroArtURL ?? game.iconURL, contentMode: .fill) {
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.08, green: 0.16, blue: 0.34),
                                        Color(red: 0.15, green: 0.38, blue: 0.62),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            }
                        }
                        .overlay {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.42),
                                    .init(color: Color.black.opacity(0.68), location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                        .overlay {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    if game.isExternalNX {
                                        Label(
                                            game.isExternalNXConnected ? "External" : "Drive Unplugged",
                                            systemImage: game.isExternalNXConnected ? "externaldrive.fill" : "externaldrive.badge.xmark"
                                        )
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill((game.isExternalNXConnected ? Color.black.opacity(0.55) : Color.orange.opacity(0.92))))
                                    }
                                    Spacer()
                                    if !game.isReadyForDirectPlay {
                                        Text("Activate")
                                            .nxFont(.caption2, weight: .bold)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.orange.opacity(0.9)))
                                    } else if let playSummary {
                                        Text(playSummary)
                                            .nxFont(.caption2, weight: .semibold)
                                            .foregroundStyle(.white.opacity(0.92))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.black.opacity(0.55)))
                                    }
                                }
                                .padding(8)

                                Spacer(minLength: 0)

                                HStack(alignment: .bottom, spacing: 8) {
                                    if let logoURL = game.logoURL {
                                        CachedFileImage(url: logoURL, contentMode: .fit) {
                                            EmptyView()
                                        }
                                        .frame(maxWidth: 130, maxHeight: 38, alignment: .leading)
                                        .shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                                    }
                                    Spacer(minLength: 4)
                                    Text(game.isSwitch2 ? "SW2" : "SW1")
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(game.isSwitch2 ? IOSWidgetTheme.switchRed : Color.white.opacity(0.24))
                                        )
                                }
                                .padding(9)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                    .padding(-2)
                            } else {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                            }
                        }
                        .shadow(color: Color.black.opacity(0.28), radius: 10, y: 4)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(game.name)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(isSelected ? GateColor.line : GateColor.text)
                        .lineLimit(1)
                    Text(metaLine)
                        .nxFont(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }
        }
        .buttonStyle(NX18PressStyle())
        .contextMenu {
            Button {
                onPlayGame(game)
            } label: {
                Label(game.isReadyForDirectPlay ? "Play Now" : "Activate & Play", systemImage: "play.fill")
            }
            Button {
                onSelectGame(game)
            } label: {
                Label("Open Game Page", systemImage: "rectangle.portrait.and.arrow.right")
            }
            Button {
                showcaseGame = game
            } label: {
                Label("Inspect 3D / AR Cart…", systemImage: "arkit")
            }
            Button {
                designerGame = game
            } label: {
                Label("Design Virtual Cart…", systemImage: "paintpalette.fill")
            }
            Menu {
                Button {
                    let d = VirtualCartDesignStore.load(gameDir: game.directoryURL, titleID: game.titleID, isSwitch2: game.isSwitch2)
                    exportedCartImageURL = try? VirtualCartDesignStore.exportCartImage(game: game, design: d, style: .transparentPNG)
                } label: {
                    Label("Transparent PNG", systemImage: "square.dashed")
                }
                Button {
                    let d = VirtualCartDesignStore.load(gameDir: game.directoryURL, titleID: game.titleID, isSwitch2: game.isSwitch2)
                    exportedCartImageURL = try? VirtualCartDesignStore.exportCartImage(game: game, design: d, style: .squareIconCard)
                } label: {
                    Label("1024×1024 Icon Card", systemImage: "square.fill")
                }
                Divider()
                Button {
                    let d = VirtualCartDesignStore.load(gameDir: game.directoryURL, titleID: game.titleID, isSwitch2: game.isSwitch2)
                    exportedCartImageURL = try? VirtualCart3DBuilder.exportUSDZ(game: game, design: d)
                } label: {
                    Label("3D Model (.usdz)", systemImage: "cube.transparent")
                }
            } label: {
                Label("Export Cart Image", systemImage: "square.and.arrow.up")
            }
            Button {
                onManageGame(game)
            } label: {
                Label("Manage Cartridge & Cheats…", systemImage: "slider.horizontal.3")
            }
            Divider()
            Button(role: .destructive) {
                pendingDeleteGame = game
            } label: {
                Label("Remove from Beam…", systemImage: "trash")
            }
        }
    }

    private var emptySearchState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(GateColor.muted)
            Text(searchText.isEmpty ? "No Virtual Cartridges Installed" : "No Matching Games")
                .nxFont(.headline, weight: .bold)
                .foregroundStyle(GateColor.text)
            if searchText.isEmpty {
                Button(action: onOpenAddCart) {
                    Label("Build or Import Virtual Cart", systemImage: "plus.circle.fill")
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
