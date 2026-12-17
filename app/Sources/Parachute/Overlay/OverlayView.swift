import AppKit
import ParachuteKit
import SwiftUI

/// The click-through layer for one display: a ring around the target being pointed at.
struct OverlayView: View {
    let state: OverlayState
    let displayFrame: CGRect // global points

    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let h = state.highlight, displayFrame.intersects(h) {
                TargetRing(rect: local(h))
                    .transition(.opacity.combined(with: .scale(scale: 1.15)))
            }
        }
        .frame(width: displayFrame.width, height: displayFrame.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.25), value: state.highlight)
    }
}

struct TargetRing: View {
    let rect: CGRect

    var body: some View {
        let r = rect.insetBy(dx: -5, dy: -5)
        RoundedRectangle(cornerRadius: min(r.height, r.width) / 2.2, style: .continuous)
            .strokeBorder(.white, lineWidth: 2.5)
            .shadow(color: .white.opacity(0.7), radius: 10)
            .background(RoundedRectangle(cornerRadius: min(r.height, r.width) / 2.2, style: .continuous)
                .strokeBorder(.black.opacity(0.45), lineWidth: 4.5).padding(-2))
            .frame(width: r.width, height: r.height)
            .offset(x: r.minX, y: r.minY)
    }
}
