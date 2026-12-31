// NX 18 Beam Help (Help › NX 18 Beam Help, ⌘?): the help book (Model/HelpBook.swift) in a window of Beam's own. An in-app window rather than an Apple Help Book:
// it needs no help index, no Help Viewer registration or cache, works the same in an ad hoc local build and the notarized release, offline, and follows the
// Mac's Light or Dark appearance with Beam's look. Topics in a searchable sidebar; links between topics ("help:<id>") change the topic in place
import SwiftUI

struct HelpView: View {
    @State private var selection: String? = HelpBook.topics.first?.id
    @State private var query = ""
    @State private var visibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            List(selection: $selection) {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ForEach(HelpBook.groups) { g in
                        Section(g.title) { ForEach(g.topics) { HelpTopicRow(topic: $0).tag($0.id) } }
                    }
                } else {
                    let hits = HelpBook.search(query)
                    Section(hits.isEmpty ? "No topics found" : hits.count == 1 ? "1 topic" : "\(hits.count) topics") {
                        ForEach(hits) { HelpTopicRow(topic: $0).tag($0.id) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .searchable(text: $query, placement: .sidebar, prompt: "Search Help")
            .onChange(of: query) { _, q in   // the first hit shows while the one on screen is not among them
                let hits = HelpBook.search(q)
                if let first = hits.first, !hits.contains(where: { $0.id == selection }) { selection = first.id }
            }
        } detail: {
            if let id = selection, let t = HelpBook.topic(id) {
                HelpTopicPage(topic: t)
                    .id(t.id)   // a new topic starts at its top
            } else {
                Text("Choose a topic").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    NX18Manual.open()
                } label: {
                    Label("Open Manual (PDF)", systemImage: "book.closed.fill")
                }
                .disabled(NX18Manual.url == nil)
                .help("Open the 22-page NX 18 System X3.0 PDF Manual")
            }
        }
        .environment(\.openURL, OpenURLAction { url in   // a link to another topic changes the page; any other link goes to the browser
            guard url.scheme == "help" else { return .systemAction }
            let id = url.absoluteString.replacingOccurrences(of: "help:", with: "")
            guard HelpBook.topic(id) != nil else { return .discarded }
            query = ""; selection = id
            return .handled
        })
        .frame(minWidth: 780, minHeight: 500)
    }
}

private struct HelpTopicRow: View {
    let topic: HelpTopic
    var body: some View {
        let n = HelpBook.topics.firstIndex { $0.id == topic.id } ?? 0
        Label { Text(topic.title) } icon: { Image(systemName: topic.symbol).foregroundStyle(NX18Palette.accent(at: n)) }
    }
}

/// One topic: its title, a line on what it covers, and its blocks, at a width that reads well
struct HelpTopicPage: View {
    let topic: HelpTopic
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    let n = HelpBook.topics.firstIndex { $0.id == topic.id } ?? 0
                    Image(systemName: topic.symbol).font(.title).foregroundStyle(NX18Palette.accent(at: n))
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(.fill.tertiary))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(topic.title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Text(topic.summary).font(.title3).foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 6)
                ForEach(Array(topic.blocks.enumerated()), id: \.offset) { _, b in HelpBlockView(block: b) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: 660, alignment: .leading)
            .padding(.horizontal, 36).padding(.vertical, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { NX18Glow() }   // over the window's own background, light or dark, as Settings has it
        .navigationTitle(topic.title)
    }
}

private struct HelpBlockView: View {
    let block: HelpBlock
    var body: some View {
        switch block {
        case .heading(let s):
            Text(s).font(.title2.weight(.semibold)).padding(.top, 10).accessibilityAddTraits(.isHeader)
        case .p(let s):
            Text(HelpText.md(s)).fixedSize(horizontal: false, vertical: true)
        case .list(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, s in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle().fill(NX18Palette.coral).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }.accessibilityHidden(true)
                        Text(HelpText.md(s)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .steps(let items):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { n, s in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(n + 1)").font(.callout.weight(.bold).monospacedDigit()).foregroundStyle(NX18Palette.accent(at: n))
                            .frame(width: 24, height: 24).background(Circle().fill(.fill.tertiary))
                            .accessibilityLabel("Step \(n + 1)")
                        Text(HelpText.md(s)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .keys(let rows):
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                    GridRow {
                        Text(r.0).font(.callout.weight(.medium))
                            .padding(.horizontal, 9).padding(.vertical, 3)
                            .background(Capsule().fill(.fill.tertiary))
                            .overlay(Capsule().strokeBorder(.separator))
                            .gridColumnAlignment(.trailing)
                        Text(HelpText.md(r.1)).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.vertical, 4)
        case .note(let s):
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "info.circle.fill").foregroundStyle(NX18Palette.cyan).accessibilityHidden(true)
                Text(HelpText.md(s)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.fill.quaternary))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))
        }
    }
}

enum HelpText {
    /// Inline Markdown (bold, italics, code, links) as styled text; text that does not parse shows as it is
    static func md(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// Help › NX 18 Beam Help: opens the help window, or brings it to the front
struct HelpMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("NX 18 Beam Help") { openWindow(id: "help") }
            .keyboardShortcut("?", modifiers: .command)
        Button("NX 18 Manual") { NX18Manual.open() }   // the console-style booklet (docs/manual), opened in the default PDF app
            .disabled(NX18Manual.url == nil)
    }
}

/// The "?" at the far right of the library window's title bar: opens NX 18 Beam Help, as Help › NX 18 Beam Help (⌘?) does
struct HelpTitleButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("NX 18 Beam Help", systemImage: "questionmark.circle") { openWindow(id: "help") }
            .labelStyle(.iconOnly)
            .help("NX 18 Beam Help (⌘?)")
    }
}
