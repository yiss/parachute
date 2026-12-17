import Foundation
import ImageIO
import ParachuteKit

/// A JPEG (or PNG) to show the model.
public struct ScreenImage: Sendable, Equatable {
    public let jpeg: Data
    /// Pixel size (read from the image header; 0 if unknown).
    public let width: Int
    public let height: Int
    /// Ask the API to downscale to 512×512 (`detail: "low"`). Ignored for uploaded files.
    public var lowDetail = false
    /// Set after `LLM.uploadImage`: requests then reference the file instead of inlining base64,
    /// which makes them much smaller and faster.
    public var fileID: String?
    /// Caller's id for the image (e.g. the keyframe id), so an inline image already in the history
    /// can later be swapped for its uploaded file with `Conversation.bindFile`.
    public var key: UInt64?

    public init(jpeg: Data) {
        self.jpeg = jpeg
        if let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            width = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            height = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        } else {
            width = 0; height = 0
        }
    }

    public init(jpeg: Data, width: Int, height: Int) {
        self.jpeg = jpeg; self.width = width; self.height = height
    }

    public func withFileID(_ id: String) -> ScreenImage {
        var c = self; c.fileID = id; return c
    }

    public func withKey(_ key: UInt64?) -> ScreenImage {
        var c = self; c.key = key; return c
    }

    /// Estimated prompt tokens. Measured on DeepSeek (Dec 2026): ~1 token per 40×40 px patch plus
    /// ~3, after rescaling to between ~544² px and 1024 patches (640×360 → 193, 1280×720 → 579,
    /// 1920×1080 → 969).
    public var estimatedTokens: Int {
        let patch = 40.0 * 40.0, minPx = 544.0 * 544.0, maxPx = 1024 * patch
        let low = lowDetail && fileID == nil
        guard width > 0, height > 0 else { return low ? 190 : 1024 }
        let px = low ? 512.0 * 512.0 : Double(width) * Double(height)
        return Int((min(max(px, minPx), maxPx) / patch).rounded(.up)) + 3
    }

    var mimeType: String {
        jpeg.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
    }

    /// The content part referencing this image (base64 is computed here, once per append).
    func contentPart() -> String {
        if let fileID {
            return JSON.object([("type", JSON.quote("file")), ("file_id", JSON.quote(fileID))])
        }
        var url: [(String, String)] = [("url", "\"data:\(mimeType);base64,\(jpeg.base64EncodedString())\"")]
        if lowDetail { url.append(("detail", JSON.quote("low"))) }
        return JSON.object([("type", JSON.quote("image_url")), ("image_url", JSON.object(url))])
    }
}

/// When to roll over to a fresh, compact prefix.
public struct EpochPolicy: Sendable {
    public var maxImages: Int
    public var maxTokens: Int
    public init(maxImages: Int = 30, maxTokens: Int = 60_000) {
        self.maxImages = maxImages; self.maxTokens = maxTokens
    }
}

public enum ConversationError: Error, Sendable, Equatable {
    case unknownCallID(String)
}

/// The append-only, cache-friendly conversation ("visual timeline").
///
/// Every entry is rendered to its JSON message once, when appended, and never changes (except
/// `bindFile`, which swaps an inline image for the same image's file — token-identical). Requests
/// concatenate the rendered messages, so the history only ever grows at the end — what DeepSeek's
/// prefix cache needs.
/// A value type: copies are cheap (shared storage) and can be extended independently, e.g. for
/// speculative requests.
public struct Conversation: Sendable {
    struct Message: Sendable {
        var json: String
        let tokens: Int
        let images: Int
        /// Inline image part (and its key) that `bindFile` may swap for a file reference.
        var inline: (key: UInt64, part: String)? = nil
        /// Text-only form kept when the history is compacted (nil: keep as is).
        var compact: (json: String, tokens: Int)? = nil
        var role: Role = .user
    }

    enum Role: Sendable { case system, user, assistant, tool }

