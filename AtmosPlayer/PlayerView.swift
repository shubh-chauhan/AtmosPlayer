import SwiftUI
import UIKit
import MediaPlayer
import AVFoundation
import EngineBundle

/// Full-screen player in the style of the Apple TV app: glass buttons, a bare centre
/// transport, the title and a thin timeline at the bottom.
struct PlayerView: View {
    /// Not observed here: the screen follows `status`, which changes only when something the
    /// layout depends on changes. Child views observe the engine for their own parts.
    let engine: AetherEngine
    @StateObject private var status = PlayerStatus()
    @ObservedObject private var connection = Connection.shared
    @EnvironmentObject private var watch: WatchStore
    @EnvironmentObject private var addons: AddonStore
    @EnvironmentObject private var coordinator: PlayerCoordinator
    /// Set while the player fades out, so a second tap can't close twice.
    @State private var closing = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var widthClass
    /// A full-width iPad window: controls are sized up. Not in a narrow Split View window, and
    /// never on an iPhone (a Max in landscape is regular width too).
    private var bigScreen: Bool { Device.isPad && widthClass == .regular }

    /// The item playing now. Starts as the one we were opened with; "Next episode" replaces it.
    @State private var item: PlayItem
    @StateObject private var pip = PiPController()
    @StateObject private var torrent = TorrentStatsMonitor()

    @AppStorage("subtitle.scale") private var subtitleScale = 1.0
    @AppStorage("subtitle.background") private var subtitleBackground = true
    @AppStorage("player.skipSeconds") private var skipSeconds = 10.0
    @AppStorage("player.showRemaining") private var showRemaining = true

    @State private var showControls = true
    @State private var locked = false
    @State private var scrubbing = false
    @State private var hideTask: Task<Void, Never>?
    /// A menu was opened: keep the controls up (hiding them closes the menu mid-tap).
    @State private var menuHeld = false
    // Swipe for brightness / volume, hold for 2x.
    @State private var hud: AdjustmentHUD?
    @State private var swipeKind: SwipeAdjustment?
    @State private var swipeStart = 0.0
    /// The level last set by this swipe, so the end's tick comes on reaching it, not on leaving it.
    @State private var swipeLast = 0.0
    /// How far the finger had already moved when the swipe took hold, so the level doesn't jump.
    @State private var swipeOrigin: CGFloat = 0
    /// These reset themselves when the system cancels a gesture (Control Center, a call), which
    /// never reports an end.
    @GestureState private var swiping = false
    @GestureState private var pinching = false
    /// This finger is part of a pinch: it doesn't change brightness or volume.
    @State private var swipeBlocked = false
    @State private var hudHideTask: Task<Void, Never>?
    @State private var boosting = false
    @State private var rateBeforeBoost: Float = 1
    /// Letting go after a hold isn't a tap.
    @State private var boostEnded = Date.distantPast
    /// Where a skip still on its way is heading, so quick skips add up.
    @State private var skipTarget: Double?
    /// Played again by a tap on the picture: the controls clear off sooner.
    @State private var hideSooner = false
    /// Bumped on each skip, for its button's bounce.
    @State private var backPulse = 0
    @State private var forwardPulse = 0
    @State private var countdownTask: Task<Void, Never>?
    @State private var sidePanel: PlayerSidePanel?
    @State private var fill = false
    @State private var speed: Float = 1
    @State private var audioDelay = 0.0
    @State private var subtitleOffset = 0.0
    /// Where the centre buttons and the bottom controls sit, so subtitles can avoid them.
    @State private var centerRect = CGRect.zero
    @State private var bottomTop: CGFloat = 0
    @State private var seekFlash: SeekFlash?
    @State private var loadError: String?
    @State private var onlineSubtitles: [AddonSubtitle] = []
    @State private var addedSubtitleURLs: [String: Int] = [:]
    /// A remembered online subtitle waiting for the addons' list (see `applyRememberedTracks`).
    @State private var pendingOnlineSubtitle: TrackChoice.Subtitle?
    /// Every subtitle addon has answered for this title.
    @State private var onlineSubtitlesDone = false
    @State private var nextState: NextState = .idle
    /// Sleep timer: minutes until playback pauses, `SleepTimer.endOfEpisode`, or nil for off.
    @State private var sleepChoice: Int?
    @State private var sleepTask: Task<Void, Never>?
    /// The sleep timer ran out while a stream was opening: it is paused as soon as it has.
    @State private var sleepWhenLoaded = false
    /// Quiet attempts to carry on after a failure (the same link again, then a new link for the
    /// same release). Back to 0 after a minute of good playback.
    @State private var recoveries = 0
    @State private var recovering = false
    @State private var recoveryTask: Task<Void, Never>?
    /// Whether the load in progress was asked to stay paused, for the next try when it fails.
    @State private var loadPaused = false
    /// The last place seen in the item playing. The engine's clock goes to 0 while it reopens a
    /// film, and stays there when that fails.
    @State private var lastPlace = LastPlace()
    /// Whether it was playing or paused before a failure, to come back the same way.
    @State private var wasPlaying = true
    @State private var startPaused = false
    /// The item the engine has opened. Until then its clock and length are the last title's.
    @State private var loadedItemId: UUID?
    /// The episode whose Up Next countdown was cancelled: it does not start again at the end.
    @State private var autoplayCancelledFor: UUID?
    /// Where the next load starts instead of the saved place: a retry, or a replay after the end.
    @State private var startAt: Double?
    /// Pictures for the timeline while scrubbing. Kept here, not in the timeline, which goes
    /// away each time the controls hide.
    @State private var stills = ScrubStillSource()
    /// Whether it was playing when the app left the screen, to come back the same way.
    @State private var playingWhenLeft = false
    /// What a tap on play / pause asked for, shown at once; the engine's own state replaces it
    /// as soon as it arrives (or after a moment, if it never changes).
    @State private var playIntent: Bool?
    @State private var playIntentReset: Task<Void, Never>?
    /// Bumped on every play / pause, for the button's little bounce.
    @State private var playPulse = 0
    /// The last tap on the left or right side, to tell a double tap (skip) from a single one.
    @State private var lastSideTap: (at: Date, forward: Bool)?
    @State private var pendingSideTap: Task<Void, Never>?

    enum NextState: Equatable {
        case idle
        case countdown(Int)
        case resolving
        case failed

        /// Something is about to play.
        var busy: Bool { self != .idle && self != .failed }
    }

    /// The item this screen was opened with; `coordinator.current` keeps holding it.
    private let openedId: UUID

    init(item: PlayItem, engine: AetherEngine) {
        _item = State(initialValue: item)
        openedId = item.id
        self.engine = engine
    }

    /// This title has been on screen. Later rebuilds (another audio track, audio sync, Dolby
    /// Vision, back from the background) show a spinner, not the loading screen again, and
    /// leave the open panel alone.
    @State private var opened = false

    /// Until the picture (or, for audio-only, playback) is up, the loading screen shows.
    private var starting: Bool { !opened && waitingForPicture }

    private var waitingForPicture: Bool {
        loadError == nil
            && !status.hasFirstFrame
            && status.state != .playing
            && status.state != .paused
            && status.state != .ended
    }

    /// Waiting for the network to come back before trying again.
    private var offline: Bool { recovering && !connection.online && !item.url.isFileURL }

