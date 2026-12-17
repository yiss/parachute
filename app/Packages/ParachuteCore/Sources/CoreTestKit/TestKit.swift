// Helpers for live tests and benchmarks: fake AX maps, sample screen frames, nonces.
import CoreGraphics
import Foundation
import ImageIO
import ParachuteCore
import ParachuteKit
import UniformTypeIdentifiers

public enum TestKit {
    /// A plausible accessibility map of a Safari window (`a10` = New Tab, `a5` = Back).
    public static func fakeSafariAX() -> AXSnapshot {
        func el(_ id: String, _ role: String, _ label: String, _ value: String? = nil,
                _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> UIElementInfo {
            UIElementInfo(id: id, role: role, label: label, value: value,
                          frame: CGRect(x: x, y: y, width: w, height: h), enabled: true, focused: false)
        }
        let elements = [
            el("a1", "AXButton", "Close", nil, 12, 40, 14, 14),
            el("a2", "AXButton", "Minimize", nil, 32, 40, 14, 14),
            el("a3", "AXButton", "Zoom", nil, 52, 40, 14, 14),
            el("a4", "AXButton", "Show sidebar", nil, 80, 36, 28, 24),
            el("a5", "AXButton", "Back", nil, 120, 36, 28, 24),
            el("a6", "AXButton", "Forward", nil, 150, 36, 28, 24),
            el("a7", "AXTextField", "Smart Search Field", "https://www.apple.com/", 400, 36, 600, 26),
            el("a8", "AXButton", "Reload this page", nil, 980, 36, 20, 20),
            el("a9", "AXButton", "Share", nil, 1300, 36, 28, 24),
            el("a10", "AXButton", "New Tab", nil, 1340, 36, 28, 24),
            el("a11", "AXButton", "Tab Overview", nil, 1380, 36, 28, 24),
            el("a12", "AXRadioButton", "Apple", "selected", 0, 70, 700, 28),
            el("a13", "AXRadioButton", "Apple Developer", nil, 700, 70, 700, 28),
            el("a14", "AXLink", "Store", nil, 300, 110, 40, 20),
            el("a15", "AXLink", "Mac", nil, 360, 110, 30, 20),
            el("a16", "AXLink", "iPad", nil, 410, 110, 30, 20),
            el("a17", "AXLink", "iPhone", nil, 460, 110, 50, 20),
            el("a18", "AXLink", "Support", nil, 900, 110, 60, 20),
            el("a19", "AXHeading", "iPhone 18 Pro", nil, 500, 300, 400, 60),
            el("a20", "AXLink", "Learn more", nil, 560, 380, 100, 30),
            el("a21", "AXLink", "Buy", nil, 700, 380, 60, 30),
        ]
        return AXSnapshot(timestamp: Date(timeIntervalSince1970: 0), app: "Safari", bundleID: "com.apple.Safari", pid: 501,
                          windowTitle: "Apple", windowFrame: CGRect(x: 0, y: 25, width: 1440, height: 875),
                          elements: elements, truncated: false)
    }

    /// A synthetic JPEG of the given size (gradient + stripes, varied by `seed`).
    public static func makeJPEG(width: Int, height: Int, seed: Int = 0) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4 + Double(seed % 5) * 0.1, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        for i in stride(from: 0, to: width, by: 40 + seed) {
            ctx.fill(CGRect(x: i, y: 0, width: 8, height: height))
        }
        return encodeJPEG(ctx.makeImage()!)
    }

    static func encodeJPEG(_ image: CGImage, quality: Double = 0.8) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    /// Resizes an image so its longest side is `maxPixels`, returning JPEG data.
    public static func resizeJPEG(_ data: Data, maxPixels: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        return encodeJPEG(img)
    }

    /// A real screenshot of the main display resized to `maxPixels`; `nil` if capture failed or
    /// the image is blank (no Screen Recording permission).
    public static func screenshot(maxPixels: Int) -> Data? {
        let url = FileManager.default.temporaryDirectory.appending(path: "pccore-shot-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-t", "jpg", url.path]
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0, let raw = try? Data(contentsOf: url),
              let small = resizeJPEG(raw, maxPixels: maxPixels) else { return nil }
        // A blank (all-black) 1280 px JPEG is ~20 KB; real desktops are much larger.
        return small.count > 30_000 * maxPixels / 1280 ? small : nil
    }

    /// Screenshots (JPEG) in the folder named by `PARACHUTE_FRAMES`, sorted by name; empty when
    /// it isn't set.
    public static func referenceFrames() -> [URL] {
        guard let path = ProcessInfo.processInfo.environment["PARACHUTE_FRAMES"] else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// `n` distinct screen-like JPEGs: the first at `fullPixels`, the rest at `deltaPixels` (a
    /// keyframe followed by delta atlases). Uses reference frames, else screenshots, else synthetic.
    public static func sampleFrames(_ n: Int, fullPixels: Int = 1280, deltaPixels: Int = 640) -> [ScreenImage] {
        let refs = referenceFrames()
        return (0..<n).map { i in
            let px = i == 0 ? fullPixels : deltaPixels
            var data: Data?
            if !refs.isEmpty, let raw = try? Data(contentsOf: refs[i % refs.count]) {
                data = resizeJPEG(raw, maxPixels: px + i / refs.count)
            } else {
                data = screenshot(maxPixels: px + i)
            }
            return ScreenImage(jpeg: data ?? makeJPEG(width: px, height: px * 9 / 16, seed: i))
        }
    }

    /// A unique string so live runs start with a cold cache past the shared prefix.
    public static func nonce() -> String {
        UUID().uuidString.lowercased()
    }
}
