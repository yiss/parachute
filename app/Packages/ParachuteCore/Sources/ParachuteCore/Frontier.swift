import Foundation
import ParachuteKit

/// What the current task is looking for (user words, checklist targets, the last step's expectation).
public struct FocusTargets: Sendable, Equatable {
    public var phrases: [String]

    public init(_ phrases: [String]) {
        self.phrases = phrases
    }

    public var isEmpty: Bool {
        phrases.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// The graph the model can actually address. Folded nodes belong only to the local snapshot.
public struct GraphView: Sendable {
    public let snapshot: AXSnapshot
    public let text: String
    fileprivate var folded = false

    /// A fresh view conveys changes in hierarchy, reading order and which controls were folded.
    public func update(from previous: GraphView?) -> String {
        guard let previous, previous.snapshot.truncated == snapshot.truncated, previous.folded == folded,
              let diff = Prompt.renderAXDiff(from: previous.snapshot, to: snapshot),
              diff.count * 10 < text.count * 6 else { return text }
        if diff == "[ax] unchanged", previous.text != text { return text }
        let before = previous.snapshot.elements, after = snapshot.elements
        if !before.elementsEqual(after, by: { $0.id == $1.id && $0.depth == $1.depth }) {
            // A +/- delta is unambiguous for a flat, complete list. Rebuild when membership
            // changed because of folding or the diff would lose parent/order information.
            guard !folded, before.allSatisfy({ $0.depth == 0 }), after.allSatisfy({ $0.depth == 0 }) else { return text }
            let oldIDs = before.map(\.id), newIDs = after.map(\.id)
            let shared = Set(oldIDs).intersection(newIDs)
            guard oldIDs.filter(shared.contains) == newIDs.filter(shared.contains) else { return text }
        }
        return diff
    }
}

extension Prompt {
    /// Like renderAX, but when the window has more than `budget` elements: the relevant ones in full
    /// (with their ancestors), the rest collapsed per container into one line
    /// `  … 24 more: "Recents", "Desktop", "Documents"…` (indented at the children's depth). Same header.
    /// With `budget` or fewer elements it returns exactly `renderAX(snap)`.
    public static func renderAXFocused(_ snap: AXSnapshot, targets: FocusTargets, budget: Int = 90) -> String {
        graphView(snap, targets: targets, budget: budget).text
    }

    public static func graphView(_ snap: AXSnapshot, targets: FocusTargets, budget: Int = 90) -> GraphView {
        let els = snap.elements
        guard els.count > budget else { return GraphView(snapshot: snap, text: renderAX(snap)) }
        let tree = FrontierTree(els)
        let scores = relevance(snap, targets: targets, tree: tree)
        var keep = [Bool](repeating: false, count: els.count)
        var kept = 0

        // Adds `i` and its missing ancestors; with `force` even past the budget.
        func add(_ i: Int, force: Bool) {
            var chain: [Int] = []
            var j = i
            while j >= 0, !keep[j] { chain.append(j); j = tree.parent[j] }
            guard !chain.isEmpty, force || kept + chain.count <= budget else { return }
            for c in chain { keep[c] = true }
            kept += chain.count
        }

        for i in els.indices where els[i].focused || tree.inModal[i] { add(i, force: true) }
        let order = els.indices.sorted { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1 }
        for i in order where kept < budget { add(i, force: false) }
        guard kept < els.count else { return GraphView(snapshot: snap, text: renderAX(snap)) }

        // Element lines come from renderAX itself, so they match it (and its diffs) byte for byte.
        var empty = snap
        empty.elements = []
        let header = renderAX(empty)
        func elementLine(_ e: UIElementInfo) -> String {
            var one = snap
            one.elements = [e]
            return String(renderAX(one).dropFirst(header.count + 1))
        }

        var out = header
        func collapse(_ children: [Int]) {
            let hidden = children.filter { !keep[$0] }
            guard let first = hidden.first else { return }
            var count = 0
            var samples: [String] = []
            for h in hidden {
                for d in tree.subtree(h) {
                    count += 1
                    guard samples.count < 3 else { continue }
                    let s = sampleLabel(els[d])
                    if !s.isEmpty, !samples.contains(s) { samples.append(s) }
                }
            }
            var l = String(repeating: "  ", count: min(els[first].depth, 12)) + "… \(count) more"
            if !samples.isEmpty {
                l += ": " + samples.map { "\"" + $0 + "\"" }.joined(separator: ", ")
                if count > samples.count { l += "…" }
            }
            out += "\n" + l
        }
        func emit(_ i: Int) {
            out += "\n" + elementLine(els[i])
            for c in tree.children[i] where keep[c] { emit(c) }
            collapse(tree.children[i])
        }
        for r in tree.roots where keep[r] { emit(r) }
        collapse(tree.roots)
        var visible = snap
        visible.elements = els.indices.compactMap { keep[$0] ? els[$0] : nil }
        return GraphView(snapshot: visible, text: out, folded: true)
    }

    /// Relevance of each element (same order as snap.elements), for tests and the engine.
    public static func relevance(_ snap: AXSnapshot, targets: FocusTargets) -> [Double] {
        relevance(snap, targets: targets, tree: FrontierTree(snap.elements))
    }

    // Weights: target match up to 10 (whole phrase found 10, else 8 × share of its words found);
    // interactive control 3, other leaf 1, container 0.5; has a value or range +1.5; sibling of
    // the focused element +2; toolbar content or a top-level control (depth ≤ 1) +1.5; no label,
    // value or range −2; disabled −0.5. Focused +50 and dialog/sheet/popover/menu subtrees +100
    // (both are always kept anyway).
    private static func relevance(_ snap: AXSnapshot, targets: FocusTargets, tree: FrontierTree) -> [Double] {
        let els = snap.elements
        let matcher = TargetMatcher(targets)
        let focusedParents = Set(els.indices.filter { els[$0].focused }.map { tree.parent[$0] })
        return els.indices.map { i in
            let e = els[i]
            let role = bareRole(e.role)
            let value = e.value ?? ""
            let hasValue = e.range != nil || (!value.isEmpty && !e.container)
            var s = matcher.score(label: e.label, value: value)
            if e.container { s += 0.5 } else if interactiveRoles.contains(role) { s += 3 } else { s += 1 }
            if hasValue { s += 1.5 }
            if !e.focused, focusedParents.contains(tree.parent[i]) { s += 2 }
            if tree.inToolbar[i] || (!e.container && e.depth <= 1) { s += 1.5 }
            if !e.container, e.label.isEmpty, !hasValue { s -= 2 }
            if !e.enabled { s -= 0.5 }
            if e.focused { s += 50 }
            if tree.inModal[i] { s += 100 }
            return s
        }
    }

    private static let interactiveRoles: Set<String> = [
        "Button", "Link", "TextField", "TextArea", "SearchField", "ComboBox", "CheckBox", "RadioButton",
        "Switch", "PopUpButton", "MenuButton", "MenuItem", "Slider", "Tab", "Row", "Cell", "File", "Folder",
        "Incrementor", "SegmentedControl", "DisclosureTriangle",
    ]

    static func bareRole(_ role: String) -> String {
        role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
    }

    private static func sampleLabel(_ e: UIElementInfo) -> String {
        let raw = e.label.isEmpty ? (e.container ? "" : e.value ?? "") : e.label
        var s = ""
        for c in raw where c != "\"" {
            s.append(c.isNewline || c.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control } ? " " : c)
        }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.count > 30 ? String(s.prefix(30)) + "…" : s
    }
}

/// Parent/child links of a depth-first element list (parent = nearest previous shallower element).
private struct FrontierTree {
    var parent: [Int]
    var children: [[Int]]
    var roots: [Int] = []
    /// Inside (or being) a Dialog, Sheet, Popover or Menu.
    var inModal: [Bool]
    /// Inside (or being) a Toolbar.
    var inToolbar: [Bool]

