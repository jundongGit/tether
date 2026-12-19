import Foundation
import CryptoKit
import UIKit

enum APIError: LocalizedError {
    case unauthorized
    case offline
    case server(String, code: String? = nil)
    case network

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "该 Mac 已解除配对"
        case .offline: return "Mac 未连接"
        case .server(let m, _): return m
        case .network: return "无法连接服务器"
        }
    }
    var code: String? { if case .server(_, let c) = self { return c } else { return nil } }
}

struct DisplayItem: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let width: Int
    let height: Int
    let main: Bool
}

/// Mac 上 Tether Screen 助手的状态
struct DesktopStatus: Codable {
    let installed: Bool
    let running: Bool
    var version: String?
    var screenRecording: Bool?
    var accessibility: Bool?
    var displays: [DisplayItem]?
    var active: Int?

    var ready: Bool { installed && running && screenRecording == true }
}

struct IceServer: Codable {
    let urls: [String]
    var username: String?
    var credential: String?

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        if let list = try? c.decode([String].self, forKey: .urls) { urls = list } else { urls = [try c.decode(String.self, forKey: .urls)] }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }
    var json: [String: Any] {
        var o: [String: Any] = ["urls": urls]
        if let username { o["username"] = username }
        if let credential { o["credential"] = credential }
        return o
    }
}

struct VersionResponse: Decodable {
    let action: String
    let latestVersion: String?
    let url: String?
}

/// 与 Tether 相同的端到端加密通道：请求加密后经中转服务器 /v1/rpc 送到 Mac 上的 tether 服务。
/// 两个 App 共用钥匙串里的配对记录，在 Tether 里配对过的 Mac 这里直接可用。
final class ScreenAPI {
    static let shared = ScreenAPI()
    static let defaultRelay = "relay.example.com"

    private let session: URLSession
    private let decoder = JSONDecoder()

    private init() {
        let c = URLSessionConfiguration.default
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        c.httpCookieStorage = nil
        c.urlCache = nil
        session = URLSession(configuration: c)
    }

    // MARK: 配对

    struct PairInfo { let relay: String; let agentId: String; let agentPub: Data; let secret: Data; let macName: String }

