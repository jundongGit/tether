import Foundation
import Network

/// 本机接口：只监听 127.0.0.1 的随机端口，凭 ~/.tether/screen.json（权限 600）里的令牌访问。
/// 调用方只有同一用户下的 tether 服务，手机的请求先经它鉴权再转过来。
final class LocalServer {
    typealias Handler = (_ method: String, _ path: String, _ body: Data) async -> (Int, Any)

    private let listener: NWListener
    private let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).map { String(format: "%02x", $0) }.joined()
    private let queue = DispatchQueue(label: "tether.screen.server")
    private let handler: Handler

    static var dataDir: URL {
        if let h = ProcessInfo.processInfo.environment["TETHER_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tether")
    }
    static var infoFile: URL { dataDir.appendingPathComponent("screen.json") }

    init(handler: @escaping Handler) throws {
        self.handler = handler
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
    }

    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = self.listener.port?.rawValue { self.writeInfo(port: Int(port)) }
            case .failed(let e):
                NSLog("本机接口启动失败：\(e)")
                exit(1)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
    }

    func stop() { try? FileManager.default.removeItem(at: Self.infoFile) }

    private func writeInfo(port: Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info: [String: Any] = ["port": port, "token": token, "pid": ProcessInfo.processInfo.processIdentifier, "version": App.version]
        guard let data = try? JSONSerialization.data(withJSONObject: info) else { return }
        let tmp = Self.dataDir.appendingPathComponent(".screen.json.tmp")
        fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? fm.replaceItemAt(Self.infoFile, withItemAt: tmp)
        if !fm.fileExists(atPath: Self.infoFile.path) { try? fm.moveItem(at: tmp, to: Self.infoFile) }
    }

    // MARK: 极简 HTTP/1.1：一次请求一个连接，Content-Length 定长正文

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.count > 4 << 20 || error != nil { c.cancel(); return }
            guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done { c.cancel() } else { self.receive(c, buffer: buf) }
                return
            }
            let head = String(decoding: buf[..<sep.lowerBound], as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ")
            guard first.count >= 2 else { c.cancel(); return }
            var headers: [String: String] = [:]
            for l in lines {
                guard let i = l.firstIndex(of: ":") else { continue }
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
            let need = Int(headers["content-length"] ?? "0") ?? 0
            let body = buf[sep.upperBound...]
            if body.count < need {
                if done { c.cancel() } else { self.receive(c, buffer: buf) }
                return
            }
            let method = String(first[0]), path = String(first[1])
            guard Self.equal(headers["x-tether-token"] ?? "", self.token) else {
                self.respond(c, 401, ["error": "unauthorized"])
                return
            }
            let payload = Data(body.prefix(need))
            Task {
                let (status, obj) = await self.handler(method, path, payload)
                self.respond(c, status, obj)
            }
        }
    }

    private func respond(_ c: NWConnection, _ status: Int, _ obj: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        var out = Data("HTTP/1.1 \(status) \(status < 400 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    /// 定长比较，避免按字节提前返回
    private static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var d: UInt8 = 0
        for i in 0..<x.count { d |= x[i] ^ y[i] }
        return d == 0
    }
}
