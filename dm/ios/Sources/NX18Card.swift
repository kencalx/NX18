// The NX 18 card (NX18-X2.0 gate-ui.md §20, G13): a tap on the NX 18 mark, or A with focus on it, opens a small card under the mark. It shows NX 18's release and build and
// the game's version, and holds the one look setting, Appearance (G20, §20.5b): Match device (the default), Light or Dark. It closes with ✕, B, Escape or a tap outside, and
// focus goes back to the mark. Above Appearance (the owner's order, 2026-11-17), the Profile (F10, §20.2 items 4-7): the picture and name the games see, the Profile and NX 18 folder switch, the NX 18 folder and
// This game's saves. The flows behind the rows (the photo picker and crop, the name bar, the folder pick, the move) are the platform's: NX18ProfileFlow.swift on iOS.
// Below Appearance, with key art, Adjust art (ArtFocus.swift): an action that opens the Gate's framing mode on the art, no setting of its own.
// In iPhone landscape the header stays and the body scrolls under it, the pad's focused row scrolled into view (§20.1).
// Look: the solid inner fill of the look's Gate set, all text on it, and a 6 pt rim: glass over the key art where allowed, else solid with a hairline (§11, §20.4). Built on open, freed on close
import AuthenticationServices
import CryptoKit
import ImageIO
import Security
import SwiftUI

enum NX18ProfileMiiHook {
    @MainActor static var openStudio: (() -> Void)? = nil
}

enum NX18CardItem: String, Sendable, CaseIterable { case close, appearance, orientation, gateAtStart, picture, name, miiStudio, discordImport, profile, folder, saves, captures, art, manual, discord }

// What the card's Profile rows show and do; the platform builds it (iOS: from NX18ProfileFlow). nil: the card shows no Profile section
struct NX18CardProfile {
    var busy: String? = nil, note: String? = nil, strip: String? = nil
    var shared = false                  // This game's saves: in the NX 18 folder
    var capturesShared = false          // This game's captures: in the NX 18 folder
    var choosePicture: (() -> Void)? = nil
    var editName: (() -> Void)? = nil
    var toggle: () -> Void = {}
    var chooseFolder: (() -> Void)? = nil
    var saves: (() -> Void)? = nil
    var captures: (() -> Void)? = nil
}

