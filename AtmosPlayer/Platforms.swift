import SwiftUI

// MARK: - Streaming platforms
//
// Where a title is licensed (Netflix, Prime Video…), from TMDB's watch providers, whose data
// comes from JustWatch. This is about licensing only: it never says whether your addons have
// a stream for a title, and the app never presents it as if it did.

struct StreamingPlatform: Identifiable, Hashable {
    let id: String
    let name: String
    /// TMDB/JustWatch provider ids, any of which counts (some services have more than one, by
    /// region or from before a rebrand; an id TMDB doesn't know is simply ignored).
    let providers: String
    /// TMDB's network id for the service's own series ("Originals"), where it has one.
    var network: Int? = nil
    let colors: [Color]
    /// Only offered in these regions (nil: wherever TMDB lists it).
    var regions: Set<String>? = nil
    /// Not offered in these regions (the service doesn't operate there).
    var absent: Set<String> = []

    static let all: [StreamingPlatform] = [
        StreamingPlatform(id: "netflix", name: "Netflix", providers: "8", network: 213,
                          colors: [Color(red: 0.6, green: 0.02, blue: 0.05), Color(red: 0.2, green: 0, blue: 0.02)]),
        StreamingPlatform(id: "prime", name: "Prime Video", providers: "9|119", network: 1024,
                          colors: [Color(red: 0.0, green: 0.45, blue: 0.75), Color(red: 0.02, green: 0.12, blue: 0.25)]),
        // Disney+ Hotstar and JioCinema merged into JioHotstar in 2025; all three ids are listed
        // so titles TMDB still files under the old names count too.
        StreamingPlatform(id: "jiohotstar", name: "JioHotstar", providers: "2336|122|220",
                          colors: [Color(red: 0.05, green: 0.15, blue: 0.55), Color(red: 0.25, green: 0.02, blue: 0.3)],
                          regions: ["IN"]),
        StreamingPlatform(id: "zee5", name: "ZEE5", providers: "232",
                          colors: [Color(red: 0.45, green: 0.05, blue: 0.5), Color(red: 0.12, green: 0.02, blue: 0.18)],
                          regions: ["IN"]),
        StreamingPlatform(id: "sonyliv", name: "SonyLIV", providers: "237",
                          colors: [Color(red: 0.75, green: 0.45, blue: 0.05), Color(red: 0.22, green: 0.1, blue: 0.02)],
                          regions: ["IN"]),
        StreamingPlatform(id: "appletv", name: "Apple TV+", providers: "350", network: 2552,
                          colors: [Color(white: 0.32), Color(white: 0.08)]),
        // In India Disney's catalogue is on JioHotstar.
        StreamingPlatform(id: "disney", name: "Disney+", providers: "337", network: 2739,
                          colors: [Color(red: 0.05, green: 0.2, blue: 0.55), Color(red: 0.02, green: 0.05, blue: 0.2)],
                          absent: ["IN"]),
        StreamingPlatform(id: "max", name: "Max", providers: "1899|384", network: 3186,
                          colors: [Color(red: 0.2, green: 0.1, blue: 0.6), Color(red: 0.05, green: 0.02, blue: 0.2)],
                          absent: ["IN"]),
        StreamingPlatform(id: "hulu", name: "Hulu", providers: "15", network: 453,
                          colors: [Color(red: 0.05, green: 0.55, blue: 0.3), Color(red: 0.01, green: 0.15, blue: 0.08)],
                          regions: ["US", "JP"]),
        StreamingPlatform(id: "paramount", name: "Paramount+", providers: "531", network: 4330,
                          colors: [Color(red: 0.0, green: 0.3, blue: 0.85), Color(red: 0.0, green: 0.08, blue: 0.3)],
                          absent: ["IN"]),
        StreamingPlatform(id: "peacock", name: "Peacock", providers: "386", network: 3353,
                          colors: [Color(white: 0.25), Color(red: 0.1, green: 0.05, blue: 0.2)],
                          regions: ["US"]),
    ]

    /// The services that operate where you are, in the order above.
    static func here(_ region: String = TMDB.region) -> [StreamingPlatform] {
        all.filter { ($0.regions?.contains(region) ?? true) && !$0.absent.contains(region) }
    }

    /// TMDB discover for what's on the service in your region.
    func onService(_ kind: String, _ extra: [String: String] = [:]) -> CatalogSource {
        var query = ["with_watch_providers": providers, "watch_region": TMDB.region,
                     "with_watch_monetization_types": "flatrate|free|ads",
                     "sort_by": "popularity.desc", "include_adult": "false"]
        query.merge(extra) { _, new in new }
        return .tmdbDiscover(kind: kind, query: query)
    }

    /// Everything currently on the service in your region (movies; the page can switch to series,
    /// and between popular and newest).
    var catalogRoute: CatalogRoute {
        CatalogRoute(title: name, type: "movie", catalogId: "popular", allowsTypeSwitch: true,
                     source: onService("movie"))
    }

    /// "New on …": the service's recent movies and series with new episodes, popular first.
    var whatsNew: CatalogSource {
        .mix([onService("movie", Self.recentMovies), onService("tv", Self.recentEpisodes)])
    }

