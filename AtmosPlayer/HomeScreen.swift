import SwiftUI

// MARK: - Home

/// A storefront like the TV app and Netflix: a featured hero, Continue Watching, Top 10s,
/// new releases, suggestions, genres. Everything comes from Cinemeta, not from every addon.
struct HomeScreen: View {
    @EnvironmentObject private var addons: AddonStore
    @EnvironmentObject private var watch: WatchStore
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var coordinator: PlayerCoordinator
    @ObservedObject private var feed = HomeFeed.shared
    @ObservedObject private var calendar = EpisodeCalendar.shared
    @ObservedObject private var recommender = Recommender.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var watchedMarks = WatchedStore.shared

    @State private var path = NavigationPath()
    /// The next page opens without a tap of its own.
    @State private var quietPush = false
    @AppStorage(HomeCinema.key) private var cinema = ""
    /// Title pages zoom out of the card tapped.
    @Namespace private var zoom
    @State private var startingId: String?
    @State private var pull = HeroPull()

    private var showsHero: Bool { !feed.hero.isEmpty }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { outer in
            // Runs edge to edge; rows keep clear of the notch in landscape.
            let side = max(outer.safeAreaInsets.leading, outer.safeAreaInsets.trailing)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if showsHero {
                        HeroCarousel(items: feed.hero, sideInset: side, pull: pull) { open($0) }
                            .padding(.bottom, 26)
                    } else if feed.loading {
                        HomeSkeleton()
                    }
                LazyVStack(alignment: .leading, spacing: Device.sectionSpacing) {
                    continueWatching

                    if let recommended = recommender.row("recommended") {
                        HomeSectionView(section: recommended)
                    }

                    if !freshEpisodes.isEmpty {
                        Shelf(title: "New Episodes", spacing: 14) {
                            ForEach(freshEpisodes) { item in
                                NavigationLink(value: item.series) {
                                    CalendarEpisodeCard(item: item, upcoming: false)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                    }

                    ForEach(feed.top.prefix(2)) { section in
                        HomeSectionView(section: section)
                    }

                    if !favorites.items.isEmpty {
                        Shelf(title: "My List") {
                            ForEach(favorites.items, id: \.id) { ref in
                                NavigationLink(value: ref) {
                                    PosterCard(title: ref.name, subtitle: nil, poster: ref.poster, id: ref.id, type: ref.type)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                    }

                    if let liked = recommender.row("like-favorites") {
                        HomeSectionView(section: liked)
                    }

                    ForEach(feed.top.dropFirst(2)) { section in
                        HomeSectionView(section: section)
                    }

                    // TMDB's picks for your last title when there are any; else the genre row.
                    if let because = recommender.becauseRows.first {
                        HomeSectionView(section: because)
                    } else if let suggestion = feed.suggestion {
                        HomeSectionView(section: suggestion)
                    }

                    if !calendar.upcoming.isEmpty {
                        Shelf(title: "Coming Soon to Your Shows", spacing: 14) {
                            ForEach(calendar.upcoming) { item in
                                NavigationLink(value: item.series) {
                                    CalendarEpisodeCard(item: item, upcoming: true)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                    }

                    if !feed.isEmpty {
                        GenreBrowser()
                    }

                    ForEach(["trakt-picks", "gems-for-you", "popular-genres", "discover-new"], id: \.self) { id in
                        if let row = recommender.row(id) {
                            HomeSectionView(section: row)
                        }
                    }

                    ForEach(feed.rest) { section in
                        HomeSectionView(section: section)
                    }

                    if !account.library.isEmpty {
                        Shelf(title: "From Your Stremio Library") {
                            ForEach(account.library, id: \.id) { ref in
                                NavigationLink(value: ref) {
                                    PosterCard(title: ref.name, subtitle: nil, poster: ref.poster, id: ref.id, type: ref.type)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                    }

                    if feed.isEmpty && !feed.loading {
                        ContentUnavailableView {
                            Label("Home couldn't load", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text("Check your connection and try again.")
                        } actions: {
                            Button("Try Again") { Haptics.button(); Task { await feed.load(force: true) } }
                                .buttonStyle(PrimaryButtonStyle())
                        }
                        .padding(.top, 80)
                    }
                }
                .padding(.horizontal, side)
                .padding(.top, showsHero ? 0 : 12)
                }
                .padding(.bottom, 36)
            }
            .background(Color.black)
            .scrollIndicators(.hidden)
            // How far Home is pulled down past its top: the hero's artwork grows into that room
            // instead of leaving black above it.
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(-(geometry.contentOffset.y + geometry.contentInsets.top), 0)
            } action: { _, stretch in
                pull.stretch = stretch
            }
            .ignoresSafeArea(edges: showsHero ? [.top, .horizontal] : .horizontal)
            }
            .background(Color.black)
            .navigationTitle("Home")
            .toolbar(showsHero ? .hidden : .visible, for: .navigationBar)
            .modifier(BrowseDestinations(zoom: zoom))
            .environment(\.zoomNamespace, zoom)
            .task { await Task { await feed.load() }.value }
            // Rows kept from last time are renewed when the connection is back.
            .onReceive(Connection.shared.$online.removeDuplicates().dropFirst()) { online in
                if online { Task { await feed.load(reconnected: true) } }
            }
            .task(id: watch.entries.first?.ref.metaId) {
                let latest = watch.entries.first
                await Task { await feed.loadSuggestion(from: latest) }.value
            }
            // Personal rows: rebuilt when what you watch or save changes (at most every few hours otherwise).
            .task(id: tasteKey) {
                ViewingLog.shared.observe(watch: watch, favorites: favorites)
                guard PreviewMode.screen == nil else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                let library = account.library
                await Task { await recommender.refresh(watch: watch, favorites: favorites, library: library) }.value
            }
            // The shows you follow: refreshed when that list changes.
            .task(id: followedKey) {
                let shows = followed
                await Task { await calendar.load(series: shows) }.value
            }
            .refreshable {
                await account.sync(addons: addons, watch: watch)
                await feed.load(force: true)
                await calendar.load(series: followed, force: true)
            }
            .task {
                // CI screenshots only: open a title page.
                if PreviewMode.screen?.hasPrefix("detail") == true, path.isEmpty {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if PreviewMode.screen == "detail-fallback" {
                        // Listed by Cinemeta search as a series, but only has details as a film.
                        path.append(MetaRef(id: "tt10163430", type: "series", name: "121212", poster: nil))
                    } else {
                        path.append(MetaRef(id: "tt0903747", type: "series", name: "Breaking Bad", poster: nil))
                    }
                }
            }
        }
        // On the stack itself, not its root page: the root isn't on screen while a title page is
        // pushed, so a task there never ran and a link or the widget was ignored until you went back.
        // A title asked for by Spotlight or a link.
        .task(id: router.revision) {
            if case .title(let ref)? = router.pending {
                _ = router.take()
                path = NavigationPath()
                path.append(ref)
            }
        }
        // A page opening, however it was tapped.
        .onChange(of: path.count) { old, new in
            // Continue Watching gave its own when it was tapped.
            if quietPush { quietPush = false; return }
            if new > old { Haptics.button() } else if new < old { Haptics.back() } }
        .task(id: coordinator.pendingResume) {
            guard let id = coordinator.pendingResume else { return }
            coordinator.pendingResume = nil
            if let entry = watch.entries.first(where: { $0.ref.videoId == id }) {
                path = NavigationPath()
                // Its own task: clearing pendingResume above restarts (cancels) this one.
                Task { await resume(entry.ref) }
            }
        }
    }

    /// New episodes not watched yet (one watched since the row loaded drops out at once).
    private var freshEpisodes: [EpisodeCalendar.Item] {
        calendar.fresh.filter { !watchedMarks.isWatched($0.video.id, metaId: $0.series.id) }
    }

    /// Series in My List, the Stremio library and Continue Watching.
    private var followed: [MetaRef] {
        let watching = watch.entries.map {
            MetaRef(id: $0.ref.metaId, type: $0.ref.type, name: $0.ref.name, poster: $0.ref.poster,
                    background: $0.ref.background)
        }
        // Being watched first: the calendar asks for a limited number of shows.
        return watching + favorites.items + account.library
    }

    private var tasteKey: String {
        "\(watch.entries.first?.id ?? "")|\(watch.entries.count)|\(favorites.items.count)|\(account.library.count)|\(cinema)"
    }

    private var followedKey: String {
        followed.filter { $0.type == "series" }.map(\.id).sorted().joined(separator: ",")
    }

    // MARK: Continue Watching

    @ViewBuilder
    private var continueWatching: some View {
        if !watch.entries.isEmpty {
            Shelf(title: "Continue Watching", spacing: 14) {
                ForEach(watch.entries) { entry in
                    ContinueTile(entry: entry, busy: startingId == entry.id) {
                        Task { await resume(entry.ref) }
                    } actions: {
                        continueActions(entry)
                    }
                }
            }
        }
    }

    /// Long-press (or the ••• button) on a Continue Watching tile.
    @ViewBuilder
    private func continueActions(_ entry: WatchStore.Entry) -> some View {
        Button("Resume", systemImage: "play.fill") {
            Task { await resume(entry.ref) }
        }
        Button("Choose Another Stream…", systemImage: "list.bullet.rectangle") {
            Task { await chooseStream(entry.ref) }
        }
        Button("Play from Beginning", systemImage: "backward.end.fill") {
            Task { await resume(entry.ref, startOver: true) }
        }
        Button(entry.ref.type == "series" ? "Go to Series" : "Go to Movie", systemImage: "info.circle") {
            path.append(MetaRef(id: entry.ref.metaId, type: entry.ref.type, name: entry.ref.name,
                                poster: entry.ref.poster))
        }
        Divider()
        Button("Remove from Continue Watching", systemImage: "xmark.circle", role: .destructive) {
            Haptics.removed()
            withAnimation(.snappy) { watch.remove(entry.ref.videoId) }
        }
    }

    private func open(_ item: MetaPreview) {
        // From the hero: a plain push (its art isn't a card to zoom out of).
        ZoomTap.plain.insert(item.id)
        path.append(MetaRef(item))
    }

    /// Continue Watching resumes with the stream used last time, like Stremio; if there isn't
    /// one, the stream list opens.
    private func resume(_ video: VideoRef, startOver: Bool = false) async {
        guard startingId == nil else { return }
        Haptics.play()
        startingId = video.videoId
        defer { startingId = nil }
        let playing = coordinator.current?.id, depth = path.count
        let queue = await QuickPlay.queue(after: video, addons: addons)
        let found = await QuickPlay.resolve(video: video, queue: queue, addons: addons)
        // Something else was opened while the addons were asked: that one stays.
        guard coordinator.current?.id == playing, path.count == depth else { return }
        if var item = found {
            item.startOver = startOver
            coordinator.play(item)
        } else {
            // Asked for by the widget during another film: the list must not open behind it.
            coordinator.current = nil
            quietPush = true
            path.append(StreamsRoute(video: video, queue: queue, startOver: startOver))
        }
    }

    /// Opens the stream list for this movie / episode, so another stream can be picked.
    private func chooseStream(_ video: VideoRef) async {
        guard startingId == nil else { return }
        startingId = video.videoId
        defer { startingId = nil }
        let queue = await EpisodeQueue.queue(after: video, addons: addons)
        path.append(StreamsRoute(video: video, queue: queue))
    }
}

// MARK: - Sections

struct HomeSectionView: View {
    let section: HomeSection

    var body: some View {
        switch section.style {
        case .ranked:
            Shelf(title: section.title, spacing: 2) {
                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(value: MetaRef(item)) {
                        RankedCard(rank: index + 1, item: item)
                    }
                    .buttonStyle(CardButtonStyle())
                }
            }
        case .wide:
            Shelf(title: section.title, seeAll: section.seeAll, spacing: 14) {
                ForEach(section.items) { item in
                    NavigationLink(value: MetaRef(item)) {
                        WideCard(item: item)
                    }
                    .buttonStyle(CardButtonStyle())
                }
            }
        case .poster:
            Shelf(title: section.title, seeAll: section.seeAll) {
                ForEach(section.items) { item in
                    NavigationLink(value: MetaRef(item)) {
                        PosterCard(title: item.name, subtitle: item.releaseInfo, poster: item.poster, id: item.id, type: item.type)
                    }
                    .buttonStyle(CardButtonStyle())
                }
            }
        }
    }
}

/// "1 [poster]" — a Top 10 entry with its big outlined number.
struct RankedCard: View {
    let rank: Int
    let item: MetaPreview

    var body: some View {
        HStack(alignment: .bottom, spacing: Device.size(rank == 10 ? -30 : -18)) {
            RankNumber(rank: rank)
            RemoteImage(candidates: ArtworkURL.posters(id: item.id, poster: item.poster),
                        lookup: ArtworkLookup(id: item.id, type: item.type, kind: .poster), maxPixel: ArtworkURL.posterPixels)
                .frame(width: Device.size(112), height: Device.size(168))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.08)))
        }
        .padding(.trailing, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Number \(rank), \(item.name)")
        .titleCard(MetaRef(item))
    }
}

private struct RankNumber: View {
    let rank: Int

    var body: some View {
        let text = Text("\(rank)").font(.system(size: Device.size(118), weight: .black, design: .rounded))
        ZStack {
            // A thin light outline around a dark figure, the classic Top 10 look.
            text.foregroundStyle(.white.opacity(0.55)).offset(x: -1.5)
            text.foregroundStyle(.white.opacity(0.55)).offset(x: 1.5)
            text.foregroundStyle(.white.opacity(0.55)).offset(y: -1.5)
            text.foregroundStyle(.white.opacity(0.55)).offset(y: 1.5)
            text.foregroundStyle(Color(white: 0.06))
        }
        .fixedSize()
        .offset(y: Device.size(18))
        .frame(height: Device.size(168), alignment: .bottom)
        .clipped()
    }
}

/// A 16:9 backdrop card with the title's logo, for New Releases and acclaimed rows.
struct WideCard: View {
    let item: MetaPreview
    var width: CGFloat = Device.size(280)

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(candidates: ArtworkURL.backdrops(id: item.id, background: item.background, poster: item.poster),
                            lookup: ArtworkLookup(id: item.id, type: item.type, kind: .backdrop), maxPixel: ArtworkURL.widePixels)
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                if let logo = item.logo, let url = URL(string: logo) {
                    LogoImage(url: url, failed: .constant(false))
                        .frame(maxWidth: width * 0.5, maxHeight: 42, alignment: .bottomLeading)
                        .padding(12)
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.08)))

            Text(item.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(HomeText.facts(item))
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .titleCard(MetaRef(item))
    }
}

enum HomeText {
    /// "Thriller · Drama · 2025 · ★ 7.4"
    static func facts(_ item: MetaPreview, genres: Int = 2) -> String {
        var parts = Array(item.genres.prefix(genres))
        if let year = item.releaseInfo, !year.isEmpty { parts.append(year) }
        if let rating = item.imdbRating, !rating.isEmpty { parts.append("★ \(rating)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Continue Watching tile

struct ContinueTile<Actions: View>: View {
    let entry: WatchStore.Entry
    let busy: Bool
    let onPlay: () -> Void
    @ViewBuilder let actions: () -> Actions

    private let width: CGFloat = Device.size(270)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onPlay) {
                ZStack(alignment: .bottomLeading) {
                    LandscapeArtwork(candidates: ArtworkURL.landscapeCandidates(for: entry.ref))
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                        ProgressBar(progress: entry.progress)
                    }
                    .padding(12)
                    if busy {
                        Color.black.opacity(0.35)
                        ProgressView().controlSize(.large).tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: width, height: width * 9 / 16)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.08)))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(CardButtonStyle())
            .contextMenu { actions() }
            // One sentence for VoiceOver instead of "play", then the title, then the time.
            .accessibilityLabel("Resume \(entry.ref.name), \(subtitle)")
            .accessibilityValue("\(Int(entry.progress * 100)) percent watched")

            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.ref.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .accessibilityHidden(true)
                Spacer(minLength: 0)
                Menu {
                    actions()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 32, height: 32)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(-6)
                .accessibilityLabel("More for \(entry.ref.name)")
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private var subtitle: String {
        let left = max(entry.duration - entry.position, 0)
        let minutes = Int(left / 60)
        // The next episode, queued when the last one finished, has no length yet.
        let remaining = entry.duration <= 0 ? "Up next"
            : minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min left" : "\(minutes) min left"
        if let label = entry.ref.episodeLabel { return "\(label) · \(remaining)" }
        return remaining
    }
}

private struct ProgressBar: View {
    let progress: Double

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.3))
            .frame(height: 4)
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule().fill(.white).frame(width: geo.size.width * max(progress, 0.02))
                }
            }
    }
}

