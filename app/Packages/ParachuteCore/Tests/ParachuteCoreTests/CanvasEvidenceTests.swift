import Foundation
import CoreText
import ImageIO
import Testing
@testable import ParachuteCore

@Suite struct CanvasEvidenceTests {
    @Test func diagramRequiresLabelsAndRightwardConnections() throws {
        let ctx = try #require(CGContext(data: nil, width: 840, height: 460, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let labels = ["Plan", "Build", "Ship"]
        func check(reverse: Bool = false, missing: Bool = false, selected: Bool = false) throws -> CanvasEvidence {
            ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 840, height: 460))
            ctx.setFillColor(gray: 0, alpha: 1); ctx.setStrokeColor(gray: 0, alpha: 1); ctx.setLineWidth(3)
            for (i, word) in labels.enumerated() {
                let x = 35 + i*290
                ctx.stroke(CGRect(x: x, y: 170, width: 190, height: 90))
                let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
                let string = NSAttributedString(string: word, attributes: [NSAttributedString.Key(kCTFontAttributeName as String):font])
                ctx.textPosition = CGPoint(x: x+61, y: 207)
                CTLineDraw(CTLineCreateWithAttributedString(string), ctx)
                guard i > 0, !missing else { continue }
                let end = reverse ? x-94 : x-6, base = reverse ? end+23 : end-23
                ctx.move(to: CGPoint(x: x-94,y: 215)); ctx.addLine(to: CGPoint(x: x-6,y: 215))
                ctx.move(to: CGPoint(x: base,y: 226)); ctx.addLine(to: CGPoint(x: end,y: 215)); ctx.addLine(to: CGPoint(x: base,y: 204)); ctx.strokePath()
            }
            if selected {
                ctx.setFillColor(red: 0.2, green: 0.1, blue: 0.9, alpha: 1)
                ctx.fill(CGRect(x: 23, y: 165, width: 8, height: 8))
            }
            let frame = try #require(ctx.makeImage())
            return CanvasEvidence.diagram(frame, labels: labels)
        }
        #expect(try check().passed)
        #expect(try !check(reverse: true).passed)
        #expect(try !check(missing: true).passed)
        #expect(try !check(selected: true).passed)
    }

    @Test func countVisibleLobesAndRequireConnectedParts() throws {
        let ctx = try #require(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.translateBy(x: 0, y: 400); ctx.scaleBy(x: 1, y: -1)
        let area = CGRect(x: 0, y: 0, width: 600, height: 400)
        func check(_ n: Int, gap: Bool = false, leaf: Bool = true, center: Bool = true) throws -> CanvasEvidence {
            ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(area)
            ctx.setFillColor(red: 0.1, green: 0.7, blue: 0.1, alpha: 1)
            let start = gap ? 260 : 150
            ctx.fill(CGRect(x: 281,y: start,width: 18,height: 390-start))
            if leaf { ctx.fillEllipse(in: CGRect(x: 290,y: 300,width: 94,height: 40)) }
            ctx.setFillColor(red: 0.8, green: 0.1, blue: 0.2, alpha: 1)
            for i in 0..<n {
                let a = Double(i) * 2 * Double.pi / Double(n)
                ctx.fillEllipse(in: CGRect(x: 245+cos(a)*60,y: 99+sin(a)*60,width: 90,height: 90))
            }
            if center { ctx.setFillColor(red: 1, green: 0.8, blue: 0, alpha: 1) }
            ctx.fillEllipse(in: CGRect(x: 254,y: 108,width: 72,height: 72))
            let image = try #require(ctx.makeImage())
            return CanvasEvidence.flower(image, paper: area, minimumPetals: 5)
        }
        #expect(try check(6).passed)
        #expect(try !check(4).passed)
        #expect(try !check(6, gap: true).passed)
        let missing = try check(6, leaf: false)
        #expect(!missing.passed && missing.correction?.contains("Stem x=") == true)
        #expect(try !check(6, center: false).passed)
    }

    @Test func anEmptyCanvasDoesNotPass() throws {
        let ctx = try #require(CGContext(data: nil, width: 620, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 620, height: 360)
        ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(bounds)
        let image = try #require(ctx.makeImage())
        #expect(!CanvasEvidence.flower(image, paper: bounds, minimumPetals: 5).passed)
        #expect(!CanvasEvidence.diagram(image, labels: ["Alpha", "Beta", "Gamma"]).passed)
    }

    @Test func independentVisualReadback() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_REVIEW_FIXTURES"] else { return }
        func load(_ path: String) throws -> CGImage {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(path+".png")
            let data = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
            return try #require(CGImageSourceCreateImageAtIndex(data,0,nil))
        }
        for (run, expected) in [("validation1",true),("validation2",true),("validation3",false),("validation4",true),
                                ("primed4",false),("release2",false),("final-off",false),("primed3",false)] {
            let img = try load(run+"/paint/final")
            let map = try #require(CanvasMap.classicPaint(img))
            let review = CanvasEvidence.flower(img, paper: map.paper, minimumPetals: 5)
            print("Paint \(run): \(review.detail)")
            #expect(review.passed == expected)
        }
        for (run, expected) in [("validation1",true),("validation2",true),("validation3",true),("validation4",true),
                                ("primed2",false),("centered-off",false),("baseline",false)] {
            let img = try load(run+"/excalidraw/final")
            let review = CanvasEvidence.diagram(img, labels: ["Capture","Decide","Act"])
            print("Excalidraw \(run): \(review.detail)")
            #expect(review.passed == expected)
        }
        let flow = try load("validation1/excalidraw/final")
        #expect(!CanvasEvidence.diagram(flow, labels: ["Decide","Capture","Act"]).passed)
        let ctx = try #require(CGContext(data: nil, width: flow.width, height: flow.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(flow, in: CGRect(x: 0, y: 0, width: flow.width, height: flow.height))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 309, y: 385, width: 169, height: 70))
        let broken = try #require(ctx.makeImage())
        #expect(!CanvasEvidence.diagram(broken, labels: ["Capture","Decide","Act"]).passed)
    }

    @Test func overlappingColorsAndSeparatedLeaves() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_REVIEW_FIXTURES"] else { return }
        for (name, pass) in [("readiness2",true), ("candidate2",false), ("candidate3",false), ("reviewed4",true)] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name+"/paint/final.png")
            let data = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(data,0,nil))
            let map = try #require(CanvasMap.classicPaint(image))
            let result = CanvasEvidence.flower(image, paper: map.paper, minimumPetals: 6)
            #expect(result.passed == pass, "\(name): \(result.detail)")
            if !pass { #expect(result.correction?.contains("px gap") == true) }
        }
    }

    @Test func compactHandwritingStillRequiresExactLabels() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_REVIEW_FIXTURES"] else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("rc2/excalidraw/final.png")
        let data = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(data,0,nil))
        #expect(CanvasEvidence.diagram(image, labels: ["Plan","Build","Ship"]).passed)
        #expect(!CanvasEvidence.diagram(image, labels: ["Plan","Build","Shop"]).passed)
    }
}
