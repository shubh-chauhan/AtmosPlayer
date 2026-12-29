import Foundation
import Combine
import Security
import UIKit

/// Your Stremio account: sign in once and the app uses the same addons, library and
/// Continue Watching as the Stremio apps, and sends your progress back to Stremio.
///
/// Talks to api.strem.io, the same API the official apps use. The password is sent only to
/// Stremio and never stored; only the session key Stremio returns is kept, in the Keychain.
@MainActor
final class StremioAccount: ObservableObject {
    @Published private(set) var email: String?
    @Published private(set) var library: [MetaRef] = []
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastError: String?
    /// Settings toggle (bound with @AppStorage in the Addons screen). On unless turned off.
    static let pushProgressKey = "stremio.pushProgress"
    private var pushProgressEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.pushProgressKey) as? Bool ?? true
    }

    var signedIn: Bool { authKey != nil }
    /// Signed in, or Stremio ended the session: changes made meanwhile wait for the next sign-in.
    private var keepsWrites: Bool { authKey != nil || UserDefaults.standard.string(forKey: pendingOwnerKey) != nil }

    private var authKey: String?
    /// The session a sync is running for.
    private var syncingKey: String?
    private let emailKey = "stremio.email"
    private let libraryKey = "stremio.library.v1"

    init() {
        authKey = Keychain.read("stremio.authKey")
        email = UserDefaults.standard.string(forKey: emailKey)
        library = DiskStore.load(libraryKey, as: [MetaRef].self) ?? []
    }

    // MARK: Sign in / out

    func signIn(email: String, password: String) async throws {
        let body: [String: Any] = ["type": "Login", "email": email, "password": password, "facebook": false]
        let result = try await StremioAPI.call("login", body)
        guard let dict = result as? [String: Any], let key = dict["authKey"] as? String else {
            throw StremioAPI.Failure.message("Stremio didn't return a session.")
        }
        authKey = key
        Keychain.write("stremio.authKey", key)
        let user = dict["user"] as? [String: Any]
        let shown = (user?["email"] as? String) ?? email
        self.email = shown
        // Changes kept when a session expired are sent only for the account they were made with.
        if let owner = UserDefaults.standard.string(forKey: pendingOwnerKey), owner.lowercased() != shown.lowercased() {
            PendingWrites.shared.drop(stremio: true)
        }
        UserDefaults.standard.removeObject(forKey: pendingOwnerKey)
        UserDefaults.standard.set(shown, forKey: emailKey)
        // A new sign-in brings the account's Continue Watching, whatever was cleared here before.
        UserDefaults.standard.removeObject(forKey: "watch.clearedAt")
        UserDefaults.standard.removeObject(forKey: "watch.removedAt")
    }

    private let pendingOwnerKey = "stremio.pendingOwner"

    func signOut() { signOut(expired: false) }

    /// `expired`: Stremio ended the session, not you. Changes still waiting are then kept for the
    /// next sign-in to the same account.
    private func signOut(expired: Bool) {
        if let key = authKey, !expired {
            Task { _ = try? await StremioAPI.call("logout", ["type": "Logout", "authKey": key]) }
        }
        if expired {
            UserDefaults.standard.set(email, forKey: pendingOwnerKey)
        } else {
            // Changes still waiting to be sent belong to this account, not the next one.
            PendingWrites.shared.drop(stremio: true)
            UserDefaults.standard.removeObject(forKey: AddonStore.orderKey)
        }
        authKey = nil
        Keychain.delete("stremio.authKey")
        email = nil
        library = []
        lastSync = nil
        UserDefaults.standard.removeObject(forKey: emailKey)
        DiskStore.remove(libraryKey)
        // The addons stay installed and now count as added here.
        UserDefaults.standard.removeObject(forKey: "addons.fromAccount")
    }

    // MARK: Pull from Stremio

    /// Brings in the account's addons, library and Continue Watching.
    /// `ifOlderThan` skips the sync when one ran recently (used when the app comes to the front).
    func sync(addons: AddonStore, watch: WatchStore, ifOlderThan age: TimeInterval = 0) async {
        guard let key = authKey, syncingKey != key else { return }
        if age > 0, let lastSync, Date().timeIntervalSince(lastSync) < age { return }
        syncing = true
        syncingKey = key
        // A sync for an account signed out meanwhile neither blocks the next one's nor ends it.
        defer {
            if syncingKey == key {
                syncingKey = nil
                syncing = false
            }
        }
        // Writes that failed earlier go first, so what's read back includes them.
        await sendPending()
        guard authKey == key else { return }
        do {
            async let addonResult = StremioAPI.call("addonCollectionGet",
                                                    ["type": "AddonCollectionGet", "authKey": key, "update": true])
            async let libraryResult = StremioAPI.call("datastoreGet",
                                                      ["authKey": key, "collection": "libraryItem", "ids": [String](), "all": true])
            let (addonJSON, libraryJSON) = try await (addonResult, libraryResult)
            guard authKey == key else { return }

            // Addons, in the account's order.
            var collection: [(url: String, manifest: Data)] = []
            for entry in ((addonJSON as? [String: Any])?["addons"] as? [Any]) ?? [] {
                guard let entry = entry as? [String: Any],
                      let url = entry["transportUrl"] as? String,
                      let manifest = entry["manifest"] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: manifest) else { continue }
                collection.append((url, data))
            }
            addons.adoptAccountAddons(collection)

            // Library and Continue Watching.
            let items = ((libraryJSON as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.compactMap(LibraryItem.init)
            let saved = items.filter { !$0.removed && !$0.temp && ($0.type == "movie" || $0.type == "series") }
                .sorted { $0.modified > $1.modified }
                .map { MetaRef(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster) }
            library = saved
            DiskStore.save(saved, libraryKey)
            watch.mergeFromStremio(items.map(\.watchSnapshot), dropsCleared: pushProgressEnabled)
            // Watched movies and episodes (the ✓ marks).
            WatchedStore.shared.batch {
                for item in items where item.type == "movie" || item.type == "series" {
                    WatchedStore.shared.adoptRemote(metaId: item.id, type: item.type, field: item.watchedField,
                                                    movieWatched: item.movieWatched, modified: item.modified)
                }
            }

            lastSync = Date()
            lastError = nil
        } catch StremioAPI.Failure.sessionExpired {
            guard authKey == key else { return }
            signOut(expired: true)
            lastError = "Your Stremio session expired. Sign in again."
        } catch {
            guard authKey == key else { return }
            lastError = error.localizedDescription
        }
    }

    // MARK: Push to Stremio

    /// Sends the writes still waiting: made offline, or cut short when the app was closed.
    func sendPending() async {
        guard authKey != nil else { return }
        for op in PendingWrites.shared.ops where op.isStremio { await send(op) }
    }

    /// Account writes run one after another, so two changes to the same library item
    /// (progress and a ✓, say) can't overwrite each other.
    private var writeChain: Task<Void, Never>?

    /// Each gets background time: the last one is usually made as you leave the app.
    private func serialized(_ work: @escaping @MainActor () async -> Void) async {
        let background = BackgroundTime("Stremio sync")
        let previous = writeChain
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        writeChain = task
        await task.value
        background.end()
    }

    /// Sends one saved write. It leaves the waiting list only when Stremio has it, or when
    /// trying again can't help.
    private func send(_ op: PendingWrites.Op) async {
        await serialized {
            // Gone: a newer write took its place, or it was sent already.
            guard let key = self.authKey, PendingWrites.shared.ops.contains(op) else { return }
            do {
                switch op {
                case let .stremioProgress(ref, position, duration, at, next):
                    try await self.writeProgress(ref, position: position, duration: duration, at: at, next: next, key: key)
                case let .stremioWatched(metaId, type, watched, videoIds, on, off):
                    try await self.writeWatched(metaId: metaId, type: type, watched: Set(watched), videoIds: videoIds,
                                                on: Set(on ?? watched), off: Set(off ?? []), key: key)
                case let .stremioClear(ref, at):
                    try await self.writeClear(ref, at: at, key: key)
                default:
                    break
                }
                PendingWrites.shared.resolve(op)
            } catch StremioAPI.Failure.sessionExpired {
                // Kept: the next sync asks you to sign in again, then it is sent.
                LogStore.shared.append("Stremio write waits: the session expired")
            } catch {
                LogStore.shared.append("Stremio write failed: \(error.localizedDescription)")
                if !PendingWrites.isTemporary(error) { PendingWrites.shared.resolve(op) }
            }
        }
    }

    private func item(_ id: String, key: String) async throws -> [String: Any]? {
        let found = try await StremioAPI.call("datastoreGet",
                                              ["authKey": key, "collection": "libraryItem", "ids": [id], "all": false])
        return (found as? [Any])?.first as? [String: Any]
    }

    private func put(_ item: [String: Any], key: String) async throws {
        _ = try await StremioAPI.call("datastorePut", ["authKey": key, "collection": "libraryItem", "changes": [item]])
    }

    /// Sends a title's changed ✓ marks to Stremio (what its "Mark as watched" does). Only the
    /// change is applied to Stremio's current marks, so marks made in other Stremio apps stay.
    func pushWatched(metaId: String, type: String, watched: Set<String>, videoIds: [String]?,
                     change: (ids: [String], on: Bool)) async {
        guard keepsWrites else { return }
        await send(PendingWrites.shared.add(.stremioWatched(metaId: metaId, type: type, watched: Array(watched),
                                                            videoIds: videoIds, on: change.on ? change.ids : [],
                                                            off: change.on ? [] : change.ids)))
    }

    private func writeWatched(metaId: String, type: String, watched: Set<String>, videoIds: [String]?,
                              on: Set<String>, off: Set<String>, key: String) async throws {
        var item = try await item(metaId, key: key)
        let theirs = ((item?["state"] as? [String: Any])?["watched"] as? String) ?? ""
        // The episode list Stremio's field is counted along, with the marks it reads as: the
        // addon's own list (from the page, else its saved details), else Cinemeta's.
        var lists: [[String]] = []
        if type == "series" {
            if let videoIds, !videoIds.isEmpty { lists.append(videoIds) }
            if let saved = await MetaResolver.savedVideoIds(type: type, id: metaId) { lists.append(saved) }
        }
        func readable() -> (ids: [String], marks: Set<String>)? {
            for list in lists {
                if theirs.isEmpty { return (list, []) }
                if let marks = WatchedBitfield.decode(theirs, videoIds: list) { return (list, marks) }
            }
            return nil
        }
        var read = readable()
        if item == nil || (type == "series" && read == nil) {
            let meta = await Cinemeta.meta(type: type, id: metaId)
            if let ids = meta?.videos.map(\.id), !ids.isEmpty {
                lists.append(ids)
                read = read ?? readable()
            }
            if item == nil {
                let now = StremioAPI.timestamp(Date())
                // Titles Cinemeta doesn't know (anime ids): the name from their own page.
                let page = await MetaResolver.savedMeta(type: type, id: metaId)
                item = [
                    "_id": metaId, "name": meta?.name ?? page?.name ?? "", "type": type,
                    "poster": meta?.poster ?? page?.poster ?? "",
                    "posterShape": "poster", "removed": true, "temp": true, "_ctime": now,
                    "behaviorHints": ["defaultVideoId": NSNull(), "featuredVideoId": NSNull(), "hasScheduledVideos": false],
                ]
            }
        }
        guard var item else { return }
        var state = (item["state"] as? [String: Any]) ?? [
            "timeWatched": 0, "overallTimeWatched": 0, "timesWatched": 0, "flaggedWatched": 0,
            "watched": "", "noNotif": false, "timeOffset": 0, "duration": 0,
        ]
        if type == "series" {
            // No episode list yet: kept, and sent again on a later sync.
            if lists.isEmpty { throw URLError(.resourceUnavailable) }
            guard let read else {
                // Writing now would wipe marks this app can't read. The ✓ stays on this device.
                LogStore.shared.append("Stremio's marks for \(metaId) can't be read with this episode list; left alone")
                return
            }
            // Nothing marked there yet: everything marked here goes along.
            let marks = (theirs.isEmpty ? watched : read.marks).union(on).subtracting(off)
            guard let field = WatchedBitfield.encode(marks, videoIds: read.ids) else { return }
            state["watched"] = field
        } else {
            // Any mark: an addon's own details can carry another id than the list did.
            let seen = !watched.isEmpty
            state["flaggedWatched"] = seen ? 1 : 0
            let times = (state["timesWatched"] as? NSNumber)?.intValue ?? 0
            state["timesWatched"] = seen ? max(times, 1) : 0
            if seen { state["timeOffset"] = 0 }
        }
        item["state"] = state
        item["_mtime"] = StremioAPI.timestamp(Date())
        try await put(item, key: key)
    }

    /// Takes a title off Stremio's Continue Watching (what Stremio's own "dismiss" does).
    func clearProgress(_ ref: VideoRef) async {
        guard keepsWrites else { return }
        await send(PendingWrites.shared.add(.stremioClear(ref: ref, at: Date())))
    }

    private func writeClear(_ ref: VideoRef, at: Date?, key: String) async throws {
        guard var item = try await item(ref.metaId, key: key),
              var state = item["state"] as? [String: Any] else { return }
        // Dismissed offline, then watched again somewhere else: that wins.
        if let at, let theirs = StremioAPI.date(state["lastWatched"]), theirs > at { return }
        state["timeOffset"] = 0
        item["state"] = state
        item["_mtime"] = StremioAPI.timestamp(Date())
        try await put(item, key: key)
    }

    /// Called when the player closes, so Stremio's Continue Watching matches where you stopped.
    /// `next` is the episode after a finished one: Stremio then keeps the show, on that episode.
    func pushProgress(_ ref: VideoRef, position: Double, duration: Double, next: VideoRef? = nil, at: Date = Date()) async {
        guard pushProgressEnabled, keepsWrites, position.isFinite, duration.isFinite, position >= 30 else { return }
        await send(PendingWrites.shared.add(.stremioProgress(ref: ref, position: position, duration: duration, at: at, next: next)))
    }

    private func writeProgress(_ ref: VideoRef, position: Double, duration: Double, at: Date, next: VideoRef?,
                               key: String) async throws {
        let now = StremioAPI.timestamp(at)
        // Start from the latest copy on the server so nothing else in the item is lost.
        var item = try await item(ref.metaId, key: key) ?? [
            "_id": ref.metaId, "name": ref.name, "type": ref.type, "poster": ref.poster ?? "",
            "posterShape": "poster", "removed": true, "temp": true, "_ctime": now,
            "behaviorHints": ["defaultVideoId": NSNull(), "featuredVideoId": NSNull(), "hasScheduledVideos": false],
        ]
        // Stremio's player does the same: a title taken off the library still shows in Continue Watching.
        if (item["removed"] as? Bool) == true { item["temp"] = true }
        if (item["name"] as? String ?? "").isEmpty { item["name"] = ref.name }
        if (item["poster"] as? String ?? "").isEmpty { item["poster"] = ref.poster ?? "" }
        var state = (item["state"] as? [String: Any]) ?? [
            "timeWatched": 0, "overallTimeWatched": 0, "timesWatched": 0, "flaggedWatched": 0,
            "watched": "", "noNotif": false,
        ]
        // A write saved while offline never replaces something watched later elsewhere, and one
        // that did arrive before the app was closed isn't counted twice (times are kept to the ms).
        if let theirs = StremioAPI.date(state["lastWatched"]), theirs.timeIntervalSince(at) > -0.002 { return }
        let previousOffset = (state["timeOffset"] as? NSNumber)?.doubleValue ?? 0
        let watchedMore = max(0, position * 1000 - previousOffset)
        state["lastWatched"] = now
        state["video_id"] = ref.videoId
        state["duration"] = Int(duration * 1000)
        state["timeWatched"] = ((state["timeWatched"] as? NSNumber)?.intValue ?? 0) + Int(watchedMore)
        state["overallTimeWatched"] = ((state["overallTimeWatched"] as? NSNumber)?.intValue ?? 0) + Int(watchedMore)
        if PlaybackEnd.reached(position, of: duration) {
            state["timeOffset"] = 0
            state["timesWatched"] = ((state["timesWatched"] as? NSNumber)?.intValue ?? 0) + 1
            if ref.type == "movie" { state["flaggedWatched"] = 1 }
            if let next {
                // As Stremio's own player does: the next episode, "started" by a millisecond,
                // so the show stays in Continue Watching on every device.
                state["video_id"] = next.videoId
                state["timeOffset"] = 1
            }
        } else {
            state["timeOffset"] = Int(position * 1000)
        }
        item["state"] = state
        item["_mtime"] = now
        try await put(item, key: key)
    }
}

