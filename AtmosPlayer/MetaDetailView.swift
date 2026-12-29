import SwiftUI
import CoreImage

/// Title page in the style of the TV app: a full-bleed backdrop that melts into a blurred
/// wash of its own colours, the title's logo, Play and a row of actions, then episodes with
/// ✓ marks, ratings, cast, similar titles and the details Cinemeta has.
struct MetaDetailView: View {
    let ref: MetaRef
    @EnvironmentObject private var addons: AddonStore
    @EnvironmentObject private var watch: WatchStore
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var coordinator: PlayerCoordinator
    @ObservedObject private var watched = WatchedStore.shared
    @ObservedObject private var trakt = TraktAccount.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.horizontalSizeClass) private var horizontalSize

    /// Set to open the stream list from the Play button.
    @State private var streamsRoute: StreamsRoute?
    @State private var starting = false

    @State private var meta: StremioMeta?
    @State private var loading = true
    /// Every source was tried and none answered.
    @State private var loadFailed = false
    /// The trailers have been looked up, so having none is final.
    @State private var trailersKnown = false
    @State private var season: Int = 1
    @State private var expandedDescription = false
    @State private var similar: [MetaPreview] = []
    /// TMDB's extra details (photos, roles, companies, textless art, where it streams).
    @State private var extras: MetaExtras?
    /// Set once the hero picture is decided (and decoded), so it appears once, not swapped.
    @State private var heroReady = false
    @State private var heroChosen: String?
    /// TMDB's episode stills by Stremio video id, for episodes whose own picture doesn't load.
    @State private var stills: [String: String] = [:]
    /// Rotten Tomatoes, Metacritic and others, from MDBList.
    @State private var scores: [MDBList.Rating] = []
    /// The navigation bar fades in once the backdrop has scrolled away.
    @State private var showBar = false
    /// Trailer preview behind the title: shown, sound on, and whether this page is on top.
    @State private var trailerShowing = false
    @State private var trailerMuted = true
    @State private var onTop = true

    /// Every episode in watching order (regular seasons first, specials last), and the season
    /// list. Worked out once when the meta arrives, not on every scroll frame.
    @State private var orderedVideos: [StremioMeta.Video] = []
    @State private var seasons: [Int] = []
    /// Episode ids in the addon's own order: what Stremio's watched field is indexed by.
    @State private var addonVideoIds: [String] = []
    @State private var enriched = false
    /// The details in memory at the start were fresh, so they aren't asked for again.
    @State private var fresh = false
    @State private var loaded = false
    @State private var seasonPicked = false

    init(ref: MetaRef) {
        self.ref = ref
        // Details already in memory (opened before, or warmed while its card was on screen):
        // the page is whole in its first frame, so nothing re-lays out while it zooms open.
        let saved = MetaResolver.inMemory(ref)
        _extras = State(initialValue: saved.extras)
        if let entry = saved.entry {
            let ordered = EpisodeQueue.ordered(entry.meta.videos)
            _meta = State(initialValue: entry.meta)
            _loading = State(initialValue: false)
            _orderedVideos = State(initialValue: ordered)
            _seasons = State(initialValue: Self.seasons(in: ordered))
            _addonVideoIds = State(initialValue: entry.addonVideoIds ?? entry.meta.videos.map(\.id))
            _fresh = State(initialValue: entry.isFresh())
        }
    }

    /// Landscape iPhone or iPad: the title block sits on the left over the backdrop.
    private var wide: Bool { verticalSize == .compact || horizontalSize == .regular }
    /// Landscape iPhone: little height, so the title block is compact.
    private var short: Bool { verticalSize == .compact }

    // MARK: Derived data

    private var name: String { meta?.name ?? ref.name }
    private var type: String { meta?.type ?? ref.type }
    private var background: String? { meta?.background ?? ref.background ?? meta?.poster ?? ref.poster }
    private var logo: String? { meta?.logo ?? ref.logo }
    /// The details decide (a title listed as a series may turn out to be a film); until they
    /// arrive, the type it was listed with.
    private var isSeries: Bool {
        if let meta { return meta.type == "series" || !meta.videos.isEmpty }
        return ref.type == "series"
    }

    private var episodes: [StremioMeta.Video] {
        seasons.isEmpty ? orderedVideos : orderedVideos.filter { $0.season == season }
    }

    private var movieRef: VideoRef {
        VideoRef(type: type, metaId: ref.id, videoId: meta?.id ?? ref.id, name: name,
                 poster: meta?.poster ?? ref.poster, episodeLabel: nil, background: background)
    }

    private func videoRef(_ video: StremioMeta.Video) -> VideoRef {
        let label = [video.code, video.title].compactMap { $0 }.joined(separator: " · ")
        return VideoRef(type: type, metaId: ref.id, videoId: video.id, name: name,
                        poster: meta?.poster ?? ref.poster,
                        episodeLabel: label.isEmpty ? video.id : label,
                        background: video.thumbnail ?? background)
    }

    private func route(for video: StremioMeta.Video) -> StreamsRoute {
        let following = EpisodeQueue.following(video.id, in: orderedVideos).map { videoRef($0) }
        return StreamsRoute(video: videoRef(video), queue: following)
    }

    private func isWatched(_ id: String) -> Bool { watched.isWatched(id, metaId: ref.id) }

    /// The episode after the last one watched (skipping ones already ✓), or the first.
    /// Nil when you've seen everything that is out.
    private var nextUp: StremioMeta.Video? {
        let regular = orderedVideos.filter { $0.season != 0 }
        return EpisodeQueue.nextUp(in: regular.isEmpty ? orderedVideos : regular, watched: isWatched)
    }

    private static func coming(_ date: Date) -> String {
        "Coming \(date.formatted(.dateTime.day().month(.abbreviated).year()))"
    }

    /// The episode the shelf opens on: the one to resume, else the next one up.
    private var shelfTarget: String? {
        if let latest = watch.entries.first(where: { $0.ref.metaId == ref.id }), episodes.contains(where: { $0.id == latest.ref.videoId }) {
            return latest.ref.videoId
        }
        guard let next = nextUp else { return episodes.last { !$0.upcoming }?.id }
        return episodes.contains { $0.id == next.id } ? next.id : nil
    }

    /// What the big button plays: the episode in Continue Watching, else the next one up.
    private typealias Primary = (video: StremioMeta.Video?, label: String, note: String?)
    private var primary: Primary? {
        if isSeries {
            if let latest = watch.entries.first(where: { $0.ref.metaId == ref.id }),
               let video = orderedVideos.first(where: { $0.id == latest.ref.videoId }) {
                let verb = latest.position > 0 ? "Resume" : "Play"
                let note = latest.position > 0 && latest.duration > 0
                    ? "\(video.code ?? "") · \(Self.minutesLeft(latest.duration - latest.position))" : nil
                return (video, "\(verb) \(video.code ?? "")".trimmingCharacters(in: .whitespaces), note)
            }
            guard let next = nextUp else {
                guard let first = orderedVideos.first else { return nil }
                let soon = orderedVideos.filter(\.upcoming).compactMap(\.releaseDate).min()
                return (first, "Watch Again", soon.map { "All caught up · next episode \($0.formatted(date: .abbreviated, time: .omitted))" }
                        ?? "All caught up")
            }
            if next.upcoming, let date = next.releaseDate { return (next, Self.coming(date), next.title) }
            return (next, "Play \(next.code ?? "")".trimmingCharacters(in: .whitespaces), next.title)
        }
        let position = watch.resumePosition(for: movieRef.videoId) ?? 0
        if position > 0, let entry = watch.entries.first(where: { $0.ref.videoId == movieRef.videoId }) {
            return (nil, "Resume", Self.minutesLeft(entry.duration - entry.position))
        }
        if let date = meta?.releaseDate, date > Date() { return (nil, Self.coming(date), nil) }
        return (nil, "Play", nil)
    }

    private func primaryRoute(_ video: StremioMeta.Video?) -> StreamsRoute {
        if let video { return route(for: video) }
        return StreamsRoute(video: movieRef)
    }

    static func minutesLeft(_ seconds: Double) -> String {
        let minutes = max(Int(seconds / 60), 1)
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min left" : "\(minutes) min left"
    }

    // MARK: Body

    var body: some View {
        GeometryReader { outer in
            let heroHeight = heroHeight(for: outer.size, top: outer.safeAreaInsets.top)
            // The page runs edge to edge; content keeps clear of the notch in landscape.
            let side = max(outer.safeAreaInsets.leading, outer.safeAreaInsets.trailing)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero(height: heroHeight, side: side)
                    VStack(alignment: .leading, spacing: Device.isPad ? 44 : 30) {
                        if !wide { descriptionBlock }
                        if let meta {
                            RatingsRow(meta: meta, tmdbRating: extras?.tmdbRating, more: scores)
                        }
                        if isSeries && !orderedVideos.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                seasonPicker
                                episodeShelf
                            }
                        }
                        if loading && meta == nil {
                            // Grey lines where the details will be.
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach([1.0, 0.92, 0.75], id: \.self) { share in
                                    LoadingShade()
                                        .frame(height: 13)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .scaleEffect(x: share, anchor: .leading)
                                        .clipShape(Capsule())
                                }
                                LoadingShade().frame(width: 220, height: 64).clipShape(RoundedRectangle(cornerRadius: 12))
                                    .padding(.top, 10)
                            }
                            .padding(.horizontal, Device.margin)
                            .accessibilityLabel("Loading")
                        } else if loadFailed && meta == nil {
                            loadFailedNotice
                        } else if let meta, isSeries, orderedVideos.isEmpty {
                            Label(meta.status == "Ended" ? "No episodes are listed for this series."
                                    : "Episodes haven't been announced yet.", systemImage: "calendar")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.6))
                                .padding(.horizontal, Device.margin)
                        }
                        if let meta, !(meta.cast.isEmpty && meta.directors.isEmpty && meta.writers.isEmpty
                                       && (extras?.cast.isEmpty ?? true)) {
                            CastShelf(meta: meta, extras: extras)
                        }
                        if !similar.isEmpty {
                            Shelf(title: "More Like This") {
                                ForEach(similar) { item in
                                    NavigationLink(value: MetaRef(item)) {
                                        PosterCard(title: item.name, subtitle: item.releaseInfo, poster: item.poster, id: item.id, type: item.type)
                                    }
                                    .buttonStyle(CardButtonStyle())
                                }
                            }
                        }
                        aboutBlock
                        if let availability = extras?.availability, !availability.offers.isEmpty {
                            WhereToWatch(availability: availability)
                        }
                    }
                    .padding(.top, 22)
                    .padding(.bottom, 44)
                    .padding(.horizontal, side)
                }
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y > heroHeight - 150
            } action: { _, past in
                withAnimation(.easeInOut(duration: 0.2)) { showBar = past }
            }
            .background { AmbientBackdrop(url: background) }
            .ignoresSafeArea(edges: [.top, .horizontal])
        }
        .background(Color.black)
        .toolbarBackground(showBar ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            // In the navigation bar, level with the back button, while a trailer is playing.
            if trailerShowing && !showBar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.select()
                        trailerMuted.toggle()
                    } label: {
                        Image(systemName: trailerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .accessibilityLabel(trailerMuted ? "Turn trailer sound on" : "Mute trailer")
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: trailerShowing)
        .navigationTitle(showBar ? name : "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onAppear {
            onTop = true
            // Details from memory: the season is set before the first frame, not mid-zoom.
            if meta != nil, !seasonPicked { pickSeason() }
        }
        .onDisappear { onTop = false; trailerMuted = true }
        .task(id: meta?.id) {
            guard let meta, similar.isEmpty else { return }
            let found = await SimilarTitles.find(for: meta)
            // Left meanwhile: a half-loaded row isn't kept, it loads again on return.
            if !Task.isCancelled { similar = found }
        }
        .task(id: wide) {
            let picked = await MetaResolver.heroArt(for: ref, portrait: !wide,
                                                    fallbacks: ArtworkURL.heroFallbacks(id: ref.id, background: background,
                                                                                        poster: meta?.poster ?? ref.poster,
                                                                                        portrait: !wide),
                                                    maxPixel: UIDevice.current.userInterfaceIdiom == .pad ? 2400 : 1800)
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.25)) { heroChosen = picked; heroReady = true } }
        }
        .task(id: "\(season)/\(orderedVideos.count)") {
            // TMDB's stills for the season on screen: the next place to look for an episode's
            // picture. Matched by season and episode number, so anime (Kitsu ids) gets them too.
            guard isSeries, TMDB.isConfigured, MetaResolver.mappable(ref.id),
                  let found = await MetaResolver.tmdbRef(for: ref.id), found.kind == .tv,
                  let details = await TMDB.details(found, seasons: [max(season, 1)]) else { return }
            var byNumber: [String: String] = [:]
            for video in details.videos(imdb: ref.id) {
                if let thumbnail = video.thumbnail, let s = video.season, let e = video.episode { byNumber["\(s):\(e)"] = thumbnail }
            }
            var next = stills
            for video in orderedVideos where (video.season ?? 1) == season || (season == 1 && video.season == nil) {
                if let e = video.episode, let still = byNumber["\(video.season ?? 1):\(e)"] { next[video.id] = still }
            }
            if !Task.isCancelled, next != stills { stills = next }
        }
        .task {
            let found = await MDBList.ratings(imdb: ref.id, type: ref.type)
            if !Task.isCancelled, !found.isEmpty { withAnimation(.easeOut(duration: 0.3)) { scores = found } }
        }
        .task {
            let found = await MetaResolver.extras(for: ref)
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.3)) {
                    if found != extras { extras = found }
                    trailersKnown = true
                }
            }
        }
        .navigationDestination(item: $streamsRoute) { route in
            StreamsView(video: route.video, queue: route.queue, startOver: route.startOver)
        }
    }

    private func heroHeight(for size: CGSize, top: CGFloat) -> CGFloat {
        if verticalSize == .compact { return max(size.height * 0.96, 320) }   // landscape iPhone
        if horizontalSize == .regular { return min(size.height * 0.72, 760) }  // iPad
        // As tall as Home's featured card, measured the same way (from the very top of the screen),
        // so the picture and trailer are framed alike and the logo sits below the faces.
        return max((size.height + top) * HeroCard.portraitShare, 520)
    }

    // MARK: Hero

    private func hero(height: CGFloat, side: CGFloat) -> some View {
        // Worked out here, not inside the reader, which runs again on every scroll frame.
        let primary = primary
        return GeometryReader { geo in
            let minY = geo.frame(in: .scrollView).minY
            let stretch = max(minY, 0)
            let lift = max(-minY, 0)
            // On pull-down the hero grows upward: its frame is `stretch` taller and lifted by as
            // much, so the title and buttons stay put above the page and the artwork, trailer and
            // shading all fill the room together (no seam where the top shade used to stop).
            ZStack(alignment: wide ? .bottomLeading : .bottom) {
                // The backdrop scrolls a little slower than the page and fades into the wash below.
                // The size Home's big card decodes at on iPhone, so opening a title from it shows the same picture at once.
                // TMDB's text-free art when there is one: no printed title behind the logo, and
                // on a phone a portrait poster, so the tall frame isn't a crop of a wide picture.
                // Nothing until it's decided, so the page never shows a stand-in first.
                RemoteImage(url: MetaResolver.decidedHeroArt(ref, portrait: !wide) ?? (heroReady ? heroChosen ?? background : nil),
                            maxPixel: UIDevice.current.userInterfaceIdiom == .pad ? 2400 : 1800,
                            placeholderSymbol: "")
                    .frame(width: geo.size.width, height: height + stretch)
                    .overlay(alignment: .bottom) {
                        // A fixed size, scaled on pull-down, so the video never re-lays out mid-gesture.
                        TrailerBackdrop(youtubeIds: MetaResolver.trailerList(meta?.trailerId, nil, extras?.trailers ?? []),
                                        active: onTop && !showBar && !starting && coordinator.current == nil,
                                        // Past the zoom: a new web player is built on the main thread.
                                        muted: trailerMuted, delay: 0.9) { trailerShowing = $0 }
                            .frame(width: geo.size.width, height: height)
                            .scaleEffect((height + stretch) / max(height, 1), anchor: .bottom)
                    }
                    .clipped()
                    .mask(LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: wide ? 0.7 : 0.55),
                        .init(color: .clear, location: 1),
                    ], startPoint: .top, endPoint: .bottom))
                    .offset(y: lift * 0.4)

                LinearGradient(stops: [
                    .init(color: .black.opacity(0.35), location: 0),
                    .init(color: .clear, location: 0.2),
                    .init(color: .clear, location: 0.45),
                    .init(color: .black.opacity(0.55), location: 0.78),
                    .init(color: .black.opacity(0.45), location: 0.92),
                    // Clear at the very bottom, so the hero runs into the page below without a seam.
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
                if wide {
                    LinearGradient(colors: [.black.opacity(0.85), .black.opacity(0.45), .clear],
                                   startPoint: .leading, endPoint: UnitPoint(x: 0.75, y: 0.5))
                }

                heroContent(primary)
                    .opacity(1 - min(lift / (height * 0.55), 1))
                    .padding(.horizontal, wide ? side + 36 : 20)
                    .padding(.bottom, wide ? 30 : 18)
            }
            .frame(width: geo.size.width, height: height + stretch)
            // Nothing spills below the hero (the backdrop drifts down as the page scrolls).
            .mask(Rectangle().padding(.top, -2000))
            .offset(y: -stretch)
        }
        .frame(height: height)
    }

    private func heroContent(_ primary: Primary?) -> some View {
        VStack(alignment: wide ? .leading : .center, spacing: 14) {
            TitleArt(logo: logo, name: name, maxHeight: short ? 64 : wide ? (Device.isPad ? 136 : 104) : 100)
                .frame(maxWidth: wide ? (Device.isPad ? 440 : 340) : .infinity,
                       maxHeight: short ? 64 : wide ? (Device.isPad ? 136 : 104) : 100,
                       alignment: wide ? .leading : .center)
                .padding(.horizontal, wide ? 0 : 36)
            factsLine
            if wide, let description = meta?.description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(short ? 2 : 3)
                    .frame(maxWidth: Device.isPad ? 560 : 480, alignment: .leading)
            }
            actionButtons(primary)
                .frame(maxWidth: wide ? (short ? 560 : 440) : .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
    }

    private var factsLine: some View {
        var facts: [String] = []
        if let year = meta?.releaseInfo, !year.isEmpty { facts.append(year) }
        if let runtime = meta?.runtime, !runtime.isEmpty { facts.append(runtime) }
        if let genres = meta?.genres, !genres.isEmpty { facts.append(genres.prefix(2).joined(separator: ", ")) }
        if isSeries, seasons.filter({ $0 != 0 }).count > 0 {
            let count = seasons.filter { $0 != 0 }.count
            facts.append(count == 1 ? "1 Season" : "\(count) Seasons")
        }
        return HStack(spacing: 8) {
            if let rating = meta?.imdbRating, !rating.isEmpty {
                HStack(spacing: 4) {
                    Text("IMDb")
                        .font(.caption2.weight(.black))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(Color(red: 0.96, green: 0.77, blue: 0.09), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(.black)
                    Text(rating).font(.footnote.weight(.bold).monospacedDigit())
                }
            }
            Text(facts.joined(separator: " · "))
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
            if let status = meta?.status, isSeries, status == "Continuing" || status == "Returning Series" {
                Text("NEW EPISODES")
                    .font(.caption2.weight(.heavy))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(0.6), lineWidth: 1))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .foregroundStyle(.white)
    }

    /// Play like Stremio: the stream used last time starts straight away; otherwise the list opens.
    private func start(_ route: StreamsRoute) async {
        Haptics.play()
        starting = true
        defer { starting = false }
        let item = await QuickPlay.resolve(video: route.video, queue: route.queue, addons: addons)
        // Left the page while the stream was looked up: nothing starts behind your back.
        guard onTop else { return }
        if let item {
            coordinator.play(item)
        } else {
            streamsRoute = route
        }
    }

    private func actionButtons(_ primary: Primary?) -> some View {
        // Landscape iPhone: Play and the actions share one row.
        let layout = short ? AnyLayout(HStackLayout(alignment: .center, spacing: 22))
                           : AnyLayout(VStackLayout(alignment: wide ? .leading : .center, spacing: 16))
        return layout {
            if let primary {
                VStack(spacing: 7) {
                    let waiting = primary.label.hasPrefix("Coming")
                    Button {
                        // Not out yet: nothing starts by itself, but an early copy can be looked for.
                        if waiting { Haptics.button(); streamsRoute = primaryRoute(primary.video) } else { Task { await start(primaryRoute(primary.video)) } }
                    } label: {
                        HStack(spacing: 8) {
                            if starting {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: waiting ? "calendar" : "play.fill")
                            }
                            Text(starting ? "Starting…" : primary.label)
                        }
                        .font(.headline)
                        // A phone's Play spans the page; on iPad it's a button, not a bar.
                        .frame(maxWidth: short ? 220 : Device.isPad && wide ? 320 : .infinity)
                        .frame(height: short ? 46 : 50)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(.black)
                    }
                    .buttonStyle(CardButtonStyle())
                    .disabled(starting)
                    .contextMenu {
                        Button("Choose Stream…", systemImage: "list.bullet") { streamsRoute = primaryRoute(primary.video) }
                    }
                    if let note = primary.note, !note.isEmpty, !short {
                        Text(note)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }
            } else if loading {
                RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.15)).frame(height: 50)
            }

            HStack(spacing: wide ? 26 : 0) {
                let saved = favorites.contains(ref.id)
                HeroAction(symbol: saved ? "checkmark" : "plus", label: "My List", wide: wide) {
                    withAnimation(.spring(duration: 0.3)) {
                        favorites.toggle(MetaRef(id: ref.id, type: type, name: name,
                                                 poster: meta?.poster ?? ref.poster,
                                                 background: background, logo: logo))
                    }
                }
                .sensoryFeedback(trigger: saved) { _, on in on ? SensoryFeedback.success : Haptics.buttonFeedback }

                if let trailer = MetaResolver.trailerList(meta?.trailerId, nil, extras?.trailers ?? []).first,
                   let url = URL(string: "https://www.youtube.com/watch?v=\(trailer)") {
                    HeroAction(symbol: "play.rectangle", label: "Trailer", wide: wide) { Haptics.button(); openURL(url) }
                } else if !wide, !trailersKnown {
                    // Its place is kept while it is looked up: the buttons share the width, so
                    // one arriving late moved the others from under the finger.
                    HeroAction(symbol: "play.rectangle", label: "Trailer", wide: wide) {}
                        .disabled(true)
                        .opacity(0.35)
                }

                if !isSeries {
                    let done = isWatched(movieRef.videoId)
                    HeroAction(symbol: done ? "checkmark.circle.fill" : "checkmark.circle", label: done ? "Watched" : "Mark Watched",
                               wide: wide) {
                        withAnimation(.snappy) {
                            watched.set([movieRef.videoId], watched: !done, metaId: ref.id, type: "movie", videoIds: nil)
                        }
                    }
                    .sensoryFeedback(trigger: done) { _, on in on ? SensoryFeedback.success : Haptics.buttonFeedback }
                }

                if trakt.connected, ref.id.hasPrefix("tt") {
                    TraktRatingMenu(metaId: ref.id, type: type) { rating in
                        HeroActionLabel(symbol: rating == nil ? "heart" : "heart.fill",
                                        label: rating.map { "Rated \($0)" } ?? "Rate", wide: wide)
                    }
                }

                if let url = shareLink {
                    ShareLink(item: url, subject: Text(name)) {
                        HeroActionLabel(symbol: "square.and.arrow.up", label: "Share", wide: wide)
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.9))
                }
            }
        }
    }

    private var shareLink: URL? {
        if let share = meta?.shareURL, let url = URL(string: share) { return url }
        if ref.id.hasPrefix("tt") { return URL(string: "https://www.imdb.com/title/\(ref.id)/") }
        return nil
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if let description = meta?.description, !description.isEmpty {
            Button {
                Haptics.select()
                withAnimation(.easeInOut) { expandedDescription.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(expandedDescription ? nil : 3)
                        .multilineTextAlignment(.leading)
                    if !expandedDescription && description.count > 160 {
                        Text("MORE")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Device.margin)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expandedDescription ? "Shows less" : "Shows the full synopsis")
        }
    }

    // MARK: Episodes

    private var seasonPicker: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(seasons, id: \.self) { number in
                        let ids = orderedVideos.filter { $0.season == number }.map(\.id)
                        let complete = !ids.isEmpty && ids.allSatisfy(isWatched)
                        let aired = orderedVideos.filter { $0.season == number && !$0.upcoming }.map(\.id)
                        Button {
                            Haptics.select()
                            withAnimation(.spring(duration: 0.3)) { season = number }
                        } label: {
                            HStack(spacing: 5) {
                                Text(number == 0 ? "Specials" : "Season \(number)")
                                if complete {
                                    Image(systemName: "checkmark").font(.caption2.weight(.heavy))
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(season == number ? Color.white : Color.white.opacity(0.12), in: Capsule())
                            .foregroundStyle(season == number ? .black : .white)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(number)
                        .accessibilityAddTraits(season == number ? .isSelected : [])
                        .accessibilityValue(complete ? "Watched" : "")
                        .contextMenu {
                            // Only what has aired is marked: a ✓ on a later episode would hide it when it comes out.
                            if complete || (!aired.isEmpty && aired.allSatisfy(isWatched)) {
                                Button("Mark Season as Unwatched", systemImage: "circle") { mark(ids, false) }
                            } else if !aired.isEmpty {
                                Button("Mark Season as Watched", systemImage: "checkmark.circle") { mark(aired, true) }
                            }
                        }
                    }
                }
                .padding(.horizontal, Device.margin)
            }
            .scrollIndicators(.hidden)
            // The season you're in may be far along the row.
            .onAppear { proxy.scrollTo(season, anchor: .center) }
            .onChange(of: season) { _, new in withAnimation(.snappy) { proxy.scrollTo(new, anchor: .center) } }
        }
    }

    /// Where an episode's picture is looked for when its own doesn't load, best first: TMDB's
    /// still, MetaHub's, then the show's backdrop.
    private func episodeFallbacks(_ video: StremioMeta.Video) -> [String] {
        var list: [String] = []
        if let still = stills[video.id] { list.append(still) }
        if ref.id.hasPrefix("tt"), let season = video.season, let episode = video.episode {
            list.append("https://episodes.metahub.space/\(ref.id)/\(season)/\(episode)/w780.jpg")
        }
        return list + ArtworkURL.backdrops(id: ref.id, background: meta?.background ?? ref.background)
    }

    private var episodeShelf: some View {
        ScrollViewReader { proxy in
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(episodes) { video in
                    let done = isWatched(video.id)
                    Button { Haptics.button(); streamsRoute = route(for: video) } label: {
                        EpisodeCard(video: video, progress: progress(for: video), watched: done,
                                    fallbacks: episodeFallbacks(video))
                    }
                    .buttonStyle(CardButtonStyle())
                    // Not aired yet: no streams to open (touch and hold still offers the list).
                    .disabled(video.upcoming)
                    .contextMenu {
                        Button("Play", systemImage: "play.fill") { Task { await start(route(for: video)) } }
                        Button("Choose Stream…", systemImage: "list.bullet") { streamsRoute = route(for: video) }
                        Divider()
                        if done {
                            Button("Mark as Unwatched", systemImage: "circle") { mark([video.id], false) }
                        } else {
                            if !video.upcoming {
                                Button("Mark as Watched", systemImage: "checkmark.circle") { mark([video.id], true) }
                            }
                            Button("Mark All Up to Here as Watched", systemImage: "checkmark.circle.badge.questionmark") {
                                markThrough(video)
                            }
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, Device.margin)
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        // Opens on the episode to watch, not always the first.
        .onAppear {
            if let target = shelfTarget, target != episodes.first?.id { proxy.scrollTo(target, anchor: .center) }
        }
        }
        .id(season)
        .transition(.opacity)
    }

    private func mark(_ ids: [String], _ on: Bool) {
        withAnimation(.snappy) {
            watched.set(ids, watched: on, metaId: ref.id, type: "series",
                        videoIds: addonVideoIds.isEmpty ? nil : addonVideoIds)
        }
        Haptics.mark(on)
    }

    /// This episode and every regular episode before it that has aired.
    private func markThrough(_ video: StremioMeta.Video) {
        guard let index = orderedVideos.firstIndex(where: { $0.id == video.id }) else { return }
        let ids = orderedVideos[...index].filter { ($0.season != 0 || video.season == 0) && !$0.upcoming }.map(\.id)
        guard !ids.isEmpty else { return }
        mark(ids, true)
    }

    // MARK: About

    @ViewBuilder
    private var aboutBlock: some View {
        if let meta {
            VStack(alignment: .leading, spacing: 16) {
                Text("About").font(Device.sectionFont).accessibilityAddTraits(.isHeader).foregroundStyle(.white)
                if wide, let description = meta.description, !description.isEmpty {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: 720, alignment: .leading)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: wide ? 220 : 150), spacing: 16, alignment: .topLeading)],
                          alignment: .leading, spacing: 18) {
                    ForEach(aboutFacts(meta), id: \.label) { fact in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(fact.label.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.45))
                            Text(fact.value)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if ref.id.hasPrefix("tt"), let imdb = URL(string: "https://www.imdb.com/title/\(ref.id)/") {
                    Link(destination: imdb) {
                        Label("View on IMDb", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.1), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(.horizontal, Device.margin)
        }
    }

    private struct Fact { let label: String; let value: String }

    private func aboutFacts(_ meta: StremioMeta) -> [Fact] {
        var facts: [Fact] = []
        if let date = meta.releaseDate {
            facts.append(Fact(label: isSeries ? "First aired" : "Released",
                              value: date.formatted(date: .long, time: .omitted)))
        } else if let year = meta.releaseInfo, !year.isEmpty {
            facts.append(Fact(label: "Released", value: year))
        }
        if let runtime = meta.runtime, !runtime.isEmpty {
            facts.append(Fact(label: isSeries ? "Episode length" : "Runtime", value: runtime))
        }
        if isSeries {
            let regular = seasons.filter { $0 != 0 }.count
            if regular > 0 { facts.append(Fact(label: "Seasons", value: "\(regular)")) }
            let aired = orderedVideos.filter { $0.season != 0 && !$0.upcoming }.count
            if aired > 0 { facts.append(Fact(label: "Episodes", value: "\(aired)")) }
            if let status = meta.status, !status.isEmpty { facts.append(Fact(label: "Status", value: status)) }
            if let upcoming = orderedVideos.filter(\.upcoming).compactMap(\.releaseDate).min() {
                facts.append(Fact(label: "Next episode", value: upcoming.formatted(date: .abbreviated, time: .omitted)))
            }
        }
        if !meta.genres.isEmpty { facts.append(Fact(label: "Genres", value: meta.genres.joined(separator: ", "))) }
        if !meta.directors.isEmpty { facts.append(Fact(label: meta.directors.count > 1 ? "Directors" : "Director",
                                                       value: meta.directors.joined(separator: ", "))) }
        if !meta.writers.isEmpty { facts.append(Fact(label: "Writers", value: meta.writers.prefix(4).joined(separator: ", "))) }
        if let original = extras?.originalTitle, original != meta.name, !original.isEmpty {
            facts.append(Fact(label: "Original title", value: original))
        }
        if let companies = extras?.companies, !companies.isEmpty {
            facts.append(Fact(label: "Production", value: companies.prefix(3).joined(separator: ", ")))
        }
        if let country = meta.country, !country.isEmpty { facts.append(Fact(label: "Country", value: country)) }
        if let language = meta.language, !language.isEmpty { facts.append(Fact(label: "Language", value: language)) }
        if let awards = meta.awards, !awards.isEmpty { facts.append(Fact(label: "Awards", value: awards)) }
        return facts
    }

    // MARK: Data

    private func progress(for video: StremioMeta.Video) -> Double? {
        watch.entries.first { $0.ref.videoId == video.id }?.progress
    }

    private var loadFailedNotice: some View {
        VStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .font(.title2)
                .foregroundStyle(.white.opacity(0.6))
            Text("Couldn't load the details")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Cinemeta, TVmaze, IMDb and your addons didn't answer. Check your connection and try again.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.6))
            Button {
                Haptics.button()
                Task { await load() }
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(height: 40)
                    .background(.white, in: Capsule())
                    .foregroundStyle(.black)
            }
            .buttonStyle(CardButtonStyle())
            .padding(.top, 4)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Device.margin)
    }

    /// Season numbers in the order their episodes come.
    private static func seasons(in ordered: [StremioMeta.Video]) -> [Int] {
        var seen: [Int] = []
        for video in ordered {
            if let s = video.season, !seen.contains(s) { seen.append(s) }
        }
        return seen
    }

    /// Brings in Stremio's ✓ marks, then opens on the season you were watching, otherwise the
    /// next one up.
    private func pickSeason() {
        seasonPicked = true
        // Stremio's marks are indexed by the addon's episode list: only a current list reads them.
        if loaded || fresh, !addonVideoIds.isEmpty { watched.reconcile(metaId: ref.id, videoIds: addonVideoIds) }
        if let latest = watch.entries.first(where: { $0.ref.metaId == ref.id }),
           let video = orderedVideos.first(where: { $0.id == latest.ref.videoId }),
           let s = video.season {
            season = s
        } else if let s = nextUp?.season {
            season = s
        } else if let last = orderedVideos.last(where: { !$0.upcoming && $0.season != 0 })?.season, seasons.contains(last) {
            // All caught up: the latest season, not the first.
            season = last
        } else if let first = seasons.first {
            season = first
        }
    }

    private func load() async {
        guard !loaded else {
            // Left before the other sources answered.
            if let meta { await enrich(meta) }
            return
        }
        let found: StremioMeta
        if fresh, let meta {
            found = meta
        } else {
            loading = meta == nil
            loadFailed = false
            // Cinemeta first (richest for IMDb titles), then your addons, TVmaze and IMDb.
            let answer = await MetaResolver.resolve(ref, addons: addons.addons)
            loading = false
            guard let answer else {
                if !Task.isCancelled, meta == nil { withAnimation { loadFailed = true } }
                return
            }
            found = answer
            let ordered = EpisodeQueue.ordered(found.videos)
            orderedVideos = ordered
            seasons = Self.seasons(in: ordered)
            // From the saved copy: `found` may already have episodes other sources added.
            addonVideoIds = await MetaResolver.savedVideoIds(type: ref.type, id: ref.id) ?? []
            withAnimation(.smooth(duration: 0.45)) { meta = found }
        }
        loaded = true
        if !seasonPicked {
            pickSeason()
        } else if !addonVideoIds.isEmpty {
            watched.reconcile(metaId: ref.id, videoIds: addonVideoIds)
        }

        await enrich(found)
    }

    /// Fills what Cinemeta left out (synopsis, genres, cast, episode stills…) from the other
    /// sources, after the page is already showing.
    private func enrich(_ found: StremioMeta) async {
        guard !enriched else { return }
        let answer = await MetaResolver.enrichIfThin(found, ref: ref, addons: addons.addons)
        guard !Task.isCancelled else { return }
        enriched = true
        guard let richer = answer else { return }
        if richer.videos.count != found.videos.count {
            let ordered = EpisodeQueue.ordered(richer.videos)
            let seen = Self.seasons(in: ordered)
            orderedVideos = ordered
            seasons = seen
            // addonVideoIds stays the addon's own list: Stremio's watched field is indexed by it,
            // and anchoring it on an added episode makes Stremio reset the show's marks.
            if !seen.contains(season), let first = seen.first { season = first }
        } else {
            orderedVideos = EpisodeQueue.ordered(richer.videos)
        }
        withAnimation(.smooth(duration: 0.45)) { meta = richer }
    }
}

