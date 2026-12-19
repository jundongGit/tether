import Foundation

/// 离线缓存：冷启动 / 网络不好时先显示上次的列表和对话，再在后台刷新。
/// 存在 Caches 目录（系统空间紧张时可清理，丢了也只是回到转圈）。
/// 对话按项目标题存。
enum Cache {
    /// 每台 Mac 一个目录（切换 Mac 时由 AppStore 设置）
    nonisolated(unsafe) static var scope = "none"
    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("macs", isDirectory: true)
    }
    private static var dir: URL {
        let d = root.appendingPathComponent(scope, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func remove(scope s: String) { try? FileManager.default.removeItem(at: root.appendingPathComponent(s, isDirectory: true)) }

    private static func file(_ name: String) -> URL {
        let safe = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "x"
        return dir.appendingPathComponent(safe + ".json")
    }

    static func save<T: Encodable>(_ value: T, as name: String) {
        let url = file(name)
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(value) { try? data.write(to: url, options: .atomic) }
        }
    }

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func projects() -> [Project]? { load([Project].self, from: "projects") }
    static func save(projects: [Project]) { save(projects, as: "projects") }
    static func chat(title: String) -> Chat? { load(Chat.self, from: "chat-" + title) }
    static func save(chat: Chat, title: String) { save(chat, as: "chat-" + title) }
}
