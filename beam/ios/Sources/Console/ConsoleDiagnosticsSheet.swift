// In-app Session Diagnostics & Log Viewer sheet for iOS Beam.
import SwiftUI
import UIKit

struct ConsoleDiagnosticsSheet: View {
    let game: ConsoleGameItem

    @Environment(\.dismiss) private var dismiss
    @State private var report = BeamDiagnosticsExporter.LogDiagnosticsReport()
    @State private var isLoading = true
    @State private var copiedNotice = false
    @State private var copiedDiscordNotice = false
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedAction: Int = 0   // 0: Discord report, 1: Copy Summary, 2: Export .zip

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    statusBanner
                    metricsGrid

                    if !report.crashMarkers.isEmpty {
                        sectionCard(title: "Fatal Crash Markers", icon: "exclamationmark.octagon.fill", tint: IOSWidgetTheme.coral) {
                            ForEach(report.crashMarkers, id: \.self) { marker in
                                Text(marker)
                                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(IOSWidgetTheme.coral)
                            }
                        }
                    }

                    if !report.redLines.isEmpty {
                        sectionCard(title: "[RED] Lines (\(report.totalRedCount) total)", icon: "exclamationmark.triangle.fill", tint: .orange) {
                            ForEach(Array(report.redLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    sectionCard(title: "Recent Log Tail (\(report.tailLines.count) lines)", icon: "doc.text.fill", tint: IOSWidgetTheme.cyan) {
                        if report.tailLines.isEmpty {
                            Text(isLoading ? "Reading session log…" : "No log entries yet. Launch the game once to capture a session log.")
                                .font(IOSWidgetFont.font(12))
                                .foregroundStyle(.white.opacity(0.62))
                        } else {
                            ScrollView(.horizontal, showsIndicators: true) {
                                Text(report.tailLines.joined(separator: "\n"))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.84))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    if let exportError {
                        Text(exportError)
                            .font(IOSWidgetFont.font(12))
                            .foregroundStyle(IOSWidgetTheme.coral)
                    }

                    VStack(spacing: 10) {
                        Button {
                            let discordText = BeamDiagnosticsExporter.discordTesterReport(for: game)
                            UIPasteboard.general.string = discordText
                            copiedDiscordNotice = true
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                copiedDiscordNotice = false
                            }
                        } label: {
                            Label(
                                copiedDiscordNotice ? "Copied!" : "Copy Discord Tester Report",
                                systemImage: copiedDiscordNotice ? "checkmark" : "text.bubble.fill"
                            )
                            .font(IOSWidgetFont.font(13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Capsule().fill(Color.indigo.opacity(0.85)))
                            .beamControllerCapsuleFocus(padActive && focusedAction == 0)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = BeamDiagnosticsExporter.formattedSummary(for: game, report: report)
                                copiedNotice = true
                                Task {
                                    try? await Task.sleep(for: .seconds(2))
                                    copiedNotice = false
                                }
                            } label: {
                                Label(copiedNotice ? "Copied!" : "Copy Summary", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                                    .font(IOSWidgetFont.font(13, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Capsule().fill(Color.white.opacity(0.14)))
                                    .beamControllerCapsuleFocus(padActive && focusedAction == 1)
                            }
                            .buttonStyle(.plain)

                            Button {
                                exportBundle()
                            } label: {
                                Label("Export .zip", systemImage: "square.and.arrow.up")
                                    .font(IOSWidgetFont.font(13, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Capsule().fill(IOSWidgetTheme.cyan))
                                    .beamControllerCapsuleFocus(padActive && focusedAction == 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(red: 0.06, green: 0.07, blue: 0.10).ignoresSafeArea())
            .navigationTitle("Session Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                isLoading = true
                let loaded = await Task.detached(priority: .userInitiated) {
                    BeamDiagnosticsExporter.loadReport(for: game)
                }.value
                report = loaded
                isLoading = false
            }
            .sheet(isPresented: Binding(get: { exportURL != nil }, set: { if !$0 { exportURL = nil } })) {
                if let url = exportURL {
                    BeamActivityShareSheet(items: [url])
                }
            }
            .onAppear {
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
    }

    private func handlePad(_ action: BeamPadAction) {
        switch action {
        case .cancel:
            dismiss()
        case .up, .left:
            padActive = true
            focusedAction = max(0, focusedAction - 1)
        case .down, .right:
            padActive = true
            focusedAction = min(2, focusedAction + 1)
        case .confirm:
            if focusedAction == 0 {
                UIPasteboard.general.string = BeamDiagnosticsExporter.discordTesterReport(for: game)
                copiedDiscordNotice = true
                Task { try? await Task.sleep(for: .seconds(2)); copiedDiscordNotice = false }
            } else if focusedAction == 1 {
                UIPasteboard.general.string = BeamDiagnosticsExporter.formattedSummary(for: game, report: report)
                copiedNotice = true
                Task { try? await Task.sleep(for: .seconds(2)); copiedNotice = false }
            } else {
                exportBundle()
            }
        default:
            break
        }
    }

    private var statusBanner: some View {
        let tint: Color = !report.crashMarkers.isEmpty ? IOSWidgetTheme.coral : (report.totalRedCount > 0 ? .orange : .green)
        let icon = !report.crashMarkers.isEmpty ? "exclamationmark.octagon.fill" : (report.totalRedCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(report.statusLabel)
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(game.name) · \(game.titleID.uppercased())")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(tint.opacity(0.45), lineWidth: 1))
    }

    private var metricsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            metricTile("[RED] Lines", value: "\(report.totalRedCount)", color: report.totalRedCount > 0 ? .orange : .white)
            metricTile("PSO Entries", value: "\(report.psoCount)", color: IOSWidgetTheme.cyan)
            metricTile("Peak RAM", value: report.peakMemoryMB.map { "\($0) MB" } ?? "—", color: .mint)
            metricTile("Log Size", value: ByteCountFormatter.string(fromByteCount: report.logSizeBytes, countStyle: .file), color: .white.opacity(0.85))
        }
    }

    private func metricTile(_ label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(IOSWidgetFont.font(11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func sectionCard<Content: View>(title: String, icon: String, tint: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(IOSWidgetFont.font(13, weight: .bold))
                .foregroundStyle(tint)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func exportBundle() {
        Task {
            do {
                exportError = nil
                let url = try await Task.detached(priority: .userInitiated) {
                    try BeamDiagnosticsExporter.exportBundle(for: game)
                }.value
                exportURL = url
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}
