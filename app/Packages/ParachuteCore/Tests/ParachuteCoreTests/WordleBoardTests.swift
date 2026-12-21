import CoreGraphics
import Foundation
import ImageIO
import Testing
import ParachuteCore

struct WordleBoardTests {
    @Test func feedbackRequiresFiveRevealedSquares() throws {
        let ctx = try #require(CGContext(data: nil, width: 400, height: 450, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.translateBy(x: 0, y: 450); ctx.scaleBy(x: 1, y: -1)
        func tile(_ row: Int, _ column: Int, _ rgb: (Int, Int, Int), outline: Bool = false) {
            let rect = CGRect(x: 40 + 65 * column, y: 30 + 65 * row, width: 60, height: 60)
            ctx.setFillColor(red: CGFloat(rgb.0)/255, green: CGFloat(rgb.1)/255, blue: CGFloat(rgb.2)/255, alpha: 1)
            ctx.fill(rect)
            if outline { ctx.setFillColor(gray: 0.07, alpha: 1); ctx.fill(rect.insetBy(dx: 2, dy: 2)) }
        }
        let green = (83,141,78), gray = (58,58,60), yellow = (181,159,59)
        for y in 0..<6 { for x in 0..<5 { tile(y, x, gray, outline: true) } }
        #expect(WordleBoard.read(try #require(ctx.makeImage())).empty == 6)
        for (x, mark) in [green, yellow, gray, green].enumerated() { tile(0, x, mark) }
        #expect(WordleBoard.read(try #require(ctx.makeImage())).scored.isEmpty)
        tile(0, 4, gray)
        for x in 0..<5 { tile(1, x, green) }
        let board = WordleBoard.read(try #require(ctx.makeImage()))
        #expect(board.scored == ["GYBGB", "GGGGG"])
        #expect(board.empty == 4)
        #expect(board.afterSubmission(previous: ["GYBGB"]) == board.scored)
        #expect(board.afterSubmission(previous: ["YYYYY"]) == nil)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 150, y: 30, width: 100, height: 48))
        let banner = WordleBoard.read(try #require(ctx.makeImage()))
        #expect(banner.scored == ["GGGGG"])
        #expect(banner.afterSubmission(previous: []) == nil)
        #expect(banner.afterSubmission(previous: ["GYBGB"]) == board.scored)
        tile(1, 0, yellow)
        let partial = WordleBoard.read(try #require(ctx.makeImage()))
        #expect(partial.afterSubmission(previous: ["GYBGB"]) == nil)
    }

    @Test func guestBoardCapture() throws {
        guard let path = ProcessInfo.processInfo.environment["PARACHUTE_WORDLE_FIXTURE"] else { return }
        let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
        let board = WordleBoard.read(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        let rows = ProcessInfo.processInfo.environment["PARACHUTE_WORDLE_ROWS"]?.split(separator: ",").map(String.init) ?? []
        if rows.isEmpty { #expect(board.scored.isEmpty) }
        else { #expect(board.afterSubmission(previous: Array(rows.dropLast())) == rows) }
        #expect(board.empty == 6 - rows.count)
    }
}
