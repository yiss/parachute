import CoreGraphics
import Foundation

// Shared types for every Parachute module.
//
// Coordinate conventions:
// - Global points: macOS global display space (Quartz/CG), origin at the top-left of the main
//   display, y grows downwards. CGEvent and AX use this space.
// - Image pixels: pixel space of a keyframe image sent to a model (per display, possibly
//   downscaled). The engine converts image pixels to global points.

public typealias DisplayID = CGDirectDisplayID

public struct DisplayInfo: Codable, Sendable, Equatable {
    public var id: DisplayID
    /// Global points.
    public var frame: CGRect
    public var scale: Double
    public var isMain: Bool

    public init(id: DisplayID, frame: CGRect, scale: Double, isMain: Bool) {
        self.id = id; self.frame = frame; self.scale = scale; self.isMain = isMain
    }
}

public struct WindowInfo: Codable, Sendable, Equatable {
    public var windowID: UInt32
    public var pid: Int32
    public var app: String
    public var title: String
    public var frame: CGRect
    /// 0 = frontmost.
    public var z: Int
    public var display: DisplayID
    public var focused: Bool

    public init(windowID: UInt32, pid: Int32, app: String, title: String, frame: CGRect, z: Int, display: DisplayID, focused: Bool) {
        self.windowID = windowID; self.pid = pid; self.app = app; self.title = title
        self.frame = frame; self.z = z; self.display = display; self.focused = focused
    }
}

/// A node of the UI graph: an interactive element, or a container that groups them (toolbar, web
/// page, dialog, list, landmark, named group). AX elements get ids like `a12`; visual-only
/// elements (d1 boxes, OCR) get ids like `v3`.
public struct UIElementInfo: Codable, Sendable, Equatable {
    public var id: String
    public var role: String
    public var label: String
    public var value: String?
    /// Global points.
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool
    /// Nesting level in the graph (0 = directly in the window).
    public var depth: Int = 0
    /// A grouping node (not itself a control).
    public var container: Bool = false
    /// Sliders, progress bars, steppers: their range and position.
    public var range: ValueRange? = nil

    /// AX checkboxes and model requests can express the same state in different ways.
    /// An unknown or mixed value must never be treated as off.
    public static func checkedState(_ value: String?) -> Bool? {
        switch value?.lowercased() {
        case "1", "true", "on", "checked", "selected": true
        case "0", "false", "off", "unchecked": false
        default: nil
        }
    }

    public init(id: String, role: String, label: String, value: String?, frame: CGRect, enabled: Bool, focused: Bool,
                depth: Int = 0, container: Bool = false, range: ValueRange? = nil) {
        self.id = id; self.role = role; self.label = label; self.value = value
        self.frame = frame; self.enabled = enabled; self.focused = focused
        self.depth = depth; self.container = container; self.range = range
    }
}

/// Where a slider-like control sits: `value` in `min...max`, and how the app phrases it
/// (e.g. "1:20 of 25:31").
public struct ValueRange: Codable, Sendable, Equatable {
    public var min: Double
    public var max: Double
    public var value: Double
    public var text: String?

    public init(min: Double, max: Double, value: Double, text: String? = nil) {
        self.min = min; self.max = max; self.value = value; self.text = text
    }
}

public struct AXSnapshot: Codable, Sendable, Equatable {
    /// Session-local accessibility window identity, including same-title windows.
    public var windowID: String? = nil
    public var timestamp: Date
    public var app: String
    public var bundleID: String
    public var pid: Int32
    public var windowTitle: String
    public var windowFrame: CGRect
    public var elements: [UIElementInfo]
    public var truncated: Bool
    /// Address of the web page in the window (browsers and web views).
    public var url: String?

    public init(timestamp: Date, app: String, bundleID: String, pid: Int32, windowTitle: String,
                windowFrame: CGRect, elements: [UIElementInfo], truncated: Bool, url: String? = nil) {
        self.timestamp = timestamp; self.app = app; self.bundleID = bundleID; self.pid = pid
        self.windowTitle = windowTitle; self.windowFrame = windowFrame; self.elements = elements; self.truncated = truncated
        self.url = url
    }
}