    /// Playback has really begun, so the position means something.
    private var hasStarted: Bool {
        loadError == nil && engine.duration > 0
            && (engine.hasFirstFrameReadyForDisplay || engine.state == .playing || engine.state == .paused
                || engine.state == .ended)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                AetherPlayerSurface(engine: engine)
                    .ignoresSafeArea()

                SubtitleOverlay(engine: engine, clock: engine.clock,
                                offset: subtitleOffset, scale: subtitleScale,
                                background: subtitleBackground,
                                lifted: showControls && !locked,
                                centerControls: centerRect, bottomControlsTop: bottomTop)

                // The only way an app may set the volume (for the swipe on the right side).
                HiddenVolumeView()
                    .frame(width: 1, height: 1)
                    .position(x: 0.5, y: 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                gestureLayer(size: geo.size)

                VStack(spacing: 10) {
                    if boosting {
                        SpeedBoostPill().transition(.scale(scale: 0.85).combined(with: .opacity))
                    }
                    if status.soundMissing {
                        Label("This stream's sound can't be played here. Try another stream.", systemImage: "speaker.slash.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glass(Capsule())
                    }
                    // Volume shows only in the system's own indicator, which iOS always draws.
                    if let hud, hud.kind == .brightness {
                        AdjustmentHUDView(hud: hud).transition(.scale(scale: 0.9).combined(with: .opacity))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 22)
                .allowsHitTesting(false)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: boosting)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: hud == nil)

                // One thing in the centre at a time: this, "Reconnecting", or the play button.
                if !starting && !recovering && playIntent == nil {
                    BufferingIndicator(engine: engine)
                }
                if recovering && !starting {
                    ProgressView(offline ? "No internet connection. Waiting…" : "Reconnecting")
                        .controlSize(.large)
                        .tint(.white)
                        .foregroundStyle(.white)
                        .allowsHitTesting(false)
                }
                if !locked { shortcuts }

                if let seekFlash {
                    SeekFlashView(flash: seekFlash)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: seekFlash.forward ? .trailing : .leading)
                        .padding(.horizontal, geo.size.width * 0.12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // The error card has its own buttons; the controls showed through behind it.
                if showControls && !starting && loadError == nil {
                    if locked {
                        lockedOverlay
                            .transition(.opacity)
                    } else {
                        controls
                            .transition(.opacity)
                    }
                }

                upNextCard

                if !locked && !starting && sidePanel == nil {
                    SkipSegmentOverlay(engine: engine, clock: engine.clock, lifted: showControls) {
                        interacted()
                    }
                }

                if let sidePanel, !starting {
                    SidePanelContainer(title: sidePanel.title, onClose: closePanel) {
                        panelContent(sidePanel)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(2)
                }

                if starting {
                    PlayerStartupView(engine: engine, torrent: torrent,
                                      title: item.watch?.name ?? item.displayTitle,
                                      subtitle: item.watch?.episodeLabel,
                                      artwork: item.watch?.background ?? item.poster,
                                      logo: ArtworkURL.logo(forMetaId: item.watch?.metaId),
                                      isTorrent: item.stream?.isTorrent == true,
                                      offline: offline,
                                      onClose: { close() })
                        .transition(.opacity)
                }

                if let loadError {
                    errorBanner(loadError)
                }
            }
            .coordinateSpace(.named(SubtitleOverlay.space))
            .sensoryFeedback(Haptics.lockFeedback, trigger: locked)
            .sensoryFeedback(.error, trigger: loadError) { _, new in new != nil }
            .animation(.easeInOut(duration: 0.35), value: starting)
            .animation(.spring(response: 0.35, dampingFraction: 0.9), value: sidePanel)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .task(id: item.id) {
            PlaybackRemote.shared.attach(engine: engine, title: item.watch?.name ?? item.displayTitle,
                                         subtitle: item.watch?.episodeLabel)
            await load()
            await saveWhilePlaying()
        }
        .onAppear {
            status.attach(engine)
            // Another title replacing this one (widget, Siri, a link) saves this one's place first.
            coordinator.saveCurrent = { recordProgress(push: true) }
            PlayerBrightness.shared.enter()
            // iPad plays in whichever way it is held; iPhone turns to landscape.
            OrientationLock.set(Device.isPad ? .all : .landscape)
            pip.attach(engine)
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            countdownTask?.cancel()
            sleepTask?.cancel()
            torrent.stop()
            let stills = stills
            Task { await stills.reset() }
            if item.securityScoped { item.url.stopAccessingSecurityScopedResource() }
            // Replaced by another title (the widget, Siri or a link while this one was open): the
            // engine, screen and orientation now belong to the new player, so they're left alone.
            guard coordinator.current == nil else { return }
            coordinator.saveCurrent = nil
            recordProgress(push: true)
            PlayerBrightness.shared.leave()
            pip.stop()
            PlaybackRemote.shared.detach()
            engine.stop()
            UIApplication.shared.isIdleTimerDisabled = false
            OrientationLock.set(AppDelegate.defaultMask)
        }
        .onChange(of: scenePhase) { old, phase in
            if old == .active {
                playingWhenLeft = engineMeansToPlay
                PlayerBrightness.shared.resign()
            }
            if phase == .active { PlayerBrightness.shared.resume() }
            // iOS may end the app while it's in the background; save first.
            if phase == .background { recordProgress(push: true) }
            // Back from the background: rebuild the picture iOS made the engine release, paused
            // or playing as it was left, so it shows at once and Play works.
            if phase == .active { Task { await restoreAfterBackground(play: playingWhenLeft) } }
        }
        // The screen stays on while something plays or loads; left paused, it may sleep as usual.
        .onChange(of: keepsAwake, initial: true) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .onReceive(engine.clock.$currentTime) { seconds in
            guard seconds > 0, loadedItemId == item.id else { return }
            lastPlace.item = item.id
            lastPlace.seconds = seconds
        }
        .onChange(of: waitingForPicture) { _, waiting in
            if !waiting, loadError == nil { opened = true }
        }
        .onChange(of: status.state) { _, state in
            if state == .playing { wasPlaying = true } else if state == .paused { wasPlaying = false }
            if state == .paused, scenePhase != .active, !engine.needsForegroundVideoRestore { playingWhenLeft = false }
            if case .error(let message) = state {
                handlePlaybackFailure(message)
                return
            }
            if state == .ended {
                startNextCountdown()
                // Nothing follows: the last frame alone looks frozen, so the controls come up.
                if !nextState.busy, sidePanel == nil {
                    withAnimation(.easeInOut(duration: 0.25)) { showControls = true }
                }
            } else if state == .paused, case .countdown = nextState {
                // Pausing stops the countdown. (Seeking back does too, see `onLeave`; a seek that
                // lands inside the credits doesn't.)
                countdownTask?.cancel()
                nextState = .idle
            }
            if state == .playing {
                scheduleHide(after: hideSooner ? 0.9 : 4)
                hideSooner = false
            }
            if playIntent != nil {
                playIntentReset?.cancel()
                withAnimation(.snappy(duration: 0.22)) { playIntent = nil }
            }
        }
    }

    private final class LastPlace {
        var item: UUID?
        var seconds: Double = 0
    }

    /// Sets where the next load starts: where the film is, or was before the engine let go of it.
    private func keepPlace() {
        let now = loadedItemId == item.id ? engine.clock.currentTime : 0
        if now > 0 { startAt = now } else if startAt == nil, lastPlace.item == item.id { startAt = lastPlace.seconds }
    }

    /// Another episode or stream was chosen: a retry of the old one has nothing left to do.
    private func cancelRecovery() {
        // Something else was chosen to play: it plays.
        sleepWhenLoaded = false
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveries = 0
        recovering = false
    }

    private var keepsAwake: Bool {
        loadError == nil && (status.state == .playing || status.busy || starting || recovering || nextState.busy)
    }

    /// Keyboard (iPad): space plays and pauses, the arrows skip, F fills the screen, Esc closes.
    private var shortcuts: some View {
        Group {
            Button("Play or Pause") { if hasStarted { togglePlayback() } }.keyboardShortcut(.space, modifiers: [])
            Button("Skip Back") { if hasStarted { skip(-skipSeconds, flash: true) } }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("Skip Forward") { if hasStarted { skip(skipSeconds, flash: true) } }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("Fill or Fit") { setFill(!fill) }.keyboardShortcut("f", modifiers: [])
            Button("Close") { if sidePanel != nil { closePanel() } else { close() } }.keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Panels

    private func openPanel(_ which: PlayerSidePanel) {
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
        sidePanel = which
    }

    private func closePanel() {
        sidePanel = nil
        interacted()
    }

    @ViewBuilder
    private func panelContent(_ which: PlayerSidePanel) -> some View {
        switch which {
        case .tracks:
            TrackPickerPanel(engine: engine, onlineSubtitles: onlineSubtitles,
                             addedSubtitleURLs: $addedSubtitleURLs, subtitleOffset: $subtitleOffset,
                             memoryKey: trackKey)
        case .details:
            DebugOverlay(engine: engine, clock: engine.clock, torrent: torrent, item: item)
        case .settings:
            PlayerSettingsPanel(engine: engine, speed: $speed, audioDelay: $audioDelay,
                                subtitleOffset: $subtitleOffset, subtitleScale: $subtitleScale,
                                subtitleBackground: $subtitleBackground, skipSeconds: $skipSeconds,
                                memoryKey: trackKey)
        case .chapters:
            ChapterListPanel(engine: engine, onReplay: { replay(at: $0) }) { closePanel() }
        case .streams:
            if let video = item.watch {
                PlayerStreamsPanel(video: video, current: item.stream) { stream in switchStream(to: stream) }
            }
        }
    }

    // MARK: Gestures

    private func gestureLayer(size: CGSize) -> some View {
        let width = size.width
        return Color.clear
            .contentShape(Rectangle())
            // One recogniser for every tap, so a tap in the middle acts at once instead of
            // waiting to see whether a second tap follows; double taps are told apart by hand.
            .gesture(
                SpatialTapGesture(count: 1).onEnded { value in
                    tapped(at: value.location, width: width, size: size)
                }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($pinching) { _, state, _ in state = true }
                    .onEnded { value in
                        guard !locked else { return }
                        let wanted = value.magnification > 1
                        // A soft click as the picture snaps to fill or fit, only when it changes.
                        if wanted != fill { Haptics.grab() }
                        setFill(wanted)
                    }
            )
            // Swipe up / down: brightness on the left half, volume on the right.
            .simultaneousGesture(
                DragGesture(minimumDistance: 14)
                    .updating($swiping) { _, state, _ in state = true }
                    .onChanged { value in swipeChanged(value, size: size) }
                    .onEnded { _ in swipeEnded() }
            )
            // Hold anywhere: 2x until you let go.
            .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 14) {
                startBoost()
            } onPressingChanged: { pressing in
                if !pressing { endBoost() }
            }
            .onChange(of: pinching) { _, isPinching in
                guard isPinching, swiping else { return }
                swipeBlocked = true
                swipeEnded()
            }
            .onChange(of: swiping) { _, isSwiping in
                // Began as part of a pinch: the finger left over afterwards is no swipe.
                if isSwiping, pinching { swipeBlocked = true }
                guard !isSwiping else { return }
                swipeBlocked = false
                swipeEnded()
            }
            .accessibilityElement()
            .accessibilityLabel("Video")
            .accessibilityHint("Shows or hides the controls")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggleControls() }
            .accessibilityAction(.magicTap) { togglePlayback() }
    }

    private func swipeChanged(_ value: DragGesture.Value, size: CGSize) {
        guard !locked, !boosting, !pinching, !swipeBlocked, sidePanel == nil else { return }
        if swipeKind == nil {
            // Only a mostly vertical swipe away from the very top / bottom edges counts.
            let dx = abs(value.translation.width), dy = abs(value.translation.height)
            guard dy > dx * 1.4,
                  value.startLocation.y > 40, value.startLocation.y < size.height - 40 else { return }
            let kind: SwipeAdjustment = value.startLocation.x < size.width / 2 ? .brightness : .volume
            swipeKind = kind
            swipeOrigin = value.translation.height
            swipeStart = kind == .brightness ? DeviceLevels.shared.brightness : DeviceLevels.shared.volume
            swipeLast = swipeStart
            hudHideTask?.cancel()
        }
        guard let kind = swipeKind else { return }
        // A swipe across 60 % of the screen's height goes from 0 to full.
        let level = min(max(swipeStart - (value.translation.height - swipeOrigin) / (size.height * 0.6), 0), 1)
        // A tick as the level reaches empty or full, like the system's own sliders.
        if (level == 0 || level == 1), level != swipeLast { Haptics.edge() }
        swipeLast = level
        switch kind {
        case .brightness:
            DeviceLevels.shared.brightness = level
            PlayerBrightness.shared.swiped(to: level)
        case .volume: DeviceLevels.shared.volume = level
        }
        hud = AdjustmentHUD(kind: kind, value: level)
    }

    private func swipeEnded() {
        guard swipeKind != nil else { return }
        swipeKind = nil
        hideHUDSoon()
    }

    private func hideHUDSoon() {
        hudHideTask?.cancel()
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            hud = nil
        }
    }

    private func startBoost() {
        guard !locked, !boosting, status.state == .playing, sidePanel == nil else { return }
        rateBeforeBoost = speed
        boosting = true
        engine.setRate(2)
        Haptics.play()
    }

    private func endBoost() {
        guard boosting else { return }
        boosting = false
        boostEnded = Date()
        engine.setRate(rateBeforeBoost)
        Haptics.grab()
    }

    /// A tap in the middle of the picture plays or pauses straight away. On the sides, a single
    /// tap shows or hides the controls and a double tap skips (each further quick tap skips again).
    private func tapped(at point: CGPoint, width: CGFloat, size: CGSize) {
        guard !boosting, Date().timeIntervalSince(boostEnded) > 0.25 else { return }
        if locked {
            toggleControls()
            return
        }
        let middle = point.x > size.width * 0.3 && point.x < size.width * 0.7
            && point.y > size.height * 0.25 && point.y < size.height * 0.75
        if middle, sidePanel == nil, hasStarted {
            pendingSideTap?.cancel()
            lastSideTap = nil
            middleTap()
            return
        }
        let forward = point.x > width / 2
        let now = Date()
        // The same wait as the single tap's below, or a tap in between did both.
        if hasStarted, let last = lastSideTap, last.forward == forward, now.timeIntervalSince(last.at) < 0.28 {
            pendingSideTap?.cancel()
            lastSideTap = (now, forward)
            skip(forward ? skipSeconds : -skipSeconds, flash: true)
            return
        }
        lastSideTap = (now, forward)
        pendingSideTap?.cancel()
        pendingSideTap = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            toggleControls()
        }
    }

