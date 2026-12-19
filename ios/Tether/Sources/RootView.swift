import SwiftUI

struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(UpdateChecker.self) private var updater

    var body: some View {
        @Bindable var store = store
        @Bindable var updater = updater
        Group {
            if store.paired {
                NavigationStack(path: $store.path) {
                    ProjectListView()
                        .navigationDestination(for: String.self) { ref in
                            ChatView(ref: ref)
                        }
                }
            } else {
                NavigationStack { PairView() }
            }
        }
        .overlay(alignment: .top) { ToastView() }
        .task { await updater.check() }   // 冷启动检查一次；回到前台的检查在 TetherApp 里
        #if DEBUG
        // 仅调试包：模拟器截图验收用。SIMCTL_CHILD_TETHER_PAIR=<配对链接 | demo>、TETHER_OPEN=<项目名>
        .task {
            let env = ProcessInfo.processInfo.environment
            if !store.paired, let v = env["TETHER_PAIR"] {
                let p = v == "demo" ? try? await API.shared.demoPairing() : API.parsePairing(v)
                if let p, let l = try? await API.shared.pair(p, demo: v == "demo") { store.added(l) }
            }
            if let t = env["TETHER_OPEN"] { await store.refresh(); store.open(title: t) }
        }
        #endif
        .alert("发现新版本", isPresented: Binding(get: { updater.optional != nil }, set: { if !$0 { updater.optional = nil } }),
               presenting: updater.optional) { info in
            Button("稍后") {}
            Button("更新") { updater.openStore(info) }
        } message: { info in
            Text("版本 \(info.latestVersion ?? "") 已发布。")
        }
        .fullScreenCover(item: Binding(get: { updater.force.map(ForceItem.init) }, set: { _ in })) { item in
            ForceUpdateView(info: item.info)
        }
    }
}

private struct ForceItem: Identifiable {
    let info: VersionResponse
    var id: String { info.latestVersion ?? "force" }
}

/// 顶部提示条，2.6 秒后自动消失
struct ToastView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let t = store.toast {
            Text(t.text)
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, AppSpace.lg)
                .padding(.vertical, AppSpace.md)
                .background(t.isError ? AppColors.danger : Color.black.opacity(0.85), in: Capsule())
                .padding(.top, AppSpace.sm)
                .padding(.horizontal, AppSpace.lg)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: t.id) {
                    try? await Task.sleep(for: .seconds(2.6))
                    withAnimation { if store.toast?.id == t.id { store.toast = nil } }
                }
        }
    }
}
