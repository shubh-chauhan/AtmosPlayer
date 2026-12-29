import SwiftUI
import Combine

// MARK: - Recommendations
//
// A transparent, weighted ranking (no machine learning): what you watched, finished, saved
// and gave up on becomes a taste profile (genres, people, languages, decades, movies vs series);
// TMDB's recommendations, similar titles and discover lists are the candidates; each candidate
// is scored against the profile and its own quality, and titles you've seen are left out.
// It all runs on the phone from the stores the app already keeps. Needs a TMDB token for the
// candidates; without one, Home keeps its genre-based "Because You Watched" row.

// MARK: Viewing log

/// A history of what happened, derived from the existing stores (it never records playback
/// itself): started, past 25/50/75 %, finished, episode finished, added to or removed from My List.
struct ViewingEvent: Codable, Equatable {
    enum Kind: String, Codable { case started, progressed, completed, episodeCompleted, listAdded, listRemoved }
    let kind: Kind
    let metaId: String
    let videoId: String?
    let type: String
    let at: Date
    var progress: Double? = nil
}

@MainActor
final class ViewingLog: ObservableObject {
    static let shared = ViewingLog()

    @Published private(set) var events: [ViewingEvent] = []
    private var watchedSeen: [String: Set<String>] = [:]
    private var progressSeen: [String: Double] = [:]
    private var listSeen: Set<String> = []
    private var subscriptions: Set<AnyCancellable> = []
    private var observing = false
    private var pendingSave: Task<Void, Never>?
    private let limit = 3000

    private static let url: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("viewing-log-v1.json")
    }()

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let data = try? Data(contentsOf: Self.url), let saved = try? decoder.decode([ViewingEvent].self, from: data) {
            events = saved
        }
    }

    /// Starts following the stores (once). The first time ever, what's already watched becomes
    /// history at the dates the stores have for it.
    func observe(watch: WatchStore, favorites: FavoritesStore) {
        guard !observing else { return }
        observing = true
        let records = WatchedStore.shared.records
        if events.isEmpty {
            for (metaId, record) in records {
                let date = record.changed == .distantPast ? Date() : record.changed
                for video in record.videos { append(Self.finished(metaId: metaId, videoId: video, at: date)) }
            }
        }
        watchedSeen = records.mapValues(\.videos)
        progressSeen = Dictionary(watch.entries.map { ($0.id, $0.progress) }, uniquingKeysWith: max)
        listSeen = Set(favorites.items.map(\.id))

        // The stores change on the main thread; delivered there too.
        WatchedStore.shared.$records.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] records in MainActor.assumeIsolated { self?.watchedChanged(records) } }
            .store(in: &subscriptions)
        watch.$entries.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] entries in MainActor.assumeIsolated { self?.progressChanged(entries) } }
            .store(in: &subscriptions)
        favorites.$items.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] items in MainActor.assumeIsolated { self?.listChanged(items) } }
            .store(in: &subscriptions)
    }

    private static func finished(metaId: String, videoId: String, at: Date) -> ViewingEvent {
        let episode = videoId != metaId && videoId.contains(":")
        return ViewingEvent(kind: episode ? .episodeCompleted : .completed, metaId: metaId, videoId: videoId,
                            type: episode ? "series" : "movie", at: at, progress: 1)
    }

    private func watchedChanged(_ records: [String: WatchedStore.Record]) {
        for (metaId, record) in records {
            let new = record.videos.subtracting(watchedSeen[metaId] ?? [])
            for video in new { append(Self.finished(metaId: metaId, videoId: video, at: Date())) }
        }
        watchedSeen = records.mapValues(\.videos)
    }

    private func progressChanged(_ entries: [WatchStore.Entry]) {
        for entry in entries {
            let old = progressSeen[entry.id]
            let ref = entry.ref
            if old == nil, entry.position > 0 {
                append(ViewingEvent(kind: .started, metaId: ref.metaId, videoId: ref.videoId, type: ref.type,
                                    at: entry.updated, progress: entry.progress))
            } else if let old {
                for mark in [0.25, 0.5, 0.75] where old < mark && entry.progress >= mark {
                    append(ViewingEvent(kind: .progressed, metaId: ref.metaId, videoId: ref.videoId, type: ref.type,
                                        at: entry.updated, progress: mark))
                }
            }
            progressSeen[entry.id] = entry.progress
        }
    }

    private func listChanged(_ items: [MetaRef]) {
        let now = Set(items.map(\.id))
        for item in items where !listSeen.contains(item.id) {
            append(ViewingEvent(kind: .listAdded, metaId: item.id, videoId: nil, type: item.type, at: Date()))
        }
        for id in listSeen.subtracting(now) {
            append(ViewingEvent(kind: .listRemoved, metaId: id, videoId: nil, type: "", at: Date()))
        }
        listSeen = now
    }

    private func append(_ event: ViewingEvent) {
        events.append(event)
        if events.count > limit { events.removeFirst(events.count - limit) }
        pendingSave?.cancel()
        pendingSave = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            let snapshot = events
            let url = Self.url
            await Task.detached(priority: .utility) {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .secondsSince1970
                if let data = try? encoder.encode(snapshot) { try? data.write(to: url, options: .atomic) }
            }.value
        }
    }

    /// Titles started weeks ago and left near the start.
    func abandoned(_ entries: [WatchStore.Entry], now: Date = Date()) -> Set<String> {
        Set(entries.filter { $0.progress < 0.2 && now.timeIntervalSince($0.updated) > 21 * 86400 }.map(\.ref.metaId))
    }
}

