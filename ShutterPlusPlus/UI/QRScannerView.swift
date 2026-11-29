import AVFoundation
import SwiftUI

struct QRScannerSheet: View {
    let onScan: (ParsedCameraQR) -> Void
    let onManualEntry: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var scannerState: ScannerState = .running

    enum ScannerState {
        case running
        case denied
        case unavailable
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch scannerState {
            case .denied:
                ContentUnavailableView {
                    Label("Camera Access Needed", systemImage: "camera.fill")
                } description: {
                    Text("Enable Camera access in Settings to scan your camera's QR code.")
                } actions: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") {
                            openURL(url)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Enter Wi-Fi Manually") {
                        onManualEntry()
                    }
                    .buttonStyle(.bordered)
                }

            case .unavailable:
                ContentUnavailableView {
                    Label("Camera Unavailable", systemImage: "video.slash")
                } description: {
                    Text("This device doesn't have an available camera for QR scanning.")
                } actions: {
                    Button("Enter Wi-Fi Manually") {
                        onManualEntry()
                    }
                    .buttonStyle(.borderedProminent)
                }

            case .running:
                QRScannerRepresentable(
                    onValidQR: { parsed in
                        onScan(parsed)
                        dismiss()
                    },
                    onStateChange: { newState in
                        scannerState = newState
                    }
                )
                .ignoresSafeArea()

                VStack {
                    HStack {
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .padding()
                    }
                    Spacer()

                    RoundedRectangle(cornerRadius: 20)
                        .stroke(.orange, lineWidth: 2.5)
                        .frame(width: 240, height: 240)

                    Spacer()

                    VStack(spacing: 12) {
                        Text("Scan the QR code on your camera")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())

                        Button {
                            onManualEntry()
                        } label: {
                            Text("Enter Wi-Fi Manually")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .padding(.bottom, 32)
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onValidQR: (ParsedCameraQR) -> Void
    let onStateChange: (QRScannerSheet.ScannerState) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onValidQR = onValidQR
        vc.onStateChange = onStateChange
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onValidQR: ((ParsedCameraQR) -> Void)?
    var onStateChange: ((QRScannerSheet.ScannerState) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "sh.dunkirk.shutterpp.qr-session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var didEmit = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        self.previewLayer = preview

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureAndStart()
                    } else {
                        self?.onStateChange?(.denied)
                    }
                }
            }
        default:
            onStateChange?(.denied)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updatePreviewRotation()
    }

    deinit {
        let session = self.session
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { self.onStateChange?(.unavailable) }
                return
            }

            self.session.beginConfiguration()
            guard self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.onStateChange?(.unavailable) }
                return
            }
            self.session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard self.session.canAddOutput(output) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.onStateChange?(.unavailable) }
                return
            }
            self.session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            self.session.commitConfiguration()

            self.isConfigured = true
            self.session.startRunning()
            DispatchQueue.main.async { self.updatePreviewRotation() }
        }
    }

    private func updatePreviewRotation() {
        guard let connection = previewLayer?.connection else { return }
        let angle: CGFloat
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: angle = 180
        case .landscapeRight: angle = 0
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didEmit else { return }
        for obj in metadataObjects {
            guard let readable = obj as? AVMetadataMachineReadableCodeObject,
                  let value = readable.stringValue,
                  let parsed = CameraQRParser.parse(value) else {
                continue
            }
            didEmit = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            sessionQueue.async { [weak self] in
                self?.session.stopRunning()
            }
            onValidQR?(parsed)
            return
        }
    }
}
