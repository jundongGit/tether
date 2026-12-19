import SwiftUI
import LocalAuthentication

/// Face ID 锁：开启后，冷启动和从后台回来都要先验证。App 能在 Mac 上执行命令，手机借给别人时用得上。
@MainActor
@Observable
final class AppLock {
    var locked = Prefs.lockEnabled
    private var evaluating = false

    /// 进入后台时上锁（回来时验证）；不在 inactive 时上锁，否则下拉通知中心也要验证一次
    func didEnterBackground() {
        if Prefs.lockEnabled { locked = true }
    }

    func unlock() async {
        guard locked, !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        let ctx = LAContext()
        var err: NSError?
        // 设备没设密码 / 不支持生物识别时不挡人：锁不住总比把自己锁在外面好
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { locked = false; return }
        if (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "解锁 Tether")) == true {
            locked = false
        }
    }

    /// 打开设置里的开关前先验证一次，确认本机能用
    static func verify() async -> Bool {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return false }
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "开启 Face ID 锁")) == true
    }
}

struct LockView: View {
    @Environment(AppLock.self) private var lock

    var body: some View {
        VStack(spacing: AppSpace.lg) {
            Image(systemName: "lock.fill")
                .font(.system(size: AppSize.lockIcon))
                .foregroundStyle(.secondary)
            Text("Tether 已锁定").font(.headline)
            Button("解锁") { Task { await lock.unlock() } }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.page)
        .task { await lock.unlock() }
    }
}
