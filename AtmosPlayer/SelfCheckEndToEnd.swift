#if DEBUG
import Foundation
import EngineBundle

/// The app's own network code against a pretend Stremio account and addon: sign-in, sync,
/// progress, ✓ marks, no connection, server trouble, an expired session, dead links and the
/// real engine's answer to one. Run by CI after the pure checks (see `SelfCheck`).
@MainActor
enum EndToEnd {
    static func run(_ expect: (Bool, String) -> Void) async {
        URLProtocol.registerClass(FakeStremio.self)
        defer { URLProtocol.unregisterClass(FakeStremio.self) }
        let fake = FakeStremio.server
        let account = StremioAccount(), addons = AddonStore(), watch = WatchStore()
        account.signOut()
        PendingWrites.shared.drop(stremio: true)
        watch.clearAll()
        UserDefaults.standard.removeObject(forKey: "watch.clearedAt")

        // Addons: a pasted stremio:// link with settings in its path, and one that isn't there.
        let name = try? await addons.install("stremio://\(FakeStremio.addonHost)/key%7Cvalue/manifest.json")
        expect(name == "Fake", "a pasted addon link installs")
        expect((try? await addons.install("https://\(FakeStremio.addonHost)/missing")) == nil, "a dead addon link is refused")

        // Sign in, and bring in what the account has.
        fake.items["tt100"] = FakeStremio.item("tt100", "series", video: "tt100:1:2", offset: 600_000, duration: 3_600_000)
        do { try await account.signIn(email: "wrong@example.test", password: "x"); expect(false, "a wrong password is refused") } catch {
            expect(error.localizedDescription == "Wrong password", "a wrong password says so")
        }
        do { try await account.signIn(email: "a@example.test", password: "test") } catch { expect(false, "sign-in: \(error)") }
        await account.sync(addons: addons, watch: watch)
        expect(account.signedIn && account.lastError == nil && account.lastSync != nil, "signs in and syncs: \(account.lastError ?? "")")
        expect(addons.addons.contains { $0.id == "fake.addon" } && addons.addons.contains { $0.id == "fake.account" },
               "the account's addon joins the one added here")
        expect(addons.addons.first { $0.id == "fake.addon" }?.base.hasSuffix("/key%7Cvalue") == true, "your own settings of an addon stay after a sync")
        let twice = addons.addons.filter { $0.manifest.id == "fake.twice" }
        expect(twice.map(\.id) == ["fake.twice", "fake.twice#2"], "one addon set up twice shows twice: \(twice.map(\.id))")
        if let raw = twice.first {
            expect((try? await StremioClient.streams(raw, type: "series", id: "tt100:1:2"))?.count == 2, "an account link with a raw | finds episodes")
        }
        expect(watch.resumePosition(for: "tt100:1:2") == 600, "Continue Watching comes in at 10 minutes")

        // Progress goes back, without losing the rest of the item.
        let episode = VideoRef(type: "series", metaId: "tt100", videoId: "tt100:1:2", name: "Show", poster: nil, episodeLabel: nil)
        await account.pushProgress(episode, position: 900, duration: 3_600)
        expect(fake.number("tt100", "timeOffset") == 900_000, "progress reaches Stremio")
        expect(fake.items["tt100"]?["name"] as? String == "Title tt100", "the rest of the item stays")

        // No connection, a server error, too many requests, a page instead of an answer: all kept, then sent.
        for (index, trouble) in [FakeStremio.Mode.offline, .status(503), .status(429), .garbage].enumerated() {
            let position = Double(1_000 + index * 100)
            fake.mode = trouble
            await account.pushProgress(episode, position: position, duration: 3_600)
            expect(PendingWrites.shared.ops.contains { $0.isStremio }, "\(trouble): the write is kept")
            await account.sync(addons: addons, watch: watch)
            expect(account.signedIn && account.lastError != nil, "\(trouble): still signed in, and says what is wrong")
            fake.mode = .ok
            await account.sync(addons: addons, watch: watch)
            expect(fake.number("tt100", "timeOffset") == position * 1_000 && !PendingWrites.shared.ops.contains { $0.isStremio },
                   "\(trouble): sent once it is back")
        }

        // ✓ marks: what another device marked stays.
        let ids = (1...12).map { "tt100:1:\($0)" }
        fake.setState("tt100", "watched", WatchedBitfield.encode([ids[8]], videoIds: ids) ?? "")
        await account.pushWatched(metaId: "tt100", type: "series", watched: [ids[0]], videoIds: ids, change: (ids: [ids[0]], on: true))
        let marks = (fake.state("tt100", "watched") as? String).flatMap { WatchedBitfield.decode($0, videoIds: ids) }
        expect(marks == [ids[0], ids[8]], "a ✓ is added next to another device's: \(marks ?? [])")

        // A finished episode: the next one is up, here and in Stremio.
        let next = VideoRef(type: "series", metaId: "tt100", videoId: "tt100:1:3", name: "Show", poster: nil, episodeLabel: nil)
        await account.pushProgress(episode, position: 3_590, duration: 3_600, next: next)
        expect(fake.state("tt100", "video_id") as? String == "tt100:1:3" && fake.number("tt100", "timeOffset") == 1, "the next episode is up")
        await account.sync(addons: addons, watch: watch)
        expect(watch.entries.first?.ref.videoId == "tt100:1:3" && watch.entries.first?.position == 0, "and comes back as up next")
        await account.clearProgress(next)
        expect(fake.number("tt100", "timeOffset") == 0, "a dismissed title leaves Continue Watching")

        // Two changes at once don't overwrite each other.
        async let first: Void = account.pushWatched(metaId: "tt100", type: "series", watched: [ids[1]], videoIds: ids, change: (ids: [ids[1]], on: true))
        async let second: Void = account.pushProgress(episode, position: 700, duration: 3_600)
        _ = await (first, second)
        let both = (fake.state("tt100", "watched") as? String).flatMap { WatchedBitfield.decode($0, videoIds: ids) } ?? []
        expect(both.contains(ids[1]) && fake.number("tt100", "timeOffset") == 700_000, "a ✓ and progress together both arrive")

        // The session ends: signed out with a reason, the change waits for the same account.
        fake.mode = .expired
        await account.pushProgress(episode, position: 1_500, duration: 3_600)
        await account.sync(addons: addons, watch: watch)
        expect(!account.signedIn && account.lastError?.contains("expired") == true, "an expired session asks to sign in again")
        expect(PendingWrites.shared.ops.contains { $0.isStremio }, "the change waits for the next sign-in")
        fake.mode = .ok
        try? await account.signIn(email: "a@example.test", password: "test")
        await account.sync(addons: addons, watch: watch)
        expect(fake.number("tt100", "timeOffset") == 1_500_000, "and is sent after it")

        // Streams: busy once, then answered; a dead link is replaced by the same release's new one.
        fake.busyOnce = true
        let source = addons.addons.first { $0.id == "fake.addon" }
        var list: [StremioStream] = []
        if let source { list = (try? await StremioClient.streams(source, type: "series", id: "tt100:1:2")) ?? [] }
        expect(list.count == 2, "a busy addon is asked again, odd entries are skipped: \(list.count)")
        if let source, let dead = list.first {
            let saved = SavedStream(dead, addonId: source.id, videoId: episode.videoId)
            fake.linkVersion += 1
            if let item = QuickPlay.item(video: episode, queue: [next], stream: saved) {
                let fresh = await QuickPlay.renewed(item, addons: addons)
                expect(fresh != nil && fresh?.url != item.url && fresh?.queue.count == 1 && fresh?.headers["Referer"] == "https://r.test",
                       "an expired link is renewed, with its queue and headers")
                let following = await StreamResolver.next(after: item, addons: addons)
                expect(following?.watch?.videoId == next.videoId && following?.bingeGroup == saved.bingeGroup, "the next episode keeps the release")
            } else { expect(false, "a stream makes a play item") }
        }

        await engineRefusal(expect)
        account.signOut()
        watch.clearAll()
    }