// MARK: Taste

/// How much one title says about your taste, and when.
struct TasteSignal: Equatable {
    let metaId: String
    let type: String
    let name: String
    let weight: Double
    let at: Date
}

enum TasteSignals {
    /// One signal per title from the stores: finished (strongest), watching, abandoned
    /// (negative), My List, Stremio library. Older signals count less (half every 120 days).
    static func collect(records: [String: WatchedStore.Record], watching: [WatchStore.Entry],
                        list: [MetaRef], library: [MetaRef], abandoned: Set<String>,
                        now: Date = Date()) -> [TasteSignal] {
        struct Sum { var type: String; var name: String; var weight: Double; var at: Date }
        var sums: [String: Sum] = [:]
        func add(_ id: String, _ type: String, _ name: String, _ weight: Double, _ at: Date) {
            var sum = sums[id] ?? Sum(type: type, name: name, weight: 0, at: .distantPast)
            sum.weight += weight
            sum.at = max(sum.at, at)
            if sum.name.isEmpty { sum.name = name }
            if type == "series" { sum.type = "series" }
            sums[id] = sum
        }
        for (metaId, record) in records where !record.videos.isEmpty {
            // An episode id is the title's id plus more ("kitsu:N" alone is an anime film).
            let series = record.videos.contains { $0 != metaId && $0.contains(":") }
            let at = record.changed == .distantPast ? now.addingTimeInterval(-180 * 86400) : record.changed
            add(metaId, series ? "series" : "movie", "", series ? 2 + Double(min(record.videos.count, 10)) * 0.2 : 3, at)
        }
        for entry in watching {
            let ref = entry.ref
            let weight = abandoned.contains(ref.metaId) ? -1 : 1 + entry.progress
            add(ref.metaId, ref.type, ref.name, weight, entry.updated)
        }
        for ref in list { add(ref.id, ref.type, ref.name, 1.2, now.addingTimeInterval(-30 * 86400)) }
        for ref in library { add(ref.id, ref.type, ref.name, 0.8, now.addingTimeInterval(-60 * 86400)) }
        return sums.map { id, sum in
            let days = max(now.timeIntervalSince(sum.at), 0) / 86400
            return TasteSignal(metaId: id, type: sum.type, name: sum.name,
                               weight: sum.weight * pow(0.5, days / 120), at: sum.at)
        }
        .sorted { $0.weight > $1.weight }
    }
}

/// What you like, each value from -1 (avoid) to 1 (favourite).
struct TasteProfile: Equatable {
    var genres: [String: Double] = [:]
    var people: [String: Double] = [:]
    /// ISO 639-1 codes ("en", "ko"), from TMDB.
    var languages: [String: Double] = [:]
    var decades: [Int: Double] = [:]
    /// 0 = only movies, 1 = only series.
    var seriesShare: Double = 0.5

    var isEmpty: Bool { genres.isEmpty }

