import ActivityKit
import WidgetKit
import SwiftUI

/// Downloads in the Dynamic Island and on the Lock Screen.
///
///  Compact:   [logo]  ◯ ring          Minimal: ◯ ring
///  Expanded:  [art]  Title  S1E2          38%
///                    Downloading 2 of 3
///             ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
///             1.2 GB of 4.5 GB          3:12 left
struct DownloadActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadAttributes.self) { context in
            DownloadLockScreenView(state: context.state,
                                   image: DownloadArtStore.image(context.state.artFile),
                                   isStale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.82))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(DownloadActivityLink.url)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    DownloadArtwork(image: DownloadArtStore.image(state.artFile), width: 84, height: 48, corner: 10)
                        .padding(.leading, 4)
                        .padding(.top, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    DownloadPercent(state: state, size: 24)
                        .padding(.trailing, 6)
                        .padding(.top, 4)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
                DynamicIslandExpandedRegion(.center) {
                    DownloadTitleBlock(state: state, titleSize: 15)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DownloadExpandedBottom(state: state, isStale: context.isStale)
                        .padding(.horizontal, 6)
                        .padding(.top, 6)
                }
            } compactLeading: {
                DownloadIslandLogo(size: 22)
                    .padding(.leading, 2)
            } compactTrailing: {
                DownloadRing(state: state, size: 22, isStale: context.isStale)
                    .padding(.trailing, 2)
            } minimal: {
                DownloadRing(state: state, size: 22, isStale: context.isStale)
            }
            .widgetURL(DownloadActivityLink.url)
            .keylineTint(DownloadLook.tint(state.phase))
        }
    }
}