struct NX18Card: View {
    nonisolated static let discordImportTrigger = Notification.Name("nx18.card.discordImport")
    let gameVersion: String?
    let focused: NX18CardItem?            // the pad's focus inside the card (nil: no pad)
    let glyphs: NXPadGlyphs?
    let close: () -> Void
    var art = false                       // key art behind the card: its rim may be glass (§11); without it the card is solid
    var profileRows: NX18CardProfile? = nil
    var scrolls = false                   // iPhone landscape: the header stays, the body scrolls under it
    var adjustArt: (() -> Void)? = nil    // Adjust art: the Gate's framing mode for the key art (ArtFocus.swift); nil without key art, and the row is not shown
    var openManual: (() -> Void)? = NX18Manual.url == nil ? nil : { NX18Manual.open() }   // the NX 18 Manual (docs/manual): shown when the app carries it
    var gateAtStartOn: Bool? = nil
    var gateAtStartLocked: Bool? = nil
    var toggleGateAtStart: (() -> Void)? = nil
    @State private var look = NX18Appearance.current
    @State private var discordOnline: Int? = NX18Discord.cachedOnlineCount
    @State private var discordImporting = false
    @State private var discordNote: String?
    @ObservedObject private var profile = NX18Profile.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if scrolls {
                scrollingCardBody
            } else {
                ViewThatFits(in: .vertical) {
                    cardBody
                    scrollingCardBody
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(GateColor.slab))   // the solid inner fill every text sits on (concentric iOS/macOS 27 geometry)
        .padding(6)   // the rim: glass over the art where allowed, else the same solid fill with a hairline (NX18Glass.swift)
        .nx18Surface(RoundedRectangle(cornerRadius: 26, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: Color.black.opacity(0.25), art: art)
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in look = NX18Appearance.current }
        .onReceive(NotificationCenter.default.publisher(for: Self.discordImportTrigger)) { _ in triggerDiscordImport() }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: DmOrientation.changed)) { _ in
            orientation = UserDefaults.standard.string(forKey: "launcher.DM_ORIENTATION")
                ?? ProcessInfo.processInfo.environment["DM_ORIENTATION"]
                ?? "auto"
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var scrollingCardBody: some View {
        ScrollViewReader { sv in
            // Room inside the scroll view's clip for the focus rings (drawn 3 pt outside their rows) and the picture, given back outside so the rows keep their place
            ScrollView { cardBody.padding(.horizontal, 5).padding(.top, 5).padding(.bottom, 9) }
                .padding(.horizontal, -5).padding(.top, -5)
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: focused) { _, f in if let f { withAnimation(.easeOut(duration: 0.15)) { sv.scrollTo(f, anchor: .center) } } }
        }
    }

    private var header: some View {
            HStack(alignment: .center, spacing: 10) {
                NX18Mark(height: 22, light: scheme == .light)   // the mark alone: "NX 18" beside it said the same twice (owner, 2026-11-18)
                    .accessibilityElement().accessibilityLabel("NX 18").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(action: close) {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(GateColor.text)   // system: symbol
                        .frame(width: 44, height: 44).background(Circle().fill(GateColor.tile)).contentShape(Circle())
                }
                .buttonStyle(NX18PressStyle())
                .keyboardShortcut(.cancelAction)   // Escape on a hardware keyboard
                .overlay { if focused == .close { Circle().strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
                .accessibilityLabel("Close")
            }
            .id(NX18CardItem.close)
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(nx18Line ?? "NX 18").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text)
                if let v = gameVersion { Text("Game version \(v)").nxFont(.footnote).foregroundStyle(GateColor.muted) }
                if let s = nx18StampLine { Text(verbatim: s).nxFont(.caption).foregroundStyle(GateColor.muted) }
            }
            .accessibilityElement(children: .combine)
            if let p = profileRows { profileSection(p) }   // the Profile first (owner, 2026-11-17), then the one look setting
            appearanceRow.id(NX18CardItem.appearance)
            Text("Light or dark menus. Match device follows the device.").nxFont(.caption).foregroundStyle(GateColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
            orientationRow.id(NX18CardItem.orientation)
            Text("Lock the launcher to landscape or portrait, or follow rotation.").nxFont(.caption).foregroundStyle(GateColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            gateAtStartRow.id(NX18CardItem.gateAtStart)
            #endif
            if let adjustArt { row(.art, "Key art", "Choose the part the Gate shows", action: adjustArt, button: "Adjust") }
            if let openManual { row(.manual, "NX 18 Manual", "How to play, set up and get help", action: openManual, button: "Open") }   // an action, not a setting: the framing is made on the art itself
            discordRow
                .task {
                    if let n = await NX18Discord.fetchOnlineCount() { discordOnline = n }
                }
            if let glyphs {
                if let s = profileRows?.strip { Text(s).nxFont(.caption).foregroundStyle(GateColor.text).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 14) {
                    hint(glyphs.glyph(.a), aHint)
                    hint(glyphs.glyph(.b), "Back")
                }
                .accessibilityHidden(true)
            }
        }
    }
    private var aHint: String {
        switch focused {
        case .appearance?, .orientation?, .gateAtStart?: return "Change"
        case .profile?, .saves?, .captures?: return "Change"
        case .folder?: return "Choose"
        case .art?: return "Adjust"
        case .manual?, .discord?, .miiStudio?: return "Open"
        case .discordImport?: return "Import"
        case .picture?, .name?: return "Edit"
        default: return "Close"
        }
    }

    private var discordRow: some View {
        let sub = discordOnline.map { "\($0) online · Join the community" } ?? "Join the community"
        return Button { NX18Discord.openInvite() } label: {
            HStack(spacing: 12) {
                NX18DiscordIcon(size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("NX 18 Discord").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text)
                    HStack(spacing: 5) {
                        if discordOnline != nil {
                            Circle()
                                .fill(Color(red: 0x39 / 255.0, green: 0xD3 / 255.0, blue: 0x53 / 255.0))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(sub).nxFont(.caption).foregroundStyle(GateColor.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text("Join").nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.line)
                    .padding(.horizontal, 12).frame(minHeight: 34)
                    .background(Capsule(style: .continuous).fill(GateColor.well))
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.tile))
            .overlay {
                if focused == .discord {
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel("NX 18 Discord")
        .accessibilityValue(sub)
        .id(NX18CardItem.discord)
    }

    // ---- the Profile (§20.2 items 4-7) ----
    @ViewBuilder private func profileSection(_ p: NX18CardProfile) -> some View {
        Text("Profile").nxFont(.caption, weight: .semibold).foregroundStyle(GateColor.muted).textCase(.uppercase).accessibilityAddTraits(.isHeader)
        HStack(alignment: .center, spacing: 14) {
            Button { p.choosePicture?() } label: {
                VStack(spacing: 4) {
                    NX18ProfilePictureView(version: profile.pictureVersion, has: profile.hasPicture, url: profile.pictureURL).frame(width: 72, height: 72)
                    if p.choosePicture != nil { Text("Choose a picture").nxFont(.caption2).foregroundStyle(GateColor.line).lineLimit(1).minimumScaleFactor(0.8) }
                }
                .padding(4)
                .overlay { if focused == .picture { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).allowsHitTesting(false) } }
            }
            .buttonStyle(NX18PressStyle()).disabled(p.choosePicture == nil).id(NX18CardItem.picture)
            .accessibilityLabel("Profile picture").accessibilityHint(p.choosePicture == nil ? "" : "Choose a picture")
            Button { p.editName?() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: profile.name).nxFont(.title3, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.7)
                    if p.editName != nil { Text("Name").nxFont(.caption).foregroundStyle(GateColor.muted) }
                }
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).padding(.horizontal, 10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(focused == .name ? GateColor.lit : GateColor.tile))
                .overlay { if focused == .name { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
            }
            .buttonStyle(NX18PressStyle()).disabled(p.editName == nil).id(NX18CardItem.name)
            .accessibilityLabel("Name").accessibilityValue(profile.name)
        }
        if let openMiiStudio = NX18ProfileMiiHook.openStudio {
            Button(action: openMiiStudio) {
                HStack(spacing: 8) {
                    Image(systemName: "face.smiling.inverse")
                        .font(.subheadline.weight(.semibold)) // system: symbol
                        .foregroundStyle(GateColor.line)
                    Text("Mii Studio & 3D Avatar")
                        .nxFont(.footnote, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Spacer(minLength: 4)
                    Text("Open").nxFont(.caption, weight: .semibold).foregroundStyle(GateColor.line)
                }
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule(style: .continuous).fill(focused == .miiStudio ? GateColor.lit : GateColor.tile))
                .overlay { if focused == .miiStudio { Capsule(style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(NX18PressStyle()).id(NX18CardItem.miiStudio)
        }
        if p.choosePicture != nil || p.editName != nil {
            Button { triggerDiscordImport() } label: {
                HStack(spacing: 8) {
                    if discordImporting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.subheadline.weight(.semibold))   // system: symbol
                            .foregroundStyle(GateColor.line)
                    }
                    Text(discordImporting ? "Importing from Discord…" : "Import name & picture from Discord")
                        .nxFont(.footnote, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Spacer(minLength: 4)
                    Text("Discord").nxFont(.caption, weight: .semibold).foregroundStyle(GateColor.line)
                }
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule(style: .continuous).fill(focused == .discordImport ? GateColor.lit : GateColor.tile))
                .overlay { if focused == .discordImport { Capsule(style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(NX18PressStyle()).id(NX18CardItem.discordImport)
            .disabled(discordImporting)
            if let note = discordNote {
                Text(note).nxFont(.caption).foregroundStyle(GateColor.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        Button(action: p.toggle) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Profile and NX 18 folder").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text)
                    Text("Profile and NX 18 folder for this game. Others keep theirs.").nxFont(.caption).foregroundStyle(GateColor.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                OnOffCapsule(on: profile.enabled, enabled: true)
            }
            .padding(.horizontal, 12).frame(minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(focused == .profile ? GateColor.lit : GateColor.tile))
            .overlay { if focused == .profile { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
        }
        .buttonStyle(NX18PressStyle()).id(NX18CardItem.profile)
        .accessibilityLabel("Profile and NX 18 folder").accessibilityValue(profile.enabled ? "On" : "Off")
        if profile.enabled {
            row(.folder, "NX 18 folder", folderValue, action: p.chooseFolder, button: "Choose")
            if case .chosen = profile.folderState, let saves = p.saves {
                row(.saves, "This game's saves", p.shared ? "NX 18 folder" : "Own folder", action: saves, button: nil)
            }
            if case .chosen = profile.folderState, let captures = p.captures {   // screenshots: in the NX 18 folder, where NX 18 Beam on the Mac sorts them into the game's page
                row(.captures, "This game's captures", p.capturesShared ? "NX 18 folder" : "Own folder", action: captures, button: nil)
            }
        }
        if let b = p.busy { HStack(spacing: 8) { ProgressView().controlSize(.small); Text(b).nxFont(.caption).foregroundStyle(GateColor.muted) } }
        else if let n = p.note { Text(n).nxFont(.caption).foregroundStyle(GateColor.text).fixedSize(horizontal: false, vertical: true) }
    }
    private var folderValue: String {
        switch profile.folderState {
        case .chosen(let n): return "iCloud Drive › \(n)"
        case .stale: return "Choose your NX 18 folder again"
        case .unreachable: return "Cannot be reached now"
        case .none: return "Not chosen"
        }
    }
    private func row(_ item: NX18CardItem, _ title: String, _ value: String, action: (() -> Void)?, button: String?) -> some View {
        Button { action?() } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text)
                    Text(verbatim: value).nxFont(.caption).foregroundStyle(GateColor.line).lineLimit(2).minimumScaleFactor(0.85)
                }
                Spacer(minLength: 6)
                if let button { Text(button).nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.line) }
                else { Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.bold)).foregroundStyle(GateColor.line) }   // system: symbol
            }
            .padding(.horizontal, 12).frame(minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(focused == item ? GateColor.lit : GateColor.tile))
            .overlay { if focused == item { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
        }
        .buttonStyle(NX18PressStyle()).disabled(action == nil).id(item)
        .accessibilityLabel(title).accessibilityValue(value)
    }

    #if os(iOS)
    @State private var orientation: String = UserDefaults.standard.string(forKey: "launcher.DM_ORIENTATION")
        ?? ProcessInfo.processInfo.environment["DM_ORIENTATION"]
        ?? "auto"
    private static let orientations: [(value: String, title: String)] = [("auto", "Auto"), ("landscape", "Landscape"), ("portrait", "Portrait")]
    private var orientationTitle: String { Self.orientations.first { $0.value == orientation }?.title ?? "Auto" }
    private func stepOrientation(_ by: Int) {
        let idx = Self.orientations.firstIndex { $0.value == orientation } ?? 0
        let next = Self.orientations[(idx + (by >= 0 ? 1 : Self.orientations.count - 1)) % Self.orientations.count].value
        orientation = next
        UserDefaults.standard.set(next, forKey: "launcher.DM_ORIENTATION")
        NotificationCenter.default.post(name: DmOrientation.changed, object: nil)
    }
    private var orientationRow: some View {
        HStack(spacing: 0) {
            Text("Orientation").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1).padding(.leading, 12)
            Spacer(minLength: 6)
            Button { stepOrientation(-1) } label: {
                Image(systemName: "chevron.left").font(.footnote.weight(.bold)).foregroundStyle(GateColor.line).frame(width: 44, height: 46).contentShape(Rectangle())   // system: symbol
            }
            .buttonStyle(NX18PressStyle())
            Button { stepOrientation(1) } label: {
                Text(orientationTitle).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.line).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(minWidth: 92, minHeight: 46)
            }
            .buttonStyle(NX18PressStyle())
            Button { stepOrientation(1) } label: {
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(GateColor.line).frame(width: 44, height: 46).contentShape(Rectangle())   // system: symbol
            }
            .buttonStyle(NX18PressStyle())
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(focused == .orientation ? GateColor.lit : GateColor.tile))
        .overlay { if focused == .orientation { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
        .gesture(DragGesture(minimumDistance: 24).onEnded { g in if abs(g.translation.width) > abs(g.translation.height) { stepOrientation(g.translation.width > 0 ? 1 : -1) } })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Orientation")
        .accessibilityValue(orientationTitle)
        .accessibilityAdjustableAction { d in stepOrientation(d == .increment ? 1 : -1) }
    }
    #endif

    private func triggerDiscordImport() {
        guard !discordImporting else { return }
        discordImporting = true
        discordNote = nil
        Task { @MainActor in
            let res = await NX18Discord.importProfile()
            discordImporting = false
            switch res {
            case .success(let summary): discordNote = summary
            case .failure(let err): if err != .cancelled { discordNote = err.message }
            }
        }
    }

    @AppStorage("launcher.skip") private var skipAtStart = false
    private var gateAtStartRow: some View {
        let locked = gateAtStartLocked ?? LauncherModel.launcherSetByEnv()
        let isOn = gateAtStartOn ?? !skipAtStart
        return Button {
            guard !locked else { return }
            if let toggleGateAtStart { toggleGateAtStart() } else { skipAtStart.toggle() }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gate at start").nxFont(.subheadline, weight: .semibold).foregroundStyle(locked ? GateColor.disabled : GateColor.text)
                    Text(locked ? "Set by an env file or launch" : "Show this launcher before the game starts.").nxFont(.caption).foregroundStyle(GateColor.muted)
                }
                Spacer(minLength: 8)
                OnOffCapsule(on: isOn, enabled: !locked)
            }
            .padding(.horizontal, 12).frame(minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(focused == .gateAtStart ? GateColor.lit : GateColor.tile))
            .overlay { if focused == .gateAtStart { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel("Gate at start").accessibilityValue(isOn ? "On" : "Off").accessibilityAddTraits(.isToggle)
    }

    // "Appearance ‹ Match device ›": ‹ and › step it (44 × 46 pt), a tap on the value steps it on, a sideways swipe steps it. Each step applies at once (§20.5b)
    private var appearanceRow: some View {
        HStack(spacing: 0) {
            Text("Appearance").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1).padding(.leading, 12)
            Spacer(minLength: 6)
            stepButton(-1, "chevron.left", "Previous")
            Button { step(1) } label: {
                Text(look.title).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.line).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(minWidth: 92, minHeight: 46)
            }
            .buttonStyle(NX18PressStyle())
            stepButton(1, "chevron.right", "Next")
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(focused == .appearance ? GateColor.lit : GateColor.tile))
        .overlay { if focused == .appearance { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.ring, lineWidth: 2).padding(-3).allowsHitTesting(false) } }
        .gesture(DragGesture(minimumDistance: 24).onEnded { g in if abs(g.translation.width) > abs(g.translation.height) { step(g.translation.width > 0 ? 1 : -1) } })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Appearance")
        .accessibilityValue(look.title)
        .accessibilityAdjustableAction { d in step(d == .increment ? 1 : -1) }
    }
    private func stepButton(_ by: Int, _ symbol: String, _ label: String) -> some View {
        Button { step(by) } label: {
            Image(systemName: symbol).font(.footnote.weight(.bold)).foregroundStyle(GateColor.line).frame(width: 44, height: 46).contentShape(Rectangle())   // system: symbol
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel(label)
    }
    private func step(_ by: Int) {
        let next = look.stepped(by)
        look = next
        NX18Appearance.current = next   // the Gate's host takes the style at once (DmHostingController.followAppearance)
    }
    private func hint(_ g: NXPadGlyph, _ text: String) -> some View {
        HStack(spacing: 5) { NXPadGlyphView(g, size: 15, relativeTo: .caption2).foregroundStyle(GateColor.line); Text(text).nxFont(.caption).foregroundStyle(GateColor.muted) }
    }
}

// The 72 pt circle: the player's picture, else the default (§20.2: an abstract NX 18 shape, two offset rings and a wave in cyan and coral; not a person or a character).
// Read when the card opens (version bumps on a change), freed when it closes
struct NX18ProfilePictureView: View {
    let version: Int
    let has: Bool
    let url: URL
    var body: some View {
        ZStack {
            if has, let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                Image(decorative: img, scale: 1).resizable().scaledToFill()
            } else {
                NX18DefaultPicture()
            }
        }
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
        .id(version)
    }
}

/// The player at the top right of the Gate's settings (the owner, 12-02): the Profile's picture and name, above the preset chips; a tap opens the NX 18 card where they
/// change. Shown only once the player has set a name or a picture, so a fresh install's "Player" and default picture stay out of the way
struct NX18ProfileBadge: View {
    @ObservedObject private var profile = NX18Profile.shared
    var open: (() -> Void)? = nil
    var body: some View {
        if profile.isSet {
            Button { open?() } label: {
                HStack(spacing: 8) {
                    Text(profile.name).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).truncationMode(.tail)
                    NX18ProfilePictureView(version: profile.pictureVersion, has: profile.hasPicture, url: profile.pictureURL).frame(width: 28, height: 28)
                }
                .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(NX18PressStyle())
            .disabled(open == nil)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Profile, \(profile.name)")
            .accessibilityHint(open == nil ? "" : "Opens the NX 18 card")
        }
    }
}

/// Official Discord Clyde mark rendered as a crisp vector shape in Discord Blurple (`#5865F2`).
struct NX18DiscordIcon: View {
    var size: CGFloat = 16
    var color: Color = Color(red: 0x58 / 255.0, green: 0x65 / 255.0, blue: 0xF2 / 255.0)

    var body: some View {
        DiscordClydeShape()
            .fill(color, style: FillStyle(eoFill: true))
            .frame(width: size, height: size * (96.36 / 127.14))
            .accessibilityHidden(true)
    }
}

private struct DiscordClydeShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 127.14
        let sy = rect.height / 96.36
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(107.70, 8.07))
        p.addCurve(to: pt(82.03, 0.11), control1: pt(99.64, 4.35), control2: pt(91.03, 1.66))
        p.addCurve(to: pt(78.75, 6.89), control1: pt(80.93, 2.09), control2: pt(79.64, 4.76))
        p.addCurve(to: pt(50.31, 6.89), control1: pt(69.18, 5.46), control2: pt(59.70, 5.46))
        p.addCurve(to: pt(46.99, 0.11), control1: pt(49.42, 4.76), control2: pt(48.10, 2.09))
        p.addCurve(to: pt(21.30, 8.09), control1: pt(37.98, 1.66), control2: pt(29.36, 4.36))
        p.addCurve(to: pt(2.73, 79.81), control1: pt(4.94, 32.51), control2: pt(0.51, 56.33))
        p.addCurve(to: pt(34.25, 95.77), control1: pt(13.52, 87.77), control2: pt(23.98, 92.60))
        p.addCurve(to: pt(41.00, 84.72), control1: pt(36.79, 92.30), control2: pt(39.05, 88.61))
        p.addCurve(to: pt(30.38, 79.61), control1: pt(37.29, 83.33), control2: pt(33.74, 81.61))
        p.addCurve(to: pt(32.98, 77.58), control1: pt(31.27, 78.96), control2: pt(32.14, 78.28))
        p.addCurve(to: pt(95.89, 77.58), control1: pt(53.44, 87.02), control2: pt(75.67, 87.02))
        p.addCurve(to: pt(98.49, 79.61), control1: pt(96.74, 78.28), control2: pt(97.61, 78.96))
        p.addCurve(to: pt(87.86, 84.72), control1: pt(95.12, 81.62), control2: pt(91.57, 83.33))
        p.addCurve(to: pt(94.61, 95.77), control1: pt(89.81, 88.61), control2: pt(92.07, 92.30))
        p.addCurve(to: pt(126.15, 79.81), control1: pt(104.90, 92.60), control2: pt(115.36, 87.77))
        p.addCurve(to: pt(107.70, 8.07), control1: pt(128.75, 52.59), control2: pt(121.71, 29.00))
        p.closeSubpath()

        // Left & right eyes (cut out via even-odd fill)
        p.addEllipse(in: CGRect(x: rect.minX + (42.5 - 11.2) * sx, y: rect.minY + (57.6 - 12.2) * sy, width: 22.4 * sx, height: 24.4 * sy))
        p.addEllipse(in: CGRect(x: rect.minX + (84.6 - 11.2) * sx, y: rect.minY + (57.6 - 12.2) * sy, width: 22.4 * sx, height: 24.4 * sy))
        return p
    }
}

/// Zero-overhead NX 18 Discord integration (shared by iOS & macOS):
/// - Deep-link invite (no SDK, no background work)
/// - One-shot cached online count fetched only while NX18Card is open
/// - Clipboard diagnostic summary for one-tap troubleshooting handoff
enum NX18Discord {
    static let inviteCode = "UcG4YzJQ7M"
    static let inviteURL = URL(string: "https://discord.gg/UcG4YzJQ7M")!
    static let defaultAppID = "1586413542704156776"
    static var appID: String {
        let env = ProcessInfo.processInfo.environment["DM_DISCORD_APP_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty == false) ? env! : defaultAppID
    }

    @MainActor private static var cachedCount: Int?
    @MainActor private static var cachedAt: Date?
    @MainActor static var cachedOnlineCount: Int? {
        guard let at = cachedAt, Date().timeIntervalSince(at) < 300 else { return nil }
        return cachedCount
    }

    /// Single ~1 KB invite-count fetch, cached 5 min; cancelled automatically if the Profile card closes.
    static func fetchOnlineCount() async -> Int? {
        if let existing = await MainActor.run(body: { cachedOnlineCount }) { return existing }
        guard let url = URL(string: "https://discord.com/api/v10/invites/\(inviteCode)?with_counts=true") else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        req.setValue("NX18", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = json["approximate_presence_count"] as? Int, count >= 0 else { return nil }
        await MainActor.run {
            cachedCount = count
            cachedAt = Date()
        }
        return count
    }

    static let appInviteURL = URL(string: "discord://-/invite/\(inviteCode)")!

    @MainActor static func openInvite() {
        #if os(iOS)
        UIApplication.shared.open(inviteURL, options: [:], completionHandler: nil)
        #else
        if NSWorkspace.shared.urlForApplication(toOpen: appInviteURL) != nil {
            NSWorkspace.shared.open(appInviteURL)
        } else {
            NSWorkspace.shared.open(inviteURL)
        }
        #endif
    }

    /// Copies a clean, privacy-safe diagnostic summary (no paths, keys, or profile names) and opens Discord.
    @MainActor static func openSupport(gameName: String?, gameVersion: String?, preset: String?) {
        var lines: [String] = ["**NX 18 Support Info**"]
        if let g = gameName, !g.isEmpty { lines.append("Game: \(g)" + (gameVersion.map { " (\($0))" } ?? "")) }
        if let nx = nx18Line, !nx.isEmpty { lines.append("Build: \(nx)") }
        if let p = preset, !p.isEmpty { lines.append("Preset: \(p)") }
        #if os(iOS)
        let dev = UIDevice.current
        lines.append("Device: \(dev.model) · \(dev.systemName) \(dev.systemVersion)")
        UIPasteboard.general.string = lines.joined(separator: "\n")
        #else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("Device: Mac · macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        #endif
        openInvite()
    }

    enum ImportError: Error, Equatable {
        case cancelled
        case failed(String)
        var message: String {
            switch self {
            case .cancelled: return ""
            case .failed(let msg): return msg
            }
        }
    }

    static var callbackScheme: String { "discord-\(appID)" }
    static var redirectURI: String { "discord-\(appID):/authorize/callback" }

    private static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func makePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = b64url(Data(bytes))
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = b64url(Data(digest))
        return (verifier, challenge)
    }

    /// Sanitizes a Discord display name / username to Horizon's 10-character profile name limit.
    static func sanitizeName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { u in
            " -'._".unicodeScalars.contains(u) || CharacterSet.decimalDigits.contains(u) || CharacterSet.letters.contains(u) || CharacterSet.nonBaseCharacters.contains(u)
        }
        let s = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        for ch in s {
            let next = out + String(ch)
            if next.count > NX18ProfileName.maxCharacters || next.utf8.count > 32 { break }
            out = next
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? "Player" : out
    }

    private static func makeState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return b64url(Data(bytes))
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private static func isValidDiscordID(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 32 && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isValidAvatarHash(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 128 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    struct ImportedProfile: Sendable, Equatable {
        let name: String
        let nameTrimmed: Bool
        let avatarUpdated: Bool

        var summary: String {
            if nameTrimmed && avatarUpdated {
                return "Imported from Discord as \"\(name)\" (trimmed to 10 characters) with picture."
            } else if nameTrimmed {
                return "Imported from Discord as \"\(name)\" (trimmed to 10 characters)."
            } else if avatarUpdated {
                return "Imported \"\(name)\" and picture from Discord."
            } else {
                return "Imported \"\(name)\" from Discord."
            }
        }
    }

    /// One-shot Discord OAuth2 PKCE (`identify`) import via native `ASWebAuthenticationSession`.
    /// Fetches display name + 256×256 avatar, writes them to `NX18Profile`, and discards the token immediately.
    @MainActor static func importProfile() async -> Result<String, ImportError> {
        await importProfileDetails().map(\.summary)
    }

    @MainActor static func importProfileDetails() async -> Result<ImportedProfile, ImportError> {
        let pkce = makePKCE()
        let state = makeState()
        var comps = URLComponents(string: "https://discord.com/oauth2/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: appID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "identify"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let authURL = comps.url else { return .failure(.failed("Could not start Discord sign-in.")) }

        let callbackURL: URL
        do {
            callbackURL = try await NX18DiscordAuthSession.start(url: authURL, scheme: callbackScheme)
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            return .failure(.cancelled)
        } catch {
            return .failure(.failed("Discord sign-in did not complete."))
        }

        // Authorization code arrives in query string: discord-<appID>:/authorize/callback?code=...&state=...
        let queryItems = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let returnedState = queryItems.first(where: { $0.name == "state" })?.value,
              constantTimeEqual(returnedState, state) else {
            return .failure(.failed("Discord sign-in could not be verified. Please try again."))
        }
        guard let code = queryItems.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            return .failure(.failed("Discord did not return an authorization code."))
        }

        // Exchange PKCE code for a one-shot access token (no client secret needed when Public Client is enabled).
        var tokenReq = URLRequest(url: URL(string: "https://discord.com/api/v10/oauth2/token")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        tokenReq.httpMethod = "POST"
        tokenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var bodyComps = URLComponents()
        bodyComps.queryItems = [
            URLQueryItem(name: "client_id", value: appID),
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_verifier", value: pkce.verifier),
        ]
        tokenReq.httpBody = bodyComps.percentEncodedQuery?.data(using: .utf8)
        guard let (tokData, tokResp) = try? await URLSession.shared.data(for: tokenReq),
              (tokResp as? HTTPURLResponse)?.statusCode == 200,
              let tokJson = try? JSONSerialization.jsonObject(with: tokData) as? [String: Any],
              let token = tokJson["access_token"] as? String, !token.isEmpty else {
            return .failure(.failed("Could not exchange Discord sign-in code (ensure Public Client is enabled in Discord OAuth2)."))
        }

        // Fetch user profile once; token is never stored.
        var req = URLRequest(url: URL(string: "https://discord.com/api/v10/users/@me")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let userID = json["id"] as? String else {
            return .failure(.failed("Could not read your Discord profile."))
        }

        let rawName = (json["global_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (json["username"] as? String)
            ?? "Player"
        let cleaned = sanitizeName(rawName)
        let nameTrimmed = cleaned != rawName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Download 256×256 avatar before writing so name + picture commit in a single stamp bump and sync push.
        var avatarJPEG: Data?
        let avatarURL: URL? = if let hash = json["avatar"] as? String, isValidAvatarHash(hash), isValidDiscordID(userID) {
            URL(string: "https://cdn.discordapp.com/avatars/\(userID)/\(hash).png?size=256")
        } else if let uid = UInt64(userID) {
            URL(string: "https://cdn.discordapp.com/embed/avatars/\((uid >> 22) % 6).png")
        } else {
            nil
        }
        if let avatarURL,
           let (imgData, imgResp) = try? await URLSession.shared.data(from: avatarURL),
           (imgResp as? HTTPURLResponse)?.statusCode == 200,
           let src = CGImageSourceCreateWithData(imgData as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
           let jpeg = NX18ProfilePicture.jpeg(from: cg) {
            avatarJPEG = jpeg
        }

        if let jpeg = avatarJPEG {
            let root = NX18Profile.shared.local
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let nameToWrite = cleaned.isEmpty ? "Player" : cleaned
            try? (nameToWrite + "\n").write(to: root.appendingPathComponent("name.txt"), atomically: true, encoding: .utf8)
            NX18Profile.shared.setPicture(jpeg: jpeg)
        } else {
            _ = NX18Profile.shared.setName(cleaned)
        }

        return .success(ImportedProfile(name: cleaned, nameTrimmed: nameTrimmed, avatarUpdated: avatarJPEG != nil))
    }
}

@MainActor private final class NX18DiscordAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var active: NX18DiscordAuthSession?
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var resumed = false

    private func finish(_ result: Result<URL, Error>) {
        guard !resumed else { return }
        resumed = true
        if NX18DiscordAuthSession.active === self {
            NX18DiscordAuthSession.active = nil
        }
        let cont = continuation
        continuation = nil
        session = nil
        switch result {
        case .success(let url): cont?.resume(returning: url)
        case .failure(let err): cont?.resume(throwing: err)
        }
    }

    static func start(url: URL, scheme: String) async throws -> URL {
        if let existing = active {
            existing.session?.cancel()
            existing.finish(.failure(ASWebAuthenticationSessionError(.canceledLogin)))
        }
        return try await withCheckedThrowingContinuation { cont in
            let holder = NX18DiscordAuthSession()
            holder.continuation = cont
            active = holder
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, err in
                Task { @MainActor in
                    if let callback { holder.finish(.success(callback)) }
                    else { holder.finish(.failure(err ?? ASWebAuthenticationSessionError(.canceledLogin))) }
                }
            }
            s.presentationContextProvider = holder
            s.prefersEphemeralWebBrowserSession = false
            holder.session = s
            if !s.start() {
                holder.finish(.failure(ASWebAuthenticationSessionError(.presentationContextInvalid)))
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        if let win = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first { return win }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { return UIWindow(windowScene: scene) }
        return ASPresentationAnchor()
        #else
        return NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
        #endif
    }
}

/// The NX 18 Manual (docs/manual/NX18-Manual.pdf), carried in every app as dm/nx18-manual.pdf (iOS: build_ipa.sh / stage_resources.sh; the Mac app: pack_app.py;
/// Beam: its Resources). iOS opens it in Quick Look over the Gate; the Mac in the default PDF app
enum NX18Manual {
    static var url: URL? {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("dm/nx18-manual.pdf"), Bundle.main.url(forResource: "nx18-manual", withExtension: "pdf"), Bundle.main.url(forResource: "NX18-Manual", withExtension: "pdf")]
        return candidates.compactMap { $0 }.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }
    @MainActor static func open() {
        guard let u = url else { return }
        #if os(iOS)
        NX18ManualPreview.present(u)
        #else
        NSWorkspace.shared.open(u)
        #endif
    }
}

#if os(iOS)
import QuickLook
/// Quick Look over whatever the key window shows (the Gate, or the in-game menu's card)
@MainActor final class NX18ManualPreview: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    private static var current: NX18ManualPreview?
    nonisolated private let item: URL
    private init(_ u: URL) { item = u }
    static func present(_ u: URL) {
        guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
        var top = root; while let p = top.presentedViewController { top = p }
        let src = NX18ManualPreview(u); current = src
        let q = QLPreviewController(); q.dataSource = src; q.delegate = src
        top.present(q, animated: true)
    }
    nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { item as NSURL }
    nonisolated func previewControllerDidDismiss(_ controller: QLPreviewController) {
        Task { @MainActor in NX18ManualPreview.current = nil }
    }
}

/// Renders a crisp Switch 2–style "Play Card" PNG on demand via SwiftUI `ImageRenderer` (zero idle/in-game cost).
@MainActor enum NX18PlayCard {
    static func render(
        gameName: String,
        art: UIImage?,
        logo: UIImage?,
        platformBadge: UIImage?,
        platformName: String,
        preset: String?,
        fps: String?,
        playMinutes: Int
    ) -> UIImage? {
        let profile = NX18Profile.shared
        let avatar: UIImage? = profile.hasPicture ? UIImage(contentsOfFile: profile.pictureURL.path) : nil
        let view = PlayCardCanvas(
            gameName: gameName,
            art: art,
            logo: logo,
            platformBadge: platformBadge,
            platformName: platformName,
            playerName: profile.name,
            avatar: avatar,
            preset: preset,
            fps: fps,
            playMinutes: playMinutes
        )
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        return renderer.uiImage
    }

    private struct PlayCardCanvas: View {
        let gameName: String
        let art: UIImage?
        let logo: UIImage?
        let platformBadge: UIImage?
        let platformName: String
        let playerName: String
        let avatar: UIImage?
        let preset: String?
        let fps: String?
        let playMinutes: Int

        private var playTimeText: String {
            if playMinutes >= 60 {
                let hrs = playMinutes / 60
                return "\(hrs) hr\(hrs == 1 ? "" : "s") played"
            } else if playMinutes > 0 {
                return "\(playMinutes) min played"
            }
            return "Playing on NX 18"
        }

        var body: some View {
            ZStack {
                if let art {
                    Image(uiImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 720, height: 400)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.14, blue: 0.30),
                            Color(red: 0.14, green: 0.34, blue: 0.58),
                            Color(red: 0.36, green: 0.18, blue: 0.52),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                // Cinematic top & bottom scrims
                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0.45), location: 0.0),
                        .init(color: Color.black.opacity(0.05), location: 0.35),
                        .init(color: Color.black.opacity(0.18), location: 0.60),
                        .init(color: Color.black.opacity(0.82), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack {
                    // Top bar: player avatar + name on left, NX 18 mark on right
                    HStack {
                        HStack(spacing: 10) {
                            if let avatar {
                                Image(uiImage: avatar)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 34, height: 34)
                                    .clipShape(Circle())
                            } else {
                                Circle()
                                    .fill(Color.white.opacity(0.18))
                                    .frame(width: 34, height: 34)
                                    .overlay {
                                        Image(systemName: "person.fill")
                                            .font(.system(size: 16, weight: .semibold))   // system: symbol
                                            .foregroundStyle(.white)
                                    }
                            }
                            Text(playerName)
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.white)
                        }
                        .padding(.leading, 6)
                        .padding(.trailing, 14)
                        .padding(.vertical, 6)
                        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.55)))
                        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))

                        Spacer()

                        NX18Mark(height: 22, light: false)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.50)))
                    }

                    Spacer()

                    // Bottom bar: game logo/title + platform on left, stats pill on right
                    HStack(alignment: .bottom, spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            if let logo {
                                Image(uiImage: logo)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: 320, maxHeight: 96, alignment: .leading)
                                    .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                            } else {
                                Text(gameName)
                                    .nxFont(size: 28, weight: .bold)
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                            }
                            HStack(spacing: 8) {
                                if let platformBadge {
                                    Image(uiImage: platformBadge)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 22, height: 22)
                                }
                                Text(platformName)
                                    .nxFont(.caption, weight: .semibold)
                                    .foregroundStyle(Color.white.opacity(0.85))
                            }
                        }

                        Spacer(minLength: 12)

                        VStack(alignment: .trailing, spacing: 4) {
                            Text(playTimeText)
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.white)
                            let meta = [preset, fps].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                            if !meta.isEmpty {
                                Text(meta)
                                    .nxFont(.caption, weight: .semibold)
                                    .foregroundStyle(Color(red: 0x8E / 255.0, green: 0xD8 / 255.0, blue: 0xEE / 255.0))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.62)))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    }
                }
                .padding(24)
            }
            .frame(width: 720, height: 400)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 4)
            )
        }
    }
}
#endif

