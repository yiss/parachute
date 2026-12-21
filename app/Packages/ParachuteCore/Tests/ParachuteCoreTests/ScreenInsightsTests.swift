import Foundation
import ImageIO
import ParachuteKit
import Testing
@testable import ParachuteCore

@Suite struct ScreenInsightsTests {
    @Test func scopedKeysUseTheAppTool() throws {
        let all = try #require(JSONSerialization.jsonObject(with: Data(Tools.json.utf8)) as? [NSDictionary])
        let scoped = try #require(JSONSerialization.jsonObject(with: Data(Tools.schema(names: ["key"]).utf8)) as? [NSDictionary])
        #expect(scoped.count == 1)
        #expect(scoped == all.filter { ($0["function"] as? NSDictionary)?["name"] as? String == "key" })
    }

    @Test func rowsMovementAndScope() {
        func el(_ id: String, _ role: String, _ label: String, _ x: Int, _ y: Int) -> UIElementInfo {
            UIElementInfo(id: id, role: role, label: label, value: nil, frame: CGRect(x: x, y: y, width: 60, height: 22),
                          enabled: true, focused: false)
        }
        var snap = AXSnapshot(timestamp: .distantPast, app: "Demo", bundleID: "demo", pid: 1, windowTitle: "Files",
                              windowFrame: CGRect(x: 0, y: 0, width: 400, height: 500), elements: [
                                el("a1", "StaticText", "Ana", 5, 50), el("a2", "AXButton", "Open", 150, 50),
                                el("v1", "Text", "Bo", 5, 110), el("a3", "Button", "Open", 150, 110),
                                el("a4", "Button", "Open", -100, 50)], truncated: false)
        let first = Prompt.graphView(snap, targets: FocusTargets([]))
        let observations = first.screenInsights(since: nil) ?? ""
        #expect(observations.contains("a2 right of a1") && observations.contains("a3 right of v1"))
        #expect(!observations.contains("a4"))
        #expect(first.observation(from: first) == "[ax] unchanged")
        snap.elements[1].frame.origin.x += 10
        let moved = Prompt.graphView(snap, targets: FocusTargets([]))
        #expect(moved.observation(from: first).contains("moved or resized: a2"))
        snap.windowID = "new"
        #expect(Prompt.graphView(snap, targets: FocusTargets([])).screenInsights(since: first)?.contains("moved") == false)
        #expect(Prompt.graphView(snap, targets: FocusTargets([]), budget: 1).screenInsights(since: nil) == nil)
    }

    @Test func repeatsNeedEvidence() {
        var feedback = ActionFeedback()
        let arrows: [Action] = [.key(combo: "down left")]
        for _ in 0..<10 {
            #expect(feedback.observe(actions: arrows, changed: true, observed: true) == nil)
            #expect(!feedback.shouldPause)
        }
        #expect(feedback.observe(actions: arrows, changed: false, observed: true)?.contains("No change detected") == true)
        #expect(feedback.observe(actions: arrows, changed: false, observed: false)?.contains("No comparable") == true)
        for _ in 0..<5 { _ = feedback.observe(actions: [.press(id: "a2")], changed: true, observed: true) }
        #expect(feedback.shouldPause)
    }

    @Test func gridEvidence() throws {
        #expect(NumericGrid(columns: 0, cells: []) == nil)
        let a = try #require(NumericGrid(columns: 3, cells: [4, nil, 4, 2, 4, 8]))
        #expect(a.describe().contains("4:r1c1-r1c3"))
        #expect(SlidingGrid.blocked(a) == ["down"])
        let b = try #require(NumericGrid(columns: 3, cells: [2, nil, nil, 4, 2, nil]))
        #expect(SlidingGrid.blocked(b) == ["down", "left"])
        #expect(SlidingGrid.exhausted(["left", "down", "left"], on: b))
        #expect(!SlidingGrid.exhausted(["left", "down", "right"], on: b))
        #expect(!SlidingGrid.exhausted(["up"], on: b))
        #expect(!SlidingGrid.exhausted([], on: b))
        #expect(b.describe(previous: a).contains("5 cells changed"))
        let full = try #require(NumericGrid(columns: 2, cells: [2, 4, 4, 2]))
        #expect(SlidingGrid.blocked(full).count == 4)
    }

