import Foundation
import ActivityKit
import Combine
import UIKit

/// Runs the downloads Live Activity (Dynamic Island and Lock Screen) from `DownloadStore`.
///
/// One activity covers the batch: every download that runs while it is up. It shows the running
/// title, the batch's combined progress, and a tick when the last one finishes; then it goes away.
@MainActor
final class DownloadActivityController: ObservableObject {
    static let shared = DownloadActivityController()
    /// Settings switch; on unless turned off.
    static let enabledKey = "downloads.liveActivity"

    /// How long the tick stays in the island before the activity ends.
    static let doneLinger: TimeInterval = 3.5
    /// At most this often while bytes come in (phase and title changes go at once).
    static let minimumInterval: TimeInterval = 1.5

    /// What the island shows, for the app's own copy of it (`InAppIsland`): iOS hides an app's
    /// Live Activity while that app is on screen. Nil when nothing downloads.
    @Published private(set) var shown: DownloadAttributes.ContentState? = PreviewMode.screen?.hasPrefix("notch") == true
        ? DownloadAttributes.ContentState(phase: .downloading, title: "Interstellar", subtitle: nil, received: 1_750_000_000,
                                          total: 4_600_000_000, rate: 78_000_000, updatedAt: Date(), finished: 1, count: 3, artFile: nil) : nil

    private var activity: Activity<DownloadAttributes>?
    private var cancellables: Set<AnyCancellable> = []
    private var batch: [String] = []
    private var meter = DownloadRateMeter()
    private var lastSent: DownloadAttributes.ContentState?
    private var lastSentAt = Date.distantPast
    private var ending: Task<Void, Never>?
    private var artTask: Task<Void, Never>?
    private var art: (videoId: String, file: String?)?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var started = false
    /// CI preview: a made-up download instead of the real list.
    private var demo = false
    private var demoTask: UIBackgroundTaskIdentifier = .invalid

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Why iOS refused the last activity, if it did.
    private(set) var lastError: String?

    /// Why nothing would show, in plain words for Settings; nil when all is well. On a sideloaded
    /// install the usual cause is the installer leaving the widget extension out.
    var problem: String? {
        let plugIns = (try? FileManager.default.contentsOfDirectory(atPath: Bundle.main.builtInPlugInsPath ?? "")) ?? []
        if !plugIns.contains(where: { $0.hasSuffix(".appex") }) {
            return "Not available: the installer removed the app's widget part. Install the app again and choose to keep app extensions."
        }
        if !ActivityAuthorizationInfo().areActivitiesEnabled {
            return "Live Activities are off for this app. Turn them on in the Settings app > Atmos Player > Live Activities."
        }
        return lastError.map { "iOS refused the last one: \($0)" }
    }

