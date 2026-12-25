import Foundation
import ActivityKit
import SwiftUI
import UIKit

/// The Live Activity shown in the Dynamic Island and on the Lock Screen while downloads run.
/// One activity covers every download that is running (the "batch").
struct DownloadAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable { case downloading, done, failed }

        var phase: Phase
        /// The title shown: the download that is running (or the one that just finished).
        var title: String
        /// "S1E2" for an episode.
        var subtitle: String?
        /// Bytes across the whole batch (finished downloads count in full).
        var received: Int64
        var total: Int64
        /// Measured speed in bytes per second; 0 while it isn't known yet.
        var rate: Double
        /// When `received` was measured.
        var updatedAt: Date
        /// Downloads finished in this batch, and how many the batch has.
        var finished: Int
        var count: Int
        /// The artwork's file name in `SharedContainer.activityArtFolder`.
        var artFile: String?
    }
}

extension DownloadAttributes.ContentState {
    /// Padding on the time estimate, so the bar that moves by itself does not run ahead of
    /// the real download.
    static let estimatePadding = 1.1

    var fraction: Double {
        if phase == .done { return 1 }
        return total > 0 ? min(max(Double(received) / Double(total), 0), 1) : 0
    }

    /// When the batch should finish at the measured speed.
    var estimatedEnd: Date? {
        guard phase == .downloading, rate > 1, total > 0, received < total else { return nil }
        return updatedAt.addingTimeInterval(Double(total - received) / rate * Self.estimatePadding)
    }

    /// A time range that makes a timer-driven progress view show `fraction` at `updatedAt` and
    /// 100 % at `estimatedEnd`. The system moves the ring and the bar along this range by itself,
    /// so they keep moving while the app is suspended in the background.
    var progressRange: ClosedRange<Date>? {
        guard let end = estimatedEnd else { return nil }
        let f = fraction
        guard f < 0.995 else { return nil }
        let now = updatedAt.timeIntervalSinceReferenceDate
        let finish = end.timeIntervalSinceReferenceDate
        let start = (now - f * finish) / (1 - f)
        guard start < now else { return nil }
        return Date(timeIntervalSinceReferenceDate: start)...end
    }

    /// "2 of 3" while several run.
    var position: String? {
        guard count > 1 else { return nil }
        return "\(min(finished + 1, count)) of \(count)"
    }

    /// The short line under the title.
    var status: String {
        switch phase {
        case .downloading:
            if let position { return "Downloading \(position)" }
            return "Downloading"
        case .done:
            return count > 1 ? "\(count) downloads ready" : "Ready to watch"
        case .failed:
            return "Download failed · Tap to retry"
        }
    }

    /// "1.2 GB of 4.5 GB".
    var sizes: String? {
        guard total > 0 else { return nil }
        let f = ByteCountFormatter()
        f.countStyle = .file
        if phase == .done { return f.string(fromByteCount: total) }
        return "\(f.string(fromByteCount: received)) of \(f.string(fromByteCount: total))"
    }

    var percent: Int { Int((fraction * 100).rounded(.down)) }
}

/// Tapping the activity opens the Downloads list.
enum DownloadActivityLink {
    static let url = URL(string: "atmosplayer://downloads")!
}

// MARK: - Look

enum DownloadLook {
    /// The icon's red.
    static let accent = Color(red: 1.0, green: 0.30, blue: 0.26)
    static let warm = Color(red: 1.0, green: 0.56, blue: 0.36)
    static let deep = Color(red: 0.55, green: 0.08, blue: 0.10)
    static let done = Color(red: 0.2, green: 0.84, blue: 0.45)
    static let failed = Color.orange
    static let springy = Animation.spring(response: 0.5, dampingFraction: 0.72)

    static func tint(_ phase: DownloadAttributes.ContentState.Phase) -> Color {
        switch phase {
        case .downloading: return accent
        case .done: return done
        case .failed: return failed
        }
    }
}

/// Artwork the app wrote to the App Group for the activity.
enum DownloadArtStore {
    static func image(_ file: String?) -> UIImage? {
        guard let file, let folder = SharedContainer.activityArtFolder else { return nil }
        return UIImage(contentsOfFile: folder.appendingPathComponent(file).path)
    }
}

// MARK: - Pieces shared by the Dynamic Island, the Lock Screen and the in-app preview

/// The app's mark, white on the island's black.
struct DownloadIslandLogo: View {
    var size: CGFloat = 22

    var body: some View {
        Image("IslandLogo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel("Atmos Player")
    }
}

/// The progress ring (compact and minimal). It turns into a tick or a warning at the end.
struct DownloadRing: View {
    let state: DownloadAttributes.ContentState
    var size: CGFloat = 22
    var isStale = false

    var body: some View {
        ZStack {
            switch state.phase {
            case .downloading:
                ring
                    .overlay {
                        Image(systemName: "arrow.down")
                            .font(.system(size: size * 0.4, weight: .heavy))
                            .foregroundStyle(.white)
                    }
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.white, DownloadLook.done)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.white, DownloadLook.failed)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .frame(width: size, height: size)
        .animation(DownloadLook.springy, value: state.phase)
    }