// MARK: - Hero

/// How far Home is pulled past its top. A reference the carousel reads, so the pull redraws the
/// hero alone and not every shelf on the page.
@Observable
final class HeroPull {
    var stretch: CGFloat = 0
}

/// The featured carousel at the top of Home: one title at a time, full bleed, moving on by
/// itself with a progress line under the current page (like the TV app). Swiping pauses it.
struct HeroCarousel: View {
    let items: [MetaPreview]
    /// Room for the notch in landscape (the carousel itself runs edge to edge).
    var sideInset: CGFloat = 0
    var pull = HeroPull()
    let onOpen: (MetaPreview) -> Void
    @EnvironmentObject private var coordinator: PlayerCoordinator
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.scenePhase) private var scenePhase

    @State private var current: String?
    /// Gesture state, so it also ends when the page's scrolling takes the swipe over: left on,
    /// it froze the page and kept its trailer from ever starting.
    @GestureState private var dragging = false
    /// 0…1: how far the current page's timer has run (drives the indicator).
    @State private var fill: CGFloat = 0
    @State private var cycle = 0
    /// The page whose trailer is showing; it gets longer before moving on.
    @State private var trailerPage: String?
    @State private var timerPage: String?
    /// On screen: not scrolled away, not covered by a pushed page or another tab.
    @State private var onScreen = true
    @State private var appeared = true
    /// Trailer sound, like the TV app's speaker button. Muted again whenever Home leaves the screen.
    @State private var trailerMuted = true
    /// Trailers looked up for pages whose catalog listed none (titles from TMDB lists), by title id.
    @State private var trailers: [String: [String]] = [:]

    private let interval: Double = 7

    private var wide: Bool { verticalSize == .compact || horizontalSize == .regular }
    private var activeId: String? {
        // A page that has left the list (pruned or replaced meanwhile) hands over to the first.
        if let current, items.contains(where: { $0.id == current }) { return current }
        return items.first?.id
    }

    private struct TimerKey: Equatable {
        let page: String?
        let cycle: Int
        let paused: Bool
        let trailer: Bool
        /// The page's trailers are known: found after the page appeared, the wait starts again, longer.
        let hasTrailer: Bool
    }

    private var trailerShowing: Bool { trailerPage != nil && trailerPage == activeId }
    /// How long a page with its trailer playing stays before the next one.
    private let trailerInterval: Double = 28

    private var paused: Bool {
        // Also while a title page covers Home: a hidden page change is main-thread work that
        // would land in the middle of that page's scrolling.
        // And under VoiceOver, where a page changing by itself moves what is being read.
        dragging || coordinator.current != nil || scenePhase != .active || !appeared
            || UIAccessibility.isVoiceOverRunning
    }

    var body: some View {
        GeometryReader { geo in
            // The TV app's hero: one page at a time, and a change of page (a swipe or the timer)
            // dissolves the old picture into the new one in place. Only the page shown is drawn,
            // so nothing slides past or ghosts over it.
            ZStack {
                ForEach(items) { item in
                    if item.id == activeId {
                        HeroCard(item: item, wide: wide, active: true, sideInset: sideInset,
                                 trailers: trailer(item),
                                 previewing: !paused && onScreen && appeared,
                                 muted: trailerMuted,
                                 stretch: pull.stretch,
                                 onTrailer: { showing in
                                     if showing { trailerPage = item.id }
                                     else if trailerPage == item.id { trailerPage = nil }
                                 }) { onOpen(item) }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .transition(.opacity)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            // Swipe sideways for the next or previous page. Simultaneous, so Home still scrolls
            // up and down from here, and taps on the page and its buttons still go through.
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .updating($dragging) { value, state, _ in
                        if !state, abs(value.translation.width) > abs(value.translation.height) { state = true }
                    }
                    .onEnded { value in
                        let dx = value.translation.width, dy = value.translation.height
                        let flick = value.predictedEndTranslation.width
                        guard abs(dx) > abs(dy) * 1.3, abs(dx) > 50 || abs(flick) > 140 else {
                            cycle += 1
                            return
                        }
                        step(dx < 0 ? 1 : -1)
                    }
            )
            .overlay(alignment: .topTrailing) {
                if trailerShowing {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { trailerMuted.toggle() }
                    } label: {
                        Image(systemName: trailerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 38, height: 38)
                            .glass(Circle(), interactive: true)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.9))
                    .foregroundStyle(.white)
                    .sensoryFeedback(Haptics.selectFeedback, trigger: trailerMuted)
                    .accessibilityLabel(trailerMuted ? "Turn trailer sound on" : "Mute trailer")
                    // Below the status bar (the carousel runs under it).
                    .padding(.top, Self.topInset + 8)
                    .padding(.trailing, (wide ? sideInset : 0) + 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .animation(.smooth(duration: 0.3), value: trailerShowing)
            .overlay(alignment: wide ? .bottomTrailing : .bottom) {
                indicator
                    .padding(.bottom, wide ? 22 : 12)
                    .padding(.trailing, wide ? sideInset + 28 : 0)
            }
        }
        .modifier(HeroSize(wide: wide, landscape: verticalSize == .compact))
        .onScrollVisibilityChange(threshold: 0.35) { onScreen = $0 }
        .onAppear { appeared = true }
        .onDisappear {
            appeared = false
            trailerMuted = true
        }
        .onChange(of: coordinator.current?.id) { _, playing in
            if playing != nil { trailerMuted = true }
        }
        // A page that was removed (its artwork never loaded) hands over to the first one.
        .onChange(of: items.map(\.id)) { _, ids in
            if let current, !ids.contains(current) { self.current = nil }
        }
        // This page's trailer is found if its catalog had none, and the pages either side are
        // decoded (and their trailers found) before you swipe to them.
        .task(id: activeId) {
            guard let index = items.firstIndex(where: { $0.id == activeId }) else { return }
            await findTrailer(items[index])
            guard items.count > 1 else { return }
            for neighbour in [items[(index + 1) % items.count], items[(index + items.count - 1) % items.count]] {
                _ = await MetaResolver.heroArt(for: MetaRef(neighbour), portrait: !wide,
                                               fallbacks: ArtworkURL.heroFallbacks(id: neighbour.id, background: neighbour.background,
                                                                                   poster: neighbour.poster, portrait: !wide),
                                               maxPixel: HeroCard.pixels)
                await LogoImage.prepare(neighbour.logo)
                await findTrailer(neighbour)
            }
        }
        // Auto-advance. Restarts when the page changes, after a swipe, and pauses while
        // playing or in the background.
        .task(id: TimerKey(page: activeId, cycle: cycle, paused: paused, trailer: trailerShowing,
                           hasTrailer: activeItem.map { !trailer($0).isEmpty } == true)) {
            // The trailer starting on this page only stretches the time left: the indicator
            // carries on from where it is instead of jumping back.
            let stretch = trailerShowing && timerPage == activeId && !paused
            timerPage = activeId
            if !stretch {
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) { fill = 0 }
            }
            // The CI trailer screenshot stays on one page so its trailer has time to start.
            guard !paused, !TrailerPreviews.diagnosing, items.count > 1 else { return }
            if !stretch {
                try? await Task.sleep(nanoseconds: 60_000_000)
                guard !Task.isCancelled else { return }
            }
            // A page with a trailer waits a little longer, so the trailer has time to start.
            let hasTrailer = activeItem.map { !trailer($0).isEmpty } == true && TrailerPreviews.enabled && TrailerPreviews.allowed
            let duration = trailerShowing ? trailerInterval : hasTrailer ? trailerWait : interval
            withAnimation(.linear(duration: duration)) { fill = 1 }
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let index = items.firstIndex { $0.id == activeId } ?? 0
            withAnimation(.easeInOut(duration: 0.7)) { current = items[(index + 1) % items.count].id }
        }
    }

    /// How long a page with a trailer waits for it to start before moving on.
    private let trailerWait: Double = 15

    private var activeItem: MetaPreview? { items.first { $0.id == activeId } }

    /// The page's trailers to try in turn: the looked-up list, else its catalog's one.
    private func trailer(_ item: MetaPreview) -> [String] { trailers[item.id] ?? item.trailerId.map { [$0] } ?? [] }

    /// Looks up every trailer for a page (TMDB lists carry none; a catalog's one may refuse to
    /// play outside YouTube), so the preview has others to fall back on.
    private func findTrailer(_ item: MetaPreview) async {
        guard trailers[item.id] == nil, TrailerPreviews.enabled, TrailerPreviews.allowed else { return }
        let found = await MetaResolver.trailers(for: MetaRef(item), first: item.trailerId)
        guard !Task.isCancelled, !found.isEmpty else { return }
        trailers[item.id] = found
    }

    /// The next (1) or previous (-1) page, dissolving in.
    private func step(_ by: Int) {
        guard !items.isEmpty, let index = items.firstIndex(where: { $0.id == activeId }) else { return }
        let next = items[(index + by + items.count) % items.count].id
        withAnimation(.easeInOut(duration: 0.55)) { current = next }
        cycle += 1
        Haptics.select()
    }

    /// The status bar's height: the carousel draws under it.
    private static var topInset: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 47
    }

    private var indicator: some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                let on = item.id == activeId
                Capsule()
                    .fill(.white.opacity(0.3))
                    .frame(width: on ? 26 : 6, height: 6)
                    .overlay(alignment: .leading) {
                        if on {
                            Capsule().fill(.white).frame(width: max(6, 26 * fill))
                        }
                    }
                    .clipShape(Capsule())
            }
        }
        .animation(.spring(duration: 0.35), value: activeId)
        // VoiceOver: swipe up or down on this to change the featured title.
        .accessibilityElement()
        .accessibilityLabel("Featured")
        .accessibilityValue("Page \((items.firstIndex { $0.id == activeId } ?? 0) + 1) of \(items.count)")
        .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
    }
}

