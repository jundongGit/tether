import AppKit
import SwiftUI
import WebRTC
import ScreenCaptureKit

enum App {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    /// 由 tether 安装的登录项启动（launchd 会在退出后自动拉起）
    static let managed = ProcessInfo.processInfo.environment["TETHER_SCREEN_AGENT"] == "1"
    static let showSetupNote = Notification.Name("com.example.tether.screen.setup")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var server: LocalServer!
    private var sessions: [RemoteSession] = []
    private let lock = NSLock()
    private var status: NSStatusItem?
    private var setupWindow: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        // 已有实例在运行：让它打开授权窗口，自己退出
        let me = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").contains(where: { $0.processIdentifier != me }) {
            DistributedNotificationCenter.default().postNotificationName(App.showSetupNote, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: App.showSetupNote, object: nil, queue: .main) { [weak self] _ in self?.showSetup() }
        NotificationCenter.default.addObserver(forName: .sessionsChanged, object: nil, queue: .main) { [weak self] _ in self?.refreshStatus() }

        do {
            server = try LocalServer { [weak self] m, p, b in await self?.route(m, p, b) ?? (500, ["error": "unavailable"]) }
            server.start()
        } catch {
            NSLog("无法启动本机接口：\(error)")
            exit(1)
        }
        setupStatusItem()
        if !App.managed || CommandLine.arguments.contains("--setup") { showSetup() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSetup()
        return true
    }

    func applicationWillTerminate(_ n: Notification) {
        lock.withLock { sessions }.forEach { $0.close() }
        server?.stop()
    }

    // MARK: 本机接口

    private func route(_ method: String, _ path: String, _ body: Data) async -> (Int, Any) {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch (method, path) {
        case ("GET", "/status"):
            return (200, statusJSON())
        case ("POST", "/offer"):
            return await offer(json)
        case ("POST", "/close"):
            let list = lock.withLock { sessions }
            for s in list where (json["id"] as? String).map({ $0 == s.id }) ?? ((json["owner"] as? String).map { $0 == s.owner } ?? true) { s.close() }
            return (200, ["ok": true])
        case ("POST", "/setup"):
            await MainActor.run { showSetup() }
            return (200, ["ok": true])
        default:
            return (404, ["error": "not found"])
        }
    }

    private func statusJSON() -> [String: Any] {
        let list = lock.withLock { sessions }
        return [
            "version": App.version,
            "screenRecording": CGPreflightScreenCaptureAccess(),
            "accessibility": AXIsProcessTrusted(),
            "displays": DisplayInfo.all().map(\.json),
            "sessions": list.map { ["id": $0.id, "owner": $0.owner, "connected": $0.connected, "route": $0.route,
                                    "since": Int($0.createdAt.timeIntervalSince1970 * 1000)] },
        ]
    }

    private func offer(_ j: [String: Any]) async -> (Int, Any) {
        guard let sdp = j["sdp"] as? String, sdp.count < 64_000 else { return (400, ["error": "缺少 offer"]) }
        guard CGPreflightScreenCaptureAccess() else { return (403, ["error": "Mac 未授予屏幕录制权限", "code": "screen-permission"]) }
        let owner = j["owner"] as? String ?? "local"
        // 同一台手机重连时替换旧连接；同时最多 3 路
        let old = lock.withLock { sessions.filter { $0.owner == owner } }
        old.forEach { $0.close() }
        if lock.withLock({ sessions.count }) >= 3 { return (429, ["error": "同时连接的设备过多"]) }

        let ice = (j["iceServers"] as? [[String: Any]] ?? []).compactMap { s -> RTCIceServer? in
            let urls = (s["urls"] as? [String]) ?? ((s["urls"] as? String).map { [$0] } ?? [])
            let valid = urls.filter { $0.hasPrefix("stun:") || $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }
            guard !valid.isEmpty else { return nil }
            return RTCIceServer(urlStrings: valid, username: s["username"] as? String, credential: s["credential"] as? String)
        }
        let displays = DisplayInfo.all()
        let wanted = (j["display"] as? Int).map { CGDirectDisplayID($0) }
        let display = displays.first { $0.id == wanted }?.id ?? displays.first { $0.main }?.id ?? CGMainDisplayID()
        let maxSize = max(640, min(3840, j["maxSize"] as? Int ?? 1920))
        let fps = max(5, min(60, j["fps"] as? Int ?? 30))

        let turn = ice.contains { $0.urlStrings.contains { $0.hasPrefix("turn") } }
        Log.write("offer 来自 \(owner.prefix(8)) ice服务器=\(ice.count) turn=\(turn) 手机候选[\(Log.candidates(sdp))]")
        guard let s = RemoteSession(owner: owner, iceServers: ice, displayId: display, maxSize: maxSize, fps: fps) else {
            return (500, ["error": "无法创建连接"])
        }
        s.onClose = { [weak self] s in
            guard let self else { return }
            self.lock.withLock { self.sessions.removeAll { $0 === s } }
            DispatchQueue.main.async { self.refreshStatus() }
        }
        lock.withLock { sessions.append(s) }
        do {
            let t0 = Date()
            let answer = try await s.answer(offer: sdp)
            Log.write("answer \(s.id.prefix(8)) 用时 \(Int(Date().timeIntervalSince(t0) * 1000))ms Mac候选[\(Log.candidates(answer))]")
            await MainActor.run { refreshStatus() }
            return (200, ["id": s.id, "sdp": answer, "control": AXIsProcessTrusted()])
        } catch {
            Log.write("answer 失败 \(error.localizedDescription)")
            s.close()
            let code = (error as NSError).domain == SCStreamErrorDomain ? "screen-permission" : "failed"
            return (500, ["error": "无法开始屏幕共享：\(error.localizedDescription)", "code": code])
        }
    }

    // MARK: 菜单栏

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status = item
        refreshStatus()
    }

    private func refreshStatus() {
        guard let item = status else { return }
        let list = lock.withLock { sessions }
        let active = list.filter(\.connected)
        let img = NSImage(systemSymbolName: active.isEmpty ? "display" : "display.and.arrow.down", accessibilityDescription: "Tether Screen")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.contentTintColor = active.isEmpty ? nil : .systemBlue

        let menu = NSMenu()
        let title = active.isEmpty ? "远程屏幕：未连接" : "远程屏幕：\(active.count) 台设备已连接"
        menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        for s in active {
            let r = s.route == "relay" ? "中转" : "直连"
            menu.addItem(NSMenuItem(title: "    \(r) · \(Self.timeFmt.string(from: s.createdAt))", action: nil, keyEquivalent: ""))
        }
        if !active.isEmpty {
            let stop = NSMenuItem(title: "断开全部连接", action: #selector(disconnectAll), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }
        menu.addItem(.separator())
        let setup = NSMenuItem(title: "权限设置…", action: #selector(showSetupAction), keyEquivalent: "")
        setup.target = self
        menu.addItem(setup)
        menu.addItem(NSMenuItem(title: "版本 \(App.version)", action: nil, keyEquivalent: ""))
        item.menu = menu
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm 起"
        return f
    }()

    @objc private func disconnectAll() { lock.withLock { sessions }.forEach { $0.close() } }
    @objc private func showSetupAction() { showSetup() }

    // MARK: 授权窗口

    func showSetup() {
        if let w = setupWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Tether Screen"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SetupView())
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupWindow = w
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
