import AppKit
import ApplicationServices
import ParachuteKit
#if PARACHUTE_LOCAL_EVAL
import CoreTestKit
#endif

/// Builds the UI graph of the focused window from its accessibility tree: the controls, nested in
/// the containers that give them meaning (toolbar, web page, dialog, list, landmarks, named groups
/// such as a video player), with values, states and slider ranges. Every node gets a short id
/// (`a1`, `a2`, …) and the AXUIElement ref is kept so tools can act on it. Ids are stable for the
/// session: the same element keeps its id across snapshots, so graphs can be diffed.
final class AXSnapshotter: @unchecked Sendable {
    static let maxElements = 150
    /// Walk time limit; slow apps return a truncated (breadth-first, so top-level) map.
    static let timeBudget: TimeInterval = 0.35
    static let maxDepth = 28

    private let queue = DispatchQueue(label: "app.parachute.ax", qos: .userInitiated)
    private let focusedApp: @Sendable () -> NSRunningApplication?

    init(focusedApp: @escaping @Sendable () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }) {
        self.focusedApp = focusedApp
    }
    private let lock = NSLock()
    private var refs: [String: AXUIElement] = [:]
    private var ids: [AXUIElement: String] = [:]
    private var nextID = 1
    private var refsBundleID: String?
    /// Bundle id of the app the current element ids (`press`) belong to.
    var lastBundleID: String? { lock.lock(); defer { lock.unlock() }; return refsBundleID }
    private var enhancedPIDs: Set<pid_t> = []
    /// Accessed only on `queue`. A new window or detached web area forces discovery again.
    private var cachedWebArea: (window: AXUIElement, web: AXUIElement, generation: UInt64, time: Double)?

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXTab", "AXSlider", "AXComboBox",
        "AXSearchField", "AXSecureTextField", "AXIncrementor", "AXDisclosureTriangle", "AXSwitch",
        "AXCell", "AXRow", "AXOutlineRow", "AXDateField", "AXColorWell", "AXSegmentedControl",
    ]
    private static let labelledStaticRoles: Set<String> = ["AXStaticText", "AXHeading", "AXImage"]
    /// Informative, not interactive: kept for their value (a video's progress, a level meter).
    private static let indicatorRoles: Set<String> = ["AXProgressIndicator", "AXLevelIndicator", "AXValueIndicator"]
    /// Roles that carry a range (min, max, value).
    private static let rangeRoles: Set<String> = ["AXSlider", "AXProgressIndicator", "AXLevelIndicator", "AXIncrementor", "AXValueIndicator"]
    /// Containers kept in the graph (when they end up holding something).
    private static let containerRoles: Set<String> = ["AXToolbar", "AXWebArea", "AXSheet", "AXList", "AXTable", "AXOutline", "AXTabGroup", "AXDrawer", "AXPopover", "AXMenu"]
    static let maxContainers = 40

    /// The graph role for a container, or nil if this node isn't one worth keeping.
    private static func containerRole(_ role: String, subrole: String?, label: String) -> String? {
        if let sub = subrole {
            if sub.hasPrefix("AXLandmark") { return String(sub.dropFirst("AXLandmark".count)) }
            if sub == "AXApplicationDialog" || sub == "AXApplicationAlertDialog" || sub == "AXDialog" || sub == "AXSystemDialog" { return "Dialog" }
        }
        if containerRoles.contains(role) { return String(role.dropFirst(2)) }
        // Named groups give meaning to what they hold ("Video player", "Comments").
        if role == "AXGroup", !label.isEmpty, label.count < 80 { return "Group" }
        return nil
    }

    /// Forgets all ids (new session).
    func resetIDs() {
        lock.lock(); refs = [:]; ids = [:]; nextID = 1; lock.unlock()
    }

    /// The stable id of `el`, assigning a new one if needed. Caller holds `lock`.
    private func idLocked(_ el: AXUIElement) -> String {
        if let id = ids[el] { return id }
        if ids.count > 5000 { ids = [:]; refs = [:] }
        let id = "a\(nextID)"
        nextID += 1
        ids[el] = id
        refs[id] = el
        return id
    }

    func element(for id: String) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        return refs[id]
    }

    func isFocusedWindow(_ snapshot: AXSnapshot) -> Bool {
        guard let id = snapshot.windowID else { return true } // Finder desktop
        guard let expected = element(for: id) else { return false }
        let app = AXUIElementCreateApplication(snapshot.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let current = app.attribute(kAXFocusedWindowAttribute) else { return false }
        return CFEqual(expected, current)
    }

    #if PARACHUTE_LOCAL_EVAL
    /// Probe fixture controls directly, without scheduling another breadth-first walk.
    /// nil means the observation is unavailable, including changed identity or a stale window.
    func evidence(_ binding: LocalBinding, in snapshot: AXSnapshot, before: Bool) async -> Bool? {
        await Task.detached(priority: .userInitiated) { [self] () -> Bool? in
            guard isFocusedWindow(snapshot), let first = binding.targets.first else { return nil }
            var refs: [AXUIElement] = []
            for target in binding.targets {
                guard let element = element(for: target.id) else { return nil }
                let attrs = Self.attributes(element)
                let isFile = target.role == "File" || target.role == "Folder"
                guard attrs.enabled, let frame = attrs.frame, !frame.isEmpty,
                      isFile ? ["AXRow", "AXOutlineRow", "AXImage"].contains(attrs.role) : attrs.role == "AX" + target.role else { return nil }
                let label = isFile && attrs.label.isEmpty ? Self.rowText(element).0 : attrs.label
                if before {
                    guard label == target.label, frame == target.frame else { return nil }
                } else if case .label = binding.evidence {
                    guard frame.intersects(target.frame) else { return nil }
                } else if label != target.label { return nil }
                refs.append(element)
                switch binding.evidence {
                case .selection: continue
                case .highlight: return true
                case .number:
                    guard let range = Self.range(element), let expected = first.range,
                          range.min == expected.min, range.max == expected.max, let value = attrs.value, Double(value) != nil else { return nil }
                case .checked: guard UIElementInfo.checkedState(attrs.value) != nil else { return nil }
                case .selected:
                    let selected = (element.attribute(kAXSelectedAttribute) as? Bool) ?? UIElementInfo.checkedState(attrs.value)
                    guard let selected else { return nil }
                    return selected
                case .label: break
                }
                return binding.matches(label: label, value: attrs.value, selected: nil)
            }
            guard let parent = Self.commonParent(refs), let selected = parent.attribute(kAXSelectedChildrenAttribute) as? [AXUIElement] else { return nil }
            return selected.count == refs.count && refs.allSatisfy { expected in selected.contains { CFEqual($0, expected) } }
        }.value
    }

    static func commonParent(_ elements: [AXUIElement]) -> AXUIElement? {
        guard let ref = elements.first?.attribute(kAXParentAttribute), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let parent = ref as! AXUIElement
        for element in elements.dropFirst() {
            guard let p = element.attribute(kAXParentAttribute), CFEqual(parent, p) else { return nil }
        }
        return parent
    }
    #endif

    /// Why element `id` can't be acted on right now (gone, disabled, off screen), or nil if it can.
    func problem(with id: String, expected: UIElementInfo? = nil) -> String? {
        guard let el = element(for: id) else { return "unknown element \(id)" }
        let attrs = Self.attributes(el)
        guard !attrs.role.isEmpty, let frame = attrs.frame, !frame.isEmpty else { return "\(id) is unavailable. Check the current graph." }
        guard attrs.enabled else { return "\(id) is disabled right now" }
        if let expected {
            guard expected.frame.intersects(frame) else { return "\(id) moved. Check the updated graph." }
            if !expected.label.isEmpty, !attrs.label.isEmpty, expected.label != attrs.label {
                return "\(id) changed labels. Check the updated graph."
            }
        }
        return nil
    }

    /// Callers waiting for a snapshot that starts after they asked; one walk serves them all.
    private var waiting: [CheckedContinuation<AXSnapshot?, Never>] = []
    private var walking = false

    /// A snapshot taken after the call. Calls that arrive while a walk runs share the next one, so
    /// bursts of accessibility events (Finder fires many on a selection) never queue up walks.
    func snapshot() async -> AXSnapshot? {
        await withCheckedContinuation { cont in
            lock.lock()
            waiting.append(cont)
            let start = !walking
            walking = true
            lock.unlock()
            if start { queue.async { self.walkForWaiting() } }
        }
    }

    private func walkForWaiting() {
        lock.lock()
        let batch = waiting
        waiting = []
        if batch.isEmpty { walking = false; lock.unlock(); return }
        lock.unlock()
        let snap = takeSnapshot()
        for c in batch { c.resume(returning: snap) }
        // Behind whatever else is queued (page state, text), never in a loop that starves it.
        queue.async { self.walkForWaiting() }
    }

    private func takeSnapshot() -> AXSnapshot? {
        guard AXIsProcessTrusted(), let app = focusedApp() else { return nil }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        enableEnhancedUI(appElement, pid: pid, bundleID: app.bundleIdentifier ?? "")

        var windowRef: CFTypeRef?
        AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        let window = windowRef.map { $0 as! AXUIElement }
        let isFinder = app.bundleIdentifier == "com.apple.finder"
        // Finder with no window in focus: the user is looking at the desktop, whose icons are
        // an element of the app rather than of a window.
        let desktop = window == nil && isFinder ? Self.desktopArea(appElement) : nil
        let root = window ?? desktop

        var out: [UIElementInfo] = []
        var found: [AXUIElement] = []
        var parents: [Int?] = []
        var controls = 0, containers = 0
        var truncated = false
        let windowFrame = window.flatMap(Self.frame) ?? .zero
        let visible = windowFrame.isEmpty ? CGRect(x: -1e5, y: -1e5, width: 2e5, height: 2e5) : windowFrame.insetBy(dx: -2, dy: -2)

        // Breadth-first so the top-level controls survive the cap; each entry carries the index of
        // its nearest kept ancestor, which becomes its parent in the graph.
        // (element, depth, nearest kept ancestor, inside a list row)
        var frontier: [(AXUIElement, Int, Int?, Bool)] = root.map { [($0, 0, nil, false)] } ?? []
        var focusedRef: CFTypeRef?
        AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        let focused = focusedRef.map { $0 as! AXUIElement }

        var pageURL: String?
        var idx = 0
        var visited = 0
        let deadline = Date().addingTimeInterval(Self.timeBudget)
        while idx < frontier.count {
            let (el, depth, parent, inRow) = frontier[idx]; idx += 1
            visited += 1
            if visited > 4000 || (visited % 16 == 0 && Date() > deadline) { truncated = true; break }
            let attrs = Self.attributes(el)
            let role = attrs.role
            if role == "AXMenuBar" { continue }
            if role == "AXWebArea", pageURL == nil { pageURL = Self.string(el, "AXURL") }
            // Inside a list row only real controls count: its texts are already the row's label.
            if inRow, !Self.rowControlRoles.contains(role) {
                if depth < Self.maxDepth { for child in Self.children(el) { frontier.append((child, depth + 1, parent, true)) } }
                continue
            }
            let isRow = role == "AXRow" || role == "AXOutlineRow"
            var kept: Int?
            if let frame = attrs.frame, frame.width > 1, frame.height > 1, visible.intersects(frame) {
                var label = attrs.label
                var rowFile: URL?
                if isRow, label.isEmpty { (label, rowFile) = Self.rowText(el) }
                let isControl = Self.interactiveRoles.contains(role) || Self.indicatorRoles.contains(role)
                    || (Self.labelledStaticRoles.contains(role) && !label.isEmpty && label.count < 120)
                if isControl {
                    if controls >= Self.maxElements { truncated = true; break }
                    controls += 1
                    kept = out.count
                    found.append(el)
                    parents.append(parent)
                    var shownRole = String(role.dropFirst(role.hasPrefix("AX") ? 2 : 0))
                    var value = attrs.value
                    // Finder icons (desktop, icon view) are images: show them as files and folders.
                    if isFinder, let url = isRow ? rowFile : role == "AXImage" ? Self.fileURL(el) : nil {
                        shownRole = Self.isFolder(url) ? "Folder" : "File"
                        value = Self.isSelected(el) ? "selected" : nil
                    } else if role == "AXTab" || role == "AXRadioButton" {
                        if Self.isSelected(el) { value = "selected" }
                    } else if isRow, Self.isSelected(el) {
                        value = "selected"
                    }
                    out.append(UIElementInfo(
                        id: "", role: shownRole, label: label,
                        value: value, frame: frame,
                        enabled: attrs.enabled, focused: focused.map { CFEqual($0, el) } ?? false,
                        range: Self.rangeRoles.contains(role) ? Self.range(el) : nil))
                } else if containers < Self.maxContainers, let crole = Self.containerRole(role, subrole: attrs.subrole, label: label) {
                    containers += 1
                    kept = out.count
                    found.append(el)
                    parents.append(parent)
                    out.append(UIElementInfo(id: "", role: crole, label: label, value: nil, frame: frame,
                                             enabled: true, focused: false, container: true))
                }
            }
            guard depth < Self.maxDepth else { continue }
            let p = kept ?? parent
            for child in Self.children(el) { frontier.append((child, depth + 1, p, isRow && kept != nil)) }
        }

        // Tree order (depth-first, siblings in discovery order), empty containers dropped.
        var kids: [[Int]] = Array(repeating: [], count: out.count)
        var roots: [Int] = []
        for i in out.indices { if let p = parents[i] { kids[p].append(i) } else { roots.append(i) } }
        func holdsControl(_ i: Int) -> Bool { !out[i].container || kids[i].contains(where: holdsControl) }
        var order: [(Int, Int)] = []
        func visit(_ i: Int, _ d: Int) {
            guard holdsControl(i) else { return }
            order.append((i, d))
            for k in kids[i] { visit(k, d + 1) }
        }
        for r in roots { visit(r, 0) }
        out = order.map { var e = out[$0.0]; e.depth = $0.1; return e }
        found = order.map { found[$0.0] }

        var title: CFTypeRef? = desktop != nil ? "Desktop" as CFString : nil
        if let window { AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) }
        lock.lock()
        for i in out.indices { out[i].id = idLocked(found[i]) }
        let windowID = window.map { idLocked($0) }
        refsBundleID = app.bundleIdentifier
        lock.unlock()
        var snapshot = AXSnapshot(
            timestamp: Date(), app: app.localizedName ?? "",
            bundleID: app.bundleIdentifier ?? "", pid: pid, windowTitle: (title as? String) ?? "",
            windowFrame: windowFrame,
            elements: out, truncated: truncated, url: pageURL)
        snapshot.windowID = windowID
        return snapshot
    }

    // MARK: - Page content

    /// The focused window of the frontmost app and its web area (browsers, web views), if any.
    private func focusedWindowAndWebArea(generation: UInt64? = nil) -> (AXUIElement, AXUIElement?)? {
        guard let app = focusedApp() else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref) == .success, let ref else { return nil }
        let window = ref as! AXUIElement
        if let cached = cachedWebArea, generation == cached.generation, HostClock.now() - cached.time < 0.5,
           CFEqual(cached.window, window),
           Self.string(cached.web, kAXRoleAttribute) == "AXWebArea",
           let owner = cached.web.attribute(kAXWindowAttribute), CFEqual(owner, window) {
            return (window, cached.web)
        }
        cachedWebArea = nil
        var frontier: [(AXUIElement, Int)] = [(window, 0)]
        var i = 0
        while i < frontier.count, i < 600 {
            let (el, d) = frontier[i]; i += 1
            if Self.string(el, kAXRoleAttribute) == "AXWebArea" {
                if let generation { cachedWebArea = (window, el, generation, HostClock.now()) }
                return (window, el)
            }
            if d < 14 { for c in Self.allChildren(el) { frontier.append((c, d + 1)) } }
        }
        return (window, nil)
    }

    struct PageState: Equatable {
        var url: String?
        var loading: Bool
    }

    /// URL and loading state of the focused window's web page (nil: no web page).
    func pageState(generation: UInt64) async -> PageState? {
        await withCheckedContinuation { cont in
            queue.async {
                guard let (_, web) = self.focusedWindowAndWebArea(generation: generation), let web else { return cont.resume(returning: nil) }
                var loaded: CFTypeRef?, progress: CFTypeRef?, busy: CFTypeRef?
                AXUIElementCopyAttributeValue(web, "AXLoaded" as CFString, &loaded)
                AXUIElementCopyAttributeValue(web, "AXLoadingProgress" as CFString, &progress)
                AXUIElementCopyAttributeValue(web, "AXElementBusy" as CFString, &busy)
                let isLoaded = (loaded as? NSNumber)?.boolValue ?? true
                let p = (progress as? NSNumber)?.doubleValue ?? 1
                let isBusy = (busy as? NSNumber)?.boolValue ?? false
                cont.resume(returning: PageState(url: Self.string(web, "AXURL"), loading: !isLoaded || p < 1 || isBusy))
            }
        }
    }

    /// The text of the focused window's page or document, including what is scrolled out of view,
    /// in reading order. With a query, only lines matching any of its words (± 1 line of context).
    func pageText(query: String?) async -> String {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: self.readPage(query: query)) }
        }
    }

    private func readPage(query: String?) -> String {
        guard let (window, web) = focusedWindowAndWebArea() else { return "no focused window" }
        let root = web ?? window
        let deadline = Date().addingTimeInterval(0.6)
        var lines: [String] = []
        var nodes = 0
        var outOfTime = false
        func walk(_ el: AXUIElement, _ depth: Int) {
            nodes += 1
            if nodes % 8 == 0, Date() > deadline { outOfTime = true }
            guard !outOfTime, nodes < 6000, depth < 60 else { return }
            let role = Self.string(el, kAXRoleAttribute) ?? ""
            var text: String?
            switch role {
            case "AXStaticText": text = Self.string(el, kAXValueAttribute) ?? Self.string(el, kAXDescriptionAttribute)
            case "AXHeading", "AXLink", "AXButton", "AXMenuItem", "AXCell":
                // Their text usually lives in StaticText children; use the title only if childless.
                if Self.allChildren(el).isEmpty { text = Self.string(el, kAXTitleAttribute) ?? Self.string(el, kAXDescriptionAttribute) }
            case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox":
                text = Self.string(el, kAXValueAttribute).map { "[field] " + $0 }
            default: break
            }
            if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, lines.last != t {
                lines.append(String(t.prefix(300)))
            }
            for c in Self.allChildren(el) { walk(c, depth + 1) }
        }
        walk(root, 0)
        var header = "[page]"
        if let web, let url = Self.string(web, "AXURL") { header += " " + url }
        else if let title = Self.string(window, kAXTitleAttribute) { header += " \"" + title + "\"" }
        if outOfTime { header += " (partial: the app answered slowly)" }
        var out = lines
        if let q = query?.lowercased().trimmingCharacters(in: .whitespaces), !q.isEmpty {
            let lower = lines.map { $0.lowercased() }
            // Whole-query matches when there are any, else any of its words (symbols like $ count).
            var hits = lower.indices.filter { lower[$0].contains(q) }
            if hits.isEmpty {
                let words = q.split(separator: " ").map(String.init).filter { $0.count >= 2 || !$0.allSatisfy(\.isLetter) }
                hits = lower.indices.filter { i in words.contains { lower[i].contains($0) } }
            }
            var keep = IndexSet()
            for i in hits.prefix(40) { keep.insert(integersIn: max(0, i - 1)...min(lines.count - 1, i + 1)) }
            var seen = Set<String>()
            out = keep.map { lines[$0] }.filter { seen.insert($0).inserted }
            header += " — \(hits.count) of \(lines.count) lines match \"\(query ?? "")\" (shown with neighbours)"
        }
        var body = out.joined(separator: "\n")
        let cap = query == nil ? 5000 : 2500
        if body.count > cap { body = String(body.prefix(cap)) + "\n… (truncated)" }
        return header + "\n" + (body.isEmpty ? "(no matching text)" : body)
    }

    /// Finder's desktop: the application's scroll area described "desktop".
    private static func desktopArea(_ app: AXUIElement) -> AXUIElement? {
        children(app).first { el in
            string(el, kAXRoleAttribute) == "AXScrollArea" && string(el, kAXDescriptionAttribute) == "desktop"
        }
    }

    /// Kept inside list rows (everything else in a row is its label).
    private static let rowControlRoles: Set<String> = ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle", "AXLink"]

    /// A row's label from its cells ("Q4 report.pdf · Today at 1:24 PM · 2 KB · PDF document"),
    /// and the file it stands for in Finder.
    private static func rowText(_ row: AXUIElement) -> (String, URL?) {
        var parts: [String] = []
        var file: URL?
        func visit(_ el: AXUIElement, _ depth: Int) {
            guard depth < 3, parts.count < 6 else { return }
            let role = string(el, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" || role == "AXTextField" {
                if let v = string(el, kAXValueAttribute) ?? string(el, kAXTitleAttribute) { parts.append(v) }
                if file == nil { file = fileURL(el) }
                return
            }
            for c in allChildren(el) { visit(c, depth + 1) }
        }
        visit(row, 0)
        let text = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
        return (text.count > 140 ? String(text.prefix(139)) + "…" : text, file)
    }

    private static func isFolder(_ url: URL) -> Bool {
        let resolved = (url as NSURL).filePathURL ?? url
        return (try? resolved.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
    }

    private static func fileURL(_ el: AXUIElement) -> URL? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXURL" as CFString, &ref) == .success, let u = ref as? URL, u.isFileURL else { return nil }
        return u
    }

    private static func isSelected(_ el: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXSelectedAttribute as CFString, &ref)
        return (ref as? Bool) ?? false
    }

    private static func string(_ el: AXUIElement, _ attr: String) -> String? {
        let ref = el.attribute(attr)
        if let s = ref as? String { return s.isEmpty ? nil : s }
        if let u = ref as? URL { return u.absoluteString }
        return nil
    }

    private static func allChildren(_ el: AXUIElement) -> [AXUIElement] { el.children }

    /// Chrome and Electron only build their accessibility tree when asked.
    private func enableEnhancedUI(_ app: AXUIElement, pid: pid_t, bundleID: String) {
        lock.lock(); let done = enhancedPIDs.contains(pid); lock.unlock()
        guard !done else { return }
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser"]
        if chromium.contains(bundleID) {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        lock.lock(); enhancedPIDs.insert(pid); lock.unlock()
    }

    private struct Attrs {
        var role = ""
        var subrole: String?
        var label = ""
        var value: String?
        var frame: CGRect?
        var enabled = true
    }

    /// min/max/value of a slider-like element, and how the app phrases it ("1:20 of 25:31").
    private static func range(_ el: AXUIElement) -> ValueRange? {
        func num(_ a: String) -> Double? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, a as CFString, &ref) == .success else { return nil }
            if let n = ref as? NSNumber { return n.doubleValue }
            if let s = ref as? String { return Double(s) }
            return nil
        }
        let text = string(el, kAXValueDescriptionAttribute)
        if let lo = num(kAXMinValueAttribute), let hi = num(kAXMaxValueAttribute), hi > lo {
            return ValueRange(min: lo, max: hi, value: num(kAXValueAttribute) ?? lo, text: text)
        }
        // Only the phrasing, e.g. "1:20 of 25:31": the range is 0…25:31.
        if let text, let (now, total) = Executor.parseOf(text) { return ValueRange(min: 0, max: total, value: now, text: text) }
        return nil
    }

    nonisolated(unsafe) private static let attributeNames: [CFString] = [
        kAXRoleAttribute as CFString, kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
        kAXValueAttribute as CFString, kAXPositionAttribute as CFString, kAXSizeAttribute as CFString,
        kAXEnabledAttribute as CFString, kAXHelpAttribute as CFString, kAXPlaceholderValueAttribute as CFString,
        kAXSubroleAttribute as CFString,
    ]

    private static func attributes(_ el: AXUIElement) -> Attrs {
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, attributeNames as CFArray, [], &valuesRef) == .success,
              let values = valuesRef as? [AnyObject], values.count == attributeNames.count
        else { return Attrs() }
        func str(_ i: Int) -> String? {
            let v = values[i]
            if let s = v as? String { return s.isEmpty ? nil : s }
            if let n = v as? NSNumber, CFGetTypeID(v) != AXValueGetTypeID() { return n.stringValue }
            return nil
        }
        var a = Attrs()
        a.role = str(0) ?? ""
        let title = str(1), desc = str(2), help = str(7), placeholder = str(8)
        let value = str(3)
        a.label = [title, desc, placeholder, help].compactMap { $0 }.first ?? (a.role == "AXStaticText" ? value ?? "" : "")
        a.label = String(a.label.prefix(120))
        if a.role != "AXStaticText", let value { a.value = String(value.prefix(200)) }
        if CFGetTypeID(values[4]) == AXValueGetTypeID(), CFGetTypeID(values[5]) == AXValueGetTypeID() {
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(values[4] as! AXValue, .cgPoint, &p)
            AXValueGetValue(values[5] as! AXValue, .cgSize, &s)
            a.frame = CGRect(origin: p, size: s)
        }
        if let n = values[6] as? NSNumber { a.enabled = n.boolValue }
        a.subrole = str(9)
        return a
    }

    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        // Prefer visible children for big containers.
        if AXUIElementCopyAttributeValue(el, "AXVisibleChildren" as CFString, &ref) == .success, let arr = ref as? [AXUIElement], !arr.isEmpty {
            return arr
        }
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else { return [] }
        return arr
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        attributes(el).frame
    }
}