    /// The same with every other title Hindi: by popularity alone a service's Hindi releases
    /// rarely make the first page.
    var whatsNewWithHindi: CatalogSource {
        let hindi = ["with_original_language": "hi"]
        return .mix([onService("movie", Self.recentMovies.merging(hindi) { _, new in new }),
                     onService("movie", Self.recentMovies),
                     onService("tv", Self.recentEpisodes.merging(hindi) { _, new in new }),
                     onService("tv", Self.recentEpisodes)])
    }

    /// Movies released in the last six months (and not yet to come).
    static var recentMovies: [String: String] {
        ["primary_release_date.gte": dateString(monthsAgo: 6), "primary_release_date.lte": dateString(monthsAgo: 0),
         "vote_count.gte": "3"]
    }

    /// Series with an episode out in the last two months: new shows and new seasons.
    static var recentEpisodes: [String: String] {
        ["air_date.gte": dateString(monthsAgo: 2), "air_date.lte": dateString(monthsAgo: 0), "vote_count.gte": "3"]
    }

    /// The newest first, for a platform page's "New" sort.
    static func newest(_ kind: String) -> [String: String] {
        kind == "tv"
            ? ["sort_by": "first_air_date.desc", "first_air_date.lte": dateString(monthsAgo: 0), "vote_count.gte": "3"]
            : ["sort_by": "primary_release_date.desc", "primary_release_date.lte": dateString(monthsAgo: 0),
               "vote_count.gte": "3"]
    }

    static func dateString(monthsAgo months: Int) -> String {
        let date = Calendar.current.date(byAdding: .month, value: -months, to: Date()) ?? Date()
        return ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate])
    }

    /// The service's own series, popular first.
    var originals: CatalogSource? {
        network.map { .tmdbDiscover(kind: "tv", query: ["with_networks": String($0), "sort_by": "popularity.desc",
                                                         "vote_count.gte": "50"]) }
    }
}

/// TMDB's logo (fetched by CI from TMDB's brand page), or its name when the build has none.
struct TMDBMark: View {
    var height: CGFloat = 12

    var body: some View {
        if UIImage(named: "TMDBLogo") != nil {
            Image("TMDBLogo").resizable().scaledToFit().frame(height: height)
                .accessibilityLabel("TMDB")
        } else {
            Text("TMDB")
                .font(.system(size: height * 0.85, weight: .heavy))
                .foregroundStyle(Color(red: 0.56, green: 0.81, blue: 0.63))
        }
    }
}

/// "Where to Watch": the services a title streams, rents or sells on in your region.
struct WhereToWatch: View {
    let availability: MetaExtras.Availability
    @Environment(\.openURL) private var openURL

    private var groups: [(String, [MetaExtras.Offer])] {
        let stream = availability.offers.filter { [.subscription, .free, .ads].contains($0.kind) }
        let rent = availability.offers.filter { $0.kind == .rent }
        let buy = availability.offers.filter { $0.kind == .buy }
        return [("Stream", stream), ("Rent", rent), ("Buy", buy)].filter { !$0.1.isEmpty }
    }

    private var regionName: String {
        Locale.current.localizedString(forRegionCode: availability.region) ?? availability.region
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Where to Watch")
                .font(Device.sectionFont).accessibilityAddTraits(.isHeader)
                .foregroundStyle(.white)
                .padding(.horizontal, Device.margin)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.0.uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.5))
                            HStack(spacing: 10) {
                                ForEach(unique(group.1), id: \.providerId) { offer in
                                    VStack(spacing: 5) {
                                        RemoteImage(url: offer.logo, maxPixel: 150, placeholderSymbol: "play.tv")
                                            .frame(width: 44, height: 44)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        Text(offer.name)
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.75))
                                            .lineLimit(1)
                                            .frame(width: 64)
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Device.margin)
            }
            .scrollIndicators(.hidden)
            // Licensing, not streams: said plainly, with the sources TMDB's terms ask to credit.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Licensed availability in \(regionName), from JustWatch via")
                TMDBMark(height: 10)
                Text("· not whether your addons have a stream.")
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.45))
            .padding(.horizontal, Device.margin)
            if let link = availability.link, let url = URL(string: link) {
                Button("See all options") { openURL(url) }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, Device.margin)
            }
        }
    }

    private func unique(_ offers: [MetaExtras.Offer]) -> [MetaExtras.Offer] {
        var seen = Set<Int>()
        return offers.filter { seen.insert($0.providerId).inserted }
    }
}

/// Discover's "Streaming Services" tiles: what's on each, in your region.
struct PlatformBrowser: View {
    private let columns = [GridItem(.adaptive(minimum: Device.size(150)), spacing: 10)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Streaming Services").font(Device.sectionFont).accessibilityAddTraits(.isHeader).foregroundStyle(.white)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(StreamingPlatform.here()) { platform in
                    NavigationLink(value: platform.catalogRoute) {
                        Text(platform.name)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .background(LinearGradient(colors: platform.colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(CardButtonStyle())
                }
            }
            HStack(spacing: 5) {
                Text("What each service offers where you are, from JustWatch via")
                TMDBMark(height: 9)
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.45))
        }
        .padding(.horizontal, Device.margin)
    }
}
