// Native X3 Liquid Glass searchable offline Help viewer for NX 18 Beam (iOS & iPadOS).
// Shares HelpBook.swift directly with Mac Beam and links straight to the 22-page PDF Manual.
#if os(iOS)
import SwiftUI

fileprivate func helpAccent(at index: Int) -> Color {
    let colors: [Color] = [
        NX18Palette.cyan,
        NX18Palette.coral,
        Color(red: 0.42, green: 0.84, blue: 0.56),
        Color(red: 0.72, green: 0.58, blue: 0.98),
    ]
    return colors[abs(index) % colors.count]
}

struct ConsoleHelpView: View {
    var initialTopicID: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var navPath: [String] = []
    @State private var query: String = ""
    @State private var selectedGroupID: String? = nil
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedIdx: Int = 0

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var visibleTopics: [HelpTopic] {
        if isSearching {
            return HelpBook.search(query)
        }
        if let gid = selectedGroupID, let group = HelpBook.groups.first(where: { $0.id == gid }) {
            return group.topics
        }
        return HelpBook.topics
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Search bar
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(GateColor.line)
                        TextField("Search X3 Help (e.g. Mii, Beam Stream, ZeroTier)…", text: $query)
                            .nxFont(.subheadline)
                            .foregroundStyle(GateColor.text)
                            .autocorrectionDisabled()
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(GateColor.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))

                    // PDF Manual button
                    if NX18Manual.url != nil {
                        Button {
                            NX18Manual.open()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "book.closed.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(NX18Palette.cyan)
                                    .frame(width: 36, height: 36)
                                    .background(Circle().fill(NX18Palette.cyan.opacity(0.16)))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("NX 18 System X3.0 Manual (PDF)")
                                        .nxFont(.subheadline, weight: .bold)
                                        .foregroundStyle(GateColor.text)
                                    Text("22-page illustrated booklet — works offline")
                                        .nxFont(.caption2)
                                        .foregroundStyle(GateColor.muted)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(GateColor.muted)
                            }
                            .padding(13)
                            .nx18Surface(
                                RoundedRectangle(cornerRadius: 16, style: .continuous),
                                fill: GateColor.slab,
                                hairline: GateColor.hairline,
                                tint: nil,
                                art: false
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    // Group pills
                    if !isSearching {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                groupChip(title: "All", active: selectedGroupID == nil) { selectedGroupID = nil }
                                ForEach(HelpBook.groups) { group in
                                    groupChip(title: group.title, active: selectedGroupID == group.id) {
                                        selectedGroupID = group.id
                                    }
                                }
                            }
                        }
                    }

