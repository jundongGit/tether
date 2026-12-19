import SwiftUI
import UIKit

/// 远程屏幕画布：缩放平移看画面，手势转成 Mac 上的鼠标操作，隐藏输入框接收键盘输入。
/// 单指点按 = 点击（连点 = 双击 / 三击）；双指点按 = 右键；长按后拖动 = 按住拖动；
/// 双指拖动 = 滚动；未放大时单指拖动 = 滚动；双指捏合 = 缩放；放大后单指拖动 = 平移画面。
struct ScreenCanvas: UIViewControllerRepresentable {
    let connection: ScreenConnection
    @Binding var keyboard: Bool
    var onFirstFrame: () -> Void

    func makeUIViewController(context: Context) -> CanvasController {
        let c = CanvasController(connection: connection)
        c.onFirstFrame = onFirstFrame
        c.onKeyboardHidden = { keyboard = false }
        return c
    }

    func updateUIViewController(_ c: CanvasController, context: Context) {
        c.setKeyboard(keyboard)
        c.videoSizeChanged(connection.videoSize)
    }
}

final class CanvasController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let connection: ScreenConnection
    var onFirstFrame: (() -> Void)?
    var onKeyboardHidden: (() -> Void)?

    private let scroll = UIScrollView()
    private let video = VideoLayerView()
    private let keyField = KeyField()
    private var videoSize = CGSize(width: 16, height: 10)
    private var lastTap: (at: Date, point: CGPoint, count: Int)?
    private var dragging = false
    private var lastScroll: CGPoint = .zero
    private enum TwoFinger { case undecided, scroll, zoom }
    private var twoFinger = TwoFinger.undecided
    private var span0: CGFloat = 0
    private var lastScroll1: CGPoint = .zero
    private var pan1: UIPanGestureRecognizer!
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    init(connection: ScreenConnection) {
        self.connection = connection
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 8
        scroll.bouncesZoom = true
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.maximumNumberOfTouches = 1
        scroll.delaysContentTouches = false
        view.addSubview(scroll)
        scroll.addSubview(video)

        video.onSize = { [weak self] s in self?.videoSizeChanged(s) }
        video.onFrame = { [weak self] in self?.onFirstFrame?() }
        connection.renderer = video

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let right = UITapGestureRecognizer(target: self, action: #selector(onRightClick(_:)))
        right.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(onPress(_:)))
        press.minimumPressDuration = 0.35
        let pan2 = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        pan2.delegate = self
        right.require(toFail: pan2)
        // 未放大时单指拖动 → 滚动；放大后它不启动，交给滚动视图平移画面
        pan1 = UIPanGestureRecognizer(target: self, action: #selector(onScroll1(_:)))
        pan1.minimumNumberOfTouches = 1
        pan1.maximumNumberOfTouches = 1
        pan1.delegate = self
        pan1.require(toFail: press)
        for g in [tap, right, press, pan2, pan1!] { scroll.addGestureRecognizer(g) }
        scroll.panGestureRecognizer.require(toFail: press)
        scroll.panGestureRecognizer.require(toFail: pan1)

        keyField.connection = connection
        keyField.onHide = { [weak self] in self?.onKeyboardHidden?() }
        view.addSubview(keyField)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.frame = view.bounds
        layoutVideo()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in self.layoutVideo() })
    }

    func videoSizeChanged(_ s: CGSize) {
        guard s.width > 0, s.height > 0, abs(s.width / s.height - videoSize.width / videoSize.height) > 0.001 || videoSize != s else { return }
        videoSize = s
        layoutVideo()
    }

    /// 等比铺满可视区域（缩放 1 倍时），居中
    private func layoutVideo() {
        let b = scroll.bounds.size
        guard b.width > 0, b.height > 0 else { return }
        let fit = min(b.width / videoSize.width, b.height / videoSize.height)
        let base = CGSize(width: (videoSize.width * fit).rounded(), height: (videoSize.height * fit).rounded())
        // 尺寸没变时保留当前缩放，只在旋转、画面比例变化时复位
        if video.bounds.size == base { center(); return }
        scroll.zoomScale = 1
        video.frame = CGRect(origin: .zero, size: base)
        scroll.contentSize = base
        center()
    }

    private func center() {
        let b = scroll.bounds.size, c = scroll.contentSize
        scroll.contentInset = UIEdgeInsets(top: max(0, (b.height - c.height) / 2), left: max(0, (b.width - c.width) / 2),
                                           bottom: max(0, (b.height - c.height) / 2), right: max(0, (b.width - c.width) / 2))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { video }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === pan1 { return scroll.zoomScale <= 1.01 }
        return true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === scroll.pinchGestureRecognizer
    }

    // MARK: 坐标

    /// 画面上的位置 → Mac 显示器上的 0–1 比例；落在画面外返回 nil
    private func normalized(_ g: UIGestureRecognizer) -> CGPoint? {
        let p = g.location(in: video)
        let b = video.bounds
        guard b.width > 0, b.height > 0 else { return nil }
        let x = p.x / b.width, y = p.y / b.height
        guard (-0.02...1.02).contains(x), (-0.02...1.02).contains(y) else { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    // MARK: 手势

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        guard let p = normalized(g) else { return }
        // 0.4 秒内、位置相近的连续点按累计为双击 / 三击
        let near = lastTap.map { abs($0.point.x - p.x) * video.bounds.width < 24 && abs($0.point.y - p.y) * video.bounds.height < 24 } ?? false
        let n = (lastTap != nil && near && Date().timeIntervalSince(lastTap!.at) < 0.4) ? min(lastTap!.count + 1, 3) : 1
        lastTap = (Date(), p, n)
        connection.send(["t": "c", "b": 0, "n": n, "x": p.x, "y": p.y])
    }

    @objc private func onRightClick(_ g: UITapGestureRecognizer) {
        guard let p = normalized(g) else { return }
        haptic.impactOccurred()
        connection.send(["t": "c", "b": 1, "n": 1, "x": p.x, "y": p.y])
    }

    @objc private func onPress(_ g: UILongPressGestureRecognizer) {
        let p = normalized(g)
        switch g.state {
        case .began:
            guard let p else { return }
            haptic.impactOccurred()
            dragging = true
            connection.send(["t": "m", "x": p.x, "y": p.y])
            connection.send(["t": "d", "b": 0, "n": 1, "x": p.x, "y": p.y])
        case .changed:
            guard dragging, let p else { return }
            connection.send(["t": "m", "x": p.x, "y": p.y])
        case .ended, .cancelled, .failed:
            guard dragging else { return }
            dragging = false
            var m: [String: Any] = ["t": "u", "b": 0, "n": 1]
            if let p { m["x"] = p.x; m["y"] = p.y }
            connection.send(m)
        default:
            break
        }
    }

    /// 两指间距：用于区分「双指滑动」与「双指捏合」
    private func span(_ g: UIGestureRecognizer) -> CGFloat {
        guard g.numberOfTouches >= 2 else { return span0 }
        let a = g.location(ofTouch: 0, in: view), b = g.location(ofTouch: 1, in: view)
        return hypot(a.x - b.x, a.y - b.y)
    }

    /// 双指滑动 → Mac 触控板滚动（手指方向即内容移动方向，与「自然滚动」一致）。
    /// 先判断意图：两指间距明显变化是捏合缩放，两指同向平移才是滚动；锁定滚动后暂停捏合，避免边滚边缩放。
    /// 增量以画面宽度的比例发送，Mac 端按显示器实际点数换算，内容始终跟随手指
    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view)
        let w = max(1, video.frame.width)
        switch g.state {
        case .began:
            twoFinger = .undecided
            span0 = span(g)
            lastScroll = .zero
        case .changed:
            if twoFinger == .undecided {
                let ds = abs(span(g) - span0), mv = hypot(t.x, t.y)
                if ds > 18 && ds > mv * 0.6 {
                    twoFinger = .zoom
                } else if mv > 8 {
                    twoFinger = .scroll
                    scroll.pinchGestureRecognizer?.isEnabled = false
                    var m: [String: Any] = ["t": "s", "ph": "b"]
                    if let p = normalized(g) { m["x"] = p.x; m["y"] = p.y }
                    connection.send(m)
                }
            }
            guard twoFinger == .scroll else { return }
            let dx = (t.x - lastScroll.x) / w, dy = (t.y - lastScroll.y) / w
            lastScroll = t
            connection.send(["t": "s", "ph": "c", "dx": dx, "dy": dy])
        case .ended, .cancelled, .failed:
            if twoFinger == .scroll {
                let v = g.velocity(in: view)
                let fling = g.state == .ended
                connection.send(["t": "s", "ph": "e", "vx": fling ? v.x / w : 0, "vy": fling ? v.y / w : 0])
            }
            scroll.pinchGestureRecognizer?.isEnabled = true
            twoFinger = .undecided
        default:
            break
        }
    }

    /// 单指拖动 → 滚动（与双指滚动相同的相位与惯性）
    @objc private func onScroll1(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view)
        let w = max(1, video.frame.width)
        switch g.state {
        case .began:
            lastScroll1 = .zero
            var m: [String: Any] = ["t": "s", "ph": "b"]
            if let p = normalized(g) { m["x"] = p.x; m["y"] = p.y }
            connection.send(m)
            fallthrough
        case .changed:
            let dx = (t.x - lastScroll1.x) / w, dy = (t.y - lastScroll1.y) / w
            lastScroll1 = t
            if dx != 0 || dy != 0 { connection.send(["t": "s", "ph": "c", "dx": dx, "dy": dy]) }
        case .ended, .cancelled, .failed:
            let v = g.velocity(in: view)
            let fling = g.state == .ended
            connection.send(["t": "s", "ph": "e", "vx": fling ? v.x / w : 0, "vy": fling ? v.y / w : 0])
        default:
            break
        }
    }

    // MARK: 键盘

    func setKeyboard(_ on: Bool) {
        if on, !keyField.isFirstResponder { keyField.becomeFirstResponder() }
        if !on, keyField.isFirstResponder { keyField.resignFirstResponder() }
    }

    // 外接键盘：画布获得焦点时直接转发
    override var canBecomeFirstResponder: Bool { true }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let k = p.key, keyField.forward(k) { continue }
            rest.insert(p)
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
}

