import AppKit
import CoreVideo
import Metal
import os
import QuartzCore
import SwiftUI
import simd

/// The HUD's Liquid Glass, drawn with Metal from what is on screen behind it (`GlassBackdrop`):
/// a lens at the rim, frost, dispersion, light from the top left, a soft shadow, and the busy glow
/// beneath the glass. macOS's own glass is flat in windows of inactive apps, and the HUD must never
/// take focus, so Parachute draws its own. The pill and card shapes follow SwiftUI's layout with
/// a spring, and merge like liquid when they meet.
@MainActor
final class LiquidGlassView: NSView {
    /// fade (Siri's dark fade, the default), regular, clear or dark (Settings › General).
    enum Material: String, CaseIterable, Sendable {
        case fade, regular, clear, dark
        /// Dark glass keeps light glyphs over any content.
        var alwaysLightGlyphs: Bool { self == .fade || self == .dark }
    }

    /// `fade`: darkness at the top and the bottom of the shape (Siri's dark fade).
    private struct Shape { var rect: SIMD4<Float>; var radius: Float; var fade: SIMD3<Float> = .zero }
    private struct Params {
        var size: SIMD2<Float>; var bgOrigin: SIMD2<Float>; var bgSize: SIMD2<Float>
        var scale: Float; var shapeCount: Int32
        var bezel: Float; var refraction: Float; var frost: Float; var dispersion: Float
        var tint: Float; var adapt: Float; var lift: Float; var specular: Float; var shadow: Float; var merge: Float
        var light: SIMD2<Float>
        var magnify: Float; var edgeShade: Float; var saturation: Float; var glyphDark: Float
        var glowIntensity: Float; var time: Float
        var glowCenter: SIMD2<Float>; var glowSize: SIMD2<Float>
        var glowColors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    }

    private let state: OverlayState
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let metalLayer = CAMetalLayer()
    /// What is behind the HUD, uploaded off the main thread.
    let backdropTexture: BackdropTexture
    private var backdrop: MTLTexture?
    private var hasNewFrame = false
    /// Frames sent to the GPU and not finished yet. `nextDrawable()` blocks the main thread (up to
    /// a second per call) when the GPU is busy with text recognition or d1; frames are skipped instead.
    private let inFlight = OSAllocatedUnfairLock(initialState: 0)
    private static let renderQueue = DispatchQueue(label: "app.parachute.glass", qos: .userInteractive)
    private var link: CADisplayLink?
    private let start = CACurrentMediaTime()

    // Animated values.
    private var pill = CGRect.zero, pillV = CGRect.zero
    private var card = CGRect.zero, cardV = CGRect.zero
    private var cardAlpha: CGFloat = 0
    private var glow: Float = 0
    private var lastTick = CACurrentMediaTime()

