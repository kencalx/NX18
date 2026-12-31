// Unified NX18 Ray aurora twilight glass theme, brand lockup, and reusable SwiftUI controls for iOS & iPadOS.
import SwiftUI
import UIKit

enum RayPalette {
    static let twilightTop = Color(red: 0.039, green: 0.063, blue: 0.114)
    static let twilightMid = Color(red: 0.055, green: 0.082, blue: 0.149)
    static let twilightBottom = Color(red: 0.027, green: 0.039, blue: 0.071)

    static let glassSidebar = Color(red: 0.051, green: 0.075, blue: 0.125).opacity(0.86)
    static let glassBar = Color(red: 0.055, green: 0.078, blue: 0.133).opacity(0.88)
    static let glassSurface = Color(red: 0.075, green: 0.102, blue: 0.161).opacity(0.76)
    static let glassElevated = Color(red: 0.102, green: 0.137, blue: 0.212).opacity(0.84)
    static let glassInput = Color(red: 0.067, green: 0.094, blue: 0.153).opacity(0.84)

    static let cyan = Color(red: 0.0, green: 0.784, blue: 1.0)
    static let coral = Color(red: 1.0, green: 0.294, blue: 0.388)
    static let emerald = Color(red: 0.173, green: 0.878, blue: 0.545)
    static let amber = Color(red: 1.0, green: 0.710, blue: 0.278)
    static let indigo = Color(red: 0.337, green: 0.455, blue: 1.0)

    static let textPrimary = Color(red: 0.945, green: 0.961, blue: 0.976)
    static let textSecondary = Color(red: 0.796, green: 0.835, blue: 0.882)
    static let textMuted = Color(red: 0.545, green: 0.608, blue: 0.706)

    static let borderGradient = LinearGradient(
        colors: [Color.white.opacity(0.22), Color.white.opacity(0.07)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

enum RayTab: String, CaseIterable, Identifiable {
    case stream = "Stream"
    case carts = "Carts"
    case friends = "Friends"
    case settings = "Settings"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .stream: return "play.display"
        case .carts: return "cpu.fill"
        case .friends: return "person.2.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RayAmbientBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [RayPalette.twilightTop, RayPalette.twilightMid, RayPalette.twilightBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [RayPalette.cyan.opacity(0.18), RayPalette.cyan.opacity(0.05), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 560
            )
            RadialGradient(
                colors: [RayPalette.coral.opacity(0.15), RayPalette.coral.opacity(0.04), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 500
            )
            RadialGradient(
                colors: [RayPalette.indigo.opacity(0.18), .clear],
                center: .bottom,
                startRadius: 30,
                endRadius: 620
            )
        }
        .ignoresSafeArea()
    }
}

struct RayBrandLockup: View {
    var emblemSize: CGFloat = 34
    var titleHeight: CGFloat = 34

    var body: some View {
        HStack(spacing: 10) {
            if let emblem = UIImage(named: "RayEmblem") {
                Image(uiImage: emblem)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: emblemSize, height: emblemSize)
            }
            if let titleImg = UIImage(named: "RayTitleLogo") {
                Image(uiImage: titleImg)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: titleHeight)
            } else {
                HStack(spacing: 4) {
                    Text("NX18")
                        .font(.system(size: 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(RayPalette.cyan)
                    Text("RAY")
                        .font(.system(size: 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(RayPalette.coral)
                }
            }
        }
    }
}

struct RayGlassCard<Content: View>: View {
    var cornerRadius: CGFloat = 18
    var fill: Color = RayPalette.glassSurface
    var padding: CGFloat = 16
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(RayPalette.borderGradient, lineWidth: 1)
        )
    }
}

struct RayStatusPill: View {
    let label: String
    var accent: Color = RayPalette.cyan
    var showDot: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            if showDot {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
            }
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(accent)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(accent.opacity(0.14)))
        .overlay(Capsule().strokeBorder(accent.opacity(0.38), lineWidth: 1))
    }
}

struct RaySegmentedPills<Value: Hashable>: View {
    let options: [(Value, String)]
    let selected: Value
    var accent: Color = RayPalette.cyan
    let onSelect: (Value) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, pair in
                let isSelected = pair.0 == selected
                Button {
                    onSelect(pair.0)
                } label: {
                    Text(pair.1)
                        .font(.system(size: 12, weight: isSelected ? .bold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? RayPalette.textPrimary : RayPalette.textMuted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? accent.opacity(0.22) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? accent.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(RayPalette.glassInput))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

struct RayPrimaryButton: View {
    let title: String
    var accent: Color = RayPalette.cyan
    var disabled: Bool = false
    let action: () -> Void

    private var foreground: Color {
        (accent == RayPalette.cyan || accent == RayPalette.emerald)
            ? Color(red: 0.024, green: 0.063, blue: 0.106)
            : .white
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(disabled ? RayPalette.textMuted : foreground)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(disabled ? accent.opacity(0.26) : accent)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

struct RayGradientProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            let clamped = max(0, min(1, fraction))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(red: 0.039, green: 0.063, blue: 0.110))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                if clamped > 0.005 {
                    Capsule()
                        .fill(LinearGradient(colors: [RayPalette.cyan, RayPalette.coral], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, geo.size.width * clamped))
                }
            }
        }
        .frame(height: 9)
    }
}

func rayFormatBytes(_ bytes: Int64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let kb = Double(bytes) / 1024.0
    if kb < 1024.0 { return String(format: "%.1f KB", kb) }
    let mb = kb / 1024.0
    if mb < 1024.0 { return String(format: "%.1f MB", mb) }
    return String(format: "%.2f GB", mb / 1024.0)
}
