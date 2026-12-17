import AppKit
import ParachuteKit
import SwiftUI

/// The HUD, in Liquid Glass as Apple's guidelines describe it: one glass capsule — the functional
/// layer — holding everything (mic, live waveform, stop), and one glass card below it for the
/// transcript, the current action or an answer. Both are siblings in a `GlassEffectContainer`, so
/// the card flows out of the pill; no glass is stacked on glass and nothing is painted behind it,
/// so what's under the HUD shows through. Content uses vibrant system colours; the only tint is
/// the red of stop. Drag the pill to put the HUD anywhere, on any screen.
struct HUDView: View {
    let state: OverlayState
    let actions: OverlayActions
    let hitArea: HUDHitArea
    @Namespace private var glass

    var body: some View {
        ZStack(alignment: .top) {
            // Only while the agent works: the glow means "busy". (Parachute's own glass draws its
            // glow in the shader; this one stands in when that glass is unavailable.)
            if !state.liquidGlass, state.glow == .halo, state.mode == .working {
                // Inside the panel (its top edge would cut the glow), fading out before every edge.
                HaloGlow(state: state)
                    .frame(width: OverlayController.hudSize.width, height: 132)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            glassStack
        }
        // Exactly the window: content taller than it would be centred by AppKit and slide away
        // from the glass, which is drawn from these frames. Long cards scroll instead (CardView).
        .frame(width: OverlayController.hudSize.width, height: OverlayController.hudSize.height, alignment: .top)
        // Light glyphs, or dark ones over bright content on the clear and regular glass.
        .environment(\.colorScheme, state.liquidGlass && state.glyphDark ? .light : .dark)
        .coordinateSpace(.named("hud"))
        .animation(.spring(duration: 0.34, bounce: 0.18), value: state.mode)
        .animation(.spring(duration: 0.32, bounce: 0.12), value: cardKind)
    }

    private var glassStack: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 10) {
                if state.mode != .hidden {
                    PillView(state: state, actions: actions)
                        .modifier(FrostedGlass(shape: Capsule(), top: 0.78, bottom: 0.5, interactive: true, off: state.liquidGlass))
                        .glassEffectID("pill", in: glass)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("hud")) } action: { hitArea.pill = $0; state.glassPill = $0 }
                        .onDisappear { state.glassPill = .zero }
                }
                if let kind = cardKind {
                    CardView(kind: kind, state: state)
                        .modifier(FrostedGlass(shape: RoundedRectangle(cornerRadius: 24, style: .continuous), off: state.liquidGlass))
                        // Out quickly: the glass shrinks into the pill and must not leave text behind.
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.08)),
                                                removal: .opacity.animation(.easeOut(duration: 0.1))))
                        .glassEffectID("card", in: glass)
                        .glassEffectTransition(.matchedGeometry)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("hud")) } action: { hitArea.card = $0; state.glassCard = $0 }
                        .onDisappear { hitArea.card = .zero; state.glassCard = .zero }
                }
            }
            .padding(.top, 14)
            .padding(.horizontal, 16)
        }
    }

    enum CardKind: Equatable { case notice, answer, transcript, action }

    private var cardKind: CardKind? {
        if state.notice != nil { return .notice }
        if !state.answer.isEmpty { return .answer }
        switch state.mode {
        case .listening: return state.transcript.contains(where: \.isLetter) ? .transcript : nil
        case .working: return state.stepLabel.isEmpty ? nil : .action
        case .hidden: return nil
        }
    }
}

/// Liquid Glass with a dark fade on top — near-black at the top, translucent at the bottom — and a
/// thin light rim, like the macOS Siri panel. The fade is a dimming layer over the glass (Apple's
/// guidance for glass over bright content); it also keeps the look identical whether or not
/// Parachute is the active app, since macOS flattens glass in inactive windows.
private struct FrostedGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    var top = 0.84
    var bottom = 0.08
    var interactive = false
    /// Parachute's own glass is drawn underneath instead.
    var off = false

    @ViewBuilder func body(content: Content) -> some View {
        if off {
            content.contentShape(shape)
        } else {
            frosted(content)
        }
    }

    private func frosted(_ content: Content) -> some View {
        content
            .background {
                shape.fill(LinearGradient(stops: [
                    .init(color: .black.opacity(top), location: 0),
                    .init(color: .black.opacity(top * 0.72 + bottom * 0.28), location: 0.45),
                    .init(color: .black.opacity(bottom), location: 1),
                ], startPoint: .top, endPoint: .bottom))
            }
            .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.04), .white.opacity(0.34)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
    }
}

