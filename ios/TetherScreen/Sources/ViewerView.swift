import SwiftUI

/// 全屏远程屏幕：画布 + 顶部工具条（可收起）+ 连接状态
struct ViewerView: View {
    let link: MacLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var conn: ScreenConnection
    @State private var keyboard = false
    @State private var toolbar = true
    @State private var hasFrame = false

    init(link: MacLink) {
        self.link = link
        _conn = State(initialValue: ScreenConnection(link: link))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScreenCanvas(connection: conn, keyboard: $keyboard) { hasFrame = true }
                .ignoresSafeArea()
                .opacity(hasFrame ? 1 : 0)
            statusOverlay
        }
        .overlay(alignment: .top) { if toolbar { bar.padding(.top, AppSpace.sm) } }
        .overlay(alignment: .topTrailing) {
            if !toolbar {
                Button { withAnimation(.snappy) { toolbar = true } } label: {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .frame(width: AppSize.toolButton, height: AppSize.toolButton)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("显示工具栏")
                .padding(AppSpace.sm)
            }
        }
        .overlay(alignment: .bottom) {
            if conn.phase == .connected && !conn.control {
                Label("Mac 未授予辅助功能权限，仅可查看", systemImage: "hand.raised")
                    .font(.footnote)
                    .padding(.horizontal, AppSpace.md)
                    .padding(.vertical, AppSpace.sm)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, AppSpace.lg)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            conn.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            conn.stop()
        }
        .onChange(of: scenePhase) { _, p in
            // 退到后台保持连接，回到前台继续使用；连接已失效时才重新连接
            if p == .background { conn.enterBackground() }
            if p == .active { conn.enterForeground() }
        }
        .onChange(of: conn.phase) { _, p in if p != .connected && p != .reconnecting { hasFrame = false } }
    }

    private var bar: some View {
        HStack(spacing: AppSpace.xs) {
            toolButton("xmark", "关闭") { dismiss() }
            VStack(alignment: .leading, spacing: 0) {
                Text(link.macName).font(.footnote.weight(.semibold)).lineLimit(1)
                Text(routeText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, AppSpace.xs)
            if conn.displays.count > 1 {
                Menu {
                    ForEach(conn.displays) { d in
                        Button { conn.selectDisplay(d.id) } label: {
                            if d.id == conn.display { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                        }
                    }
                } label: { toolIcon("rectangle.on.rectangle") }
                .accessibilityLabel("切换显示器")
            }
            Menu {
                Picker("清晰度", selection: $conn.quality) {
                    ForEach(ScreenConnection.Quality.allCases) { q in Text(q.title).tag(q) }
                }
            } label: { toolIcon("dial.medium") }
            .accessibilityLabel("清晰度")
            toolButton(keyboard ? "keyboard.chevron.compact.down" : "keyboard", "键盘") { keyboard.toggle() }
                .disabled(conn.phase != .connected || !conn.control)
            toolButton("chevron.up", "收起工具栏") { withAnimation(.snappy) { toolbar = false } }
        }
        .padding(AppSpace.xs)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var routeText: String {
        switch conn.phase {
        case .connected:
            var s = conn.route == "relay" ? "中转" : "直连"
            if let r = conn.rtt { s += " · \(r) ms" }
            return s
        case .connecting: return "正在连接"
        case .reconnecting: return "正在重连"
        case .failed: return "未连接"
        case .idle: return ""
        }
    }

    private func toolIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.body.weight(.medium))
            .frame(width: AppSize.toolButton, height: AppSize.toolButton)
            .contentShape(Rectangle())
    }

    private func toolButton(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { toolIcon(name) }.accessibilityLabel(label)
    }

    @ViewBuilder private var statusOverlay: some View {
        switch conn.phase {
        case .failed(let msg):
            VStack(spacing: AppSpace.lg) {
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .font(.system(size: AppSize.heroIcon, weight: .light))
                Text(msg).font(.headline).multilineTextAlignment(.center)
                if msg.contains("Tether Screen") || msg.contains("权限") {
                    Text("在 Mac 终端执行 tether screen").font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                HStack(spacing: AppSpace.md) {
                    Button("重试") { conn.retry() }.buttonStyle(.borderedProminent)
                    Button("关闭") { dismiss() }.buttonStyle(.bordered)
                }
            }
            .foregroundStyle(.white)
            .padding(AppSpace.xxl)
        default:
            if !hasFrame {
                VStack(spacing: AppSpace.md) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text(conn.phase == .reconnecting ? "正在重连" : "正在连接 \(link.macName)")
                        .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                }
            }
        }
    }
}