    /// Recovery depends on the engine saying that a link was refused, and with which status.
    private static func engineRefusal(_ expect: (Bool, String) -> Void) async {
        guard let engine = try? AetherEngine(), let base = Bundle.main.object(forInfoDictionaryKey: "TestMediaBase") as? String,
              let url = URL(string: base + "/no-such-film.mkv") else { return }
        do {
            _ = try await engine.load(url: url, startPosition: nil, options: LoadOptions())
            expect(false, "a missing film doesn't open")
        } catch {
            expect(engine.errorInfo?.kind == .sourceRefused && engine.errorInfo?.underlyingCode == 404,
                   "a dead link is reported as refused, 404: \(String(describing: engine.errorInfo))")
        }
        engine.stop()
    }
}

/// Answers for api.strem.io and one addon, from memory.
final class FakeStremio: URLProtocol {
    enum Mode { case ok, offline, status(Int), garbage, expired }

    /// Touched only while the test waits for an answer, one lock for both sides.
    final class Server: @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private var _mode = Mode.ok, _items: [String: [String: Any]] = [:], _busy = false, _version = 1
        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var mode: Mode { get { locked { _mode } } set { locked { _mode = newValue } } }
        var items: [String: [String: Any]] { get { locked { _items } } set { locked { _items = newValue } } }
        var busyOnce: Bool { get { locked { _busy } } set { locked { _busy = newValue } } }
        var linkVersion: Int { get { locked { _version } } set { locked { _version = newValue } } }
        func state(_ id: String, _ key: String) -> Any? { (items[id]?["state"] as? [String: Any])?[key] }
        func number(_ id: String, _ key: String) -> Double? { (state(id, key) as? NSNumber)?.doubleValue }
        func setState(_ id: String, _ key: String, _ value: Any) {
            locked {
                var state = _items[id]?["state"] as? [String: Any] ?? [:]
                state[key] = value
                _items[id]?["state"] = state
            }
        }
    }

    static let server = Server()
    static let addonHost = "addon.example.test"

    static func item(_ id: String, _ type: String, video: String, offset: Int, duration: Int) -> [String: Any] {
        let when = StremioAPI.timestamp(Date().addingTimeInterval(-3_600))
        return ["_id": id, "name": "Title \(id)", "type": type, "poster": "", "removed": false, "temp": false, "_ctime": when, "_mtime": when,
                "state": ["lastWatched": when, "timeOffset": offset, "duration": duration, "video_id": video, "watched": "",
                          "timesWatched": 0, "flaggedWatched": 0, "timeWatched": 0, "overallTimeWatched": 0] as [String: Any]]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.strem.io" || request.url?.host == addonHost
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == Self.addonHost { return addon(url) }
        switch Self.server.mode {
        case .offline: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .status(let code): answer(code, Data("<html>busy</html>".utf8))
        case .garbage: answer(200, Data("<html>Sign in to the Wi-Fi</html>".utf8))
        case .expired: answer(200, ["error": ["code": 1, "message": "Session does not exist"] as [String: Any]])
        case .ok: api(url.lastPathComponent, body())
        }
    }

    private func api(_ method: String, _ body: [String: Any]) {
        switch method {
        case "login":
            guard body["password"] as? String == "test" else { return answer(200, ["error": ["code": 3, "message": "Wrong password"] as [String: Any]]) }
            answer(200, ["result": ["authKey": "session", "user": ["email": body["email"] as? String ?? ""]] as [String: Any]])
        case "addonCollectionGet":
            func entry(_ id: String, _ url: String) -> [String: Any] {
                ["transportUrl": url, "manifest": ["id": id, "name": id, "version": "1.0.0", "types": ["movie"], "resources": ["catalog"],
                                                   "catalogs": [Any]()] as [String: Any]]
            }
            answer(200, ["result": ["addons": [
                entry("fake.account", "https://account.example.test/manifest.json"),
                // The same addon as the one pasted in the app, with other settings.
                entry("fake.addon", "https://\(Self.addonHost)/other/manifest.json"),
                entry("fake.twice", "https://\(Self.addonHost)/key|value/manifest.json"),
                entry("fake.twice", "https://\(Self.addonHost)/second/manifest.json"),
                // Broken entries must not bring the app down.
                ["transportUrl": "https://broken.example.test/manifest.json", "manifest": NSNull()] as [String: Any],
            ]]])
        case "datastoreGet":
            let ids = body["ids"] as? [String] ?? []
            let all = body["all"] as? Bool ?? false
            answer(200, ["result": Self.server.items.filter { all || ids.contains($0.key) }.map(\.value)])
        case "datastorePut":
            for change in body["changes"] as? [[String: Any]] ?? [] {
                if let id = change["_id"] as? String { Self.server.items[id] = change }
            }
            answer(200, ["result": ["success": true]])
        default: answer(200, ["result": ["success": true]])
        }
    }

    private func addon(_ url: URL) {
        // The path exactly as asked: settings and ids must arrive escaped as Stremio sends them.
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        if path == "/key%7Cvalue/manifest.json" {
            return answer(200, ["id": "fake.addon", "name": "Fake", "version": "1.0.0", "types": ["movie", "series"], "idPrefixes": ["tt"],
                                "resources": ["stream", 5, ["name": "meta", "types": ["movie"]] as [String: Any]] as [Any], "catalogs": [Any]()])
        }
        guard path.hasPrefix("/key%7Cvalue/stream/series/tt100%3A1%3A") else { return answer(404, Data()) }
        if Self.server.busyOnce {
            Self.server.busyOnce = false
            return answer(429, Data())
        }
        let hints: [String: Any] = ["bingeGroup": "fake|2160p", "proxyHeaders": ["request": ["Referer": "https://r.test"]]]
        answer(200, ["streams": [
            ["name": "4K", "title": "Show 2160p", "url": "https://cdn.example.test/v\(Self.server.linkVersion).mkv", "behaviorHints": hints] as [String: Any],
            NSNull(), "odd",
            // A number far too big for the field must not bring the app down.
            ["name": "HD", "infoHash": "ABC", "fileIdx": 1e30] as [String: Any],
        ] as [Any]])
    }

    /// The loading system hands a body over as a stream.
    private func body() -> [String: Any] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer[0..<count])
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private func answer(_ code: Int, _ json: [String: Any]) {
        answer(code, (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }

    private func answer(_ code: Int, _ data: Data) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
