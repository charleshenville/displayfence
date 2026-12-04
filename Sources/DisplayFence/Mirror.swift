import AppKit
import CoreMedia
import IOSurface
import QuartzCore
import ScreenCaptureKit

/// Streams the virtual display into a CALayer on the physical panel.
///
/// Latency path, kept as short as possible:
///  - capture at the panel's refresh rate (120 Hz on ProMotion), at exactly the
///    pixel size shown, so nothing is scaled;
///  - frames are handled on a dedicated user-interactive queue, not the main thread;
///  - the captured IOSurface is handed straight to the layer (no copy, no Metal pass)
///    in an explicit Core Animation transaction committed from that queue.
final class Mirror: NSObject, SCStreamOutput, SCStreamDelegate {
    let layer: CALayer
    var onStopped: ((Error) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "displayfence.mirror", qos: .userInteractive)
    private let lock = NSLock()
    private var _frames = 0
    private var shown: CMSampleBuffer?  // keeps the on-screen surface out of the reuse pool
    private var tagged = Set<IOSurfaceID>()
    private let colorSpaceInfo: CFPropertyList? =
        CGColorSpace(name: CGColorSpace.displayP3)?.copyPropertyList()

    init(layer: CALayer) {
        self.layer = layer
    }

    var framesReceived: Int {
        lock.lock(); defer { lock.unlock() }
        return _frames
    }

    private func resetFrameCount() {
        lock.lock(); _frames = 0; lock.unlock()
    }

    func start(displayID: CGDirectDisplayID, pixelSize: CGSize, fps: Double) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw DFError("Screen capture can't see the virtual display.")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = Int(pixelSize.width)
        cfg.height = Int(pixelSize.height)
        cfg.scalesToFit = false
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 60).rounded()))
        cfg.queueDepth = 4
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.displayP3
        cfg.showsCursor = true
        cfg.capturesAudio = false
        cfg.captureResolution = .best
        cfg.shouldBeOpaque = true

        resetFrameCount()
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let infos = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = infos.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        let sid = IOSurfaceGetID(surface)
        if !tagged.contains(sid), let info = colorSpaceInfo {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, info)
            tagged.insert(sid)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit()
        shown = sampleBuffer

        lock.lock(); _frames += 1; lock.unlock()
        if debugLatency, let t = infos.first?[.displayTime] as? UInt64 { recordLatency(since: t) }
    }

    // MARK: Debug latency (DISPLAYFENCE_DEBUG=1)

    private let debugLatency = ProcessInfo.processInfo.environment["DISPLAYFENCE_DEBUG"] == "1"
    private var latencies: [Double] = []
    private lazy var ticksToMs: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000
    }()

    /// Time from the virtual display's frame being composited to it being handed to our layer.
    private func recordLatency(since displayTime: UInt64) {
        let now = mach_absolute_time()
        guard now > displayTime else { return }
        latencies.append(Double(now - displayTime) * ticksToMs)
        if latencies.count >= 120 {
            let sorted = latencies.sorted()
            let avg = sorted.reduce(0, +) / Double(sorted.count)
            log(String(format: "capture→layer latency over %d frames: avg %.2f ms, p95 %.2f ms, max %.2f ms",
                       sorted.count, avg, sorted[sorted.count * 95 / 100], sorted.last!))
            latencies.removeAll()
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            self.onStopped?(error)
        }
    }
}
