import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// What the engine needs from the app. Everything is async so the engine can simply `await` an
/// animation or an action in order.
@MainActor
protocol EngineHost: AnyObject {
    /// Finds something on screen from a description (d1 grounding): a v id and its frame.
    func locate(_ what: String) async -> (id: String, frame: CGRect)?
    /// A sheet or window that opened after `since` (host time), from accessibility events.
    func structuralChange(since: Double) -> String?
    func overlay(_ command: OverlayCommand) async
    func perform(_ request: ActionRequest) async -> ActionResult
    func axSnapshot() async -> AXSnapshot?
    /// Text of the focused page/document (optionally only lines matching `query`).
    func pageText(query: String?) async -> String
    func windows() -> [WindowInfo]
    /// What changed on the focused display since keyframe `after[display]`: the recorded keyframes
    /// (images of only the changed regions, or full frames after big changes), ending with the
    /// current state. A full frame when nothing was shown yet or too much changed; empty when
    /// nothing changed.
    func screenChanges(after: [DisplayID: UInt64]) async -> [CapturedFrame]
    /// A fresh full frame of a display (nil = the display with the focused window).
    func fullFrame(display: DisplayID?) async -> CapturedFrame?
    /// The newest keyframe taken after host time `time` on the focused display (nil: no change).
    func latestKeyframe(after time: Double) -> CapturedFrame?
    /// d1's reading of a keyframe, waiting up to `timeout` for it.
    func screenRead(_ keyframeID: UInt64, timeout: Double) async -> ScreenRead?
    /// The running step's postcondition, checked by d1 on the keyframes that follow.
    func setExpectation(_ text: String?) async
    /// Returns once the screen has stopped changing (or after `timeout`).
    func waitForSettle(timeout: Double) async
    func phaseChanged(_ phase: SessionPhase)
    func log(_ line: String)
}

struct CapturedFrame: Sendable {
    var jpeg: Data
    var imageSize: CGSize
    var display: DisplayID
    /// Display frame in global points.
    var displayFrame: CGRect
    var isMain: Bool
    var time: Double
    /// Vision keyframe id, when the frame came from the vision pipeline.
    var keyframeID: UInt64? = nil
    /// A whole display, or only the regions that changed since the previous keyframe.
    var full = true
    /// Where each part of the image comes from (one region for a full frame).
    var regions: [FrameRegion] = []
    /// Captured source size in pixels (`regions[].src` space); zero = same as the image.
    var srcSize: CGSize = .zero
    var reason = ""
}

struct FrameRegion: Sendable {
    var label: Character
    /// Source pixels and image pixels, top-left origin.
    var src: CGRect
    var dst: CGRect
    /// `changed`, `appeared`, `scrolled dy=…`, `live` or `full`.
    var note: String

    func sourcePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: src.minX + (p.x - dst.minX) * src.width / max(dst.width, 1),
                y: src.minY + (p.y - dst.minY) * src.height / max(dst.height, 1))
    }
}

enum SessionPhase: Sendable {
    case idle, listening, thinking, acting
}

struct EngineConfig: Sendable {
    /// Provider, model and key of the LLM.
    var llm: LLMConfig
    /// A model is chosen and the provider can be reached (a key, unless it is a custom endpoint).
    var ready: Bool
}