    init?(state: OverlayState) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let lib = device.makeDefaultLibrary(),
              let vf = lib.makeFunction(name: "glassVertex"), let ff = lib.makeFunction(name: "glassFragment")
        else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf
        pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pd) else { return nil }
        self.state = state
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        backdropTexture = BackdropTexture(device: device, queue: queue)
        super.init(frame: .zero)
        backdropTexture.onBrightness = { [weak self] lum in self?.applyBrightness(lum) }
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        wantsLayer = true
        layer = metalLayer
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    /// Runs while the HUD is visible.
    func setRunning(_ on: Bool) {
        if on, link == nil {
            let l = displayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
            lastTick = CACurrentMediaTime()
        } else if !on {
            link?.invalidate()
            link = nil
            backdrop = nil
            backdropTexture.reset()
            pill = .zero; card = .zero; cardAlpha = 0; glow = 0
        }
    }

    /// Glyphs go dark over bright content (as on the system glass), light otherwise; with some
    /// hysteresis so they don't flicker.
    private func applyBrightness(_ lum: Double) {
        guard !state.glassMaterial.alwaysLightGlyphs else { if state.glyphDark { state.glyphDark = false }; return }
        if !state.glyphDark, lum > 0.66 { state.glyphDark = true } else if state.glyphDark, lum < 0.52 { state.glyphDark = false }
    }

    // MARK: Animation

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(0.05, now - lastTick))
        lastTick = now
        var moving = false
        // Critically damped springs towards the layout's frames.
        func spring(_ x: inout CGRect, _ v: inout CGRect, to target: CGRect) {
            guard target != .zero else { return }
            if x == .zero { x = target; v = .zero; return }
            let k: CGFloat = 520, c: CGFloat = 2 * sqrt(520)
            func step(_ p: inout CGFloat, _ vel: inout CGFloat, _ t: CGFloat) {
                let a = -k * (p - t) - c * vel
                vel += a * dt
                p += vel * dt
                if abs(p - t) < 0.05, abs(vel) < 0.5 { p = t; vel = 0 } else { moving = true }
            }
            step(&x.origin.x, &v.origin.x, target.minX)
            step(&x.origin.y, &v.origin.y, target.minY)
            step(&x.size.width, &v.size.width, target.width)
            step(&x.size.height, &v.size.height, target.height)
        }
        spring(&pill, &pillV, to: state.glassPill)
        let cardTarget = state.glassCard
        if cardTarget != .zero {
            // A new card grows out of the pill.
            if card == .zero, pill != .zero { card = CGRect(x: pill.minX, y: pill.minY, width: pill.width, height: pill.height); cardV = .zero }
            spring(&card, &cardV, to: cardTarget)
        }
        let alphaTarget: CGFloat = cardTarget == .zero ? 0 : 1
        if abs(cardAlpha - alphaTarget) > 0.01 { cardAlpha += (alphaTarget - cardAlpha) * min(1, dt * 14); moving = true } else { cardAlpha = alphaTarget }
        if cardAlpha == 0 { card = .zero }
        // The busy glow breathes while the agent works.
        let working = state.mode == .working && state.glow != .none
        let breathe = Float(0.16 + 0.10 * sin((now - start) * 2 * .pi / 2.2))
        let glowTarget: Float = working ? breathe : 0
        glow += (glowTarget - glow) * Float(min(1, dt * 6))
        if glow > 0.002 { moving = true } else { glow = 0 }
        let (texture, fresh) = backdropTexture.take()
        backdrop = texture
        hasNewFrame = hasNewFrame || fresh
        // Where the glyphs sit (for the brightness check), as fractions of the view.
        let region = pill == .zero ? CGRect(x: 0, y: 0, width: bounds.width, height: 120) : pill.union(card == .zero ? pill : card)
        backdropTexture.sampleRegion = CGRect(x: region.minX / max(bounds.width, 1), y: region.minY / max(bounds.height, 1),
                                              width: region.width / max(bounds.width, 1), height: region.height / max(bounds.height, 1))
        if moving || hasNewFrame {
            if inFlight.withLock({ $0 }) >= 2 { return }
            render(time: Float(now - start))
        }
        hasNewFrame = false
    }

    // MARK: Drawing

    private func render(time: Float) {
        guard let backdrop, bounds.width > 0, let scale = window?.backingScaleFactor else { return }
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        func px(_ r: CGRect) -> SIMD4<Float> { SIMD4(Float(r.minX * scale), Float(r.minY * scale), Float(r.width * scale), Float(r.height * scale)) }
        var shapes: [Shape] = []
        let m = Self.material(state.glassMaterial)
        if pill != .zero { shapes.append(Shape(rect: px(pill), radius: Float(pill.height / 2 * scale), fade: m.pillFade)) }
        if card != .zero, cardAlpha > 0.02 {
            // A card on its way in or out shrinks into the pill.
            let k = cardAlpha
            let r = pill == .zero ? card : CGRect(x: pill.minX + (card.minX - pill.minX) * k, y: pill.minY + (card.minY - pill.minY) * k,
                                                  width: pill.width + (card.width - pill.width) * k, height: pill.height + (card.height - pill.height) * k)
            // The fade clears towards the bottom; on a tall card (a long answer) the last lines
            // would sit on nearly clear glass, so the bottom darkens as the card grows.
            var fade = m.cardFade
            let tall = Float(min(1, max(0, (r.height - 70) / 160)))
            fade.y += (max(fade.y, 0.5) - fade.y) * tall
            shapes.append(Shape(rect: px(r), radius: Float(min(24, r.height / 2) * scale), fade: fade))
        }
        let s = Float(scale)
        let colors = GlowPalette.colors(state.glowPalette).map { c -> SIMD4<Float> in
            let n = NSColor(c).usingColorSpace(.sRGB) ?? .white
            return SIMD4(Float(n.redComponent), Float(n.greenComponent), Float(n.blueComponent), 1)
        }
        let center = pill == .zero ? CGPoint(x: bounds.midX, y: 40) : CGPoint(x: pill.midX, y: pill.midY + 12)
        let params = Params(
            size: SIMD2(Float(size.width), Float(size.height)), bgOrigin: .zero, bgSize: SIMD2(Float(size.width), Float(size.height)),
            scale: s, shapeCount: Int32(shapes.count),
            bezel: 16 * s, refraction: 16 * s, frost: m.frost, dispersion: 0.10,
            tint: m.tint, adapt: m.adapt, lift: m.lift, specular: m.specular, shadow: shapes.isEmpty ? 0 : 0.16, merge: 6 * s,
            light: simd_normalize(SIMD2<Float>(-0.55, -1)),
            magnify: 0.035, edgeShade: 0.22, saturation: m.saturation, glyphDark: state.glyphDark ? 1 : 0,
            glowIntensity: glow, time: time,
            glowCenter: SIMD2(Float(center.x * scale), Float(center.y * scale)),
            glowSize: SIMD2(Float(bounds.width * 0.85 * scale), Float(120 * scale)),
            glowColors: (colors[0], colors[1], colors[2], colors[3]))
        let draw = !shapes.isEmpty || glow > 0
        if shapes.isEmpty { shapes.append(Shape(rect: SIMD4(-1e4, -1e4, 1, 1), radius: 0)) }
        // Waiting for a drawable can block (the GPU or the window server is busy): never on the
        // main thread.
        nonisolated(unsafe) let layer = metalLayer, texture = backdrop
        let queue = queue, pipeline = pipeline
        let inFlight = inFlight, frameShapes = shapes, frameParams = params
        inFlight.withLock { $0 += 1 }
        Self.renderQueue.async {
            // Only this queue touches the layer: a resize can't land between sizing and drawing.
            if layer.drawableSize != size { layer.drawableSize = size }
            guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { inFlight.withLock { $0 -= 1 }; return }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { inFlight.withLock { $0 -= 1 }; return }
            if draw {
                var shapes = frameShapes, params = frameParams
                enc.setRenderPipelineState(pipeline)
                enc.setFragmentTexture(texture, index: 0)
                enc.setFragmentBytes(&shapes, length: MemoryLayout<Shape>.stride * shapes.count, index: 0)
                enc.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            enc.endEncoding()
            cb.present(drawable)
            cb.addCompletedHandler { _ in inFlight.withLock { $0 -= 1 } }
            cb.commit()
        }
    }

    private static func material(_ m: Material) -> (frost: Float, tint: Float, adapt: Float, lift: Float, specular: Float,
                                                    saturation: Float, pillFade: SIMD3<Float>, cardFade: SIMD3<Float>) {
        switch m {
        case .fade: (2.6, 0.0, 0.0, 0.0, 0.95, 1.35, SIMD3(0.80, 0.45, 0), SIMD3(0.86, 0.12, 0))
        case .clear: (0.6, 0.0, 0.35, 0.03, 0.9, 1.25, .zero, .zero)
        case .dark: (2.6, 0.42, 0.0, 0.0, 0.85, 1.25, .zero, .zero)
        case .regular: (2.3, 0.0, 0.42, 0.11, 0.9, 1.25, .zero, .zero)
        }
    }



}

