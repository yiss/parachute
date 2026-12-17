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
        ("key", "Key combo, e.g. cmd+t, return, esc, space.", #""combo":{"type":"string"},\#(act)"#, ["combo"]),
        ("scroll", "Scroll at pixel x,y (of `frame`, default latest full frame) by dy screen pages (fractions ok; >0 down).",
         #""x":{"type":"number"},"y":{"type":"number"},"frame":{"type":"string"},"dx":{"type":"number"},"dy":{"type":"number"},"display":{"type":"integer"},\#(act)"#, ["x", "y", "dy"]),
        ("drag", "Drag element `from` onto element `to` (e.g. a file onto a folder; all selected files move with it), or between pixel points.",
         #""from":{"type":"string"},"to":{"type":"string"},"from_x":{"type":"number"},"from_y":{"type":"number"},"to_x":{"type":"number"},"to_y":{"type":"number"},"display":{"type":"integer"},\#(act)"#,
         []),
        ("open_app", "Launch or activate an app.", #""name":{"type":"string"},\#(act)"#, ["name"]),
        ("open_url", "Go to a web address by typing it in the browser's address bar (current tab; `new_tab: true` only if the user asks), or open it in `app`.", #""url":{"type":"string"},"app":{"type":"string"},"new_tab":{"type":"boolean"},\#(act)"#, ["url"]),
        ("steps", "Several actions in one call, run in order: each starts once the previous one took effect; the rest are skipped if one fails, a dialog appears or an `expect` isn't met. Each item is an action tool's arguments plus `tool`, e.g. [{\"tool\":\"click\",\"id\":\"a12\"},{\"tool\":\"type_text\",\"text\":\"hi\",\"into\":\"a14\",\"submit\":true}]. A last item {\"tool\":\"done\",\"summary\":…} finishes the task if everything before it worked. Use it whenever you can predict more than one action.",
         #""steps":{"type":"array","items":{"type":"object","properties":{"tool":{"type":"string","enum":["click","set_value","select","type_text","key","scroll","drag","open_app","open_url","done"]}},"required":["tool"]}}"#, ["steps"]),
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
    public static let json: String = JSON.array(defs.map { name, description, properties, required in
        var function: [(String, String)] = [("name", JSON.quote(name))]
        if let description { function.append(("description", JSON.quote(description))) }
        function.append(("parameters", JSON.object([
            ("type", JSON.quote("object")),
            ("properties", "{" + properties + "}"),
            ("required", JSON.array(required.map(JSON.quote))),
        ])))
        return JSON.object([("type", JSON.quote("function")), ("function", JSON.object(function))])
    })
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
        return ActionRequest(id: id, action: converted, expect: expect, label: label, modifiers: modifiers)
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
            case .number(let n): n == n.rounded() ? String(Int(n)) : String(n)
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
        let display = num("display").map { DisplayID($0) }
        let frame: UInt64? = str("frame").flatMap { UInt64($0.trimmingCharacters(in: CharacterSet(charactersIn: "fF# "))) }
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
            let button: MouseButton = str("button") == "right" ? .right : .left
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
            guard !ids.isEmpty else { throw .field(tool: tool, field: "ids") }
            self = act(.select(ids: ids), "Selecting")
        case "type_text":
            guard let text = str("text") else { throw .field(tool: tool, field: "text") }
            var into = str("into")
            if into?.hasPrefix("#") == true { into?.removeFirst() }
            let submit: Bool = switch a["submit"] {
            case .bool(let b): b
            case .string(let s): s.lowercased() == "true"
            default: false
            }
            self = act(.type(text: text, into: into?.isEmpty == true ? nil : into, submit: submit), "Typing")
        case "key":
            self = act(.key(combo: try reqStr("combo")), "Pressing keys")
        case "scroll":
            self = act(.scroll(x: try reqNum("x"), y: try reqNum("y"), dx: num("dx") ?? 0, dy: num("dy") ?? 0), "Scrolling")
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
            let newTab: Bool = switch a["new_tab"] {
            case .bool(let b): b
            case .string(let s): s.lowercased() == "true"
            default: false
            }
            self = act(.openURL(url: try reqStr("url"), app: str("app"), newTab: newTab), "Opening link")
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
            return .point(CGPoint(x: x, y: y), display: v?["display"].flatMap(number).map { DisplayID($0) })
        default:
            return nil
        }
    }
}

extension Tools {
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
