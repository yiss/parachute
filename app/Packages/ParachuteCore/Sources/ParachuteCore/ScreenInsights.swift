import Foundation
import ParachuteKit

/// Feedback for the next model turn. It may pause a run but cannot choose a replacement action.
public struct ActionFeedback {
    private var still = 0
    private var repeated = 0
    private var last: [Action] = []

    public init() {}
    public var shouldPause: Bool { still >= 6 || repeated >= 5 }

    public mutating func observe(actions: [Action], changed: Bool, observed: Bool) -> String? {
        if changed { still = 0 }
        guard !actions.isEmpty else { return nil }
        // Keep the repeated-write stop even when an unrelated animation is playing. Plain
        // navigation can legitimately repeat as the viewport or selected row changes.
        let navigation = actions.allSatisfy { action in
            switch action {
            case .scroll: return true
            case .key(let combo):
                let keys = combo.split(separator: " ")
                return !keys.isEmpty && keys.allSatisfy { ["up", "down", "left", "right"].contains($0) }
            default: return false
            }
        }
        repeated = actions == last && !(changed && navigation) ? repeated + 1 : 1
        last = actions
        if repeated >= 3 && !navigation {
            return "[action feedback] Identical actions \(repeated) times. Check the target and result before acting again."
        }
        if changed { return nil }
        still += 1
        let evidence = observed ? "No change detected" : "No comparable screen observation"
        return "[action feedback] \(evidence) after \(still) consecutive action batches. Check the current state. Do not retry an uncertain write."
    }
}

/// Observations only. The sensor supplies cell locations and values; no move generation,
/// simulation, scoring of actions, or instructions to the executor live here.
public struct NumericGrid: Sendable, Equatable {
    public let columns: Int
    public let cells: [Int?]
    public var rows: Int { cells.count / columns }

    public init?(columns: Int, cells: [Int?]) {
        guard (2...12).contains(columns), cells.count.isMultiple(of: columns),
              (2...12).contains(cells.count / columns) else { return nil }
        self.columns = columns; self.cells = cells
    }

    public var layout: String {
        var lines = ["[visible grid \(rows)x\(columns), top to bottom, left to right; . empty]"]
        for r in 0..<rows {
            lines.append(cells[(r * columns)..<((r + 1) * columns)].map { $0.map(String.init) ?? "." }.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    public func describe(previous: Self? = nil) -> String {
        func position(_ i: Int) -> String { "r\(i / columns + 1)c\(i % columns + 1)" }
        let values = cells.compactMap { $0 }
        var lines = [layout]
        if let peak = values.max() {
            let wherePeak = cells.indices.filter { cells[$0] == peak }.map(position).joined(separator: ",")
            lines.append("max \(peak) at \(wherePeak); empty \(cells.count - values.count)")
        }
        var pairs: [String] = []
        func scan(_ indices: [Int]) {
            var last: Int?
            for i in indices where cells[i] != nil {
                if let j = last, let v = cells[i], cells[j] == v {
                    pairs.append("\(v):\(position(j))-\(position(i))")
                }
                last = i
            }
        }
        for r in 0..<rows { scan((0..<columns).map { r * columns + $0 }) }
        for c in 0..<columns { scan((0..<rows).map { $0 * columns + c }) }
        lines.append("equal pairs in row/column with no intervening value: " + (pairs.isEmpty ? "none" : pairs.prefix(16).joined(separator: " ")))
        if let previous, previous.columns == columns, previous.rows == rows {
            let changed = cells.indices.filter { cells[$0] != previous.cells[$0] }
            lines.append("since previous observation: \(changed.count) cells changed; empty was \(previous.cells.filter { $0 == nil }.count); max was \(previous.cells.compactMap { $0 }.max() ?? 0)")
        }
        return lines.joined(separator: "\n")
    }
}

extension GraphView {
    /// Give the model spatial context that a flat list of IDs loses. Restrict to IDs in its
    /// actual projection. A missing OCR observation is unknown, never an inferred empty cell.
    public func screenInsights(since old: GraphView?) -> String? {
        let elements = snapshot.elements
        var notes: [String] = []
        let positioned = elements.filter { !$0.container && !$0.frame.isEmpty && $0.frame.intersects(snapshot.windowFrame) }
        let repeated = Dictionary(grouping: positioned.filter { !$0.label.isEmpty }, by: { $0.label.lowercased() })
        for e in positioned where e.focused || ["Button", "Link", "TextField", "CheckBox"].contains(Prompt.bareRole(e.role)) {
            guard notes.count < 8, e.focused || (repeated[e.label.lowercased()]?.count ?? 0) > 1 else { continue }
            let peers = positioned.filter { other in
                other.id != e.id && other.label != e.label && !other.label.isEmpty &&
                    abs(other.frame.midY - e.frame.midY) <= min(14, min(other.frame.height, e.frame.height) / 2) &&
                    (other.frame.maxX <= e.frame.minX || other.frame.minX >= e.frame.maxX)
            }
            if let peer = peers.min(by: { abs($0.frame.midX - e.frame.midX) < abs($1.frame.midX - e.frame.midX) }) {
                notes.append("\(e.id) \(e.frame.midX < peer.frame.midX ? "left" : "right") of \(peer.id) on same row")
            }
        }
        let numbers = positioned.filter { Int($0.label) != nil && $0.label.count <= 8 }
        if numbers.count >= 3, numbers.count <= 36 {
            var rows: [[UIElementInfo]] = []
            for e in numbers.sorted(by: { $0.frame.midY < $1.frame.midY }) {
                if let first = rows.last?.first, e.frame.midY - first.frame.midY <= min(16, first.frame.height * 0.5) {
                    rows[rows.count - 1].append(e)
                } else { rows.append([e]) }
            }
            if rows.count > 1 && rows.contains(where: { $0.count > 1 }) {
                let layout = rows.map { row in
                    row.sorted { $0.frame.midX < $1.frame.midX }.map { "\($0.id)=\($0.label)@\(Int($0.frame.midX - snapshot.windowFrame.minX))" }.joined(separator: " ")
                }
                notes.append("numbers by visible row, id=value@x, x from window left: " + layout.joined(separator: " / "))
            }
        }
        if let old, old.snapshot.pid == snapshot.pid, old.snapshot.windowID == snapshot.windowID,
           old.snapshot.windowTitle == snapshot.windowTitle, old.snapshot.url == snapshot.url {
            let before = Dictionary(old.snapshot.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let moved = positioned.filter { e in before[e.id].map { $0.frame != e.frame } == true }
            if !moved.isEmpty { notes.append("moved or resized: " + moved.prefix(12).map(\.id).joined(separator: " ")) }
        }
        return notes.isEmpty ? nil : "[screen relationships] " + notes.joined(separator: "; ")
    }

    /// Attach the observations to the map they describe so compaction removes them together.
    public func observation(from old: GraphView?, refresh: Bool = false) -> String {
        let map = update(from: refresh ? nil : old)
        if map != text && old?.snapshot.elements == snapshot.elements { return map }
        guard let insights = screenInsights(since: old) else { return map }
        return map + "\n" + insights
    }
}
