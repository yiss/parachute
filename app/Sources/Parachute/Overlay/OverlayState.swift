import AppKit
import Observation
import ParachuteKit
import SwiftUI

/// Everything the HUD and the overlays draw. Positions are in **global points** (top-left origin of
/// the main display, y down: the same space as CGEvent and accessibility).
@MainActor
@Observable
final class OverlayState {
    /// What the HUD shows.
    enum Mode: Equatable {
        case hidden
        /// Mic on, live waveform, your words in the card.
        case listening
        /// The agent is working: the card shows the current action.
        case working
    }

    var mode: Mode = .hidden
    /// Live speech transcript (partials, then the final).
    var transcript = ""
    var micActive = false
    /// Recent input levels (0…1), newest last, for the waveform.
    var levels: [Float] = Array(repeating: 0, count: 15)
    /// What the agent is doing right now ("Clicking “Play”"). Kept until the next action replaces it.
    var stepLabel = ""
    /// The model's short answer or question (not a chat).
    var answer = ""
    private var answerID = 0
    /// Something needs attention (a permission is missing, the model is unreachable…).
    var notice: String?
    /// A ring around a target, flashed while pointing at it.
    var highlight: CGRect?

    /// Whether the voice level is above the noise floor.
    var speaking = false
    /// The glow behind the HUD while the agent works.
    enum Glow: String { case none, halo }
    var glow: Glow = Defaults.bool(.hudGlowEnabled, default: true) ? .halo : .none
    /// Parachute's own Liquid Glass is drawing the HUD (the backdrop capture runs); otherwise the
    /// system glass with a dark fade stands in.
    var liquidGlass = false
    /// Frames of the pill and the card in the HUD window (top-left points), for the glass.
    var glassPill: CGRect = .zero
    var glassCard: CGRect = .zero
    var glassMaterial: LiquidGlassView.Material = Defaults.string(.hudGlass).flatMap(LiquidGlassView.Material.init) ?? .fade
    /// Bright content behind the HUD: glyphs turn dark, as on the system glass.
    var glyphDark = false
    /// Colours of the glow (see `GlowPalette`).
    var glowPalette: String = Defaults.string(.hudGlowPalette) ?? "original"
    private var levelTick = 0

    /// ~31 Hz from the mic. The bars update at ~15 Hz and not at all in silence.
    func pushLevel(_ level: Float) {
        let v = min(1, max(0, level))
        levelTick &+= 1
        let quiet = v < 0.04 && levels.allSatisfy { $0 < 0.04 }
        if speaking != (v >= 0.08) { speaking = v >= 0.08 }
        guard !quiet, levelTick % 2 == 0 else { return }
        var next = levels
        next.removeFirst()
        next.append(v)
        levels = next
    }

    func resetSession() {
        transcript = ""
        stepLabel = ""
        answer = ""
        notice = nil
        highlight = nil
        levels = Array(repeating: 0, count: levels.count)
    }

    /// Shows an answer that fades away on its own after about 5 s plus reading time.
    func setAnswer(_ text: String) {
        answer = text
        answerID += 1
        let id = answerID
        let seconds = 5 + Double(text.count) * 0.045
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.answerID == id else { return }
            withAnimation(.easeOut(duration: 0.35)) { self.answer = "" }
        }
    }
}