/// Portrait iPhone: a tall poster-like card. Landscape / iPad: nearly the whole screen.
private struct HeroSize: ViewModifier {
    let wide: Bool
    let landscape: Bool

    func body(content: Content) -> some View {
        // Portrait iPhone: a little over four fifths of the screen, like the TV app's.
        content.containerRelativeFrame(.vertical) { height, _ in
            wide ? (landscape ? height * 0.94 : height * 0.74) : height * HeroCard.portraitShare
        }
    }
}

struct HeroCard: View {
    /// How large hero art is decoded: an iPad's hero is far bigger than a phone's.
    static let pixels = Device.isPad ? 2400 : 1800
    /// Its share of the screen's height on a portrait iPhone. A title's page uses the same.
    static let portraitShare: CGFloat = 0.86
    let item: MetaPreview
    var wide = false
    var active = true
    var sideInset: CGFloat = 0
    /// Trailers to preview, tried in turn (looked up by the carousel).
    var trailers: [String] = []
    /// Rested on and visible: its trailer may play.
    var previewing = false
    /// Trailer sound off (the carousel's speaker button).
    var muted = true
    /// Points Home is pulled down past its top; the artwork scales up from the bottom to fill it.
    var stretch: CGFloat = 0
    var onTrailer: (Bool) -> Void = { _ in }
    let onOpen: () -> Void
    /// Set once the card's picture is decided (TMDB's text-free art, or the backdrop), so it
    /// appears once instead of being swapped a moment later.
    @State private var ready = false
    /// The picture picked when TMDB's art wasn't decided in time.
    @State private var chosen: String?
    /// Drives the slow push-in; set as the page appears (each page is drawn fresh when shown).
    @State private var pushedIn = false
    @EnvironmentObject private var favorites: FavoritesStore
    @Environment(\.verticalSizeClass) private var verticalSize
    /// Landscape iPhone: little height, so a smaller logo and shorter synopsis.
    private var short: Bool { verticalSize == .compact }

