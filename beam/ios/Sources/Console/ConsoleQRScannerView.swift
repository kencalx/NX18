// Switch 2 Liquid Glass X3 QR Scanner sheet for iOS Beam:
// - Live AVCaptureSession QR viewfinder
// - PhotosPicker "Choose Photo..." fallback using CIDetectorTypeQRCode
// - Handles nx18beam://friend, nx18beam://join, Beam Link URLs, and raw NX-/NX18- friend codes.
import AVFoundation
import CoreImage
import PhotosUI
import SwiftUI
import UIKit

enum ConsoleQRPayload: Equatable, Sendable {
    case friendLink(ConsoleParsedFriendLink)
    case friendCode(String)
    case joinRoom(URL)
    case beamLink(host: String, port: UInt16, code: String)
    case unknown(String)

    static func parse(_ raw: String) -> ConsoleQRPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Try nx18beam:// URLs (friend, join, pair)
        if let url = URL(string: trimmed) {
            let scheme = url.scheme?.lowercased() ?? ""
            let host = url.host?.lowercased() ?? ""
            if scheme == "nx18beam" {
                if host == "friend", let parsed = ConsoleSocialFriendLink.parse(url) {
                    return .friendLink(parsed)
                }
                if host == "join" {
                    return .joinRoom(url)
                }
                if (host == "pair" || host == "link"), let pair = parseBeamLinkQuery(url) {
                    return .beamLink(host: pair.host, port: pair.port, code: pair.code)
                }
            }
            // 2. Try generic http(s) Beam Link pairing URLs
            if (scheme == "http" || scheme == "https"), let pair = parseBeamLinkQuery(url) {
                return .beamLink(host: pair.host, port: pair.port, code: pair.code)
            }
        }

        // 3. Raw NX-XXXX-XXXX-XXXX or NX18-XXXX-XXXX-XXXX friend codes
        let upper = trimmed.uppercased()
        if let code = ConsoleSocialCrypto.normalizeFriendCode(upper) {
            return .friendCode(code)
        }
        if upper.hasPrefix("NX18-") {
            let converted = "NX-" + upper.dropFirst(5)
            if let code = ConsoleSocialCrypto.normalizeFriendCode(converted) {
                return .friendCode(code)
            }
        }
        return .unknown(trimmed)
    }

    private static func parseBeamLinkQuery(_ url: URL) -> (host: String, port: UInt16, code: String)? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        func val(_ name: String) -> String? { items.first(where: { $0.name.lowercased() == name })?.value }
        let resolvedHost = val("host") ?? url.host ?? ""
        let port = val("port").flatMap(UInt16.init) ?? url.port.flatMap(UInt16.init) ?? 41818
        guard !resolvedHost.isEmpty, port > 0, let code = val("code"), !code.isEmpty else {
            return nil
        }
        return (resolvedHost, port, code)
    }
}

struct ConsoleQRScannerView: View {
    var title: String = "Scan QR Code"
    var subtitle: String = "Scan a Friend Code, Room Invite, or Beam Link QR."
    let onScanned: (ConsoleQRPayload) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var cameraPermission: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var errorMessage: String?
    @State private var didEmit = false
    @State private var appearance: NX18Appearance = NX18Appearance.current

    private struct ChoosePhotoLabel: View {
        var body: some View {
            Label("Choose Photo…", systemImage: "photo.on.rectangle")
                .font(IOSWidgetFont.font(14, weight: .bold))
                .foregroundStyle(GateColor.text)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .nx18Surface(
                    Capsule(),
                    fill: GateColor.slab.opacity(0.84),
                    hairline: GateColor.hairline,
                    tint: Color.black.opacity(0.16),
                    interactive: true,
                    art: false
                )
        }
    }

