import Foundation

/// One addon stream, kept so it can be played again without asking the addons.
struct SavedStream: Codable, Hashable {
    let addonId: String
    let videoId: String
    let url: String?
    let infoHash: String?
    let fileIdx: Int?
    let sources: [String]
    let fileMustInclude: [String]
    let headers: [String: String]
    let bingeGroup: String?
    /// The addon's own name / description for the stream.
    let label: String?
    let saved: Date

    init(_ stream: StremioStream, addonId: String, videoId: String) {
        self.addonId = addonId
        self.videoId = videoId
        url = stream.url
        infoHash = stream.infoHash
        fileIdx = stream.fileIdx
        sources = stream.sources
        fileMustInclude = stream.fileMustInclude
        headers = stream.requestHeaders
        bingeGroup = stream.bingeGroup
        label = Self.label(of: stream)
        saved = Date()
    }

    static func label(of stream: StremioStream) -> String {
        [stream.name, stream.title ?? stream.description].compactMap { $0 }.joined(separator: " · ")
    }

    /// This same release in a fresh answer from its addon, under a link other than the one that
    /// stopped working: the same torrent file, else the same description, else the same release group.
    func renewed(in streams: [StremioStream]) -> StremioStream? {
        let others = streams.filter { $0.playableURL != nil && $0.playableURL != playableURL }
        if let infoHash,
           let same = others.first(where: { $0.infoHash?.lowercased() == infoHash.lowercased() && $0.fileIdx == fileIdx }) {
            return same
        }
        if let label, !label.isEmpty, let same = others.first(where: { Self.label(of: $0) == label }) { return same }
        // Still offered under the same link: that one gets another try, not a stranger of its group.
        guard let bingeGroup, !streams.contains(where: { $0.playableURL != nil && $0.playableURL == playableURL }) else { return nil }
        return others.first { $0.bingeGroup == bingeGroup }
    }

    var isTorrent: Bool { url == nil && infoHash != nil }

    /// Rebuilt each time, so a torrent follows the streaming server address currently set.
    var playableURL: URL? {
        StremioStream.makeURL(url: url, infoHash: infoHash, fileIdx: fileIdx, sources: sources,
                              fileMustInclude: fileMustInclude)
    }

    /// Whether `stream` (from a fresh addon answer) is this same stream.
    func matches(_ stream: StremioStream) -> Bool {
        if let infoHash, let other = stream.infoHash {
            return infoHash.lowercased() == other.lowercased() && fileIdx == stream.fileIdx
        }
        if let url, let other = stream.url { return url == other }
        return false
    }
}

/// The last stream played for each title, like Stremio's stream memory: Play and Continue
/// Watching start it straight away, and other episodes look for the same release.
@MainActor
final class LastStreamStore {
    static let shared = LastStreamStore()

    private let key = "lastStreams.v1"
    private var byTitle: [String: SavedStream] = [:]

    private init() {
        byTitle = DiskStore.load(key, as: [String: SavedStream].self) ?? [:]
    }

    func stream(forTitle metaId: String) -> SavedStream? { byTitle[metaId] }

    func remember(_ stream: SavedStream, forTitle metaId: String) {
        byTitle[metaId] = stream
        // Keep the newest 300 titles.
        if byTitle.count > 300 {
            let oldest = byTitle.sorted { $0.value.saved < $1.value.saved }.prefix(byTitle.count - 300)
            for (key, _) in oldest { byTitle[key] = nil }
        }
        DiskStore.save(byTitle, key)
    }

    func forget(_ metaId: String) {
        guard byTitle.removeValue(forKey: metaId) != nil else { return }
        DiskStore.save(byTitle, key)
    }
}

/// Starting playback the way Stremio does when you press Play.
enum QuickPlay {
    /// Builds the player item for a video from a stream (the player remembers it when it loads).
    @MainActor
    static func item(video: VideoRef, queue: [VideoRef], stream: SavedStream) -> PlayItem? {
        guard let url = stream.playableURL else { return nil }
        return PlayItem(url: url, title: video.displayTitle, headers: stream.headers, watch: video,
                        queue: queue, addonId: stream.addonId, bingeGroup: stream.bingeGroup,
                        poster: video.poster, stream: stream)
    }

    /// The stream to start without showing the list:
    /// - the exact stream last played for this movie / episode, or
    /// - for another episode of a series, the same release (bingeGroup) from the same addon, or
    /// - with "Play starts the best stream" on (Settings), the best one your addons have.
    /// Returns nil when the user should pick from the stream list.
    @MainActor
    static func resolve(video: VideoRef, queue: [VideoRef], addons: AddonStore) async -> PlayItem? {
        if let saved = downloaded(video, queue: queue) { return saved }
        if let last = LastStreamStore.shared.stream(forTitle: video.metaId) {
            if last.videoId == video.videoId {
                return item(video: video, queue: queue, stream: last)
            }
            if let group = last.bingeGroup,
               let addon = addons.addons.first(where: { $0.id == last.addonId }),
               addon.manifest.supports("stream", type: video.type, id: video.videoId),
               let streams = try? await StremioClient.streams(addon, type: video.type, id: video.videoId),
               let match = streams.first(where: { $0.bingeGroup == group && $0.playableURL != nil }) {
                return item(video: video, queue: queue,
                            stream: SavedStream(match, addonId: addon.id, videoId: video.videoId))
            }
        }
        return autoPickOn ? await best(video: video, queue: queue, addons: addons) : nil
    }

