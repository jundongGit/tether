import Foundation

/// 连接过程日志：~/.tether/screen.log（超过 1 MB 时轮转一次）。用于排查「连不上」一类问题，不记录画面与输入内容
enum Log {
    private static let queue = DispatchQueue(label: "com.example.tether.screen.log")
    private static let url = LocalServer.dataDir.appendingPathComponent("screen.log")
    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func write(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// SDP 里各类候选地址的数量，例如 host=2 srflx=1 relay=3
    static func candidates(_ sdp: String) -> String {
        var c: [String: Int] = [:]
        for line in sdp.split(whereSeparator: \.isNewline) where line.hasPrefix("a=candidate") {
            if let r = line.range(of: " typ ") {
                let t = line[r.upperBound...].split(separator: " ").first.map(String.init) ?? "?"
                c[t, default: 0] += 1
            }
        }
        return ["host", "srflx", "prflx", "relay"].map { "\($0)=\(c[$0] ?? 0)" }.joined(separator: " ")
    }
}
