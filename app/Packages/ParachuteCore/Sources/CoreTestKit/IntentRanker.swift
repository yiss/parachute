import Foundation

/// Offline comparison only. Trains a small softmax model on local media-control phrases.
public struct IntentRanker: Sendable {
    public struct Prediction: Sendable {
        public let name: String
        public let score: Double
        public let margin: Double
    }

    public static let shared = IntentRanker()
    private static let classes = ["pause", "play", "mute", "unmute", "defer"]
    private static let examples = [
        ["pause", "pause playback", "pause this song", "pause the video", "put the music on pause", "pause the stream", "pause the current track", "pause the movie"],
        ["play", "play the video", "resume playback", "resume the stream", "resume the movie", "continue playing", "start playing music", "play the song", "resume this track"],
        ["mute", "mute playback", "mute the video", "mute the sound", "silence the audio", "turn sound off", "turn the audio off", "silence the player"],
        ["unmute", "unmute the audio", "unmute playback", "bring sound back", "turn the sound on", "turn audio on", "restore sound", "restore the audio"],
        ["show me the player", "what is playing", "search music", "turn it up", "turn it down", "sound", "play another song", "open audio settings", "find a video", "next track", "share this video", "what is this song", "how do I mute", "pause and play", "play a new video", "mute the microphone", "record audio"]
    ]
    private let weights: [String: [Double]]

    private static func features(_ text: String) -> [String] {
        let filler: Set<String> = ["please", "could", "would", "you", "the", "this", "can", "now", "my", "it"]
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !filler.contains($0) }
        return ["*"] + words + zip(words, words.dropFirst()).map { $0 + " " + $1 }
    }

    private static func scores(_ features: [String], _ weights: [String: [Double]]) -> [Double] {
        var s = Array(repeating: 0.0, count: classes.count)
        for f in features {
            if let w = weights[f] { for i in s.indices { s[i] += w[i] } }
        }
        let maxScore = s.max() ?? 0
        let p = s.map { exp($0 - maxScore) }
        let total = p.reduce(0, +)
        return p.map { $0 / total }
    }

    public init() {
        var model: [String: [Double]] = [:]
        let samples = Self.examples.enumerated().flatMap { i, phrases in phrases.map { (i, Self.features($0)) } }
        for epoch in 0..<48 {
            let rate = 0.22 / (1 + Double(epoch) * 0.04)
            for (label, x) in samples {
                let p = Self.scores(x, model)
                for word in x {
                    var w = model[word] ?? Array(repeating: 0.0, count: p.count)
                    for i in p.indices { w[i] += rate * ((i == label ? 1 : 0) - p[i] - 0.002 * w[i]) }
                    model[word] = w
                }
            }
        }
        weights = model
    }

    public func predict(_ text: String) -> Prediction? {
        guard text.count <= 96, !text.contains("?"), !text.contains(",") else { return nil }
        let x = Self.features(text)
        let words = x.dropFirst().filter { !$0.contains(" ") }
        let excluded: Set<String> = ["not", "no", "stop", "wait", "cancel", "and", "then", "don", "instead", "show", "how", "where", "what", "another", "new", "microphone"]
        guard !words.isEmpty, words.count <= 5, words.allSatisfy({ weights[$0] != nil && !excluded.contains($0) }) else { return nil }
        let p = Self.scores(x, weights)
        let order = p.indices.sorted { p[$0] > p[$1] }
        let best = order[0], score = p[best], margin = score - p[order[1]]
        guard Self.classes[best] != "defer", score >= 0.80, margin >= 0.55 else { return nil }
        return Prediction(name: Self.classes[best], score: score, margin: margin)
    }
}
