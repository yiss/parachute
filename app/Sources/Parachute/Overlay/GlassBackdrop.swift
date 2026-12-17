import AppKit
import CoreMedia
import ScreenCaptureKit

/// What is on screen behind the HUD, for the Liquid Glass to bend: a ScreenCaptureKit stream of
/// exactly the HUD window's rectangle, without Parachute's own windows, at up to 30 fps. It runs
/// only while the HUD is shown and follows the HUD when it moves.
final class GlassBackdrop: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Every new picture, on the capture queue (set before the first capture).
    var onFrame: (@Sendable (CVPixelBuffer) -> Void)?

    private let queue = DispatchQueue(label: "app.parachute.glass-backdrop", qos: .userInteractive)
    private var stream: SCStream?
    private var displayID: CGDirectDisplayID = 0
    private var rect: CGRect = .zero
    private var starting = false
    /// Fingerprint of the last picture handed on (capture queue only).
    private var lastPrint: UInt64 = 0

    static var available: Bool { CGPreflightScreenCaptureAccess() }

    /// Starts (or retargets) the capture of `rect`, in global points (top-left origin).
    @MainActor func capture(_ rect: CGRect) {
        guard Self.available, !starting else { return }
        let target = ScreenGeometry.display(containing: rect)
        if stream != nil, target == displayID {
            guard rect != self.rect else { return }
            self.rect = rect
            let config = Self.configuration(rect: rect, display: target)
            stream?.updateConfiguration(config) { _ in }
            return
        }
        starting = true
        let old = stream
        stream = nil
        Task {
            try? await old?.stopCapture()
            await self.start(rect: rect, display: target)
            await MainActor.run { self.starting = false }
        }
    }

    @MainActor func stop() {
        let old = stream
        stream = nil
        displayID = 0
        Task { try? await old?.stopCapture() }
    }

    private func start(rect: CGRect, display target: CGDirectDisplayID) async {
        // A new stream's first picture always counts, even if it matches the last one before.
        queue.async { self.lastPrint = 0 }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == target }) else { return }
            let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let s = SCStream(filter: filter, configuration: Self.configuration(rect: rect, display: target), delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            await MainActor.run {
                self.stream = s
                self.displayID = target
                self.rect = rect
            }
        } catch {
            AppLog.write("glass: backdrop unavailable: \(error.localizedDescription)")
        }
    }

    private static func configuration(rect: CGRect, display: CGDirectDisplayID) -> SCStreamConfiguration {
        let bounds = CGDisplayBounds(display)
        let scale = CGFloat(CGDisplayPixelsWide(display)) / max(bounds.width, 1)
        let modeScale = (CGDisplayCopyDisplayMode(display).map { CGFloat($0.pixelWidth) / CGFloat($0.width) }) ?? scale
        let s = max(scale, modeScale, 1)
        let c = SCStreamConfiguration()
        c.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        c.width = Int((rect.width * s).rounded())
        c.height = Int((rect.height * s).rounded())
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        // 30 fps: the glass blurs what's behind it, so 60 looked the same and cost twice the copies,
        // mipmaps and redraws whenever something behind the HUD moved.
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.queueDepth = 4
        c.showsCursor = false
        return c
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let pb = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
        else { return }
        // The HUD redrawing marks its whole rectangle dirty even though it is excluded from the
        // picture: without this check every redraw brought a new frame, which caused a redraw — a
        // loop at the full frame rate while nothing behind the HUD moved.
        let print = Self.fingerprint(pb)
        guard print != lastPrint else { return }
        lastPrint = print
        onFrame?(pb)
    }

    /// A hash of every 8th pixel of every 8th row: ~9k samples at 960×600, a few microseconds. Finer
    /// changes don't show through the blurred glass anyway.
    private static func fingerprint(_ pb: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        var hash: UInt64 = 0xcbf29ce484222325
        for y in stride(from: 0, to: h, by: 8) {
            let line = base.advanced(by: y * row).assumingMemoryBound(to: UInt32.self)
            for x in stride(from: 0, to: w, by: 8) {
                hash = (hash ^ UInt64(line[x])) &* 0x100000001b3
            }
        }
        return hash
    }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
        AppLog.write("glass: backdrop stopped: \(error.localizedDescription)")
        let id = ObjectIdentifier(stream)
        DispatchQueue.main.async { MainActor.assumeIsolated { if self.stream.map(ObjectIdentifier.init) == id { self.stream = nil; self.displayID = 0 } } }
    }
}
