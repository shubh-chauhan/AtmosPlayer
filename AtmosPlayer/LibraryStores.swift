import Foundation
import SwiftUI

/// When a video counts as watched to the end: one rule for every list, account and the player.
enum PlaybackEnd {
    /// Shorter than this isn't a title but a stand-in clip ("still downloading…") an addon or
    /// debrid service sends: it is never saved as progress, marked watched or followed by the next.
    static let shortestTitle = 120.0

    /// The credits: the last 5 % (at least two minutes), but never more than the last tenth, so
    /// a short video isn't "watched" from its first second.
    static func tail(of duration: Double) -> Double { min(max(120, duration * 0.05), duration * 0.1) }

    static func reached(_ position: Double, of duration: Double) -> Bool {
        duration > 0 && position > duration - tail(of: duration)
    }
}

/// One playable video in Stremio terms: a movie, or one episode of a series.
struct VideoRef: Hashable, Codable {
    let type: String
    let metaId: String
    /// The id streams are asked for: the movie id, or "tt…:season:episode".
    let videoId: String
    let name: String
    let poster: String?
    /// "S1E2 · Episode title" for episodes, nil for movies.
    let episodeLabel: String?
    /// Landscape artwork (episode still or backdrop) for Continue Watching cards.
    var background: String? = nil

    var displayTitle: String {
        if let episodeLabel { return "\(name) · \(episodeLabel)" }
        return name
    }
}

/// Opening the stream list: the video plus the episodes after it (for "Next episode").
struct StreamsRoute: Hashable {
    let video: VideoRef
    var queue: [VideoRef] = []
    /// "Play from Beginning": the stream picked starts at 0:00.
    var startOver = false
}

/// A title shown in Home / Search, opened into its detail page.
struct MetaRef: Hashable, Codable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    var background: String? = nil
    var logo: String? = nil

    init(id: String, type: String, name: String, poster: String?, background: String? = nil, logo: String? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.poster = poster
        self.background = background
        self.logo = logo
    }

    init(_ preview: MetaPreview) {
        self.init(id: preview.id, type: preview.type, name: preview.name, poster: preview.poster,
                  background: preview.background, logo: preview.logo)
    }
}

/// "My List": titles saved from their detail page.
@MainActor
final class FavoritesStore: ObservableObject {
    @Published private(set) var items: [MetaRef] = []
    private let key = "favorites.v1"

    init() {
        items = DiskStore.load(key, as: [MetaRef].self) ?? []
    }

    func contains(_ id: String) -> Bool { items.contains { $0.id == id } }

    func toggle(_ ref: MetaRef) {
        if contains(ref.id) {
            items.removeAll { $0.id == ref.id }
        } else {
            items.insert(ref, at: 0)
        }
        DiskStore.save(items, key)
    }
}

/// Installed Stremio addons, in the order the user added them. Persisted as the manifest URL
/// plus the manifest JSON, so the app opens without re-fetching every manifest.
@MainActor
final class AddonStore: ObservableObject {
    @Published private(set) var addons: [InstalledAddon] = []
    /// Bumped on every change so screens can reload what depends on the addon list.
    @Published private(set) var revision = 0

    private struct Stored: Codable {
        let url: String
        let manifest: Data
        /// Set only for a second copy of an addon (see `InstalledAddon.id`).
        var id: String?
    }

    /// The app's one store, for work that starts outside a screen (a download's new link).
    private(set) static weak var current: AddonStore?

    private let key = "addons.v1"
    private let seededKey = "addons.seeded"

    init() {
        Self.current = self
        if let stored = DiskStore.load(key, as: [Stored].self) {
            var loaded: [InstalledAddon] = []
            for entry in stored {
                guard let manifest = try? JSONDecoder().decode(StremioManifest.self, from: entry.manifest) else { continue }
                let addon = InstalledAddon(transportURL: entry.url, manifest: manifest, id: entry.id)
                loaded.append(addon)
                manifestCache[addon.id] = entry.manifest
            }
            addons = loaded
        }
        if !UserDefaults.standard.bool(forKey: seededKey) {
            // First launch: Cinemeta, Stremio's official catalog addon, so Discover has something to show.
            Task { [weak self] in
                guard let self else { return }
                if (try? await self.install(StremioClient.cinemetaURL)) != nil {
                    UserDefaults.standard.set(true, forKey: self.seededKey)
                }
            }
        }
    }