/// Time to finish a write after you leave the app, given back when iOS says it is up (an app
/// that keeps it is closed).
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// The parts of a Stremio library item the app uses.
struct LibraryItem {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let removed: Bool
    let temp: Bool
    let modified: Date
    let lastWatched: Date?
    let videoId: String?
    let offset: Double
    let duration: Double
    let watchedField: String?
    let movieWatched: Bool

    init?(_ json: [String: Any]) {
        guard let id = json["_id"] as? String, let type = json["type"] as? String else { return nil }
        self.id = id
        self.type = type
        name = (json["name"] as? String) ?? ""
        let rawPoster = json["poster"] as? String
        poster = (rawPoster?.isEmpty ?? true) ? nil : rawPoster
        removed = (json["removed"] as? Bool) ?? false
        temp = (json["temp"] as? Bool) ?? false
        modified = StremioAPI.date(json["_mtime"]) ?? .distantPast
        let state = (json["state"] as? [String: Any]) ?? [:]
        lastWatched = StremioAPI.date(state["lastWatched"])
        let video = state["video_id"] as? String
        videoId = (video?.isEmpty ?? true) ? nil : video
        offset = ((state["timeOffset"] as? NSNumber)?.doubleValue ?? 0) / 1000
        duration = ((state["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
        watchedField = state["watched"] as? String
        movieWatched = ((state["flaggedWatched"] as? NSNumber)?.intValue ?? 0) > 0
            || ((state["timesWatched"] as? NSNumber)?.intValue ?? 0) > 0
    }

    /// Stremio's own rule for Continue Watching.
    var inContinueWatching: Bool { type != "other" && (!removed || temp) && offset > 0 }

    var watchSnapshot: WatchStore.StremioSnapshot {
        let video = videoId ?? id
        return WatchStore.StremioSnapshot(
            ref: VideoRef(type: type, metaId: id, videoId: video, name: name, poster: poster,
                          episodeLabel: Self.episodeLabel(video, metaId: id)),
            position: offset, duration: duration,
            updated: lastWatched ?? modified, modified: modified,
            continueWatching: inContinueWatching, lastWatched: lastWatched)
    }

    /// "tt123:2:5" → "S2E5"; "kitsu:1376:5" → "E5". Only what follows the title's own id is
    /// read, so a number inside the id (Kitsu's 1376) is never taken for a season.
    static func episodeLabel(_ videoId: String, metaId: String) -> String? {
        guard videoId.hasPrefix(metaId + ":") else { return nil }
        let numbers = videoId.dropFirst(metaId.count + 1).split(separator: ":").map { Int($0) }
        switch numbers.count {
        case 2: if let season = numbers[0], let episode = numbers[1] { return "S\(season)E\(episode)" }
        case 1: if let episode = numbers[0] { return "E\(episode)" }
        default: break
        }
        return nil
    }
}

enum StremioAPI {
    enum Failure: LocalizedError {
        case message(String)
        /// Stremio couldn't answer just now: worth trying again later.
        case unavailable(String)
        case sessionExpired

        var errorDescription: String? {
            switch self {
            case .message(let text), .unavailable(let text): return text
            case .sessionExpired: return "Your Stremio session expired."
            }
        }
    }

    static func call(_ method: String, _ body: [String: Any]) async throws -> Any {
        var request = URLRequest(url: URL(string: "https://api.strem.io/api/\(method)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let code = (response as? HTTPURLResponse)?.statusCode, code >= 500 || code == 429 || code == 408 {
            throw Failure.unavailable("Stremio is busy (HTTP \(code)).")
        }
        let json = try? JSONSerialization.jsonObject(with: data)
        if let error = (json as? [String: Any])?["error"], !(error is NSNull) {
            let info = error as? [String: Any]
            let message = (info?["message"] as? String) ?? (error as? String) ?? "Stremio returned an error."
            let code = (info?["code"] as? NSNumber)?.intValue
            // Code 1 is "session does not exist" in Stremio's API.
            if code == 1 || message.localizedCaseInsensitiveContains("session") { throw Failure.sessionExpired }
            throw Failure.message(message)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.message("Stremio answered with HTTP \(http.statusCode).")
        }
        guard let result = (json as? [String: Any])?["result"] else {
            // Not Stremio's own words (a Wi-Fi sign-in page, say).
            throw Failure.unavailable("Unexpected answer from Stremio.")
        }
        return result
    }

    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainFormatter = ISO8601DateFormatter()

    static func timestamp(_ date: Date) -> String { formatter.string(from: date) }

    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return formatter.date(from: text) ?? plainFormatter.date(from: text)
    }
}

/// Minimal Keychain storage for the Stremio session key.
enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "AtmosPlayer",
         kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ key: String, _ value: String) {
        delete(key)
        var item = query(key)
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
