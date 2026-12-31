// System X3.0 obsidian / cyan / coral theme, tvOS Focus Engine glass card styling, and P1..P4 badges.
import SwiftUI

enum TVTheme {
    // Core Obsidian surfaces
    static let obsidianDeep = Color(red: 0.031, green: 0.043, blue: 0.075)
    static let obsidianMid = Color(red: 0.055, green: 0.078, blue: 0.133)
    static let obsidianSurface = Color(red: 0.078, green: 0.106, blue: 0.169)
    static let obsidianElevated = Color(red: 0.106, green: 0.141, blue: 0.220)

    // System X3.0 accents
    static let cyan = Color(red: 0.212, green: 0.820, blue: 0.961)
    static let coral = Color(red: 1.000, green: 0.420, blue: 0.357)
    static let emerald = Color(red: 0.196, green: 0.910, blue: 0.620)
    static let amber = Color(red: 1.000, green: 0.722, blue: 0.302)
    static let violet = Color(red: 0.643, green: 0.486, blue: 1.000)

    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.68)
    static let textMuted = Color.white.opacity(0.45)

    static let backgroundGradient = LinearGradient(
        colors: [
            Color(red: 0.039, green: 0.063, blue: 0.114),
            Color(red: 0.055, green: 0.082, blue: 0.149),
            Color(red: 0.027, green: 0.039, blue: 0.071),
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    static let glassBorderGradient = LinearGradient(
        colors: [Color.white.opacity(0.22), Color.white.opacity(0.07)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let accentGradient = LinearGradient(
        colors: [cyan, Color(red: 0.15, green: 0.60, blue: 0.96)],
        startPoint: .leading,
        endPoint: .trailing
    )

    static let partyGradient = LinearGradient(
        colors: [coral, Color(red: 0.95, green: 0.32, blue: 0.48)],
        startPoint: .leading,
        endPoint: .trailing
    )

    static func playerColor(_ slot: Int) -> Color {
        switch slot {
        case 0: cyan
        case 1: coral
        case 2: emerald
        default: amber
        }
    }
}

struct TVBackgroundView: View {
    var body: some View {
        ZStack {
            TVTheme.backgroundGradient
            RadialGradient(
                colors: [TVTheme.cyan.opacity(0.18), TVTheme.cyan.opacity(0.05), .clear],
                center: .topLeading,
                startRadius: 30,
                endRadius: 960
            )
            RadialGradient(
                colors: [TVTheme.coral.opacity(0.15), TVTheme.coral.opacity(0.04), .clear],
                center: .topTrailing,
                startRadius: 30,
                endRadius: 880
            )
            RadialGradient(
                colors: [Color(red: 0.337, green: 0.455, blue: 1.0).opacity(0.17), .clear],
                center: .bottom,
                startRadius: 40,
                endRadius: 980
            )
        }
        .ignoresSafeArea()
    }
}

struct TVFocusGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 24
    var accent: Color = TVTheme.cyan
    var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isFocused ? TVTheme.obsidianElevated.opacity(0.92) : TVTheme.obsidianSurface.opacity(0.74))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isFocused ? AnyShapeStyle(accent.opacity(0.95)) : AnyShapeStyle(TVTheme.glassBorderGradient),
                        lineWidth: isFocused ? 3.5 : 1.2
                    )
            )
            .shadow(
                color: isFocused ? accent.opacity(0.42) : Color.black.opacity(0.45),
                radius: isFocused ? 28 : 14,
                x: 0,
                y: isFocused ? 14 : 6
            )
            .scaleEffect(isFocused ? 1.045 : 1.0)
            .animation(.spring(response: 0.28, dampingFraction: 0.78), value: isFocused)
    }
}

extension View {
    func tvFocusGlassCard(
        isFocused: Bool,
        cornerRadius: CGFloat = 24,
        accent: Color = TVTheme.cyan
    ) -> some View {
        modifier(TVFocusGlassCardModifier(cornerRadius: cornerRadius, accent: accent, isFocused: isFocused))
    }