    /// Installs (or refreshes) the addon behind a pasted link. Returns its name.
    @discardableResult
    func install(_ raw: String) async throws -> String {
        guard let url = StremioClient.normalizeManifestURL(raw) else { throw StremioError.badURL }
        let (manifest, data) = try await StremioClient.fetchManifest(url)
        let addon = InstalledAddon(transportURL: url.absoluteString, manifest: manifest)
        manifestCache[manifest.id] = data
        // Installing again undoes an earlier removal.
        let removed = (UserDefaults.standard.stringArray(forKey: removedKey) ?? []).filter { $0 != manifest.id }
        UserDefaults.standard.set(removed, forKey: removedKey)
        // Installed by hand: it stays, even when the account stops listing it.
        let fromAccount = (UserDefaults.standard.stringArray(forKey: accountIdsKey) ?? []).filter { $0 != manifest.id }
        UserDefaults.standard.set(fromAccount, forKey: accountIdsKey)
        let byHand = UserDefaults.standard.stringArray(forKey: byHandKey) ?? []
        if !byHand.contains(manifest.id) { UserDefaults.standard.set(byHand + [manifest.id], forKey: byHandKey) }
        if let index = addons.firstIndex(where: { $0.id == manifest.id }) {
            addons[index] = addon
        } else {
            addons.append(addon)
        }
        save()
        return manifest.name
    }

    /// Takes over the addon list of the signed-in Stremio account, in its order. Addons added
    /// only in this app stay, after the account's. Stremio's on-device "local" addon is skipped.
    func adoptAccountAddons(_ collection: [(url: String, manifest: Data)]) {
        var adopted: [InstalledAddon] = []
        let removed = Set(UserDefaults.standard.stringArray(forKey: removedKey) ?? [])
        let byHand = Set(UserDefaults.standard.stringArray(forKey: byHandKey) ?? [])
        var copies: [String: Int] = [:]
        for entry in collection {
            guard let url = URL(string: entry.url), let host = url.host?.lowercased(),
                  host != "127.0.0.1", host != "localhost",
                  let manifest = try? JSONDecoder().decode(StremioManifest.self, from: entry.manifest) else { continue }
            // The same addon can be in the account twice, set up in two ways: both are kept.
            let copy = copies[manifest.id, default: 0] + 1
            copies[manifest.id] = copy
            let addon = InstalledAddon(transportURL: entry.url, manifest: manifest, id: copy > 1 ? "\(manifest.id)#\(copy)" : nil)
            guard !removed.contains(addon.id) else { continue }
            // Installed here by hand, with your own settings in its link: that copy stays.
            if byHand.contains(addon.id), let mine = addons.first(where: { $0.id == addon.id }) {
                adopted.append(mine)
                continue
            }
            adopted.append(addon)
            manifestCache[addon.id] = entry.manifest
        }
        guard !adopted.isEmpty else { return }
        // One that the account listed last time and no longer does was uninstalled in Stremio.
        let previous = Set(UserDefaults.standard.stringArray(forKey: accountIdsKey) ?? [])
        let extras = addons.filter { local in
            !adopted.contains { $0.id == local.id } && !previous.contains(local.id)
        }
        UserDefaults.standard.set(adopted.map(\.id).filter { !byHand.contains($0) }, forKey: accountIdsKey)
        // Your own order from the Stremio tab, once you changed it; new ones go last.
        let order = UserDefaults.standard.stringArray(forKey: Self.orderKey) ?? []
        let merged = Self.sorted(adopted + extras, by: order, id: \.id)
        // Skip the save (and the Home reload it triggers) when nothing changed.
        let unchanged = merged.map { "\($0.id)|\($0.transportURL)" } == addons.map { "\($0.id)|\($0.transportURL)" }
        addons = merged
        UserDefaults.standard.set(true, forKey: seededKey)
        if !unchanged { save() }
    }

    /// The order set by dragging, kept over the account's.
    static let orderKey = "addons.order"

    static func sorted<T>(_ list: [T], by order: [String], id: (T) -> String) -> [T] {
        list.enumerated().sorted { a, b in
            let x = order.firstIndex(of: id(a.element)) ?? .max, y = order.firstIndex(of: id(b.element)) ?? .max
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element)
    }

