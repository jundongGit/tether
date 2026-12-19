import Foundation
import CryptoKit
import UIKit

enum APIError: LocalizedError {
    case unauthorized
    case offline
    case server(String)
    case network

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "该 Mac 已解除配对"
        case .offline: return "Mac 未连接"
        case .server(let m): return m
        case .network: return "无法连接服务器"
        }
    }
}

/// Mac 的客户端：所有请求加密后经中转服务器 /v1/rpc 送到 Mac 上的 tether 服务（PROTOCOL.md §3）。
/// 中转服务器只转发密文，看不到路径、参数和内容。
final class API {
    static let shared = API()

    /// 当前操作的 Mac（AppStore 切换时设置）
    private let lock = NSLock()
    private var _link: MacLink?
    var link: MacLink? {
        get { lock.withLock { _link } }
        set { lock.withLock { _link = newValue; etags = [:] } }
    }

    private let session: URLSession
    private let decoder = JSONDecoder()
    private var etags: [String: (tag: String, data: Data)] = [:]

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

    /// 解析 tether://pair?... 链接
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

    /// 与 Mac 交换密钥，返回存好的配对记录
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

    /// 演示 Mac 的配对链接
    func demoPairing() async throws -> PairInfo {
        let (data, resp) = try await send(URLRequest(url: URL(string: "https://\(Self.defaultRelay)/v1/demo")!))
        struct R: Decodable { let url: String }
        guard resp.statusCode == 200, let r = try? decoder.decode(R.self, from: data), let p = Self.parsePairing(r.url) else {
            throw APIError.server("演示暂不可用")
        }
        return p
    }

    static let defaultRelay = "relay.example.com"

    /// 解除配对：通知中转服务器删除记录（Mac 随之删除），本机删钥匙串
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

    func registerPush(token: String, env: String, link: MacLink) async {
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/push-token"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["token": token, "env": env])
        _ = try? await send(req)
    }

    func version(_ v: String) async throws -> VersionResponse {
        var c = URLComponents(string: "https://\(Self.defaultRelay)/v1/app-version")!
        c.queryItems = [.init(name: "platform", value: "ios"), .init(name: "version", value: v)]
        let (data, _) = try await send(URLRequest(url: c.url!))
        return try decoder.decode(VersionResponse.self, from: data)
    }

    // MARK: 接口（经加密通道到 Mac）

    func state() async throws -> StateResponse { try await get("/api/state") }
    func me() async throws -> Me { try await get("/api/me") }
    func screen(ref: String) async throws -> ScreenResponse { try await get("/api/screen", ["ref": ref]) }
    func dirs() async throws -> DirsResponse { try await get("/api/dirs") }
    func settings() async throws -> MacSettings { try await get("/api/settings") }
    func setNotify(_ v: String) async throws { _ = try await raw("PATCH", "/api/settings", body: ["notify": v]) }

    func chat(ref: String, before: Double? = nil) async throws -> Chat? {
        var q = ["ref": ref]
        if let before { q["before"] = String(Int64(before)) }
        let data = try await raw("GET", "/api/chat", query: q)
        if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "null" { return nil }
        return try decoder.decode(Chat.self, from: data)
    }

