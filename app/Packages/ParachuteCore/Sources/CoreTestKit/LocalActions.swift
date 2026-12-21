import Foundation
import ParachuteKit

/// An operation in the offline command baseline. Recipes contain no AX references or pixels.
public enum LocalOperation: Equatable, Sendable {
    case media(String)
    case toggle(String, Bool)
    case volume(Int)
    case tab(String)
    case select([String])
    case point(String)
}

public struct LocalRecipe: Equatable, Sendable {
    public let steps: [LocalOperation]

    public static func normalize(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Consume the entire utterance. Never take just the first verb of an unsupported instruction.
    public init?(_ text: String) {
        var s = Self.normalize(text)
        guard !s.isEmpty, s.count <= 200, !s.hasSuffix("..."), !s.hasSuffix("…") else { return nil }
        if s.hasSuffix(".") || s.hasSuffix("!") { s.removeLast() }
        if s.hasPrefix("please ") { s.removeFirst(7) }
        let parts = s.components(separatedBy: " then ")
        let parsed = parts.compactMap(Self.parse)
        guard parsed.count == parts.count, parsed.count <= 3 else { return nil }
        if parsed.count > 1 {
            // Rebind after every operation; only idempotent edits can form a workflow.
            for step in parsed {
                switch step { case .volume, .toggle: break; default: return nil }
            }
        }
        steps = parsed
    }

    private static func parse(_ s: String) -> LocalOperation? {
        for action in ["pause", "play", "mute", "unmute"] {
            if [action, "click \(action)", "press \(action)", "\(action) video", "\(action) the video", "\(action) playback"].contains(s) {
                return .media(action)
            }
        }
        if ["next tab", "previous tab"].contains(s) { return .tab(s) }
        if s.hasPrefix("switch to the "), s.hasSuffix(" tab") {
            let label = String(s.dropFirst(14).dropLast(4))
            guard !label.isEmpty, !["next", "previous", "last"].contains(label) else { return nil }
            return .tab(label)
        }
        for start in ["set the volume to ", "set volume to ", "volume "] where s.hasPrefix(start) {
            var raw = String(s.dropFirst(start.count))
            if raw.hasSuffix(" percent") { raw.removeLast(8) }
            else if raw.hasSuffix("%") { raw.removeLast() }
            else { return nil }
            guard let v = Int(raw), (0...100).contains(v), String(v) == raw else { return nil }
            return .volume(v)
        }
        // Only reversible presentation controls. Arbitrary checkboxes can consent to purchases,
        // change permissions, or enable destructive behavior.
        for name in ["bold", "italic", "underline", "dark mode", "show sidebar", "show grid", "word wrap", "closed captions", "subtitles"] {
            if ["turn on \(name)", "turn \(name) on", "enable \(name)", "check \(name)"].contains(s) { return .toggle(name, true) }
            if ["turn off \(name)", "turn \(name) off", "disable \(name)", "uncheck \(name)"].contains(s) { return .toggle(name, false) }
        }
        for start in ["point to ", "show me where "] where s.hasPrefix(start) {
            var label = String(s.dropFirst(start.count))
            if label.hasPrefix("the ") { label.removeFirst(4) }
            if label.hasSuffix(" is") { label.removeLast(3) }
            if !label.isEmpty { return .point(label) }
        }
        if s.hasPrefix("select ") {
            var raw = String(s.dropFirst(7))
            if raw.hasPrefix("only ") { raw.removeFirst(5) }
            if raw.hasSuffix(" together") { raw.removeLast(9) }
            let names = raw.components(separatedBy: " and ")
            guard (2...6).contains(names.count), Set(names).count == names.count,
                  names.allSatisfy({ !$0.isEmpty && !$0.contains(",") }) else { return nil }
            return .select(names)
        }
        return nil
    }
}

/// A candidate bound to one snapshot. Always check its identity and current value again at dispatch.
public struct LocalBinding: Equatable, Sendable {
    public enum Evidence: Equatable, Sendable {
        case label(String), checked(Bool), number(Double, tolerance: Double), selected, selection, highlight
    }
    public let targets: [UIElementInfo]
    public let action: Action?
    public let evidence: Evidence
    public let category: String

    public func matches(label: String, value: String?, selected: Bool?) -> Bool {
        switch evidence {
        case .label(let expected): return LocalRecipe.normalize(label) == expected
        case .checked(let desired): return UIElementInfo.checkedState(value) == desired
        case .number(let target, let tolerance):
            guard let value, let n = Double(value), n.isFinite else { return false }
            return abs(n - target) <= tolerance
        case .selected: return selected == true
        case .selection, .highlight: return false
        }
    }
}

/// Construct once per raw AX snapshot, before the model's view is folded. Exact labels only.
public struct LocalActionIndex: Sendable {
    public let snapshot: AXSnapshot
    private let byLabel: [String: [UIElementInfo]]
    private let tabs: [UIElementInfo]
    private let mediaControls: Set<String>
    private let eligible: Bool