/// 隐藏的输入框：支持中文等输入法（组字完成后才发送），退格与回车单独转成按键
final class KeyField: UITextField, UITextFieldDelegate {
    weak var connection: ScreenConnection?
    var onHide: (() -> Void)?
    private static let sentinel = "\u{200B}"
    private var mods: Set<String> = []
    private var modButtons: [String: UIButton] = [:]

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
        alpha = 0.01
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        returnKeyType = .default
        text = Self.sentinel
        delegate = self
        addTarget(self, action: #selector(changed), for: .editingChanged)
        inputAccessoryView = makeBar()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        guard markedTextRange == nil else { return }
        let t = text ?? ""
        if t.isEmpty || !t.hasPrefix(Self.sentinel) {
            key(MacKey.delete)
        } else {
            let typed = String(t.dropFirst(Self.sentinel.count))
            if !typed.isEmpty { emit(typed) }
        }
        text = Self.sentinel
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        key(MacKey.ret)
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) { onHide?() }

    /// 有修饰键时把单个字符转成组合键（如 ⌘C），否则按文字输入
    private func emit(_ s: String) {
        if !mods.isEmpty, s.count == 1, let c = s.first, let code = MacKey.code(for: c) {
            key(code)
            return
        }
        clearMods()
        connection?.send(["t": "txt", "s": s])
    }

