import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import ParachuteKit
import VideoToolbox

/// How keyframe pixels are turned into JPEG bytes.
public enum JPEGEncoderKind: Sendable {
    /// Core Image composes on the GPU into a full-range NV12 IOSurface buffer and VideoToolbox's
    /// hardware JPEG encoder compresses it. VT needs a session per image size, so atlas sizes seen
    /// for the first time go through Core Image's encoder instead (cheaper than a new session).
    case videoToolbox
    /// Core Image composes and encodes via `CIContext.jpegRepresentation` (ImageIO).
    case coreImage
}

/// What to draw: a set of source crops placed into an output image.
struct RenderJob {
    var source: CVPixelBuffer
    var layout: AtlasLayout.Layout
    var src: [IRect]
    /// Labels for delta atlases; nil for full frames (no borders).
    var labels: [Character]?
}

/// Composes keyframes and delta atlases with Core Image (Metal) and encodes them as JPEG.
final class KeyframeRenderer {
    let ci: CIContext
    let quality: Double
    var encoder: JPEGEncoderKind
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private var glyphs: [Character: CIImage] = [:]
    private var sessions: [Int: VTCompressionSession] = [:]
    private var sessionOrder: [Int] = []
    private var pools: [Int: CVPixelBufferPool] = [:]
    private var seenSizes: Set<Int> = []
    /// Full-frame sizes: their sessions are never evicted.
    private var pinned: Set<Int> = []
    /// Per-stage timings of the last render (compose+render, encode), for diagnostics.
    private(set) var lastStages: (render: Double, encode: Double) = (0, 0)

    static let palette: [(CGFloat, CGFloat, CGFloat)] = [
        (0.886, 0.180, 0.180), (0.141, 0.408, 0.925), (0.094, 0.588, 0.251),
        (0.839, 0.439, 0.0), (0.706, 0.141, 0.745), (0.0, 0.549, 0.588),
    ]

