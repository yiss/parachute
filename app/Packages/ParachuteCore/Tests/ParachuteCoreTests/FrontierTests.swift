import Foundation
import ParachuteKit
import Testing
@testable import ParachuteCore

@Suite struct FrontierTests {
    private func el(_ id: String, _ role: String, _ label: String = "", value: String? = nil, depth: Int,
                    container: Bool = false, focused: Bool = false) -> UIElementInfo {
        UIElementInfo(id: id, role: role, label: label, value: value, frame: CGRect(x: 0, y: 0, width: 10, height: 10),
                      enabled: true, focused: focused, depth: depth, container: container)
    }

    private func snap(_ elements: [UIElementInfo]) -> AXSnapshot {
        AXSnapshot(timestamp: Date(timeIntervalSince1970: 0), app: "Finder", bundleID: "com.apple.finder", pid: 1,
                   windowTitle: "Downloads", windowFrame: .zero, elements: elements, truncated: false)
    }

    /// A Finder-like window: toolbar, sidebar, and a list of `files` rows; every 25th row is an invoice.
    private func finder(files: Int = 180) -> [UIElementInfo] {
        var e: [UIElementInfo] = [
            el("a1", "Toolbar", depth: 0, container: true),
            el("a2", "Button", "Back", depth: 1),
            el("a3", "Button", "Forward", depth: 1),
            el("a4", "SearchField", "Search", depth: 1),
            el("a5", "SplitGroup", depth: 0, container: true),
            el("a6", "Outline", "Sidebar", depth: 1, container: true),
        ]
        for (k, name) in ["Recents", "Desktop", "Documents", "Downloads", "Applications", "iCloud Drive"].enumerated() {
            e.append(el("s\(k)", "Row", name, depth: 2))
        }
        e.append(el("a7", "ScrollArea", depth: 1, container: true))
        e.append(el("a8", "List", "Files", depth: 2, container: true))
        for k in 0..<files {
            let name = k % 25 == 7 ? "Invoice \(k).pdf" : "Screenshot 2026-03-\(k % 28 + 1) at 10.\(k).png"
            e.append(el("f\(k)", "File", name, depth: 3))
        }
        return e
    }