    private func key(_ code: Int) {
        connection?.send(["t": "k", "k": code, "m": Array(mods)])
        clearMods()
    }

    private func clearMods() {
        guard !mods.isEmpty else { return }
        mods.removeAll()
        for (_, b) in modButtons { b.isSelected = false; style(b) }
    }

    /// 外接键盘的组合键与功能键直接按键码发送；普通字符交给输入框（走输入法）
    func forward(_ k: UIKey) -> Bool {
        let m = MacKey.modifiers(k.modifierFlags.subtracting(.alphaShift))
        if let code = MacKey.code(for: k.keyCode) {
            connection?.send(["t": "k", "k": code, "m": m])
            return true
        }
        if m.contains(where: { $0 != "shift" }), let c = k.charactersIgnoringModifiers.first, let code = MacKey.code(for: c) {
            connection?.send(["t": "k", "k": code, "m": m])
            return true
        }
        if !isFirstResponder, !k.characters.isEmpty {
            connection?.send(["t": "txt", "s": k.characters])
            return true
        }
        return false
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let k = p.key, k.modifierFlags.intersection([.command, .control, .alternate]).isEmpty == false || MacKey.code(for: k.keyCode).map({ $0 != MacKey.delete && $0 != MacKey.ret }) == true {
                if forward(k) { continue }
            }
            rest.insert(p)
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    // MARK: 键盘上方的功能键条

    private func makeBar() -> UIView {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scrollBar = UIScrollView()
        scrollBar.showsHorizontalScrollIndicator = false
        scrollBar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(scrollBar)
        scrollBar.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollBar.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            scrollBar.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            scrollBar.topAnchor.constraint(equalTo: bar.topAnchor),
            scrollBar.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollBar.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scrollBar.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scrollBar.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 36),
        ])
        func add(_ title: String, _ action: @escaping () -> Void) -> UIButton {
            let b = UIButton(type: .system, primaryAction: UIAction { _ in action() })
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
            b.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
            b.layer.cornerRadius = 8
            style(b)
            stack.addArrangedSubview(b)
            return b
        }
        _ = add("esc") { [weak self] in self?.key(MacKey.escape) }
        _ = add("tab") { [weak self] in self?.key(MacKey.tab) }
        for (sym, name) in [("⌘", "cmd"), ("⌥", "opt"), ("⌃", "ctrl"), ("⇧", "shift")] {
            var ref: UIButton?
            let b = add(sym) { [weak self] in
                guard let self, let b = ref else { return }
                if self.mods.contains(name) { self.mods.remove(name); b.isSelected = false } else { self.mods.insert(name); b.isSelected = true }
                self.style(b)
            }
            ref = b
            modButtons[name] = b
        }
        _ = add("←") { [weak self] in self?.key(MacKey.left) }
        _ = add("↑") { [weak self] in self?.key(MacKey.up) }
        _ = add("↓") { [weak self] in self?.key(MacKey.down) }
        _ = add("→") { [weak self] in self?.key(MacKey.right) }
        _ = add("⌦") { [weak self] in self?.key(MacKey.forwardDelete) }
        let hide = UIButton(type: .system, primaryAction: UIAction { [weak self] _ in self?.resignFirstResponder() })
        hide.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        hide.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        hide.accessibilityLabel = "收起键盘"
        stack.addArrangedSubview(hide)
        return bar
    }

    private func style(_ b: UIButton) {
        b.backgroundColor = b.isSelected ? .tintColor : .secondarySystemBackground
        b.setTitleColor(b.isSelected ? .white : .label, for: .normal)
        b.setTitleColor(.white, for: .selected)
    }
}