    /// Pauses or plays from a tap on the picture: the controls come up so the button's change
    /// shows, and after playing again they clear off the picture shortly after.
    private func middleTap() {
        let resuming = !showsPlaying
        menuHeld = false
        if !showControls { withAnimation(.easeOut(duration: 0.18)) { showControls = true } }
        togglePlayback()
        if resuming {
            scheduleHide(after: 0.9)
            // The engine reports playing a moment later, which starts the wait again.
            hideSooner = true
        }
    }

    private func toggleControls() {
        menuHeld = false
        hideSooner = false
        withAnimation(.easeInOut(duration: 0.25)) { showControls.toggle() }
        if showControls {
            Haptics.prepare()
            scheduleHide()
        }
    }

    /// Hide the controls after a few seconds of no interaction while playing.
    private func scheduleHide(after seconds: Double = 4) {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            // VoiceOver can't tap the bare video to bring hidden controls back, so they stay up.
            guard !Task.isCancelled, engine.state == .playing, !scrubbing, sidePanel == nil, !menuHeld,
                  !UIAccessibility.isVoiceOverRunning else { return }
            withAnimation(.easeInOut(duration: 0.35)) { showControls = false }
        }
    }

    /// Keeps the controls up while a menu is open (hiding them would close the menu).
    private func holdControls() {
        menuHeld = true
        hideTask?.cancel()
        // A menu closed without a choice reports nothing: don't hold them for good.
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            menuHeld = false
            scheduleHide()
        }
    }

    private func interacted() {
        // A menu closed without a choice reports nothing; any other touch means it is gone.
        menuHeld = false
        hideSooner = false
        if !showControls { withAnimation { showControls = true } }
        scheduleHide()
    }

    // MARK: Controls

    private var controls: some View {
        ZStack {
            // Soft shading so white controls read on any picture.
            LinearGradient(stops: [
                .init(color: .black.opacity(0.55), location: 0),
                .init(color: .black.opacity(0), location: 0.28),
                .init(color: .black.opacity(0), location: 0.5),
                .init(color: .black.opacity(0.8), location: 1),
            ], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            // The band above leaves the middle clear, where the play and skip buttons sit; this
            // soft dim behind them keeps them readable over a bright picture.
            RadialGradient(colors: [.black.opacity(0.4), .black.opacity(0)], center: .center,
                           startRadius: 0, endRadius: bigScreen ? 380 : 260)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            centerTransport

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomArea
            }
            // iPad: controls sit in from the edges, the way a big screen's do.
            .padding(.horizontal, bigScreen ? 40 : 24)
            .padding(.top, bigScreen ? 20 : 12)
            .padding(.bottom, bigScreen ? 20 : 8)
        }
        .foregroundStyle(.white)
        .tint(.white)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            GlassIconButton(symbol: "xmark", label: "Close") { close() }
            if pip.isPossible {
                GlassIconButton(symbol: pip.isActive ? "pip.exit" : "pip.enter", label: "Picture in Picture") { pip.toggle(); interacted() }
            }
            Spacer()
            AirPlayButton()
                .frame(width: 44, height: 44)
                .glass(Circle(), interactive: true)
            GlassIconButton(symbol: "lock.open.fill", label: "Lock Controls", haptic: false) {
                withAnimation { locked = true }
                scheduleHide()
            }
        }
    }

    private var isBusy: Bool { status.busy }

    /// The play / pause icon: your tap first, then the engine.
    private var showsPlaying: Bool { playIntent ?? engineMeansToPlay }

    /// Playing, or about to again once a seek lands. Counting a seek as paused made a tap during
    /// it play instead of pause.
    private var engineMeansToPlay: Bool {
        status.state == .playing || (status.state == .seeking && wasPlaying)
    }

    private func togglePlayback() {
        // Nothing to play or pause until the stream is back; it returns as it was.
        guard !recovering else { return }
        let play = !showsPlaying
        if play { sleepWhenLoaded = false }
        Haptics.play()
        withAnimation(.snappy(duration: 0.22)) { playIntent = play }
        playPulse += 1
        // A seek reports playing or paused only when it lands.
        if status.state == .seeking { wasPlaying = play }
        if status.state == .ended {
            replay(at: 0)
        } else if engine.needsForegroundVideoRestore {
            Task { await restoreAfterBackground(play: true) }
        } else if play {
            engine.play()
        } else {
            engine.pause()
        }
        // The engine normally answers within a beat; if it doesn't, show what it is doing.
        playIntentReset?.cancel()
        playIntentReset = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.22)) { playIntent = nil }
        }
        interacted()
    }

    private var centerTransport: some View {
        let k = bigScreen ? Device.controlScale : 1
        return HStack(spacing: 70 * k) {
            Button { skip(-skipSeconds, flash: false) } label: {
                Image(systemName: skipSymbol(back: true))
                    .font(.system(size: 34 * k, weight: .regular))
                    .frame(width: 64 * k, height: 64 * k)
                    .contentShape(Circle())
                    .symbolEffect(.bounce.down, options: .speed(1.5), value: backPulse)
            }
            .accessibilityLabel("Skip back \(Int(skipSeconds)) seconds")
            Button(action: togglePlayback) {
                Image(systemName: showsPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 54 * k, weight: .regular))
                    .frame(width: 84 * k, height: 84 * k)
                    .contentShape(Circle())
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp), options: .speed(1.6)))
                    .symbolEffect(.bounce.down, options: .speed(1.5), value: playPulse)
                    // The buffering spinner takes this spot while it shows.
                    .opacity(recovering || (isBusy && playIntent == nil) ? 0 : 1)
                    .animation(.easeInOut(duration: 0.18), value: isBusy)
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.86))
            .accessibilityLabel(showsPlaying ? "Pause" : "Play")
            Button { skip(skipSeconds, flash: false) } label: {
                Image(systemName: skipSymbol(back: false))
                    .font(.system(size: 34 * k, weight: .regular))
                    .frame(width: 64 * k, height: 64 * k)
                    .contentShape(Circle())
                    .symbolEffect(.bounce.down, options: .speed(1.5), value: forwardPulse)
            }
            .accessibilityLabel("Skip forward \(Int(skipSeconds)) seconds")
        }
        .buttonStyle(PressScaleButtonStyle())
        .shadow(color: .black.opacity(0.4), radius: 12)
        // Subtitles keep clear of these buttons while the controls show.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SubtitleOverlay.space)) } action: { centerRect = $0 }
    }

    private var bottomArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    if let episode = item.watch?.episodeLabel {
                        Text(episode)
                            .font(bigScreen ? .headline : .subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text(item.watch?.name ?? item.displayTitle)
                            .font(bigScreen ? .title2.weight(.bold) : .title3.weight(.bold))
                            .lineLimit(1)
                        if let badge = status.formatBadge {
                            Button { Haptics.button(); openPanel(.details) } label: {
                                Text(badge.text)
                                    .font(.caption2.weight(.heavy))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .foregroundStyle(badge.warning ? Color.black : Color.white)
                                    .background(badge.warning ? Color.orange : Color.white.opacity(0.18),
                                                in: RoundedRectangle(cornerRadius: 4))
                                    // Looks the same; the touch area is a full 44 points.
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, -12)
                            .accessibilityLabel("\(badge.text), stream details")
                        }
                    }
                }
                Spacer(minLength: 12)
                HStack(spacing: 10) {
                    speedMenu
                    audioSubtitleMenu
                    if !item.queue.isEmpty {
                        GlassIconButton(symbol: "forward.end.fill", label: "Next Episode") { Task { await playNext() } }
                            .disabled(nextState == .resolving)
                    }
                    moreMenu
                }
            }
            ScrubBar(engine: engine, clock: engine.clock, stills: stills, url: item.url, headers: item.headers,
                     scrubbing: $scrubbing,
                     showRemaining: $showRemaining,
                     onReplay: { replay(at: $0) }) { scheduleHide() }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SubtitleOverlay.space)).minY } action: { bottomTop = $0 }
    }

    // MARK: Menus

    private var speedMenu: some View {
        SpeedMenuButton(speed: speed, options: speedOptions, label: speedLabel,
                        onOpen: holdControls, onPick: { setSpeed($0) })
            .equatable()
    }

    private var audioSubtitleMenu: some View {
        GlassIconButton(symbol: "text.bubble", label: "Audio & Subtitles") { openPanel(.tracks) }
    }

    private var moreMenu: some View {
        MoreMenuButton(fill: fill, hasChapters: status.hasChapters, hasStreams: item.watch != nil, sleep: sleepChoice,
                       onOpen: holdControls) { action in
            menuHeld = false
            switch action {
            case .sleep(let choice):
                Haptics.select()
                setSleepTimer(choice)
                interacted()
            case .fill:
                Haptics.grab()
                setFill(!fill)
                interacted()
            case .chapters: openPanel(.chapters)
            case .tracks: openPanel(.tracks)
            case .settings: openPanel(.settings)
            case .details: openPanel(.details)
            case .streams: openPanel(.streams)
            case .lock:
                withAnimation { locked = true }
                scheduleHide()
            }
        }
        .equatable()
    }

    private var lockedOverlay: some View {
        VStack {
            Spacer()
            Button {
                withAnimation { locked = false }
                scheduleHide()
            } label: {
                Label("Tap to Unlock", systemImage: "lock.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .contentShape(Capsule())
                    .glass(Capsule(), interactive: true)
            }
            .buttonStyle(GlassPressButtonStyle())
            .foregroundStyle(.white)
            .padding(.bottom, 24)
        }
    }

    // MARK: Up next

    @ViewBuilder
    private var upNextCard: some View {
        if !item.queue.isEmpty && !locked && !starting {
            UpNextOverlay(engine: engine, clock: engine.clock, next: item.queue[0], state: nextState,
                          lifted: showControls,
                          onPlay: { Task { await playNext() } },
                          onCancel: {
                              countdownTask?.cancel()
                              nextState = .idle
                              autoplayCancelledFor = item.id
                          },
                          onNearEnd: { startNextCountdown() },
                          onLeave: {
                              if case .countdown = nextState {
                                  countdownTask?.cancel()
                                  nextState = .idle
                              }
                          })
                .id(item.id)
        }
    }

    /// Pauses after the chosen time. "End of episode" just stops the next one from starting.
    private func setSleepTimer(_ choice: Int?) {
        sleepTask?.cancel()
        sleepChoice = choice
        sleepWhenLoaded = false
        if choice == SleepTimer.endOfEpisode, case .countdown = nextState {
            countdownTask?.cancel()
            nextState = .idle
        }
        guard let minutes = choice, minutes > 0 else { return }
        sleepTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            sleepWhenLoaded = recovering || loadedItemId != item.id
            engine.pause()
            countdownTask?.cancel()
            nextState = .idle
            sleepChoice = nil
            withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
        }
    }

    private func startNextCountdown() {
        guard autoplayCancelledFor != item.id else { return }
        // A stand-in clip ("still downloading…") isn't the episode: nothing follows it.
        guard engine.duration >= PlaybackEnd.shortestTitle else { return }
        guard sleepChoice != SleepTimer.endOfEpisode else { return }
        // A lookup that failed earlier is tried again here.
        guard !item.queue.isEmpty, nextState == .idle || nextState == .failed, Prefs.bool(Prefs.autoplayNext, default: true) else { return }
        let seconds = UserDefaults.standard.object(forKey: Prefs.nextCountdown) as? Int ?? 8
        nextState = .countdown(seconds)
        countdownTask?.cancel()
        countdownTask = Task { @MainActor in
            while case .countdown(let left) = nextState, !Task.isCancelled {
                if left <= 0 {
                    // Not cancelled by playNext: its stream lookups run inside this task.
                    countdownTask = nil
                    await playNext()
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                if case .countdown(let current) = nextState, current == left {
                    nextState = .countdown(left - 1)
                }
            }
        }
    }

    private func playNext() async {
        guard !item.queue.isEmpty, nextState != .resolving else { return }
        countdownTask?.cancel()
        let current = item
        nextState = .resolving
        let found = await StreamResolver.next(after: current, addons: addons)
        // Cancelled on the card, by the sleep timer, or by choosing another stream meanwhile.
        guard nextState == .resolving else { return }
        if let next = found {
            // Closed or replaced by another title while the stream was looked up: change nothing.
            // (The same episode under a renewed link is still this one.)
            guard item.watch?.videoId == current.watch?.videoId, coordinator.current?.id == openedId else { return }
            // This episode counts as watched, if it ever played.
            if let ref = current.watch, hasStarted {
                let length = max(engine.duration, 1)
                watch.record(ref, position: length, duration: length, next: next.watch)
            }
            nextState = .idle
            onlineSubtitles = []
            addedSubtitleURLs = [:]
            startAt = nil
            cancelRecovery()
            subtitleOffset = 0
            let stills = stills
            Task { await stills.reset() }
            item = next
        } else {
            nextState = .failed
        }
    }

    // MARK: Loading

    /// A stream that failed carries on by itself where it can: the same link again after a dropped
    /// connection, then a new link for the same release (debrid links expire). Only then an error.
    private func handlePlaybackFailure(_ message: String) {
        // The engine reports a failed open twice (thrown, and as its state).
        guard !recovering, loadError == nil else { return }
        // Keep the place first, in the accounts too, so any retry resumes there.
        recordProgress(push: true)
        let opened = loadedItemId == item.id
        keepPlace()
        let info = engine.errorInfo
        // The link itself is dead, not the connection.
        let refused = info?.kind == .sourceRefused && [401, 403, 404, 410].contains(info?.underlyingCode ?? 0)
        let renew = refused || recoveries > 0
        guard recoveries < 2 else { return giveUp(message, refused: refused) }
        recoveries += 1
        recovering = true
        let failed = item
        let paused = opened ? !wasPlaying : loadPaused
        // A server that asked to slow down gets a pause before it is asked again.
        let wait: UInt64 = info?.kind == .sourceRateLimited ? 8 : 1
        recoveryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            await Connection.shared.waitUntilOnline(atMost: 120)
            let stillHere = { item.id == failed.id && coordinator.current?.id == openedId && !closing }
            guard !Task.isCancelled else { return }
            guard stillHere() else { recovering = false; return }
            guard renew else {
                startPaused = paused
                recovering = false
                return await load()
            }
            let fresh = await QuickPlay.renewed(failed, addons: addons)
            guard !Task.isCancelled else { return }
            recovering = false
            guard stillHere() else { return }
            if let fresh {
                startPaused = paused
                item = fresh
            } else if refused {
                giveUp(message, refused: true)
            } else {
                // No newer link: this one gets a last try.
                startPaused = paused
                await load()
            }
        }
    }

    private func giveUp(_ message: String, refused: Bool) {
        sleepWhenLoaded = false
        // Only a link the server refused is forgotten, so the next Play offers the stream list.
        // After a bad connection the remembered stream is still the right one.
        if refused, item.stream != nil, let title = item.watch?.metaId,
           LastStreamStore.shared.stream(forTitle: title)?.playableURL == item.stream?.playableURL { LastStreamStore.shared.forget(title) }
        loadError = refused ? "This link no longer works." : "This stream stopped.\n\(message)"
    }

    /// Another stream for the same movie or episode, from the same place.
    private func switchStream(to stream: SavedStream) {
        guard let video = item.watch, var next = QuickPlay.item(video: video, queue: item.queue, stream: stream) else { return }
        recordProgress(push: false)
        keepPlace()
        next.startOver = item.startOver
        cancelRecovery()
        countdownTask?.cancel()
        nextState = .idle
        let stills = stills
        Task { await stills.reset() }
        item = next
        closePanel()
    }

    private func load() async {
        opened = false
        loadError = nil
        skipTarget = nil
        // The engine numbers added subtitles afresh on every load (5: a retry left them dead).
        addedSubtitleURLs = [:]
        // The last title's online subtitles must not be picked for this one.
        onlineSubtitles = []
        pendingOnlineSubtitle = nil
        onlineSubtitlesDone = false
        torrent.watch(item.stream)
        // Remembered once it really is the one to play, not while it was only looked up.
        if let stream = item.stream, let title = item.watch?.metaId { LastStreamStore.shared.remember(stream, forTitle: title) }
        let loadingId = item.id
        // Until it opens, the engine's clock is still the last one's.
        loadedItemId = nil
        var options = LoadOptions()
        options.autoplay = !startPaused
        loadPaused = startPaused
        wasPlaying = !startPaused
        startPaused = false
        options.confirmAtmos = true
        // With the load: set afterwards it reopens the film and drops the audio track picked below.
        options.audioDelaySeconds = audioDelay
        options.httpHeaders = item.headers
        // The language picked for this title last time leads, so it starts in it instead of
        // starting in another and reloading.
        options.preferredAudioLanguages = [TrackMemory.choice(for: trackKey)?.audio?.language].compactMap { $0 }
            + AudioPreferences.languages
        options.preferredSubtitleLanguages = SubtitlePreferences.autoLanguages
        // Picture: the engine asks the screen itself what it can show (Dolby Vision, HDR10, HLG).
        options.dolbyVisionHandling = VideoPreferences.dolbyVisionOn(for: trackKey) ? .automatic : .baseLayerOnly
        // Sound: TrueHD Atmos and DTS:X keep their heights (7.1.4, spatialised on AirPods).
        options.objectAudioRendering = AudioPreferences.objectAudioOn ? .render(.l714) : .off
        // Optional: map HDR10 mastered brighter than this screen to its real peak.
        if let peak = VideoPreferences.toneMapPeak {
            options.videoProcessing = VideoProcessingOptions(targetPeakNits: peak)
        }
        let override = startAt
        startAt = nil
        let resume = override ?? (item.startOver ? nil
            : item.watch.flatMap { watch.resumePosition(for: $0.videoId) }.flatMap { $0 > 0 ? $0 : nil })

        var info: [String: Any] = [MPMediaItemPropertyTitle: item.watch?.episodeLabel ?? item.displayTitle]
        if let name = item.watch?.name, item.watch?.episodeLabel != nil {
            info[MPMediaItemPropertyArtist] = name
        }
        engine.setNowPlayingInfo(info)

        // Side loads check they still belong to the item playing before writing.
        Task { await loadOnlineSubtitles(for: loadingId) }
        Task { await loadArtwork(into: info, for: loadingId) }

        do {
            _ = try await engine.load(url: item.url, startPosition: resume, options: options)
            loadedItemId = loadingId
            if speed != 1 { engine.setRate(speed) }
            engine.videoGravity = fill ? .resizeAspectFill : .resizeAspect
            applyRememberedTracks()
            if sleepWhenLoaded {
                sleepWhenLoaded = false
                engine.pause()
            }
        } catch is CancellationError {
            // A newer load replaced this one; not a failure.
        } catch {
            // Keep the place this load was asked to start at, so Try Again resumes there.
            guard item.id == loadingId else { return }
            if startAt == nil { startAt = override }
            handlePlaybackFailure(error.localizedDescription)
        }
    }

    /// After a while in the background the engine releases the video (it must not hold a decoder
    /// across a suspension) and keeps the source, position and tracks; it has to be rebuilt
    /// before it can play again. Without this, Play after an app switch sat on a spinner.
    private func restoreAfterBackground(play: Bool) async {
        guard engine.needsForegroundVideoRestore, loadError == nil, !recovering else { return }
        wasPlaying = play
        do {
            try await engine.reloadAtCurrentPosition { $0.autoplay = play }
        } catch is CancellationError {
            // A newer load or a close took over.
        } catch {
            // Can't be rebuilt in place: open it again where it was.
            wasPlaying = play
            handlePlaybackFailure(error.localizedDescription)
        }
    }

    /// Saves the position every 30 seconds while playing (locally only), so a crash or an
    /// app kill loses little.
    private func saveWhilePlaying() async {
        var good = 0
        while !Task.isCancelled {
            // Cancelled (the next episode took over): `item` is already the new one while the
            // clock is still the old one's, so a save here would mark the new episode watched.
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            guard engine.state == .playing else { good = 0; continue }
            recordProgress(push: false)
            good += 1
            if good >= 2 { recoveries = 0 }
        }
    }

    private func loadOnlineSubtitles(for id: UUID) async {
        guard let ref = item.watch else { return }
        let sources = addons.supporting("subtitles", type: ref.type, id: ref.videoId)
        // All addons at once, each shown as it answers (in your addon order): a slow one no
        // longer holds back the rest.
        await withTaskGroup(of: (Int, [AddonSubtitle]).self) { group in
            for (index, addon) in sources.enumerated() {
                group.addTask { (index, (try? await StremioClient.subtitles(addon, type: ref.type, id: ref.videoId)) ?? []) }
            }
            var found: [Int: [AddonSubtitle]] = [:]
            for await (index, subs) in group {
                guard item.id == id else { return group.cancelAll() }
                guard !subs.isEmpty else { continue }
                found[index] = subs
                onlineSubtitles = found.keys.sorted().flatMap { found[$0] ?? [] }
                restoreOnlineSubtitle(final: false)
            }
        }
        guard item.id == id else { return }
        onlineSubtitlesDone = true
        restoreOnlineSubtitle(final: true)
    }

    /// The movie or show your audio and subtitle picks are remembered for: a show's episodes share them.
    private var trackKey: String { item.watch?.metaId ?? item.url.absoluteString }

    /// Picks the audio track and subtitles you chose last time for this title.
    private func applyRememberedTracks() {
        guard let choice = TrackMemory.choice(for: trackKey) else { return }
        if let audio = choice.audio, let track = TrackMemory.match(audio, in: engine.audioTracks),
           track.id != engine.activeAudioTrackIndex {
            engine.selectAudioTrack(index: track.id)
        }
        switch choice.subtitle {
        case .off?:
            if engine.isSubtitleActive { engine.clearSubtitle() }
        case .embedded(let wanted)?:
            if let track = TrackMemory.match(wanted, in: engine.subtitleTracks),
               !(engine.isSubtitleActive && engine.activeSubtitleTrackIndex == track.id) {
                engine.selectSubtitleTrack(index: track.id)
            }
        case .online?:
            // Online subtitles arrive from the addons on their own time; whichever of the two
            // (they, or the stream opening) comes last puts it on.
            pendingOnlineSubtitle = choice.subtitle
            restoreOnlineSubtitle(final: onlineSubtitlesDone)
        case nil:
            break
        }
    }

    /// `final`: every addon has answered. Before that only the very same link is taken, not a
    /// stand-in in the same language.
    private func restoreOnlineSubtitle(final: Bool) {
        // Another subtitle (or none) was picked while the addons were answering: that stays.
        if pendingOnlineSubtitle != nil, TrackMemory.choice(for: trackKey)?.subtitle != pendingOnlineSubtitle {
            pendingOnlineSubtitle = nil
        }
        guard case .online(let url, let language)? = pendingOnlineSubtitle,
              loadedItemId == item.id, !onlineSubtitles.isEmpty,
              final || onlineSubtitles.contains(where: { $0.url == url }) else { return }
        pendingOnlineSubtitle = nil
        // The same link if the addon still offers it, else the first one in the same language.
        guard let sub = onlineSubtitles.first(where: { $0.url == url })
                ?? onlineSubtitles.first(where: { $0.lang == language }),
              let link = URL(string: sub.url) else { return }
        let track = engine.addExternalSubtitleTrack(
            ExternalSubtitleTrack(url: link, name: "\(sub.languageName) (online)", language: sub.lang))
        addedSubtitleURLs[sub.url] = track.id
        engine.selectSubtitleTrack(index: track.id)
    }

    private func loadArtwork(into info: [String: Any], for id: UUID) async {
        guard let poster = item.watch?.poster ?? item.poster, let url = URL(string: poster),
              let image = await ImagePipeline.shared.image(url, maxPixel: 600),
              item.id == id else { return }
        var updated = info
        updated[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        engine.setNowPlayingInfo(updated)
    }

    private func recordProgress(push: Bool) {
        guard let ref = item.watch, hasStarted, loadedItemId == item.id else { return }
        let next = item.queue.first
        watch.record(ref, position: engine.clock.currentTime, duration: engine.duration, next: next, push: push)
    }

    // MARK: Actions

    /// Leaves the player: sound stops at once, the picture fades back to the app, and the
    /// heavier teardown (saving, stopping the engine) runs as the player goes away.
    private func close() {
        guard !closing else { return }
        closing = true
        hideTask?.cancel()
        countdownTask?.cancel()
        sleepTask?.cancel()
        // Whatever it is doing: a skip still landing or a film just opening would sound otherwise.
        engine.pause()
        // The screen glides back to the phone's brightness as the player fades out.
        PlayerBrightness.shared.leave()
        coordinator.current = nil
    }

    /// The engine can't seek or play once a title has ended: it's opened again at `seconds`.
    private func replay(at seconds: Double) {
        countdownTask?.cancel()
        nextState = .idle
        startAt = max(seconds, 0)
        Task { await load() }
    }

    private func skip(_ delta: Double, flash: Bool) {
        Haptics.skip()
        // The clock only moves once a seek is under way, so skips tapped quickly after each other
        // count from where the last one is going.
        var target = max((skipTarget ?? engine.clock.currentTime) + delta, 0)
        if engine.duration > 0 { target = min(target, max(engine.duration - 1, 0)) }
        if status.state == .ended {
            replay(at: target)
            return
        }
        skipTarget = target
        Task {
            await engine.seek(to: target)
            if skipTarget == target { skipTarget = nil }
            PlaybackRemote.shared.refresh()
        }
        if flash {
            let previous = (seekFlash?.forward == (delta > 0)) ? (seekFlash?.seconds ?? 0) : 0
            let flashValue = SeekFlash(forward: delta > 0, seconds: previous + abs(delta))
            withAnimation(.easeOut(duration: 0.15)) { seekFlash = flashValue }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 700_000_000)
                if seekFlash == flashValue { withAnimation { seekFlash = nil } }
            }
        } else {
            if delta < 0 { backPulse += 1 } else { forwardPulse += 1 }
            interacted()
        }
    }

    private func setFill(_ value: Bool) {
        fill = value
        engine.videoGravity = value ? .resizeAspectFill : .resizeAspect
    }

    private let speedOptions: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    private func setSpeed(_ value: Float) {
        menuHeld = false
        Haptics.select()
        speed = value
        engine.setRate(value)
        interacted()
    }

    private func speedLabel(_ value: Float) -> String {
        value == 1 ? "1×" : String(format: "%g×", value)
    }

    private func skipSymbol(back: Bool) -> String {
        let seconds = Int(skipSeconds)
        let supported = [5, 10, 15, 30, 45, 60, 75, 90]
        let value = supported.contains(seconds) ? seconds : 10
        return back ? "gobackward.\(value)" : "goforward.\(value)"
    }

    private func errorBanner(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.yellow)
            Text(text).font(.footnote).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                if item.watch != nil {
                    Button { Haptics.button(); openPanel(.streams) } label: {
                        Text("Other Streams")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(.white, in: Capsule())
                            .foregroundStyle(.black)
                    }
                }
                Button {
                    Haptics.button()
                    recoveries = 0
                    // Asked to play: a sleep timer that ran out on this error no longer holds it.
                    sleepWhenLoaded = false
                    Task { await load() }
                } label: {
                    Text("Try Again")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .glass(Capsule(), interactive: true)
                }
                .buttonStyle(GlassPressButtonStyle())
                Button {
                    Haptics.button()
                    close()
                } label: {
                    Text("Close")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .glass(Capsule(), interactive: true)
                }
                .buttonStyle(GlassPressButtonStyle())
            }
            .buttonStyle(PressScaleButtonStyle())
        }
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: 420)
        .glass(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(40)
    }
}