    /// Placeholder result rendered for tool calls without a result when a request is built.
    public static let interruptedResult = "(not executed: interrupted)"
    /// Result for the rest of a batch after a step failed or the batch was stopped.
    public static let notExecuted = "(not executed: an earlier step failed or the batch was stopped)"

    public let toolsJSON: String
    /// `messages[0]` is the system prompt.
    private var messages: [Message]
    /// Call ids of the last assistant turn still waiting for a result.
    public private(set) var pendingCalls: [String] = []
    /// User-side entries that arrived while tool results were pending.
    private var queued: [Message] = []
    /// Incremented by `startEpoch`.
    public private(set) var epoch = 0
    /// (message count, measured prompt tokens) from the last response, for estimates.
    private var calibration: (count: Int, tokens: Int)?

    public init(systemPrompt: String = Prompt.system, toolsJSON: String = Tools.json) {
        self.toolsJSON = toolsJSON
        let sys = JSON.object([("role", JSON.quote("system")), ("content", JSON.quote(systemPrompt))])
        messages = [Message(json: sys, tokens: Self.textTokens(systemPrompt) + Self.textTokens(toolsJSON), images: 0, role: .system)]
    }

    /// Committed messages including the system prompt.
    public var count: Int { messages.count }
    public var isEmpty: Bool { messages.count <= 1 }
    public var imageCount: Int { (messages + queued).reduce(0) { $0 + $1.images } }

    /// Estimated prompt tokens; uses the last measured usage when available.
    public var estimatedTokens: Int {
        let queuedTokens = queued.reduce(0) { $0 + $1.tokens }
        if let c = calibration, c.count <= messages.count {
            return c.tokens + messages[c.count...].reduce(0) { $0 + $1.tokens } + queuedTokens
        }
        return messages.reduce(0) { $0 + $1.tokens } + queuedTokens
    }

    public func needsNewEpoch(_ policy: EpochPolicy = EpochPolicy()) -> Bool {
        imageCount > policy.maxImages || estimatedTokens > policy.maxTokens
    }

    static func textTokens(_ s: String) -> Int {
        Int((Double(s.count) / 3.5).rounded(.up)) + 4
    }

    private mutating func appendUserSide(_ m: Message) {
        if pendingCalls.isEmpty { messages.append(m) } else { queued.append(m) }
    }

    private static func userText(_ text: String) -> Message {
        var m = Message(json: JSON.object([("role", JSON.quote("user")), ("content", JSON.quote(text))]),
                        tokens: textTokens(text), images: 0)
        // Old accessibility maps are superseded by the next one.
        if text.hasPrefix("[ax") { m.compact = compactUser("[earlier accessibility map dropped]") }
        return m
    }

    private static func compactUser(_ text: String) -> (String, Int) {
        (JSON.object([("role", JSON.quote("user")), ("content", JSON.quote(text))]), textTokens(text))
    }

    /// The user's words (speech transcript or typed text).
    public mutating func appendUser(_ text: String) {
        appendUserSide(Self.userText("User: " + text))
    }

    /// Any other user-role text (events, notes), sent verbatim.
    public mutating func appendNote(_ text: String) {
        appendUserSide(Self.userText(text))
    }

    /// A screen update: header (e.g. `[f12 +3.42s full display 1 1280x800]`) and its image.
    public mutating func appendScreen(header: String, image: ScreenImage) {
        let part = image.contentPart()
        let content = JSON.array([JSON.object([("type", JSON.quote("text")), ("text", JSON.quote(header))]), part])
        let json = JSON.object([("role", JSON.quote("user")), ("content", content)])
        appendUserSide(Message(json: json, tokens: Self.textTokens(header) + image.estimatedTokens, images: 1,
                               inline: Self.inlineRef(image, part), compact: Self.compactUser(header + " (image dropped)")))
    }

    private static func inlineRef(_ image: ScreenImage, _ part: String) -> (key: UInt64, part: String)? {
        guard image.fileID == nil, let key = image.key else { return nil }
        return (key, part)
    }

