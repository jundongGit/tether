import Foundation

/// 本机设置（UserDefaults）：Face ID 锁、各对话未发送的草稿
enum Prefs {
    static let lockKey = "faceIDLock"
    static let draftsKey = "drafts"

    static var drafts: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: draftsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: draftsKey) }
    }

    static var lockEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: lockKey) }
        set { UserDefaults.standard.set(newValue, forKey: lockKey) }
    }
}
