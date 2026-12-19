import SwiftUI

@main
struct TetherScreenApp: App {
    @State private var store = ScreenStore()
    @State private var updater = ScreenUpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MacListView()
                .environment(store)
                .environment(updater)
                .alert("有新版本", isPresented: Binding(get: { updater.optional != nil }, set: { if !$0 { updater.optional = nil } }),
                       presenting: updater.optional) { info in
                    Button("更新") { updater.openStore(info) }
                    Button("稍后", role: .cancel) {}
                } message: { info in
                    Text("Tether Screen \(info.latestVersion ?? "") 已发布")
                }
                .fullScreenCover(item: Binding(get: { updater.force.map(ForceBox.init) }, set: { _ in })) { box in
                    ScreenForceUpdateView(info: box.info).environment(updater)
                }
                .task { await updater.check() }
                .onChange(of: scenePhase) { _, p in
                    if p == .active {
                        Task { await updater.check() }
                        Task { await store.refresh() }
                    }
                }
        }
    }
}

private struct ForceBox: Identifiable {
    let info: VersionResponse
    var id: String { info.latestVersion ?? "force" }
}