    /// Addons removed here stay removed even though the Stremio account still lists them.
    private let removedKey = "addons.removed"
    /// Ids the account listed at the last sync, so one uninstalled in Stremio goes here too.
    private let accountIdsKey = "addons.fromAccount"
    /// Ids installed from a link here: a sync never puts the account's version over them.
    private let byHandKey = "addons.byHand"

    func remove(at offsets: IndexSet) {
        var removed = UserDefaults.standard.stringArray(forKey: removedKey) ?? []
        for index in offsets {
            manifestCache[addons[index].id] = nil
            if !removed.contains(addons[index].id) { removed.append(addons[index].id) }
        }
        UserDefaults.standard.set(removed, forKey: removedKey)
        let byHand = (UserDefaults.standard.stringArray(forKey: byHandKey) ?? []).filter { !removed.contains($0) }
        UserDefaults.standard.set(byHand, forKey: byHandKey)
        addons.remove(atOffsets: offsets)
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        addons.move(fromOffsets: source, toOffset: destination)
        UserDefaults.standard.set(addons.map(\.id), forKey: Self.orderKey)
        save()
    }

    func supporting(_ resource: String, type: String, id: String) -> [InstalledAddon] {
        addons.filter { $0.manifest.supports(resource, type: type, id: id) }
    }

    // Raw manifest JSON per addon id, kept so `save` can persist without re-encoding.
    private var manifestCache: [String: Data] = [:]

    private func save() {
        let stored: [Stored] = addons.compactMap { addon in
            guard let json = manifestCache[addon.id] else { return nil }
            return Stored(url: addon.transportURL, manifest: json, id: addon.id == addon.manifest.id ? nil : addon.id)
        }
        DiskStore.save(stored, key)
        revision += 1
    }
}

/// Where you stopped in each movie or episode, for "Continue watching" and resuming.
@MainActor
final class WatchStore: ObservableObject {
    struct Entry: Codable, Identifiable {
        var id: String { ref.videoId }
        let ref: VideoRef
        let position: Double
        let duration: Double
        let updated: Date

        var progress: Double { duration > 0 ? min(position / duration, 1) : 0 }
    }

    /// One Stremio library item's progress, as `StremioAccount` reads it.
    struct StremioSnapshot {
        let ref: VideoRef
        let position: Double
        let duration: Double
        let updated: Date
        let modified: Date
        let continueWatching: Bool
        /// When Stremio last saw it played; nil if never.
        var lastWatched: Date? = nil
    }

    @Published private(set) var entries: [Entry] = []
    /// Set by the app to forward progress to the Stremio account (with the episode after a finished one).
    var onRecord: ((VideoRef, Double, Double, VideoRef?) -> Void)?
    private let key = "watch.v1"
    private let limit = 40