                    // Topic list
                    if visibleTopics.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.title2)
                                .foregroundStyle(GateColor.muted)
                            Text("No matching help topics")
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(GateColor.text)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(Array(visibleTopics.enumerated()), id: \.element.id) { idx, topic in
                                topicRow(topic)
                                    .beamControllerFocus(padActive && focusedIdx == idx, cornerRadius: 15)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(GateColor.page.ignoresSafeArea())
            .navigationTitle("NX 18 Help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let topic = HelpBook.topic(id) {
                    ConsoleHelpTopicDetailView(topic: topic)
                }
            }
            .onAppear {
                if navPath.isEmpty, let initID = initialTopicID, HelpBook.topic(initID) != nil {
                    navPath = [initID]
                }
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
        }
        .nxTextRoot()
    }

    private func handlePad(_ action: BeamPadAction) {
        let groupIDs: [String?] = [nil] + HelpBook.groups.map { Optional($0.id) }
        switch action {
        case .cancel:
            if !navPath.isEmpty { navPath.removeLast() }
            else { dismiss() }
        case .shoulderLeft:
            let cur = groupIDs.firstIndex(of: selectedGroupID) ?? 0
            selectedGroupID = groupIDs[(cur - 1 + groupIDs.count) % groupIDs.count]
            focusedIdx = 0
        case .shoulderRight:
            let cur = groupIDs.firstIndex(of: selectedGroupID) ?? 0
            selectedGroupID = groupIDs[(cur + 1) % groupIDs.count]
            focusedIdx = 0
        case .up:
            guard !visibleTopics.isEmpty else { return }
            padActive = true
            focusedIdx = max(0, focusedIdx - 1)
        case .down:
            guard !visibleTopics.isEmpty else { return }
            padActive = true
            focusedIdx = min(visibleTopics.count - 1, focusedIdx + 1)
        case .confirm:
            guard visibleTopics.indices.contains(focusedIdx) else { return }
            navPath.append(visibleTopics[focusedIdx].id)
        case .actionX:
            if NX18Manual.url != nil { NX18Manual.open() }
        default:
            break
        }
    }

    private func topicRow(_ topic: HelpTopic) -> some View {
        let idx = HelpBook.topics.firstIndex { $0.id == topic.id } ?? 0
        let accent = helpAccent(at: idx)
        return NavigationLink(value: topic.id) {
            HStack(spacing: 12) {
                Image(systemName: topic.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(accent.opacity(0.15)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(topic.title)
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Text(topic.summary)
                        .nxFont(.caption2)
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(GateColor.muted)
            }
            .padding(12)
            .nx18Surface(
                RoundedRectangle(cornerRadius: 15, style: .continuous),
                fill: GateColor.slab,
                hairline: GateColor.hairline,
                tint: nil,
                art: false
            )
        }
        .buttonStyle(.plain)
    }

    private func groupChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .nxFont(.caption, weight: active ? .bold : .semibold)
                .foregroundStyle(active ? GateColor.ink : GateColor.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(active ? GateColor.chosen : GateColor.slab))
                .overlay(Capsule().strokeBorder(active ? Color.clear : GateColor.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

private struct ConsoleHelpTopicDetailView: View {
    let topic: HelpTopic
    @State private var pushedTopicID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let idx = HelpBook.topics.firstIndex { $0.id == topic.id } ?? 0
                let accent = helpAccent(at: idx)
                HStack(spacing: 12) {
                    Image(systemName: topic.symbol)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(width: 46, height: 46)
                        .background(Circle().fill(accent.opacity(0.16)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(topic.title)
                            .nxFont(.title3, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text(topic.summary)
                            .nxFont(.caption)
                            .foregroundStyle(GateColor.muted)
                    }
                }
                .padding(.bottom, 4)

                ForEach(Array(topic.blocks.enumerated()), id: \.offset) { _, block in
                    ConsoleHelpBlockView(block: block)
                }
            }
            .padding(18)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(GateColor.page.ignoresSafeArea())
        .navigationTitle(topic.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pushedTopicID) { nextID in
            if let next = HelpBook.topic(nextID) {
                ConsoleHelpTopicDetailView(topic: next)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "help" else { return .systemAction }
            let id = url.absoluteString.replacingOccurrences(of: "help:", with: "")
            guard HelpBook.topic(id) != nil else { return .discarded }
            pushedTopicID = id
            return .handled
        })
    }
}

private struct ConsoleHelpBlockView: View {
    let block: HelpBlock

    var body: some View {
        switch block {
        case .heading(let s):
            Text(s)
                .nxFont(.headline, weight: .bold)
                .foregroundStyle(GateColor.text)
                .padding(.top, 6)
        case .p(let s):
            Text(md(s))
                .nxFont(.subheadline)
                .foregroundStyle(GateColor.text.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        case .list(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, s in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle().fill(NX18Palette.coral).frame(width: 5, height: 5)
                        Text(md(s))
                            .nxFont(.subheadline)
                            .foregroundStyle(GateColor.text.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .steps(let items):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { n, s in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        let accent = helpAccent(at: n)
                        Text("\(n + 1)")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(accent)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(accent.opacity(0.16)))
                        Text(md(s))
                            .nxFont(.subheadline)
                            .foregroundStyle(GateColor.text.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .keys(let rows):
            VStack(spacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .center, spacing: 12) {
                        Text(row.0)
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NX18Palette.cyan)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                        Text(md(row.1))
                            .nxFont(.caption)
                            .foregroundStyle(GateColor.text.opacity(0.9))
                        Spacer(minLength: 0)
                    }
                }
            }
        case .note(let s):
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(NX18Palette.cyan)
                Text(md(s))
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.text.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GateColor.well))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.35), lineWidth: 1))
        }
    }

    private func md(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}
#endif
