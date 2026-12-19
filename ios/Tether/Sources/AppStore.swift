import SwiftUI
import UserNotifications

/// 全局状态：已配对的 Mac、当前 Mac 的项目列表、导航路径（推送点开时要能跳进指定对话）
@MainActor
@Observable
final class AppStore {
    static let shared = AppStore()

    var links: [MacLink] = LinkVault.all()
    var current: MacLink?
    var paired: Bool { current != nil }
    var projects: [Project] = []
    var loaded = false
    private var fresh = false                        // 本次切到该 Mac 后是否已从 Mac 拿到过列表
    var macOnline: Bool? = nil                       // nil = 尚未知道
    var path: [String] = []
    var drafts: [String: String] = Prefs.drafts
    var toast: Toast?
    var viewingRef: String?
    var me: Me? = nil
    var isOwner: Bool { true }

    private var pending: (agentId: String?, ref: String?, title: String)?
    private var deviceToken: String?

    struct Toast: Equatable {
        let text: String
        let isError: Bool
        let id = UUID()
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: "currentMac")
        if let l = links.first(where: { $0.agentId == saved }) ?? links.first { activate(l) }
    }

    var sorted: [Project] {
        projects.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            return $0.sortTime > $1.sortTime
        }
    }

    var unreadTotal: Int { projects.reduce(0) { $0 + ($1.unreadCount > 0 ? $1.unreadCount : ($1.showsDot ? 1 : 0)) } }

    func show(_ text: String, error: Bool = false) { toast = Toast(text: text, isError: error) }

    // MARK: Mac

    private func activate(_ l: MacLink) {
        current = l
        API.shared.link = l
        Cache.scope = l.agentId
        UserDefaults.standard.set(l.agentId, forKey: "currentMac")
        projects = Cache.projects() ?? []
        loaded = !projects.isEmpty
        fresh = false
        macOnline = nil
        path = []
    }

    func switchTo(_ l: MacLink) {
        guard l.agentId != current?.agentId else { return }
        activate(l)
        Task { await refresh() }
    }

    /// 新配对的 Mac：设为当前，并登记推送
    func added(_ l: MacLink) {
        links = LinkVault.all()
        activate(l)
        uploadToken(l)
        Task {
            await refresh()
            await requestNotifications()
        }
    }

    func unpair(_ l: MacLink) async {
        await API.shared.unpair(l)
        forget(l)
    }

    /// 本地删除（Mac 侧已解除，或用户解除）
    private func forget(_ l: MacLink) {
        LinkVault.delete(l.agentId)
        Cache.remove(scope: l.agentId)
        links = LinkVault.all()
        if current?.agentId == l.agentId {
            current = nil
            API.shared.link = nil
            projects = []
            path = []
            if let next = links.first { activate(next); Task { await refresh() } }
        }
    }

    // MARK: 列表

    func refresh() async {
        guard let l = current else { return }
        do {
            let s = try await API.shared.state()
            guard current?.agentId == l.agentId else { return }   // 期间切换了 Mac
            projects = s.items
            loaded = true
            fresh = true
            macOnline = true
            Cache.save(projects: s.items)
            if let p = pending { pending = nil; open(agentId: p.agentId, ref: p.ref, title: p.title) }
        } catch APIError.unauthorized {
            show("「\(l.macName)」已解除配对", error: true)
            forget(l)
        } catch APIError.offline {
            macOnline = false
            loaded = true
        } catch {
            if projects.isEmpty { show(error.localizedDescription, error: true) }
        }
    }

    func project(_ ref: String) -> Project? { projects.first { $0.ref == ref } }

    func markRead(_ ref: String) {
        if let i = projects.firstIndex(where: { $0.ref == ref }) {
            projects[i].waitingSince = 0
            projects[i].unread = 0
            projects[i].markedUnread = false
        }
        Task { try? await API.shared.markRead(ref: ref) }
    }

    func markUnread(_ ref: String) {
        if let i = projects.firstIndex(where: { $0.ref == ref }) { projects[i].markedUnread = true }
        Task {
            do { try await API.shared.markUnread(ref: ref) } catch { show(error.localizedDescription, error: true); await refresh() }
        }
    }

    func setPinned(_ ref: String, _ pinned: Bool) {
        if let i = projects.firstIndex(where: { $0.ref == ref }) {
            projects[i].pinnedAt = pinned ? Date().timeIntervalSince1970 * 1000 : 0
        }
        Task {
            do { try await API.shared.pin(ref: ref, pinned: pinned) } catch { show(error.localizedDescription, error: true); await refresh() }
        }
    }

    func rename(_ ref: String, to raw: String) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let i = projects.firstIndex(where: { $0.ref == ref }) else { return }
        let old = projects[i].title
        guard title != old else { return }
        Task {
            do {
                try await API.shared.rename(ref: ref, title: title)
                if let d = drafts.removeValue(forKey: draftKey(old)) { drafts[draftKey(title)] = d; Prefs.drafts = drafts }
                if let c = Cache.chat(title: old) { Cache.save(chat: c, title: title) }
                if let j = projects.firstIndex(where: { $0.ref == ref }) { projects[j].title = title }
                show("已重命名")
            } catch {
                show(error.localizedDescription, error: true)
            }
            await refresh()
        }
    }

    /// 草稿按「Mac + 项目名」存，两台 Mac 上同名项目互不影响
    func draftKey(_ title: String) -> String { (current?.agentId.prefix(8)).map { "\($0):\(title)" } ?? title }
    func draft(for title: String) -> String? { drafts[draftKey(title)] }

    func setDraft(_ text: String, for title: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        let k = draftKey(title)
        guard drafts[k] != t else { return }
        drafts[k] = t
        Prefs.drafts = drafts
    }

    /// 打开对话；推送来自另一台 Mac 时先切过去
    func open(agentId: String? = nil, ref: String? = nil, title: String) {
        if let agentId, agentId != current?.agentId, let l = links.first(where: { $0.agentId == agentId }) {
            activate(l)
            pending = (agentId, ref, title)
            Task { await refresh() }
            return
        }
        guard fresh else { pending = (agentId, ref, title); return }
        if let ref, let p = project(ref), p.title == title { path = [p.ref]; return }
        if let p = projects.first(where: { $0.title == title }) { path = [p.ref] }
    }

    // MARK: 通知

    func requestNotifications() async {
        guard paired else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func didRegister(token: Data) {
        deviceToken = token.map { String(format: "%02x", $0) }.joined()
        for l in links { uploadToken(l) }
    }

    private func uploadToken(_ l: MacLink) {
        guard let t = deviceToken else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        Task { await API.shared.registerPush(token: t, env: env, link: l) }
    }
}