    private func elementLines(_ text: String) -> [String] {
        text.split(separator: "\n").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("…") }
    }

    private func collapsedCount(_ text: String) -> Int {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("… ") }
            .compactMap { Int($0.dropFirst(2).prefix { $0.isNumber }) }.reduce(0, +)
    }

    private func ids(_ text: String) -> [String] {
        elementLines(text).map { String($0.prefix { $0 != " " }) }
    }

    @Test func smallSnapshotIsUnchanged() {
        let s = snap(Array(finder(files: 10).prefix(20)))
        #expect(Prompt.renderAXFocused(s, targets: FocusTargets(["invoice"])) == Prompt.renderAX(s))
        #expect(Prompt.renderAXFocused(s, targets: FocusTargets([]), budget: 20) == Prompt.renderAX(s))
    }

    @Test func viewTracksWhatWasShownEvenWithoutPixelChanges() {
        let s = snap((1...120).map { el("a\($0)", "Button", $0 == 120 ? "Export invoice" : "Document \($0)", depth: 0) })
        let initial = Prompt.graphView(s, targets: FocusTargets([]))
        let next = Prompt.graphView(s, targets: FocusTargets(["Click Export invoice"]))
        #expect(!initial.snapshot.elements.contains { $0.id == "a120" })
        #expect(next.update(from: initial).contains("a120 Button"))
        #expect(next.update(from: next) == "[ax] unchanged")
        #expect(!initial.update(from: next).contains("- a120"))
    }

    @Test func sameTitleWindowSwitchAndReparentAlwaysRefresh() {
        var s = snap(finder(files: 3))
        let before = Prompt.graphView(s, targets: FocusTargets([]))
        s.windowID = "other"
        let other = Prompt.graphView(s, targets: FocusTargets([]))
        #expect(other.update(from: before) == other.text)
        s.elements[1].depth = 0
        let moved = Prompt.graphView(s, targets: FocusTargets([]))
        #expect(moved.update(from: other) == moved.text)
    }

    @Test func textOnlyCompactionRestoresOneFreshView() {
        var conv = Conversation(systemPrompt: Prompt.system + Prompt.intentGuidance + Prompt.textOnlyNote)
        conv.appendUser("Export invoice")
        conv.appendNote("[ax] obsolete control")
        conv.compactEpoch(note: "[current state]")
        conv.appendNote(Prompt.nextDecision(request: "Export invoice", outstanding: ["Find file"]))
        let encoded = String(decoding: conv.serialize(), as: UTF8.self)
        #expect(conv.imageCount == 0 && conv.epoch == 1)
        #expect(encoded.contains("[next] Find file") && !encoded.contains("obsolete control"))
    }

    @Test func keepsInvoicesAndCollapsesTheRest() {
        let s = snap(finder())
        #expect(s.elements.count > 190)
        let out = Prompt.renderAXFocused(s, targets: FocusTargets(["pdf invoices"]), budget: 40)
        let full = Prompt.renderAX(s).split(separator: "\n").map(String.init)
        #expect(out.hasPrefix(full[0] + "\n"))

        let kept = ids(out)
        let invoices = s.elements.filter { $0.label.hasPrefix("Invoice") }.map(\.id)
        #expect(invoices.count == 7)
        for id in invoices { #expect(kept.contains(id)) }
        // The list containing them and its ancestors stay.
        for id in ["a5", "a7", "a8"] { #expect(kept.contains(id)) }
        #expect(kept.count <= 40)
        #expect(kept.count + collapsedCount(out) == s.elements.count)
        #expect(out.contains("more: \"Screenshot 2026-03-"))

        // Kept lines are byte-identical to renderAX's, in tree order.
        let outLines = out.split(separator: "\n").map(String.init).filter { !$0.contains("… ") }
        #expect(outLines.allSatisfy { full.contains($0) })
        let order = kept.map { id in s.elements.firstIndex { $0.id == id }! }
        #expect(order == order.sorted())

        // Collapsed rows sit at the rows' depth.
        #expect(out.contains("\n      … "))
    }

    @Test func budgetIsRespectedAndDefaultWorks() {
        let s = snap(finder())
        for budget in [10, 30, 90] {
            let out = Prompt.renderAXFocused(s, targets: FocusTargets([]), budget: budget)
            let n = elementLines(out).count
            #expect(n <= budget)
            #expect(n + collapsedCount(out) == s.elements.count)
        }
        let byDefault = Prompt.renderAXFocused(s, targets: FocusTargets(["invoice"]))
        #expect(elementLines(byDefault).count <= 90)
        // Navigation stays visible.
        for id in ["a2", "a3", "a4"] { #expect(ids(byDefault).contains(id)) }
    }

    @Test func dialogSubtreeIsAlwaysKept() {
        var e = finder()
        e += [
            el("d1", "Sheet", "Rename", depth: 0, container: true),
            el("d2", "Group", depth: 1, container: true),
            el("d3", "StaticText", "Name:", depth: 2),
            el("d4", "Image", depth: 2),
            el("d5", "Button", "Cancel", depth: 1),
            el("d6", "Button", "Rename", depth: 1),
        ]
        let out = Prompt.renderAXFocused(snap(e), targets: FocusTargets(["pdf invoices"]), budget: 20)
        let kept = ids(out)
        for id in ["d1", "d2", "d3", "d4", "d5", "d6"] { #expect(kept.contains(id)) }
        #expect(kept.count <= 20)
    }

    @Test func focusedAndAncestorsAreKept() {
        var e = finder()
        e += [
            el("g1", "Group", depth: 0, container: true),
            el("g2", "Group", depth: 1, container: true),
            el("g3", "TextField", value: "draft", depth: 2, focused: true),
            el("g4", "StaticText", depth: 2),
        ]
        let s = snap(e)
        let out = Prompt.renderAXFocused(s, targets: FocusTargets(["invoice"]), budget: 15)
        let kept = ids(out)
        for id in ["g1", "g2", "g3"] { #expect(kept.contains(id)) }
        #expect(out.contains("g3 TextField =\"draft\" *focused"))
        // Every kept element's parent is kept too.
        let index = Dictionary(uniqueKeysWithValues: s.elements.enumerated().map { ($1.id, $0) })
        for id in kept {
            let i = index[id]!
            if let p = (0..<i).reversed().first(where: { s.elements[$0].depth < s.elements[i].depth }) {
                #expect(kept.contains(s.elements[p].id), "parent of \(id)")
            }
        }
    }

    @Test func relevanceRanksTargetsAndControls() {
        let s = snap(finder())
        let r = Prompt.relevance(s, targets: FocusTargets(["the PDF invoices"]))
        #expect(r.count == s.elements.count)
        let i = s.elements.firstIndex { $0.id == "f7" }!
        let shot = s.elements.firstIndex { $0.id == "f8" }!
        let empty = s.elements.firstIndex { $0.id == "a7" }!
        #expect(r[i] > r[shot])
        #expect(r[shot] > r[empty])
        // Diacritics and case don't matter.
        let accented = Prompt.relevance(snap([el("x", "Button", "Café Menu", depth: 0)]), targets: FocusTargets(["cafe"]))
        let plain = Prompt.relevance(snap([el("x", "Button", "Tea Menu", depth: 0)]), targets: FocusTargets(["cafe"]))
        #expect(accented[0] > plain[0] + 5)
        #expect(FocusTargets([" "]).isEmpty)
    }
}
