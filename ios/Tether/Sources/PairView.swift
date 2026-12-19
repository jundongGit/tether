import SwiftUI
import AVFoundation

/// 配对页：首次使用时是整页，之后从「添加 Mac」以弹层打开
struct PairView: View {
    var asSheet = false
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var busy = false
    @State private var error: String?

    static let installCommand = "curl -fsSL https://relay.example.com/install.sh | sh"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpace.xxl) {
                if !asSheet {
                    VStack(alignment: .leading, spacing: AppSpace.sm) {
                        Image(systemName: "link.circle.fill")
                            .font(.system(size: AppSize.heroIcon))
                            .foregroundStyle(AppColors.accent)
                        Text("Tether").font(.largeTitle.bold())
                        Text("在 iPhone 上查看和回复 Mac 上的 Claude Code")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, AppSpace.xxl)
                }

                step(1, "在 Mac 终端执行安装命令") {
                    HStack(alignment: .top, spacing: AppSpace.sm) {
                        Text(Self.installCommand)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            UIPasteboard.general.string = Self.installCommand
                            store.show("已复制")
                        } label: { Image(systemName: "doc.on.doc") }
                            .accessibilityLabel("复制命令")
                    }
                    .padding(AppSpace.md)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: AppRadius.md))
                    ShareLink(item: Self.installCommand) {
                        Label("发送到 Mac", systemImage: "square.and.arrow.up")
                    }
                    .font(.subheadline)
                }

                step(2, "扫描终端显示的二维码") {
                    Button { scanning = true } label: {
                        Label("扫描二维码", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    PasteButton(payloadType: String.self) { items in
                        guard let s = items.first else { return }
                        Task { await pair(text: s) }
                    }
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(AppColors.danger)
                }

                if !store.links.contains(where: \.demo) {
                    Divider()
                    Button { Task { await demo() } } label: {
                        Label("体验演示", systemImage: "play.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                HStack(spacing: AppSpace.lg) {
                    Link("隐私政策", destination: URL(string: "https://relay.example.com/privacy")!)
                    Link("技术支持", destination: URL(string: "https://relay.example.com/support")!)
                }
                .font(.footnote)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, AppSpace.xl)
            .padding(.bottom, AppSpace.xxl)
        }
        .disabled(busy)
        .overlay { if busy { ProgressView().controlSize(.large) } }
        .navigationTitle(asSheet ? "添加 Mac" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if asSheet { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .fullScreenCover(isPresented: $scanning) {
            QRScannerView { code in
                scanning = false
                Task { await pair(text: code) }
            } onCancel: { scanning = false }
        }
    }

    private func step<C: View>(_ n: Int, _ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: AppSpace.md) {
            HStack(spacing: AppSpace.sm) {
                Text("\(n)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: AppSize.optionIndex, height: AppSize.optionIndex)
                    .background(AppColors.accent, in: Circle())
                Text(title).font(.headline)
            }
            content()
        }
    }

    private func pair(text: String) async {
        guard let p = API.parsePairing(text) else { error = "配对码无效"; return }
        await pair(p, demo: false)
    }

    private func demo() async {
        busy = true
        defer { busy = false }
        do {
            let p = try await API.shared.demoPairing()
            await pair(p, demo: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func pair(_ p: API.PairInfo, demo: Bool) async {
        error = nil
        busy = true
        defer { busy = false }
        do {
            let link = try await API.shared.pair(p, demo: demo)
            store.added(link)
            store.show("已连接 \(link.macName)")
            if asSheet { dismiss() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 摄像头扫码（AVFoundation，所有机型可用）
struct QRScannerView: View {
    var onCode: (String) -> Void
    var onCancel: () -> Void
    @State private var denied = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if denied {
                ContentUnavailableView {
                    Label("无法使用相机", systemImage: "camera.fill")
                } description: {
                    Text("请在「设置 > Tether」中允许访问相机")
                } actions: {
                    Button("打开设置") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                }
                .foregroundStyle(.white)
            } else {
                CameraScanner(onCode: onCode).ignoresSafeArea()
                RoundedRectangle(cornerRadius: AppRadius.md)
                    .stroke(.white, lineWidth: 3)
                    .frame(width: AppSize.scanFrame, height: AppSize.scanFrame)
            }
        }
        .overlay(alignment: .topLeading) {
            Button { onCancel() } label: {
                Image(systemName: "xmark")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: AppSize.sendButton, height: AppSize.sendButton)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("关闭")
            .padding(AppSpace.lg)
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: break
            case .notDetermined: denied = !(await AVCaptureDevice.requestAccess(for: .video))
            default: denied = true
            }
        }
    }
}

private struct CameraScanner: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ vc: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            guard session.canAddOutput(out) else { return }
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: .main)
            out.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            preview = layer
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let s = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, s.hasPrefix("tether://") else { return }
            done = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(s)
        }
    }
}
