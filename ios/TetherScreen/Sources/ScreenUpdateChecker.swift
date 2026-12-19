import SwiftUI

/// 版本更新提示（全局规范：每个 App 首版就带）。判定在服务端 中转服务器 /v1/app-version：
/// none 不提示；optional 同一版本只提示一次；force 全屏拦截、不可关闭。
/// 冷启动查一次 + 回到前台查（节流 1 小时）；任何失败一律按「无需更新」处理。
@MainActor
@Observable
final class ScreenUpdateChecker {
    var optional: VersionResponse?
    var force: VersionResponse?
    private var lastCheck: Date?

    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func check() async {
        if let l = lastCheck, Date().timeIntervalSince(l) < 3600, force == nil { return }
        lastCheck = Date()
        guard let r = try? await withTimeout(seconds: 5, { try await ScreenAPI.shared.version(Self.current) }) else { return }
        switch r.action {
        case "force":
            force = r
        case "optional":
            let key = "screen.update.prompted." + (r.latestVersion ?? "")
            if !UserDefaults.standard.bool(forKey: key) {
                UserDefaults.standard.set(true, forKey: key)
                optional = r
            }
        default:
            force = nil
        }
    }

    func openStore(_ r: VersionResponse) {
        if let s = r.url, let u = URL(string: s) { UIApplication.shared.open(u) }
    }
}

private func withTimeout<T: Sendable>(seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await op() }
        g.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw CancellationError()
        }
        let r = try await g.next()!
        g.cancelAll()
        return r
    }
}

/// 强制更新：盖住整个 App
struct ScreenForceUpdateView: View {
    let info: VersionResponse
    @Environment(ScreenUpdateChecker.self) private var updater

    var body: some View {
        VStack(spacing: AppSpace.lg) {
            Spacer()
            Image(systemName: "arrow.down.app")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(AppColors.accent)
            Text("需要更新").font(.title2.weight(.semibold))
            Text("当前版本 \(ScreenUpdateChecker.current) 已停止支持，请更新到 \(info.latestVersion ?? "最新版本")。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button { updater.openStore(info) } label: {
                Text("立即更新").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(AppSpace.xxl)
        .interactiveDismissDisabled()
    }
}
