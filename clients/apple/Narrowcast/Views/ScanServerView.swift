import SwiftUI
import AVFoundation

// Camera QR scanner. Reports the first code it reads and then stops, so a
// code lingering in frame cannot fire the same link twice.
//
// Deliberately dumb: it hands back a raw string and knows nothing about what
// a server link looks like. Parsing, and refusing anything that isn't ours,
// belongs to ServerLink where it is testable without a camera.
struct ScanServerView: View {
    let onScanned: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var authorization = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        NavigationStack {
            Group {
                switch authorization {
                case .authorized:
                    camera
                case .notDetermined:
                    prompt
                default:
                    denied
                }
            }
            .navigationTitle("Scan Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private var camera: some View {
        ZStack {
            CameraPreview(onScanned: onScanned)
                .ignoresSafeArea(edges: .bottom)
            VStack {
                Spacer()
                Text("Point at the code on the other device")
                    .font(.footnote)
                    .padding(10)
                    .background(.ultraThinMaterial, in: .capsule)
                    .padding(.bottom, 28)
            }
        }
    }

    private var prompt: some View {
        ContentUnavailableView {
            Label("Camera Access", systemImage: "camera")
        } description: {
            Text("Narrowcast needs the camera to read a server's code.")
        } actions: {
            Button("Allow Camera") {
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    Task { @MainActor in
                        authorization = granted ? .authorized : .denied
                    }
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var denied: some View {
        ContentUnavailableView {
            Label("Camera Unavailable", systemImage: "camera.fill")
        } description: {
            Text("Enable camera access for Narrowcast in Settings, or add the server by hand.")
        }
    }
}

// AVFoundation preview + metadata output, wrapped for SwiftUI.
private struct CameraPreview: UIViewControllerRepresentable {
    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.onScanned = onScanned
        return controller
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {}
}

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    // One code per presentation. Without this the delegate fires on every
    // frame the code stays in view and the confirm sheet is pushed repeatedly.
    private var hasReported = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        hasReported = false
        // startRunning blocks while the capture graph spins up; off the main
        // thread so the sheet's presentation animation doesn't stutter.
        guard !session.isRunning else { return }
        Task.detached { [session] in session.startRunning() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard session.isRunning else { return }
        Task.detached { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !hasReported,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue else { return }
        hasReported = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onScanned?(value)
    }
}
