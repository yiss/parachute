import Foundation
import ImageIO
import Testing
@testable import ParachuteCore

@Suite struct CanvasMapTests {
    @Test func shapeBatchExposesOnlyDrawingAndCompletion() throws {
        let tools = try #require(JSONSerialization.jsonObject(with: Data(Tools.shapeTools.utf8)) as? [[String: Any]])
        #expect(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String } == ["steps", "done"])
        let call = ToolCall(index: 0, callID: "paint", name: "steps", args: .object(["steps": .array([
            .object(["tool": .string("click"), "id": .string("#A0B1C2")]),
            .object(["tool": .string("drag"), "box": .array([100,100,30,30].map(JSONValue.number))])
        ])]), rawArgs: "{}")
        let parts = try #require(Tools.expandSteps(call))
        #expect(parts.count == 2)
        guard case let .act(_, click) = try Step(parts[0]), case let .act(_, drag) = try Step(parts[1]) else {
            Issue.record("missing model actions"); return
        }
        #expect(click.action == .press(id: "A0B1C2"))
        #expect(drag.action == .drag(fromX: 85, fromY: 85, toX: 115, toY: 115))
    }

    @Test func repeatedDragsDoNotInflateObjectCounts() throws {
        var history = CanvasDragHistory()
        #expect(history.note == nil)
        history.record(CGRect(x: 0, y: 0, width: 20, height: 20), tool: "Ellipse", color: "red")
        history.record(CGRect(x: 20, y: 20, width: -20, height: -20), tool: "Ellipse", color: "gold")
        history.record(CGRect(x: 30, y: 0, width: 20, height: 20), tool: "Ellipse", color: "red")
        let summary = try #require(history.note)
        #expect(summary.contains("Ellipse red: 1 at (40,10)"))
        #expect(summary.contains("Ellipse gold: 1 at (10,10)"))
        #expect(summary.contains("reused earlier bounds"))
    }

    @Test func noControlsOnBlankScreens() throws {
        for (w, h) in [(1,1), (419, 340), (1152,800)] {
            let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let blank = try #require(ctx.makeImage())
            #expect(CanvasMap.classicPaint(blank) == nil)
        }
    }

    @Test func selectedPanelIsRequiredForStyleIDs() throws {
        let ctx = try #require(CGContext(data: nil, width: 800, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.translateBy(x: 0, y: 640); ctx.scaleBy(x: 1, y: -1)
        func rectangle(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ value: CGFloat) {
            ctx.setFillColor(red: value, green: value, blue: value, alpha: 1)
            ctx.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        rectangle(0, 0, 800, 640, 0.78)
        rectangle(63, 90, 635, 378, 1)
        for i in 0..<8 { rectangle(5, 108+i*25, 49, 1, 0) }
        rectangle(5, 283, 24, 1, 1)
        rectangle(35, 580, 255, 1, 0)
        rectangle(35, 596, 255, 1, 0)
        let unselected = try #require(ctx.makeImage())
        let noPanel = try #require(CanvasMap.classicPaint(unselected))
        #expect(noPanel.center(for: "solid") == nil)
        rectangle(10, 338, 36, 4, 0)
        let selected = try #require(ctx.makeImage())
        let map = try #require(CanvasMap.classicPaint(selected))
        #expect(map.active == "Ellipse")
        #expect(map.shapeStyle == "solid foreground")
        #expect(map.center(for: "solid") == CGPoint(x: 28, y: 340))
        func drag(_ x: Double, _ y: Double) -> ToolCall {
            ToolCall(index: 0, callID: "x", name: "drag", args: .object([
                "box": .array([x, y, 92, 92].map(JSONValue.number)),
                "polar": .array([58, 270].map(JSONValue.number))]), rawArgs: "{}")
        }
        let valid = drag(402, 210), outside = drag(402, 152)
        #expect(map.batchIssue([valid]) == nil)
        #expect(map.batchIssue([valid, outside])?.contains("Action 2") == true)
        #expect(map.batchIssue([valid, valid])?.contains("duplicate") == true)
        #expect(map.batchIssue(Array(repeating: valid, count: Tools.shapeBatchLimit+1))?.contains("Split") == true)
        #expect(map.batchIssue((0..<26).map { drag(350+Double($0),210) }) == nil)
        #expect(!map.paperChanged(since: noPanel))
        rectangle(300, 260, 40, 40, 0)
        let marked = try #require(ctx.makeImage())
        #expect(CanvasMap.classicPaint(marked)?.paperChanged(since: map) == true)
        rectangle(5, 108, 49, 180, 1)
        let covered = try #require(ctx.makeImage())
        #expect(CanvasMap.classicPaint(covered) == nil)
    }

    @Test func capturedEditors() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_CANVAS_FIXTURES"] else { return }
        func load(_ name: String) throws -> CGImage {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name+"/frame-0.png")
            let data = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
            return try #require(CGImageSourceCreateImageAtIndex(data,0,nil))
        }
        let map = try #require(CanvasMap.classicPaint(load("paint")))
        #expect(map.controls["Ellipse"] == CGPoint(x: 16, y: 251))
        #expect(map.active == "Pencil")
        #expect(map.center(for: "ellipse") == CGPoint(x: 16, y: 251))
        #expect(map.center(for: "NOT A TOOL") == nil)
        #expect(map.center(for: "solid") == nil)
        #expect(map.center(for: "FE002A") == CGPoint(x: 153, y: 745))
        #expect(map.center(for: "#fe002a") == map.center(for: "FE002A"))
        #expect(map.describe(transform: CGAffineTransform(scaleX: 0.5, y: 0.5).translatedBy(x: 100, y: 50)).contains("Ellipse@58,151"))
        #expect(map.controls.count == 16)
        #expect(map.paper.contains(CGPoint(x: 700, y: 425)))
        #expect(!map.paper.contains(CGPoint(x: 750, y: 420)))
        #expect(map.swatches.contains { $0.center == CGPoint(x: 153, y: 745) && $0.color == "#FE002A" })
        #expect(try CanvasMap.classicPaint(load("excalidraw")) == nil)
    }

    @Test func activeShapeAndPalette() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_PAINT_FRAMES"] else { return }
        for (frame, tool) in [(1,"Rectangle"), (2,"Ellipse"), (3,"Ellipse"), (4,"Fill"), (5,"Ellipse")] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("frame-\(frame).png")
            let data = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(data,0,nil))
            let map = try #require(CanvasMap.classicPaint(image), "Frame \(frame)")
            #expect(map.active == tool)
            #expect((map.center(for: "solid") != nil) == (tool != "Fill"))
            #expect(map.center(for: "FE002A") != nil)
        }
    }
}