struct SeekFlash: Equatable {
    let forward: Bool
    let seconds: Double
    let stamp = UUID()
}

// MARK: - Small building blocks

/// A round glass button with a symbol, the player's standard control.
struct GlassIconButton: View {
    let symbol: String
    /// What VoiceOver says (the symbol's own name is often wrong: an open lock that locks).
    let label: String
    /// Off where the action has its own (locking).
    var haptic = true
    let action: () -> Void

    var body: some View {
        Button {
            if haptic { Haptics.button() }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glass(Circle(), interactive: true)
        }
        .buttonStyle(GlassPressButtonStyle())
        .foregroundStyle(.white)
        .accessibilityLabel(label)
    }
}

struct SeekFlashView: View {
    let flash: SeekFlash

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: flash.forward ? "forward.fill" : "backward.fill")
                .font(.title2)
            Text("\(Int(flash.seconds)) s").font(.subheadline.weight(.semibold).monospacedDigit())
        }
        .foregroundStyle(.white)
        .frame(width: 100, height: 100)
        .glass(Circle())
    }
}

/// Spinner while loading, seeking, rebuffering or reconnecting.
struct BufferingIndicator: View {
    @ObservedObject var engine: AetherEngine

    private var label: String? {
        switch engine.playbackPhase {
        case .loading: return ""
        case .rebuffering: return "Buffering"
        case .seeking: return ""
        case .stalled(let reconnecting): return reconnecting ? "Reconnecting" : "Waiting for network"
        default: return nil
        }
    }

