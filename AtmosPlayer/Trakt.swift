import Foundation
import SwiftUI
import AuthenticationServices
import CryptoKit

// MARK: - Trakt
//
// Optional: connect a Trakt account to send what you watch there (scrobbling), keep ✓ marks
// in step with Trakt's history, rate titles, and get Trakt's recommendations on Home.
// API: trakt.docs.apiary.io (v2). Sign-in happens on Trakt's own page (no password passes
// through the app): with PKCE (what Trakt's current developer portal issues: a Client ID and no
// secret), Trakt's sign-in page opens in a browser sheet and returns to atmosplayer://trakt;
// apps that do have a secret use the device code flow instead (enter a code at trakt.tv/activate).
// Tokens are kept in the Keychain.
//
// The client id (and an optional secret) come from the TRAKT_CLIENT_ID / TRAKT_CLIENT_SECRET repo
// secrets, scrambled into Info.plist like TMDB's token. Without an id Trakt stays off and
// Settings says how to turn it on.

enum TraktConfig {
    static let clientId: String? = TMDB.descramble(Bundle.main.object(forInfoDictionaryKey: "TraktClientID") as? String)
    static let clientSecret: String? = TMDB.descramble(Bundle.main.object(forInfoDictionaryKey: "TraktClientSecret") as? String)
    static var isConfigured: Bool { clientId != nil }
    /// Set as the app's Redirect URI in Trakt's developer settings.
    static let redirectURI = "atmosplayer://trakt"
}

/// PKCE (RFC 7636): a random verifier kept in the app, and its SHA-256 sent with the sign-in.
enum PKCE {
    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return base64url(Data(bytes))
    }

    static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Where the sign-in sheet is shown: the app's front window.
private final class SignInAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
        }
    }
}

@MainActor
final class TraktAccount: ObservableObject {
    static let shared = TraktAccount()

    /// The code to enter at the activation page while connecting.
    struct Pairing: Equatable {
        let userCode: String
        let url: String
        let expires: Date
    }

    private struct Tokens: Codable {
        var access: String
        var refresh: String
        var expires: Date
    }

    @Published private(set) var username: String?
    @Published private(set) var pairing: Pairing?
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastError: String?
    /// Your Trakt ratings (1…10) by IMDb id.
    @Published private(set) var ratings: [String: Int] = [:]
    /// Trakt's recommendations for you, IMDb id → TMDB ref, best first.
    @Published private(set) var recommended: [(imdb: String, tmdb: IDMap.TMDBRef)] = []

    var connected: Bool { tokens != nil }
    /// Trakt ended the session, not you: what you watch meanwhile waits for the next sign-in.
    /// (Disconnecting forgets the name.)
    private var signInExpired: Bool { tokens == nil && UserDefaults.standard.string(forKey: userKey) != nil }

    private var tokens: Tokens?
    private var pairingTask: Task<Void, Never>?
    private let tokenKey = "trakt.tokens"
    private let userKey = "trakt.username"
    private let ratingsKey = "trakt.ratings.v1"
    private static let base = "https://api.trakt.tv"

    private init() {
        if let raw = Keychain.read(tokenKey), let data = raw.data(using: .utf8) {
            tokens = try? JSONDecoder().decode(Tokens.self, from: data)
        }
        username = UserDefaults.standard.string(forKey: userKey)
        ratings = DiskStore.load(ratingsKey, as: [String: Int].self) ?? [:]
    }

    // MARK: Connect

    /// Signs in on Trakt's page: PKCE when the app has no secret, else the device code flow.
    func connect() {
        guard TraktConfig.isConfigured, let clientId = TraktConfig.clientId else { return }
        pairingTask?.cancel()
        lastError = nil
        if TraktConfig.clientSecret == nil {
            pairingTask = Task { await signInWithPKCE(clientId: clientId) }
            return
        }
        pairingTask = Task {
            guard let reply = try? await send("POST", "/oauth/device/code", body: ["client_id": clientId], auth: false),
                  reply.1 == 200,
                  let json = try? JSONSerialization.jsonObject(with: reply.0) as? [String: Any],
                  let deviceCode = json["device_code"] as? String,
                  let userCode = json["user_code"] as? String else {
                lastError = "Couldn't reach Trakt. Try again."
                return
            }
            let url = json["verification_url"] as? String ?? "https://trakt.tv/activate"
            let interval = max((json["interval"] as? NSNumber)?.doubleValue ?? 5, 1)
            let lifetime = (json["expires_in"] as? NSNumber)?.doubleValue ?? 600
            pairing = Pairing(userCode: userCode, url: url, expires: Date().addingTimeInterval(lifetime))
            await poll(deviceCode: deviceCode, every: interval, until: Date().addingTimeInterval(lifetime))
        }
    }

