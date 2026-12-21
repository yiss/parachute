import AppKit
import CoreMedia
import CoreImage
import CoreVideo
import ImageIO
import ParachuteKit
import ScreenCaptureKit

/// Captures every display with ScreenCaptureKit (NV12 at logical resolution, cursor and Parachute's
/// own windows excluded) and hands each frame to `onFrame` on the capture queue.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Called on the capture queue for every complete frame: pixel buffer (NV12, IOSurface-backed),
    /// display, presentation time (host seconds), dirty rects (pixels), display frame (global points).
    nonisolated(unsafe) var onFrame: ((CVPixelBuffer, DisplayID, Double, [CGRect], CGRect) -> Void)?
    private let queue = DispatchQueue(label: "app.parachute.capture", qos: .userInteractive)
    private struct StreamInfo { let stream: SCStream; let display: CGDirectDisplayID; let size: CGSize; let frame: CGRect }
    private var streams: [ObjectIdentifier: StreamInfo] = [:]
    private let lock = NSLock()
    private(set) var running = false
    /// Latest complete frame per display (retained so keyframes can be encoded on demand).
    private var latest: [DisplayID: (buffer: CVPixelBuffer, time: Double)] = [:]
    /// Host time of the last complete frame on any display. SCK only delivers complete frames when
    /// something changed (the cursor is excluded), so "no frame for a while" means settled.
    private var lastChange = HostClock.now()
    private static let ciContext = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: false])
    var onError: (@Sendable (Error) -> Void)?

    private var active = false
    private var burstUntil = 0.0
    private var fps: Int32 = 0

    /// Frame rate while a session is active vs idle.
    func setActive(_ active: Bool) {
        lock.lock(); self.active = active; lock.unlock()
        applyRate()
    }

    /// 30 fps for a moment after an action: its effect, and the moment the UI settles, are seen
    /// ~100–200 ms sooner. A still screen costs nothing at any rate (SCK sends only changes), so
    /// only the burst pays for the extra frames.
    func burst(seconds: Double = 1.5) {
        lock.lock(); guard active else { lock.unlock(); return }
        burstUntil = HostClock.now() + seconds
        lock.unlock()
        applyRate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in self?.applyRate() }
    }

    private func applyRate() {
        lock.lock()
        // 10 fps in a session (settling = ≥ 120 ms of quiet), 30 during a burst, 2 when idle.
        let want: Int32 = !active ? 2 : (HostClock.now() < burstUntil ? 30 : 10)
        guard want != fps else { lock.unlock(); return }
        fps = want
        let current = Array(streams.values)
        lock.unlock()
        for info in current {
            let config = SCStreamConfiguration()
            Self.apply(config: config, size: info.size)
            config.minimumFrameInterval = CMTime(value: 1, timescale: want)
            info.stream.updateConfiguration(config) { _ in }
        }
    }

    func start(windowID: CGWindowID? = nil, windowDisplay: CGDirectDisplayID? = nil) async throws {
        guard !running else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: windowID == nil)
        let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        do {
            // A scoped capture is restricted to one window and never falls back to the desktop.
            let window = content.windows.first { $0.windowID == windowID }
            if windowID != nil && window == nil { throw CocoaError(.fileNoSuchFile) }
            for display in content.displays {
                if window != nil, display.displayID != (windowDisplay ?? CGMainDisplayID()) { continue }
                let filter = window.map { SCContentFilter(desktopIndependentWindow: $0) } ?? SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
                let config = SCStreamConfiguration()
                let size = window?.frame.size ?? CGSize(width: display.width, height: display.height)
                Self.apply(config: config, size: size)
                if window != nil { config.ignoreShadowsSingleWindow = true }
                config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                // The first complete frame may arrive before startCapture returns, and can be the
                // only frame on a still display. Publish its geometry before starting the stream.
                let info = StreamInfo(stream: stream, display: display.displayID, size: size, frame: window?.frame ?? CGDisplayBounds(display.displayID))
                lock.withLock { streams[ObjectIdentifier(stream)] = info }
                try await stream.startCapture()
            }
            guard !lock.withLock({ streams.isEmpty }) else { throw CocoaError(.fileNoSuchFile) }
            lock.withLock { running = true }
        } catch {
            await stop()
            throw error
        }
    }

    func stop() async {
        let current = lock.withLock {
            let all = streams.values.map(\.stream)
            streams = [:]
            latest = [:]
            fps = 0; burstUntil = 0; active = false
            running = false
            return all
        }
        for s in current { try? await s.stopCapture() }
    }

    private static func apply(config: SCStreamConfiguration, size: CGSize) {
        config.width = Int(size.width)   // logical points: enough for models, cheap to analyse
        config.height = Int(size.height)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false
        config.queueDepth = 6
        config.capturesAudio = false
        config.colorSpaceName = CGColorSpace.sRGB
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let statusRaw = info[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        lock.lock(); let meta = streams[ObjectIdentifier(stream)]; lock.unlock()
        guard let meta else { return }
        let dirty: [CGRect] = ((info[.dirtyRects] as? [NSDictionary]) ?? []).compactMap { CGRect(dictionaryRepresentation: $0) }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let now = HostClock.now()
        lock.withLock {
            // A single stream can deliver complete frames with no damage indefinitely.
            if !dirty.isEmpty || latest[meta.display] == nil { lastChange = now }
            latest[meta.display] = (pixelBuffer, now)
        }
        onFrame?(pixelBuffer, meta.display, CMTimeGetSeconds(pts), dirty, meta.frame)
    }

    /// Captures a region of the screen (global points) with every window in it, Parachute's own
    /// included, as a PNG. For dev captures of the HUD.
    static func captureRegion(_ rect: CGRect, to url: URL) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(center) }) else { return }
            let bounds = CGDisplayBounds(display.displayID)
            let config = SCStreamConfiguration()
            config.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            let scale = CGFloat(display.width) > 0 ? CGFloat(CGDisplayPixelsWide(display.displayID)) / bounds.width : 2
            config.width = Int(rect.width * max(scale, 2))
            config.height = Int(rect.height * max(scale, 2))
            config.showsCursor = false
            config.colorSpaceName = CGColorSpace.sRGB
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        } catch {
            AppLog.write("capture: region failed: \(error.localizedDescription)")
        }
    }

    var secondsSinceChange: Double {
        HostClock.now() - lock.withLock { lastChange }
    }

    /// Encodes the latest frame of a display as a JPEG (GPU-backed Core Image), longest side ≤ maxSide.
    func keyframe(display: DisplayID, maxSide: CGFloat = 1280, quality: CGFloat = 0.72) -> (Data, CGSize, CGRect, Double)? {
        let (entry, frame) = lock.withLock { (latest[display], streams.values.first(where: { $0.display == display })?.frame) }
        guard let entry, let frame else { return nil }
        let image = CIImage(cvPixelBuffer: entry.buffer)
        let extent = image.extent
        let scale = min(1, maxSide / max(extent.width, extent.height))
        let scaled = scale < 1 ? image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1]) : image
        guard let jpeg = Self.ciContext.jpegRepresentation(
            of: scaled, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        else { return nil }
        let size = CGSize(width: (extent.width * scale).rounded(), height: (extent.height * scale).rounded())
        return (jpeg, size, frame, entry.time)
    }

    /// The latest frame of a display as a bitmap (for text recognition), with the display frame
    /// (global points) and the frame's host time.
    func image(display: DisplayID) -> (CGImage, CGRect, Double)? {
        let (entry, frame) = lock.withLock { (latest[display], streams.values.first(where: { $0.display == display })?.frame) }
        guard let entry, let frame else { return nil }
        let image = CIImage(cvPixelBuffer: entry.buffer)
        guard let cg = Self.ciContext.createCGImage(image, from: image.extent) else { return nil }
        return (cg, frame, entry.time)
    }

    static func image(from buffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer)
        return ciContext.createCGImage(image, from: image.extent)
    }


    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { running = false }
        onError?(error)
    }
}