    /// Replaces the inline copy of image `key` in the history with a reference to its uploaded
    /// file. DeepSeek's prefix cache is token-based and an inline image and its file tokenize the
    /// same (measured), so this keeps the cache while requests stop re-sending the base64.
    /// Returns whether an image was rebound.
    @discardableResult
    public mutating func bindFile(key: UInt64, fileID: String) -> Bool {
        let filePart = JSON.object([("type", JSON.quote("file")), ("file_id", JSON.quote(fileID))])
        var found = false
        func rebind(_ m: inout Message) {
            guard let ref = m.inline, ref.key == key else { return }
            m.json = m.json.replacingOccurrences(of: ref.part, with: filePart)
            m.inline = nil
            found = true
        }
        for i in messages.indices { rebind(&messages[i]) }
        for i in queued.indices { rebind(&queued[i]) }
        return found
    }

    /// The accessibility map of the focused window.
    public mutating func appendAX(_ snapshot: AXSnapshot) {
        appendNote(Prompt.renderAX(snapshot))
    }

    /// Appends the model's turn. Its tool calls then need results (`appendToolResult`) before
    /// later entries become visible to the model; screen updates appended meanwhile are queued and
    /// flushed after the last result.
    public mutating func appendAssistant(_ turn: AssistantTurn) {
        resolvePending(Self.interruptedResult)
        if let u = turn.usage, turn.epoch == epoch, turn.promptMessages > 0, turn.promptMessages <= messages.count {
            calibration = (turn.promptMessages, u.promptTokens)
        }
        var fields: [(String, String)] = [("role", JSON.quote("assistant")), ("content", JSON.quote(turn.content))]
        if let r = turn.reasoningContent { fields.append(("reasoning_content", JSON.quote(r))) }
        if !turn.toolCalls.isEmpty {
            fields.append(("tool_calls", JSON.array(turn.toolCalls.map { c in
                JSON.object([
                    ("id", JSON.quote(c.callID)),
                    ("type", JSON.quote("function")),
                    ("function", JSON.object([("name", JSON.quote(c.name)), ("arguments", JSON.quote(c.rawArgs))])),
                ])
            })))
        }
        let raw = turn.toolCalls.reduce(0) { $0 + $1.rawArgs.count + $1.name.count }
        let estimate = Self.textTokens(turn.content) + (turn.reasoningContent.map(Self.textTokens) ?? 0) + raw / 3
        messages.append(Message(json: JSON.object(fields), tokens: max(turn.usage?.completionTokens ?? 0, estimate), images: 0, role: .assistant))
        pendingCalls = turn.toolCalls.map(\.callID)
    }

    /// Result of one tool call, with an optional image (e.g. the frame after the action).
    public mutating func appendToolResult(callID: String, text: String, image: ScreenImage? = nil) throws(ConversationError) {
        guard let i = pendingCalls.firstIndex(of: callID) else { throw .unknownCallID(callID) }
        pendingCalls.remove(at: i)
        messages.append(Self.toolMessage(callID, text, image))
        if pendingCalls.isEmpty {
            messages += queued
            queued = []
        }
    }

    /// Gives every pending tool call the same result (e.g. "ok" for overlay calls, or a
    /// cancellation notice), then flushes queued entries.
    public mutating func resolvePending(_ text: String) {
        for id in pendingCalls { messages.append(Self.toolMessage(id, text, nil)) }
        pendingCalls = []
        messages += queued
        queued = []
    }

    private static func toolMessage(_ callID: String, _ text: String, _ image: ScreenImage?) -> Message {
        let content: String
        var tokens = textTokens(text)
        var inline: (key: UInt64, part: String)?
        if let image {
            let part = image.contentPart()
            content = JSON.array([JSON.object([("type", JSON.quote("text")), ("text", JSON.quote(text))]), part])
            tokens += image.estimatedTokens
            inline = inlineRef(image, part)
        } else {
            content = JSON.quote(text)
        }
        let json = JSON.object([("role", JSON.quote("tool")), ("tool_call_id", JSON.quote(callID)), ("content", content)])
        var m = Message(json: json, tokens: tokens, images: image == nil ? 0 : 1, inline: inline, role: .tool)
        // Compacted: no image, long results (page text) cut down.
        if image != nil || text.count > 600 {
            let short = text.count > 600 ? String(text.prefix(600)) + "… (cut)" : text
            let t = short + (image == nil ? "" : " (image dropped)")
            m.compact = (JSON.object([("role", JSON.quote("tool")), ("tool_call_id", JSON.quote(callID)), ("content", JSON.quote(t))]), textTokens(t))
        }
        return m
    }