    var body: some View {
        if let label {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
                // Hung below the spinner, so the spinner stays dead centre whether a word shows or not.
                .overlay(alignment: .top) {
                    if !label.isEmpty {
                        Text(label).font(.footnote.weight(.medium)).foregroundStyle(.white.opacity(0.85))
                            .fixedSize()
                            .offset(y: 46)
                    }
                }
                .shadow(color: .black.opacity(0.5), radius: 8)
                .allowsHitTesting(false)
        }
    }
}

/// "Skip Intro" / "Skip Recap": shown while playback is inside a chapter the file names as an
/// intro, opening or recap, and jumps to that chapter's end. Files without named chapters
/// simply never show it. Watches the clock itself so the player does not redraw on each tick.
struct SkipSegmentOverlay: View {
    @ObservedObject var engine: AetherEngine
    @ObservedObject var clock: PlaybackClock
    let lifted: Bool
    let onSkip: () -> Void

    private struct Segment: Equatable {
        let label: String
        let end: Double
    }

    private static func label(for name: String) -> String? {
        let name = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["recap", "previously"].contains(where: { name.contains($0) }) { return "Skip Recap" }
        if ["intro", "opening", "main title", "title sequence", "theme song"].contains(where: { name.contains($0) })
            || ["op", "titles"].contains(name) {
            return "Skip Intro"
        }
        return nil
    }