    var body: some View {
        ZStack(alignment: wide ? .bottomLeading : .bottom) {
            // Artwork, trailer and their shading move as one picture: on pull-down it scales up
            // from the bottom edge (a transform, so the trailer never re-lays out mid-gesture).
            ZStack {
                // A slow push-in on the page you're looking at.
                Color.clear
                    .overlay {
                        RemoteImage(url: MetaResolver.decidedHeroArt(MetaRef(item), portrait: !wide)
                                        ?? (ready ? chosen : nil),
                                    maxPixel: HeroCard.pixels, placeholderSymbol: "")
                            .scaleEffect(active && pushedIn && !UIAccessibility.isReduceMotionEnabled ? 1.07 : 1,
                                         anchor: wide ? .center : .top)
                            .animation(active && pushedIn ? .linear(duration: 14) : .easeOut(duration: 0.4),
                                       value: active && pushedIn)
                    }
                    .overlay {
                        TrailerBackdrop(youtubeIds: trailers.isEmpty ? item.trailerId.map { [$0] } ?? [] : trailers,
                                        active: previewing, muted: muted, onShowing: onTrailer)
                    }
                    .clipped()

                if wide {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.45), location: 0),
                        .init(color: .clear, location: 0.18),
                        .init(color: .clear, location: 0.5),
                        .init(color: .black.opacity(0.65), location: 0.82),
                        .init(color: .black, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                } else {
                    // Portrait: the logo sits over the lower half, where some backdrops have their
                    // own title printed; a deeper shade there keeps the logo the only lettering read.
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.4), location: 0),
                        .init(color: .clear, location: 0.14),
                        .init(color: .clear, location: 0.42),
                        .init(color: .black.opacity(0.6), location: 0.6),
                        .init(color: .black.opacity(0.88), location: 0.78),
                        .init(color: .black, location: 0.95),
                    ], startPoint: .top, endPoint: .bottom)
                    // Darkest right behind the logo, fading out to the sides.
                    RadialGradient(colors: [.black.opacity(0.6), .clear], center: UnitPoint(x: 0.5, y: 0.72),
                                   startRadius: 0, endRadius: 230)
                }
                if wide {
                    LinearGradient(colors: [.black.opacity(0.8), .black.opacity(0.35), .clear],
                                   startPoint: .leading, endPoint: UnitPoint(x: 0.7, y: 0.5))
                }
            }
            .visualEffect { [stretch] content, proxy in
                content.scaleEffect((proxy.size.height + stretch) / max(proxy.size.height, 1), anchor: .bottom)
            }

            content
                .padding(.horizontal, wide ? sideInset + 40 : 0)
                .padding(.bottom, short ? 40 : wide ? 48 : 36)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onAppear { pushedIn = true }
        .task(id: "\(item.id)/\(wide)") {
            let picked = await MetaResolver.heroArt(for: MetaRef(item), portrait: !wide,
                                                    fallbacks: ArtworkURL.heroFallbacks(id: item.id, background: item.background,
                                                                                        poster: item.poster, portrait: !wide),
                                                    maxPixel: HeroCard.pixels)
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.3)) { chosen = picked; ready = true } }
        }
    }

    /// The logo's height: smaller in landscape iPhone's short screen, larger on iPad's big one.
    private var logoHeight: CGFloat { short ? 68 : wide ? (Device.isPad ? 132 : 92) : 100 }

    private var content: some View {
        VStack(alignment: wide ? .leading : .center, spacing: 12) {
            TitleArt(logo: item.logo, name: item.name, maxHeight: logoHeight)
                .frame(maxWidth: wide ? (Device.isPad ? 440 : 320) : .infinity, maxHeight: logoHeight,
                       alignment: wide ? .leading : .center)
                .padding(.horizontal, wide ? 0 : 48)
            let facts = HomeText.facts(item, genres: 2)
            if !facts.isEmpty {
                Text(facts)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            if let description = item.description, !description.isEmpty {
                Text(description)
                    .font(wide ? .subheadline : .footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(wide && !short ? 3 : 2)
                    .multilineTextAlignment(wide ? .leading : .center)
                    .frame(maxWidth: wide ? (Device.isPad ? 540 : 440) : .infinity, alignment: wide ? .leading : .center)
                    .padding(.horizontal, wide ? 0 : 36)
            }
            HStack(spacing: 12) {
                Button(action: onOpen) {
                    Label("Watch Now", systemImage: "play.fill")
                        .font(Device.isPad ? .headline : .subheadline.weight(.semibold))
                        .padding(.horizontal, Device.isPad ? 32 : 26)
                        .frame(height: Device.isPad ? 52 : 44)
                        .background(.white, in: Capsule())
                        .foregroundStyle(.black)
                }
                let inList = favorites.contains(item.id)
                Button {
                    Haptics.mark(!inList)
                    withAnimation(.snappy) { favorites.toggle(MetaRef(item)) }
                } label: {
                    Image(systemName: inList ? "checkmark" : "plus")
                        .font(.headline)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: Device.isPad ? 52 : 44, height: Device.isPad ? 52 : 44)
                        .glass(Circle(), interactive: true)
                }
                .accessibilityLabel(inList ? "Remove from My List" : "Add to My List")
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.95))
            .foregroundStyle(.white)
            .padding(.horizontal, wide ? 0 : 32)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
    }
}