    init(quality: Double, encoder: JPEGEncoderKind, device: MTLDevice? = MetalContext.shared?.device) {
        self.quality = quality
        self.encoder = encoder
        let opts: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "ParachuteVision"]
        ci = device.map { CIContext(mtlDevice: $0, options: opts) } ?? CIContext(options: opts)
    }

    deinit {
        for s in sessions.values { VTCompressionSessionInvalidate(s) }
    }

    /// A white letter on transparent, sized for the label tab.
    private func glyph(_ ch: Character) -> CIImage {
        if let g = glyphs[ch] { return g }
        let size = AtlasLayout.tabH
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(size) * 0.8, nil)
        let attr = NSAttributedString(string: String(ch), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textPosition = CGPoint(x: (CGFloat(size) - b.width) / 2 - b.minX, y: (CGFloat(size) - b.height) / 2 - b.minY)
        CTLineDraw(line, ctx)
        let img = CIImage(cgImage: ctx.makeImage()!)
        glyphs[ch] = img
        return img
    }

    private func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, imageHeight: Int) -> CGRect {
        CGRect(x: x, y: imageHeight - y - h, width: w, height: h)
    }

    /// Build the Core Image graph for a job (origin bottom-left in CI space).
    func compose(_ job: RenderJob) -> CIImage {
        let srcH = CVPixelBufferGetHeight(job.source)
        let source = CIImage(cvPixelBuffer: job.source)
        let (aw, ah) = (job.layout.width, job.layout.height)
        var out = CIImage(color: CIColor(red: 0.12, green: 0.12, blue: 0.12)).cropped(to: CGRect(x: 0, y: 0, width: aw, height: ah))
        for (i, (s, d)) in zip(job.src, job.layout.dst).enumerated() {
            let sr = rect(s.x, s.y, s.w, s.h, imageHeight: srcH)
            let dr = rect(d.x, d.y, d.w, d.h, imageHeight: ah)
            let sx = CGFloat(d.w) / CGFloat(s.w), sy = CGFloat(d.h) / CGFloat(s.h)
            var crop = source.cropped(to: sr)
            if sx != 1 || sy != 1 { crop = crop.clampedToExtent() }
            let t = CGAffineTransform(translationX: -sr.minX, y: -sr.minY)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                .concatenating(CGAffineTransform(translationX: dr.minX, y: dr.minY))
            out = crop.transformed(by: t).cropped(to: dr).composited(over: out)
            if let labels = job.labels {
                let (r, g, b) = Self.palette[i % Self.palette.count]
                let color = CIImage(color: CIColor(red: r, green: g, blue: b))
                let bw = AtlasLayout.border
                let o = IRect(d.x - bw, d.y - bw, d.w + 2 * bw, d.h + 2 * bw)
                for e in [IRect(o.x, o.y, o.w, bw), IRect(o.x, o.bottom - bw, o.w, bw), IRect(o.x, o.y, bw, o.h), IRect(o.right - bw, o.y, bw, o.h)] {
                    out = color.cropped(to: rect(e.x, e.y, e.w, e.h, imageHeight: ah)).composited(over: out)
                }
                let tab = rect(o.x, o.y - AtlasLayout.tabH, AtlasLayout.tabW, AtlasLayout.tabH, imageHeight: ah)
                out = color.cropped(to: tab).composited(over: out)
                out = glyph(labels[i]).transformed(by: CGAffineTransform(translationX: tab.minX, y: tab.minY)).composited(over: out)
            }
        }
        return out
    }

    /// Compile the Core Image graphs and the full-frame VT session ahead of the first keyframe.
    func warmUp(width: Int, height: Int, maxSide: Int) {
        guard let pb = NV12.makeBuffer(width: width, height: height) else { return }
        _ = render(RenderJob(source: pb, layout: AtlasLayout.full(width: width, height: height, maxSide: maxSide),
                             src: [IRect(0, 0, width & ~1, height & ~1)], labels: nil))
        _ = render(RenderJob(source: pb, layout: AtlasLayout.pack([(64, 64), (64, 64)], maxSide: maxSide),
                             src: [IRect(0, 0, 64, 64), IRect(64, 0, 64, 64)], labels: ["A", "B"]))
    }

    /// Render and encode. Returns JPEG bytes (empty on failure).
    func render(_ job: RenderJob) -> Data {
        let img = compose(job)
        let (w, h) = (job.layout.width, job.layout.height)
        let key = w << 16 | h
        let useVT = encoder == .videoToolbox && (job.labels == nil || sessions[key] != nil || seenSizes.contains(key))
        if seenSizes.count > 256 { seenSizes.removeAll() }
        seenSizes.insert(key)
        if job.labels == nil { pinned.insert(key) }
        switch useVT ? JPEGEncoderKind.videoToolbox : .coreImage {
        case .coreImage:
            return ci.jpegRepresentation(of: img, colorSpace: srgb,
                                         options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]) ?? Data()
        case .videoToolbox:
            guard let pb = makeOutputBuffer(width: w, height: h) else { return Data() }
            let t0 = HostClock.now()
            ci.render(img, to: pb, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: srgb)
            let t1 = HostClock.now()
            let d = encodeVT(pb, width: w, height: h) ?? ci.jpegRepresentation(of: img, colorSpace: srgb) ?? Data()
            lastStages = (t1 - t0, HostClock.now() - t1)
            return d
        }
    }

    private func makeOutputBuffer(width w: Int, height h: Int) -> CVPixelBuffer? {
        let key = w << 16 | h
        if pools[key] == nil {
            if pools.count > 16 { pools.removeAll() }
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            pools[key] = pool
        }
        guard let pool = pools[key] else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        if let pb {
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        }
        return pb
    }

    private func session(width w: Int, height h: Int) -> VTCompressionSession? {
        let key = w << 16 | h
        if let s = sessions[key] {
            sessionOrder.removeAll { $0 == key }
            sessionOrder.append(key)
            return s
        }
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_JPEG,
                                         encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let s
        else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        sessions[key] = s
        sessionOrder.append(key)
        if let old = sessionOrder.first(where: { !pinned.contains($0) }), sessionOrder.count > 8 {
            sessionOrder.removeAll { $0 == old }
            if let o = sessions.removeValue(forKey: old) { VTCompressionSessionInvalidate(o) }
        }
        return s
    }

    private final class Box: @unchecked Sendable { var data: Data? }

    private func encodeVT(_ pb: CVPixelBuffer, width: Int, height: Int) -> Data? {
        guard let s = session(width: width, height: height) else { return nil }
        let box = Box()
        let st = VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: .zero, duration: .invalid,
                                                 frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let bb = CMSampleBufferGetDataBuffer(sample) else { return }
            let n = CMBlockBufferGetDataLength(bb)
            var d = Data(count: n)
            d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }
            box.data = d
        }
        guard st == noErr else { return nil }
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        return box.data
    }
}