    private var segment: Segment? {
        let chapters = engine.mediaChapters
        let duration = engine.duration
        let now = clock.currentTime
        guard duration > 300, chapters.count > 1 else { return nil }
        for (index, chapter) in chapters.enumerated() where index + 1 < chapters.count {
            let end = chapters[index + 1].startSeconds
            guard now >= chapter.startSeconds, now < end - 2 else { continue }
            // An intro sits in the first part of the episode and is short.
            guard chapter.startSeconds < duration * 0.4, end - chapter.startSeconds <= 300,
                  let label = Self.label(for: chapter.name) else { return nil }
            return Segment(label: label, end: end)
        }
        return nil
    }

    var body: some View {
        let current = segment
        VStack {
            Spacer()
            HStack {
                Spacer()
                if let current {
                    Button {
                        Task { await engine.seek(to: engine.lastSeekable(current.end)) }
                        Haptics.skip()
                        onSkip()
                    } label: {
                        Label(current.label, systemImage: "forward.end.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .contentShape(Capsule())
                            .glass(Capsule(), interactive: true)
                    }
                    .buttonStyle(GlassPressButtonStyle())
                    .foregroundStyle(.white)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
        }
        .padding(.trailing, 24)
        // iPad's bottom controls are taller.
        .padding(.bottom, lifted ? (Device.isPad ? 170 : 138) : 36)
        .animation(.easeInOut(duration: 0.25), value: current)
        .animation(.easeInOut(duration: 0.2), value: lifted)
    }
}

/// Shows the up-next card once the credits start (a "Credits" chapter, or the last stretch of
/// the episode), and while the countdown runs. Watches the clock itself so the rest of the
/// player does not redraw on every tick.
struct UpNextOverlay: View {
    @ObservedObject var engine: AetherEngine
    @ObservedObject var clock: PlaybackClock
    let next: VideoRef
    let state: PlayerView.NextState
    let lifted: Bool
    let onPlay: () -> Void
    let onCancel: () -> Void
    let onNearEnd: () -> Void
    let onLeave: () -> Void

    @State private var dismissed = false

    /// Where the end credits begin; `known` when the file says so.
    private var credits: (start: Double, known: Bool)? {
        let duration = engine.duration
        guard duration > PlaybackEnd.shortestTitle else { return nil }
        let chapters = engine.mediaChapters
        if let index = CreditsChapter.index(in: chapters.map(\.name)), chapters[index].startSeconds > duration * 0.6 {
            // A scene after the credits: the card shows, but nothing counts down over the scene.
            return (chapters[index].startSeconds, !chapters[(index + 1)...].contains { CreditsChapter.isScene($0.name) })
        }
        // No chapter: about the last 3 % (45 s to 2 min), where credits usually roll. Only a
        // guess, so the card shows without a countdown: the ending is never cut off.
        return (duration - min(max(duration * 0.03, 45), 120), false)
    }

    private var nearEnd: Bool {
        guard let credits else { return false }
        return clock.currentTime >= credits.start && clock.currentTime < engine.duration
    }

    var body: some View {
        let near = nearEnd
        Group {
            if (near && !dismissed) || state != .idle {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        UpNextCard(next: next, state: state, onPlay: onPlay, onCancel: onCancel,
                                   onClose: {
                                       dismissed = true
                                       onCancel()
                                   })
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, lifted ? (Device.isPad ? 162 : 130) : 30)
                .animation(.easeInOut(duration: 0.25), value: lifted)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: near && !dismissed)
        .onChange(of: near) { _, now in
            if now {
                if !dismissed, credits?.known == true { onNearEnd() }
            } else {
                dismissed = false
                onLeave()
            }
        }
    }
}

struct UpNextCard: View {
    let next: VideoRef
    let state: PlayerView.NextState
    let onPlay: () -> Void
    let onCancel: () -> Void
    var onClose: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteImage(url: next.background ?? next.poster, maxPixel: 720)
                .frame(width: 128, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 6) {
                Text("UP NEXT").font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.6))
                Text(next.episodeLabel ?? next.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                // Opposite choices on a timer: far enough apart that a miss doesn't pick the other.
                HStack(spacing: 12) {
                    Button {
                        Haptics.play()
                        onPlay()
                    } label: {
                        Group {
                            switch state {
                            case .countdown(let left): Text("Play in \(left)")
                            case .resolving: HStack(spacing: 6) { ProgressView().tint(.black); Text("Finding stream") }
                            case .failed: Text("No stream found · Retry")
                            case .idle: Text("Play Now")
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.white, in: Capsule())
                        .foregroundStyle(.black)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(state == .resolving)
                    if case .countdown = state {
                        Button {
                            Haptics.button()
                            onCancel()
                        } label: {
                            Text("Cancel")
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .glass(Capsule(), interactive: true)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(GlassPressButtonStyle())
                    }
                }
                .buttonStyle(PressScaleButtonStyle(scale: 0.94))
                .font(.footnote.weight(.semibold))
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .padding(.trailing, onClose == nil ? 0 : 26)
        .frame(maxWidth: 420)
        .overlay(alignment: .topTrailing) {
            if let onClose {
                Button {
                    Haptics.button()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityLabel("Hide Up Next")
            }
        }
        .glass(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - Timeline with thumbnails

struct ScrubBar: View {
    @ObservedObject var engine: AetherEngine
    @ObservedObject var clock: PlaybackClock
    let stills: ScrubStillSource
    /// The stream playing and its request headers, so its pictures come from the right file.
    let url: URL
    let headers: [String: String]
    @Binding var scrubbing: Bool
    @Binding var showRemaining: Bool
    /// Scrubbing after the end: the title is opened again at that time (the engine can't seek there).
    var onReplay: ((Double) -> Void)? = nil
    let onInteraction: () -> Void

    @State private var dragTime: Double?
    /// The picture in the preview: the one for the finger's spot, or the closest one fetched so far.
    @State private var thumbnail: CGImage?
    /// The exact frame for where the finger rested, sharper than the spot's quick picture.
    @State private var exact: ExactStill?

    struct ExactStill {
        let seconds: Double
        let image: CGImage
    }
    /// Fetches pictures one at a time while scrubbing (see `runStills`).
    @State private var stillWorker: Task<Void, Never>?
    /// True only while a finger is down; resets itself if the system cancels the drag.
    @GestureState private var dragging = false

    private var duration: Double { max(engine.duration, 0.1) }
    private var shownTime: Double { dragTime ?? clock.currentTime }

    private static let previewWidth: CGFloat = 208
    private static let previewHeight: CGFloat = 117

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let width = geo.size.width
                let fraction = min(max(shownTime / duration, 0), 1)
                let buffered = min(max(clock.bufferedPosition / duration, 0), 1)
                let barHeight: CGFloat = scrubbing ? 12 : 6

                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white.opacity(0.35)).frame(width: width * buffered)
                    Capsule().fill(.white).frame(width: max(width * fraction, barHeight))
                }
                .frame(height: barHeight)
                .clipShape(Capsule())
                .frame(height: 30)
                // Looks the same; the touch area is a full 44 points.
                .contentShape(Rectangle().inset(by: -7))
                .accessibilityElement()
                .accessibilityLabel("Position")
                .accessibilityValue("\(formatTime(shownTime)) of \(formatTime(engine.duration))")
                .accessibilityAdjustableAction { direction in
                    let step: Double = direction == .increment ? 10 : -10
                    let target = engine.lastSeekable(max(clock.currentTime + step, 0))
                    if engine.state == .ended, let onReplay {
                        onReplay(target)
                    } else {
                        Task { await engine.seek(to: target) }
                    }
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: scrubbing)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragging) { _, state, _ in state = true }
                        .onChanged { value in
                            guard engine.duration > 0 else { return }
                            let f = min(max(value.location.x / width, 0), 1)
                            // Grabbing the bar, and reaching its start or end, can be felt.
                            if !scrubbing {
                                Haptics.grab()
                            } else if (f == 0 || f == 1), let previous = dragTime, previous != f * duration {
                                Haptics.edge()
                            }
                            dragTime = f * duration
                            if !scrubbing { scrubbing = true }
                            startStills()
                        }
                        .onEnded { _ in
                            if let target = dragTime, engine.state == .ended, let onReplay {
                                onReplay(engine.lastSeekable(target))
                                dragTime = nil
                            } else if let target = dragTime {
                                Task {
                                    await engine.seek(to: engine.lastSeekable(target))
                                    // A newer drag may have started meanwhile; leave its time alone.
                                    if dragTime == target, !dragging { dragTime = nil }
                                }
                            }
                            endScrub()
                        }
                )
                .onChange(of: dragging) { _, isDown in
                    // Drag cancelled by the system (Control Center, a call): no onEnded comes.
                    if !isDown, scrubbing {
                        endScrub()
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            if !dragging, !scrubbing { dragTime = nil }
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if scrubbing, let dragTime {
                        let half = Self.previewWidth / 2
                        preview(time: dragTime)
                            .offset(x: min(max(width * fraction - half, 0), max(width - Self.previewWidth, 0)), y: -44)
                            .allowsHitTesting(false)
                            // Rises out of the bar as the scrub starts, sinks back as it ends.
                            .transition(.opacity.combined(with: .scale(scale: 0.88, anchor: .bottom)))
                    }
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.82), value: scrubbing)
            }
            .frame(height: 30)

            HStack {
                Text(formatTime(shownTime))
                Spacer()
                Button {
                    Haptics.select()
                    showRemaining.toggle()
                } label: {
                    Text(showRemaining ? "-\(formatTime(max(duration - shownTime, 0)))" : formatTime(engine.duration))
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -14)
                .accessibilityLabel(showRemaining ? "Time left" : "Duration")
                .accessibilityValue(showRemaining ? formatTime(max(duration - shownTime, 0)) : formatTime(engine.duration))
            }
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.8))
        }
        .onDisappear {
            stillWorker?.cancel()
            stillWorker = nil
            if scrubbing { scrubbing = false }
        }
    }