    init(_ els: [UIElementInfo]) {
        parent = Array(repeating: -1, count: els.count)
        children = Array(repeating: [], count: els.count)
        inModal = Array(repeating: false, count: els.count)
        inToolbar = Array(repeating: false, count: els.count)
        var stack: [Int] = []
        for (i, e) in els.enumerated() {
            while let top = stack.last, els[top].depth >= e.depth { stack.removeLast() }
            let role = Prompt.bareRole(e.role)
            if let p = stack.last {
                parent[i] = p
                children[p].append(i)
                inModal[i] = inModal[p]
                inToolbar[i] = inToolbar[p]
            } else {
                roots.append(i)
            }
            if ["Dialog", "Sheet", "Popover", "Menu"].contains(role) { inModal[i] = true }
            if role == "Toolbar" { inToolbar[i] = true }
            stack.append(i)
        }
    }

    /// `i` and all its descendants, in tree order.
    func subtree(_ i: Int) -> [Int] {
        var out = [i]
        var k = 0
        while k < out.count { out += children[out[k]]; k += 1 }
        return out.sorted()
    }
}

private struct TargetMatcher {
    private struct Phrase {
        var text: String
        var words: [String]
    }

    private static let stopWords: Set<String> = [
        "the", "a", "an", "to", "of", "in", "on", "for", "and", "my", "please", "at", "is", "it", "with",
        "from", "into", "or", "me", "this", "that", "all", "by",
    ]

    private let phrases: [Phrase]

    init(_ targets: FocusTargets) {
        phrases = targets.phrases.compactMap { p in
            let words = Self.words(p).filter { !Self.stopWords.contains($0) }
            let text = Self.words(p).joined(separator: " ")
            return words.isEmpty ? nil : Phrase(text: text, words: words)
        }
    }

    func score(label: String, value: String) -> Double {
        guard !phrases.isEmpty, !(label.isEmpty && value.isEmpty) else { return 0 }
        let words = Self.words(label) + Self.words(value)
        let text = Self.words(label).joined(separator: " ") + " | " + Self.words(value).joined(separator: " ")
        var best = 0.0
        for p in phrases {
            if p.text.count >= 2, text.contains(p.text) { return 10 }
            let found = p.words.filter { w in words.contains { Self.same(w, $0) } }.count
            best = max(best, 8 * Double(found) / Double(p.words.count))
        }
        return best
    }

    /// Equal, or one is a prefix of the other when both are long enough ("invoice" ~ "invoices").
    private static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 4 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    private static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}
