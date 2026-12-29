import SwiftUI
import Combine
import Network

/// Every addon's streams for what is playing, inside the player: pick one and it carries on from
/// the same place. In the order chosen in the stream list (best first unless you changed it),
/// within your saved filters.
struct PlayerStreamsPanel: View {
    let video: VideoRef
    let current: SavedStream?
    let onPick: (SavedStream) -> Void
    @EnvironmentObject private var addons: AddonStore

    private struct Choice: Identifiable {
        let id: String
        let addonId: String
        let addonName: String
        let stream: StremioStream
    }

    @State private var choices: [Choice] = []
    @State private var loading = true
    @State private var answers: [Int: [StremioStream]] = [:]
    @State private var overdue = false

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(choices) { choice in
                VStack(alignment: .leading, spacing: 4) {
                    Text(choice.addonName).font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.5))
                    StreamRow(stream: choice.stream, isLast: isPlaying(choice)) {
                        Haptics.play()
                        onPick(SavedStream(choice.stream, addonId: choice.addonId, videoId: video.videoId))
                    }
                }
            }
            if loading {
                ProgressView("Asking your addons").frame(maxWidth: .infinity).padding(.vertical, 20)
            } else if choices.isEmpty {
                Text("Your addons have no other stream for this right now.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            }
        }
        .task { await load() }
    }

    private func isPlaying(_ choice: Choice) -> Bool {
        guard let current, current.addonId == choice.addonId else { return false }
        return current.matches(choice.stream)
    }

    /// Every answer at once if they are quick. After 2.5 s, what is in so far; later answers go
    /// below it, so no row moves away from under a finger.
    private func load() async {
        let sources = addons.supporting("stream", type: video.type, id: video.videoId)
        let early = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            overdue = true
            show(answers, from: sources, final: false)
        }
        defer { early.cancel() }
        let found = await QuickPlay.ask(sources, for: video) { partial in
            answers = partial
            if overdue { show(partial, from: sources, final: false) }
        }
        guard !Task.isCancelled else { return }
        early.cancel()
        show(found, from: sources, final: true)
        loading = false
    }

    private func show(_ found: [Int: [StremioStream]], from sources: [InstalledAddon], final: Bool) {
        let selected = StreamFilterStore.decode(UserDefaults.standard.string(forKey: StreamFilterStore.key) ?? "")
        var all: [Choice] = []
        for (index, addon) in sources.enumerated() {
            for (place, stream) in (found[index] ?? []).enumerated() where stream.playableURL != nil {
                all.append(Choice(id: "\(index)/\(place)", addonId: addon.id, addonName: addon.manifest.name, stream: stream))
            }
        }
        // Your filters, unless nothing passes them once every answer is in.
        let passing = all.filter { StreamFilter.matches($0.stream.traits, selected: selected) }
        let saved = UserDefaults.standard.string(forKey: StreamSort.key).flatMap(StreamSort.init) ?? .addon
        let wanted = (saved == .addon ? .quality : saved).sorted(final && passing.isEmpty ? all : passing) { $0.stream.traits }
        let shown = Set(choices.map(\.id))
        choices += wanted.filter { !shown.contains($0.id) }
    }
}

/// Whether the device has a network connection at the moment.
@MainActor
final class Connection: ObservableObject {
    static let shared = Connection()
    private let monitor = NWPathMonitor()
    @Published private(set) var online = true
    /// Low Data Mode is on for this network.
    private(set) var lowData = false

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status != .unsatisfied
            let lowData = path.isConstrained
            Task { @MainActor in
                Connection.shared.lowData = lowData
                if Connection.shared.online != online { Connection.shared.online = online }
            }
        }
        monitor.start(queue: DispatchQueue(label: "atmosplayer.connection"))
    }

    /// Returns at once when online, else when the connection is back (or after `seconds`).
    func waitUntilOnline(atMost seconds: Int) async {
        for _ in 0..<seconds where !online {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}