    /// Each title's weight is shared out among its genres, people…, so one title with many
    /// genres doesn't outweigh several focused ones; then every scale is set so its top is 1.
    static func build(_ signals: [TasteSignal], metas: [String: StremioMeta], extras: [String: MetaExtras]) -> TasteProfile {
        var profile = TasteProfile()
        var series = 0.0, total = 0.0
        for signal in signals {
            let w = signal.weight
            if w > 0 {
                total += w
                if signal.type == "series" { series += w }
            }
            guard let meta = metas[signal.metaId] else { continue }
            if !meta.genres.isEmpty {
                for genre in meta.genres { profile.genres[genre, default: 0] += w / Double(meta.genres.count) }
            }
            let people = Array(meta.cast.prefix(5)) + meta.directors.prefix(2)
            for person in people { profile.people[person, default: 0] += w * 0.5 / Double(max(people.count, 1)) }
            if let language = extras[signal.metaId]?.originalLanguage { profile.languages[language, default: 0] += w }
            if let year = meta.releaseInfo.flatMap({ Int($0.prefix(4)) }) { profile.decades[year / 10 * 10, default: 0] += w }
        }
        if total > 0 { profile.seriesShare = series / total }
        func normalised<K: Hashable>(_ values: [K: Double]) -> [K: Double] {
            let top = values.values.map(abs).max() ?? 0
            guard top > 0 else { return [:] }
            return values.mapValues { $0 / top }
        }
        profile.genres = normalised(profile.genres)
        profile.people = normalised(profile.people)
        profile.languages = normalised(profile.languages)
        profile.decades = normalised(profile.decades)
        return profile
    }

    /// How your viewing divides over languages, biggest first (sums to 1; traces left out).
    func languageShares() -> [(code: String, share: Double)] {
        let liked = languages.filter { $0.value > 0 }
        let total = liked.values.reduce(0, +)
        guard total > 0 else { return [] }
        let kept = liked.filter { $0.value / total >= 0.1 }
        let sum = kept.values.reduce(0, +)
        return kept.map { (code: $0.key, share: $0.value / sum) }
            .sorted { $0.share != $1.share ? $0.share > $1.share : $0.code < $1.code }
    }

    /// Favourite genres, best first.
    func topGenres(_ count: Int) -> [String] {
        genres.filter { $0.value > 0 }.sorted { $0.value > $1.value }.prefix(count).map(\.key)
    }

    /// 0…1: how well a title's genres match (the average of its genres' scores, floored at 0).
    func genreAffinity(_ titleGenres: [String]) -> Double {
        guard !titleGenres.isEmpty, !genres.isEmpty else { return 0 }
        let sum = titleGenres.reduce(0) { $0 + (genres[$1] ?? 0) }
        return max(min(sum / Double(titleGenres.count), 1), 0)
    }
}

// MARK: Ranking

/// A title that might be recommended, with what TMDB says about it.
struct Candidate {
    var preview: MetaPreview
    var voteAverage: Double = 0
    var voteCount: Int = 0
    var popularity: Double = 0
    var language: String? = nil
    /// The titles of yours that led to it (TMDB recommended it for them).
    var seeds: Set<String> = []
}

enum RecommendationRanker {
    struct Weights {
        var genre = 0.35
        var seeds = 0.2
        var rating = 0.2
        var popularity = 0.1
        var language = 0.1
        var recency = 0.05
    }

    static var weights = Weights()

    /// 0…1. Rating is pulled toward 6/10 when few have voted, so a 9.0 from twelve votes
    /// doesn't beat a 8.2 from twenty thousand.
    static func score(_ c: Candidate, profile: TasteProfile, now: Date = Date()) -> Double {
        let w = weights
        // Few people outside English-language film vote on TMDB: a Hindi hit has hundreds, not
        // tens of thousands.
        let prior: Double = c.language == nil || c.language == "en" ? 200 : 40
        let rating = (Double(c.voteCount) * c.voteAverage / 10 + prior * 0.6) / (Double(c.voteCount) + prior)
        let popularity = min(log10(c.popularity + 1) / 3, 1)
        let year = c.preview.releaseInfo.flatMap { Int($0.prefix(4)) }
        let thisYear = Calendar.current.component(.year, from: now)
        let recency = year.map { 1 - min(Double(max(thisYear - $0, 0)) / 30, 1) } ?? 0.5
        let language = c.language.flatMap { profile.languages[$0] }.map { max($0, 0) } ?? 0
        return w.genre * profile.genreAffinity(c.preview.genres)
            + w.seeds * min(Double(c.seeds.count) / 2, 1)
            + w.rating * rating
            + w.popularity * popularity
            + w.language * language
            + w.recency * recency
    }

