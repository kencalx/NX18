// X3 Liquid Glass QR scanner sheet for Mac Beam: live camera (AVCaptureSession + CIDetector),
// Choose QR Image (NSOpenPanel), and Scan Clipboard (NSPasteboard).
import AppKit
import AVFoundation
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

enum ParsedQRPayload: Equatable, Sendable {
    case friend(code: String, name: String?, signingPubKey: String?, agreementPubKey: String?)
    case roomJoin(url: URL)
    case beamLink(url: URL)
    case unknown(String)
}

enum NX18QRPayloadParser {
    nonisolated static func parse(_ raw: String) -> ParsedQRPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown(raw) }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            if scheme == "nx18beam" {
                let host = url.host?.lowercased() ?? ""
                if host == "friend" {
                    if let full = SocialFriendLink.parse(url) {
                        return .friend(
                            code: full.friendCode,
                            name: full.displayName,
                            signingPubKey: full.signingPublicKeyBase64,
                            agreementPubKey: full.agreementPublicKeyBase64
                        )
                    }
                    // Reject links carrying unvalidated pk/ek parameters that failed SocialFriendLink.parse.
                    if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                       let items = comps.queryItems,
                       items.contains(where: { $0.name.lowercased() == "pk" || $0.name.lowercased() == "ek" }) {
                        return .unknown(trimmed)
                    }
                    if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                       let codeItem = comps.queryItems?.first(where: { $0.name.lowercased() == "code" })?.value,
                       let code = normalizeAnyFriendCode(codeItem) {
                        let name = comps.queryItems?.first(where: { $0.name.lowercased() == "name" })?.value
                        return .friend(code: code, name: name, signingPubKey: nil, agreementPubKey: nil)
                    }
                } else if host == "join" {
                    return .roomJoin(url: url)
                } else if host == "link" || host == "pair" {
                    return .beamLink(url: url)
                }
            } else if scheme == "nx18link" || scheme == "http" || scheme == "https" {
                return .beamLink(url: url)
            }
        }

        if let code = normalizeAnyFriendCode(trimmed) {
            return .friend(code: code, name: nil, signingPubKey: nil, agreementPubKey: nil)
        }
        return .unknown(trimmed)
    }

    /// Accepts both `NX-XXXX-XXXX-XXXX` and `NX18-XXXX-XXXX-XXXX` (and raw 12 digits).
    nonisolated static func normalizeAnyFriendCode(_ raw: String) -> String? {
        let up = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let direct = SocialCrypto.normalizeFriendCode(up) {
            return direct
        }
        if up.hasPrefix("NX18-") {
            let suffix = String(up.dropFirst(5))
            if let norm = SocialCrypto.normalizeFriendCode("NX-" + suffix) {
                return norm
            }
        }
        return nil
    }

    private static let detectorLock = NSLock()
    private nonisolated(unsafe) static var cachedDetector: CIDetector?

    private nonisolated static func sharedQRDetector() -> CIDetector? {
        detectorLock.lock()
        defer { detectorLock.unlock() }
        if let existing = cachedDetector { return existing }
        let created = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        cachedDetector = created
        return created
    }

    nonisolated static func detectQRStrings(in ciImage: CIImage) -> [String] {
        guard let detector = sharedQRDetector() else {
            return []
        }
        return detector.features(in: ciImage)
            .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    nonisolated static func detectQRStrings(in nsImage: NSImage) -> [String] {
        guard let tiff = nsImage.tiffRepresentation,
              let ci = CIImage(data: tiff) else {
            return []
        }
        return detectQRStrings(in: ci)
    }
}

