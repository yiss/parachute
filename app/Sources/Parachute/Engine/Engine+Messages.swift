import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// Messages for the user: answers and questions in the HUD card, and failures explained.
extension Engine {
    /// Shows the model's answer/feedback in the compact card under the pill, and rings what it
    /// points at, if anything.
    /// Doesn't block the loop: messages are queued and stream in order.
    func say(_ text: String, at: Anchor? = nil, arrowTo: Anchor? = nil) async {
        guard !Task.isCancelled else { return }
        let prev = sayChain, revision = sessionRevision
        sayChain = Task { [weak self] in
            await prev?.value
            guard !Task.isCancelled, self?.sessionRevision == revision else { return }
            await self?.showSay(text, at: at, arrowTo: arrowTo)
        }
    }

    func showSay(_ text: String, at: Anchor?, arrowTo: Anchor?) async {
        guard let host else { return }
        let target: CGRect? = (arrowTo ?? at).flatMap { anchor in
            switch anchor {
            case let .point(p, display):
                let g = toGlobal(display, nil, p)
                return CGRect(x: g.x - 22, y: g.y - 22, width: 44, height: 44)
            case let .element(id):
                return lastAX?.elements.first(where: { $0.id == id })?.frame
            }
        }
        host.log("said: \(text.count) characters")
        nextBubble += 1
        let id = nextBubble
        await host.overlay(.bubbleBegin(id: id))
        if let target { await host.overlay(.highlight(target)) }
        var i = text.startIndex
        while i < text.endIndex {
            guard !Task.isCancelled else { return }
            let j = text.index(i, offsetBy: 4, limitedBy: text.endIndex) ?? text.endIndex
            await host.overlay(.bubbleDelta(id: id, text: String(text[i..<j])))
            i = j
            try? await Task.sleep(for: .milliseconds(12))
        }
        if !Task.isCancelled { await host.overlay(.bubbleEnd(id: id)) }
    }

    /// A short, human explanation of a model/network failure.
    static func explain(_ error: Error) -> String {
        if let e = error as? LLMError {
            switch e {
            case let .api(status, _):
                switch status {
                case 401: return "The model provider rejected the API key — check it in Settings."
                case 402: return "Your model provider’s balance is empty."
                case 429: return "The model provider is rate-limiting requests — try again in a moment."
                case 500...: return "The model provider is having trouble right now — try again."
                default: return "The model provider returned an error (\(status))."
                }
            case .http, .stream:
                return "Couldn’t reach the model provider — check your connection."
            }
        }
        if (error as? URLError) != nil { return "Couldn’t reach the model provider — check your connection." }
        return "Something went wrong talking to the model."
    }
}