    public init(_ snapshot: AXSnapshot) {
        self.snapshot = snapshot
        var tabParents: [String] = [], tabs: [UIElementInfo] = [], stack: [UIElementInfo] = []
        var labels: [String: [UIElementInfo]] = [:], playerIDs = Set<String>()
        var valid = !snapshot.truncated && snapshot.windowID != nil && !snapshot.windowFrame.isEmpty
        for e in snapshot.elements {
            while let last = stack.last, last.depth >= e.depth { stack.removeLast() }
            if ["Sheet", "Dialog", "Popover", "Menu", "SecureTextField"].contains(e.role) { valid = false }
            if e.container { stack.append(e); continue }
            guard e.id.hasPrefix("a"), !e.frame.isEmpty, snapshot.windowFrame.intersects(e.frame) else { continue }
            if !e.label.isEmpty { labels[LocalRecipe.normalize(e.label), default: []].append(e) }
            if stack.contains(where: { ["video player", "music player", "audio player", "media player"].contains(LocalRecipe.normalize($0.label)) }) {
                playerIDs.insert(e.id)
            }
            if e.role == "Tab" || (e.role == "RadioButton" && stack.last?.role == "TabGroup") {
                tabs.append(e); tabParents.append(stack.last?.id ?? "")
            }
        }
        self.tabs = Set(tabParents).count == 1 ? tabs : []
        byLabel = labels
        mediaControls = playerIDs
        eligible = valid
    }

    public func bind(_ step: LocalOperation) -> LocalBinding? {
        guard eligible else { return nil }
        func unique(_ key: String, roles: Set<String>) -> UIElementInfo? {
            let choices = (byLabel[key] ?? []).filter { roles.isEmpty || roles.contains($0.role) }
            guard choices.count == 1, let item = choices.first, item.enabled else { return nil }
            return item
        }
        switch step {
        case .point(let name):
            guard let e = unique(name, roles: []) else { return nil }
            return LocalBinding(targets: [e], action: nil, evidence: .highlight, category: "point")
        case .media(let name):
            let opposite = ["pause":"play", "play":"pause", "mute":"unmute", "unmute":"mute"]
            guard let next = opposite[name], let e = unique(name, roles: ["Button"]),
                  !(byLabel[next] ?? []).contains(where: { $0.role == "Button" }) else { return nil }
            // In a meeting these same labels may control the microphone.
            if ["mute", "unmute"].contains(name), !mediaControls.contains(e.id),
               !["com.apple.Music", "com.apple.QuickTimePlayerX", "com.spotify.client", "org.videolan.vlc"].contains(snapshot.bundleID) { return nil }
            return LocalBinding(targets: [e], action: .press(id: e.id), evidence: .label(next), category: "media")
        case .toggle(let name, let desired):
            guard let e = unique(name, roles: ["CheckBox", "Switch"]), UIElementInfo.checkedState(e.value) != nil else { return nil }
            return LocalBinding(targets: [e], action: .setValue(id: e.id, value: desired ? "on" : "off"), evidence: .checked(desired), category: "toggle")
        case .volume(let percent):
            guard let e = unique("volume", roles: ["Slider"]), let range = e.range,
                  range.min.isFinite, range.max.isFinite, range.min < range.max, (0...100).contains(percent) else { return nil }
            let span = range.max - range.min, target = range.min + span * Double(percent) / 100
            guard target.isFinite else { return nil }
            return LocalBinding(targets: [e], action: .setValue(id: e.id, value: "\(percent)%"),
                                evidence: .number(target, tolerance: span * 0.005), category: "volume")
        case .tab(let name):
            let e: UIElementInfo
            if name == "next tab" || name == "previous tab" {
                let selected = tabs.indices.filter { UIElementInfo.checkedState(tabs[$0].value) == true }
                guard selected.count == 1, tabs.count > 1 else { return nil }
                let destination = selected[0] + (name == "next tab" ? 1 : -1)
                guard tabs.indices.contains(destination) else { return nil }
                e = tabs[destination]
            } else {
                guard let match = unique(name, roles: ["Tab", "RadioButton"]), tabs.contains(match) else { return nil }
                e = match
            }
            guard e.enabled, !e.label.isEmpty else { return nil }
            return LocalBinding(targets: [e], action: .press(id: e.id), evidence: .selected, category: "tab")
        case .select(let names):
            guard snapshot.bundleID == "com.apple.finder", (2...6).contains(names.count) else { return nil }
            let items = names.compactMap { unique($0, roles: ["File", "Folder"]) }
            guard items.count == names.count, Set(items.map(\.id)).count == items.count else { return nil }
            return LocalBinding(targets: items, action: .select(ids: items.map(\.id)), evidence: .selection, category: "selection")
        }
    }
}

/// An ephemeral plan for one window. A recipe can be compiled against another window later;
/// a running plan cannot silently transfer to a new target, page, or control layout.
public struct LocalWorkflow: Sendable {
    public let recipe: LocalRecipe
    public let bindings: [LocalBinding]
    private let pid: Int32
    private let window: String?
    private let url: String?

    public init?(_ recipe: LocalRecipe, in index: LocalActionIndex) {
        let bindings = recipe.steps.compactMap(index.bind)
        guard bindings.count == recipe.steps.count else { return nil }
        self.recipe = recipe
        self.bindings = bindings
        pid = index.snapshot.pid
        window = index.snapshot.windowID
        url = index.snapshot.url
    }

    public func rebind(_ i: Int, in index: LocalActionIndex) -> LocalBinding? {
        guard bindings.indices.contains(i), index.snapshot.pid == pid, index.snapshot.windowID == window,
              index.snapshot.url == url, let current = index.bind(recipe.steps[i]),
              current.action == bindings[i].action, current.evidence == bindings[i].evidence,
              current.targets.map(\.id) == bindings[i].targets.map(\.id) else { return nil }
        return current
    }
}
