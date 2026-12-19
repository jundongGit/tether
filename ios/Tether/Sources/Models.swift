import Foundation

/// 列表项的最后一条消息（服务端已压成一行、截到 120 字）
struct Preview: Codable, Hashable {
    let role: String
    let text: String
    let at: Double
}

/// 一个项目 = 一个 cmux workspace = 一个 tmux 会话（见服务端 README）
struct Project: Codable, Identifiable, Hashable {
    let id: String
    let ref: String
    var title: String
    let cwd: String?
    let lastSubmittedAt: Double?
    var waitingSince: Double
    let status: String?
    let preview: Preview?
    let activeAt: Double?
    var unread: Int? = nil          // Claude 新回复、我还没看的条数（头像上的红色数字）
    var pinnedAt: Double? = nil     // 置顶时间，0 / nil = 未置顶
    var markedUnread: Bool? = nil   // 手动标为未读（红点）

    var isWaiting: Bool { waitingSince > 0 }
    var isPinned: Bool { (pinnedAt ?? 0) > 0 }
    var unreadCount: Int { unread ?? 0 }
    /// 没有未读条数、但需要我处理（确认框 / 新项目 / 手动标为未读）时显示红点
    var showsDot: Bool { unreadCount == 0 && (isWaiting || markedUnread == true) }
    var hasBadge: Bool { unreadCount > 0 || showsDot }
    /// 列表排序与显示用的时间：最后一条消息；停在确认框 / 新建项目时按开始等待的时间
    var sortTime: Double { max(activeAt ?? 0, lastSubmittedAt ?? 0, waitingSince) }
    var isBusy: Bool { status == "busy" }
    /// 窗口里分屏出来的终端（标题来自 Claude 会话，不能改名）
    var isSplit: Bool { ref.contains("/") }
    var needsConfirm: Bool { ["waiting", "requires_action", "blocked"].contains(status ?? "") }
    /// 列表里显示的时间：待回复按开始等待的时间，否则按最后活动
    var displayTime: Double { isWaiting ? waitingSince : (activeAt ?? lastSubmittedAt ?? 0) }
}

struct StateResponse: Codable {
    let items: [Project]
    let now: Double
}

struct ChatMessage: Codable, Hashable {
    let role: String
    let text: String
    let at: Double
    var images: [String]? = nil   // 用户消息里的图片文件名，经 GET /api/images/:name 取图
    var files: [SharedFile]? = nil // Claude 发来的其它文件，经 GET /api/files/:id 取文件
    var from: String? = nil        // 协作者发的消息：发送人显示名（服务端已从正文里拆出）；nil = 管理员

    var isUser: Bool { role == "user" }
    /// 稳定标识：列表增删时展开状态跟着消息走，不跟着下标走
    var key: String { "\(role)-\(Int64(at))-\(text.count)" }
}

struct SharedFile: Codable, Hashable {
    let id: String
    let name: String
    let size: Int
}

struct Chat: Codable, Equatable {
    let messages: [ChatMessage]
    let status: String
    let prompt: Prompt?
    let activity: String?   // 干活时正在执行的工具，如「Bash: npm test」
    let hasMore: Bool?      // 更早的消息还有没有
    let model: String?      // 当前模型，如「Opus 5.5」
    let models: [String]?   // 可切换的模型
}

/// Claude Code 停在屏幕上的确认框：权限确认或选择题（服务端读屏解析）
struct Prompt: Codable, Equatable {
    struct Option: Codable, Equatable, Identifiable {
        let n: Int
        let label: String
        let detail: String?
        var id: Int { n }
    }
    let kind: String          // permission / question
    let context: [String]
    let question: String
    let options: [Option]
    let freeText: Int?
    let full: Full?           // 选择题原文（服务端取自会话记录）；没取到时只有读屏结果
    let nav: Nav?             // 多题时的标签位置：index 从 1 开始，0 = 未知；total 含末尾的提交页

    struct Nav: Codable, Equatable {
        let index: Int
        let total: Int
        var canPrev: Bool { index != 1 }
        var canNext: Bool { index != total }
        /// 题号文字：题目页「2 / 3」（不计提交页），提交页「确认提交」
        var label: String? {
            index == 0 ? nil : index == total ? "确认提交" : "\(index) / \(total - 1)"
        }
    }

    /// AskUserQuestion 的原文：屏幕上被截断的题目和说明以它为准
    struct Full: Codable, Equatable {
        struct Option: Codable, Equatable {
            let n: Int
            let label: String
            let description: String
        }
        let index: Int
        let total: Int
        let header: String
        let question: String
        let multiSelect: Bool
        let options: [Option]
    }

    var isQuestion: Bool { kind == "question" }
}

struct ScreenResponse: Codable {
    let excerpt: String
}

struct WorkDir: Codable, Hashable, Identifiable {
    let label: String
    let path: String
    var id: String { path }
}

struct DirsResponse: Codable {
    let dirs: [WorkDir]
    let defaultDir: String
    let recent: Int?
}

struct VersionResponse: Codable {
    let action: String
    let latestVersion: String?
    let url: String?
}

/// Mac 的身份信息
struct Me: Codable, Equatable {
    let owner: Bool
    let username: String
    let name: String
    let ownerName: String
}

struct ErrorResponse: Codable {
    let error: String
}