/// Grey shapes while the very first Home loads (later launches show the saved one instantly).
private struct HomeSkeleton: View {
    @State private var pulse = false
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.horizontalSizeClass) private var horizontalSize

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Rectangle()
                .fill(Color.white.opacity(0.06))
                // The hero's own height, so nothing jumps when it arrives.
                .modifier(HeroSize(wide: verticalSize == .compact || horizontalSize == .regular,
                                   landscape: verticalSize == .compact))
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08))
                        .frame(width: 160, height: 18)
                    HStack(spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06))
                                .frame(width: Device.size(124), height: Device.size(186))
                        }
                    }
                }
                .padding(.horizontal, Device.margin)
            }
        }
        .opacity(pulse ? 0.55 : 1)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
        .onAppear { pulse = true }
        .ignoresSafeArea(edges: .top)
    }
}

// MARK: - Genres

struct GenreBrowser: View {
    private struct Genre: Identifiable {
        let name: String
        let symbol: String
        let colors: [Color]
        /// Set for the tiles that aren't one of Cinemeta's genres.
        var source: CatalogSource? = nil
        var id: String { name }

        var route: CatalogRoute {
            source.map { CatalogRoute(title: name, type: "", catalogId: "", source: $0) }
                ?? CatalogRoute(title: name, type: "movie", catalogId: "top", genre: name, allowsTypeSwitch: true)
        }
    }

