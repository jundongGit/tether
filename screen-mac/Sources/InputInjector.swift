import Foundation
import CoreGraphics
import ApplicationServices

/// 把手机发来的操作转成系统鼠标、键盘事件（需要「辅助功能」权限）。
/// 坐标是相对当前显示器的 0–1 比例，换算成全局坐标后投递。
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var displayId: CGDirectDisplayID
    private var down: Set<Int> = []
    private var lastPoint = CGPoint.zero
    private var lastClickAt = Date.distantPast
    private var clickCount = 0

    init(displayId: CGDirectDisplayID) { self.displayId = displayId }

    func setDisplay(_ id: CGDirectDisplayID) { displayId = id }

    static var trusted: Bool { AXIsProcessTrusted() }

    func handle(_ m: [String: Any]) {
        guard Self.trusted, let t = m["t"] as? String else { return }
        let p = point(m)
        switch t {
        case "m":
            move(to: p)
        case "d":
            button(m["b"] as? Int ?? 0, down: true, at: p, count: m["n"] as? Int)
        case "u":
            button(m["b"] as? Int ?? 0, down: false, at: p, count: m["n"] as? Int)
        case "c":
            // n = 手机端统计的连续点按次数；每次只发一组按下/抬起，系统据 clickState 识别双击、三击
            let b = m["b"] as? Int ?? 0, n = max(1, min(3, m["n"] as? Int ?? 1))
            move(to: p)
            button(b, down: true, at: p, count: n)
            button(b, down: false, at: p, count: n)
        case "s":
            trackpad(m, at: p)
        case "k":
            guard let code = m["k"] as? Int else { return }
            key(CGKeyCode(code), flags: flags(m["m"] as? [String] ?? []))
        case "txt":
            if let s = m["s"] as? String { type(s) }
        default:
            break
        }
    }

    // MARK: 鼠标

    private func point(_ m: [String: Any]) -> CGPoint? {
        guard let x = (m["x"] as? NSNumber)?.doubleValue, let y = (m["y"] as? NSNumber)?.doubleValue else { return nil }
        let b = CGDisplayBounds(displayId)
        return CGPoint(x: b.minX + min(max(x, 0), 1) * (b.width - 1), y: b.minY + min(max(y, 0), 1) * (b.height - 1))
    }

    private func move(to p: CGPoint?) {
        guard let p else { return }
        lastPoint = p
        let type: CGEventType = down.contains(0) ? .leftMouseDragged : down.contains(1) ? .rightMouseDragged : .mouseMoved
        let button: CGMouseButton = down.contains(1) ? .right : .left
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)?.post(tap: .cghidEventTap)
    }

    private func button(_ b: Int, down isDown: Bool, at p: CGPoint?, count: Int?) {
        let pos = p ?? lastPoint
        if p != nil { lastPoint = pos }
        if isDown {
            // 没给次数时按系统规则推算双击：0.4 秒内、同一位置附近
            if let count { clickCount = count } else {
                clickCount = Date().timeIntervalSince(lastClickAt) < 0.4 ? min(clickCount + 1, 3) : 1
                lastClickAt = Date()
            }
            down.insert(b)
        } else {
            down.remove(b)
        }
        let type: CGEventType
        let button: CGMouseButton
        switch b {
        case 1: type = isDown ? .rightMouseDown : .rightMouseUp; button = .right
        case 2: type = isDown ? .otherMouseDown : .otherMouseUp; button = .center
        default: type = isDown ? .leftMouseDown : .leftMouseUp; button = .left
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pos, mouseButton: button)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        e?.post(tap: .cghidEventTap)
    }

    // MARK: 触控板滚动

    /// 手机双指滑动 → 带相位的连续滚动事件（与真实触控板一致：开始 / 进行中 / 结束，松手后惯性）。
    /// 增量是画面宽度的比例，按当前显示器的点数换算；小数部分累计，慢速滑动不丢失
    private var remainder = CGPoint.zero
    private var momentum: DispatchSourceTimer?
    private var velocity = CGPoint.zero

    private func trackpad(_ m: [String: Any], at p: CGPoint?) {
        let w = CGDisplayBounds(displayId).width
        let num = { (k: String) in (m[k] as? NSNumber)?.doubleValue ?? 0 }
        switch m["ph"] as? String {
        case "b":
            stopMomentum(post: true)
            if p != nil { move(to: p) }
            remainder = .zero
            postScroll(dx: 0, dy: 0, phase: 1)
        case "c":
            postScroll(dx: num("dx") * w, dy: num("dy") * w, phase: 2)
        case "e":
            postScroll(dx: 0, dy: 0, phase: 4)
            let v = CGPoint(x: num("vx") * w, y: num("vy") * w)
            let cap = 9000.0
            velocity = CGPoint(x: max(-cap, min(cap, v.x)), y: max(-cap, min(cap, v.y)))
            if hypot(velocity.x, velocity.y) > 120 { startMomentum() }
        default:
            // 旧版协议：无相位的像素增量
            if p != nil { move(to: p) }
            postScroll(dx: num("dx"), dy: num("dy"), phase: 0)
        }
    }

    private func postScroll(dx: Double, dy: Double, phase: Int64, momentumPhase: Int64 = 0) {
        let fx = dx + remainder.x, fy = dy + remainder.y
        let ix = fx.rounded(.towardZero), iy = fy.rounded(.towardZero)
        remainder = CGPoint(x: fx - ix, y: fy - iy)
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(iy))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(ix))
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fy)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fx)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        e.post(tap: .cghidEventTap)
    }

    /// 惯性：60 Hz 逐帧衰减，接近触控板松手后的滑行手感；新的滑动开始时立即停止
    private func startMomentum() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        var first = true
        t.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.velocity = CGPoint(x: self.velocity.x * 0.95, y: self.velocity.y * 0.95)
            if hypot(self.velocity.x, self.velocity.y) < 40 { self.stopMomentum(post: true); return }
            self.postScroll(dx: self.velocity.x / 60, dy: self.velocity.y / 60, phase: 0, momentumPhase: first ? 1 : 2)
            first = false
        }
        momentum = t
        t.resume()
    }

    private func stopMomentum(post: Bool) {
        guard let t = momentum else { return }
        t.cancel()
        momentum = nil
        velocity = .zero
        if post { postScroll(dx: 0, dy: 0, phase: 0, momentumPhase: 3) }
    }

    // MARK: 键盘

    private func flags(_ mods: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in mods {
            switch m {
            case "cmd": f.insert(.maskCommand)
            case "opt": f.insert(.maskAlternate)
            case "ctrl": f.insert(.maskControl)
            case "shift": f.insert(.maskShift)
            default: break
            }
        }
        return f
    }

    private func key(_ code: CGKeyCode, flags: CGEventFlags) {
        for isDown in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    /// 直接投递 Unicode 文本，与 Mac 当前的键盘布局、输入法无关
    private func type(_ s: String) {
        let units = Array(s.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for isDown in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                e?.flags = []
                chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                e?.post(tap: .cghidEventTap)
            }
            i += 16
        }
    }

    /// 断开时松开所有仍按着的键，避免 Mac 上留下「卡住」的鼠标按键
    func releaseAll() {
        stopMomentum(post: false)
        for b in down { button(b, down: false, at: nil, count: nil) }
        down.removeAll()
    }
}