    private func endScrub() {
        scrubbing = false
        stillWorker?.cancel()
        stillWorker = nil
        thumbnail = nil
        exact = nil
        let engine = engine
        Task { await engine.releaseScrubPreviewDecoders() }
        onInteraction()
    }

    /// One fixed-size frame for the whole scrub: the picture letterboxed inside it, a spinner only
    /// until the very first picture arrives. It never resizes or disappears while the finger moves.
    private func preview(time: Double) -> some View {
        VStack(spacing: 6) {
            ZStack {
                Color.black
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        // Each new picture dissolves over the last instead of snapping.
                        .id(ObjectIdentifier(thumbnail))
                        .transition(.opacity)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .animation(.easeOut(duration: 0.16), value: thumbnail.map { ObjectIdentifier($0) })
            .frame(width: Self.previewWidth, height: Self.previewHeight)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.6), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 10)
            VStack(spacing: 1) {
                Text(formatTime(time))
                    .font(.caption.monospacedDigit().weight(.bold))
                if let chapter = chapterName(at: time) {
                    Text(chapter)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .glass(Capsule())
            .frame(maxWidth: Self.previewWidth)
        }
        .frame(width: Self.previewWidth)
    }

    /// The chapter a time falls in, when the file names its chapters ("Chapter 3" says nothing).
    private func chapterName(at time: Double) -> String? {
        guard let chapter = engine.mediaChapters.last(where: { $0.startSeconds <= time }) else { return nil }
        let name = chapter.name.trimmingCharacters(in: .whitespaces)
        let generic = name.isEmpty || name.allSatisfy(\.isNumber)
            || name.range(of: "^(chapter|chapitre|kapitel|capitulo|capítulo)\\s*\\d+$", options: [.regularExpression, .caseInsensitive]) != nil
        return generic ? nil : name
    }

    private func startStills() {
        guard stillWorker == nil else { return }
        stillWorker = Task { @MainActor in await runStills() }
    }

    /// While the finger is down: show the closest picture already fetched at once, fetch the one
    /// for the finger's spot, and while the finger rests, fill in the spots around it. One fetch
    /// runs at a time and is never abandoned for a newer position (abandoning them is why no
    /// picture ever arrived before); when it lands, the newest position is next.
    private func runStills() async {
        let stills = stills, engine = engine, url = url, headers = headers
        var failures = 0
        var lastTarget = -1.0
        var restingSince = Date()
        var exactTried = -1.0
        while !Task.isCancelled {
            guard let target = dragTime, engine.duration > 0 else {
                try? await Task.sleep(nanoseconds: 40_000_000)
                continue
            }
            if abs(target - lastTarget) > 0.05 {
                lastTarget = target
                restingSince = Date()
            }
            let length = engine.duration
            let cell = ScrubStillSource.cell(target, duration: length)
            // The exact frame while the finger is still on it, else the spot's quick picture.
            let shown: CGImage?
            if let exact, abs(exact.seconds - target) < 0.75 {
                shown = exact.image
            } else {
                shown = stills.picture(at: cell) ?? stills.nearest(to: cell, reach: 3)
            }
            if let shown, shown !== thumbnail { thumbnail = shown }

            // 1. The finger's spot. 2. Resting a moment: its exact frame. 3. Fill in around it.
            if stills.wants(cell) {
                // falls through to the fetch below
            } else if Date().timeIntervalSince(restingSince) > 0.22, abs(exactTried - target) > 0.05 {
                exactTried = target
                if let image = await stills.exactFrame(engine, url: url, headers: headers, at: target) {
                    guard !Task.isCancelled else { return }
                    exact = ExactStill(seconds: target, image: image)
                    if let now = dragTime, abs(now - target) < 0.75 { thumbnail = image }
                }
                continue
            }
            let next = stills.wants(cell) ? cell : stills.neighbourToFill(around: cell)
            guard let next else {
                try? await Task.sleep(nanoseconds: 40_000_000)
                continue
            }
            let at = next == cell ? target : ScrubStillSource.centre(of: next, duration: length)
            let image = await stills.fetch(engine, url: url, headers: headers, cell: next, at: at)
            guard !Task.isCancelled else { return }
            if image == nil {
                failures += 1
                // A source that won't give pictures: stop asking it so often.
                if failures >= 3 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            } else {
                failures = 0
            }
        }
    }
}

/// Where scrub pictures come from, and the ones already fetched for the item playing. The timeline
/// is cut into `cells` spots that each keep one picture, so moving back over a stretch shows its
/// pictures at once, and a second scrub starts with what the first one found.
///
/// A picture comes from the engine when that part of the video is already downloaded (instant, no
/// network), else from a frame reader with its own connection to the stream. Sources that refuse
/// a second connection only show the time.
@MainActor
final class ScrubStillSource {
    static let cells = 100

    private var extractor: FrameExtractor?
    private var itemURL: URL?
    private var pictures: [Int: CGImage] = [:]
    /// Spots that just failed, not asked again for a few seconds.
    private var failedAt: [Int: Date] = [:]

    /// The spot a time falls in (the end of the timeline is the last spot).
    nonisolated static func cell(_ seconds: Double, duration: Double) -> Int {
        guard duration > 0, seconds.isFinite else { return 0 }
        return min(max(Int(seconds / duration * Double(cells)), 0), cells - 1)
    }

    /// The middle of a spot, where a filled-in picture is taken.
    nonisolated static func centre(of cell: Int, duration: Double) -> Double {
        (Double(cell) + 0.5) / Double(cells) * duration
    }

    func picture(at cell: Int) -> CGImage? { pictures[cell] }

    /// The closest picture already fetched, at most `reach` spots away.
    func nearest(to cell: Int, reach: Int) -> CGImage? {
        for distance in 1...max(reach, 1) {
            if let found = pictures[cell - distance] ?? pictures[cell + distance] { return found }
        }
        return nil
    }

    /// Whether a spot still needs its picture.
    func wants(_ cell: Int) -> Bool {
        guard cell >= 0, cell < Self.cells, pictures[cell] == nil else { return false }
        if let failed = failedAt[cell], Date().timeIntervalSince(failed) < 5 { return false }
        return true
    }