private final class QRCameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.nx18.beam.qr.camera")
    private let lock = NSLock()
    private var lastDetectTime: CFAbsoluteTime = 0
    private var didFinish = false
    private var cancelled = false
    var onPayload: (@Sendable (String) -> Void)?
    var onStateChange: (@Sendable (String?) -> Void)?

    func start() {
        lock.withLock {
            cancelled = false
            didFinish = false
        }
        queue.async { [weak self] in
            self?.configureAndStart()
        }
    }

    func stop() {
        lock.withLock { cancelled = true }
        queue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func resumeScanning() {
        let canResume: Bool = lock.withLock {
            guard !cancelled else { return false }
            didFinish = false
            lastDetectTime = CFAbsoluteTimeGetCurrent()
            return true
        }
        guard canResume else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let isCancelled = self.lock.withLock { self.cancelled }
            guard !isCancelled else { return }
            if !self.session.isRunning && !self.session.inputs.isEmpty {
                self.session.startRunning()
            }
        }
    }

    private func configureAndStart() {
        if lock.withLock({ cancelled }) { return }
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .denied || auth == .restricted {
            onStateChange?("Camera permission is disabled in System Settings. You can still scan from an image or clipboard.")
            return
        }
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if self.lock.withLock({ self.cancelled }) { return }
                if granted {
                    self.queue.async { [weak self] in self?.configureAndStart() }
                } else {
                    self.onStateChange?("Camera access was declined. Use Choose QR Image… or Scan Clipboard instead.")
                }
            }
            return
        }

        if lock.withLock({ cancelled }) { return }

        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices
        guard let device = devices.first else {
            onStateChange?("No camera detected. Connect a FaceTime / Continuity Camera, or choose a QR image.")
            return
        }

        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = .medium

        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            onStateChange?("Could not open the selected camera.")
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            onStateChange?("Camera output is unavailable.")
            return
        }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
        onStateChange?(nil)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CFAbsoluteTimeGetCurrent()
        let shouldScan: Bool = lock.withLock {
            if didFinish || now - lastDetectTime < 0.2 { return false }
            lastDetectTime = now
            return true
        }
        guard shouldScan, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pb)
        if let first = NX18QRPayloadParser.detectQRStrings(in: ci).first {
            lock.withLock { didFinish = true }
            session.stopRunning()
            onPayload?(first)
        }
    }
}

private struct QRCameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = v.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer = layer
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let layer = nsView.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
        }
    }
}

struct QRScannerSheet: View {
    var title: String = "Scan QR Code"
    var subtitle: String = "Point your FaceTime or Continuity Camera at a Friend Code, Room Invite, or Beam Link QR."
    let onScanned: (ParsedQRPayload) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var camera = QRCameraController()
    @State private var cameraMessage: String? = "Starting camera…"
    @State private var scanError: String?

    var body: some View {
        let isLight = scheme == .light
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                    Text(subtitle)
                        .nxFont(.caption)
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(2)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(GateColor.text)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(GateColor.well))
                        .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
                .keyboardShortcut(.cancelAction)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(GateColor.well)
                QRCameraPreviewView(session: camera.session)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .opacity(cameraMessage == nil ? 1 : 0)

                if let msg = cameraMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "camera.metering.unknown")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(GateColor.line)
                        Text(msg)
                            .nxFont(.callout)
                            .foregroundStyle(GateColor.muted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    }
                    .padding(24)
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(GateColor.line.opacity(0.85), lineWidth: 2.5)
                        .frame(width: 180, height: 180)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 270)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(GateColor.hairline, lineWidth: 1)
            )

            if let scanError {
                Text(scanError)
                    .nxFont(.caption, weight: .medium)
                    .foregroundStyle(NX18Palette.coral)
            }

            HStack(spacing: 10) {
                Button { chooseImage() } label: {
                    Label("Choose QR Image…", systemImage: "photo.on.rectangle")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())

                Button { scanClipboard() } label: {
                    Label("Scan Clipboard", systemImage: "doc.on.clipboard")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())

                Spacer()
            }
        }
        .padding(18)
        .frame(width: 460)
        .background(isLight ? GateColor.page : GateColor.slab.opacity(0.95))
        .nxTextRoot()
        .tint(GateColor.line)
        .onAppear {
            camera.onStateChange = { msg in
                Task { @MainActor in cameraMessage = msg }
            }
            camera.onPayload = { raw in
                Task { @MainActor in finish(with: raw) }
            }
            camera.start()
        }
        .onDisappear {
            camera.stop()
        }
    }

    private func chooseImage() {
        scanError = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) {
            if let raw = NX18QRPayloadParser.detectQRStrings(in: img).first {
                finish(with: raw)
            } else {
                scanError = "No QR code found in that image."
            }
        }
    }

    private func scanClipboard() {
        scanError = nil
        let pb = NSPasteboard.general
        if let img = NSImage(pasteboard: pb), let raw = NX18QRPayloadParser.detectQRStrings(in: img).first {
            finish(with: raw)
            return
        }
        if let str = pb.string(forType: .string), !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finish(with: str)
            return
        }
        scanError = "Clipboard does not contain a QR code image, link, or Friend Code."
    }

    private func finish(with raw: String) {
        let parsed = NX18QRPayloadParser.parse(raw)
        if case .unknown = parsed {
            scanError = "Unrecognized QR code: \(raw.prefix(64))"
            camera.resumeScanning()
            return
        }
        onScanned(parsed)
        dismiss()
    }
}
