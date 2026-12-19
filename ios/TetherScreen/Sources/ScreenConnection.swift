import Foundation
import UIKit
import WebRTC

/// 到一台 Mac 的远程屏幕连接。
/// 流程：从中转服务器取连接地址 → 本地生成 offer（只收视频 + 操作数据通道）并收集完候选地址 →
/// 经端到端加密通道交给 Mac → 拿回 answer。之后画面与操作都走 WebRTC（直连优先，不通时经 TURN 转发）。
@MainActor
@Observable
final class ScreenConnection: NSObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting
        case failed(String)
    }

    let link: MacLink
    private(set) var phase: Phase = .idle
    private(set) var route: String = ""          // direct / relay
    private(set) var displays: [DisplayItem] = []
    private(set) var display: Int?
    private(set) var videoSize: CGSize = .zero
    private(set) var control = true              // Mac 已授予辅助功能，可操控
    private(set) var rtt: Int?
    var quality: Quality = Quality.saved { didSet { Quality.saved = quality; send(["t": "q", "max": quality.maxSize]) } }

    enum Quality: String, CaseIterable, Identifiable {
        case smooth, standard, high
        var id: String { rawValue }
        var title: String { switch self { case .smooth: "流畅"; case .standard: "标准"; case .high: "高清" } }
        var maxSize: Int { switch self { case .smooth: 1280; case .standard: 1920; case .high: 2880 } }
        static var saved: Quality {
            get { Quality(rawValue: UserDefaults.standard.string(forKey: "screen.quality") ?? "") ?? .standard }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: "screen.quality") }
        }
    }

    weak var renderer: (RTCVideoRenderer & AnyObject)? {
        didSet {
            if let old = oldValue { track?.remove(old) }
            if let renderer { track?.add(renderer) }
        }
    }

    private var pc: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var track: RTCVideoTrack?
    private var gathered: CheckedContinuation<Void, Never>?
    private var attempt = 0
    private var closedByUser = false
    private var pingTimer: Timer?
    private var generation = 0

    nonisolated static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    init(link: MacLink) { self.link = link }

    func start() {
        // 已在连接或已连上时忽略重复调用（SwiftUI 可能多次触发 onAppear）
        if !closedByUser, phase == .connecting || phase == .connected || phase == .reconnecting { return }
        closedByUser = false
        attempt = 0
        Task { await connect() }
    }

    /// 退到后台不断开：申请后台时间维持传输；系统挂起后连接短暂中断，回到前台时通常可直接恢复
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    func enterBackground() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "screen") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    func enterForeground() {
        endBackgroundTask()
        switch phase {
        case .idle where !closedByUser: start()
        case .failed: retry()
        default: break
        }
    }

    private func endBackgroundTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    func stop() {
        closedByUser = true
        send(["t": "bye"])
        teardown()
        phase = .idle
        let link = link
        Task.detached { await ScreenAPI.shared.closeDesktop(link) }
    }

    private func teardown() {
        generation += 1
        pingTimer?.invalidate()
        pingTimer = nil
        if let r = renderer { track?.remove(r) }
        track = nil
        channel?.close()
        channel = nil
        pc?.close()
        pc = nil
        finishGathering()
    }

    private func connect() async {
        teardown()
        let gen = generation
        phase = attempt == 0 ? .connecting : .reconnecting
        do {
            let ice = await ScreenAPI.shared.iceServers(link)
            let cfg = RTCConfiguration()
            cfg.iceServers = ice.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
            cfg.sdpSemantics = .unifiedPlan
            cfg.bundlePolicy = .maxBundle
            cfg.rtcpMuxPolicy = .require
            cfg.continualGatheringPolicy = .gatherOnce
            // 后台挂起期间收不到对端响应，放宽判定为失效的时间，回到前台后可直接恢复
            cfg.iceInactiveTimeout = 90_000
            #if DEBUG
            if ProcessInfo.processInfo.environment["TETHER_FORCE_RELAY"] != nil { cfg.iceTransportPolicy = .relay }
            #endif
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            guard let pc = Self.factory.peerConnection(with: cfg, constraints: constraints, delegate: self) else {
                throw APIError.server("无法创建连接")
            }
            self.pc = pc

            let initTr = RTCRtpTransceiverInit()
            initTr.direction = .recvOnly
            if let tr = pc.addTransceiver(of: .video, init: initTr) {
                let caps = Self.factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
                let ordered = caps.filter { $0.name == "H264" } + caps.filter { $0.name != "H264" }
                try? tr.setCodecPreferences(ordered)
                track = tr.receiver.track as? RTCVideoTrack
                if let r = renderer { track?.add(r) }
            }
            let dcCfg = RTCDataChannelConfiguration()
            dcCfg.isOrdered = true
            if let ch = pc.dataChannel(forLabel: "input", configuration: dcCfg) {
                ch.delegate = self
                channel = ch
            }

            let offer = try await pc.offer(for: constraints)
            try await pc.setLocalDescription(offer)
            if pc.iceGatheringState != .complete {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    gathered = c
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(4))
                        self?.finishGathering()
                    }
                }
            }
            guard gen == generation, let sdp = pc.localDescription?.sdp else { return }
            let answer = try await ScreenAPI.shared.offer(link, sdp: sdp, ice: ice, display: display, maxSize: quality.maxSize)
            guard gen == generation else { return }
            control = answer.control ?? true
            try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer.sdp))
            // 15 秒内没连上视为失败
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, gen == self.generation, self.phase != .connected else { return }
                self.fail("连接超时")
            }
        } catch {
            guard gen == generation else { return }
            fail(Self.message(for: error))
        }
    }

    static func message(for error: Error) -> String {
        if let e = error as? APIError {
            switch e.code {
            case "helper-missing": return "Mac 未安装 Tether Screen"
            case "helper-stopped": return "Mac 上的 Tether Screen 未运行"
            case "screen-permission": return "Mac 未授予屏幕录制权限"
            default: return e.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// 网络切换等导致的断开自动重连两次，仍失败再交给用户
    private func fail(_ message: String) {
        teardown()
        guard !closedByUser else { return }
        let permanent = message.contains("Tether Screen") || message.contains("权限") || message.contains("解除配对")
        if !permanent && attempt < 2 {
            attempt += 1
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Double(self?.attempt ?? 1)))
                guard let self, !self.closedByUser else { return }
                await self.connect()
            }
            return
        }
        phase = .failed(message)
    }

    func retry() {
        attempt = 0
        closedByUser = false
        Task { await connect() }
    }

    private func finishGathering() {
        let c = gathered
        gathered = nil
        c?.resume()
    }

    // MARK: 操作

    func send(_ obj: [String: Any]) {
        guard let ch = channel, ch.readyState == .open, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        ch.sendData(RTCDataBuffer(data: d, isBinary: false))
    }

    func selectDisplay(_ id: Int) {
        display = id
        send(["t": "disp", "id": id])
    }

    private func handle(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "info":
            if let list = m["displays"] as? [[String: Any]],
               let d = try? JSONSerialization.data(withJSONObject: list),
               let items = try? JSONDecoder().decode([DisplayItem].self, from: d) { displays = items }
            display = m["display"] as? Int
            if let w = m["width"] as? Int, let h = m["height"] as? Int, w > 0, h > 0 { videoSize = CGSize(width: w, height: h) }
            if let c = m["control"] as? Bool { control = c }
        case "pong":
            if let ts = m["ts"] as? Double { rtt = Int(Date().timeIntervalSince1970 * 1000 - ts) }
        default:
            break
        }
    }

    private func onConnected() {
        attempt = 0
        phase = .connected
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.send(["t": "ping", "ts": Date().timeIntervalSince1970 * 1000])
                self?.refreshRoute()
            }
        }
        refreshRoute()
    }

    /// 刚连上时选中的候选对可能还没标记 nominated，随心跳每 2 秒重新判断一次（网络切换后线路也会变）
    private func refreshRoute() {
        pc?.statistics { [weak self] report in
            let stats = report.statistics
            let pair = stats.values.first { s in
                s.type == "candidate-pair" && (s.values["state"] as? String) == "succeeded" && (s.values["nominated"] as? Bool ?? false)
            }
            var r = "direct"
            if let localId = pair?.values["localCandidateId"] as? String, let local = stats[localId],
               (local.values["candidateType"] as? String) == "relay" { r = "relay" }
            if let remoteId = pair?.values["remoteCandidateId"] as? String, let remote = stats[remoteId],
               (remote.values["candidateType"] as? String) == "relay" { r = "relay" }
            #if DEBUG
            if let inbound = stats.values.first(where: { $0.type == "inbound-rtp" }), let cid = inbound.values["codecId"] as? String {
                NSLog("[conn] 线路 \(r) 编码 \(String(describing: stats[cid]?.values["mimeType"]))")
            }
            #endif
            Task { @MainActor in self?.route = r }
        }
    }
}

extension ScreenConnection: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCIceGatheringState) {
        if s == .complete { Task { @MainActor in self.finishGathering() } }
    }

    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCPeerConnectionState) {
        Task { @MainActor in
            guard pc === self.pc else { return }
            switch s {
            case .connected: self.onConnected()
            case .failed: self.fail("连接已断开")
            case .disconnected:
                // 回到前台时连接通常一秒内自行恢复，短暂中断不提示
                try? await Task.sleep(for: .seconds(1.5))
                guard pc === self.pc, pc.connectionState == .disconnected else { return }
                self.phase = .reconnecting
                try? await Task.sleep(for: .seconds(6))
                if pc === self.pc, pc.connectionState == .disconnected { self.fail("连接已断开") }
            default: break
            }
        }
    }

    nonisolated func dataChannelDidChangeState(_ ch: RTCDataChannel) {}

    nonisolated func dataChannel(_ ch: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let m = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        let box = UncheckedBox(m)
        Task { @MainActor in self.handle(box.value) }
    }

    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCSignalingState) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didGenerate c: RTCIceCandidate) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}