// MARK: - Pieces

/// The page's backdrop, blurred into a wash of colour behind everything.
private struct AmbientBackdrop: View {
    let url: String?
    @State private var wash: UIImage?

    private struct Key: Equatable {
        let url: String?
        let size: CGSize
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let wash {
                    Image(uiImage: wash)
                        .resizable()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(1.4)
                        .opacity(0.55)
                        .transition(.opacity)
                }
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.2), location: 0),
                    .init(color: .black.opacity(0.6), location: 0.5),
                    .init(color: .black.opacity(0.92), location: 1),
                ], startPoint: .top, endPoint: .bottom)
            }
            .task(id: Key(url: url, size: geo.size)) {
                let made = await Self.wash(url, size: geo.size)
                if !Task.isCancelled, made !== wash { withAnimation(.easeOut(duration: 0.2)) { wash = made } }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private nonisolated(unsafe) static let context = CIContext()

    /// The page's picture as it looks cropped to the screen, scaled 1.4× and blurred 60 pt, made
    /// once off the main thread: a live blur that size was redrawn on every frame of the zoom
    /// and of every scroll.
    static func wash(_ url: String?, size: CGSize) async -> UIImage? {
        guard size.width > 0, size.height > 0, let resolved = ArtworkURL.best(url, maxPixel: 240),
              let image = await ImagePipeline.shared.image(resolved, maxPixel: 240) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let cg = image.cgImage else { return nil }
            let source = CIImage(cgImage: cg)
            let crop = ArtworkURL.fillCrop(source.extent, aspect: size.width / size.height)
            // 60 points on screen, in this picture's pixels once it's stretched to 1.4× the screen.
            let sigma = 60 * crop.width / (1.4 * size.width)
            let blurred = source.cropped(to: crop).applyingGaussianBlur(sigma: sigma)
            guard let out = context.createCGImage(blurred, from: crop) else { return nil }
            return UIImage(cgImage: out)
        }.value
    }
}

