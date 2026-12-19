import SwiftUI

/// 已配对的 Mac 与它们的远程屏幕状态。配对记录在共享钥匙串里，与 Tether 同步
@MainActor
@Observable
final class ScreenStore {
    struct MacState {
        var online: Bool?
        var desktop: DesktopStatus?
        var error: String?
        var loading = false
    }

    private(set) var links: [MacLink] = LinkVault.all()
    private(set) var states: [String: MacState] = [:]
    var toast: String?

    func reload() { links = LinkVault.all() }

    func refresh() async {
        reload()
        await withTaskGroup(of: Void.self) { g in
            for l in links { g.addTask { await self.refresh(l) } }
        }
    }

    func refresh(_ link: MacLink) async {
        states[link.agentId, default: MacState()].loading = true
        let online = await ScreenAPI.shared.macOnline(link)
        var s = MacState(online: online)
        if online == true {
            do {
                s.desktop = try await ScreenAPI.shared.desktopStatus(link)
            } catch APIError.unauthorized {
                LinkVault.delete(link.agentId)
                reload()
                return
            } catch {
                s.error = ScreenConnection.message(for: error)
            }
        }
        states[link.agentId] = s
    }

    func added(_ link: MacLink) {
        reload()
        Task { await refresh(link) }
    }

    func unpair(_ link: MacLink) async {
        await ScreenAPI.shared.unpair(link)
        states[link.agentId] = nil
        reload()
    }

    func show(_ msg: String) {
        toast = msg
        Task {
            try? await Task.sleep(for: .seconds(2))
            if toast == msg { toast = nil }
        }
    }
}