    private var hasCameraHardware: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var body: some View {
        ZStack {
            GateColor.page.ignoresSafeArea()

            VStack(spacing: 16) {
                // Header
                HStack(spacing: 10) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(GateColor.line)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .nxFont(.title3, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text(subtitle)
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 36, height: 36)
                            .nx18Surface(
                                Circle(),
                                fill: GateColor.slab.opacity(0.78),
                                hairline: GateColor.hairline,
                                tint: Color.black.opacity(0.16),
                                interactive: true,
                                art: true
                            )
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Close QR Scanner")
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                // Viewfinder Card
                ZStack {
                    if hasCameraHardware && cameraPermission == .authorized {
                        ConsoleQRCameraPreview { code in
                            handleRawString(code)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(
                                AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center),
                                lineWidth: 2.5
                            )
                            .frame(width: 220, height: 220)
                            .shadow(color: IOSWidgetTheme.cyan.opacity(0.35), radius: 12)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: cameraPermission == .denied ? "camera.fill" : "qrcode.viewfinder")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(GateColor.line)
                            Text(cameraStatusHeadline)
                                .nxFont(.headline, weight: .bold)
                                .foregroundStyle(GateColor.text)
                            Text(cameraStatusDetail)
                                .nxFont(.caption)
                                .foregroundStyle(GateColor.muted)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            if hasCameraHardware && cameraPermission == .notDetermined {
                                Button {
                                    Task {
                                        let granted = await AVCaptureDevice.requestAccess(for: .video)
                                        cameraPermission = granted ? .authorized : .denied
                                    }
                                } label: {
                                    Text("Enable Camera")
                                        .nxFont(.caption, weight: .bold)
                                        .foregroundStyle(GateColor.ink)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(Capsule().fill(GateColor.chosen))
                                }
                                .buttonStyle(NX18PressStyle())
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .nx18Surface(
                            RoundedRectangle(cornerRadius: 24, style: .continuous),
                            fill: GateColor.slab.opacity(0.78),
                            hairline: GateColor.hairline,
                            tint: Color.black.opacity(0.14),
                            interactive: false,
                            art: false
                        )
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 360)
                .padding(.horizontal, 18)

                if let errorMessage {
                    Text(errorMessage)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(NX18Palette.coral)
                        .padding(.horizontal, 18)
                }

                // Choose Photo fallback
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    ChoosePhotoLabel()
                }
                .buttonStyle(NX18PressStyle())
                .padding(.horizontal, 18)

                Spacer()
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear {
            appearance = NX18Appearance.current
            if hasCameraHardware && cameraPermission == .notDetermined {
                Task {
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    cameraPermission = granted ? .authorized : .denied
                }
            }
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task { await decodePhoto(newItem) }
        }
    }

    private var cameraStatusHeadline: String {
        if !hasCameraHardware { return "Camera Unavailable" }
        if cameraPermission == .denied || cameraPermission == .restricted { return "Camera Access Needed" }
        return "Allow Camera Access"
    }

    private var cameraStatusDetail: String {
        if !hasCameraHardware { return "Use Choose Photo… below to scan a QR screenshot or saved image." }
        if cameraPermission == .denied || cameraPermission == .restricted {
            return "Enable Camera access in Settings, or pick a QR code image from Photos below."
        }
        return "Point your camera at an NX 18 Beam QR code, or choose one from Photos."
    }

    private func handleRawString(_ raw: String) {
        guard !didEmit, let payload = ConsoleQRPayload.parse(raw) else { return }
        if case .unknown = payload {
            errorMessage = "Unrecognized QR code."
            return
        }
        didEmit = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
        onScanned(payload)
    }

    private func decodePhoto(_ item: PhotosPickerItem) async {
        errorMessage = nil
        guard let data = try? await item.loadTransferable(type: Data.self),
              let uiImage = UIImage(data: data),
              let ciImage = CIImage(image: uiImage) else {
            errorMessage = "Could not load selected image."
            return
        }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: ciImage) as? [CIQRCodeFeature] ?? []
        guard let msg = features.compactMap(\.messageString).first else {
            errorMessage = "No QR code found in that image."
            return
        }
        handleRawString(msg)
    }
}

private struct ConsoleQRCameraPreview: UIViewRepresentable {
    let onDetect: @MainActor @Sendable (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDetect: onDetect) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        context.coordinator.start(in: view)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        private let onDetect: @MainActor @Sendable (String) -> Void
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "org.nx18.beam.ios.qr")

        init(onDetect: @escaping @MainActor @Sendable (String) -> Void) {
            self.onDetect = onDetect
        }

        func start(in view: PreviewView) {
            view.previewLayer.session = session
            view.previewLayer.videoGravity = .resizeAspectFill
            sessionQueue.async { [weak self] in
                guard let self,
                      let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else { return }
                self.session.beginConfiguration()
                self.session.addInput(input)
                let output = AVCaptureMetadataOutput()
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    output.metadataObjectTypes = [.qr]
                }
                self.session.commitConfiguration()
                self.session.startRunning()
            }
        }

        func stop() {
            sessionQueue.async { [weak self] in
                guard let self, self.session.isRunning else { return }
                self.session.stopRunning()
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let qr = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  qr.type == .qr,
                  let value = qr.stringValue else { return }
            let handler = onDetect
            Task { @MainActor in handler(value) }
        }
    }
}