public enum MouseButton: String, Codable, Sendable {
    case left, right, middle
}

/// Something the agent does to the user's apps. Coordinates are global points.
public enum Action: Codable, Sendable, Equatable {
    /// Clicks an element by id: an accessibility press when it has one, else a pointer click at its
    /// centre.
    case press(id: String)
    /// Sets a control to a value through its UI: a slider or progress bar ("1:20", "30%", "12"),
    /// a text field, a checkbox or switch.
    case setValue(id: String, value: String)
    case click(x: Double, y: Double, button: MouseButton, count: Int)
    /// A pointer click on an element's centre: double clicks (open), right clicks, and clicks with
    /// modifier keys (⌘-click adds to a selection).
    case clickElement(id: String, button: MouseButton, count: Int)
    /// Selects several items (files, rows) at once: a click on the first, ⌘-clicks on the rest.
    case select(ids: [String])
    case moveTo(x: Double, y: Double)
    /// Types `text` into the focused field, or into element `into` (focused first); `submit`
    /// presses Return after.
    case type(text: String, into: String? = nil, submit: Bool = false)
    /// Key combo such as "cmd+shift+t", "return", "esc".
    case key(combo: String)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    /// Drags one element onto another (a file onto a folder: every selected file moves with it).
    case dragElements(from: String, to: String)
    case openApp(name: String)
    /// Opens a URL (in `app` if given). With a browser in front, it replaces the page in the
    /// current tab unless `newTab`.
    case openURL(url: String, app: String? = nil, newTab: Bool = false)
}

public struct ActionRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt64
    public var action: Action
    /// The visible outcome the step should have; checked on screen before the batch goes on.
    public var expect: String?
    /// What the HUD shows while the step runs ("Opening Safari").
    public var label: String
    /// Keys held during a click or drag: "cmd", "shift", "option", "ctrl".
    public var modifiers: [String]
    /// For a repeated key sequence: text whose appearance on screen ends the repetition.
    public var until: String?

    public init(id: UInt64, action: Action, expect: String? = nil, label: String = "", modifiers: [String] = [], until: String? = nil) {
        self.id = id; self.action = action; self.expect = expect; self.label = label
        self.modifiers = modifiers
        self.until = until
    }
}

public struct ActionResult: Codable, Sendable, Equatable {
    public var id: UInt64
    public var ok: Bool
    public var detail: String

    public init(id: UInt64, ok: Bool, detail: String) {
        self.id = id; self.ok = ok; self.detail = detail
    }
}

public enum StepState: String, Codable, Sendable {
    case running, done, failed
}

/// Overlay instructions. These have no side effects on the user's apps. Points are global.
public enum OverlayCommand: Sendable, Equatable {
    /// An answer or a question for the HUD card, streamed in pieces.
    case bubbleBegin(id: UInt32)
    case bubbleDelta(id: UInt32, text: String)
    case bubbleEnd(id: UInt32)
    case arrow(bubbleID: UInt32, to: CGPoint)
    case highlight(CGRect)
    case clear
    /// Progress of one action; the HUD card shows the running one.
    case step(id: UInt64, label: String, state: StepState)
}

/// Visual events produced by the vision pipeline. Rects are in source-frame pixels of that display.
public enum VisionEvent: Sendable, Equatable {
    case changed(display: DisplayID, time: Double, rects: [CGRect], areaFraction: Double)
    /// A region scrolled by `dy` pixels (positive = content moved up).
    case scrolled(display: DisplayID, time: Double, rect: CGRect, dy: Double)
    /// A new compact region appeared (sheet, menu, popover, toast).
    case appeared(display: DisplayID, time: Double, rect: CGRect)
    /// A region keeps changing (video, spinner, animation) and is suppressed.
    case live(display: DisplayID, time: Double, rect: CGRect)
    case settled(display: DisplayID, time: Double)
    case keyframe(display: DisplayID, time: Double, keyframeID: UInt64, full: Bool)
}

/// Host time in seconds (same clock as CMClockGetHostTimeClock / ScreenCaptureKit PTS).
public enum HostClock {
    public static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }
}
