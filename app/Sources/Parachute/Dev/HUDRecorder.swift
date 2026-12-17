import AppKit
import AVFoundation
import ScreenCaptureKit

/// Dev only (PARACHUTE_DEV): records the HUD playing a scripted session as a real-time 60 fps
/// video (ScreenCaptureKit recording), to review animations as they really look.
@MainActor
enum HUDRecorder {
    private final class Finish: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
        let done = AsyncStream<Void>.makeStream()
        func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { done.continuation.yield(); done.continuation.finish() }
        func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
            AppLog.write("hud video: failed: \(error.localizedDescription)")
            done.continuation.finish()
        }
    }

    static func record(to url: URL, rect: CGRect, overlay: OverlayState, controller: OverlayController) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(center) }) else { return }
            let bounds = CGDisplayBounds(display.displayID)
            let config = SCStreamConfiguration()
            config.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            config.width = Int(rect.width * 2)
            config.height = Int(rect.height * 2)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.showsCursor = false
            config.capturesAudio = false
            config.colorSpaceName = CGColorSpace.sRGB
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
            let outConfig = SCRecordingOutputConfiguration()
            try? FileManager.default.removeItem(at: url)
            outConfig.outputURL = url
            outConfig.outputFileType = .mp4
            outConfig.videoCodecType = .h264
            let finish = Finish()
            let recording = SCRecordingOutput(configuration: outConfig, delegate: finish)
            try stream.addRecordingOutput(recording)
            try await stream.startCapture()
            await play(overlay)
            try await stream.stopCapture()
            for await _ in finish.done.stream { break }
            AppLog.write("hud video: saved \(url.path)")
        } catch {
            AppLog.write("hud video: \(error.localizedDescription)")
        }
    }

    /// ~9 s: the user speaks a request, Parachute works through it, then answers.
    private static func play(_ o: OverlayState) async {
        let request = "Open YouTube and play the Olivia Dean Tiny Desk concert, then skip to one twenty"
        o.mode = .listening
        o.micActive = true
        o.transcript = ""
        try? await Task.sleep(for: .milliseconds(500))
        // Speaking: words arrive while the level moves like a voice.
        let words = request.split(separator: " ")
        var t = 0.0
        for (i, w) in words.enumerated() {
            o.transcript += (i == 0 ? "" : " ") + w
            for _ in 0..<4 {
                t += 0.033
                let v = Float(0.35 + 0.5 * abs(sin(t * 9)) * (0.6 + 0.4 * sin(t * 2.3)))
                o.pushLevel(v)
                o.pushLevel(v)
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        for _ in 0..<12 { o.pushLevel(0.02); o.pushLevel(0.02); try? await Task.sleep(for: .milliseconds(33)) }
        // Working.
        o.transcript = ""
        o.mode = .working
        for step in ["Going to youtube.com", "Typing in “Search”", "Clicking “Olivia Dean: Tiny Desk Concert”", "Setting “Seek slider” to 1:20"] {
            o.stepLabel = step
            try? await Task.sleep(for: .milliseconds(1100))
        }
        // Answer.
        o.stepLabel = ""
        o.mode = .listening
        o.answer = "Playing Olivia Dean’s Tiny Desk concert from 1:20."
        try? await Task.sleep(for: .milliseconds(2000))
        o.answer = ""
        try? await Task.sleep(for: .milliseconds(600))
    }
}
