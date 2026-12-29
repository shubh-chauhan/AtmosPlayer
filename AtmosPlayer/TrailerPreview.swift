import SwiftUI
import UIKit
import WebKit

// MARK: - Trailer previews
//
// Like the TV app: after you rest on a big card for a moment, its trailer fades in over the
// artwork, muted, cropped to fill the card. Trailers are YouTube videos (Cinemeta lists their
// ids), played through YouTube's own embedded player. The video only fades in once it is
// actually playing, so a slow or blocked trailer just leaves the artwork as it was.
//
// A trailer that has played is parked (paused, kept loaded) when its card scrolls away, the
// page changes or you open the title, so coming back resumes it where it was instead of
// loading it again.

enum TrailerPreviews {
    static let key = "previews.trailers"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    /// Off in Low Power Mode and Low Data Mode, and in the CI screenshots (except the one that tests them).
    @MainActor static var allowed: Bool {
        // Honours Settings > Accessibility > Motion > Auto-Play Video Previews.
        !ProcessInfo.processInfo.isLowPowerModeEnabled && UIAccessibility.isVideoAutoplayEnabled
            && !Connection.shared.lowData
            && (PreviewMode.screen == nil || diagnosing)
    }

    /// The CI screenshot that checks a trailer really plays: shows the player's state on the card.
    static var diagnosing: Bool { PreviewMode.screen == "home-trailer" }

    /// YouTube wants an embed inside an app to identify itself as https://<bundle id>; a page
    /// without a recognised origin gets "Video player configuration error" (152/153) instead of
    /// the video.
    static let origin: String = "https://" + (Bundle.main.bundleIdentifier ?? "com.atmosplayer.app").lowercased()
}

extension EnvironmentValues {
    /// False while another tab is selected. TabView keeps hidden tabs alive and doesn't reliably
    /// call onDisappear, so without this a preview kept playing behind the other tab.
    @Entry var tabShown = true
}

/// Starts and stops the video of one card. It acts on the web view itself, at once: a covered
/// screen's tasks are cancelled and its views aren't updated, and a request to YouTube's script
/// may not run once the app is in the background, so either left the trailer playing.
@MainActor
fileprivate final class TrailerRemote {
    weak var web: WKWebView? { didSet { apply() } }
    private(set) var running = false

    init() { TrailerPool.shared.remotes.add(self) }

    func run(_ on: Bool) {
        running = on
        apply()
    }

    func apply() {
        guard let web else { return }
        let play = running && UIApplication.shared.applicationState != .background
        // Asked to play only once playback is allowed again: asked sooner, the video refused and
        // the trailer never came back.
        // Asked both ways, so the sound ends with the tap.
        if !play { web.evaluateJavaScript("window.player && player.pauseVideo && player.pauseVideo()") }
        web.setAllMediaPlaybackSuspended(!play) { [weak self, weak web] in
            guard play, let self, let web, self.running, self.web === web else { return }
            web.evaluateJavaScript("window.player && player.playVideo && player.playVideo()")
        }
    }
}

/// Players for trailers that have already started, paused and kept loaded, newest last.
@MainActor
final class TrailerPool {
    static let shared = TrailerPool()

    /// One in-memory store for every trailer, so YouTube's player scripts download once per
    /// session; nothing is written to disk.
    let dataStore = WKWebsiteDataStore.nonPersistent()

    fileprivate struct Parked {
        let id: String
        let web: WKWebView
        let handler: ScriptHandler
    }

