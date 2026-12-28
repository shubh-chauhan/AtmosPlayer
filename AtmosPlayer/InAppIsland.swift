import SwiftUI

/// The downloads progress while the app is open: a line that fills around the Dynamic Island.
/// iOS hides an app's own Live Activity while that app is on screen, and only iOS can move the
/// clock and signal aside for a wider island.
struct InAppIsland: View {
    @ObservedObject private var controller = DownloadActivityController.shared
    let open: () -> Void

    var body: some View {
        GeometryReader { geo in
            let inset = geo.safeAreaInsets.top
            ZStack(alignment: .top) {
                // Portrait iPhones with a Dynamic Island only (their top inset is 59 pt or more).
                if let state = controller.shown, !Device.isPad, inset >= 58, geo.size.height > geo.size.width {
                    pill(state)
                        // The safe area starts 48 pt below the island's top edge.
                        .offset(y: -48 - Self.margin)
                        .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .animation(DownloadLook.springy, value: controller.shown == nil)
        }
    }

    private func pill(_ state: DownloadAttributes.ContentState) -> some View {
        Button(action: open) {
            NotchOutline()
                .stroke(.white.opacity(0.22), lineWidth: Self.line)
                .overlay {
                    // The app gets every update, so the line shows what has arrived, not an estimate.
                    NotchOutline()
                        .trim(from: 0, to: state.fraction)
                        .stroke(DownloadLook.tint(state.phase), style: StrokeStyle(lineWidth: Self.line, lineCap: .round))
                        .animation(.linear(duration: 0.6), value: state.fraction)
                }
                .padding(Self.line / 2)
                // The cutout is 126 x 37 pt. The clock ends and the signal dots start about 12 pt
                // beside it, so only a thin line fits; anything wider covers them.
                .frame(width: 126 + 2 * Self.margin, height: 37 + 2 * Self.margin)
                .background(.black, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(state.title), \(state.status), \(state.percent) percent")
        .accessibilityHint("Opens Downloads")
    }

    private static let line: CGFloat = 3
    /// How far the line's outer edge is from the cutout.
    private static let margin: CGFloat = 5
}

/// A capsule drawn clockwise from the middle of its top edge, so progress starts there.
private struct NotchOutline: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.height / 2
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.midY), radius: r, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.midY), radius: r, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}
