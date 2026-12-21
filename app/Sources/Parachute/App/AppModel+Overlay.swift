import ParachuteKit
import SwiftUI

/// The HUD's state as the agent works: the current action, answers, and rings around targets.
extension AppModel {
    func phaseChanged(_ p: SessionPhase) {
        phase = p
        let working = p == .thinking || p == .acting
        if let perceiver { Task { await perceiver.setWorking(working) } }
        override.armed = p == .acting || p == .thinking
        switch p {
        case .idle, .listening:
            overlay.stepLabel = ""
            if overlay.mode == .working { withAnimation { overlay.mode = .listening } }
        case .thinking:
            // The card keeps the last action until the next one replaces it: clearing it here
            // made the card collapse into the pill and grow back on every turn.
            if overlay.mode != .hidden { withAnimation { overlay.mode = .working } }
        case .acting:
            if overlay.mode != .hidden { overlay.mode = .working }
        }
    }

    func overlay(_ command: OverlayCommand) async {
        switch command {
        case .bubbleBegin:
            withAnimation(.spring(duration: 0.35)) { overlay.answer = " " }
            overlay.answer = ""
        case let .bubbleDelta(_, text):
            overlay.answer += text
        case .bubbleEnd:
            overlay.setAnswer(overlay.answer)
            replies.speak(overlay.answer)
        case let .arrow(_, to):
            flashHighlight(CGRect(x: to.x - 22, y: to.y - 22, width: 44, height: 44))
        case let .highlight(rect):
            flashHighlight(rect)
        case .clear:
            withAnimation(.easeOut(duration: 0.25)) {
                overlay.answer = ""
                overlay.stepLabel = ""
                overlay.highlight = nil
            }
        case let .step(_, label, state):
            if state == .running { overlay.stepLabel = label }
        }
    }

    private func flashHighlight(_ rect: CGRect) {
        overlay.highlight = rect
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            if self?.overlay.highlight == rect { self?.overlay.highlight = nil }
        }
    }
}
