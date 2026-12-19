import UIKit
import AVFoundation
import WebRTC

/// 用系统视频层显示解码后的画面：放大时由合成器直接从原始帧采样，小字依然清晰
/// （Metal 视图的绘制尺寸固定为视图大小，放大后会发虚）。
final class VideoLayerView: UIView, RTCVideoRenderer {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var format: CMVideoFormatDescription?
    private var formatDims: CMVideoDimensions?
    var onSize: ((CGSize) -> Void)?
    var onFrame: (() -> Void)?
    private var firstFrame = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resize
        displayLayer.preventsDisplaySleepDuringVideoPlayback = false
        backgroundColor = .black
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSize(_ size: CGSize) {
        DispatchQueue.main.async { [weak self] in self?.onSize?(size) }
    }

    private var count = 0
    func renderFrame(_ frame: RTCVideoFrame?) {
        count += 1
        #if DEBUG
        if count == 1 || count % 100 == 0 { NSLog("[render] 帧 \(count) \(String(describing: frame.map { type(of: $0.buffer) })) \(frame?.width ?? 0)x\(frame?.height ?? 0) status=\(displayLayer.sampleBufferRenderer.status.rawValue)") }
        #endif
        guard let frame else { return }
        // 硬件解码出 CVPixelBuffer 直接用；软件解码（I420）转成 NV12 再交给视频层
        let pixel: CVPixelBuffer? = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer ?? nv12(from: frame.buffer.toI420())
        guard let buf = pixel else { return }
        let w = Int32(CVPixelBufferGetWidth(buf)), h = Int32(CVPixelBufferGetHeight(buf))
        if format == nil || formatDims?.width != w || formatDims?.height != h || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buf) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buf, formatDescriptionOut: &f)
            format = f
            formatDims = CMVideoDimensions(width: w, height: h)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buf, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let a = att.first {
            a[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        if firstFrame {
            firstFrame = false
            DispatchQueue.main.async { [weak self] in self?.onFrame?() }
        }
    }

    private var pool: CVPixelBufferPool?
    private var poolSize: (Int, Int) = (0, 0)

    private func nv12(from i420: RTCI420BufferProtocol) -> CVPixelBuffer? {
        let w = Int(i420.width), h = Int(i420.height)
        if pool == nil || poolSize != (w, h) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
            pool = p
            poolSize = (w, h)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let yDst = CVPixelBufferGetBaseAddressOfPlane(out, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvDst = CVPixelBufferGetBaseAddressOfPlane(out, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(out, 0), uvStride = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        let sy = Int(i420.strideY), su = Int(i420.strideU), sv = Int(i420.strideV)
        for r in 0..<h { memcpy(yDst + r * yStride, i420.dataY + r * sy, w) }
        let cw = Int(i420.chromaWidth), ch = Int(i420.chromaHeight)
        for r in 0..<ch {
            let u = i420.dataU + r * su, v = i420.dataV + r * sv, d = uvDst + r * uvStride
            for c in 0..<cw {
                d[2 * c] = u[c]
                d[2 * c + 1] = v[c]
            }
        }
        return out
    }

    func reset() {
        firstFrame = true
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}
