import SwiftUI

/// A stationary paper texture shared by the resize handle and water.
struct PreviewGrid: View {
    @Environment(\.displayScale) private var scale
    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let step: CGFloat = 3.5
            let pixel = 1 / max(1,scale)
            func snapped(_ x: CGFloat) -> CGFloat { floor(x / pixel)*pixel + pixel/2 }
            var lines = Path()
            for x in stride(from: step/2, to: size.width, by: step) {
                lines.move(to: CGPoint(x:snapped(x),y:0)); lines.addLine(to: CGPoint(x:snapped(x),y:size.height))
            }
            for y in stride(from: step/2, to: size.height, by: step) {
                lines.move(to: CGPoint(x:0,y:snapped(y))); lines.addLine(to: CGPoint(x:size.width,y:snapped(y)))
            }
            context.stroke(lines, with: .linearGradient(
                Gradient(stops:[.init(color:.clear,location:0),
                                .init(color:Station.ink.opacity(0.014),location:0.25),
                                .init(color:Station.ink.opacity(0.042),location:1)]),
                startPoint:.zero,endPoint:CGPoint(x:0,y:76)),lineWidth:pixel)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}