    /// The downloaded copy of this movie / episode, which plays offline too.
    @MainActor
    static func downloaded(_ video: VideoRef, queue: [VideoRef]) -> PlayItem? {
        let downloads = DownloadStore.shared
        guard let saved = downloads.finished(video.videoId), let url = downloads.fileURL(saved) else { return nil }
        return DownloadPlayback.item(saved, url: url, queue: queue)
    }

    /// The episodes after `video`. A downloaded one doesn't wait for the network: after 2 s (or
    /// with no answer) the episodes on this device follow.
    @MainActor
    static func queue(after video: VideoRef, addons: AddonStore) async -> [VideoRef] {
        guard video.type == "series", DownloadStore.shared.finished(video.videoId) != nil else {
            return await EpisodeQueue.queue(after: video, addons: addons)
        }
        let lookup = Task { @MainActor in await EpisodeQueue.queue(after: video, addons: addons) }
        let found: [VideoRef] = await withCheckedContinuation { continuation in
            var answered = false
            func answer(_ list: [VideoRef]) {
                guard !answered else { return }
                answered = true
                continuation.resume(returning: list)
            }
            Task { @MainActor in answer(await lookup.value) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                answer([])
            }
        }
        return found.isEmpty ? following(video, in: DownloadStore.shared.entries.filter { $0.phase == .done }.map(\.video)) : found
    }

    /// The videos of the same show that come after `video`, by season and episode.
    @MainActor
    static func following(_ video: VideoRef, in saved: [VideoRef]) -> [VideoRef] {
        guard let current = TraktAccount.episodeNumbers(video.videoId) else { return [] }
        return saved.compactMap { ref -> (ref: VideoRef, code: (Int, Int))? in
            guard ref.metaId == video.metaId, let code = TraktAccount.episodeNumbers(ref.videoId), code > current else { return nil }
            return (ref, code)
        }
        .sorted { $0.code < $1.code }.map(\.ref)
    }

    /// The same release under a new link, for when the one playing stopped working (debrid links
    /// expire). Nil when its addon has none; another release is yours to choose.
    @MainActor
    static func renewed(_ item: PlayItem, addons: AddonStore) async -> PlayItem? {
        guard let old = item.stream, let video = item.watch,
              let addon = addons.addons.first(where: { $0.id == old.addonId }),
              let streams = try? await StremioClient.streams(addon, type: video.type, id: video.videoId),
              let match = old.renewed(in: streams) else { return nil }
        var fresh = Self.item(video: video, queue: item.queue,
                              stream: SavedStream(match, addonId: addon.id, videoId: video.videoId))
        fresh?.startOver = item.startOver
        return fresh
    }

    static let autoPickKey = "streams.autoPickBest"
    /// Off unless turned on: the first play of a title opens the stream list, so you choose.
    static var autoPickOn: Bool { Prefs.bool(autoPickKey, default: false) }

    /// Every addon asked at once (10 s at most); the best playable stream that passes your saved
    /// filters starts: resolution, then Dolby Vision / HDR, then Atmos and lossless sound, then
    /// source, the first addon in your order winning a tie. Never a camera recording.
    @MainActor
    static func best(video: VideoRef, queue: [VideoRef], addons: AddonStore) async -> PlayItem? {
        let sources = addons.supporting("stream", type: video.type, id: video.videoId)
        guard !sources.isEmpty else { return nil }
        let selected = StreamFilterStore.decode(UserDefaults.standard.string(forKey: StreamFilterStore.key) ?? "")
        let found = await ask(sources, for: video)
        guard let pick = pickBest(sources.indices.map { found[$0] ?? [] }, selected: selected) else { return nil }
        return item(video: video, queue: queue,
                    stream: SavedStream(pick.stream, addonId: sources[pick.addon].id, videoId: video.videoId))
    }

    /// Every addon's streams for a video, asked at once, by the addon's place in `sources`.
    /// Addons that haven't answered after 10 s are left out. `onPartial` gets what is in so far
    /// after each answer.
    @MainActor
    static func ask(_ sources: [InstalledAddon], for video: VideoRef,
                    onPartial: (@MainActor ([Int: [StremioStream]]) -> Void)? = nil) async -> [Int: [StremioStream]] {
        guard !sources.isEmpty else { return [:] }
        return await withTaskGroup(of: (Int, [StremioStream]).self) { group in
            for (index, addon) in sources.enumerated() {
                group.addTask { (index, (try? await StremioClient.streams(addon, type: video.type, id: video.videoId)) ?? []) }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return (-1, [])
            }
            var out: [Int: [StremioStream]] = [:]
            for await (index, streams) in group {
                if index < 0 { break }
                out[index] = streams
                await onPartial?(out)
                if out.count == sources.count { break }
            }
            group.cancelAll()
            return out
        }
    }

    /// The best stream across addons' answers (in addon order): highest quality score among
    /// playable ones that pass `selected`, earliest on a tie. No camera recordings.
    static func pickBest(_ answers: [[StremioStream]], selected: Set<StreamFilter>) -> (addon: Int, stream: StremioStream)? {
        var pick: (addon: Int, stream: StremioStream, score: Int)?
        for (index, streams) in answers.enumerated() {
            for stream in streams where stream.playableURL != nil && stream.traits.source != .cam
                && StreamFilter.matches(stream.traits, selected: selected) {
                let score = stream.traits.qualityScore
                if pick == nil || score > pick!.score { pick = (index, stream, score) }
            }
        }
        return pick.map { ($0.addon, $0.stream) }
    }
}
