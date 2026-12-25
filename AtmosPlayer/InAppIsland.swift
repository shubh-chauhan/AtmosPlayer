import SwiftUI

/// The downloads progress around the Dynamic Island while the app is open: the logo on the left
/// of the notch and the ring on the right, like the Live Activity. iOS hides an app's own Live
/// Activity while that app is on screen, so the app draws the same thing itself.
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
                        .offset(y: -48)
                        .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .animation(DownloadLook.springy, value: controller.shown == nil)
        }
    }

    private func pill(_ state: DownloadAttributes.ContentState) -> some View {
        Button(action: open) {
            HStack {
                DownloadIslandLogo(size: 21)
                Spacer()
                // The app gets every update, so the ring shows what has arrived, not the estimate.
                DownloadRing(state: state, size: 22, isStale: true)
            }
            .padding(.horizontal, 9)
            // The cutout is 126 pt wide; the rest is room for the logo and the ring.
            .frame(width: 210, height: 37)
            .background(.black, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(state.title), \(state.status), \(state.percent) percent")
        .accessibilityHint("Opens Downloads")
    }
}
