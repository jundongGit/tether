import Foundation
import WebRTC

/// 一次远程屏幕连接：手机发起 offer（只收视频 + 一条操作数据通道），这里回 answer 并推屏幕视频。
/// 媒体与数据通道由 WebRTC 的 DTLS-SRTP 加密；offer/answer 经 Tether 的端到端加密通道交换，
/// 其中的 DTLS 指纹因此可信，中间人无法冒充任何一方。
final class RemoteSession: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    let id = UUID().uuidString.lowercased()
    let owner: String
    let createdAt = Date()
    private(set) var connected = false
    private(set) var route = ""

    private let pc: RTCPeerConnection
    private let source: RTCVideoSource
    private let track: RTCVideoTrack
    private var capture: ScreenCapture
    private let input: InputInjector
    private var channel: RTCDataChannel?
    private var gathered: CheckedContinuation<Void, Never>?
    private var relaySeen = false
    private let gatherLock = NSLock()
    private var maxSize: Int
    private let fps: Int
    var onClose: ((RemoteSession) -> Void)?
    private var closed = false

    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    init?(owner: String, iceServers: [RTCIceServer], displayId: CGDirectDisplayID, maxSize: Int, fps: Int) {
        let cfg = RTCConfiguration()
        cfg.iceServers = iceServers
        cfg.sdpSemantics = .unifiedPlan
        cfg.bundlePolicy = .maxBundle
        cfg.rtcpMuxPolicy = .require
        cfg.continualGatheringPolicy = .gatherOnce
        // 手机切到后台会被系统挂起，放宽失效判定，让它回到前台时可以直接恢复
        cfg.iceInactiveTimeout = 90_000
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        self.owner = owner
        self.maxSize = maxSize
        self.fps = fps
        source = Self.factory.videoSource(forScreenCast: true)
        track = Self.factory.videoTrack(with: source, trackId: "screen")
        capture = ScreenCapture(displayId: displayId, source: source)
        input = InputInjector(displayId: displayId)
        guard let pc = Self.factory.peerConnection(with: cfg, constraints: constraints, delegate: nil) else { return nil }
        self.pc = pc
        super.init()
        Log.write("配置 \(id.prefix(8)) " + pc.configuration.iceServers.map { "\($0.urlStrings.count)个地址 凭据=\($0.username != nil)" }.joined(separator: "; "))
        pc.delegate = self
    }

    /// 处理 offer，等候选地址收集完成后返回完整 answer（不做增量交换，一次往返即可建连）
    func answer(offer: String) async throws -> String {
        try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: Self.raiseH264Level(offer)))
        guard let tr = pc.transceivers.first(where: { $0.mediaType == .video }) else {
            throw NSError(domain: "tether", code: 2, userInfo: [NSLocalizedDescriptionKey: "offer 中没有视频通道"])
        }
        tr.sender.track = track
        var err: NSError?
        tr.setDirection(.sendOnly, error: &err)
        if let err { throw err }
        // 优先 H.264：Mac 与 iPhone 都有硬件编解码
        let caps = Self.factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        // High 档优先（同码率下文字更清晰），再其次 Baseline，最后才是软件编码的 VP8/VP9/AV1
        let h264 = caps.filter { $0.name == "H264" }
        let high = h264.filter { ($0.parameters["profile-level-id"] ?? "").hasPrefix("640c") }
        let ordered = high + h264.filter { !high.contains($0) } + caps.filter { $0.name != "H264" }
        try? tr.setCodecPreferences(ordered)

        try await capture.start(maxSize: maxSize, fps: fps)
        capture.onStop = { [weak self] _ in self?.close() }

        let answer = try await pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await pc.setLocalDescription(answer)
        tune(tr.sender)
        if pc.iceGatheringState != .complete {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                gatherLock.lock(); gathered = c; gatherLock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in self?.finishGathering() }
            }
        }
        return pc.localDescription?.sdp ?? answer.sdp
    }

    /// 默认 H.264 等级 3.1 最多 720p，硬件编码器拒绝更大的画面，WebRTC 会悄悄退回 VP8 软件编码（CPU 很高）。
    /// 把对方声明的接收等级提到 5.2（4K），编码器才会按屏幕实际尺寸走硬件编码
    static func raiseH264Level(_ sdp: String) -> String {
        sdp.replacingOccurrences(of: #"profile-level-id=(42e0|4200|640c|4d00)1f"#, with: "profile-level-id=$134", options: .regularExpression)
    }

    /// 屏幕内容以文字为主：保分辨率、降帧率；码率上限随画面尺寸调整
    private func tune(_ sender: RTCRtpSender) {
        let p = sender.parameters
        let pixels = Double(capture.size.w * capture.size.h)
        let maxBps = Int(min(12_000_000, max(2_500_000, pixels * Double(fps) * 0.12)))
        for e in p.encodings {
            e.maxBitrateBps = NSNumber(value: maxBps)
            e.minBitrateBps = NSNumber(value: 300_000)
            e.maxFramerate = NSNumber(value: fps)
            e.networkPriority = .high
        }
        p.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        sender.parameters = p
    }

    private func finishGathering() {
        gatherLock.lock()
        let c = gathered
        gathered = nil
        gatherLock.unlock()
        c?.resume()
    }

    var info: [String: Any] {
        ["t": "info", "display": Int(capture.displayId), "width": capture.size.w, "height": capture.size.h,
         "displays": DisplayInfo.all().map(\.json), "control": InputInjector.trusted]
    }

    private func send(_ obj: [String: Any]) {
        guard let ch = channel, ch.readyState == .open, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        ch.sendData(RTCDataBuffer(data: d, isBinary: false))
    }

    /// 切换显示器或清晰度：换一路采集，WebRTC 轨道不变，手机端无需重连
    private func restartCapture(display: CGDirectDisplayID?, maxSize: Int?) {
        Task {
            if let maxSize { self.maxSize = max(640, min(3840, maxSize)) }
            let id = display ?? capture.displayId
            capture.stop()
            let c = ScreenCapture(displayId: id, source: source)
            c.onStop = { [weak self] _ in self?.close() }
            capture = c
            DispatchQueue.main.async { [input] in input.setDisplay(id) }
            do {
                try await c.start(maxSize: self.maxSize, fps: fps)
                if let s = pc.transceivers.first(where: { $0.mediaType == .video })?.sender { tune(s) }
                send(info)
            } catch {
                NSLog("切换采集失败：\(error)")
                close()
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        Log.write("关闭 \(id.prefix(8)) 已连上=\(connected)")
        DispatchQueue.main.async { [input] in input.releaseAll() }
        capture.stop()
        channel?.close()
        pc.close()
        finishGathering()
        onClose?(self)
    }

    // MARK: RTCPeerConnectionDelegate

    func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCIceGatheringState) {
        if s == .complete { finishGathering() }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCPeerConnectionState) {
        switch s {
        case .connected:
            connected = true
            updateRoute()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in self?.updateRoute() }
            logStats()
        case .failed, .closed:
            close()
        case .disconnected:
            // 网络切换、手机切到后台时会断开，90 秒内没恢复再关闭
            DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self] in
                if self?.pc.connectionState == .disconnected { self?.close() }
            }
        default:
            break
        }
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
    }

    /// 连接期间每 5 秒记一行：候选对往返时延、可用码率、实际码率、帧率、丢包、受限原因
    private var statsLogging = false
    private var lastBytes: (Double, Double)?
    private func logStats() {
        guard !statsLogging else { return }
        statsLogging = true
        func tick() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.pc.connectionState == .connected || self.pc.connectionState == .disconnected else { self?.statsLogging = false; return }
                self.pc.statistics { [weak self] report in
                    guard let self else { return }
                    let s = report.statistics
                    let pair = s.values.first { $0.type == "candidate-pair" && ($0.values["nominated"] as? Bool ?? false) && ($0.values["state"] as? String) == "succeeded" }
                    let v = { (k: String) in (pair?.values[k] as? NSNumber)?.doubleValue }
                    let local = (pair?.values["localCandidateId"] as? String).flatMap { s[$0]?.values }
                    let remote = (pair?.values["remoteCandidateId"] as? String).flatMap { s[$0]?.values }
                    let out = s.values.first { $0.type == "outbound-rtp" && ($0.values["kind"] as? String) == "video" }?.values
                    let rin = s.values.first { $0.type == "remote-inbound-rtp" }?.values
                    let now = Date().timeIntervalSince1970
                    let bytes = (out?["bytesSent"] as? NSNumber)?.doubleValue ?? 0
                    var kbps = 0.0
                    if let (t0, b0) = self.lastBytes, now > t0 { kbps = (bytes - b0) * 8 / (now - t0) / 1000 }
                    self.lastBytes = (now, bytes)
                    let n = { (d: [String: NSObject]?, k: String) in (d?[k] as? NSNumber)?.doubleValue }
                    Log.write(String(format: "统计 %@ rtt=%.0fms 可用=%.0fk 实发=%.0fk 目标=%.0fk fps=%.0f 丢包=%.3f 对端rtt=%.0fms 受限=%@ 本端=%@/%@ 对端=%@ %@",
                        String(self.id.prefix(8)),
                        (v("currentRoundTripTime") ?? -1) * 1000,
                        (v("availableOutgoingBitrate") ?? 0) / 1000, kbps,
                        (n(out, "targetBitrate") ?? 0) / 1000,
                        n(out, "framesPerSecond") ?? 0,
                        n(rin, "fractionLost") ?? 0,
                        (n(rin, "roundTripTime") ?? -1) * 1000,
                        (out?["qualityLimitationReason"] as? String) ?? "?",
                        (local?["candidateType"] as? String) ?? "?", (local?["relayProtocol"] as? String) ?? (local?["protocol"] as? String) ?? "?",
                        (remote?["candidateType"] as? String) ?? "?", (remote?["address"] as? String) ?? (remote?["ip"] as? String) ?? "?"))
                }
                tick()
            }
        }
        tick()
    }

    private func updateRoute() {
        pc.statistics { [weak self] report in
            let stats = report.statistics
            let pair = stats.values.first { $0.type == "candidate-pair" && ($0.values["state"] as? String) == "succeeded" && ($0.values["nominated"] as? Bool ?? false) }
            let type = { (key: String) in (pair?.values[key] as? String).flatMap { stats[$0]?.values["candidateType"] as? String } }
            self?.route = type("localCandidateId") == "relay" || type("remoteCandidateId") == "relay" ? "relay" : "direct"
            if let self { Log.write("线路 \(self.id.prefix(8)) \(self.route ?? "") 本端=\(type("localCandidateId") ?? "?") 对端=\(type("remoteCandidateId") ?? "?")") }
            #if DEBUG
            if let out = stats.values.first(where: { $0.type == "outbound-rtp" }) {
                let codec = (out.values["codecId"] as? String).flatMap { stats[$0]?.values["mimeType"] as? String } ?? "?"
                NSLog("[session] 线路 \(self?.route ?? "") 编码 \(codec) 编码器 \(out.values["encoderImplementation"] as? String ?? "?") \(String(describing: out.values["framesPerSecond"]))fps")
            }
            #endif
            NotificationCenter.default.post(name: .sessionsChanged, object: nil)
        }
    }

    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        channel = dataChannel
        dataChannel.delegate = self
    }

    func dataChannelDidChangeState(_ ch: RTCDataChannel) {
        if ch.readyState == .open { send(info) }
    }

    func dataChannel(_ ch: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let m = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any], let t = m["t"] as? String else { return }
        switch t {
        case "disp":
            if let id = m["id"] as? Int { restartCapture(display: CGDirectDisplayID(id), maxSize: nil) }
        case "q":
            if let s = m["max"] as? Int { restartCapture(display: nil, maxSize: s) }
        case "ping":
            send(["t": "pong", "ts": m["ts"] ?? 0])
        case "bye":
            close()
        default:
            // 统一在主线程串行注入（惯性滚动的定时器也在主线程），保持事件顺序
            let box = MessageBox(m)
            DispatchQueue.main.async { [input] in input.handle(box.value) }
        }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCIceConnectionState) {
        let names: [RTCIceConnectionState: String] = [.new: "new", .checking: "checking", .connected: "connected", .completed: "completed",
                                                      .failed: "failed", .disconnected: "disconnected", .closed: "closed"]
        Log.write("ice \(id.prefix(8)) \(names[s] ?? "\(s.rawValue)")")
    }
    func peerConnection(_ pc: RTCPeerConnection, didGenerate c: RTCIceCandidate) {
        // 拿到第一个中转地址后再等 0.6 秒收齐同批地址即回应答；剩下的 TCP/TLS 中转只是兜底，不必等满 5 秒
        if c.sdp.contains(" typ relay"), !relaySeen {
            relaySeen = true
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.finishGathering() }
        }
    }
    func peerConnection(_ pc: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
}

extension Notification.Name {
    static let sessionsChanged = Notification.Name("tether.screen.sessionsChanged")
}

private struct MessageBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ v: [String: Any]) { value = v }
}