    private var parked: [Parked] = []
    fileprivate let remotes = NSHashTable<TrailerRemote>.weakObjects()
    /// Trailers YouTube kept refusing (an error, not a slow start), and when. Skipped for a while
    /// only: it also refuses ones it plays a minute later.
    private var refusals: [String: Date] = [:]
    func refuse(_ id: String) { refusals[id] = Date() }
    func isRefused(_ id: String) -> Bool { refusals[id].map { Date().timeIntervalSince($0) < 300 } ?? false }
    /// Each paused player holds a few MB of video; three covers swiping back a page or two
    /// and the title you just opened.
    private let limit = 3

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { TrailerPool.shared.clear() }
        }
        // Nothing plays while the app is away, whatever the cards on screen got to hear about it.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { TrailerPool.shared.remotes.allObjects.forEach { $0.apply() } }
            }
        }
    }

    func has(_ id: String?) -> Bool { parked.contains { $0.id == id } }

    fileprivate func take(_ id: String) -> Parked? {
        guard let index = parked.firstIndex(where: { $0.id == id }) else { return nil }
        return parked.remove(at: index)
    }

    fileprivate func park(_ item: Parked) {
        item.web.evaluateJavaScript("window.setMuted && setMuted(true); window.player && player.pauseVideo && player.pauseVideo()")
        item.web.setAllMediaPlaybackSuspended(true, completionHandler: {})
        item.handler.target = nil
        item.web.removeFromSuperview()
        if let older = take(item.id) { Self.destroy(older.web) }
        parked.append(item)
        while parked.count > limit { Self.destroy(parked.removeFirst().web) }
    }

    func clear() {
        parked.forEach { Self.destroy($0.web) }
        parked.removeAll()
    }

    fileprivate static func destroy(_ web: WKWebView) {
        web.setAllMediaPlaybackSuspended(true, completionHandler: {})
        web.evaluateJavaScript("window.player && player.stopVideo && player.stopVideo()")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "yt")
        web.stopLoading()
        web.loadHTMLString("", baseURL: nil)
        web.removeFromSuperview()
    }
}

/// The trailer layer for a big card. Put it right above the artwork, below the gradients.
struct TrailerBackdrop: View {
    /// Trailers tried in turn: one that won't play (embedding refused, removed, stuck) hands over
    /// to the next.
    let youtubeIds: [String]
    /// The card is the one being looked at (front page, nothing covering it).
    let active: Bool
    var muted = true
    /// How long to rest on the card before the trailer starts loading. The player loads hidden
    /// and only fades in once the video is actually moving, so this can be short.
    var delay: Double = 0.8
    /// Reports when the trailer is visible (so the card can stop its own motion or timer).
    var onShowing: (Bool) -> Void = { _ in }