    /// Bollywood and the South first where Indian titles lead, else at the end.
    private var tiles: [Genre] {
        guard TMDB.isConfigured else { return genres }
        let indian = [
            Genre(name: "Bollywood", symbol: "film.stack.fill", colors: [Color(red: 0.8, green: 0.15, blue: 0.35), Color(red: 0.98, green: 0.6, blue: 0.15)],
                  source: HomeFeed.bollywood),
            Genre(name: "South Indian", symbol: "film.fill", colors: [Color(red: 0.05, green: 0.4, blue: 0.4), Color(red: 0.9, green: 0.65, blue: 0.2)],
                  source: HomeFeed.southIndian),
        ]
        return HomeCinema.indianFirst ? indian + genres : genres + indian
    }

    private let genres: [Genre] = [
        Genre(name: "Action", symbol: "flame.fill", colors: [Color(red: 0.85, green: 0.2, blue: 0.15), Color(red: 0.95, green: 0.55, blue: 0.1)]),
        Genre(name: "Comedy", symbol: "face.smiling.inverse", colors: [Color(red: 0.95, green: 0.7, blue: 0.1), Color(red: 0.95, green: 0.45, blue: 0.2)]),
        Genre(name: "Drama", symbol: "theatermasks.fill", colors: [Color(red: 0.45, green: 0.2, blue: 0.7), Color(red: 0.75, green: 0.3, blue: 0.6)]),
        Genre(name: "Sci-Fi", symbol: "sparkles", colors: [Color(red: 0.1, green: 0.35, blue: 0.85), Color(red: 0.2, green: 0.8, blue: 0.9)]),
        Genre(name: "Thriller", symbol: "eye.fill", colors: [Color(red: 0.15, green: 0.3, blue: 0.35), Color(red: 0.2, green: 0.55, blue: 0.5)]),
        Genre(name: "Crime", symbol: "magnifyingglass", colors: [Color(red: 0.25, green: 0.27, blue: 0.35), Color(red: 0.5, green: 0.5, blue: 0.6)]),
        Genre(name: "Horror", symbol: "moon.fill", colors: [Color(red: 0.35, green: 0.02, blue: 0.05), Color(red: 0.6, green: 0.1, blue: 0.15)]),
        Genre(name: "Romance", symbol: "heart.fill", colors: [Color(red: 0.9, green: 0.3, blue: 0.5), Color(red: 0.95, green: 0.55, blue: 0.6)]),
        Genre(name: "Animation", symbol: "wand.and.stars", colors: [Color(red: 0.1, green: 0.65, blue: 0.5), Color(red: 0.4, green: 0.85, blue: 0.4)]),
        Genre(name: "Adventure", symbol: "map.fill", colors: [Color(red: 0.6, green: 0.45, blue: 0.2), Color(red: 0.85, green: 0.7, blue: 0.35)]),
        Genre(name: "Fantasy", symbol: "crown.fill", colors: [Color(red: 0.4, green: 0.25, blue: 0.75), Color(red: 0.85, green: 0.6, blue: 0.95)]),
        Genre(name: "Mystery", symbol: "questionmark.circle.fill", colors: [Color(red: 0.2, green: 0.2, blue: 0.45), Color(red: 0.35, green: 0.4, blue: 0.7)]),
        Genre(name: "Family", symbol: "figure.2.and.child.holdinghands", colors: [Color(red: 0.2, green: 0.6, blue: 0.9), Color(red: 0.5, green: 0.85, blue: 0.95)]),
        Genre(name: "Documentary", symbol: "globe.americas.fill", colors: [Color(red: 0.15, green: 0.45, blue: 0.25), Color(red: 0.4, green: 0.7, blue: 0.4)]),
        Genre(name: "History", symbol: "building.columns.fill", colors: [Color(red: 0.5, green: 0.35, blue: 0.25), Color(red: 0.75, green: 0.6, blue: 0.45)]),
        Genre(name: "War", symbol: "shield.fill", colors: [Color(red: 0.3, green: 0.35, blue: 0.2), Color(red: 0.5, green: 0.55, blue: 0.35)]),
        Genre(name: "Sport", symbol: "sportscourt.fill", colors: [Color(red: 0.1, green: 0.5, blue: 0.3), Color(red: 0.2, green: 0.75, blue: 0.55)]),
        Genre(name: "Western", symbol: "sun.max.fill", colors: [Color(red: 0.7, green: 0.35, blue: 0.1), Color(red: 0.9, green: 0.65, blue: 0.3)]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Browse by Genre")
                .font(Device.sectionFont).accessibilityAddTraits(.isHeader)
                .foregroundStyle(.white)
                .padding(.horizontal, Device.margin)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(tiles) { genre in
                        NavigationLink(value: genre.route) {
                            tile(genre)
                        }
                        .buttonStyle(CardButtonStyle())
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, Device.margin)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }

    private func tile(_ genre: Genre) -> some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: genre.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: genre.symbol)
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white.opacity(0.22))
                .rotationEffect(.degrees(-12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 6)
                .padding(.trailing, 4)
            Text(genre.name)
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .padding(12)
        }
        .frame(width: Device.size(150), height: Device.size(86))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Full catalog page

