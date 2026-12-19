import SwiftUI

/// 配对页：没有 Mac 时整页显示，之后从「添加 Mac」以弹层打开。
/// 已在 Tether 中配对的 Mac 会自动出现，无需重复配对。
struct ScreenPairView: View {
    var asSheet = false
    @Environment(ScreenStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var busy = false
    @State private var error: String?

    static let installCommand = "curl -fsSL https://relay.example.com/install.sh | sh"
    static let screenCommand = "tether screen"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpace.xxl) {
                if !asSheet {
                    VStack(alignment: .leading, spacing: AppSpace.sm) {
                        Image(systemName: "display")
                            .font(.system(size: AppSize.heroIcon))
                            .foregroundStyle(AppColors.accent)
                        Text("Tether Screen").font(.largeTitle.bold())
                        Text("在 iPhone 上查看和操控 Mac 屏幕")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, AppSpace.xxl)
                }

                step(1, "在 Mac 终端执行安装命令") {
                    command(Self.installCommand)
                    ShareLink(item: Self.installCommand) {
                        Label("发送到 Mac", systemImage: "square.and.arrow.up")
                    }
                    .font(.subheadline)
                }

                step(2, "扫描终端显示的二维码") {
                    Button { scanning = true } label: {
                        Label("扫描二维码", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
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

                step(3, "开启远程屏幕并授权") {
                    command(Self.screenCommand)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(AppColors.danger)
                }

                if !store.links.contains(where: \.demo) {
                    Divider()
                    Button { Task { await demo() } } label: {
                        Label("体验演示", systemImage: "play.circle").frame(maxWidth: .infinity)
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

    private func command(_ text: String) -> some View {
        HStack(alignment: .top, spacing: AppSpace.sm) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                UIPasteboard.general.string = text
                store.show("已复制")
            } label: { Image(systemName: "doc.on.doc") }
                .accessibilityLabel("复制命令")
        }
        .padding(AppSpace.md)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: AppRadius.md))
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
        guard let p = ScreenAPI.parsePairing(text) else { error = "配对码无效"; return }
        await pair(p, demo: false)
    }

    private func demo() async {
        busy = true
        defer { busy = false }
        do {
            let p = try await ScreenAPI.shared.demoPairing()
            await pair(p, demo: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func pair(_ p: ScreenAPI.PairInfo, demo: Bool) async {
        error = nil
        busy = true
        defer { busy = false }
        do {
            let link = try await ScreenAPI.shared.pair(p, demo: demo)
            store.added(link)
            store.show("已连接 \(link.macName)")
            if asSheet { dismiss() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