    private var authSession: ASWebAuthenticationSession?
    private let anchor = SignInAnchor()
    @Published private(set) var signingIn = false

    private func signInWithPKCE(clientId: String) async {
        let verifier = PKCE.verifier()
        let state = UUID().uuidString
        var components = URLComponents(string: "https://trakt.tv/oauth/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: TraktConfig.redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = components.url else { return }
        signingIn = true
        defer { signingIn = false }
        let callback: URL? = await withCheckedContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "atmosplayer") { url, _ in
                continuation.resume(returning: url)
            }
            session.presentationContextProvider = anchor
            authSession = session
            if !session.start() { continuation.resume(returning: nil) }
        }
        authSession = nil
        guard let callback else { return }   // closed by you
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else {
            lastError = items.first(where: { $0.name == "error" }) != nil
                ? "Sign-in was cancelled on Trakt." : "Trakt didn't finish the sign-in. Try again."
            return
        }
        let body = ["code": code, "client_id": clientId, "redirect_uri": TraktConfig.redirectURI,
                    "grant_type": "authorization_code", "code_verifier": verifier]
        guard let reply = try? await send("POST", "/oauth/token", body: body, auth: false),
              reply.1 == 200, store(tokensFrom: reply.0) else {
            lastError = "Couldn't finish signing in to Trakt. Check the app's Redirect URI is \(TraktConfig.redirectURI)."
            return
        }
        Haptics.success()
        await loadUsername()
        await sync()
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairing = nil
    }

    private func poll(deviceCode: String, every interval: Double, until deadline: Date) async {
        guard let clientId = TraktConfig.clientId, let secret = TraktConfig.clientSecret else { return }
        var wait = interval
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let body = ["code": deviceCode, "client_id": clientId, "client_secret": secret]
            guard let reply = try? await send("POST", "/oauth/device/token", body: body, auth: false) else { continue }
            switch reply.1 {
            case 200:
                guard store(tokensFrom: reply.0) else { break }
                pairing = nil
                Haptics.success()
                await loadUsername()
                await sync()
                return
            case 400:
                continue   // waiting for you to enter the code
            case 429:
                wait += 1  // asked to slow down
            default:
                // 404 invalid, 409 already used, 410 expired, 418 denied.
                lastError = reply.1 == 418 ? "The request was denied on Trakt." : "The code expired. Try again."
                pairing = nil
                return
            }
        }
        if !Task.isCancelled {
            lastError = "The code expired. Try again."
            pairing = nil
        }
    }

    @discardableResult
    private func store(tokensFrom data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String,
              let refresh = json["refresh_token"] as? String else { return false }
        let lifetime = (json["expires_in"] as? NSNumber)?.doubleValue ?? 7 * 24 * 3600
        let created = (json["created_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970
        let new = Tokens(access: access, refresh: refresh, expires: Date(timeIntervalSince1970: created + lifetime))
        tokens = new
        if let encoded = try? JSONEncoder().encode(new), let text = String(data: encoded, encoding: .utf8) {
            Keychain.write(tokenKey, text)
        }
        objectWillChange.send()
        return true
    }

    func disconnect() {
        if let access = tokens?.access, let clientId = TraktConfig.clientId {
            var body = ["token": access, "client_id": clientId]
            if let secret = TraktConfig.clientSecret { body["client_secret"] = secret }
            Task { _ = try? await send("POST", "/oauth/revoke", body: body, auth: false) }
        }
        tokens = nil
        Keychain.delete(tokenKey)
        username = nil
        UserDefaults.standard.removeObject(forKey: userKey)
        ratings = [:]
        DiskStore.remove(ratingsKey)
        recommended = []
        lastSync = nil
        PendingWrites.shared.drop(stremio: false)
        WatchedStore.shared.forgetTrakt()
    }

    private func loadUsername() async {
        guard let reply = try? await send("GET", "/users/settings"), reply.1 == 200,
              let json = try? JSONSerialization.jsonObject(with: reply.0) as? [String: Any],
              let user = json["user"] as? [String: Any] else { return }
        let name = (user["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? user["username"] as? String
        // Another account than the one whose sign-in expired: that one's waiting changes and marks
        // aren't this one's.
        if let before = UserDefaults.standard.string(forKey: userKey), before != name {
            PendingWrites.shared.drop(stremio: false)
            WatchedStore.shared.forgetTrakt()
        }
        username = name
        UserDefaults.standard.set(name, forKey: userKey)
    }

    // MARK: Requests

    /// One API call. Signed-in calls refresh an expired token first, and once more on a 401.
    private func send(_ method: String, _ path: String, body: Any? = nil, auth: Bool = true,
                      retried: Bool = false) async throws -> (Data, Int) {
        guard let clientId = TraktConfig.clientId, let url = URL(string: Self.base + path) else { throw URLError(.badURL) }
        if auth, let tokens, tokens.expires.timeIntervalSinceNow < 3600 { await refreshTokens() }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(clientId, forHTTPHeaderField: "trakt-api-key")
        if auth {
            guard let access = tokens?.access else { throw URLError(.userAuthenticationRequired) }
            request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401, auth, !retried {
            await refreshTokens()
            return try await send(method, path, body: body, auth: auth, retried: true)
        }
        if code == 429, !retried {
            let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2
            try? await Task.sleep(nanoseconds: UInt64(min(after, 10) * 1_000_000_000))
            return try await send(method, path, body: body, auth: auth, retried: true)
        }
        return (data, code)
    }

    /// The refresh under way: concurrent calls wait for it instead of spending the refresh
    /// token twice (the second use is refused, which would sign you out).
    private var refreshing: Task<Void, Never>?

    private func refreshTokens() async {
        if let refreshing { return await refreshing.value }
        let task = Task { await performRefresh() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func performRefresh() async {
        guard let refresh = tokens?.refresh, let clientId = TraktConfig.clientId else { return }
        var body = ["refresh_token": refresh, "client_id": clientId, "grant_type": "refresh_token"]
        if let secret = TraktConfig.clientSecret {
            body["client_secret"] = secret
            body["redirect_uri"] = "urn:ietf:wg:oauth:2.0:oob"
        } else {
            body["redirect_uri"] = TraktConfig.redirectURI
        }
        guard let reply = try? await send("POST", "/oauth/token", body: body, auth: false) else { return }
        // Disconnected while asking: stay that way.
        guard tokens?.refresh == refresh else { return }
        if reply.1 == 200 {
            store(tokensFrom: reply.0)
        } else if reply.1 == 400 || reply.1 == 401 {
            // The refresh token was revoked: sign in again.
            lastError = "Your Trakt sign-in expired. Connect again."
            tokens = nil
            username = nil
            Keychain.delete(tokenKey)
        }
    }

    // MARK: Bodies

    /// The JSON Trakt uses for a movie, or a show's episode, by IMDb id. Nil for other ids.
    static func item(_ ref: VideoRef) -> [String: Any]? {
        guard ref.metaId.hasPrefix("tt") else { return nil }
        if ref.type == "movie" { return ["movie": ["ids": ["imdb": ref.metaId]]] }
        guard let pair = episodeNumbers(ref.videoId) else { return nil }
        return ["show": ["ids": ["imdb": ref.metaId]], "episode": ["season": pair.0, "number": pair.1]]
    }

    /// "tt123:2:5" → (2, 5).
    nonisolated static func episodeNumbers(_ videoId: String) -> (Int, Int)? {
        let parts = videoId.split(separator: ":")
        guard parts.count == 3, let season = Int(parts[1]), let episode = Int(parts[2]) else { return nil }
        return (season, episode)
    }

    /// The body for /sync/history: movies by id, episodes grouped by show and season.
    static func historyBody(metaId: String, type: String, videoIds: [String], at: Date?) -> [String: Any]? {
        guard metaId.hasPrefix("tt") else { return nil }
        var stamp: [String: Any] = [:]
        if let at { stamp["watched_at"] = StremioAPI.timestamp(at) }
        if type == "movie" {
            let movie: [String: Any] = ["ids": ["imdb": metaId]]
            return ["movies": [movie.merging(stamp) { a, _ in a }]]
        }
        var bySeason: [Int: [Int]] = [:]
        for id in videoIds {
            if let pair = episodeNumbers(id) { bySeason[pair.0, default: []].append(pair.1) }
        }
        guard !bySeason.isEmpty else { return nil }
        let seasons: [[String: Any]] = bySeason.keys.sorted().map { season -> [String: Any] in
            let episodes: [[String: Any]] = (bySeason[season] ?? []).sorted().map { number -> [String: Any] in
                let episode: [String: Any] = ["number": number]
                return episode.merging(stamp) { a, _ in a }
            }
            return ["number": season, "episodes": episodes]
        }
        return ["shows": [["ids": ["imdb": metaId], "seasons": seasons]]]
    }

    // MARK: Writes

    /// When the player closes: Trakt saves the position, or marks it watched past 80 %.
    func scrobble(_ ref: VideoRef, position: Double, duration: Double, at: Date = Date()) async {
        guard connected || signInExpired, duration > 0, position.isFinite, Self.item(ref) != nil else { return }
        let progress = min(max(position / duration * 100, 0), 100)
        await send(PendingWrites.shared.add(.traktScrobble(ref: ref, progress: progress, at: at)))
    }

    /// ✓ marks set or cleared by hand go to Trakt's history.
    func pushHistory(metaId: String, type: String, videoIds: [String], add: Bool, at: Date = Date()) async {
        guard connected || signInExpired, Self.historyBody(metaId: metaId, type: type, videoIds: videoIds, at: nil) != nil else { return }
        await send(PendingWrites.shared.add(.traktHistory(metaId: metaId, type: type, videoIds: videoIds, add: add, at: at)))
    }

    /// The call for a waiting write. A finished title sent late goes to the history with the
    /// time it was watched: a scrobble has no time of its own and would count as watched now.
    static func request(for op: PendingWrites.Op, now: Date = Date()) -> (path: String, body: [String: Any])? {
        switch op {
        case let .traktScrobble(ref, progress, at):
            if progress >= 80, now.timeIntervalSince(at) > 600 {
                return historyBody(metaId: ref.metaId, type: ref.type, videoIds: [ref.videoId], at: at).map { ("/sync/history", $0) }
            }
            guard var body = item(ref) else { return nil }
            body["progress"] = progress
            return ("/scrobble/stop", body)
        case let .traktHistory(metaId, type, videoIds, add, at):
            return historyBody(metaId: metaId, type: type, videoIds: videoIds, at: add ? at : nil)
                .map { (add ? "/sync/history" : "/sync/history/remove", $0) }
        default:
            return nil
        }
    }

    /// Sends one saved write; it is forgotten once Trakt has it, or refuses it for good.
    private func send(_ op: PendingWrites.Op) async {
        guard PendingWrites.shared.ops.contains(op), PendingWrites.shared.claim(op) else { return }
        let background = BackgroundTime("Trakt sync")
        await deliver(op)
        PendingWrites.shared.release(op)
        // Changed again meanwhile (✓ on, then off): the newer one goes out now too.
        if let newer = PendingWrites.shared.ops.first(where: { $0.key == op.key && $0 != op }) { await send(newer) }
        background.end()
    }

    private func deliver(_ op: PendingWrites.Op) async {
        guard let request = Self.request(for: op) else { return PendingWrites.shared.resolve(op) }
        // No answer: it stays and goes out with the next sync.
        guard let (_, code) = try? await send("POST", request.path, body: request.body) else { return }
        // 401: signed out by Trakt; kept for when you connect again. 409: it has this one already.
        if code < 500, code != 429, code != 401, code != 0 { PendingWrites.shared.resolve(op) }
    }

    /// Rates a title 1…10 on Trakt, or clears the rating (nil).
    func rate(metaId: String, type: String, rating: Int?) async {
        guard connected, metaId.hasPrefix("tt") else { return }
        let key = type == "movie" ? "movies" : "shows"
        var entry: [String: Any] = ["ids": ["imdb": metaId]]
        if let rating { entry["rating"] = rating }
        let previous = ratings[metaId]
        ratings[metaId] = rating
        DiskStore.save(ratings, ratingsKey)
        let ok = (try? await send("POST", rating == nil ? "/sync/ratings/remove" : "/sync/ratings", body: [key: [entry]]))
            .map { (200..<300).contains($0.1) } ?? false
        if !ok {
            ratings[metaId] = previous
            DiskStore.save(ratings, ratingsKey)
            lastError = "Couldn't save the rating on Trakt."
        }
    }

    private func sendPending() async {
        for op in PendingWrites.shared.ops where !op.isStremio { await send(op) }
    }

    // MARK: Sync

    /// Sends what's waiting, then brings in Trakt's watched history, your ratings and
    /// Trakt's recommendations. `ifOlderThan` skips it when one ran recently.
    func sync(ifOlderThan age: TimeInterval = 0) async {
        guard connected, !syncing else { return }
        if age > 0, let lastSync, Date().timeIntervalSince(lastSync) < age { return }
        syncing = true
        defer { syncing = false }
        if username == nil { await loadUsername() }
        await sendPending()

        let started = Date()
        // Seasons and episodes only come when asked for.
        async let movies = fetchAll("/sync/watched/movies", limit: 250)
        async let shows = fetchAll("/sync/watched/shows?extended=progress", limit: 100)
        async let movieRatings = fetchAll("/sync/ratings/movies", limit: 250)
        async let showRatings = fetchAll("/sync/ratings/shows", limit: 250)
        async let recMovies = fetchList("/recommendations/movies?limit=20&ignore_collected=true")
        async let recShows = fetchList("/recommendations/shows?limit=20&ignore_collected=true")
        let (watchedMovies, watchedShows) = await (movies, shows)
        let (rated1, rated2) = await (movieRatings, showRatings)
        let (rec1, rec2) = await (recMovies, recShows)
        // Disconnected while the answers were on their way: nothing is brought back.
        guard connected else { return }
        guard watchedMovies != nil || watchedShows != nil else {
            lastError = "Couldn't reach Trakt."
            return
        }

        // Marked here while the lists were on their way: they don't know about it yet.
        let waiting = Set(PendingWrites.shared.ops.compactMap { op -> String? in
            if case let .traktHistory(metaId, _, _, _, _) = op { return metaId }
            return nil
        })
        func newerHere(_ id: String) -> Bool {
            waiting.contains(id) || (WatchedStore.shared.records[id]?.changed ?? .distantPast) > started
        }
        WatchedStore.shared.batch {
        var listedMovies = Set<String>(), listedShows = Set<String>()
        for entry in watchedMovies ?? [] {
            guard let imdb = Self.imdb(entry["movie"]) else { continue }
            listedMovies.insert(imdb)
            if newerHere(imdb) { continue }
            WatchedStore.shared.adoptTrakt(metaId: imdb, ids: [imdb])
        }
        for entry in watchedShows ?? [] {
            guard let imdb = Self.imdb(entry["show"]) else { continue }
            listedShows.insert(imdb)
            if newerHere(imdb) { continue }
            var ids = Set<String>()
            for season in (entry["seasons"] as? [[String: Any]]) ?? [] {
                guard let number = (season["number"] as? NSNumber)?.intValue else { continue }
                for episode in (season["episodes"] as? [[String: Any]]) ?? [] {
                    if let index = (episode["number"] as? NSNumber)?.intValue { ids.insert("\(imdb):\(number):\(index)") }
                }
            }
            if !ids.isEmpty { WatchedStore.shared.adoptTrakt(metaId: imdb, ids: ids) }
        }
        // Taken off your Trakt history altogether.
        if watchedMovies != nil { WatchedStore.shared.dropFromTrakt(notIn: listedMovies, series: false) }
        if watchedShows != nil { WatchedStore.shared.dropFromTrakt(notIn: listedShows, series: true) }
        }

        if rated1 != nil || rated2 != nil {
            // One of the two lists didn't answer: its ratings stay as they were.
            var all: [String: Int] = rated1 != nil && rated2 != nil ? [:] : ratings
            for entry in (rated1 ?? []) + (rated2 ?? []) {
                guard let rating = (entry["rating"] as? NSNumber)?.intValue,
                      let imdb = Self.imdb(entry["movie"] ?? entry["show"]) else { continue }
                all[imdb] = rating
            }
            ratings = all
            DiskStore.save(all, ratingsKey)
        }

        var picks: [(imdb: String, tmdb: IDMap.TMDBRef)] = []
        for (list, kind) in [(rec1 ?? [], IDMap.TMDBRef.Kind.movie), (rec2 ?? [], .tv)] {
            for entry in list {
                guard let ids = entry["ids"] as? [String: Any], let imdb = ids["imdb"] as? String, imdb.hasPrefix("tt"),
                      let tmdb = (ids["tmdb"] as? NSNumber)?.intValue else { continue }
                let ref = IDMap.TMDBRef(kind: kind, id: tmdb)
                IDMap.record(imdb: imdb, tmdb: ref)
                picks.append((imdb, ref))
            }
        }
        // Movies and shows taken in turn, so neither crowds out the other.
        let half = picks.filter { $0.tmdb.kind == .movie }, other = picks.filter { $0.tmdb.kind == .tv }
        recommended = (0..<max(half.count, other.count)).flatMap { i in
            [i < half.count ? half[i] : nil, i < other.count ? other[i] : nil].compactMap { $0 }
        }

        lastSync = Date()
        lastError = nil
    }

    /// Every page of a list. Nil when any of them fails: a list with a part missing would look
    /// like titles taken off your Trakt.
    private func fetchAll(_ path: String, limit: Int) async -> [[String: Any]]? {
        var all: [[String: Any]] = []
        var seen = Set<Int>()
        // shortcut: at most 200 pages (20,000 shows).
        for page in 1...200 {
            guard let items = await fetchList("\(path)\(path.contains("?") ? "&" : "?")page=\(page)&limit=\(limit)") else { return nil }
            // Until a page brings nothing new: Trakt may send shorter pages than asked for, and
            // a list it doesn't page is the same every time.
            let fresh = items.filter { item in
                guard let ids = ((item["movie"] ?? item["show"]) as? [String: Any])?["ids"] as? [String: Any],
                      let id = (ids["trakt"] as? NSNumber)?.intValue else { return false }
                return seen.insert(id).inserted
            }
            if fresh.isEmpty { return all }
            all += fresh
        }
        return nil
    }

    private func fetchList(_ path: String) async -> [[String: Any]]? {
        guard let reply = try? await send("GET", path), reply.1 == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: reply.0)) as? [[String: Any]]
    }

    private static func imdb(_ media: Any?) -> String? {
        guard let media = media as? [String: Any], let ids = media["ids"] as? [String: Any],
              let imdb = ids["imdb"] as? String, imdb.hasPrefix("tt") else { return nil }
        return imdb
    }
}

/// Rate a title on Trakt from its page: hearts 1…10, the way Trakt rates.
struct TraktRatingMenu<RatingLabel: View>: View {
    let metaId: String
    let type: String
    /// Drawn with your current rating (nil when unrated).
    @ViewBuilder let label: (Int?) -> RatingLabel
    @ObservedObject private var trakt = TraktAccount.shared

    var body: some View {
        let current = trakt.ratings[metaId]
        Menu {
            ForEach((1...10).reversed(), id: \.self) { value in
                Button {
                    Task { await trakt.rate(metaId: metaId, type: type, rating: value) }
                } label: {
                    if current == value {
                        Label("\(value) – \(Self.word(value))", systemImage: "checkmark")
                    } else {
                        Text("\(value) – \(Self.word(value))")
                    }
                }
            }
            if current != nil {
                Divider()
                Button("Remove Rating", systemImage: "xmark", role: .destructive) {
                    Task { await trakt.rate(metaId: metaId, type: type, rating: nil) }
                }
            }
        } label: {
            label(current)
        }
        .sensoryFeedback(.success, trigger: current)
        .accessibilityLabel(current.map { "Your Trakt rating: \($0) out of 10" } ?? "Rate on Trakt")
    }

    private static func word(_ value: Int) -> String {
        ["Weak Sauce", "Terrible", "Bad", "Poor", "Meh", "Fair", "Good", "Great", "Superb", "Totally Ninja!"][value - 1]
    }
}