    func tvStaticGlassPanel(cornerRadius: CGFloat = 24) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(TVTheme.obsidianSurface.opacity(0.78))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(TVTheme.glassBorderGradient, lineWidth: 1.2)
            )
    }
}

struct TVGlassButtonStyle: ButtonStyle {
    enum Role {
        case primary
        case party
        case secondary
        case destructive
    }

    var role: Role = .secondary
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let baseFill: AnyShapeStyle = switch role {
        case .primary: AnyShapeStyle(TVTheme.accentGradient)
        case .party: AnyShapeStyle(TVTheme.partyGradient)
        case .secondary: AnyShapeStyle(Color.white.opacity(isFocused ? 0.22 : 0.11))
        case .destructive: AnyShapeStyle(TVTheme.coral.opacity(isFocused ? 0.92 : 0.30))
        }
        let fg: Color = switch role {
        case .primary: TVTheme.obsidianDeep
        case .party: .white
        case .secondary: .white
        case .destructive: isFocused ? TVTheme.obsidianDeep : .white
        }
        let glow: Color = switch role {
        case .primary: TVTheme.cyan
        case .party: TVTheme.coral
        case .secondary: .white
        case .destructive: TVTheme.coral
        }

        configuration.label
            .font(.system(size: 26, weight: .semibold, design: .rounded))
            .foregroundStyle(fg)
            .padding(.horizontal, 30)
            .padding(.vertical, 16)
            .background(
                Capsule(style: .continuous)
                    .fill(baseFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.white.opacity(0.9) : Color.white.opacity(role == .secondary ? 0.18 : 0.0),
                        lineWidth: isFocused ? 3 : 1
                    )
            )
            .shadow(
                color: isFocused ? glow.opacity(0.45) : .clear,
                radius: isFocused ? 22 : 0,
                x: 0,
                y: isFocused ? 10 : 0
            )
            .scaleEffect(configuration.isPressed ? 0.97 : (isFocused ? 1.06 : 1.0))
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isFocused)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct TVPlayerBadge: View {
    let slot: Int
    var connected: Bool = true
    var highlighted: Bool = false
    var compact: Bool = false

    private var color: Color { TVTheme.playerColor(slot) }

    var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            Circle()
                .fill(connected ? color : Color.white.opacity(0.24))
                .frame(width: compact ? 9 : 11, height: compact ? 9 : 11)
            Text("P\(slot + 1)")
                .font(.system(size: compact ? 18 : 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(connected ? .white : TVTheme.textMuted)
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, compact ? 6 : 8)
        .background(
            Capsule(style: .continuous)
                .fill(connected ? color.opacity(highlighted ? 0.34 : 0.18) : Color.white.opacity(0.06))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    highlighted ? color : (connected ? color.opacity(0.60) : Color.white.opacity(0.12)),
                    lineWidth: highlighted ? 2.5 : 1.2
                )
        )
    }
}

struct TVStatusPill: View {
    let icon: String
    let text: String
    var tint: Color = TVTheme.cyan

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 19, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.09)))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

struct TVBrandLockup: View {
    var body: some View {
        HStack(spacing: 16) {
            if let emblem = UIImage(named: "BeamEmblem") {
                Image(uiImage: emblem)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(TVTheme.glassBorderGradient, lineWidth: 1.2)
                    )
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [TVTheme.cyan, TVTheme.coral],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 52, height: 52)
                    Image(systemName: "play.tv.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(TVTheme.obsidianDeep)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    if let titleImg = UIImage(named: "BeamTitle") {
                        Image(uiImage: titleImg)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(height: 32)
                    } else {
                        Text("NX 18 BEAM")
                            .font(.system(size: 28, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    Text("TV")
                        .font(.system(size: 15, weight: .black, design: .rounded))
                        .foregroundStyle(TVTheme.obsidianDeep)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule(style: .continuous).fill(TVTheme.cyan))
                }
                Text("System X3.0 · Wireless Dock")
                    .font(.system(size: 16, weight: .medium, design: .rounded))
                    .foregroundStyle(TVTheme.textSecondary)
            }
        }
    }
}