private struct HeroAction: View {
    let symbol: String
    let label: String
    let wide: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HeroActionLabel(symbol: symbol, label: label, wide: wide)
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.9))
    }
}

private struct HeroActionLabel: View {
    let symbol: String
    let label: String
    let wide: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 24)
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.9))
        .frame(maxWidth: wide ? nil : .infinity)
        .frame(minWidth: 64)
        .contentShape(Rectangle())
    }
}

struct EpisodeCard: View {
    let video: StremioMeta.Video
    let progress: Double?
    var watched: Bool = false
    /// Tried in turn when the episode's own picture doesn't load.
    var fallbacks: [String] = []
    private let width: CGFloat = Device.size(280)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(candidates: [video.thumbnail].compactMap { $0 } + fallbacks.filter { $0 != video.thumbnail },
                            maxPixel: ArtworkURL.widePixels, placeholderSymbol: "tv")
                    .frame(width: width, height: width * 9 / 16)
                    .opacity(video.upcoming ? 0.45 : 1)
                if let progress, !watched {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.3))
                            Capsule().fill(.white).frame(width: geo.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                    .padding(10)
                }
                if watched {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(.black)
                        .frame(width: 24, height: 24)
                        .background(.white, in: Circle())
                        .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.08)))

            Text(caption)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
            Text(video.title ?? "Episode")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if let overview = video.overview {
                Text(overview)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(watched ? "Watched" : progress.map { "\(Int($0 * 100)) percent watched" } ?? "")
    }

    /// "EPISODE 3 · JAN 21, 2008 · ★ 7.7", or "COMING MAR 3" for one not out yet.
    private var caption: String {
        var parts = [video.episode.map { "EPISODE \($0)" } ?? "EPISODE"]
        if let date = video.releaseDate {
            let text = date.formatted(date: .abbreviated, time: .omitted).uppercased()
            parts.append(video.upcoming ? "COMING \(text)" : text)
        }
        if let rating = video.rating, !video.upcoming { parts.append("★ \(rating)") }
        return parts.joined(separator: " · ")
    }
}