    static func parsePairing(_ text: String) -> PairInfo? {
        guard let comps = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              comps.scheme == "tether", comps.host == "pair" else { return nil }
        let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard q["v"] == "1", let r = q["r"], !r.isEmpty, let a = q["a"], a.count == 32,
              let k = q["k"].flatMap({ Data(base64url: $0) }), k.count == 32,
              let s = q["s"].flatMap({ Data(base64url: $0) }), s.count >= 16 else { return nil }
        let name = q["n"].flatMap { Data(base64url: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "Mac"
        return PairInfo(relay: r, agentId: a, agentPub: k, secret: s, macName: name)
    }

    func pair(_ p: PairInfo, demo: Bool = false) async throws -> MacLink {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let pub = priv.publicKey.rawRepresentation
        let deviceId = TetherCrypto.id(of: pub)
        let key = try TetherCrypto.deriveKey(priv: priv, peer: p.agentPub, agentId: p.agentId, deviceId: deviceId)
        let hello: [String: Any] = ["secret": p.secret.base64url, "name": await UIDevice.current.name, "model": Self.model]
        let box = try TetherCrypto.seal(try JSONSerialization.data(withJSONObject: hello), key: key, aad: "pair-req:" + deviceId)
        let base = p.relay.hasPrefix("http") ? URL(string: p.relay)! : URL(string: "https://" + p.relay)!
        var req = URLRequest(url: base.appendingPathComponent("v1/pair/\(p.agentId)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["devicePub": pub.base64url, "box": box.base64url])
        req.timeoutInterval = 30
        let (data, resp) = try await send(req)
        guard resp.statusCode == 200 else { throw serverError(data, resp.statusCode) }
        struct Res: Decodable { let box: String }
        struct Info: Decodable { let relayToken: String; let macName: String }
        guard let sealed = Data(base64url: try decoder.decode(Res.self, from: data).box),
              let plain = try? TetherCrypto.open(sealed, key: key, aad: "pair-res:" + deviceId),
              let info = try? decoder.decode(Info.self, from: plain) else { throw APIError.server("配对响应校验失败") }
        let link = MacLink(agentId: p.agentId, relay: p.relay, deviceId: deviceId,
                           sessionKey: key.withUnsafeBytes { Data($0) }.base64url, relayToken: info.relayToken,
                           macName: info.macName, pairedAt: Date(), demo: demo)
        LinkVault.save(link)
        return link
    }

    func demoPairing() async throws -> PairInfo {
        let (data, resp) = try await send(URLRequest(url: URL(string: "https://\(Self.defaultRelay)/v1/demo")!))
        struct R: Decodable { let url: String }
        guard resp.statusCode == 200, let r = try? decoder.decode(R.self, from: data), let p = Self.parsePairing(r.url) else {
            throw APIError.server("演示暂不可用")
        }
        return p
    }

    func unpair(_ link: MacLink) async {
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/device"))
        req.httpMethod = "DELETE"
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 10
        _ = try? await send(req)
        LinkVault.delete(link.agentId)
    }

    func macOnline(_ link: MacLink) async -> Bool? {
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/status"))
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 8
        guard let (data, resp) = try? await send(req), resp.statusCode == 200 else { return nil }
        struct R: Decodable { let online: Bool }
        return (try? decoder.decode(R.self, from: data))?.online
    }

    /// 连接地址：STUN 用于打洞直连，TURN（带临时凭据）用于直连不通时转发
    func iceServers(_ link: MacLink) async -> [IceServer] {
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/ice"))
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 8
        struct R: Decodable { let iceServers: [IceServer] }
        guard let (data, resp) = try? await send(req), resp.statusCode == 200,
              let r = try? decoder.decode(R.self, from: data) else {
            return [try! JSONDecoder().decode(IceServer.self, from: Data(#"{"urls":["stun:stun.cloudflare.com:3478"]}"#.utf8))]
        }
        return r.iceServers
    }

    func version(_ v: String) async throws -> VersionResponse {
        var c = URLComponents(string: "https://\(Self.defaultRelay)/v1/app-version")!
        c.queryItems = [.init(name: "platform", value: "ios"), .init(name: "app", value: "screen"), .init(name: "version", value: v)]
        let (data, _) = try await send(URLRequest(url: c.url!))
        return try decoder.decode(VersionResponse.self, from: data)
    }

    // MARK: 远程屏幕（经加密通道到 Mac）

    func desktopStatus(_ link: MacLink) async throws -> DesktopStatus {
        try decoder.decode(DesktopStatus.self, from: try await rpc(link, "GET", "/api/desktop/status"))
    }

    struct Answer: Decodable { let id: String; let sdp: String; let control: Bool? }

    func offer(_ link: MacLink, sdp: String, ice: [IceServer], display: Int?, maxSize: Int) async throws -> Answer {
        var body: [String: Any] = ["sdp": sdp, "iceServers": ice.map(\.json), "maxSize": maxSize, "fps": 30]
        if let display { body["display"] = display }
        return try decoder.decode(Answer.self, from: try await rpc(link, "POST", "/api/desktop/offer", body: body))
    }

    func closeDesktop(_ link: MacLink) async {
        _ = try? await rpc(link, "POST", "/api/desktop/close", body: [:])
    }

    // MARK: 底层

    func rpc(_ link: MacLink, _ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        var headers: [String: String] = ["accept": "application/json", "accept-language": Locale.preferredLanguages.first ?? "zh-Hans"]
        var bodyData = Data()
        if let body {
            headers["content-type"] = "application/json"
            bodyData = try JSONSerialization.data(withJSONObject: body)
        }
        let id = UUID().uuidString.lowercased()
        let frame = try TetherCrypto.pack(header: ["id": id, "ts": Int64(Date().timeIntervalSince1970 * 1000), "m": method, "p": path, "h": headers], body: bodyData)
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/rpc"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = try TetherCrypto.seal(frame, key: link.key, aad: "req:" + link.deviceId)
        req.timeoutInterval = 40

        let (data, resp) = try await send(req)
        switch resp.statusCode {
        case 200 where data.isEmpty: throw APIError.unauthorized
        case 200: break
        case 401: throw APIError.unauthorized
        case 503, 504: throw APIError.offline
        default: throw serverError(data, resp.statusCode)
        }
        guard let plain = try? TetherCrypto.open(data, key: link.key, aad: "res:" + id) else { throw APIError.server("响应校验失败") }
        let (h, rb) = try TetherCrypto.unpack(plain)
        let status = h["s"] as? Int ?? 500
        guard (200..<300).contains(status) else { throw serverError(rb, status) }
        return rb
    }

    private func serverError(_ data: Data, _ status: Int) -> APIError {
        if status == 429 { return .server("请求过于频繁，请稍后再试") }
        struct E: Decodable { let error: String; let code: String? }
        let e = try? decoder.decode(E.self, from: data)
        return .server(e?.error ?? "请求失败（\(status)）", code: e?.code)
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw APIError.network }
            return (data, http)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.network
        }
    }

    static var model: String {
        var s = utsname()
        uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
