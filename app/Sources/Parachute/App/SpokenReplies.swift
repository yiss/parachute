import AVFoundation

/// Reads answers aloud on this Mac (Settings › Voice, off by default). While it speaks, the
/// microphone hears Parachute's own voice; `speaking` lets the speech filter ignore it.
@MainActor
final class SpokenReplies {
    private let synthesizer = AVSpeechSynthesizer()
    private(set) var speaking = false

    func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Defaults.bool(.speakReplies, default: false), !t.isEmpty else { return }
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: t)
        utterance.rate = 0.52
        speaking = true
        synthesizer.speak(utterance)
        Task { [weak self] in
            // Roughly how long it takes, then listen again.
            try? await Task.sleep(for: .seconds(Double(t.count) / 14 + 0.6))
            guard let self else { return }
            while self.synthesizer.isSpeaking { try? await Task.sleep(for: .milliseconds(150)) }
            self.speaking = false
        }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        speaking = false
    }
}