    @AppStorage(TrailerPreviews.key) private var enabled = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabShown) private var tabShown
    @State private var remote = TrailerRemote()
    @State private var armed = false
    /// The page is on its way out (or covered): the back button was tapped, a page pushed, the
    /// tab changed. SwiftUI only says so once the animation is over.
    @State private var leaving = false
    @State private var showing = false
    /// The video is moving (reported by the player).
    @State private var playing = false
    /// Which trailer that is.
    @State private var playingId: String?
    /// This trailer was parked and is being resumed: no wait, and a quicker fade.
    @State private var warm = false
    @State private var status = "waiting"
    /// Trailers given up on by this card.
    @State private var skipped = Set<String>()

    private var candidates: [String] {
        youtubeIds.filter { !skipped.contains($0) && !TrailerPool.shared.isRefused($0) }
    }
    /// The one this card settled on: a longer list arriving later doesn't swap the video mid-play.
    @State private var picked: String?
    private var youtubeId: String? {
        if let picked, candidates.contains(picked) { return picked }
        return candidates.first
    }

    /// Gives up on this trailer for the next one. A refused one isn't tried for a few minutes; a slow one
    /// is only left if there is another to try.
    private func tryNext(after failed: String, refused: Bool) {
        if refused { TrailerPool.shared.refuse(failed) }
        guard refused || candidates.count > 1 else { return }
        skipped.insert(failed)
    }

    private var wanted: Bool {
        youtubeId != nil && active && !leaving && tabShown && enabled && scenePhase == .active && TrailerPreviews.allowed
    }

    private struct Key: Equatable {
        let id: String?
        let wanted: Bool
        /// Trailers left to try: when more are found, the stuck timer starts again and sees them.
        let count: Int
    }

    var body: some View {
        GeometryReader { geo in
            if armed, let youtubeId {
                // Fill the card the way artwork does (crop, never letterbox), slightly
                // oversized so a widescreen trailer's black bars fall outside the card.
                let size = Self.fill(geo.size, scale: 1.3)
                YouTubeLoop(videoId: youtubeId, muted: muted, remote: remote, onStatus: { status = $0 },
                            onFailed: { tryNext(after: youtubeId, refused: true) }) { isPlaying in
                    playing = isPlaying
                    playingId = isPlaying ? youtubeId : nil
                    // A beat after it starts, so the first frames are past (none needed on a resume).
                    Task { @MainActor in
                        if isPlaying { try? await Task.sleep(nanoseconds: warm ? 80_000_000 : 450_000_000) }
                        // Out of date by now (stopped, on its way out, or another trailer's turn):
                        // showing it anyway left an empty player on the card.
                        guard armed, playing == isPlaying,
                              !isPlaying || (remote.running && playingId == youtubeId) else { return }
                        withAnimation(.easeInOut(duration: isPlaying ? (warm ? 0.35 : 0.7) : 0.45)) { showing = isPlaying }
                    }
                }
                .id(youtubeId)
                .frame(width: size.width, height: size.height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .opacity(showing ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .clipped()
        .overlay(alignment: .center) {
            if TrailerPreviews.diagnosing {
                Text("trailer \(youtubeId ?? "none") · active \(active ? "yes" : "no") · \(armed ? status : "not armed")")
                    .font(.caption.monospaced()).padding(6)
                    .background(.black.opacity(0.7)).foregroundStyle(.yellow)
            }
        }
        .background {
            PageWatcher { shown in
                // At once, while the page is still sliding away.
                if !shown { remote.run(false) }
                Task { @MainActor in
                    leaving = !shown
                    // A swipe back that was let go of: carries on where it was.
                    if shown, wanted, armed { remote.run(true) }
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: showing) { _, value in onShowing(value) }
        // Stopped at once, before any fade. The task below starts it again when it is wanted; it
        // also runs each time the card comes back on screen.
        .onChange(of: wanted) { _, value in if !value { remote.run(false) } }
        .onDisappear {
            remote.run(false)
            // A card that is gone never sees its own change, so its owner is told here. Otherwise
            // Home kept the speaker button and the long wait for a trailer that wasn't there.
            showing = false
            onShowing(false)
        }
        .task(id: Key(id: youtubeId, wanted: wanted, count: candidates.count)) {
            guard wanted else {
                // Fade the video out first, then hand the player to the pool.
                if showing {
                    withAnimation(.easeInOut(duration: 0.45)) { showing = false }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    // Wanted again during the fade: the next run brings it back.
                    guard !Task.isCancelled else { return }
                }
                armed = false
                playing = false
                return
            }
            remote.run(true)
            // Came back during the fade-out: the player never left, so just show it again.
            if armed && playing && playingId == youtubeId {
                withAnimation(.easeInOut(duration: 0.35)) { showing = true }
                return
            }
            // Settled when it starts loading, not while the list is still coming in.
            warm = TrailerPool.shared.has(youtubeId)
            if !warm, !armed {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
            }
            picked = youtubeId
            armed = true
            // Still not moving after a while (YouTube stuck on a check or a spinner): next one.
            // Long enough for the page to have asked again after a refusal.
            guard let tried = youtubeId else { return }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, !playing else { return }
            tryNext(after: tried, refused: false)
        }
    }

    /// The size of a 16:9 video that covers `box`.
    static func fill(_ box: CGSize, scale: CGFloat) -> CGSize {
        guard box.width > 0, box.height > 0 else { return .zero }
        let ratio: CGFloat = 16 / 9
        let size = box.width / box.height > ratio
            ? CGSize(width: box.width, height: box.width / ratio)
            : CGSize(width: box.height * ratio, height: box.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

/// Tells when the page it is on starts to leave the screen and when it starts to come back, which
/// UIKit knows as the animation begins.
private struct PageWatcher: UIViewControllerRepresentable {
    let onChange: (Bool) -> Void

    final class Controller: UIViewController {
        var onChange: ((Bool) -> Void)?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            onChange?(true)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            onChange?(false)
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.onChange = onChange
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.onChange = onChange }
}

/// Holds the web view and keeps it the size of the SwiftUI frame (a parked player is moved
/// between hosts).
private final class TrailerHost: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.forEach { $0.frame = bounds }
    }
}

/// The content controller holds its handler strongly; this breaks the cycle, and lets a parked
/// player report to whichever card picks it up next.
fileprivate final class ScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler?) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// YouTube's embedded player, looping one video with no controls.
private struct YouTubeLoop: UIViewRepresentable {
    let videoId: String
    let muted: Bool
    let remote: TrailerRemote
    var onStatus: (String) -> Void = { _ in }
    var onFailed: () -> Void = {}
    let onPlaying: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlaying: onPlaying, onStatus: onStatus, onFailed: onFailed) }

    func makeUIView(context: Context) -> UIView {
        let host = TrailerHost()
        host.backgroundColor = .clear
        host.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        coordinator.videoId = videoId
        coordinator.muted = muted
        coordinator.remote = remote

        if let warm = TrailerPool.shared.take(videoId) {
            warm.handler.target = coordinator
            coordinator.web = warm.web
            coordinator.handler = warm.handler
            coordinator.started = true
            host.addSubview(warm.web)
            onStatus("resumed")
            warm.web.evaluateJavaScript("window.setMuted && setMuted(\(muted))")
            remote.web = warm.web
            return host
        }

        let handler = ScriptHandler(coordinator)
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.allowsAirPlayForMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = TrailerPool.shared.dataStore
        config.userContentController.add(handler, name: "yt")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.videoOnly, injectionTime: .atDocumentStart, forMainFrameOnly: false))

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.isUserInteractionEnabled = false
        // YouTube's phone player draws its play/pause/skip buttons over the video whatever the
        // embed asks for; the desktop player honours controls=0 and shows only the picture.
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        web.loadHTMLString(Self.page(videoId, muted: muted), baseURL: URL(string: TrailerPreviews.origin + "/"))
        coordinator.web = web
        coordinator.handler = handler
        host.addSubview(web)
        remote.web = web
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {
        context.coordinator.onPlaying = onPlaying
        context.coordinator.onStatus = onStatus
        context.coordinator.onFailed = onFailed
        if context.coordinator.muted != muted {
            context.coordinator.muted = muted
            context.coordinator.web?.evaluateJavaScript("window.setMuted && setMuted(\(muted))")
        }
    }

    static func dismantleUIView(_ host: UIView, coordinator: Coordinator) {
        guard let web = coordinator.web else { return }
        coordinator.web = nil
        // The next trailer may already have taken this card's place.
        if coordinator.remote?.web === web { coordinator.remote?.web = nil }
        // Only a trailer that actually played is worth keeping; a failed one is thrown away.
        if coordinator.started, let handler = coordinator.handler {
            TrailerPool.shared.park(.init(id: coordinator.videoId, web: web, handler: handler))
        } else {
            TrailerPool.destroy(web)
        }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var onPlaying: (Bool) -> Void
        var onStatus: (String) -> Void
        var onFailed: () -> Void
        var muted = true
        var videoId = ""
        var started = false
        private var stall: Task<Void, Never>?
        var web: WKWebView?
        fileprivate var handler: ScriptHandler?
        fileprivate var remote: TrailerRemote?

        init(onPlaying: @escaping (Bool) -> Void, onStatus: @escaping (String) -> Void,
             onFailed: @escaping () -> Void) {
            self.onPlaying = onPlaying
            self.onStatus = onStatus
            self.onFailed = onFailed
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            // Strings are status notes for the diagnostics. YouTube states: 1 playing; -2 is our
            // error signal. Buffering and the loop's restart (ended, unstarted) keep the video up,
            // so it never blinks.
            if let note = message.body as? String { onStatus(note); return }
            guard let state = message.body as? Int else { return }
            onStatus("state \(state)")
            stall?.cancel()
            if state == 1 {
                started = true
                onPlaying(true)
            } else if state == -2 {
                started = false
                onPlaying(false)
                onFailed()
            } else if started {
                // A moment's buffering keeps the picture. Stuck for longer, the artwork comes back
                // instead of a frozen frame, and the video returns when it moves again.
                stall = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard !Task.isCancelled, let self, self.web != nil else { return }
                    self.onPlaying(false)
                    self.remote?.apply()
                }
            }
        }
    }

    /// Runs inside YouTube's player frame: hides every element that is not the video or one of
    /// its containers, so no play/pause/skip buttons, title, logo or spinner is ever drawn.
    private static let videoOnly = """
    if (/(^|\\.)youtube(-nocookie)?\\.com$/.test(location.hostname)) {
      var s = document.createElement('style');
      s.textContent = '*:not(:has(video)):not(video){visibility:hidden!important}video{visibility:visible!important}';
      (document.head || document.documentElement).appendChild(s);
      // A preview is not the iPhone's Now Playing: a video playing with sound (or not muted at
      // the element) lit up the Dynamic Island. Muted previews stay muted at the <video>
      // itself, and the page's media session is kept empty.
      window.__atmosMuted = true;
      var quiet = function () {
        try {
          if (!navigator.mediaSession) return;
          navigator.mediaSession.metadata = null;
          ['play','pause','stop','seekbackward','seekforward','seekto','previoustrack','nexttrack'].forEach(function (a) {
            try { navigator.mediaSession.setActionHandler(a, null); } catch (e) {}
          });
        } catch (e) {}
      };
      var hush = function (v) {
        v.disableRemotePlayback = true;
        if (window.__atmosMuted && !v.muted) v.muted = true;
        quiet();
      };
      ['play','playing','volumechange','loadedmetadata'].forEach(function (name) {
        document.addEventListener(name, function (e) { if (e.target && e.target.tagName === 'VIDEO') hush(e.target); }, true);
      });
      window.addEventListener('message', function (e) {
        if (!e.data || typeof e.data.atmosMuted !== 'boolean') return;
        window.__atmosMuted = e.data.atmosMuted;
        document.querySelectorAll('video').forEach(function (v) { v.muted = e.data.atmosMuted; hush(v); });
      });
    }
    """

    private static func page(_ id: String, muted: Bool) -> String {
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>html,body{margin:0;height:100%;background:transparent;overflow:hidden}
        #p{position:absolute;top:0;left:0;width:100%;height:100%;pointer-events:none}</style>
        </head><body><div id="p"></div>
        <script>
        var player,refusals=0;
        function post(s){try{window.webkit.messageHandlers.yt.postMessage(s)}catch(e){}}
        function tell(m){var f=document.querySelector('iframe');if(f&&f.contentWindow){f.contentWindow.postMessage({atmosMuted:m},'*')}}
        function setMuted(m){tell(m);if(!player||!player.mute)return;if(m){player.mute()}else{setTimeout(function(){player.unMute();player.setVolume(100)},80)}}
        // Back to the start just before the end: YouTube's own loop goes black while it reloads.
        setInterval(function(){try{var d=player.getDuration();if(d>20&&player.getCurrentTime()>d-1.5)player.seekTo(4,true)}catch(e){}},500);
        window.onerror=function(m){post('js '+m)};
        function onYouTubeIframeAPIReady(){post('api');
          player=new YT.Player('p',{videoId:'\(safe)',width:'100%',height:'100%',
            playerVars:{autoplay:1,mute:1,controls:0,playsinline:1,loop:1,playlist:'\(safe)',rel:0,
              iv_load_policy:3,disablekb:1,fs:0,cc_load_policy:0,start:4,origin:'\(TrailerPreviews.origin)',
              widget_referrer:'\(TrailerPreviews.origin)'},
            events:{
              onReady:function(e){post('ready');e.target.mute();tell(true);\(muted ? "" : "setMuted(false);")e.target.playVideo()},
              onStateChange:function(e){post(e.data)},
              // YouTube often refuses a trailer it plays when asked again a moment later. Not
              // for a wrong (2) or removed (100) one.
              onError:function(e){post('error '+e.data);
                if(e.data!==2&&e.data!==100&&refusals++<4){setTimeout(function(){player.loadVideoById('\(safe)',4)},700)}else{post(-2)}}
            }});
        }
        </script>
        <script src="https://www.youtube.com/iframe_api"></script>
        </body></html>
        """
    }
}