    func reply(ref: String, text: String, images: [String] = [], files: [String] = [], requestId: String? = nil) async throws {
        var body: [String: Any] = ["ref": ref, "text": text]
        if !images.isEmpty { body["images"] = images }
        if !files.isEmpty { body["files"] = files }
        if let requestId { body["requestId"] = requestId }
        _ = try await raw("POST", "/api/reply", body: body)
    }
    func upload(jpeg: Data) async throws -> String {
        struct Uploaded: Decodable { let path: String }
        return try decoder.decode(Uploaded.self, from: try await raw("POST", "/api/uploads", payload: jpeg, contentType: "image/jpeg")).path
    }
    func upload(file: Data, name: String) async throws -> String {
        struct Uploaded: Decodable { let path: String }
        return try decoder.decode(Uploaded.self, from: try await raw("POST", "/api/uploads/file", query: ["name": name], payload: file, contentType: "application/octet-stream")).path
    }
    func choose(ref: String, option: Int) async throws { _ = try await raw("POST", "/api/reply", body: ["ref": ref, "choice": option]) }
    func reject(ref: String) async throws { _ = try await raw("POST", "/api/reply", body: ["ref": ref, "reject": true]) }
    func key(ref: String, key: String) async throws { _ = try await raw("POST", "/api/reply", body: ["ref": ref, "key": key]) }
    func markRead(ref: String) async throws { _ = try await raw("POST", "/api/read", body: ["ref": ref]) }
    func markUnread(ref: String) async throws { _ = try await raw("POST", "/api/unread", body: ["ref": ref]) }
    func pin(ref: String, pinned: Bool) async throws { _ = try await raw("POST", "/api/pin", body: ["ref": ref, "pinned": pinned]) }
    func rename(ref: String, title: String) async throws { _ = try await raw("POST", "/api/rename", body: ["ref": ref, "title": title]) }
    func setModel(ref: String, model: String) async throws { _ = try await raw("POST", "/api/model", body: ["ref": ref, "model": model]) }
    func close(ref: String) async throws { _ = try await raw("POST", "/api/close", body: ["ref": ref]) }
    func image(_ name: String) async throws -> Data { try await raw("GET", "/api/images/" + name) }
    func file(_ id: String) async throws -> Data { try await raw("GET", "/api/files/" + id) }
    func createProject(name: String, dir: String, folder: String) async throws {
        _ = try await raw("POST", "/api/projects", body: ["name": name, "dir": dir, "folder": folder])
    }

    // MARK: 底层

    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        try decoder.decode(T.self, from: try await raw("GET", path, query: query))
    }

    private func raw(_ method: String, _ path: String, query: [String: String] = [:],
                     body: [String: Any]? = nil, payload: Data? = nil, contentType: String? = nil) async throws -> Data {
        guard let link else { throw APIError.unauthorized }
        var comps = URLComponents()
        comps.path = path
        if !query.isEmpty { comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        let fullPath = comps.string ?? path

        var headers: [String: String] = ["accept": "application/json", "accept-language": Locale.preferredLanguages.first ?? "zh-Hans"]
        var bodyData = Data()
        if let body {
            headers["content-type"] = "application/json"
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } else if let payload, let contentType {
            headers["content-type"] = contentType
            bodyData = payload
        }
        let cacheKey = method == "GET" && !path.hasPrefix("/api/images/") && !path.hasPrefix("/api/files/") ? link.agentId + fullPath : nil
        let cached = cacheKey.flatMap { k in lock.withLock { etags[k] } }
        if let cached { headers["if-none-match"] = cached.tag }

        let id = UUID().uuidString.lowercased()
        let frame = try TetherCrypto.pack(header: ["id": id, "ts": Int64(Date().timeIntervalSince1970 * 1000), "m": method, "p": fullPath, "h": headers], body: bodyData)
        var req = URLRequest(url: link.baseURL.appendingPathComponent("v1/rpc"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + link.relayToken, forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = try TetherCrypto.seal(frame, key: link.key, aad: "req:" + link.deviceId)
        if bodyData.count > 1_000_000 || path.hasPrefix("/api/files/") || path.hasPrefix("/api/images/") {
            req.timeoutInterval = 300
            req.setValue("1", forHTTPHeaderField: "x-tether-long")
        }

        let (data, resp) = try await send(req)
        switch resp.statusCode {
        case 200 where data.isEmpty: throw APIError.unauthorized   // Mac 已不认这台设备
        case 200: break
        case 401: throw APIError.unauthorized
        case 503, 504: throw APIError.offline
        default: throw serverError(data, resp.statusCode)
        }
        guard let plain = try? TetherCrypto.open(data, key: link.key, aad: "res:" + id) else { throw APIError.server("响应校验失败") }
        let (h, rb) = try TetherCrypto.unpack(plain)
        let status = h["s"] as? Int ?? 500
        let rh = (h["h"] as? [String: String]) ?? [:]
        if status == 304, let cached { return cached.data }
        guard (200..<300).contains(status) else { throw serverError(rb, status) }
        if let cacheKey, let tag = rh["etag"] { lock.withLock { etags[cacheKey] = (tag, rb) } }
        return rb
    }

    private func serverError(_ data: Data, _ status: Int) -> APIError {
        if status == 429 { return .server("请求过于频繁，请稍后再试") }
        let msg = (try? decoder.decode(ErrorResponse.self, from: data))?.error
        return .server(msg ?? "请求失败（\(status)）")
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

struct MacSettings: Codable {
    let notify: String
    let macName: String
}