/// Compact, zero-server 1-line share codes for swapping Presets (`NX18-PRESET:...`) and Touch Layouts (`NX18-TOUCH:...`) in Discord.
enum NX18ShareCode {
    static let presetPrefix = "NX18-PRESET:"
    static let touchPrefix = "NX18-TOUCH:"

    private static func b64Encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func b64Decode(_ raw: String) -> Data? {
        var s = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - s.count % 4) % 4
        if pad > 0 { s += String(repeating: "=", count: pad) }
        return Data(base64Encoded: s)
    }

    private static func clipboardString() -> String? {
        #if os(iOS)
        return UIPasteboard.general.string
        #else
        return NSPasteboard.general.string(forType: .string)
        #endif
    }

    private static func setClipboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    /// Exports the current game's editable settings to a 1-line `NX18-PRESET:...` code on the clipboard.
    @MainActor static func copyPreset(from m: LauncherModel) -> String {
        var dict: [String: String] = [:]
        for s in m.gateRows where !m.fixed.contains(s.env) {
            let v = m.shown(s)
            if !s.isDefault(v) { dict[s.env] = v }
        }
        if let p = m.activePreset { dict["_preset"] = p.rawValue }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return "Could not encode preset."
        }
        setClipboard(presetPrefix + b64Encode(data))
        return "Preset code copied — paste it in Discord!"
    }

    /// Reads an `NX18-PRESET:...` code from the clipboard and applies all valid settings for this game.
    @MainActor static func importPresetFromClipboard(into m: LauncherModel) -> String {
        guard let raw = clipboardString() else { return "Clipboard is empty." }
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
        guard let range = trimmed.range(of: presetPrefix) else { return "No NX18-PRESET code found on clipboard." }
        let token = String(trimmed[range.upperBound...]).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard let data = b64Decode(token),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return "Invalid preset code."
        }
        if let rawPreset = dict["_preset"], let preset = LauncherPreset(rawValue: rawPreset), m.offeredPresets.contains(preset) {
            m.applyPreset(preset)
        } else if m.offeredPresets.contains(.custom) {
            m.applyPreset(.custom)
        }
        var applied = 0
        for (env, val) in dict where env != "_preset" {
            guard let s = m.gateRow(env), !m.fixed.contains(env) else { continue }
            if s.kind == "choice" {
                guard m.canPick(s, val) else { continue }
                m.pick(s, val); applied += 1
            } else if s.kind == "range" {
                guard !m.locked(s), m.inactiveWhy(s) == nil, s.validRangeValue(val) != nil else { continue }
                m.values[env] = val; applied += 1
            } else {
                guard val == s.onValue || val == s.offValue else { continue }
                m.pick(s, val); applied += 1
            }
        }
        return applied > 0 ? "Imported \(applied) setting\(applied == 1 ? "" : "s") from clipboard." : "Preset applied from clipboard."
    }

    #if os(iOS)
    /// Exports this game's custom touch layout (`touch_layout.txt`) to a 1-line `NX18-TOUCH:...` code on the clipboard.
    @MainActor static func copyTouchLayout() -> String {
        guard var doc = NX18TouchLayout.read(NX18TouchLayout.localRoot()), !doc.layouts.isEmpty else {
            return "No custom touch layout saved yet — customize one in Edit layout first."
        }
        doc.stamp = nil
        let text = NX18TouchLayout.render(doc)
        guard let data = text.data(using: .utf8) else { return "Could not encode touch layout." }
        setClipboard(touchPrefix + b64Encode(data))
        return "Touch layout code copied — paste it in Discord!"
    }

    /// Imports an `NX18-TOUCH:...` code from the clipboard into this game's local touch layout.
    @MainActor static func importTouchLayoutFromClipboard() -> String {
        guard let raw = clipboardString() else { return "Clipboard is empty." }
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
        guard let range = trimmed.range(of: touchPrefix) else { return "No NX18-TOUCH code found on clipboard." }
        let token = String(trimmed[range.upperBound...]).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard let data = b64Decode(token),
              let text = String(data: data, encoding: .utf8) else {
            return "Invalid touch layout code."
        }
        let doc = NX18TouchLayout.parse(text)
        guard !doc.layouts.isEmpty else { return "No layouts found in code." }
        let root = NX18TouchLayout.localRoot()
        for dev in NX18TouchLayout.devices {
            var byKind: [String: NX18TouchLayout.Layout] = [:]
            for kind in NX18TouchLayout.kinds {
                if let lay = doc.layouts[NX18TouchLayout.key(dev, kind)] { byKind[kind] = lay }
            }
            if !byKind.isEmpty {
                NX18TouchLayout.write(byKind, device: dev, root: root)
            }
        }
        return "Imported custom touch layout from clipboard."
    }
    #endif
}
