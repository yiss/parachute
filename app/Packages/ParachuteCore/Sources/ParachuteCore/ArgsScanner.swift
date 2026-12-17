/// Incremental scanner for streamed tool-call arguments.
///
/// Fed with argument fragments as they arrive, it reports when the top-level JSON value is
/// complete (so the call can run before the response ends) and decodes one top-level string
/// field (e.g. `say.text`) on the fly. Works on Unicode scalars, so fragment boundaries anywhere
/// (even inside escapes) are fine.
struct ArgsScanner: Sendable {
    private enum Esc: Sendable { case none, backslash, unicode(n: Int, code: UInt32) }

    let target: String?
    private var depth = 0
    private var started = false
    private(set) var isComplete = false
    private var inString = false
    private var esc = Esc.none
    private var highSurrogate: UInt32?
    private var expectingKey = false
    private var readingKey = false
    private var key = ""
    private var valuePending = false
    private var inTarget = false
    private var targetDone = false
    /// Decoded value of the target field so far.
    private(set) var targetText = ""

    init(target: String?) {
        self.target = target
    }

    /// Feeds a fragment; returns the newly decoded part of the target field (possibly empty).
    mutating func feed(_ fragment: String) -> String {
        let before = targetText.unicodeScalars.count
        for c in fragment.unicodeScalars {
            if isComplete { break }
            if inString { stringScalar(c); continue }
            switch c {
            case "\"":
                inString = true
                if depth == 1 && expectingKey {
                    expectingKey = false
                    readingKey = true
                    key = ""
                } else if depth == 1 && valuePending {
                    valuePending = false
                    if !targetDone, let t = target, t == key { inTarget = true }
                }
            case "{", "[":
                depth += 1
                started = true
                if depth == 1 { expectingKey = c == "{" } else if depth == 2 { valuePending = false }
            case "}", "]":
                depth = max(0, depth - 1)
                if depth == 0 && started { isComplete = true }
            case ":" where depth == 1:
                expectingKey = false
                valuePending = true
            case "," where depth == 1:
                expectingKey = true
                valuePending = false
            default:
                if depth == 1 && valuePending && !c.properties.isWhitespace { valuePending = false }
            }
        }
        if targetText.unicodeScalars.count == before { return "" }
        return String(String.UnicodeScalarView(targetText.unicodeScalars.dropFirst(before)))
    }

    private mutating func stringScalar(_ c: Unicode.Scalar) {
        switch esc {
        case .none:
            switch c {
            case "\\": esc = .backslash
            case "\"":
                flushSurrogate()
                inString = false
                if readingKey { readingKey = false }
                if inTarget { inTarget = false; targetDone = true }
            default: emit(c)
            }
        case .backslash:
            esc = .none
            switch c {
            case "n": emit("\n")
            case "t": emit("\t")
            case "r": emit("\r")
            case "b": emit("\u{8}")
            case "f": emit("\u{c}")
            case "u": esc = .unicode(n: 0, code: 0)
            default: emit(c)
            }
        case .unicode(let n, let code):
            let digit = UInt32(Character(c).hexDigitValue ?? 0)
            let code = (code << 4) | digit
            if n < 3 { esc = .unicode(n: n + 1, code: code); return }
            esc = .none
            switch code {
            case 0xD800...0xDBFF:
                flushSurrogate()
                highSurrogate = code
            case 0xDC00...0xDFFF:
                if let hi = highSurrogate {
                    highSurrogate = nil
                    push(Unicode.Scalar(0x10000 + ((hi - 0xD800) << 10) + (code - 0xDC00)) ?? "\u{FFFD}")
                } else {
                    push("\u{FFFD}")
                }
            default:
                emit(Unicode.Scalar(code) ?? "\u{FFFD}")
            }
        }
    }

    private mutating func flushSurrogate() {
        if highSurrogate != nil { highSurrogate = nil; push("\u{FFFD}") }
    }

    private mutating func emit(_ c: Unicode.Scalar) {
        flushSurrogate()
        push(c)
    }

    private mutating func push(_ c: Unicode.Scalar) {
        if readingKey { key.unicodeScalars.append(c) }
        else if inTarget { targetText.unicodeScalars.append(c) }
    }
}
