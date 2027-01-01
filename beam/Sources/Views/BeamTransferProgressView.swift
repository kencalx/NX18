// Reusable determinate progress cards & global top banner for Mac -> iOS Beaming transfers
// (USB/Wi-Fi direct installs, IPA exports, Single-App cartridge pushes, and wireless Beam Sync downloads).
import SwiftUI

struct BeamTransferProgressCard: View {
    let title: String
    let stage: String
    let badgeText: String?
    let fraction: Double?
    let statsText: String?
    let startedAt: Date
    var compact: Bool = false
    var floating: Bool = false

    init(telemetry: BeamTransferTelemetry, compact: Bool = false, floating: Bool = false) {
        self.title = telemetry.title
        self.stage = telemetry.stage
        self.badgeText = telemetry.stepCount > 1 ? "Step \(telemetry.stepIndex)/\(telemetry.stepCount)" : nil
        self.fraction = telemetry.fraction
        let parts = [telemetry.byteRangeText, telemetry.speedText, telemetry.etaText].compactMap { $0 }
        self.statsText = parts.isEmpty ? nil : parts.joined(separator: " · ")
        self.startedAt = telemetry.startedAt
        self.compact = compact
        self.floating = floating
    }

    init(outgoing: BeamLinkServer.OutgoingBeamTransfer, compact: Bool = false, floating: Bool = false) {
        self.title = "\(outgoing.kindLabel): \(outgoing.gameTitle)"
        self.stage = "Sending to \(outgoing.peerLabel)"
        self.badgeText = "Wireless"
        self.fraction = outgoing.fraction
        let total = ByteCountFormatter.string(fromByteCount: outgoing.totalBytes, countStyle: .file)
        var parts: [String]
        if outgoing.sentBytes > 0 {
            let sent = ByteCountFormatter.string(fromByteCount: min(outgoing.sentBytes, outgoing.totalBytes), countStyle: .file)
            parts = ["\(sent) / \(total)"]
        } else {
            parts = ["Starting · \(total)"]
        }
        if outgoing.bytesPerSecond >= 1024 {
            let mbps = outgoing.bytesPerSecond / (1024.0 * 1024.0)
            parts.append(mbps >= 1.0 ? String(format: "%.1f MB/s", mbps) : String(format: "%.0f KB/s", outgoing.bytesPerSecond / 1024.0))
        }
        if let eta = outgoing.etaSeconds, eta.isFinite, eta >= 1 {
            let sec = Int(eta.rounded())
            parts.append(sec >= 60 ? String(format: "%dm %02ds left", sec / 60, sec % 60) : "\(sec)s left")
        }
        self.statsText = parts.joined(separator: " · ")
        self.startedAt = outgoing.startedAt
        self.compact = compact
        self.floating = floating
    }

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
            let elapsedSec = max(0, Int(context.date.timeIntervalSince(startedAt).rounded()))
            let elapsedStr = String(format: "%d:%02d", elapsedSec / 60, elapsedSec % 60)
            let pctText = fraction.map { "\(min(max(Int(($0 * 100.0).rounded()), 0), 100))%" }

            VStack(alignment: .leading, spacing: compact ? 5 : 7) {
                HStack(spacing: 8) {
                    Image(systemName: "iphone.and.arrow.forward")
                        .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
                        .foregroundStyle(NX18Palette.cyan)
                    Text(title)
                        .font(compact ? .callout.weight(.semibold) : .subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(NX18Palette.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(NX18Palette.cyan.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 6)
                    if let pctText {
                        Text(pctText)
                            .font((compact ? Font.caption : Font.callout).monospacedDigit().weight(.bold))
                            .foregroundStyle(NX18Palette.cyan)
                    }
                }

                NX18Bar(value: fraction, height: compact ? 6 : 7)

                HStack(spacing: 8) {
                    Text(stage)
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(statsText.map { "\($0) · \(elapsedStr)" } ?? elapsedStr)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .padding(compact ? 10 : 12)
            .background {
                RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.96))
                    .overlay {
                        RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous)
                            .fill(NX18Palette.cyan.opacity(0.10))
                    }
                    .shadow(color: .black.opacity(floating ? 0.34 : 0.14), radius: floating ? 12 : 4, y: floating ? 4 : 1)
            }
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous)
                    .strokeBorder(NX18Palette.cyan.opacity(0.38), lineWidth: 1)
            )
        }
    }
}

/// Compact global top banner displayed in Mac Beam when any direct USB/Wi-Fi Beaming action
/// or wireless Beam Sync download to iPhone/iPad is in progress.
struct BeamGlobalTransferBanner: View {
    var body: some View {
        let mgr = IOSWidgetManager.shared
        let outgoing = BeamLinkServer.shared.activeOutgoingTransfers
        if mgr.activeTelemetry != nil || !outgoing.isEmpty {
            VStack(spacing: 6) {
                if let telemetry = mgr.activeTelemetry {
                    BeamTransferProgressCard(telemetry: telemetry, compact: true, floating: true)
                }
                ForEach(outgoing) { transfer in
                    BeamTransferProgressCard(outgoing: transfer, compact: true, floating: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
    }
}