    /// Starts a new epoch without forgetting: every earlier message is kept in its text-only form
    /// (screen images, old accessibility maps and long page texts dropped; the user's words, the
    /// model's actions and their results kept), followed by `note` and the current full keyframe.
    /// If that is still over `maxTokens`, the oldest exchanges go first (never splitting an
    /// assistant turn from its tool results).
    public mutating func compactEpoch(note: String, keyframeHeader: String, keyframe: ScreenImage, maxTokens: Int = 30_000) {
        let kept = queued
        resolvePending(Self.interruptedResult)
        var body: [Message] = messages.dropFirst().map { m in
            guard let c = m.compact else { return m }
            return Message(json: c.json, tokens: c.tokens, images: 0, role: m.role)
        }
        while body.reduce(0, { $0 + $1.tokens }) + messages[0].tokens > maxTokens, body.count > 2 {
            body.removeFirst()
            // Start on a user message so no tool result is left without its assistant turn.
            while let first = body.first, first.role != .user { body.removeFirst() }
        }
        messages.removeSubrange(1...)
        messages += body
        pendingCalls = []
        queued = []
        epoch += 1
        calibration = nil
        appendNote(note)
        appendScreen(header: keyframeHeader, image: keyframe)
        messages += kept
    }

    /// Starts a new epoch: drops the history and restarts from the system prompt, a text summary
    /// of what happened so far and the latest full keyframe. Entries queued behind pending tool
    /// calls are kept (they are newer than the summary).
    public mutating func startEpoch(summary: String, keyframeHeader: String, keyframe: ScreenImage) {
        let kept = queued
        messages.removeSubrange(1...)
        pendingCalls = []
        queued = []
        epoch += 1
        calibration = nil
        appendNote("[summary of the session so far]\n" + summary)
        appendScreen(header: keyframeHeader, image: keyframe)
        messages += kept
    }

    /// Records measured usage for a request built from the current state (e.g. a prime).
    public mutating func observeUsage(_ usage: Usage) {
        if pendingCalls.isEmpty { calibration = (messages.count, usage.promptTokens) }
    }

    /// The committed history without the closing bracket. Appending only ever extends it.
    public func serializedPrefix() -> Data {
        var d = Data()
        writeCommitted(into: &d)
        return d
    }

    /// The JSON array of messages. When tool calls are pending, placeholder results and the
    /// queued entries follow the committed history, so the sequence is always valid.
    public func serialize() -> Data {
        var d = Data()
        d.reserveCapacity(byteCountHint)
        writeMessages(into: &d)
        return d
    }

    var byteCountHint: Int {
        (messages + queued).reduce(256) { $0 + $1.json.utf8.count + 1 }
    }

    func writeMessages(into d: inout Data) {
        writeCommitted(into: &d)
        if !pendingCalls.isEmpty {
            for id in pendingCalls {
                d.append(UInt8(ascii: ","))
                d.appendUTF8(Self.toolMessage(id, Self.interruptedResult, nil).json)
            }
            for m in queued {
                d.append(UInt8(ascii: ","))
                d.appendUTF8(m.json)
            }
        }
        d.append(UInt8(ascii: "]"))
    }

    private func writeCommitted(into d: inout Data) {
        d.append(UInt8(ascii: "["))
        for (i, m) in messages.enumerated() {
            if i > 0 { d.append(UInt8(ascii: ",")) }
            d.appendUTF8(m.json)
        }
    }
}

extension Data {
    mutating func appendUTF8(_ string: String) {
        var s = string
        s.withUTF8 { append($0) }
    }
}