/// "See All" and genre pages: a poster grid that keeps loading as you scroll.
struct CatalogGridScreen: View {
    let route: CatalogRoute
    @EnvironmentObject private var addons: AddonStore
    @State private var type: String
    /// Cinemeta's "top" (popular now) or "imdbRating" (best rated) list for the same genre.
    @State private var catalog: String
    @State private var items: [MetaPreview] = []
    @State private var loading = false
    @State private var exhausted = false
    /// How far into a non-Cinemeta source we are (TMDB pages are 20 long whatever was kept).
    @State private var offset = 0
    /// Counts list resets, so a page asked for before a reset is never added after it.
    @State private var generation = 0
    /// Empty answers in a row for the next page.
    @State private var emptyPages = 0
    /// The list the grid holds, and the one a page is being fetched for.
    @State private var loadedKey: LoadKey?
    @State private var loadingKey: LoadKey?

    private let columns = [GridItem(.adaptive(minimum: Device.size(104)), spacing: Device.isPad ? 18 : 12)]

    init(route: CatalogRoute) {
        self.route = route
        _type = State(initialValue: route.type)
        _catalog = State(initialValue: route.catalogId)
    }

    private struct LoadKey: Equatable {
        let type: String
        let catalog: String
    }

    /// Genre pages can sort by popularity or rating; "New" and year lists cannot.
    private var sortable: Bool { route.catalogId == "top" || route.catalogId == "imdbRating" }