    /// Call once at launch (also when iOS wakes the app for finished background downloads).
    func start() {
        guard !started else { return }
        started = true
        // Pick up an activity a previous run left; end any extra ones.
        let existing = Activity<DownloadAttributes>.activities
        activity = existing.first { $0.activityState == .active || $0.activityState == .stale }
        for extra in existing where extra.id != activity?.id {
            Task { await extra.end(nil, dismissalPolicy: .immediate) }
        }
        DownloadStore.shared.$entries
            .receive(on: RunLoop.main)
            .sink { [weak self] entries in self?.update(entries) }
            .store(in: &cancellables)
        // The app keeps getting progress for ~30 s after it leaves the screen; that keeps the
        // island exact for a while. After that the ring runs on the time estimate.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.holdBackground() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.releaseBackground()
                self.update(DownloadStore.shared.entries, force: true)
            }
            .store(in: &cancellables)
    }

    /// The Settings switch changed.
    func settingChanged() {
        update(DownloadStore.shared.entries, force: true)
    }

    // MARK: Following the list

    private func update(_ entries: [DownloadEntry], force: Bool = false) {
        guard !demo, PreviewMode.screen?.hasPrefix("notch") != true else { return }
        // A paused download leaves the island; it comes back when it carries on.
        let entries = entries.filter { $0.paused != true }
        guard Self.enabled else {
            endNow()
            return
        }
        // Everything downloading joins the batch; members that are deleted leave it.
        let ids = Set(entries.map(\.id))
        let before = batch
        batch.removeAll { !ids.contains($0) }
        for entry in entries.reversed() where entry.phase == .downloading && !batch.contains(entry.id) {
            batch.append(entry.id)
        }
        if batch != before { meter.reset() }
        // Swiped away earlier: a download added since may show it again.
        if !Set(batch).isSubset(of: before), activity?.activityState == .dismissed { activity = nil }
        let members = batch.compactMap { id in entries.first { $0.id == id } }
        guard !members.isEmpty else {
            endNow()
            return
        }

        let now = Date()
        let received = DownloadActivityState.receivedBytes(members)
        meter.add(received, at: now)
        var state = DownloadActivityState.make(members: members, rate: meter.rate, now: now)
        if let current = DownloadActivityState.current(members) {
            state.artFile = artFile(for: current.video)
        }
        send(state, force: force)
    }

    private func send(_ state: DownloadAttributes.ContentState, force: Bool = false) {
        let now = Date()
        let important = lastSent.map {
            $0.phase != state.phase || $0.title != state.title || $0.finished != state.finished
                || $0.count != state.count || $0.artFile != state.artFile
        } ?? true
        if !force, !important {
            // Nothing new worth a redraw, or too soon after the last one.
            if now.timeIntervalSince(lastSentAt) < Self.minimumInterval { return }
            if let last = lastSent, abs(last.fraction - state.fraction) < 0.004, abs(last.rate - state.rate) < last.rate * 0.15 {
                return
            }
        }
        lastSent = state
        lastSentAt = now
        shown = state

        if state.phase == .downloading {
            ending?.cancel()
            ending = nil
        }
        let content = ActivityContent(state: state, staleDate: state.estimatedEnd?.addingTimeInterval(5))
        if let activity, activity.activityState == .active || activity.activityState == .stale {
            Task { await activity.update(content) }
        } else if state.phase == .downloading, activity?.activityState != .dismissed,
                  ActivityAuthorizationInfo().areActivitiesEnabled,
                  UIApplication.shared.applicationState != .background {
            // Not one you swiped away, and not from the background (iOS refuses those).
            do {
                activity = try Activity.request(attributes: DownloadAttributes(), content: content, pushType: nil)
                lastError = nil
            } catch {
                activity = nil
                lastError = error.localizedDescription
            }
        }
        if state.phase != .downloading { finishSoon(content) }
    }

    /// Shows the tick (or the warning) for a moment, then ends the activity.
    private func finishSoon(_ content: ActivityContent<DownloadAttributes.ContentState>) {
        guard ending == nil else { return }
        holdBackground()
        let linger = Self.doneLinger
        ending = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(linger * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            let finishing = self.activity
            self.activity = nil
            self.batch = []
            self.lastSent = nil
            self.shown = nil
            self.meter.reset()
            self.ending = nil
            // Gone from the island now; the Lock Screen keeps the result for two minutes.
            await finishing?.end(content, dismissalPolicy: .after(Date().addingTimeInterval(120)))
            self.releaseBackground()
        }
    }

    private func endNow() {
        ending?.cancel()
        ending = nil
        batch = []
        lastSent = nil
        if shown != nil { shown = nil }
        meter.reset()
        activity = nil
        // Listed now, not inside the task: by the time that runs, a download started right after
        // (replacing one, say) has its own activity, which must not be ended with the old ones.
        let old = Activity<DownloadAttributes>.activities
        guard !old.isEmpty else { return }
        Task {
            for one in old { await one.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: Background time

    private func holdBackground() {
        guard backgroundTask == .invalid, activity != nil else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Download progress") { [weak self] in
            self?.releaseBackground()
        }
    }

    private func releaseBackground() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Artwork

    /// The artwork file for this title, written to the App Group the first time it is needed.
    private func artFile(for video: VideoRef) -> String? {
        if let art, art.videoId == video.videoId { return art.file }
        art = (video.videoId, nil)
        artTask?.cancel()
        artTask = Task { [weak self] in
            let file = await DownloadActivityArt.write(for: video)
            guard let self, !Task.isCancelled, self.art?.videoId == video.videoId else { return }
            self.art = (video.videoId, file)
            if file != nil { self.update(DownloadStore.shared.entries, force: true) }
        }
        return nil
    }

    // MARK: CI preview

    /// CI only (`-previewScreen island`): a made-up download, played out in one launch so the
    /// real Dynamic Island shows every step. The gallery is on screen first; then the app opens
    /// Settings (iOS hides an app's own activity while that app is on screen) and keeps running
    /// on a background task, because the activity goes away as soon as the app stops running.
    /// CI takes its screenshot of each step, then writes a "go" file into the app's tmp folder
    /// to move the demo on (screenshots can take many seconds, so fixed timers miss steps).
    ///
    ///     start ─go-leave─► open Settings ─go-finish─► done (tick) ─go-end─► end
    func runDemo() async {
        demo = true
        let total: Int64 = 4_600_000_000
        // About 40 s to full, so the ring moves a visible amount between two screenshots.
        let state = DownloadAttributes.ContentState(
            phase: .downloading, title: "Interstellar", subtitle: nil, received: total * 38 / 100, total: total,
            rate: 78_000_000, updatedAt: Date(), finished: 1, count: 3, artFile: nil)
        demoLog("enabled=\(ActivityAuthorizationInfo().areActivitiesEnabled)")
        let running: Activity<DownloadAttributes>
        do {
            running = try Activity.request(attributes: DownloadAttributes(),
                                           content: ActivityContent(state: state, staleDate: nil), pushType: nil)
        } catch {
            demoLog("request failed: \(error)")
            return
        }
        activity = running
        demoLog("started id=\(running.id) state=\(running.activityState)")
        if let range = state.progressRange {
            demoLog(String(format: "ring range %.1f...%.1f", range.lowerBound.timeIntervalSince1970,
                           range.upperBound.timeIntervalSince1970))
        }
        Task { @MainActor in
            for await change in running.activityStateUpdates {
                self.demoLog("state -> \(change)")
            }
        }
        Task { @MainActor in
            for second in stride(from: 3, through: 90, by: 3) {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let app = UIApplication.shared
                self.demoLog("t+\(second)s app=\(app.applicationState.rawValue) "
                             + "bgLeft=\(Int(min(app.backgroundTimeRemaining, 999)))")
            }
        }

        await demoAwait("leave")
        demoTask = UIApplication.shared.beginBackgroundTask(withName: "Island preview") { [weak self] in
            self?.demoLog("background time ran out")
            self?.endDemoTask()
        }
        demoLog("background task \(demoTask.rawValue)")
        // Leave the app the normal way (open Settings), so it keeps running on the background
        // task. The private "go Home" call is only a fallback: it stops the app's main thread.
        if let settings = URL(string: UIApplication.openSettingsURLString) {
            let opened = await UIApplication.shared.open(settings)
            demoLog("opened Settings: \(opened)")
        }
        for _ in 0..<40 where UIApplication.shared.applicationState != .background {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        #if DEBUG
        if UIApplication.shared.applicationState == .active {
            demoLog("still on screen, going to the Home Screen")
            UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
        }
        #endif
        demoLog("left the app, app=\(UIApplication.shared.applicationState.rawValue)")

        await demoAwait("finish")
        var done = running.content.state
        done.phase = .done
        done.finished = done.count
        done.received = done.total
        done.updatedAt = Date()
        await running.update(ActivityContent(state: done, staleDate: nil))
        demoLog("finished, sent \(done.phase), state=\(running.activityState)")

        await demoAwait("end")
        await running.end(nil, dismissalPolicy: .immediate)
        demoLog("ended state=\(running.activityState) left=\(Activity<DownloadAttributes>.activities.count)")

        try? await Task.sleep(nanoseconds: 3_000_000_000)
        activity = nil
        demoLog("releasing the background task")
        endDemoTask()
    }

    /// Ends the demo's background task. iOS kills an app that lets one run out without this.
    private func endDemoTask() {
        guard demoTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(demoTask)
        demoTask = .invalid
    }

    /// Waits until CI writes `tmp/island-go-<step>` into the app's data folder (60 s at most).
    private func demoAwait(_ step: String) async {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("island-go-" + step)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: path) {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        demoLog("go \(step) (\(FileManager.default.fileExists(atPath: path) ? "from CI" : "timed out"))")
    }

    /// Log lines for CI (read from the simulator console).
    /// Written to `tmp/island.log` in the app's data folder, which CI reads (not the console:
    /// a console pipe that CI stops reading blocks the app's main thread).
    private func demoLog(_ line: String) {
        let text = String(format: "ISLAND [%.1f] ", Date().timeIntervalSince1970) + line + "\n"
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("island.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
}

// MARK: - The state, worked out from the list (pure, so the self-check can test it)

enum DownloadActivityState {
    /// The download the island names: the oldest one still running, else the newest finished,
    /// else the newest failed. `members` is in batch order (oldest first).
    static func current(_ members: [DownloadEntry]) -> DownloadEntry? {
        members.first { $0.phase == .downloading }
            ?? members.last { $0.phase == .done }
            ?? members.last
    }

    /// Bytes in so far across the batch (finished ones in full).
    static func receivedBytes(_ members: [DownloadEntry]) -> Int64 {
        members.reduce(0) { $0 + ($1.phase == .done ? max($1.total, $1.received) : $1.received) }
    }

    static func make(members: [DownloadEntry], rate: Double, now: Date) -> DownloadAttributes.ContentState {
        let running = members.filter { $0.phase == .downloading }
        let finished = members.filter { $0.phase == .done }.count
        let phase: DownloadAttributes.ContentState.Phase =
            !running.isEmpty ? .downloading : finished > 0 ? .done : .failed
        // The total is only known once every running download has reported its size.
        let sized = members.filter { $0.phase != .failed }
        let known = sized.allSatisfy { $0.total > 0 || $0.phase == .done }
        let total = known ? sized.reduce(Int64(0)) { $0 + max($1.total, $1.received) } : 0
        let received = receivedBytes(sized)
        let pick = current(members)
        return DownloadAttributes.ContentState(
            phase: phase,
            title: pick?.video.name ?? "Download",
            subtitle: pick?.video.episodeLabel.map(shortCode),
            received: received,
            total: total,
            rate: phase == .downloading ? rate : 0,
            updatedAt: now,
            finished: finished,
            count: members.count,
            artFile: nil)
    }

    /// "S1E2 · Pilot" → "S1E2".
    static func shortCode(_ label: String) -> String {
        label.split(separator: "·").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? label
    }
}

/// Download speed over the last few seconds.
struct DownloadRateMeter {
    static let window: TimeInterval = 8
    private var samples: [(time: Date, bytes: Int64)] = []

    mutating func reset() { samples.removeAll() }

    mutating func add(_ bytes: Int64, at time: Date) {
        if let last = samples.last, bytes < last.bytes { samples.removeAll() }
        samples.append((time, bytes))
        // Keep the window, but always two samples.
        while samples.count > 2, let first = samples.first, time.timeIntervalSince(first.time) > Self.window {
            samples.removeFirst()
        }
    }

    /// Bytes per second; 0 until there is a second of data.
    var rate: Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let seconds = last.time.timeIntervalSince(first.time)
        guard seconds >= 1 else { return 0 }
        return Double(last.bytes - first.bytes) / seconds
    }
}

/// Small artwork in the App Group, for the activity to show.
@MainActor
enum DownloadActivityArt {
    static func write(for video: VideoRef) async -> String? {
        guard let folder = SharedContainer.activityArtFolder else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = String(video.videoId.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? Character($0) : "_"
        }) + ".jpg"
        let path = folder.appendingPathComponent(file)
        if FileManager.default.fileExists(atPath: path.path) { return file }
        for candidate in ArtworkURL.landscapeCandidates(for: video) {
            guard let url = ArtworkURL.best(candidate, maxPixel: 300),
                  let image = await ImagePipeline.shared.image(url, maxPixel: 300),
                  let data = image.jpegData(compressionQuality: 0.75) else { continue }
            // Old artwork goes; the folder only ever holds what the activity shows.
            if let old = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
                for name in old where name != file {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }
            try? data.write(to: path, options: .atomic)
            return file
        }
        return nil
    }
}
