import CoreGraphics
import Foundation
import ParachuteKit

/// The tool schema sent to the model (OpenAI `tools` format).
public enum Tools {
    private static let point = #"{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"},"display":{"type":"integer"}},"required":["x","y"]}"#
    /// Parameters shared by every action tool; their meaning is explained in the system prompt.
    private static let act = #""expect":{"type":"string"}"#

    /// (name, description, properties JSON, required)
    private static let defs: [(String, String?, String, [String])] = [
        ("click", "Click element `id` (preferred), or pixel x,y of screen image `frame` (default: latest full frame). `count: 2` double-clicks (opens files); `modifiers: [\"cmd\"]` ⌘-clicks (adds to a selection), [\"shift\"] extends it.",
         #""id":{"type":"string"},"x":{"type":"number"},"y":{"type":"number"},"frame":{"type":"string"},"display":{"type":"integer"},"button":{"type":"string","enum":["left","right","middle"]},"count":{"type":"integer"},"modifiers":{"type":"array","items":{"type":"string","enum":["cmd","shift","option","ctrl"]}},\#(act)"#, []),
        ("set_value", "Set control `id` to `value` through its UI: a slider or progress bar (\"1:20\", \"30%\", \"12\"), a text field, a checkbox or switch (\"on\"/\"off\").",
         #""id":{"type":"string"},"value":{"type":"string"},\#(act)"#, ["id", "value"]),
        ("select", "Select several items at once (files, list rows): clicks the first, ⌘-clicks the others. Use it before New Folder with Selection, a drag or a menu command on all of them.",
         #""ids":{"type":"array","items":{"type":"string"}},\#(act)"#, ["ids"]),
        ("type_text", "Type into the focused field, or into field `into` (focused first). `submit: true` presses Return after.", #""text":{"type":"string"},"into":{"type":"string"},"submit":{"type":"boolean"},\#(act)"#, ["text"]),
        ("key", "Key combo, e.g. cmd+t, return, esc, space; or several pressed in order, separated by spaces (\"down down return\"). `repeat` presses the whole sequence that many times, quickly. `until`: text that ends the run as soon as it shows on screen (checked here after each sequence; the run also stops if the screen stops changing), so a whole game or list fits in one call.",
         #""combo":{"type":"string"},"repeat":{"type":"integer"},"until":{"type":"string"},\#(act)"#, ["combo"]),
        ("scroll", "Scroll at pixel x,y (of `frame`, default latest full frame) by dy screen pages (fractions ok; >0 down).",
         #""x":{"type":"number"},"y":{"type":"number"},"frame":{"type":"string"},"dx":{"type":"number"},"dy":{"type":"number"},"display":{"type":"integer"},\#(act)"#, ["x", "y", "dy"]),
        ("drag", "Drag from one element to another, between pixel points, or across a bounding box. For one shape, box:[centerX,centerY,width,height] drags from top left to bottom right. Optional polar:[distance,angleDegrees] offsets that center, clockwise from right.",
         #""from":{"type":"string"},"to":{"type":"string"},"from_x":{"type":"number"},"from_y":{"type":"number"},"to_x":{"type":"number"},"to_y":{"type":"number"},"box":{"type":"array","items":{"type":"number"},"minItems":4,"maxItems":4},"polar":{"type":"array","items":{"type":"number"},"minItems":2,"maxItems":2},"display":{"type":"integer"},\#(act)"#,
         []),
        ("open_app", "Launch or activate an app.", #""name":{"type":"string"},\#(act)"#, ["name"]),
        ("open_url", "Go to a web address by typing it in the browser's address bar (current tab; `new_tab: true` only if the user asks), or open it in `app`.", #""url":{"type":"string"},"app":{"type":"string"},"new_tab":{"type":"boolean"},\#(act)"#, ["url"]),
        ("steps", "Several actions in one call, run in order: each starts once the previous one took effect; the rest are skipped if one fails, a dialog appears or an `expect` isn't met. Each item is an action tool's arguments plus `tool`, e.g. [{\"tool\":\"click\",\"id\":\"a12\"},{\"tool\":\"type_text\",\"text\":\"hi\",\"into\":\"a14\",\"submit\":true}]. A last item {\"tool\":\"done\",\"summary\":…} finishes the task if everything before it worked. Use it whenever you can predict more than one action.",
         "", ["steps"]), // Construct the item fields from the available actions in schema(names:).
        ("look", "Get a fresh full screenshot.", #""display":{"type":"integer"}"#, []),
        ("locate", "Find something the UI graph doesn't list (an icon, a control in a picture or video, a spot on a canvas) from a short description, e.g. \"the play icon\". Returns a v id to click, select or drag.", #""what":{"type":"string"}"#, ["what"]),
        ("read_page", "Text of the focused page/document, including off-screen parts. Optional query keeps only matching lines.", #""query":{"type":"string"}"#, []),
        ("say", "Show a short message to the user: an answer, a question or a problem. Never to narrate actions.",
         #""text":{"type":"string"},"at":{"description":"pixel point or element id","anyOf":[\#(point),{"type":"string"}]},"arrow_to":{"description":"pixel point or element id","anyOf":[\#(point),{"type":"string"}]}"#,
         ["text"]),
        ("todo", "Your private checklist for a task with several parts (not shown to the user). Send the whole list whenever it changes. `look_for`: what the item needs on screen (e.g. \"search field\", \"first post about bedtime stories\"); Parachute puts those first in the UI graph. `done` is refused while items are open.",
         #""items":{"type":"array","items":{"type":"object","properties":{"text":{"type":"string"},"done":{"type":"boolean"},"look_for":{"type":"array","items":{"type":"string"}}},"required":["text","done"]}}"#, ["items"]),
        ("ask_user", nil, #""question":{"type":"string"}"#, ["question"]),
        ("done", nil, #""summary":{"type":"string"}"#, ["summary"]),
    ]

    /// Names of all tools, in schema order.
    public static let names: [String] = defs.map(\.0)

    /// The tools array, serialized once and reused byte-for-byte in every request.
    public static let json: String = schema(names: Set(names))

    /// A compact view of the same steps/drag/click grammar for shape editors. The LLM
    /// states every control ID, box and optional offset. One entry is exactly one gesture.
    public static let shapeBatchLimit = 32
    public static let shapeTools = #"""
    [{"type":"function","function":{"name":"steps","description":"Click named controls or drag bounding boxes using the currently selected shape. Do a group of related edits, then inspect the screenshot.","parameters":{"type":"object","required":["steps"],"properties":{"steps":{"type":"array","minItems":1,"maxItems":\#(shapeBatchLimit),"items":{"type":"object","required":["tool"],"properties":{
    "tool":{"type":"string","enum":["click","drag"]},
    "id":{"type":"string","description":"For click: exact tool, style or color ID shown on the screen map."},
    "box":{"type":"array","items":{"type":"number"},"minItems":4,"maxItems":4,"description":"For drag: [centerX,centerY,width,height] of ONE shape in pixels."},
    "polar":{"type":"array","items":{"type":"number"},"minItems":2,"maxItems":2,"description":"Optional [radius,angleDegrees] offset from box center, clockwise from right. Use distinct angles for a radial layout."}
    }}}}}}},
    {"type":"function","function":{"name":"done","description":"Finish after checking the screenshot.","parameters":{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"]}}}]
    """#

    /// Some providers constrain generation to declared fields, even in nested objects.
    /// Keep the discriminator first, followed by the same arguments as the individual tools.
    /// Step and batchIssue still validate the combination before any action can run.
    private static func batchProperties(names: Set<String>) -> String {
        let allowed = stepTools.intersection(names)
        let actions = defs.filter { (allowed.isEmpty ? stepTools : allowed).contains($0.0) }
        var fields: [String: JSONValue] = [:]
        for (_, _, properties, _) in actions {
            guard case .object(let args) = JSONValue.parse("{" + properties + "}") else {
                preconditionFailure("Invalid action schema")
            }
            fields.merge(args) { first, _ in first }
        }
        let tools = JSON.array(actions.map { JSON.quote($0.0) })
        let parameters = JSON.object([("tool", #"{"type":"string","enum":\#(tools)}"#)] +
                                     fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value.text) })
        return #""steps":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"object","properties":\#(parameters),"required":["tool"]}}"#
    }

    /// Constrain a session to a subset of the same tools and argument types.
    public static func schema(names: Set<String>) -> String {
        JSON.array(defs.filter { names.contains($0.0) }.map { name, description, properties, required in
            var function: [(String, String)] = [("name", JSON.quote(name))]
            if let description { function.append(("description", JSON.quote(description))) }
            function.append(("parameters", JSON.object([
                ("type", JSON.quote("object")),
                ("properties", "{" + (name == "steps" ? batchProperties(names: names) : properties) + "}"),
                ("required", JSON.array(required.map(JSON.quote))),
            ])))
            return JSON.object([("type", JSON.quote("function")), ("function", JSON.object(function))])
        })
    }
}

/// An action decided by the model, not yet assigned an id.
///
/// For `click`, `scroll`, `drag` and `moveTo`, the coordinates in `action` are **image pixels of
/// the latest full frame of `display`** (`nil` = main display). Convert them with
/// `request(id:toGlobal:)`.
public struct PlannedAction: Sendable, Equatable {
    public var action: Action
    public var display: DisplayID?
    /// Screen image (`fN` → N) the coordinates refer to; nil = latest full frame of `display`.
    public var frame: UInt64? = nil
    public var expect: String?
    public var label: String
    /// Keys held during a click or drag.
    public var modifiers: [String] = []
    /// A key run stops once this text shows on screen.
    public var until: String? = nil

    public var usesImageCoordinates: Bool {
        switch action {
        case .click, .scroll, .drag, .moveTo: true
        default: false
        }
    }

    /// Builds the `ActionRequest`, converting image pixels to global points with `toGlobal`
    /// (display, frame, image point).
    public func request(id: UInt64, toGlobal: (DisplayID?, UInt64?, CGPoint) -> CGPoint) -> ActionRequest {
        let d = display, f = frame
        func g(_ x: Double, _ y: Double) -> CGPoint { toGlobal(d, f, CGPoint(x: x, y: y)) }
        let converted: Action
        switch action {
        case let .click(x, y, button, count):
            let p = g(x, y); converted = .click(x: p.x, y: p.y, button: button, count: count)
        case let .moveTo(x, y):
            let p = g(x, y); converted = .moveTo(x: p.x, y: p.y)
        case let .scroll(x, y, dx, dy):
            let p = g(x, y); converted = .scroll(x: p.x, y: p.y, dx: dx, dy: dy)
        case let .drag(fx, fy, tx, ty):
            let a = g(fx, fy), b = g(tx, ty)
            converted = .drag(fromX: a.x, fromY: a.y, toX: b.x, toY: b.y)
        default:
            converted = action
        }
        return ActionRequest(id: id, action: converted, expect: expect, label: label, modifiers: modifiers, until: until)
    }
}

/// Where a message or arrow points.
public enum Anchor: Sendable, Equatable {
    /// Image pixels of the latest full frame of `display`.
    case point(CGPoint, display: DisplayID?)
    /// An element id (`a12`, `v3`); resolve to its frame.
    case element(String)
}

/// Something to show rather than do: a message, optionally pointing at a place on screen.
public enum OverlayIntent: Sendable, Equatable {
    case say(text: String, at: Anchor?, arrowTo: Anchor?)
}

public enum StepError: Error, Sendable, Equatable {
    case unknownTool(String)
    case invalidJSON(tool: String)
    case field(tool: String, field: String)
}

/// One line of the model's private checklist.
public struct TodoItem: Sendable, Equatable {
    public var text: String
    public var done: Bool
    /// What the item needs on screen; drives which parts of the UI graph come first.
    public var lookFor: [String]
    public init(text: String, done: Bool, lookFor: [String] = []) { self.text = text; self.done = done; self.lookFor = lookFor }
}

/// One executable step decoded from a tool call.
public enum Step: Sendable, Equatable {
    case act(callID: String, PlannedAction)
    case overlay(callID: String, OverlayIntent)
    case look(callID: String, display: DisplayID?, full: Bool)
    case locate(callID: String, what: String)
    case read(callID: String, query: String?)
    case askUser(callID: String, question: String)
    case todo(callID: String, [TodoItem])
    case done(callID: String, summary: String)

    public var callID: String {
        switch self {
        case .act(let id, _), .overlay(let id, _), .look(let id, _, _), .locate(let id, _), .read(let id, _), .askUser(let id, _), .todo(let id, _), .done(let id, _): id
        }
    }

    /// Decodes a tool call. Lenient about numbers sent as strings.
    public init(_ call: ToolCall) throws(StepError) {
        let a = call.args
        let tool = call.name
        guard a.isObject else { throw .invalidJSON(tool: tool) }
        let id = call.callID
        func str(_ f: String) -> String? {
            switch a[f] {
            case .string(let s): s
            case .number(let n): Int(exactly: n).map(String.init) ?? String(n)
            default: nil
            }
        }
        func reqStr(_ f: String) throws(StepError) -> String {
            guard let s = str(f), !s.isEmpty else { throw .field(tool: tool, field: f) }
            return s
        }
        func num(_ f: String) -> Double? { a[f].flatMap(Self.number) }
        func reqNum(_ f: String) throws(StepError) -> Double {
            guard let n = num(f) else { throw .field(tool: tool, field: f) }
            return n
        }
        let display = num("display").flatMap { DisplayID(exactly: $0) }
        if a["display"] != nil && display == nil { throw .field(tool: tool, field: "display") }
        let frame: UInt64? = str("frame").flatMap { UInt64($0.trimmingCharacters(in: CharacterSet(charactersIn: "fF# "))) }
        if a["frame"] != nil && frame == nil { throw .field(tool: tool, field: "frame") }
        if tool == "click" {
            if a["id"] != nil {
                guard let raw = str("id"), !raw.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).isEmpty,
                      a["x"] == nil, a["y"] == nil else { throw .field(tool: tool, field: "id") }
            }
            if a["count"] != nil {
                guard let n = num("count"), (1...3).contains(n), n.rounded() == n else { throw .field(tool: tool, field: "count") }
            }
            if a["button"] != nil, MouseButton(rawValue: str("button") ?? "") == nil { throw .field(tool: tool, field: "button") }
        }
        if a["modifiers"] != nil {
            guard tool == "click" || tool == "drag" else { throw .field(tool: tool, field: "modifiers") }
            let names: [String]
            switch a["modifiers"] {
            case .array(let keys): names = keys.map { $0.stringValue?.lowercased() ?? "" }
            case .string(let raw): names = raw.lowercased().split(whereSeparator: { "+, ".contains($0) }).map(String.init)
            default: throw .field(tool: tool, field: "modifiers")
            }
            guard names.allSatisfy({ ["cmd", "command", "ctrl", "control", "option", "alt", "shift", "fn"].contains($0) }) else {
                throw .field(tool: tool, field: "modifiers")
            }
        }
        func act(_ action: Action, _ defaultLabel: String) -> Step {
            let label = str("label").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? defaultLabel
            let expect = str("expect").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            var plan = PlannedAction(action: action, display: display, expect: expect, label: label)
            plan.frame = frame
            if case .array(let keys)? = a["modifiers"] {
                plan.modifiers = keys.compactMap { if case .string(let k) = $0 { k.lowercased() } else { nil } }
            } else if let k = str("modifiers") {
                plan.modifiers = k.lowercased().split(whereSeparator: { "+, ".contains($0) }).map(String.init)
            }
            return .act(callID: id, plan)
        }
        switch tool {
        case "click" where str("id") != nil && num("x") == nil:
            var pid = str("id") ?? ""
            if pid.hasPrefix("#") { pid.removeFirst() }
            let count = num("count").map { Int(min(3, max(1, $0))) } ?? 1
            let button = MouseButton(rawValue: str("button") ?? "left") ?? .left
            let plain = count == 1 && button == .left && a["modifiers"] == nil
            // A plain click presses the element; anything else is a real pointer click on it.
            self = act(plain ? .press(id: pid) : .clickElement(id: pid, button: button, count: count), "Clicking")
        case "set_value":
            var pid = try reqStr("id")
            if pid.hasPrefix("#") { pid.removeFirst() }
            guard let value = str("value") else { throw .field(tool: tool, field: "value") }
            self = act(.setValue(id: pid, value: value), "Setting")
        case "click":
            let button: MouseButton = switch str("button") {
            case "right": .right
            case "middle": .middle
            default: .left
            }
            let count = num("count").map { Int(min(3, max(1, $0))) } ?? 1
            self = act(.click(x: try reqNum("x"), y: try reqNum("y"), button: button, count: count), "Clicking")
        case "select":
            guard case .array(let items)? = a["ids"] else { throw .field(tool: tool, field: "ids") }
            let ids = items.compactMap { if case .string(let s) = $0 { s.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) } else { nil } }
            guard !ids.isEmpty, ids.count == items.count, ids.allSatisfy({ !$0.isEmpty }), Set(ids).count == ids.count else { throw .field(tool: tool, field: "ids") }
            self = act(.select(ids: ids), "Selecting")
        case "type_text":
            guard let text = str("text") else { throw .field(tool: tool, field: "text") }
            var into = str("into")
            if into?.hasPrefix("#") == true { into?.removeFirst() }
            if a["into"] != nil && (into ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw .field(tool: tool, field: "into") }
            let submit: Bool = switch a["submit"] {
            case .bool(let b): b
            case .string(let s): s.lowercased() == "true"
            default: false
            }
            self = act(.type(text: text, into: into?.isEmpty == true ? nil : into, submit: submit), "Typing")
        case "key":
            let until = str("until").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            var step = act(.key(combo: Self.keySequence(try reqStr("combo"), repeat: num("repeat"), max: until == nil ? Self.maxKeys : Self.maxKeysUntil)), "Pressing keys")
            if case .act(let id, var plan) = step, let until { plan.until = until; step = .act(callID: id, plan) }
            self = step
        case "scroll":
            let dx = num("dx"), dy = num("dy")
            guard (a["dx"] == nil || dx != nil), (a["dy"] == nil || dy != nil),
                  abs(dx ?? 0) <= 10, abs(dy ?? 0) <= 10, dx ?? 0 != 0 || dy ?? 0 != 0 else {
                throw .field(tool: tool, field: "scroll distance (up to 10 pages)")
            }
            self = act(.scroll(x: try reqNum("x"), y: try reqNum("y"), dx: dx ?? 0, dy: dy ?? 0), "Scrolling")
        case "drag" where a["box"] != nil || a["polar"] != nil:
            guard ["from", "to", "from_x", "from_y", "to_x", "to_y"].allSatisfy({ a[$0] == nil }),
                  case .array(let items)? = a["box"], items.count == 4,
                  var cx = Self.number(items[0]), var cy = Self.number(items[1]),
                  let w = Self.number(items[2]), let h = Self.number(items[3]),
                  w >= 1, h >= 1 else { throw .field(tool: tool, field: "box") }
            if let offset = a["polar"] {
                guard case let .array(values) = offset, values.count == 2,
                      let distance = Self.number(values[0]), (0...65536).contains(distance),
                      let angle = Self.number(values[1]), abs(angle) <= 360 else { throw .field(tool: tool, field: "polar") }
                let radians = angle * .pi / 180
                cx += (distance * cos(radians)).rounded()
                cy += (distance * sin(radians)).rounded()
            }
            guard cx >= w/2, cy >= h/2, cx + w/2 <= 65536, cy + h/2 <= 65536 else {
                throw .field(tool: tool, field: "box")
            }
            self = act(.drag(fromX: cx-w/2, fromY: cy-h/2, toX: cx+w/2, toY: cy+h/2), "Dragging")
        case "drag" where str("from") != nil && str("to") != nil:
            self = act(.dragElements(from: str("from")!.trimmingCharacters(in: CharacterSet(charactersIn: "# ")),
                                     to: str("to")!.trimmingCharacters(in: CharacterSet(charactersIn: "# "))), "Dragging")
        case "drag":
            self = act(.drag(fromX: try reqNum("from_x"), fromY: try reqNum("from_y"),
                             toX: try reqNum("to_x"), toY: try reqNum("to_y")), "Dragging")
        case "open_app":
            let name = try reqStr("name")
            self = act(.openApp(name: name), "Opening \(name)")
        case "open_url":
            let url = try reqStr("url")
            guard Tools.webURL(url) != nil else { throw .field(tool: tool, field: "url") }
            let newTab: Bool = switch a["new_tab"] {
            case .bool(let b): b
            case .string(let s): s.lowercased() == "true"
            default: false
            }
            self = act(.openURL(url: url, app: str("app"), newTab: newTab), "Opening link")
        case "look":
            self = .look(callID: id, display: display, full: true)
        case "locate":
            self = .locate(callID: id, what: try reqStr("what"))
        case "read_page":
            self = .read(callID: id, query: str("query").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
        case "say":
            self = .overlay(callID: id, .say(text: try reqStr("text"), at: Self.anchor(a["at"]), arrowTo: Self.anchor(a["arrow_to"])))
        case "ask_user":
            self = .askUser(callID: id, question: try reqStr("question"))
        case "todo":
            guard case .array(let items)? = a["items"] else { throw .field(tool: tool, field: "items") }
            self = .todo(callID: id, items.compactMap { item in
                guard case .string(let text)? = item["text"] else { return nil }
                let done: Bool = switch item["done"] {
                case .bool(let b)?: b
                case .string(let s)?: s.lowercased() == "true"
                default: false
                }
                var lookFor: [String] = []
                if case .array(let l)? = item["look_for"] { lookFor = l.compactMap { if case .string(let s) = $0 { s } else { nil } } }
                return TodoItem(text: text, done: done, lookFor: lookFor)
            })
        case "done":
            self = .done(callID: id, summary: str("summary") ?? "")
        default:
            throw .unknownTool(tool)
        }
    }

    /// Most keys one `key` call may press; with `until`, which ends the run early, more.
    public static let maxKeys = 200
    public static let maxKeysUntil = 2000

    /// The keys of a `key` call as one space-separated sequence: "cmd + t" → "cmd+t", commas as
    /// spaces, a trailing "x10" (or `repeat`) repeating the whole sequence, capped at `maxKeys`.
    static func keySequence(_ combo: String, repeat count: Double?, max cap: Int = maxKeys) -> String {
        let joined = combo.replacingOccurrences(of: #"\s*\+\s*"#, with: "+", options: .regularExpression)
            .replacingOccurrences(of: ",", with: " ")
        var keys = joined.split(whereSeparator: \.isWhitespace).map(String.init)
        var times = count.map { Int(min(Double(cap), max(1, $0))) } ?? 1
        if keys.count > 1, let last = keys.last, let n = Int(last.drop(while: { "x×".contains($0) })), "x×".contains(last.first!) {
            keys.removeLast()
            times = max(times, n)
        }
        let all = repeatElement(keys, count: min(times, cap)).joined()
        return all.prefix(cap).joined(separator: " ")
    }

    private static func number(_ v: JSONValue) -> Double? {
        let n: Double? = switch v {
        case .number(let n): n
        case .string(let s): Double(s.trimmingCharacters(in: .whitespaces))
        default: nil
        }
        return n.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func anchor(_ v: JSONValue?) -> Anchor? {
        switch v {
        case .string(let raw):
            var s = raw.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { return nil }
            if s.hasPrefix("#") { s.removeFirst() }
            // Tolerate "x,y" strings.
            let parts = s.split(separator: ",")
            if parts.count == 2, let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                return .point(CGPoint(x: x, y: y), display: nil)
            }
            return .element(s)
        case .object:
            if case .string(var id)? = v?["element_id"] ?? v?["id"] {
                if id.hasPrefix("#") { id.removeFirst() }
                return .element(id)
            }
            guard let x = v?["x"].flatMap(number), let y = v?["y"].flatMap(number) else { return nil }
            return .point(CGPoint(x: x, y: y), display: v?["display"].flatMap(number).flatMap { DisplayID(exactly: $0) })
        default:
            return nil
        }
    }
}

extension Tools {
    /// Only navigation that the address bar can perform on a website.
    public static func webURL(_ raw: String) -> URL? {
        guard !raw.isEmpty, raw.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: raw.contains("://") ? raw : "https://" + raw),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// Validate an entire `steps` call before allowing any side effects. Live target and
    /// focus checks still run immediately before each action, as the UI can change between steps.
    public static func batchIssue(_ parts: [ToolCall], validate: (PlannedAction) -> String? = { _ in nil }) -> String? {
        guard (1...64).contains(parts.count) else { return "Expected 1–64 actions in steps." }
        for (index, part) in parts.enumerated() {
            let prefix = "Action \(index+1): "
            do {
                switch try Step(part) {
                case .act(_, let plan):
                    if let problem = validate(plan) { return prefix + problem }
                case .done where index == parts.count-1: break
                default: return prefix + "Only actions and a final done are allowed."
                }
            } catch { return prefix + "Invalid fields for \(part.name.prefix(32))." }
        }
        return nil
    }

    /// Actions `steps` may carry.
    public static let stepTools: Set<String> = ["click", "set_value", "select", "type_text", "key", "scroll", "drag", "open_app", "open_url", "done"]

    /// The actions inside a `steps` call, as calls of their own (ids `<call>#1`, `<call>#2`…), or nil
    /// for any other call. Items naming another tool become calls that fail when parsed.
    public static func expandSteps(_ call: ToolCall) -> [ToolCall]? {
        guard call.name == "steps" else { return nil }
        guard case .array(let items)? = call.args["steps"] else { return [] }
        return items.enumerated().map { i, item in
            var args: [String: JSONValue] = [:]
            if case .object(let o) = item { args = o }
            let tool = args.removeValue(forKey: "tool")?.stringValue ?? "?"
            let value = JSONValue.object(args)
            return ToolCall(index: call.index, callID: "\(call.callID)#\(i + 1)",
                            name: stepTools.contains(tool) ? tool : "steps:" + tool, args: value, rawArgs: value.text)
        }
    }
}