/// mic · waveform · stop, inside one capsule. The capsule's free space is a window drag handle.
private struct PillView: View {
    let state: OverlayState
    let actions: OverlayActions

    var body: some View {
        HStack(spacing: 2) {
            Button(action: actions.toggleVoice) {
                Image(systemName: state.micActive ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(state.micActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(PillButtonStyle())
            .help(state.micActive ? "Mute" : "Unmute")

            Waveform(state: state)
                .frame(width: 96, height: 32)
                .allowsHitTesting(false)

            Button(action: actions.stop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.red.gradient))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(PillButtonStyle(highlight: false))
            .help("Stop (esc esc)")
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(WindowDragArea())
    }
}

/// Icon buttons inside the glass: a soft circle on hover, a slight press-in. No glass of their own
/// (glass on glass is what the guidelines rule out).
private struct PillButtonStyle: ButtonStyle {
    var highlight = true
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                // Only drawn while hovered or pressed: an invisible shape still shows in the glass.
                if highlight, hovering || configuration.isPressed {
                    Circle().fill(.primary.opacity(configuration.isPressed ? 0.16 : 0.08))
                }
            }
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

/// Lets a drag on the pill's free space move the HUD window itself (native window dragging,
/// across screens), while its buttons still take clicks.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

private struct CardView: View {
    let kind: HUDView.CardKind
    let state: OverlayState

    /// What fits under the pill inside the HUD window (top padding, pill, spacing, room for the
    /// glass's shadow).
    static let maxHeight = OverlayController.hudSize.height - 14 - 36 - 10 - 20

    /// The content's natural height, measured inside the scroll view.
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        // As tall as the content, up to the room left; taller content scrolls inside the card.
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollDisabled(contentHeight <= Self.maxHeight)
        .scrollIndicators(.never)
        .frame(width: 400, height: min(max(contentHeight, 1), Self.maxHeight))
    }

    @ViewBuilder private var content: some View {
        switch kind {
        case .notice:
            Label {
                Text(state.notice ?? "").font(.system(size: 14)).foregroundStyle(.primary)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
            .padding(.horizontal, 20).padding(.vertical, 15)
            .frame(width: 400, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        case .answer:
            Text(state.answer)
                .font(.system(size: 15.5))
                .lineSpacing(1.5)
                .foregroundStyle(.primary)
                .padding(.horizontal, 20).padding(.vertical, 15)
                .frame(width: 400, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        case .transcript:
            TranscriptText(text: state.transcript)
                .padding(.horizontal, 20).padding(.vertical, 15)
                .frame(width: 400, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        case .action:
            // Only what Parachute is doing right now.
            ShimmerText(text: state.stepLabel)
                .padding(.horizontal, 20).padding(.vertical, 15)
                .frame(width: 400, alignment: .leading)
        }
    }
}

/// Transcript with the last words (still being recognised) in the secondary colour.
private struct TranscriptText: View {
    let text: String

    var body: some View {
        let words = text.split(separator: " ")
        let tail = min(2, words.count)
        let head = words.dropLast(tail).joined(separator: " ")
        let rest = words.suffix(tail).joined(separator: " ")
        Text("\(Text(head + (head.isEmpty ? "" : " ")).foregroundStyle(.primary))\(Text(rest).foregroundStyle(.secondary))")
            .font(.system(size: 16.5))
            .lineSpacing(1.5)
    }
}

/// Live input level as rounded bars, tallest in the middle.
private struct Waveform: View {
    let state: OverlayState

    var body: some View {
        let levels = state.levels
        let center = Double(levels.count - 1) / 2
        HStack(spacing: 3) {
            ForEach(levels.indices, id: \.self) { i in
                let falloff = 1 - abs(Double(i) - center) / (center + 3)
                Capsule()
                    .fill(.primary)
                    .frame(width: 2.5, height: max(3, 18 * CGFloat(Double(levels[i]) * falloff) + 3))
            }
        }
        .opacity(state.micActive ? 1 : 0.35)
        .animation(.linear(duration: 0.08), value: levels)
    }
}

/// The current step with a light sweeping across it.
private struct ShimmerText: View {
    let text: String
    @State private var sweep = false

    var body: some View {
        // Swapped at once: batched steps come ~200 ms apart, and cross-fades overlapped ("8" under
        // "Multiply").
        Text(text)
            .font(.system(size: 15.5, weight: .regular))
            .foregroundStyle(.primary.opacity(0.78))
            .lineLimit(1)
            .contentTransition(.identity)
            .overlay {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .primary, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: sweep ? geo.size.width : -geo.size.width * 0.6)
                }
                .mask(Text(text).font(.system(size: 15.5, weight: .regular)).lineLimit(1).contentTransition(.identity))
            }
            .onAppear { withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { sweep = true } }
    }
}

/// The glow's colours: four tones spread over a mesh behind the HUD.
enum GlowPalette {
    static let all = ["original", "ember", "aurora", "ocean", "citrus", "pearl"]

    static func colors(_ name: String) -> [Color] {
        switch name {
        case "ember": [Color(red: 1, green: 0.55, blue: 0.25), Color(red: 1, green: 0.38, blue: 0.32), Color(red: 1, green: 0.74, blue: 0.3), Color(red: 0.95, green: 0.45, blue: 0.2)]
        case "aurora": [Color(red: 0.2, green: 0.85, blue: 0.75), Color(red: 0.35, green: 0.95, blue: 0.6), Color(red: 0.15, green: 0.7, blue: 0.65), Color(red: 0.6, green: 1, blue: 0.75)]
        case "ocean": [Color(red: 0.2, green: 0.75, blue: 1), Color(red: 0.25, green: 0.5, blue: 0.95), Color(red: 0.35, green: 0.95, blue: 0.95), Color(red: 0.15, green: 0.6, blue: 0.9)]
        case "citrus": [Color(red: 0.75, green: 0.95, blue: 0.3), Color(red: 1, green: 0.85, blue: 0.25), Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.9, green: 1, blue: 0.45)]
        case "pearl": [Color(white: 0.95), Color(red: 0.88, green: 0.9, blue: 0.95), Color.white, Color(red: 0.92, green: 0.9, blue: 0.88)]
        default: [Color(red: 0.31, green: 0.55, blue: 1), Color(red: 0.66, green: 0.42, blue: 1), Color(red: 1, green: 0.44, blue: 0.69), Color(red: 1, green: 0.62, blue: 0.35)]
        }
    }
}

/// The glow: a soft mesh of colour behind the HUD, drifting slowly and brightening with the voice.
private struct HaloGlow: View {
    let state: OverlayState
    @State private var drift = false
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let c = GlowPalette.colors(state.glowPalette)
        let colors: [Color] = [
            .clear, c[0].opacity(0.7), .clear,
            c[1].opacity(0.8), c[2], c[3].opacity(0.8),
            .clear, c[0].opacity(0.5), .clear,
        ]
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [drift ? 0.62 : 0.38, drift ? 0.42 : 0.58], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: colors)
        // An ellipse fitted to the frame that reaches zero before the edges: no hard lines.
        .mask(EllipticalGradient(stops: [
            .init(color: .white, location: 0),
            .init(color: .white.opacity(0.55), location: 0.22),
            .init(color: .white.opacity(0.15), location: 0.38),
            .init(color: .clear, location: 0.5),
        ], center: .center, startRadiusFraction: 0, endRadiusFraction: 1))
        // Breathes while the agent works (scale ≤ 1 so it never reaches the frame's edges).
        .opacity(reduceMotion ? 0.3 : (pulse ? 0.5 : 0.14))
        .scaleEffect(reduceMotion ? 0.96 : (pulse ? 1 : 0.88))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
            withAnimation(.easeInOut(duration: 5).repeatForever(autoreverses: true)) { drift = true }
        }
    }
}

/// Frames of the interactive glass shapes, so clicks elsewhere pass through to the desktop.
final class HUDHitArea {
    var pill: CGRect = .zero
    var card: CGRect = .zero
    var rects: [CGRect] { [pill, card].filter { !$0.isEmpty } }
}
