import CoreGraphics
import Foundation

/// A named question for d1-2B. One request answers any number of them in one forward pass.
///
/// Every type works on the mlx sidecar. `llama serve` answers `noul`, `choice` (single) and `score`
/// only: it rejects the typed questions with HTTP 400 and silently ignores `multiple`.
public enum D1Question: Sendable, Hashable {
    /// Yes/no with a calibrated P(yes).
    case noul(String)
    /// Pick one option (`multiple: false`) or every option that applies. `criteria`: name → description.
    case choice(String, criteria: [String: String], multiple: Bool = false)
    /// An ordered scale, lowest level first.
    case score(String, levels: [String])
    /// Where one thing is in the (single) picture.
    case box(String)
    /// Every instance, up to `max` (1...16, default 16), in the (single) picture.
    case boxes(String, max: Int? = nil)
    /// A span of text read from the state.
    case text(String)
    /// A number read from the state, with an optional unit.
    case number(String, unit: String? = nil)
    /// A date read from the state (ISO 8601 answer).
    case date(String)
    /// An estimate between `range` bounds, `step` apart: the median and the (p10, p90) interval.
    case estimate(String, range: ClosedRange<Double>, step: Double? = nil, unit: String? = nil)

    public var instructions: String {
        switch self {
        case .noul(let s), .choice(let s, _, _), .score(let s, _), .box(let s), .boxes(let s, _),
             .text(let s), .number(let s, _), .date(let s), .estimate(let s, _, _, _):
            s
        }
    }

    /// Whether `llama serve` can answer it.
    public var llamaCompatible: Bool {
        switch self {
        case .noul, .score: true
        case .choice(_, _, let multiple): !multiple
        default: false
        }
    }
}

extension D1Question: Encodable {
    private enum Keys: String, CodingKey {
        case type, instructions, criteria, multiple, max, unit, range, step
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(instructions, forKey: .instructions)
        switch self {
        case .noul:
            try c.encode("noul", forKey: .type)
        case .choice(_, let criteria, let multiple):
            try c.encode("choice", forKey: .type)
            try c.encode(criteria, forKey: .criteria)
            if multiple { try c.encode(true, forKey: .multiple) }
        case .score(_, let levels):
            try c.encode("score", forKey: .type)
            try c.encode(levels, forKey: .criteria)
        case .box:
            try c.encode("box", forKey: .type)
        case .boxes(_, let max):
            try c.encode("boxes", forKey: .type)
            try c.encodeIfPresent(max, forKey: .max)
        case .text:
            try c.encode("text", forKey: .type)
        case .number(_, let unit):
            try c.encode("number", forKey: .type)
            try c.encodeIfPresent(unit, forKey: .unit)
        case .date:
            try c.encode("date", forKey: .type)
        case .estimate(_, let range, let step, let unit):
            try c.encode("number", forKey: .type)
            try c.encode([range.lowerBound, range.upperBound], forKey: .range)
            try c.encodeIfPresent(step, forKey: .step)
            try c.encodeIfPresent(unit, forKey: .unit)
        }
    }
}

/// A box in **unit coordinates** of the picture it was asked about: origin top-left, 0...1 on both
/// axes. Use `rect(in:)` to get pixels or points.
public struct D1Box: Sendable, Hashable {
    public var rect: CGRect
    /// P(the thing is there). The server drops boxes under 0.5.
    public var found: Double
    /// How sure the model is of the edges.
    public var confidence: Double

    public init(rect: CGRect, found: Double, confidence: Double) {
        self.rect = rect
        self.found = found
        self.confidence = confidence
    }

    /// The box scaled to an image or display of `size`, same origin convention (top-left).
    public func rect(in size: CGSize) -> CGRect {
        CGRect(x: rect.minX * size.width, y: rect.minY * size.height,
               width: rect.width * size.width, height: rect.height * size.height)
    }

    public var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
}

/// One question's answer, normalized across the mlx and llama.cpp backends.
public enum D1Answer: Sendable, Hashable {
    /// P(yes).
    case noul(Double)
    /// The most likely option, its probability, and every option's probability.
    case choice(String, confidence: Double, probabilities: [String: Double])
    /// `multiple: true`: the options with P(yes) ≥ 0.5, and each option's own P(yes).
    case choices([String], probabilities: [String: Double])
    /// `score` is the level index (as the server reads it out), `probabilities` per level, lowest first.
    case score(Double, confidence: Double, probabilities: [Double], levels: [String])
    /// `nil` when not found (`found` < 0.5).
    case box(D1Box?, found: Double)
    /// Instances ordered by left edge, then top. `atLeast`: the picture may hold more than `count`.
    case boxes([D1Box], count: Int, atLeast: Bool)
    case text(String?, found: Double)
    /// A read number (`found` set) or an estimate (`interval` = p10...p90 set).
    case number(Double?, unit: String?, text: String?, found: Double?, interval: ClosedRange<Double>?)
    /// ISO 8601 date, as read.
    case date(String?, text: String?, found: Double)
    /// A type this client does not know yet.
    case unknown(type: String)

    /// P(yes) of a `noul`.
    public var probability: Double? {
        if case .noul(let p) = self { p } else { nil }
    }

    /// The picked option of a single `choice`.
    public var choice: String? {
        if case .choice(let c, _, _) = self { c } else { nil }
    }

    /// The box of a found `box` answer.
    public var box: D1Box? {
        if case .box(let b, _) = self { b } else { nil }
    }
}

extension Dictionary where Key == String, Value == D1Answer {
    /// P(yes) of the `noul` answer named `name`.
    public func probability(_ name: String) -> Double? { self[name]?.probability }

    /// Whether the `noul` answer named `name` is yes at `threshold`.
    public func yes(_ name: String, threshold: Double = 0.5) -> Bool {
        (self[name]?.probability ?? 0) >= threshold
    }
}

public struct D1Response: Sendable, Hashable {
    public var answers: [String: D1Answer]
    public var model: String?
    public var inputTokens: Int?
    /// Server-side time (mlx sidecar only).
    public var serverMilliseconds: Double?
}

public enum D1Error: Error, Sendable, Hashable, CustomStringConvertible {
    /// The server refused or failed the request (`code` is the HTTP status).
    case server(code: Int, type: String, message: String)
    /// The response was not the expected JSON.
    case badResponse(String)

    public var description: String {
        switch self {
        case .server(let code, let type, let message): "d1 server \(code) \(type): \(message)"
        case .badResponse(let why): "d1 bad response: \(why)"
        }
    }
}
