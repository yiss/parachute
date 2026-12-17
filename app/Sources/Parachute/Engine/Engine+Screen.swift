import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// What the model sees of the screen: keyframes, their headers and uploads, and coordinates.
extension Engine {
    func newConversation() -> Conversation {
        config.llm.supportsImages ? Conversation() : Conversation(systemPrompt: Prompt.system + Prompt.textOnlyNote)
    }

    var textOnlySuffix: String { config.llm.supportsImages ? "" : " (no image: text-only model)" }

    /// Appends recorded screen keyframes (full frames or images of only what changed) with d1's
    /// reading of each, or a note that nothing changed. Returns d1 summaries for the trace.
    func showScreen(_ frames: [CapturedFrame]) async -> [String] {
        guard let host else { return [] }
        guard !frames.isEmpty else {
            let since = lastShown.values.max().map { " since f\($0)" } ?? ""
            conversation.appendNote("[screen] unchanged\(since)")
            return []
        }
        var notes: [String] = []
        for f in frames {
            // Never hold a decision for d1: use its reading if it is already there.
            var read: ScreenRead?
            if let id = f.keyframeID { read = await host.screenRead(id, timeout: 0) }
            notes.append(read.map { "\($0.summary) (\(Int($0.ms)) ms)" } ?? "no d1 reading")
            if config.llm.supportsImages, explainedByGraph(f, read: read) {
                conversation.appendNote(header(for: f, read: read) + " (no image: these changes are the UI graph changes above)")
                notes[notes.count - 1] += " · explained by the graph"
            } else if config.llm.supportsImages {
                conversation.appendScreen(header: header(for: f, read: read), image: image(for: f, fileID: uploadedID(f)))
            } else {
                conversation.appendNote(header(for: f, read: read) + textOnlySuffix)
            }
            register(f)
            if uploadedID(f) == nil { upload(f) }
        }
        return notes
    }

    /// Remembers a frame shown to the model.
    func register(_ f: CapturedFrame) {
        currentDisplay = f.display
        if f.full { lastFull[f.display] = f }
        guard let id = f.keyframeID else { return }
        shown[id] = f
        lastShown[f.display] = id
        if shown.count > 96, let oldest = shown.keys.min() { shown[oldest] = nil }
    }

    func uploadedID(_ f: CapturedFrame) -> String? {
        f.keyframeID.flatMap { uploads[$0] }
    }

    func image(for f: CapturedFrame, fileID: String? = nil) -> ScreenImage {
        let img = ScreenImage(jpeg: f.jpeg).withKey(f.keyframeID)
        return fileID.map { img.withFileID($0) } ?? img
    }

    /// Uploads a keyframe once; when done, any inline copy of it in the history is swapped for the
    /// file (same tokens, so the cache holds), so later requests don't re-send its base64.
    func upload(_ frame: CapturedFrame) {
        guard sessionActive, config.ready, config.llm.supportsFiles, let kid = frame.keyframeID else { return }
        if let id = uploads[kid] { conversation.bindFile(key: kid, fileID: id); return }
        guard !inFlight.contains(kid) else { return }
        inFlight.insert(kid)
        let llm = llm
        Task { [weak self] in
            let id = try? await llm.uploadImage(ScreenImage(jpeg: frame.jpeg))
            guard let self else { return }
            self.inFlight.remove(kid)
            guard let id, self.sessionActive else { return }
            self.uploads[kid] = id
            self.conversation.bindFile(key: kid, fileID: id)
        }
    }

    /// The change regions of a frame, in global points.
    func changeRects(_ f: CapturedFrame) -> [CGRect] {
        let src = f.srcSize == .zero ? f.imageSize : f.srcSize
        guard src.width > 0, src.height > 0 else { return [] }
        let sx = f.displayFrame.width / src.width, sy = f.displayFrame.height / src.height
        return f.regions.map { r in
            CGRect(x: f.displayFrame.minX + r.src.minX * sx, y: f.displayFrame.minY + r.src.minY * sy,
                   width: r.src.width * sx, height: r.src.height * sy)
        }
    }

    /// `[f12 display 1 (main) full frame 1280x720px] d1: dialog/menu open` or
    /// `[f13 display 1 changes since f12, image 640x544px: A at 412,180 640x420 appeared; …] d1: …`,
    /// with region positions in the pixels of the display's latest full frame.
    func header(for f: CapturedFrame, read: ScreenRead?) -> String {
        let name = f.keyframeID.map { "f\($0)" } ?? "screen"
        var h = "[\(name) display \(f.display)\(f.isMain ? " (main)" : "")"
        if f.full || f.regions.isEmpty {
            h += " full frame \(Int(f.imageSize.width))x\(Int(f.imageSize.height))px]"
        } else {
            let base = lastFull[f.display]
            let scale = base.map { $0.imageSize.width / max(f.srcSize.width, 1) } ?? 1
            let prev = lastShown[f.display].map { "f\($0)" } ?? "the last image"
            let parts = f.regions.map { r -> String in
                let x = Int(r.src.minX * scale), y = Int(r.src.minY * scale)
                let w = Int(r.src.width * scale), hh = Int(r.src.height * scale)
                return "\(r.label) at \(x),\(y) \(w)x\(hh) \(r.note)"
            }
            h += " changes since \(prev), image \(Int(f.imageSize.width))x\(Int(f.imageSize.height))px: " + parts.joined(separator: "; ") + "]"
        }
        if let read { h += " d1: " + read.summary }
        return h
    }

    /// Image pixels → global points: in screen image `frame` when given (a full frame or an image
    /// of changed regions), else in the display's latest full frame.
    func toGlobal(_ display: DisplayID?, _ frame: UInt64?, _ p: CGPoint) -> CGPoint {
        // Never fall back to the main display: the model may be looking at another one.
        let f = frame.flatMap { shown[$0] } ?? (display ?? currentDisplay).flatMap { lastFull[$0] }
            ?? lastFull.values.first(where: \.isMain) ?? lastFull.values.first
        guard let f, f.imageSize.width > 0 else { return p }
        let src: CGPoint
        if let r = f.regions.first(where: { $0.dst.insetBy(dx: -2, dy: -2).contains(p) }) {
            src = r.sourcePoint(p)
        } else if !f.full, frame != nil {
            // Outside every crop: treat as latest-full-frame pixels.
            return toGlobal(f.display, nil, p)
        } else {
            let size = f.srcSize == .zero ? f.imageSize : f.srcSize
            src = CGPoint(x: p.x * size.width / f.imageSize.width, y: p.y * size.height / f.imageSize.height)
        }
        let size = f.srcSize == .zero ? f.imageSize : f.srcSize
        return CGPoint(x: f.displayFrame.minX + src.x * f.displayFrame.width / size.width,
                       y: f.displayFrame.minY + src.y * f.displayFrame.height / size.height)
    }
}
