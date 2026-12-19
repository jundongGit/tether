import Foundation

enum Format {
    /// 列表里的相对时间：刚刚 / 5 分钟 / 3 小时 / 2 天
    /// Mac 上的绝对路径：家目录缩写成 ~（服务端给的是 /Users/<用户名>/…）
    static func shortPath(_ p: String) -> String {
        let parts = p.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[1] == "Users" else { return p }
        return (["~"] + parts.dropFirst(3)).joined(separator: "/")
    }

    static func ago(_ ms: Double, now: Date = Date()) -> String {
        guard ms > 0 else { return "" }
        let s = max(0, Int(now.timeIntervalSince1970 - ms / 1000))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分钟" }
        if s < 86400 { return "\(s / 3600) 小时" }
        return "\(s / 86400) 天"
    }

    /// 会话列表的时间（微信式）：今天 14:26 / 昨天 / 星期二 / 10月12日 / 2025年10月12日
    static func listTime(_ ms: Double, now: Date = Date()) -> String {
        guard ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: ms / 1000)
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(d) {
            f.dateFormat = "HH:mm"
        } else if cal.isDateInYesterday(d) {
            return "昨天"
        } else if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day, days < 7 {
            f.dateFormat = "EEEE"
        } else if cal.isDate(d, equalTo: now, toGranularity: .year) {
            f.dateFormat = "M月d日"
        } else {
            f.dateFormat = "yyyy年M月d日"
        }
        return f.string(from: d)
    }

    /// 对话里的日期分隔：今天只显示时刻，其他日子带月日
    static func clock(_ ms: Double) -> String {
        let d = Date(timeIntervalSince1970: ms / 1000)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M月d日 HH:mm"
        return f.string(from: d)
    }

    static func sameDay(_ a: Double, _ b: Double) -> Bool {
        Calendar.current.isDate(Date(timeIntervalSince1970: a / 1000), inSameDayAs: Date(timeIntervalSince1970: b / 1000))
    }

    /// Claude 回复里的 markdown → 可显示的富文本。
    /// 系统解析器只支持行内语法：先把标题变粗体、表格每行压成「a · b · c」、去掉分隔行。
    static func markdown(_ text: String) -> AttributedString {
        // 解析不便宜（正则 + 系统 markdown + 链接识别），列表每次重绘都会调，按原文缓存
        if let hit = cache.object(forKey: text as NSString) { return hit.value }
        let out = parseMarkdown(text)
        cache.setObject(Box(out), forKey: text as NSString)
        return out
    }

    private final class Box { let value: AttributedString; init(_ v: AttributedString) { value = v } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 400; return c }()

    private static func parseMarkdown(_ text: String) -> AttributedString {
        var lines: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.range(of: #"^\|?[ :|-]*-{3,}[ :|-]*\|?$"#, options: .regularExpression) != nil { continue }
            if t.hasPrefix("|") && t.hasSuffix("|") && t.count > 1 {
                let cells = t.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                lines.append(cells.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " · "))
                continue
            }
            if let r = raw.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                lines.append("**" + raw[r.upperBound...] + "**")
                continue
            }
            lines.append(raw)
        }
        let src = lines.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var out = (try? AttributedString(markdown: src, options: opts)) ?? AttributedString(src)
        linkify(&out)
        return out
    }

    enum Segment {
        case text(String)
        case code(String)
    }

    /// 按 ``` 围栏切成正文段和代码段；没闭合的围栏把剩下的都当代码
    static func segments(_ text: String) -> [Segment] {
        var out: [Segment] = []
        var buf: [String] = []
        var inCode = false
        func flush() {
            let joined = buf.joined(separator: "\n")
            if inCode {
                out.append(.code(joined))
            } else if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(joined.trimmingCharacters(in: .newlines)))
            }
            buf = []
        }
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
            } else {
                buf.append(line)
            }
        }
        flush()
        return out
    }

    /// 折叠预览用：去掉围栏行，代码当普通文字显示前几行
    static func stripFences(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
    }

    /// 裸网址变成可点链接（系统 markdown 只认 [文字](网址) 写法）
    static func linkify(_ a: inout AttributedString) {
        let plain = String(a.characters)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return }
        let ns = plain as NSString
        for m in detector.matches(in: plain, range: NSRange(location: 0, length: ns.length)) {
            guard let url = m.url, url.scheme?.hasPrefix("http") == true,
                  let r = Range(m.range, in: plain),
                  let lo = AttributedString.Index(r.lowerBound, within: a),
                  let hi = AttributedString.Index(r.upperBound, within: a),
                  a[lo..<hi].link == nil else { continue }
            a[lo..<hi].link = url
        }
    }

    static func linked(_ text: String) -> AttributedString {
        var a = AttributedString(text)
        linkify(&a)
        return a
    }
}
