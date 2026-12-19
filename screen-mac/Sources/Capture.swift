import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import WebRTC

struct DisplayInfo {
    let id: CGDirectDisplayID
    let name: String
    let width: Int     // 像素
    let height: Int
    let main: Bool

    var json: [String: Any] { ["id": Int(id), "name": name, "width": width, "height": height, "main": main] }

    static func all() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return [] }
        let screens = NSScreenNames.map()
        return ids.prefix(Int(n)).map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayInfo(id: id, name: screens[id] ?? "显示器",
                               width: mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)),
                               height: mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id)),
                               main: CGDisplayIsMain(id) != 0)
        }
    }
}

import AppKit
enum NSScreenNames {
    static func map() -> [CGDirectDisplayID: String] {
        var out: [CGDirectDisplayID: String] = [:]
        let read = {
            for s in NSScreen.screens {
                if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    out[CGDirectDisplayID(n.uint32Value)] = s.localizedName
                }
            }
        }
        if Thread.isMainThread { read() } else { DispatchQueue.main.sync(execute: read) }
        return out
    }
}

/// 一路屏幕采集：ScreenCaptureKit 出 NV12 帧，按目标尺寸在 GPU 上缩放，交给 WebRTC 的视频源编码。
/// 屏幕静止时系统不出新帧，这里每秒补发上一帧，保证新连接和丢包后能拿到画面。
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayId: CGDirectDisplayID
    private(set) var size: (w: Int, h: Int) = (0, 0)
    private let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "tether.screen.capture", qos: .userInteractive)
    private var last: CVPixelBuffer?
    private var lastAt = Date.distantPast
    private var timer: DispatchSourceTimer?
    var onStop: ((Error?) -> Void)?

    init(displayId: CGDirectDisplayID, source: RTCVideoSource) {
        self.displayId = displayId
        self.source = source
        self.capturer = RTCVideoCapturer(delegate: source)
    }

    func start(maxSize: Int, fps: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayId }) ?? content.displays.first else {
            throw NSError(domain: "tether", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到显示器"])
        }
        // 自身窗口（授权窗口）不进画面
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])

        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let pw = Double(mode?.pixelWidth ?? display.width), ph = Double(mode?.pixelHeight ?? display.height)
        let scale = min(1, Double(maxSize) / max(pw, ph))
        let w = Int(pw * scale) & ~1, h = Int(ph * scale) & ~1
        size = (w, h)

        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.showsCursor = true
        cfg.queueDepth = 6
        cfg.colorSpaceName = CGColorSpace.sRGB

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, let buf = self.last, Date().timeIntervalSince(self.lastAt) > 0.9 else { return }
            self.emit(buf)
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buf = CMSampleBufferGetImageBuffer(sb) else { return }
        last = buf
        emit(buf)
    }

    private var emitted = 0
    private func emit(_ buf: CVPixelBuffer) {
        lastAt = Date()
        emitted += 1
        #if DEBUG
        if emitted == 1 || emitted % 100 == 0 { NSLog("[capture] 已送出 \(emitted) 帧 \(CVPixelBufferGetWidth(buf))x\(CVPixelBufferGetHeight(buf))") }
        #endif
        let ns = Int64(CACurrentMediaTime() * 1_000_000_000)
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buf), rotation: ._0, timeStampNs: ns)
        source.capturer(capturer, didCapture: frame)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("屏幕采集停止：\(error)")
        onStop?(error)
    }
}