/// The HUD window's content: the glass underneath, SwiftUI on top. Clicks go to SwiftUI (which
/// passes them through outside the pill and card); the glass never takes any.
final class GlassHUDContainer: NSView {
    let glass: LiquidGlassView?
    let content: NSView

    init(glass: LiquidGlassView?, content: NSView) {
        self.glass = glass
        self.content = content
        super.init(frame: .zero)
        if let glass {
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
        }
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        glass?.frame = bounds
        content.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        content.hitTest(convert(point, from: superview))
    }
}

/// The latest picture behind the HUD as a mipmapped texture. Frames are uploaded on the capture
/// queue (they used to hop to the main thread: the largest main-thread cost while the HUD was up);
/// the display link only picks up "there is a new one".
final class BackdropTexture: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var texture: MTLTexture?
    private var fresh = false
    private var frames = 0
    /// Bumped by `reset()`: an upload that started before it is dropped.
    private var generation = 0
    private var region = CGRect(x: 0, y: 0, width: 1, height: 0.4)
    /// Mean luminance under the glyphs, now and then (main thread).
    var onBrightness: (@MainActor (Double) -> Void)?

    init(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    /// Where the glyphs are, as fractions of the picture.
    var sampleRegion: CGRect {
        get { lock.withLock { region } }
        set { lock.withLock { region = newValue } }
    }

    func take() -> (MTLTexture?, Bool) {
        lock.withLock {
            defer { fresh = false }
            return (texture, fresh)
        }
    }

    func reset() { lock.withLock { texture = nil; fresh = false; generation += 1 } }

    /// On the capture queue.
    func receive(_ pb: CVPixelBuffer) {
        guard let cache else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard let cv, let src = CVMetalTextureGetTexture(cv) else { return }
        var (target, started) = lock.withLock { (texture, generation) }
        if target?.width != w || target?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: true)
            d.usage = [.shaderRead]
            d.storageMode = .private
            target = device.makeTexture(descriptor: d)
        }
        guard let target, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
        blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, to: target, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
        blit.generateMipmaps(for: target)
        blit.endEncoding()
        nonisolated(unsafe) let keep = cv
        cb.addCompletedHandler { _ in _ = keep } // keep the IOSurface texture alive until copied
        cb.commit()
        let (n, r) = lock.withLock { () -> (Int, CGRect) in
            guard generation == started else { return (0, region) }
            texture = target
            fresh = true
            frames += 1
            return (frames, region)
        }
        if n > 0, n % 8 == 1, let lum = Self.luminance(pb, region: r), let report = onBrightness {
            DispatchQueue.main.async { MainActor.assumeIsolated { report(lum) } }
        }
    }

    private static func luminance(_ pb: CVPixelBuffer, region: CGRect) -> Double? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let x0 = max(0, Int(region.minX * CGFloat(w))), x1 = min(w - 1, Int(region.maxX * CGFloat(w)))
        let y0 = max(0, Int(region.minY * CGFloat(h))), y1 = min(h - 1, Int(region.maxY * CGFloat(h)))
        guard x1 > x0, y1 > y0 else { return nil }
        var total = 0.0, n = 0.0
        let p = base.assumingMemoryBound(to: UInt8.self)
        for y in stride(from: y0, through: y1, by: 6) {
            for x in stride(from: x0, through: x1, by: 6) {
                let o = y * row + x * 4
                total += 0.0722 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.2126 * Double(p[o + 2])
                n += 1
            }
        }
        return total / max(n, 1) / 255
    }
}
