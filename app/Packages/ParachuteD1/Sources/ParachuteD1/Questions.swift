/// The questions Parachute asks the d1 model (keep in sync with `sidecars/d1/bench.py`, which
/// measures them).
public enum D1Questions {
    public static let screenKinds: [String: String] = [
        "browser": "A web browser showing a web page",
        "editor": "A text, document or code editor",
        "chat": "A chat or messaging app",
        "mail": "An email client",
        "calendar": "A calendar app",
        "media": "A photo, video, music or media app",
        "settings": "System settings or an app's preferences",
        "file_manager": "A file manager such as Finder",
        "terminal": "A terminal or command line",
        "other": "Something else",
    ]

    /// Per keyframe: `modal_open`, `loading`, `error_visible` (noul) and `screen_kind` (choice).
    public static let flags: [String: D1Question] = [
        "modal_open": .noul("Is a modal dialog, sheet, menu or popover open?"),
        "loading": .noul("Is something still loading, such as a spinner or a progress bar?"),
        "error_visible": .noul("Is an error message or error page visible?"),
        "screen_kind": .choice("What is the frontmost app or screen?", criteria: screenKinds),
    ]

    /// The flags plus `expectation_met` for the current action's postcondition (e.g. "Did a 'Save As'
    /// sheet appear?"), all in one pass.
    public static func keyframe(expect: String?) -> [String: D1Question] {
        var q = flags
        if let expect { q["expectation_met"] = .noul(expect) }
        return q
    }

    /// Over a transcript: `intent` (choice), `command_complete` and `needs_screen` (noul). Option
    /// descriptions are kept short on purpose: every token costs ~0.5 ms here.
    public static let intent: [String: D1Question] = [
        "intent": .choice(
            "What is the user doing?",
            criteria: [
                "command": "Giving a command",
                "correction": "Correcting an earlier request",
                "stop": "Telling it to stop or wait",
                "question": "Asking a question",
                "chitchat": "Small talk or thanks",
            ]),
        "command_complete": .noul("Is the utterance finished?"),
        "needs_screen": .noul("Does it need the screen?"),
    ]

    /// Grounding: "Where is the Send button?" (needs the mlx backend and a ~1280 px picture).
    public static func locate(_ what: String) -> [String: D1Question] {
        ["target": .box("Where is \(what)?")]
    }
}