/// Episode order and "what comes next", shared by the title page and Continue Watching.
enum EpisodeQueue {
    static func ordered(_ videos: [StremioMeta.Video]) -> [StremioMeta.Video] {
        videos.sorted { a, b in
            let sa = a.season == 0 ? Int.max : (a.season ?? 0)
            let sb = b.season == 0 ? Int.max : (b.season ?? 0)
            if sa != sb { return sa < sb }
            return (a.episode ?? 0) < (b.episode ?? 0)
        }
    }

    /// The first episode when nothing is watched, else the first one out and unwatched after the
    /// last ✓, else one skipped before it; nil when everything out is watched.
    static func nextUp(in list: [StremioMeta.Video], watched: (String) -> Bool) -> StremioMeta.Video? {
        guard let last = list.lastIndex(where: { watched($0.id) }) else { return list.first }
        return list[(last + 1)...].first { !$0.upcoming && !watched($0.id) }
            ?? list[..<last].first { !$0.upcoming && !watched($0.id) }
    }

    /// Up to 40 episodes after `videoId`; specials only follow a special.
    static func following(_ videoId: String, in ordered: [StremioMeta.Video]) -> [StremioMeta.Video] {
        guard let index = ordered.firstIndex(where: { $0.id == videoId }) else { return [] }
        let current = ordered[index]
        return Array(ordered[(index + 1)...]
            // Not episodes still to air: Up Next would count down to nothing.
            .filter { (current.season == 0 || $0.season != 0) && !$0.upcoming }
            .prefix(40))
    }

    /// The queue after an episode, fetched from the meta addons (for Continue Watching).
    @MainActor
    static func queue(after video: VideoRef, addons: AddonStore) async -> [VideoRef] {
        guard video.type == "series" else { return [] }
        let ref = MetaRef(id: video.metaId, type: video.type, name: video.name, poster: video.poster,
                          background: video.background)
        guard let meta = await MetaResolver.resolve(ref, addons: addons.addons) else { return [] }
        let background = meta.background ?? video.background
        return following(video.videoId, in: ordered(meta.videos)).map { episode in
            let label = [episode.code, episode.title].compactMap { $0 }.joined(separator: " · ")
            return VideoRef(type: video.type, metaId: video.metaId, videoId: episode.id, name: video.name,
                            poster: video.poster, episodeLabel: label.isEmpty ? episode.id : label,
                            background: episode.thumbnail ?? background)
        }
    }
}
