import CoreGraphics
import Foundation
import ParachuteKit

/// Elements seen on screen rather than in the accessibility tree: text read by Vision where the
/// tree has gaps, and things found with `locate`. They get `v` ids, stable while the same text stays
/// in the same place, and are merged into the UI graph inside the container that holds them.
@MainActor
final class VisualNodes {
    struct Node: Sendable, Equatable {
        var id: String
        var label: String
        /// "Text", "Button" (short text on a button-like box) or "Located".
        var role: String
        /// Global points.
        var frame: CGRect
        /// Host time it was read.
        var time: Double
    }

    private(set) var nodes: [String: Node] = [:]
    /// Stable key (role, text, rounded position) → id.
    private var keys: [String: String] = [:]
    private var next = 1
    /// When the text nodes were read.
    private(set) var textTime: Double = 0

    func frame(_ id: String) -> CGRect? { nodes[id]?.frame }
    /// Read as text (expires with the screen), rather than found with `locate`.
    func isText(_ id: String) -> Bool { nodes[id].map { $0.role != "Located" } ?? false }

    func reset() {
        nodes = [:]
        keys = [:]
        next = 1
        textTime = 0
    }

    /// A node found with `locate`.
    func located(_ what: String, frame: CGRect) -> Node {
        let node = Node(id: id(for: "L|\(what.lowercased())|\(Int(frame.midX / 24))|\(Int(frame.midY / 24))"), label: what, role: "Located",
                        frame: frame, time: HostClock.now())
        nodes[node.id] = node
        return node
    }

    /// Replaces the text nodes (located ones stay).
    func replaceText(_ text: [(label: String, button: Bool, frame: CGRect)], time: Double) {
        nodes = nodes.filter { $0.value.role == "Located" }
        for t in text {
            let role = t.button ? "Button" : "Text"
            let key = "\(role)|\(t.label.lowercased())|\(Int(t.frame.midX / 16))|\(Int(t.frame.midY / 16))"
            let node = Node(id: id(for: key), label: t.label, role: role, frame: t.frame, time: time)
            nodes[node.id] = node
        }
        textTime = time
    }

    private func id(for key: String) -> String {
        if let id = keys[key] { return id }
        let id = "v\(next)"
        next += 1
        keys[key] = id
        return id
    }

    /// Column by column (a sidebar, then the content), top to bottom within each: sorting the whole
    /// window by rows interleaved the columns. Columns come from the horizontal extents of the
    /// narrower lines; wide lines (headers, banners) don't join columns, they fall into the one their
    /// left edge is in.
    static func readingOrder(_ nodes: [Node]) -> [Node] {
        guard nodes.count > 1 else { return nodes }
        let left = nodes.map(\.frame.minX).min()!, right = nodes.map(\.frame.maxX).max()!
        let wide = (right - left) * 0.45
        var columns: [(lo: CGFloat, hi: CGFloat)] = []
        for f in nodes.map(\.frame).filter({ $0.width < wide }).sorted(by: { $0.minX < $1.minX }) {
            if let last = columns.last, f.minX <= last.hi + 8 {
                columns[columns.count - 1].hi = max(last.hi, f.maxX)
            } else {
                columns.append((f.minX, f.maxX))
            }
        }
        func column(_ f: CGRect) -> Int {
            columns.lastIndex(where: { $0.lo <= f.minX + 1 }) ?? 0
        }
        return nodes.sorted { a, b in
            let ca = column(a.frame), cb = column(b.frame)
            return ca != cb ? ca < cb : (a.frame.minY, a.frame.minX) < (b.frame.minY, b.frame.minX)
        }
    }

    /// The snapshot with labels filled in (`labels`: element index → text) and the visual nodes
    /// inside `snap.windowFrame` placed under the deepest container that holds them.
    func merge(into snap: AXSnapshot, labels: [Int: String], includeText: Bool = true) -> AXSnapshot {
        var s = snap
        for (i, label) in labels where s.elements.indices.contains(i) && s.elements[i].label.isEmpty {
            s.elements[i].label = label
        }
        let window = snap.windowFrame.isEmpty ? CGRect.infinite : snap.windowFrame.insetBy(dx: -2, dy: -2)
        let extra = Self.readingOrder(nodes.values.filter {
            (includeText || $0.role == "Located") && window.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        })
        guard !extra.isEmpty else { return s }
        // Insert each after the last descendant of its deepest containing container.
        var inserts: [(at: Int, info: UIElementInfo)] = []
        for n in extra {
            let center = CGPoint(x: n.frame.midX, y: n.frame.midY)
            var best: Int?
            for (i, e) in s.elements.enumerated() where e.container && e.frame.contains(center) {
                if best == nil || e.depth >= s.elements[best!].depth { best = i }
            }
            var at = s.elements.count
            var depth = 0
            if let b = best {
                depth = s.elements[b].depth + 1
                at = b + 1
                while at < s.elements.count, s.elements[at].depth > s.elements[b].depth { at += 1 }
            }
            inserts.append((at, UIElementInfo(id: n.id, role: n.role, label: n.label, value: nil, frame: n.frame,
                                              enabled: true, focused: false, depth: depth)))
        }
        // From the end, so earlier positions stay valid; equal positions keep reading order.
        for (_, ins) in inserts.enumerated().sorted(by: { ($0.element.at, $0.offset) > ($1.element.at, $1.offset) }) {
            s.elements.insert(ins.info, at: min(ins.at, s.elements.count))
        }
        return s
    }
}
