import Foundation

/// Minimal Server-Sent Events decoder (only `data:` fields matter for chat completions).
struct SSEDecoder: Sendable {
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var hasData = false

    /// Feeds one byte; returns a completed event payload, if any.
    mutating func push(_ byte: UInt8) -> String? {
        guard byte == UInt8(ascii: "\n") else { line.append(byte); return nil }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        return processLine()
    }

    /// Feeds a buffer; returns every event completed by it.
    mutating func push<S: Sequence>(_ bytes: S) -> [String] where S.Element == UInt8 {
        var out: [String] = []
        for b in bytes { if let e = push(b) { out.append(e) } }
        return out
    }

    /// Flushes an event that was not terminated by a blank line.
    mutating func finish() -> String? {
        if !line.isEmpty {
            if let e = processLine() { line.removeAll(); return e }
            line.removeAll()
        }
        guard hasData else { return nil }
        hasData = false
        defer { data.removeAll() }
        return String(decoding: data, as: UTF8.self)
    }

    private mutating func processLine() -> String? {
        if line.isEmpty {
            guard hasData else { return nil }
            hasData = false
            defer { data.removeAll(keepingCapacity: true) }
            return String(decoding: data, as: UTF8.self)
        }
        if line[0] == UInt8(ascii: ":") { return nil }
        let field: ArraySlice<UInt8>
        var value: ArraySlice<UInt8>
        if let i = line.firstIndex(of: UInt8(ascii: ":")) {
            field = line[..<i]
            value = line[(i + 1)...]
            if value.first == UInt8(ascii: " ") { value = value.dropFirst() }
        } else {
            field = line[...]
            value = []
        }
        if field.elementsEqual("data".utf8) {
            if hasData { data.append(UInt8(ascii: "\n")) }
            data.append(contentsOf: value)
            hasData = true
        }
        return nil
    }
}