    /// A streaming service's page: its movies or series, popular or newest.
    private var platformPage: Bool { route.catalogId == "popular" && route.source != nil }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if route.allowsTypeSwitch {
                    Picker("Type", selection: $type) {
                        Text("Movies").tag("movie")
                        Text("Series").tag("series")
                    }
                    .pickerStyle(.segmented)
                }
                if sortable {
                    Picker("Sort", selection: $catalog) {
                        Text("Popular").tag("top")
                        Text("Top Rated").tag("imdbRating")
                    }
                    .pickerStyle(.segmented)
                } else if platformPage {
                    Picker("Sort", selection: $catalog) {
                        Text("Popular").tag("popular")
                        Text("New").tag("new")
                    }
                    .pickerStyle(.segmented)
                }
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(items) { item in
                        NavigationLink(value: MetaRef(item)) {
                            PosterCard(title: item.name, subtitle: item.releaseInfo, poster: item.poster, id: item.id, type: item.type, width: Device.size(104))
                        }
                        .buttonStyle(CardButtonStyle())
                        .onAppear {
                            // A few rows ahead, so scrolling doesn't run into the end. After an
                            // empty answer only the last card asks again.
                            let near = emptyPages == 0 ? items.suffix(12).contains { $0.id == item.id } : item.id == items.last?.id
                            if near { Task { await loadMore() } }
                        }
                    }
                }
                if loading {
                    ProgressView().padding(.vertical, 20)
                } else if items.isEmpty && exhausted {
                    // An empty answer and no answer look the same from here, so there is a way out.
                    ContentUnavailableView {
                        Label("Nothing to show", systemImage: "film.stack")
                    } description: {
                        Text("If you're offline, check your connection and try again.")
                    } actions: {
                        Button("Try Again") {
                            Haptics.button()
                            exhausted = false
                            Task { await loadMore() }
                        }
                        .buttonStyle(PrimaryButtonStyle())
                    }
                    .padding(.top, 60)
                }
            }
            .padding(.horizontal, Device.margin)
            .padding(.bottom, 30)
        }
        .background(Color.black)
        .scrollIndicators(.hidden)
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.large)
        .sensoryFeedback(Haptics.selectFeedback, trigger: LoadKey(type: type, catalog: catalog))
        .task(id: LoadKey(type: type, catalog: catalog)) {
            // Back from a title: the grid stays as it was (pages loaded, place in it).
            let key = LoadKey(type: type, catalog: catalog)
            guard key != loadedKey || items.isEmpty else { return }
            loadedKey = key
            generation += 1
            emptyPages = 0
            // A page still on its way for the old list no longer blocks this one.
            loadingKey = nil
            items = []
            exhausted = false
            offset = 0
            await loadMore()
        }
    }

    private func loadMore() async {
        let key = LoadKey(type: type, catalog: catalog)
        guard loadingKey != key, !exhausted else { return }
        let run = generation
        loadingKey = key
        loading = true
        defer {
            // A page for a list switched away from (or reset since) doesn't end the new list's loading.
            if loadingKey == key, run == generation {
                loadingKey = nil
                loading = false
            }
        }
        let wanted = type
        let list = catalog
        // A TMDB list or an addon catalog pages through its own source; Cinemeta's as before.
        let page: [MetaPreview]
        var step = 0
        if let routed = route.source {
            // A platform page switches between its movies and its series.
            var source = routed
            if route.allowsTypeSwitch, case let .tmdbDiscover(_, query) = routed {
                let kind = wanted == "series" ? "tv" : "movie"
                var query = query
                if list == "new" { query.merge(StreamingPlatform.newest(kind)) { _, new in new } }
                source = .tmdbDiscover(kind: kind, query: query)
            }
            page = await source.load(after: offset, addons: addons.addons)
            step = source.needsTMDB ? 20 : page.count
        } else {
            page = await Cinemeta.catalog(type: wanted, id: list, genre: route.genre, skip: items.count)
        }
        // Cut short, or for a list switched away from or reset: not this grid's page.
        guard !Task.isCancelled, wanted == type, list == catalog, run == generation else { return }
        if page.isEmpty {
            // "No more" and "no answer" look the same. Once the grid has titles, the same page is
            // asked for once more (when its last card comes back on screen) before giving up.
            emptyPages += 1
            if items.isEmpty || emptyPages >= 2 { exhausted = true }
            return
        }
        emptyPages = 0
        offset += step
        var known = Set(items.map(\.id))
        let fresh = page.filter { $0.poster != nil && known.insert($0.id).inserted }
        if fresh.isEmpty { exhausted = true }
        items.append(contentsOf: fresh)
    }
}