    /// Best first, each title once, nothing in `excluding`. Balanced: languages take turns by how
    /// much of your viewing each is, so Hollywood's far larger numbers don't fill every place.
    static func rank(_ candidates: [Candidate], profile: TasteProfile, excluding: Set<String>, limit: Int,
                     balanced: Bool = true) -> [MetaPreview] {
        var merged: [String: Candidate] = [:]
        for c in candidates where !excluding.contains(c.preview.id) {
            if var existing = merged[c.preview.id] {
                existing.seeds.formUnion(c.seeds)
                merged[c.preview.id] = existing
            } else {
                merged[c.preview.id] = c
            }
        }
        let ranked = merged.values
            .map { ($0, score($0, profile: profile)) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.preview.id < $1.0.preview.id }
            .map(\.0)
        let shares = profile.languageShares()
        let list = balanced && shares.count > 1 ? balance(ranked, shares: shares, limit: limit) : ranked
        return list.prefix(limit).map(\.preview)
    }

    /// Takes the next best title of whichever language is furthest behind its share.
    static func balance(_ ranked: [Candidate], shares: [(code: String, share: Double)], limit: Int) -> [Candidate] {
        let codes = Set(shares.map(\.code))
        var groups = shares.map { entry in (share: entry.share, items: ranked.filter { $0.language == entry.code }, taken: 0) }
        groups.append((share: 0.1, items: ranked.filter { !codes.contains($0.language ?? "") }, taken: 0))
        var out: [Candidate] = []
        while out.count < limit {
            var pick: Int?
            var furthest = -Double.infinity
            for (index, group) in groups.enumerated() where group.taken < group.items.count {
                let behind = group.share * Double(out.count + 1) - Double(group.taken)
                if behind > furthest {
                    furthest = behind
                    pick = index
                }
            }
            guard let pick else { break }
            out.append(groups[pick].items[groups[pick].taken])
            groups[pick].taken += 1
        }
        return out
    }

    /// How close a title is to the one whose page is open: 0…1. `link` is what ties them
    /// besides genre (TMDB links them, same director, same stars).
    static func closeness(_ c: Candidate, genres: Set<String>, year: Int?, link: Double) -> Double {
        let own = Set(c.preview.genres)
        let union = own.union(genres).count
        let overlap = union == 0 ? 0 : Double(own.intersection(genres).count) / Double(union)
        let rating = (Double(c.voteCount) * c.voteAverage / 10 + 40 * 0.6) / (Double(c.voteCount) + 40)
        let theirs = c.preview.releaseInfo.flatMap { Int($0.prefix(4)) }
        var near = 0.5
        if let year, let theirs { near = 1 - min(Double(abs(year - theirs)) / 25, 1) }
        let popularity = min(log10(c.popularity + 1) / 2, 1)
        let tie = 0.35 * overlap + 0.35 * min(link, 1)
        return tie + 0.15 * rating + 0.1 * near + 0.05 * popularity
    }
}

// MARK: Recommender

/// Builds the personal rows for Home and "More Like This". Rows are saved, so they show on the
/// next launch's first frame, and rebuilt at most every few hours or when your history changes.
@MainActor
final class Recommender: ObservableObject {
    static let shared = Recommender()

    @Published private(set) var rows: [HomeSection] = []
    @Published private(set) var profile = TasteProfile()
    private var lastKey: String?
    private var lastBuild: Date?
    private var building = false

    private struct SavedRow: Codable {
        let id: String
        let title: String
        let style: HomeSection.Style
        let items: [MetaPreview]
    }

    private static let url: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("recommendations-v1.json")