    @ViewBuilder
    private var ring: some View {
        #if WIDGET_EXTENSION
        systemRing
        #else
        // Inside the app (the CI gallery) a circular ProgressView is drawn as a spinner, so the
        // ring the island shows is drawn by hand here.
        DownloadDrawnRing(state: state, isStale: isStale)
        #endif
    }

    @ViewBuilder
    private var systemRing: some View {
        if let range = state.progressRange, !isStale {
            ProgressView(timerInterval: range, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.circular)
            .tint(DownloadLook.accent)
        } else {
            ProgressView(value: state.fraction) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.circular)
            .tint(DownloadLook.accent)
        }
    }
}

/// The island's ring, drawn by hand for in-app previews. It moves along the same time range.
struct DownloadDrawnRing: View {
    let state: DownloadAttributes.ContentState
    var isStale = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25)) { timeline in
            let value = progress(at: timeline.date)
            ZStack {
                Circle().stroke(DownloadLook.accent.opacity(0.25), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: value)
                    .stroke(DownloadLook.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .padding(1.5)
        }
    }

    private func progress(at date: Date) -> Double {
        guard let range = state.progressRange, !isStale else { return state.fraction }
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        return min(max(date.timeIntervalSince(range.lowerBound) / span, 0), 1)
    }
}

/// The straight bar (expanded island and Lock Screen).
struct DownloadBar: View {
    let state: DownloadAttributes.ContentState
    var isStale = false

    var body: some View {
        Group {
            if state.phase == .downloading, let range = state.progressRange, !isStale {
                ProgressView(timerInterval: range, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: state.fraction) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            }
        }
        .progressViewStyle(.linear)
        .tint(DownloadLook.tint(state.phase))
        .animation(DownloadLook.springy, value: state.phase)
    }
}

/// The title's artwork, or a placeholder in the brand colours.
struct DownloadArtwork: View {
    let image: UIImage?
    var width: CGFloat = 84
    var height: CGFloat = 48
    var corner: CGFloat = 10

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(colors: [DownloadLook.warm, DownloadLook.accent, DownloadLook.deep],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .opacity(0.55)
                Image(systemName: "film.stack.fill")
                    .font(.system(size: height * 0.38, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
    }
}

/// "38%" that rolls its digits when it changes, or the end symbol.
struct DownloadPercent: View {
    let state: DownloadAttributes.ContentState
    var size: CGFloat = 24

    var body: some View {
        ZStack(alignment: .trailing) {
            switch state.phase {
            case .downloading:
                Text("\(state.percent)%")
                    .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(value: Double(state.percent)))
                    .transition(.opacity)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white, DownloadLook.done)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white, DownloadLook.failed)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .animation(DownloadLook.springy, value: state.phase)
        .animation(.easeOut(duration: 0.4), value: state.percent)
    }
}

/// Title and status, side by side with the artwork.
struct DownloadTitleBlock: View {
    let state: DownloadAttributes.ContentState
    var titleSize: CGFloat = 15

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(state.title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let subtitle = state.subtitle {
                    Text(subtitle)
                        .font(.system(size: titleSize - 3, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            // A new title slides up when the next download in the batch takes over.
            .id(state.title)
            .transition(.push(from: .bottom))
            Text(state.status)
                .font(.system(size: titleSize - 3, weight: .medium))
                .foregroundStyle(state.phase == .downloading ? Color.white.opacity(0.6) : DownloadLook.tint(state.phase))
                .lineLimit(1)
                .contentTransition(.opacity)
        }
        .animation(DownloadLook.springy, value: state.title)
    }
}

/// Sizes on the left, time left on the right, under the bar.
struct DownloadFootnote: View {
    let state: DownloadAttributes.ContentState
    var isStale = false

    var body: some View {
        HStack {
            if let sizes = state.sizes {
                Text(sizes)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 8)
            if state.phase == .downloading {
                if let end = state.estimatedEnd, !isStale, end > state.updatedAt {
                    HStack(spacing: 3) {
                        Text(timerInterval: state.updatedAt...end, countsDown: true, showsHours: true)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 64, alignment: .trailing)
                        Text("left")
                    }
                } else {
                    Text(isStale ? "Finishing…" : "Starting…")
                }
            }
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.55))
        .lineLimit(1)
    }
}

/// The expanded Dynamic Island, as one block (the in-app preview lays it out the same way the
/// island's regions do).
struct DownloadExpandedBottom: View {
    let state: DownloadAttributes.ContentState
    var isStale = false

    var body: some View {
        VStack(spacing: 6) {
            DownloadBar(state: state, isStale: isStale)
            DownloadFootnote(state: state, isStale: isStale)
        }
    }
}

/// The Lock Screen (and notification banner) card.
struct DownloadLockScreenView: View {
    let state: DownloadAttributes.ContentState
    let image: UIImage?
    var isStale = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                DownloadArtwork(image: image, width: 96, height: 54, corner: 10)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        DownloadIslandLogo(size: 14)
                        Text("ATMOS PLAYER")
                            .font(.system(size: 10, weight: .bold))
                            .kerning(1.2)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    DownloadTitleBlock(state: state, titleSize: 16)
                }
                Spacer(minLength: 0)
                DownloadPercent(state: state, size: 22)
            }
            DownloadExpandedBottom(state: state, isStale: isStale)
        }
        .padding(16)
    }
}
