import SwiftUI
import AppKit
import ApplicationServices

/// 授权窗口：屏幕录制（看画面）与辅助功能（操控）两项
struct SetupView: View {
    @State private var screen = CGPreflightScreenCaptureAccess()
    @State private var access = AXIsProcessTrusted()
    @State private var requestedScreen = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tether Screen").font(.title2.weight(.semibold))
                    Text("远程屏幕权限").foregroundStyle(.secondary)
                }
            }
            row(title: "屏幕录制", detail: "手机查看 Mac 画面", granted: screen) {
                requestedScreen = true
                if !CGRequestScreenCaptureAccess() { open("Privacy_ScreenCapture") }
            }
            row(title: "辅助功能", detail: "手机操控鼠标与键盘", granted: access) {
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                if !AXIsProcessTrustedWithOptions(opts) { open("Privacy_Accessibility") }
            }
            if requestedScreen && !screen {
                HStack {
                    Text("屏幕录制授权后需重新打开本程序").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新打开") { relaunch() }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 460, height: 300)
        .onReceive(timer) { _ in
            screen = CGPreflightScreenCaptureAccess()
            access = AXIsProcessTrusted()
        }
    }

    private func row(title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? Color.green : Color.secondary).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if granted { Text("已授权").foregroundStyle(.secondary) } else { Button("授权", action: action) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    /// 由登录项管理时直接退出，launchd 会重新拉起；手动打开时先启动新实例再退出
    private func relaunch() {
        if !App.managed {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.createsNewApplicationInstance = true
            let url = Bundle.main.bundleURL
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }
}
