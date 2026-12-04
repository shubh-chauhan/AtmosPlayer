import SwiftUI

/// CI preview (`-previewScreen island`): every look of the downloads Live Activity, drawn with
/// the same views the widget extension uses, on mock-ups of the Dynamic Island and Lock Screen.
/// The real island can't be expanded from a script, so this is how those looks get checked.
struct DownloadIslandGallery: View {
    private let now = Date()

    private var running: DownloadAttributes.ContentState {
        let total: Int64 = 4_600_000_000
        return .init(phase: .downloading, title: "Interstellar", subtitle: nil, received: total * 38 / 100,
                     total: total, rate: 42_000_000, updatedAt: now, finished: 1, count: 3, artFile: nil)
    }

    private var episode: DownloadAttributes.ContentState {
        .init(phase: .downloading, title: "Severance", subtitle: "S2E4", received: 120_000_000,
              total: 900_000_000, rate: 9_000_000, updatedAt: now, finished: 0, count: 1, artFile: nil)
    }

    private var done: DownloadAttributes.ContentState {
        var state = running
        state.phase = .done
        state.finished = 3
        state.received = state.total
        return state
    }

    private var failed: DownloadAttributes.ContentState {
        var state = episode
        state.phase = .failed
        return state
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header("Compact")
                compact(running)
                compact(done)
                compact(failed)
                header("Minimal")
                HStack(spacing: 14) {
                    minimal(running)
                    minimal(done)
                    minimal(failed)
                }
                .frame(maxWidth: .infinity)
                header("Expanded")
                expanded(running)
                expanded(done)
                header("Lock Screen")
                DownloadLockScreenView(state: episode, image: nil)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Color(white: 0.13).ignoresSafeArea())
    }

    private func header(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.bold))
            .kerning(1)
            .foregroundStyle(.white.opacity(0.45))
            .padding(.top, 4)
    }

    /// Logo on the left of the camera, ring on the right.
    private func compact(_ state: DownloadAttributes.ContentState) -> some View {
        HStack {
            DownloadIslandLogo(size: 22)
            Spacer()
            DownloadRing(state: state, size: 22)
        }
        .padding(.horizontal, 10)
        .frame(width: 252, height: 37)
        .background(Color.black, in: Capsule())
        .frame(maxWidth: .infinity)
    }

    private func minimal(_ state: DownloadAttributes.ContentState) -> some View {
        DownloadRing(state: state, size: 22)
            .frame(width: 37, height: 37)
            .background(Color.black, in: Circle())
    }

    /// The expanded island's regions: art (leading), title (centre), percent (trailing), bar (bottom).
    private func expanded(_ state: DownloadAttributes.ContentState) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                DownloadArtwork(image: nil, width: 84, height: 48, corner: 10)
                DownloadTitleBlock(state: state, titleSize: 15)
                    .frame(maxWidth: .infinity, alignment: .leading)
                DownloadPercent(state: state, size: 24)
            }
            DownloadExpandedBottom(state: state)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 16)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 44, style: .continuous))
    }
}
