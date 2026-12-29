// Dynamic Island & Lock Screen Live Activity for NX 18 Beam remote builds, Wi-Fi transfers, and packaging.
import ActivityKit
import SwiftUI
import WidgetKit

@main
struct NX18BuildActivityBundle: WidgetBundle {
    var body: some Widget {
        NX18BuildActivityWidget()
    }
}

struct NX18BuildActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NX18BuildActivityAttributes.self) { context in
            LockScreenBuildActivityView(
                attributes: context.attributes,
                state: context.state
            )
            .activityBackgroundTint(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.92))
            .activitySystemActionForegroundColor(IOSWidgetTheme.cyan)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            WidgetNX18Mark(
                                theme: IOSWidgetTheme(scheme: .dark, renderingMode: .fullColor),
                                height: 12
                            )
                            Text(context.attributes.operationKind)
                                .font(IOSWidgetFont.font(10, weight: .semibold))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                                .lineLimit(1)
                        }
                        Text(context.attributes.gameTitle)
                            .font(IOSWidgetFont.font(13.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        if context.state.isFailed {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(IOSWidgetTheme.coral)
                        } else if context.state.isFinished {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.green)
                        } else {
                            Text("\(Int((context.state.fraction * 100).rounded()))%")
                                .font(IOSWidgetFont.font(16, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(IOSWidgetTheme.cyan)
                        }
                        Text(context.attributes.packagingMode)
                            .font(IOSWidgetFont.font(9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(context.state.stage)
                                .font(IOSWidgetFont.font(11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                            Spacer()
                            Text(context.state.etaText)
                                .font(IOSWidgetFont.font(10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.72))
                        }

                        GradientProgressBar(
                            fraction: context.state.fraction,
                            isFailed: context.state.isFailed,
                            isFinished: context.state.isFinished
                        )
                        .frame(height: 6)

                        HStack {
                            Text(context.state.speedText)
                                .font(IOSWidgetFont.font(10, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.9))
                                .lineLimit(1)
                            Spacer()
                            Text(context.attributes.titleID)
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: symbolName(for: context.attributes.operationKind, state: context.state))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(context.state.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                }
            } compactTrailing: {
                if context.state.isFinished {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.green)
                } else if context.state.isFailed {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(IOSWidgetTheme.coral)
                } else {
                    Text("\(Int((context.state.fraction * 100).rounded()))%")
                        .font(IOSWidgetFont.font(11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            } minimal: {
                Gauge(value: context.state.fraction) {
                    EmptyView()
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(context.state.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
            }
            .widgetURL(URL(string: "nx18beam://open/build"))
            .keylineTint(IOSWidgetTheme.cyan)
        }
    }

    private func symbolName(for operation: String, state: NX18BuildActivityAttributes.ContentState) -> String {
        if state.isFailed { return "exclamationmark.triangle.fill" }
        if state.isFinished { return "checkmark.seal.fill" }
        if operation.localizedCaseInsensitiveContains("transfer") { return "arrow.down.circle.fill" }
        if operation.localizedCaseInsensitiveContains("sign") { return "signature" }
        return "hammer.fill"
    }
}

private struct LockScreenBuildActivityView: View {
    let attributes: NX18BuildActivityAttributes
    let state: NX18BuildActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WidgetNX18Mark(
                    theme: IOSWidgetTheme(scheme: .dark, renderingMode: .fullColor),
                    height: 15
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(attributes.gameTitle)
                        .font(IOSWidgetFont.font(14, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("\(attributes.operationKind) · \(attributes.packagingMode)")
                        .font(IOSWidgetFont.font(10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }
                Spacer()
                statusPill
            }

            GradientProgressBar(
                fraction: state.fraction,
                isFailed: state.isFailed,
                isFinished: state.isFinished
            )
            .frame(height: 7)

            HStack {
                Text(state.stage)
                    .font(IOSWidgetFont.font(11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(state.speedText)
                    .font(IOSWidgetFont.font(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(IOSWidgetTheme.cyan)
                Text("·")
                    .foregroundStyle(.white.opacity(0.4))
                Text(state.etaText)
                    .font(IOSWidgetFont.font(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var statusPill: some View {
        Group {
            if state.isFailed {
                Label("Failed", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(IOSWidgetTheme.coral)
            } else if state.isFinished {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Text("\(Int((state.fraction * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(IOSWidgetTheme.cyan)
            }
        }
        .font(IOSWidgetFont.font(12, weight: .bold))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.10)))
    }
}

private struct GradientProgressBar: View {
    let fraction: Double
    let isFailed: Bool
    let isFinished: Bool

    var body: some View {
        GeometryReader { geo in
            let clamped = min(max(fraction, 0.02), 1.0)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.14))
                Capsule(style: .continuous)
                    .fill(barFill)
                    .frame(width: max(8, geo.size.width * clamped))
            }
        }
    }

    private var barFill: LinearGradient {
        if isFailed {
            return LinearGradient(colors: [IOSWidgetTheme.coral, IOSWidgetTheme.switchRed], startPoint: .leading, endPoint: .trailing)
        }
        if isFinished {
            return LinearGradient(colors: [IOSWidgetTheme.cyan, .green], startPoint: .leading, endPoint: .trailing)
        }
        return LinearGradient(
            colors: [IOSWidgetTheme.cyan, IOSWidgetTheme.violet, IOSWidgetTheme.coral],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}