    private init() {
        guard TMDB.isConfigured, let data = try? Data(contentsOf: Self.url),
              let saved = try? JSONDecoder().decode([SavedRow].self, from: data) else { return }
        rows = saved.map { HomeSection(id: $0.id, title: $0.title, style: $0.style, items: $0.items) }
    }

    func row(_ id: String) -> HomeSection? { rows.first { $0.id == id } }
    var becauseRows: [HomeSection] { rows.filter { $0.id.hasPrefix("because-") } }

    func refresh(watch: WatchStore, favorites: FavoritesStore, library: [MetaRef], force: Bool = false) async {
        let report = LoadReport()
        await LoadReport.$current.withValue(report) {
            await rebuild(watch: watch, favorites: favorites, library: library, force: force, report: report)
        }
    }

    private func rebuild(watch: WatchStore, favorites: FavoritesStore, library: [MetaRef], force: Bool,
                         report: LoadReport) async {
        guard TMDB.isConfigured, !building else { return }
        let abandoned = ViewingLog.shared.abandoned(watch.entries)
        let signals = TasteSignals.collect(records: WatchedStore.shared.records, watching: watch.entries,
                                           list: favorites.items, library: library, abandoned: abandoned)
        let key = HomeCinema.choice + "|" + signals.prefix(30).map(\.metaId).joined(separator: ",")
        if !force, key == lastKey, let lastBuild, Date().timeIntervalSince(lastBuild) < 6 * 3600 { return }
        guard !signals.isEmpty else {
            rows = []
            return
        }
        building = true
        defer { building = false }

        // Details for the titles that say most about you (saved after the first time).
        let known = Array(signals.filter { $0.weight > 0 }.prefix(20))
        var metas: [String: StremioMeta] = [:]
        var extras: [String: MetaExtras] = [:]
        await withTaskGroup(of: (String, StremioMeta?, MetaExtras?).self) { group in
            for signal in known {
                group.addTask { @MainActor in
                    let ref = MetaRef(id: signal.metaId, type: signal.type, name: signal.name, poster: nil)
                    let meta = await MetaResolver.resolve(ref, addons: [])
                    let more = await MetaResolver.extras(for: ref)
                    return (signal.metaId, meta, more)
                }
            }
            for await (id, meta, more) in group {
                metas[id] = meta
                extras[id] = more
            }
        }
        var profile = TasteProfile.build(signals, metas: metas, extras: extras)
        // Remembered for Home, which then leads with Indian titles on its own.
        let indianShare = profile.languageShares().filter { HomeCinema.indianLanguages.contains($0.code) }.reduce(0) { $0 + $1.share }
        UserDefaults.standard.set(indianShare >= 0.4, forKey: HomeCinema.learnedKey)
        if HomeCinema.indianFirst, !profile.isEmpty {
            // Asked for in Settings: as much as your favourite language; worked out: half that.
            profile.languages["hi"] = max(profile.languages["hi"] ?? 0, HomeCinema.choice == "indian" ? 1 : 0.5)
        }
        self.profile = profile

        // Already seen or under way: never recommended.
        var exclude = Set(WatchedStore.shared.records.filter(\.value.seen).keys)
        exclude.formUnion(watch.entries.map(\.ref.metaId))

        // Candidates.
        let seeds = Array(known.filter { $0.weight >= 1 }.prefix(3))
        var bySeed: [String: [Candidate]] = [:]
        // Seeds not in English, whose titles come in order of closeness already.
        var ordered = Set<String>()
        for seed in seeds {
            if let own = await Self.sameLanguage(seed.metaId) {
                bySeed[seed.metaId] = own
                ordered.insert(seed.metaId)
            } else {
                bySeed[seed.metaId] = await Self.related(seed.metaId, "recommendations")
            }
        }
        var fromFavorites: [Candidate] = []
        for ref in favorites.items.prefix(3) where MetaResolver.mappable(ref.id) {
            if let own = await Self.sameLanguage(ref.id) {
                fromFavorites += own
            } else {
                fromFavorites += await Self.related(ref.id, "similar")
            }
        }
        let top = profile.topGenres(2)
        let kind = profile.seriesShare > 0.6 ? "tv" : "movie"
        let genreIds = TMDBGenres.ids(top, tv: kind == "tv")
        var popular: [Candidate] = []
        var gems: [Candidate] = []
        // Each language you watch is asked for by itself, with vote counts to suit it: one list for
        // the whole world is nearly all English. Only English (or unknown): as one list.
        let shares = profile.languageShares().prefix(3).map(\.code)
        let languages: [String?] = shares.isEmpty || shares == ["en"] ? [nil] : shares.map { Optional($0) }
        func query(_ language: String?, _ base: [String: String]) -> [String: String] {
            guard let language else { return base }
            return base.merging(["with_original_language": language]) { _, new in new }
        }
        for language in languages where !genreIds.isEmpty {
            let big = language == nil || language == "en"
            popular += await TMDBCatalog.candidates("/discover/\(kind)", query(language, [
                "with_genres": genreIds, "sort_by": "popularity.desc", "vote_count.gte": big ? "300" : "15",
            ]), page: 1, kind: kind)
            gems += await TMDBCatalog.candidates("/discover/\(kind)", query(language, [
                "with_genres": genreIds, "sort_by": "vote_average.desc", "vote_average.gte": big ? "7" : "6.7",
                "vote_count.gte": big ? "100" : "12", "vote_count.lte": big ? "1500" : "150",
            ]), page: 1, kind: kind)
        }
        // Something new: well-loved titles in genres you rarely watch.
        let liked = Set(profile.topGenres(5))
        let fresh = TMDBGenres.movie.compactMap { $0.value.first }.filter { !liked.contains($0) && (profile.genres[$0] ?? 0) >= 0 }
        let freshIds = TMDBGenres.ids(Array(fresh.sorted().prefix(4)), tv: false)
        var newToYou: [Candidate] = []
        for language in languages where !freshIds.isEmpty {
            newToYou += await TMDBCatalog.candidates("/discover/movie", query(language, [
                "with_genres": freshIds, "sort_by": "vote_average.desc",
                "vote_count.gte": language == nil || language == "en" ? "2000" : "100",
            ]), page: 1, kind: "movie")
        }

        // Trakt's own picks for you, when connected.
        let traktPicks = await Self.traktCandidates()

        // Rows, each title in one row only where possible.
        var shown = Set<String>()
        var built: [HomeSection] = []
        func add(_ id: String, _ title: String, _ style: HomeSection.Style, _ pool: [Candidate], limit: Int = 20) {
            var items = RecommendationRanker.rank(pool, profile: profile, excluding: exclude.union(shown), limit: limit)
            if items.count < 6 {
                items = RecommendationRanker.rank(pool, profile: profile, excluding: exclude, limit: limit)
            }
            guard items.count >= 6 else { return }
            shown.formUnion(items.prefix(10).map(\.id))
            built.append(HomeSection(id: id, title: title, style: style, items: items))
        }
        let allSeeded = bySeed.values.flatMap { $0 }
        add("recommended", "Recommended For You", .wide, allSeeded + traktPicks + fromFavorites + popular + gems, limit: 16)
        // In Trakt's order, not re-ranked: it's their list.
        let traktItems = traktPicks.map(\.preview).filter { !exclude.contains($0.id) && !shown.contains($0.id) }
        if traktItems.count >= 6 {
            built.append(HomeSection(id: "trakt-picks", title: "Recommended on Trakt", style: .poster, items: Array(traktItems.prefix(20))))
            shown.formUnion(traktItems.prefix(10).map(\.id))
        }
        if let seed = seeds.first, let pool = bySeed[seed.metaId] {
            let name = metas[seed.metaId]?.name ?? seed.name
            if ordered.contains(seed.metaId) {
                let items = pool.map(\.preview).filter { !exclude.contains($0.id) }
                if !name.isEmpty, items.count >= 6 {
                    built.append(HomeSection(id: "because-\(seed.metaId)", title: "Because You Watched \(name)",
                                             style: .poster, items: Array(items.prefix(20))))
                    shown.formUnion(items.prefix(10).map(\.id))
                }
            } else if !name.isEmpty {
                add("because-\(seed.metaId)", "Because You Watched \(name)", .poster, pool)
            }
        }
        add("like-favorites", "More Like Your Favorites", .poster, fromFavorites)
        add("gems-for-you", "Hidden Gems For You", .poster, gems)
        if !top.isEmpty {
            add("popular-genres", "Popular in \(top.joined(separator: " & "))", .poster, popular)
        }
        add("discover-new", "Discover Something New", .poster, newToYou)

        // Nothing came back at all (offline): the rows stay, and the next visit asks again.
        guard !built.isEmpty || ![allSeeded, traktPicks, fromFavorites, popular, gems, newToYou].allSatisfy(\.isEmpty) else { return }
        lastKey = key
        // Partly unanswered (the connection dropped): asked again in ten minutes, not six hours,
        // and a shorter set doesn't replace a fuller one.
        lastBuild = report.incomplete ? Date().addingTimeInterval(-6 * 3600 + 600) : Date()
        if report.incomplete, built.count < rows.count { return }
        withAnimation(.easeOut(duration: 0.25)) { rows = built }
        let saved = built.map { SavedRow(id: $0.id, title: $0.title, style: $0.style, items: $0.items) }
        let url = Self.url
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(saved) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Trakt's recommendations for you, with TMDB's details (one cached call each).
    private static func traktCandidates() async -> [Candidate] {
        let picks = Array(TraktAccount.shared.recommended.prefix(24))
        guard !picks.isEmpty else { return [] }
        let found = await withTaskGroup(of: (Int, Candidate?).self) { group in
            for (index, pick) in picks.enumerated() {
                group.addTask { @MainActor in
                    guard let details = await TMDB.details(pick.tmdb) else { return (index, nil) }
                    let meta = details.stremioMeta(imdb: pick.imdb, type: pick.tmdb.kind == .tv ? "series" : "movie")
                    guard meta.poster != nil else { return (index, nil) }
                    let preview = MetaPreview(id: pick.imdb, type: meta.type, name: meta.name, poster: meta.poster,
                                              background: meta.background, logo: ArtworkURL.logo(forMetaId: pick.imdb),
                                              description: meta.description, releaseInfo: meta.releaseInfo,
                                              imdbRating: nil, genres: meta.genres, runtime: meta.runtime,
                                              trailerId: meta.trailerId)
                    return (index, Candidate(preview: preview, voteAverage: details.vote_average ?? 0,
                                             voteCount: details.vote_count ?? 0, popularity: 0,
                                             language: details.original_language, seeds: ["trakt"]))
                }
            }
            var out: [Int: Candidate] = [:]
            for await (index, candidate) in group { if let candidate { out[index] = candidate } }
            return out
        }
        return found.keys.sorted().compactMap { found[$0] }
    }

    /// TMDB's "recommendations" or "similar" for one of your titles (IMDb or Kitsu id), tagged with it.
    private static func related(_ imdb: String, _ list: String) async -> [Candidate] {
        guard let ref = await MetaResolver.tmdbRef(for: imdb) else { return [] }
        let kind = ref.kind.rawValue
        return await TMDBCatalog.candidates("/\(kind)/\(ref.id)/\(list)", [:], page: 1, kind: kind)
            .map { var c = $0; c.seeds = [imdb]; return c }
    }

    /// Titles like one that isn't in English, closest first; nil for an English one (or without an
    /// answer). TMDB's own lists go by genre and keyword and are mostly Hollywood whatever the
    /// title, so films in the same language are looked up too: same genres, director and stars.
    private static func sameLanguage(_ id: String) async -> [Candidate]? {
        guard let ref = await MetaResolver.tmdbRef(for: id), let details = await TMDB.details(ref),
              let language = details.original_language, !language.isEmpty, language != "en" else { return nil }
        let kind = ref.kind.rawValue
        let genreIds = (details.genres ?? []).compactMap(\.value?.id)
        let stars = (details.credits?.cast ?? []).compactMap(\.value)
            .sorted { ($0.order ?? .max) < ($1.order ?? .max) }.prefix(3).compactMap(\.id)
        let directors = (details.credits?.crew ?? []).compactMap(\.value).filter { $0.job == "Director" }.prefix(2).compactMap(\.id)

        func find(_ extra: [String: String]?) async -> [Candidate] {
            guard let extra else { return [] }
            var query = ["with_original_language": language, "sort_by": "popularity.desc",
                         "vote_count.gte": kind == "tv" ? "2" : "5", "include_adult": "false"]
            query.merge(extra) { _, new in new }
            return await TMDBCatalog.candidates("/discover/\(kind)", query, page: 1, kind: kind)
        }
        func joined(_ ids: [Int], _ separator: String) -> String { ids.map(String.init).joined(separator: separator) }

        // "," asks for all of them, "|" for any. TMDB can look films up by person, series not.
        let film = kind == "movie"
        let bothGenres: [String: String]? = genreIds.isEmpty ? nil : ["with_genres": joined(Array(genreIds.prefix(2)), ",")]
        let someGenre: [String: String]? = genreIds.isEmpty ? [:] : ["with_genres": joined(genreIds, "|")]
        let director: [String: String]? = film && !directors.isEmpty ? ["with_crew": joined(directors, "|")] : nil
        let cast: [String: String]? = film && !stars.isEmpty ? ["with_cast": joined(stars, "|")] : nil
        async let recommended = related(id, "recommendations")
        async let similar = related(id, "similar")
        async let sameGenres = find(bothGenres)
        async let anyGenre = find(someGenre)
        async let byDirector = find(director)
        async let byStars = find(cast)
        let lists: [([Candidate], Double)] = await [
            (recommended, 0.5), (similar, 0.15), (sameGenres, 0), (anyGenre, 0), (byDirector, 0.45), (byStars, 0.35),
        ]

        var found: [String: Candidate] = [:]
        var links: [String: Double] = [:]
        for (list, link) in lists {
            // A title from an anime addon has another id here than in TMDB's lists.
            for candidate in list where candidate.preview.id != id && candidate.preview.id != details.external_ids?.imdb_id {
                found[candidate.preview.id] = found[candidate.preview.id] ?? candidate
                links[candidate.preview.id, default: 0] += link
            }
        }
        guard !found.isEmpty else { return nil }

        let genres = Set(TMDBGenres.names(genreIds, tv: kind == "tv"))
        let year = Int((details.release_date ?? details.first_air_date ?? "").prefix(4))
        // The same language, then its neighbours (Tamil, Telugu… for Hindi). Anything else only
        // when TMDB itself recommends it and there is little of the rest.
        func tier(_ c: Candidate) -> Int {
            if c.language == language { return 0 }
            let family = HomeCinema.indianLanguages
            return family.contains(language) && family.contains(c.language ?? "") ? 1 : 2
        }
        let ranked = found.values
            .map { (item: $0, tier: tier($0),
                    score: RecommendationRanker.closeness($0, genres: genres, year: year, link: links[$0.preview.id] ?? 0)) }
            .sorted {
                if $0.tier != $1.tier { return $0.tier < $1.tier }
                return $0.score != $1.score ? $0.score > $1.score : $0.item.preview.id < $1.item.preview.id
            }
        let near = ranked.filter { $0.tier < 2 }
        let list = near.count >= 6 ? near : near + ranked.filter { $0.tier == 2 && (links[$0.item.preview.id] ?? 0) >= 0.5 }
        return list.map { entry in
            var candidate = entry.item
            candidate.seeds = [id]
            return candidate
        }
    }

    /// "More Like This" on a title page, leaving out what you've seen. A title that isn't in
    /// English gets films in its own language (`sameLanguage`); an English one TMDB's
    /// recommendations and similar titles, ranked for you. Empty without TMDB (the page then
    /// uses Cinemeta's).
    func similar(to meta: StremioMeta) async -> (items: [MetaPreview], sameLanguage: Bool) {
        guard TMDB.isConfigured, MetaResolver.mappable(meta.id) else { return ([], false) }
        if let own = await Self.sameLanguage(meta.id) {
            let seen = Set(WatchedStore.shared.records.filter(\.value.seen).keys)
            return (Array(own.map(\.preview).filter { !seen.contains($0.id) }.prefix(20)), true)
        }
        async let recommended = Self.related(meta.id, "recommendations")
        async let similar = Self.related(meta.id, "similar")
        let pool = await recommended + similar
        var exclude = Set(WatchedStore.shared.records.filter(\.value.seen).keys)
        exclude.insert(meta.id)
        return (RecommendationRanker.rank(pool, profile: profile, excluding: exclude, limit: 20, balanced: false), false)
    }
}