    @Test func observedGainsBoundEffectiveSlides() throws {
        let a = try #require(NumericGrid(columns: 2, cells: [2, 2, nil, nil]))
        let b = try #require(NumericGrid(columns: 2, cells: [nil, 4, 2, nil]))
        let c = try #require(NumericGrid(columns: 2, cells: [4, 4, 2, nil]))
        #expect(SlidingGrid.progress(from: a, to: b, sent: 24)?.contains("At least 23 keys had no effect") == true)
        #expect(SlidingGrid.progress(from: a, to: c, sent: 4)?.contains("2–3 effective slides") == true)
        #expect(SlidingGrid.progress(from: b, to: b, sent: 5)?.contains("0 effective slides") == true)
        #expect(SlidingGrid.progress(from: b, to: a, sent: 3) == nil)
        #expect(SlidingGrid.progress(from: a, to: c, sent: 1) == nil)
        #expect(SlidingGrid.progress(from: a, to: b, sent: 0) == nil)
    }

    @Test func aNewInputInvalidatesAnOldBlockedDirection() throws {
        let before = try #require(NumericGrid(columns: 4, cells: [2,4,2,nil,8,16,4,2,16,32,64,8,32,128,32,16]))
        let after = try #require(NumericGrid(columns: 4, cells: [2,2,4,2,8,16,4,2,16,32,64,8,32,128,32,16]))
        #expect(SlidingGrid.exhausted(["down"], on: before))
        #expect(!SlidingGrid.settled(capturedAt: 9.99, stableSince: 9, lastInput: 10))
        #expect(!SlidingGrid.settled(capturedAt: 10.03, stableSince: 9, lastInput: 10))
        #expect(!SlidingGrid.settled(capturedAt: 10.14, stableSince: 10.13, lastInput: 10))
        #expect(SlidingGrid.settled(capturedAt: 10.21, stableSince: 10.13, lastInput: 10))
        #expect(!SlidingGrid.exhausted(["down"], on: after))
    }

    @Test func syntheticBoardAndOcclusion() throws {
        let ctx = try #require(CGContext(data: nil, width: 590, height: 550, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.translateBy(x: 0, y: 550); ctx.scaleBy(x: 1, y: -1)
        func fill(_ rect: CGRect, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) {
            ctx.setFillColor(red: r/255, green: g/255, blue: b/255, alpha: 1); ctx.fill(rect)
        }
        fill(CGRect(x: 30, y: 30, width: 492, height: 492), 155, 138, 119)
        fill(CGRect(x: 562, y: 0, width: 8, height: 550), 142, 140, 134)
        for i in 0..<16 {
            let box = CGRect(x: 42 + i%4*120, y: 42 + i/4*120, width: 108, height: 108)
            if i == 3 { fill(box, 241, 209, 103) }
            else if i == 8 { fill(box, 243, 209, 86) }
            else { fill(box, 189, 172, 151) }
        }
        let image = try #require(ctx.makeImage())
        let board = try #require(SlidingGrid.read(image))
        #expect(board.cells[3] == 128 && board.cells[8] == 256)
        #expect(board.cells.compactMap { $0 }.count == 2)
        fill(CGRect(x: 42, y: 42, width: 60, height: 64), 255, 255, 255)
        let obscured = try #require(ctx.makeImage())
        #expect(SlidingGrid.read(obscured) == nil)
    }

    @Test func renderedBoard() throws {
        guard let path = ProcessInfo.processInfo.environment["PARACHUTE_GRID_FIXTURE"] else { return }
        let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let grid = try #require(SlidingGrid.read(image))
        let expected = ProcessInfo.processInfo.environment["PARACHUTE_GRID_VALUES"] ?? "4 2 0 0 8 2 2 0 16 8 2 0 256 32 16 8"
        #expect(grid.cells.map { $0 ?? 0 } == expected.split(separator: " ").compactMap { Int($0) })
    }
}