    /// Merges Stremio's Continue Watching: whichever side was watched more recently wins, and
    /// a title cleared in Stremio after it was last watched here leaves the list. One entry per title.
    /// `dropsCleared` is off when progress isn't sent to Stremio: its empty progress then says nothing.
    func mergeFromStremio(_ snapshots: [StremioSnapshot], dropsCleared: Bool = true) {
        var byTitle: [String: Entry] = [:]
        for entry in entries {
            if let existing = byTitle[entry.ref.metaId], existing.updated >= entry.updated { continue }
            byTitle[entry.ref.metaId] = entry
        }
        // Progress older than the last "Clear Continue Watching" stays cleared.
        let clearedAt = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: clearedKey))
        let removedAt = UserDefaults.standard.dictionary(forKey: removedKey) as? [String: Double] ?? [:]
        for snapshot in snapshots {
            // Taken off (or finished) here after Stremio last saw it played: a copy that was
            // already on its way doesn't bring it back.
            if let removed = removedAt[snapshot.ref.metaId], snapshot.updated.timeIntervalSince1970 <= removed { continue }
            let local = byTitle[snapshot.ref.metaId]
            if snapshot.continueWatching {
                if snapshot.updated > clearedAt, local == nil || snapshot.updated > local!.updated {
                    var ref = snapshot.ref
                    // Keep the nicer artwork and episode title known locally for the same episode.
                    if let local, local.ref.videoId == ref.videoId { ref = local.ref }
                    // A millisecond in: Stremio's way of saying "this episode is next".
                    byTitle[snapshot.ref.metaId] = Entry(ref: ref, position: snapshot.position < 1 ? 0 : snapshot.position,
                                                         duration: snapshot.duration, updated: snapshot.updated)
                }
            } else if dropsCleared, let local, snapshot.modified > local.updated + 60,
                      // Only when Stremio knew of this session: a later change to the title (a ✓ on an
                      // old episode, say) doesn't clear a resume point that never reached it.
                      let seen = snapshot.lastWatched, seen > local.updated - 120 {
                byTitle[snapshot.ref.metaId] = nil
            }
        }
        let merged = Array(byTitle.values.sorted { $0.updated > $1.updated }.prefix(limit))
        let same = merged.map { "\($0.id)@\($0.position)" } == entries.map { "\($0.id)@\($0.position)" }
        guard !same else { return }
        entries = merged
        DiskStore.save(merged, key)
    }

    init() {
        entries = DiskStore.loadList(key, of: Entry.self)
    }

    /// Resume point for a video, or nil to start from the beginning.
    func resumePosition(for videoId: String) -> Double? {
        entries.first { $0.ref.videoId == videoId }?.position
    }

    /// Set by the app to clear a title from Stremio's Continue Watching too.
    var onRemove: ((VideoRef) -> Void)?

    /// Saves where playback is. Views under 30 seconds change nothing (so closing a stream
    /// that never started can't wipe a resume point). A finished episode is replaced by the
    /// next one at its start, so the series continues where you are; a finished movie leaves.
    /// `push` sends it to the Stremio account too (on close / background, not every save).
    func record(_ ref: VideoRef, position: Double, duration: Double, next: VideoRef? = nil, push: Bool = true) {
        guard position.isFinite, duration.isFinite, duration >= PlaybackEnd.shortestTitle, position >= 30 else { return }
        let finished = PlaybackEnd.reached(position, of: duration)
        if push { onRecord?(ref, position, duration, finished ? next : nil) }
        if finished { WatchedStore.shared.markFinished(ref) }
        // One entry per title: a new episode replaces the previous one of the same series.
        var updated = entries.filter { $0.ref.videoId != ref.videoId && $0.ref.metaId != ref.metaId }
        if !finished {
            updated.insert(Entry(ref: ref, position: position, duration: duration, updated: Date()), at: 0)
        } else if let next {
            updated.insert(Entry(ref: next, position: 0, duration: 0, updated: Date()), at: 0)
        } else {
            noteRemoved(ref.metaId)
        }
        if updated.count > limit { updated = Array(updated.prefix(limit)) }
        entries = updated
        DiskStore.save(updated, key)
    }

    private let clearedKey = "watch.clearedAt"
    private let removedKey = "watch.removedAt"

    /// When each title last left the list here (the latest 100).
    private func noteRemoved(_ metaId: String) {
        var all = UserDefaults.standard.dictionary(forKey: removedKey) as? [String: Double] ?? [:]
        all[metaId] = Date().timeIntervalSince1970
        if all.count > 100, let oldest = all.min(by: { $0.value < $1.value })?.key { all[oldest] = nil }
        UserDefaults.standard.set(all, forKey: removedKey)
    }

    func clearAll() {
        entries = []
        DiskStore.remove(key)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: clearedKey)
    }

    func remove(_ videoId: String) {
        if let entry = entries.first(where: { $0.ref.videoId == videoId }) {
            noteRemoved(entry.ref.metaId)
            onRemove?(entry.ref)
        }
        entries.removeAll { $0.ref.videoId == videoId }
        DiskStore.save(entries, key)
    }
}

/// Presents the full-screen player from any tab.
@MainActor
final class PlayerCoordinator: ObservableObject {
    @Published var current: PlayItem?
    /// A Continue Watching item the widget asked to resume (its video id).
    @Published var pendingResume: String?

    /// Saves the playing title's place; set by the player while it is open.
    var saveCurrent: (() -> Void)?

    func play(_ item: PlayItem) {
        // Also while a player just closed is still fading out: it hasn't saved yet then, and it
        // won't once this title has taken its place. (Cleared once it has saved.)
        saveCurrent?()
        current = item
    }
}
