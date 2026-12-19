import Foundation
import CryptoKit
import Security

/// 端到端加密与配对凭据（PROTOCOL.md §1–§3），App 与通知扩展共用。
/// 会话密钥只存在手机钥匙串和 Mac 上，中转服务器只看得到密文。
enum TetherCrypto {
    static func id(of pub: Data) -> String {
        String(SHA256.hash(data: pub).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    static func deriveKey(priv: Curve25519.KeyAgreement.PrivateKey, peer: Data, agentId: String, deviceId: String) throws -> SymmetricKey {
        let shared = try priv.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer))
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("tether-v1".utf8),
                                              sharedInfo: Data("\(agentId):\(deviceId)".utf8), outputByteCount: 32)
    }

    /// nonce(12) ‖ 密文 ‖ tag(16)
    static func seal(_ plain: Data, key: SymmetricKey, aad: String) throws -> Data {
        try ChaChaPoly.seal(plain, using: key, nonce: ChaChaPoly.Nonce(), authenticating: Data(aad.utf8)).combined
    }

    static func open(_ box: Data, key: SymmetricKey, aad: String) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: box), using: key, authenticating: Data(aad.utf8))
    }

    /// 明文帧：u32be(headerLen) ‖ headerJSON ‖ body
    static func pack(header: [String: Any], body: Data = Data()) throws -> Data {
        let h = try JSONSerialization.data(withJSONObject: header)
        var len = UInt32(h.count).bigEndian
        var out = Data(bytes: &len, count: 4)
        out.append(h)
        out.append(body)
        return out
    }

    static func unpack(_ frame: Data) throws -> (header: [String: Any], body: Data) {
        let b = [UInt8](frame)
        guard b.count >= 4 else { throw TetherError.protocolError }
        let len = Int(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        guard b.count >= 4 + len,
              let header = try JSONSerialization.jsonObject(with: Data(b[4..<(4 + len)])) as? [String: Any] else { throw TetherError.protocolError }
        return (header, Data(b[(4 + len)...]))
    }
}

enum TetherError: LocalizedError {
    case protocolError
    var errorDescription: String? { "通信数据无法解析" }
}

extension Data {
    init?(base64url s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// 一台已配对的 Mac。整条记录存钥匙串（含会话密钥与访问令牌），通知扩展靠它解密推送
struct MacLink: Codable, Identifiable, Hashable {
    let agentId: String
    let relay: String          // 中转服务器主机名（或本地联调时的完整 http 地址）
    let deviceId: String
    let sessionKey: String     // base64url
    let relayToken: String
    var macName: String
    let pairedAt: Date
    var demo: Bool = false

    var id: String { agentId }
    var key: SymmetricKey { SymmetricKey(data: Data(base64url: sessionKey) ?? Data()) }
    var baseURL: URL {
        relay.hasPrefix("http://") || relay.hasPrefix("https://") ? URL(string: relay)! : URL(string: "https://" + relay)!
    }
}

/// 钥匙串：App 与通知扩展共享同一访问组
enum LinkVault {
    private static let service = "com.example.Tether.link"
    static var accessGroup: String? = {
        // 访问组 = <团队前缀>.com.example.Tether，前缀从 Info.plist 的 AppIdentifierPrefix 取
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String, !prefix.isEmpty else { return nil }
        return prefix + "com.example.Tether"
    }()

    private static func base() -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let g = accessGroup { q[kSecAttrAccessGroup as String] = g }
        return q
    }

    static func save(_ link: MacLink) {
        var q = base()
        q[kSecAttrAccount as String] = link.agentId
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = (try? JSONEncoder().encode(link)) ?? Data()
        // 锁屏时通知扩展也要能读（首次解锁后）
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func all() -> [MacLink] {
        var q = base()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(MacLink.self, from: $0) }.sorted { $0.pairedAt < $1.pairedAt }
    }

    static func link(_ agentId: String) -> MacLink? { all().first { $0.agentId == agentId } }

    static func delete(_ agentId: String) {
        var q = base()
        q[kSecAttrAccount as String] = agentId
        SecItemDelete(q as CFDictionary)
    }
}

/// 推送里的加密内容
struct PushContent: Decodable {
    let title: String
    let body: String
    let data: PushData
    struct PushData: Decodable {
        let ref: String
        let title: String
        let kind: String
    }

    /// userInfo 里 e = 密文、a = Mac 的 agentId
    static func decrypt(_ userInfo: [AnyHashable: Any]) -> (content: PushContent, link: MacLink)? {
        guard let e = userInfo["e"] as? String, let box = Data(base64url: e) else { return nil }
        let candidates: [MacLink]
        if let a = userInfo["a"] as? String, let l = LinkVault.link(a) { candidates = [l] } else { candidates = LinkVault.all() }
        for l in candidates {
            if let plain = try? TetherCrypto.open(box, key: l.key, aad: "push:" + l.deviceId),
               let c = try? JSONDecoder().decode(PushContent.self, from: plain) {
                return (c, l)
            }
        }
        return nil
    }
}
