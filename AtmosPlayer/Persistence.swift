import Foundation

// MARK: - Saved stores on disk

/// The app's own lists (My List, Continue Watching, watched marks, addons, the Stremio library,
/// downloads, stream memory), saved as JSON files in Application Support instead of
/// UserDefaults, which loads everything at launch and slows down as a library grows.
/// A store saved in UserDefaults by an older build is moved over the first time it's read.
enum DiskStore {
    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("stores", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Writes run in order, off the main thread.
    private static let queue = DispatchQueue(label: "atmosplayer.diskstore", qos: .utility)

    static func file(_ key: String) -> URL { folder.appendingPathComponent(key + ".json") }

    /// The saved value, from its file, else from UserDefaults (then moved to a file).
    static func load<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        if let data = try? Data(contentsOf: file(key)) {
            if let value = try? JSONDecoder().decode(T.self, from: data) { return value }
            // Unreadable: kept aside, since the next save would overwrite it for good. The first
            // such copy is the one with your data, so a later one never replaces it.
            let aside = file(key + ".bad")
            if FileManager.default.fileExists(atPath: aside.path) {
                try? data.write(to: file(key + ".bad2"), options: .atomic)
            } else {
                try? data.write(to: aside, options: .atomic)
            }
            return nil
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(T.self, from: data) else { return nil }
        // Same encoder as before, so the bytes move over unchanged.
        if (try? data.write(to: file(key), options: .atomic)) != nil {
            UserDefaults.standard.removeObject(forKey: key)
        }
        return value
    }

    /// A saved list, without the elements that can't be read: one bad entry never costs the rest.
    static func loadList<T: Decodable>(_ key: String, of type: T.Type) -> [T] {
        (load(key, as: [LossyElement<T>].self) ?? []).compactMap(\.value)
    }

    static func save<T: Encodable>(_ value: T, _ key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let url = file(key)
        queue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Saved lists and ratings not touched for a month leave the caches folder.
    static func pruneCaches() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        queue.async {
            for name in ["catalogs-v2", "home-feed", "mdblist-v1"] {
                let folder = caches.appendingPathComponent(name, isDirectory: true)
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for file in files {
                    let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                    if Date().timeIntervalSince(date) > 30 * 86_400 { try? FileManager.default.removeItem(at: file) }
                }
            }
        }
    }

    static func remove(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
        let url = file(key)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }
}

// MARK: - Account writes waiting to be sent

/// Every progress, ✓ mark and history write for Stremio or Trakt is saved here before it is
/// sent and removed once the server has it. One that didn't get through (no signal, server
/// down, app closed) is sent again on the next sync, so nothing you watch is lost.
@MainActor
final class PendingWrites: ObservableObject {
    static let shared = PendingWrites()

    enum Op: Codable, Equatable {
        /// `next`: the episode after a finished one, so the show stays in Continue Watching.
        case stremioProgress(ref: VideoRef, position: Double, duration: Double, at: Date, next: VideoRef? = nil)
        /// `on` / `off` are the marks changed here; only they are applied to Stremio's own.
        /// (Both nil in writes saved by older versions.)
        case stremioWatched(metaId: String, type: String, watched: [String], videoIds: [String]?,
                            on: [String]? = nil, off: [String]? = nil)
        case stremioClear(ref: VideoRef, at: Date? = nil)
        case traktScrobble(ref: VideoRef, progress: Double, at: Date)
        case traktHistory(metaId: String, type: String, videoIds: [String], add: Bool, at: Date)

        /// A newer write with the same key replaces an older one (only the latest state matters).
        var key: String {
            switch self {
            case .stremioProgress(let ref, _, _, _, _): return "sp/\(ref.metaId)"
            case .stremioWatched(let metaId, _, _, _, _, _): return "sw/\(metaId)"
            case .stremioClear(let ref, _): return "sc/\(ref.metaId)"
            case .traktScrobble(let ref, _, _): return "ts/\(ref.videoId)"
            case .traktHistory(let metaId, _, let ids, _, _):
                return "th/\(metaId)/\(ids.sorted().joined(separator: ","))"
            }
        }

        /// The older write this one makes pointless: progress after a dismissal, or the reverse.
        var cancelsKey: String? {
            switch self {
            case .stremioProgress(let ref, _, _, _, _): return "sc/\(ref.metaId)"
            case .stremioClear(let ref, _): return "sp/\(ref.metaId)"
            default: return nil
            }
        }

        /// This write with what an older one for the same title still had to say: ✓ changes add up.
        func merged(over older: Op) -> Op {
            guard case let .stremioWatched(metaId, type, watched, videoIds, on, off) = self,
                  case let .stremioWatched(_, _, oldWatched, oldIds, oldOn, oldOff) = older else { return self }
            let newOn = Set(on ?? watched), newOff = Set(off ?? [])
            let allOn = Set(oldOn ?? oldWatched).subtracting(newOff).union(newOn)
            let allOff = Set(oldOff ?? []).subtracting(newOn).union(newOff)
            return .stremioWatched(metaId: metaId, type: type, watched: watched, videoIds: videoIds ?? oldIds,
                                   on: allOn.sorted(), off: allOff.sorted())
        }

        var isStremio: Bool {
            switch self {
            case .stremioProgress, .stremioWatched, .stremioClear: return true
            default: return false
            }
        }
    }

    private let storeKey = "pendingWrites.v1"
    @Published private(set) var ops: [Op]

    private init() {
        ops = DiskStore.loadList(storeKey, of: Op.self)
    }

    /// Saves a write and returns it as saved (joined with an older one for the same title).
    @discardableResult
    func add(_ op: Op) -> Op {
        let saved = ops.last { $0.key == op.key }.map(op.merged(over:)) ?? op
        ops.removeAll { $0.key == saved.key || $0.key == saved.cancelsKey }
        ops.append(saved)
        // shortcut: at most 300 waiting writes (the oldest go), plenty for weeks offline.
        if ops.count > 300 { ops.removeFirst(ops.count - 300) }
        DiskStore.save(ops, storeKey)
        return saved
    }

    /// This write went through (or never can). A newer one for the same title stays.
    func resolve(_ op: Op) {
        guard ops.contains(op) else { return }
        ops.removeAll { $0 == op }
        DiskStore.save(ops, storeKey)
    }

    /// Writes being sent right now, so a sync doesn't send the same one a second time.
    private var sending: Set<String> = []

    func claim(_ op: Op) -> Bool { sending.insert(op.key).inserted }
    func release(_ op: Op) { sending.remove(op.key) }

    /// Only failures that can pass by themselves are kept: no connection, or a server error.
    static func isTemporary(_ error: Error) -> Bool {
        if error is URLError { return true }
        if let failure = error as? StremioAPI.Failure, case .message(let text) = failure { return text.contains("HTTP 5") }
        return false
    }

    /// Forgets one service's waiting writes (signed out: they belong to that account).
    func drop(stremio: Bool) {
        guard ops.contains(where: { $0.isStremio == stremio }) else { return }
        ops.removeAll { $0.isStremio == stremio }
        DiskStore.save(ops, storeKey)
    }

    var count: Int { ops.count }
}