    /// The nearest spot around `cell` (up to twelve each way) still without a picture.
    func neighbourToFill(around cell: Int) -> Int? {
        for distance in 1...12 {
            for candidate in [cell + distance, cell - distance] where wants(candidate) { return candidate }
        }
        return nil
    }

    /// Fetches the picture at `seconds` for `cell` and keeps it.
    func fetch(_ engine: AetherEngine, url: URL, headers: [String: String], cell: Int, at seconds: Double) async -> CGImage? {
        if itemURL != url { await reset(); itemURL = url }
        var image: CGImage?
        if engine.supportsCacheBackedStills {
            image = await engine.scrubThumbnail(atSeconds: seconds, maxWidth: 320)
        }
        if image == nil, !Task.isCancelled {
            if extractor == nil { extractor = FrameExtractor(url: url, httpHeaders: headers) }
            // shortcut: asks at the playback position, which is the file's own time for nearly every
            // file; one whose first frame isn't at 0 shows a picture that far off.
            image = await extractor?.thumbnail(at: seconds, maxWidth: 320)
        }
        guard itemURL == url else { return nil }   // the episode changed meanwhile
        if let image {
            pictures[cell] = image
            failedAt[cell] = nil
        } else if !Task.isCancelled {
            failedAt[cell] = Date()
        }
        return image
    }

    /// The frame at exactly `seconds` (not the keyframe before it), sharper, for a resting finger.
    /// Nil where the stream won't give a second connection.
    func exactFrame(_ engine: AetherEngine, url: URL, headers: [String: String], at seconds: Double) async -> CGImage? {
        if itemURL != url { await reset(); itemURL = url }
        if extractor == nil { extractor = FrameExtractor(url: url, httpHeaders: headers) }
        let image = await extractor?.preview(at: seconds, maxWidth: 720)
        return itemURL == url ? image : nil
    }

    /// Forgets the pictures and closes the reader (another episode, or the player closing).
    func reset() async {
        pictures = [:]
        failedAt = [:]
        itemURL = nil
        let old = extractor
        extractor = nil
        await old?.shutdown()
    }
}

// MARK: - Subtitles

/// Draws the engine's subtitle cues (text and bitmap). Cues are stamped in source time, so they
/// are matched against `clock.sourceTime`, shifted by the user's offset.
struct SubtitleOverlay: View {
    @ObservedObject var engine: AetherEngine
    @ObservedObject var clock: PlaybackClock
    let offset: Double
    let scale: Double
    let background: Bool
    let lifted: Bool
    /// The play/skip buttons and the top edge of the bottom controls, in the player's space.
    var centerControls: CGRect = .zero
    var bottomControlsTop: CGFloat = 0
    static let space = "player"
    @State private var textHeight: CGFloat = 0
    @AppStorage(Prefs.subtitleColor) private var colorName = "white"
    @AppStorage(Prefs.subtitleBold) private var bold = true
    @AppStorage(Prefs.subtitleBackgroundOpacity) private var backgroundOpacity = 0.45
    @AppStorage(Prefs.subtitleLift) private var lift = 0.0

    var body: some View {
        let now = clock.sourceTime - offset
        let active = engine.subtitleCues.filter { $0.startTime <= now && now <= $0.endTime }
        let text = active.compactMap { $0.text }.joined(separator: "\n")
        let images: [SubtitleImage] = active.compactMap {
            if case .image(let image) = $0.body { return image }
            return nil
        }

        GeometryReader { geo in
            ZStack {
                ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                    let rect = image.position
                    Image(decorative: image.cgImage, scale: 1)
                        .resizable()
                        .frame(width: rect.width * geo.size.width, height: rect.height * geo.size.height)
                        .position(x: rect.midX * geo.size.width, y: rect.midY * geo.size.height)
                }
                if !text.isEmpty {
                    Text(text)
                            .font(.system(size: (Device.isPad ? 28 : 20) * scale, weight: bold ? .semibold : .regular))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(SubtitlePreferences.color(colorName))
                            .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(background ? Color.black.opacity(backgroundOpacity) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 40)
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                            .frame(maxWidth: geo.size.width)
                            .position(x: geo.size.width / 2,
                                      y: bottomEdge(in: geo) - textHeight / 2)
                            .animation(.easeInOut(duration: 0.2), value: lifted)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// The y of the subtitle's bottom edge. With the controls up it sits between the play button
    /// and the bottom controls when it fits there, and above the play button when it doesn't
    /// (iPhone in landscape), so it never runs into either.
    private func bottomEdge(in geo: GeometryProxy) -> CGFloat {
        let resting = geo.size.height - 24 - lift
        guard lifted, bottomControlsTop > 0, centerControls != .zero else { return resting }
        let originY = geo.frame(in: .named(Self.space)).minY
        let gap: CGFloat = 10
        let aboveBottom = bottomControlsTop - originY - gap
        let belowCenter = centerControls.maxY - originY + gap
        if aboveBottom - belowCenter >= textHeight { return min(resting, aboveBottom) }
        return max(centerControls.minY - originY - gap, textHeight + 8)
    }
}


// MARK: - Menus that don't flicker

/// The playback-speed menu. Equatable on what it shows, so the player's redraws (buffering,
/// play/pause, the clock) never rebuild it while it is open; that rebuild was the flicker.
struct SpeedMenuButton: View, Equatable {
    let speed: Float
    let options: [Float]
    let label: (Float) -> String
    let onOpen: () -> Void
    let onPick: (Float) -> Void

    static func == (a: Self, b: Self) -> Bool { a.speed == b.speed && a.options == b.options }

    var body: some View {
        Menu {
            Picker("Playback Speed", selection: Binding(get: { speed }, set: onPick)) {
                ForEach(options, id: \.self) { value in
                    Text(label(value)).tag(value)
                }
            }
        } label: {
            Group {
                if speed == 1 {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                } else {
                    Text(label(speed))
                        .font(.subheadline.bold().monospacedDigit())
                        .frame(minWidth: 44, minHeight: 44)
                        .padding(.horizontal, 4)
                }
            }
            .contentShape(Capsule())
            .glass(Capsule(), interactive: true)
        }
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(label(speed))
        .simultaneousGesture(TapGesture().onEnded { Haptics.button(); onOpen() })
    }
}

extension AetherEngine {
    /// `seconds`, at most a second before the end: the engine parks a seek to the very end as
    /// paused, so the next episode never came up and Play began again from the start.
    func lastSeekable(_ seconds: Double) -> Double {
        duration > 0 ? min(seconds, max(duration - 1, 0)) : seconds
    }
}

/// Finds the end credits by chapter name.
enum CreditsChapter {
    /// The last chapter named like end credits. Whole words only: "Descending" isn't "Ending".
    static func index(in names: [String]) -> Int? {
        names.lastIndex { name in
            !isScene(name) && matches(name, "(?<![a-z])((end)?credits?|outro|ending|end titles?)(?![a-z])"
                + "|(?<![a-z])closing(?=[^a-z]*$|[^a-z]+(credit|title|theme|song))")
        }
    }

    /// Story that comes after (or between) the credits.
    static func isScene(_ name: String) -> Bool {
        matches(name, "(post|mid|after)[^a-z]*(the[^a-z]+)?(end[^a-z]*)?credit|(?<![a-z])(epilogue|stinger)(?![a-z])")
    }

    private static func matches(_ name: String, _ pattern: String) -> Bool {
        name.lowercased().range(of: pattern, options: .regularExpression) != nil
    }
}

enum SleepTimer {
    static let minutes = [15, 30, 45, 60, 90]
    static let endOfEpisode = -1

    static func label(_ choice: Int?) -> String {
        guard let choice else { return "Off" }
        return choice == endOfEpisode ? "End of Episode" : "\(choice) min"
    }
}

/// The ellipsis menu, rebuilt only when Fit/Fill or chapters change.
struct MoreMenuButton: View, Equatable {
    enum Action { case fill, chapters, tracks, settings, details, streams, lock, sleep(Int?) }

    let fill: Bool
    let hasChapters: Bool
    var hasStreams = false
    var sleep: Int? = nil
    let onOpen: () -> Void
    let onAction: (Action) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.fill == b.fill && a.hasChapters == b.hasChapters && a.hasStreams == b.hasStreams && a.sleep == b.sleep
    }

    var body: some View {
        Menu {
            Button(fill ? "Fit to Screen" : "Fill Screen",
                   systemImage: fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                onAction(.fill)
            }
            if hasChapters {
                Button("Chapters", systemImage: "list.bullet.rectangle") { onAction(.chapters) }
            }
            Button("Audio & Subtitles", systemImage: "text.bubble") { onAction(.tracks) }
            if hasStreams {
                Button("Choose Another Stream", systemImage: "arrow.triangle.2.circlepath") { onAction(.streams) }
            }
            Button("Playback Settings", systemImage: "slider.horizontal.3") { onAction(.settings) }
            Button("Stream Details", systemImage: "waveform.path.ecg") { onAction(.details) }
            Menu {
                Picker("Sleep Timer", selection: Binding(get: { sleep ?? 0 },
                                                         set: { onAction(.sleep($0 == 0 ? nil : $0)) })) {
                    Text("Off").tag(0)
                    ForEach(SleepTimer.minutes, id: \.self) { Text("\($0) minutes").tag($0) }
                    Text("End of Episode").tag(SleepTimer.endOfEpisode)
                }
            } label: {
                Label(sleep == nil ? "Sleep Timer" : "Sleep Timer · \(SleepTimer.label(sleep))",
                      systemImage: sleep == nil ? "moon.zzz" : "moon.zzz.fill")
            }
            Button("Lock Controls", systemImage: "lock.fill") { onAction(.lock) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glass(Circle(), interactive: true)
        }
        .accessibilityLabel("More")
        .simultaneousGesture(TapGesture().onEnded { Haptics.button(); onOpen() })
    }
}
