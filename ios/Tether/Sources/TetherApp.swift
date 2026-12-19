import SwiftUI
import UserNotifications

/// 登记推送令牌，处理通知的展示与点击（通知内容已由通知扩展解密）
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "REPLY", actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: "CONFIRM", actions: [], intentIdentifiers: []),
        ])
        application.registerForRemoteNotifications()
        Task { @MainActor in await AppStore.shared.requestNotifications() }
        Task { try? await center.setBadgeCount(0) }
        return true
    }

    /// 通知扩展解密后把 ref / title / agentId 写进 userInfo；未经扩展处理时在这里再解一次
    private static func target(_ info: [AnyHashable: Any]) -> (agentId: String?, ref: String?, title: String)? {
        if let t = info["title"] as? String { return (info["a"] as? String, info["ref"] as? String, t) }
        guard let (c, l) = PushContent.decrypt(info) else { return nil }
        return (l.agentId, c.data.ref, c.data.title)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let t = Self.target(notification.request.content.userInfo)
        return await MainActor.run {
            let store = AppStore.shared
            guard let t, t.agentId == nil || t.agentId == store.current?.agentId else { return [.banner, .sound, .list] }
            Task { await store.refresh() }
            if let v = store.viewingRef, v == t.ref || store.project(v)?.title == t.title { return [] }
            return [.banner, .sound, .list]
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let t = Self.target(response.notification.request.content.userInfo) else { return }
        await MainActor.run {
            AppStore.shared.open(agentId: t.agentId, ref: t.ref, title: t.title)
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in AppStore.shared.didRegister(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}
}

@main
struct TetherApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var store = AppStore.shared
    @State private var updater = UpdateChecker()
    @State private var lock = AppLock()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(updater)
                .environment(lock)
                .overlay { if lock.locked { LockView().environment(lock) } }
                // 用系统相机扫 Mac 上的二维码会直接打开 tether://pair?…
                .onOpenURL { url in
                    guard let p = API.parsePairing(url.absoluteString) else { return }
                    Task {
                        do {
                            let l = try await API.shared.pair(p)
                            store.added(l)
                            store.show("已连接 \(l.macName)")
                        } catch {
                            store.show(error.localizedDescription, error: true)
                        }
                    }
                }
        }
        .onChange(of: phase) { _, p in
            if p == .background { lock.didEnterBackground() }
            guard p == .active else { return }
            Task {
                await store.refresh()
                await updater.check()
            }
        }
    }
}
