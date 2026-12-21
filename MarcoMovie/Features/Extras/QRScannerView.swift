import AVFoundation
import SwiftUI
import UIKit

/// 扫码导入：AVFoundation 原生扫码（对齐安卓 ZXing 扫码），
/// 扫描订阅地址/配置二维码，回调文本给调用方。
struct QRScannerView: View {
    let onScan: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum CameraAuthState { case checking, authorized, denied }
    @State private var authState: CameraAuthState = .checking

    var body: some View {
        NavigationStack {
            Group {
                switch authState {
                case .checking:
                    ZStack {
                        Color.black.ignoresSafeArea()
                        ProgressView().tint(.white)
                    }
                case .authorized:
                    QRScannerRepresentable { text in
                        onScan(text)
                        dismiss()
                    }
                    .ignoresSafeArea()
                case .denied:
                    VStack(spacing: 14) {
                        Image(systemName: "camera.fill").font(.largeTitle)
                        Text("需要相机权限才能扫码").font(.headline)
                        Text("请在系统设置中允许 缤果TV 使用相机。")
                            .font(.subheadline).foregroundColor(.secondary)
                        Button("前往系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(MMDesign.onInk)
                        .frame(height: 44)
                        .padding(.horizontal, 24)
                        .background(MMDesign.ink, in: Capsule())
                        .padding(.top, 4)
                    }
                    .padding()
                }
            }
            .navigationTitle("扫码导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { refreshAuthorization() }
        }
    }

    private func refreshAuthorization() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authState = .authorized
        case .notDetermined:
            authState = .checking
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    authState = granted ? .authorized : .denied
                }
            }
        default:
            authState = .denied
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onScan = onScan
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "mm.qr.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false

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
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
        sessionQueue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !didScan,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let text = object.stringValue, !text.isEmpty else { return }
        didScan = true
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        AppLogger.shared.log("QR", "扫码成功 length=\(text.count)")
        onScan?(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
