import SwiftUI
import UIKit

// MARK: - Model

/// One movie or episode saved to the device for watching offline.
struct DownloadEntry: Identifiable, Codable, Hashable {
    enum Phase: String, Codable { case downloading, done, failed }

    let id: String
    let video: VideoRef
    /// The link it is fetched from, with the headers the addon asked for.
    var source: String
    var headers: [String: String] = [:]
    /// The addon's name for the stream ("4K DV Atmos…"), shown under the title.
    var label: String?
    /// The file's name inside Documents/Downloads once it has arrived.
    var fileName: String?
    var phase: Phase = .downloading
    var received: Int64 = 0
    var total: Int64 = 0
    var added = Date()
    var error: String?
    /// Held by the user; the transfer is kept and carries on from the same place.
    var paused: Bool?
    /// The addon stream it came from, to ask for a new link when this one has expired.
    var stream: SavedStream?
    /// The server refused the link: the next try needs a new one.
    var linkExpired: Bool?

    var fraction: Double { total > 0 ? min(Double(received) / Double(total), 1) : 0 }
}

// MARK: - Store

/// Downloads run in a background URLSession, so they carry on while the app is in the
/// background or the screen is locked. Files land in Documents/Downloads (visible in the Files
/// app under Atmos Player).
@MainActor
final class DownloadStore: NSObject, ObservableObject {
    static let shared = DownloadStore()

    @Published private(set) var entries: [DownloadEntry] = []

    /// Set by the app delegate when iOS wakes the app to finish background downloads.
    nonisolated(unsafe) static var backgroundCompletion: (() -> Void)?
    nonisolated static let sessionId = "com.atmosplayer.downloads"

    private static let key = "downloads.v1"
    private var lastPublish: [String: Date] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionId)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    nonisolated static var folder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var folder = documents.appendingPathComponent("Downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Big and re-downloadable: keep it out of iCloud backups.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
        return folder
    }

    private override init() {
        super.init()
        entries = DiskStore.loadList(Self.key, of: DownloadEntry.self)
        // Downloads that were running when the app was closed: still running in the session,
        // or lost (the app was force-quit), in which case they are offered for retry.
        session.getAllTasks { tasks in
            let alive = Set(tasks.filter { $0.state != .canceling }.compactMap(\.taskDescription))
            var found: [String: Bool] = [:]
            for task in tasks {
                if let id = task.taskDescription { found[id] = task.state == .suspended }
            }
            let states = found
            Task { @MainActor in
                // The task decides after a relaunch, so the row never says "Paused" while bytes arrive.
                for index in self.entries.indices where self.entries[index].phase == .downloading {
                    if let suspended = states[self.entries[index].id] { self.entries[index].paused = suspended ? true : nil }
                }
                for index in self.entries.indices where self.entries[index].phase == .downloading
                    && !alive.contains(self.entries[index].id) {
                    // Finished in the background, but the app was closed before that was saved.
                    let id = self.entries[index].id
                    if let name = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path))?
                        .first(where: { ($0 as NSString).deletingPathExtension == id }) {
                        let url = Self.folder.appendingPathComponent(name)
                        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                        self.entries[index].fileName = name
                        self.entries[index].phase = .done
                        self.entries[index].paused = nil
                        self.entries[index].received = size
                        self.entries[index].total = size
                        continue
                    }
                    self.entries[index].phase = .failed
                    self.entries[index].error = "Interrupted"
                    self.entries[index].paused = nil
                }
                self.save()
            }
        }
    }

    // MARK: Queries

    func entry(forVideo videoId: String) -> DownloadEntry? {
        entries.first { $0.video.videoId == videoId }
    }

    /// The finished copy of a movie or episode, also while another version of it downloads.
    func finished(_ videoId: String) -> DownloadEntry? {
        entries.first { $0.video.videoId == videoId && fileURL($0) != nil }
    }

    func fileURL(_ entry: DownloadEntry) -> URL? {
        guard entry.phase == .done, let name = entry.fileName else { return nil }
        let url = Self.folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// What can be saved: a direct file link. Playlists (HLS) are many small files, not one.
    static func canDownload(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !["m3u8", "m3u", "mpd"].contains(url.pathExtension.lowercased())
    }

    var totalBytes: Int64 { entries.filter { $0.phase == .done }.reduce(0) { $0 + $1.total } }

    // MARK: Actions

    func start(video: VideoRef, url: URL, headers: [String: String], label: String?, stream: SavedStream? = nil) {
        // A finished copy stays until the new one is complete (see `finished(id:)`).
        for old in entries where old.video.videoId == video.videoId && fileURL(old) == nil { remove(old) }
        let entry = DownloadEntry(id: UUID().uuidString, video: video, source: url.absoluteString,
                                  headers: headers, label: label, stream: stream)
        entries.insert(entry, at: 0)
        save()
        launch(entry)
    }

    func retry(_ entry: DownloadEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let needsLink = entries[index].linkExpired == true
        entries[index].phase = .downloading
        // What had arrived before an interruption is kept and carried on from.
        if Self.resumeData(entry.id) == nil { entries[index].received = 0 }
        entries[index].paused = nil
        entries[index].error = nil
        entries[index].linkExpired = nil
        save()
        guard needsLink, let stream = entry.stream else { return launch(entries[index]) }
        Task {
            // The link expired: the addon is asked for the same release again.
            var fresh: StremioStream?
            if let addon = AddonStore.current?.addons.first(where: { $0.id == stream.addonId }),
               let streams = try? await StremioClient.streams(addon, type: entry.video.type, id: entry.video.videoId) {
                fresh = stream.renewed(in: streams)
            }
            // Cancelled while asking.
            guard let index = entries.firstIndex(where: { $0.id == entry.id }), entries[index].phase == .downloading else { return }
            if let fresh, let url = fresh.playableURL {
                entries[index].source = url.absoluteString
                entries[index].headers = fresh.requestHeaders
                entries[index].stream = SavedStream(fresh, addonId: stream.addonId, videoId: entry.video.videoId)
                save()
            }
            launch(entries[index])
        }
    }

    // MARK: Carrying on after an interruption

    nonisolated private static func resumeFile(_ id: String) -> URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("download-resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(id)
    }

    nonisolated private static func resumeData(_ id: String) -> Data? { try? Data(contentsOf: resumeFile(id)) }
    nonisolated private static func forgetResume(_ id: String) { try? FileManager.default.removeItem(at: resumeFile(id)) }

    /// Holds a running download, or lets a held one carry on. Nothing downloaded is lost.
    func setPaused(_ paused: Bool, _ entry: DownloadEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }), entries[index].phase == .downloading,
              (entries[index].paused == true) != paused else { return }
        entries[index].paused = paused ? true : nil
        save()
        let id = entry.id
        session.getAllTasks { tasks in
            // By the task's own state: a second suspend() would need a second resume().
            for task in tasks where task.taskDescription == id {
                if paused, task.state == .running { task.suspend() }
                if !paused, task.state == .suspended { task.resume() }
            }
        }
    }

    func remove(_ entry: DownloadEntry) {
        let id = entry.id
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id }.forEach { $0.cancel() }
        }
        // As it is now: it may have finished since the row that was tapped was drawn.
        if let name = (entries.first { $0.id == id } ?? entry).fileName {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name))
        }
        Self.forgetResume(id)
        entries.removeAll { $0.id == id }
        save()
    }

    func removeAll() {
        entries.forEach(remove)
    }

    private func launch(_ entry: DownloadEntry) {
        let task: URLSessionDownloadTask
        if let data = Self.resumeData(entry.id) {
            // Used once: a task that fails again hands back newer data.
            Self.forgetResume(entry.id)
            task = session.downloadTask(withResumeData: data)
        } else {
            guard let url = URL(string: entry.source) else {
                return failed(id: entry.id, message: "The link isn't valid")
            }
            var request = URLRequest(url: url)
            for (field, value) in entry.headers { request.setValue(value, forHTTPHeaderField: field) }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = entry.id
        // Paused while its new link was looked up: starts when it is resumed.
        if entry.paused != true { task.resume() }
    }

    private func save() {
        DiskStore.save(entries, Self.key)
    }

    // MARK: Delegate results (hopped to the main actor)

    private func progress(id: String, received: Int64, total: Int64) {
        // A few updates a second are plenty for a progress bar.
        if let last = lastPublish[id], Date().timeIntervalSince(last) < 0.4 { return }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        lastPublish[id] = Date()
        entries[index].received = received
        if total > 0 { entries[index].total = total }
    }

    private func finished(id: String, fileName: String, size: Int64) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            // Removed while it was finishing.
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(fileName))
            return
        }
        let video = entries[index].video.videoId
        let older = entries.filter { $0.video.videoId == video && $0.id != id && fileURL($0) != nil }.map(\.total).max()
        if Self.isStandIn(size: size, replacing: older) {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(fileName))
            return failed(id: id, message: "The server sent a short clip instead of the video, probably because it isn't ready yet. Tap to try again",
                          linkExpired: true)
        }
        entries[index].fileName = fileName
        entries[index].phase = .done
        entries[index].paused = nil
        entries[index].received = size
        entries[index].total = size
        entries[index].error = nil
        entries[index].linkExpired = nil
        let videoId = entries[index].video.videoId
        save()
        // The version this one replaces goes now that the new one is here.
        for old in entries where old.video.videoId == videoId && old.id != id { remove(old) }
    }

    private func failed(id: String, message: String, linkExpired: Bool = false) {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].phase != .done else { return }
        entries[index].phase = .failed
        entries[index].error = message
        entries[index].paused = nil
        entries[index].linkExpired = linkExpired ? true : nil
        save()
    }
}

extension DownloadStore {
    /// A "still downloading…" clip some services send in place of a film: far too small for one,
    /// or a small sliver of the copy it would replace. (Past 200 MB it's a real, smaller version:
    /// a 2.5 GB film may replace a 60 GB one.)
    nonisolated static func isStandIn(size: Int64, replacing older: Int64?) -> Bool {
        size < 5_000_000 || (size < 200_000_000 && size < (older ?? 0) / 20)
    }

    enum Body { case video, playlist, message }

    /// What really arrived, whatever the server calls it: an error text or a playlist saved as
    /// the film would replace a good copy and never play.
    nonisolated static func body(at url: URL) -> Body {
        guard let file = try? FileHandle(forReadingFrom: url) else { return .video }
        defer { try? file.close() }
        return body((try? file.read(upToCount: 64)) ?? Data())
    }

    nonisolated static func body(_ start: Data) -> Body {
        let bytes = start.drop { [0xEF, 0xBB, 0xBF, 0x20, 0x09, 0x0A, 0x0D].contains($0) }
        guard let first = bytes.first else { return .message }
        if bytes.starts(with: Data("#EXTM3U".utf8)) { return .playlist }
        return Data("{[<".utf8).contains(first) ? .message : .video
    }
}

extension DownloadStore: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        Task { @MainActor in
            self.progress(id: id, received: totalBytesWritten, total: totalBytesExpectedToWrite)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        let response = downloadTask.response as? HTTPURLResponse
        if let status = response?.statusCode, !(200..<300).contains(status) {
            let expired = [401, 403, 404, 410].contains(status)
            Task { @MainActor in
                self.failed(id: id, message: expired ? "The link expired. Tap to get a new one" : "The server answered \(status)",
                            linkExpired: expired)
            }
            return
        }
        let mime = (response?.mimeType ?? "").lowercased()
        if mime.contains("mpegurl") || mime.contains("dash+xml") || Self.body(at: location) == .playlist {
            Task { @MainActor in
                self.failed(id: id, message: "This stream is a playlist, not a single file, and can't be saved")
            }
            return
        }
        if mime.contains("text/html") || Self.body(at: location) == .message {
            Task { @MainActor in
                self.failed(id: id, message: "The server sent a message instead of the video. Tap to get a new link", linkExpired: true)
            }
            return
        }
        // The temporary file is gone once this method returns, so it is moved right here.
        var ext = (response?.suggestedFilename as NSString?)?.pathExtension.lowercased() ?? ""
        if ext.isEmpty || ext.count > 4 { ext = downloadTask.originalRequest?.url?.pathExtension.lowercased() ?? "" }
        if !["mkv", "mp4", "m4v", "mov", "avi", "ts", "webm"].contains(ext) { ext = "mkv" }
        let fileName = "\(id).\(ext)"
        let target = Self.folder.appendingPathComponent(fileName)
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            let size = Int64((try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            Task { @MainActor in self.finished(id: id, fileName: fileName, size: size) }
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in self.failed(id: id, message: message) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
        // Also when the app was force-quit (iOS reports that as cancelled at the next launch).
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? data.write(to: Self.resumeFile(id), options: .atomic)
        }
        var message = error.localizedDescription
        if (error as NSError).code == NSURLErrorCancelled {
            // Deleted by you: its row is gone already, so nothing shows. Else iOS stopped it.
            let reason = (error as? URLError)?.backgroundTaskCancelledReason
            message = reason == .insufficientSystemResources ? "Stopped by iOS: low on space or memory" : "Interrupted"
        }
        let shown = message
        Task { @MainActor in self.failed(id: id, message: shown) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Self.backgroundCompletion?()
            Self.backgroundCompletion = nil
        }
    }
}

// MARK: - Views

/// The Downloads list (Links tab).
struct DownloadsSection: View {
    @ObservedObject private var store = DownloadStore.shared
    @EnvironmentObject private var coordinator: PlayerCoordinator
    @EnvironmentObject private var addons: AddonStore
    @State private var opening = false

    var body: some View {
        if !store.entries.isEmpty {
            Section {
                ForEach(store.entries) { entry in
                    DownloadRow(entry: entry) { open(entry) }
                        .downloadActions(entry)
                }
            } header: {
                Text("Downloads")
            } footer: {
                Text("\(Self.size(store.totalBytes)) on this \(Device.name). Tap a download to pause or resume it. Swipe left or touch and hold to delete. Downloads continue in the background.\(notice)")
            }
        }
    }

    /// Why the Dynamic Island shows nothing outside the app, when something stands in the way.
    private var notice: String {
        guard DownloadActivityController.enabled, let problem = DownloadActivityController.shared.problem else { return "" }
        return "\n\nProgress outside the app: \(problem)"
    }

    private func open(_ entry: DownloadEntry) {
        switch entry.phase {
        case .done:
            if let url = store.fileURL(entry) {
                guard !opening else { return }
                Haptics.play()
                opening = true
                Task {
                    let queue = await QuickPlay.queue(after: entry.video, addons: addons)
                    opening = false
                    guard coordinator.current == nil else { return }
                    coordinator.play(DownloadPlayback.item(entry, url: url, queue: queue))
                }
            } else {
                Haptics.button()
                store.retry(entry)
            }
        case .failed:
            Haptics.button()
            store.retry(entry)
        case .downloading:
            Haptics.button()
            store.setPaused(entry.paused != true, entry)
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

extension View {
    /// Delete (or cancel) a download: a red swipe button, plus the same in a touch-and-hold
    /// menu. The red is set explicitly: the app's white tint otherwise turns the swipe button
    /// white, which made it look broken.
    func downloadActions(_ entry: DownloadEntry) -> some View {
        let title = entry.phase == .downloading ? "Cancel" : "Delete"
        return self
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                    Haptics.removed()
                    withAnimation { DownloadStore.shared.remove(entry) }
                } label: {
                    Label(title, systemImage: entry.phase == .downloading ? "xmark" : "trash")
                }
                .tint(.red)
            }
            .contextMenu {
                if entry.phase == .failed {
                    Button("Retry", systemImage: "arrow.clockwise") {
                        Haptics.button()
                        DownloadStore.shared.retry(entry)
                    }
                }
                if entry.phase == .downloading {
                    let paused = entry.paused == true
                    Button(paused ? "Resume" : "Pause", systemImage: paused ? "play" : "pause") {
                        Haptics.button()
                        DownloadStore.shared.setPaused(!paused, entry)
                    }
                }
                Button(entry.phase == .downloading ? "Cancel Download" : "Delete Download",
                       systemImage: "trash", role: .destructive) {
                    Haptics.removed()
                    withAnimation { DownloadStore.shared.remove(entry) }
                }
            }
    }
}

enum DownloadPlayback {
    /// Plays the saved file; progress and watched marks are kept exactly as for the stream.
    static func item(_ entry: DownloadEntry, url: URL, queue: [VideoRef] = []) -> PlayItem {
        PlayItem(url: url, title: entry.video.displayTitle, watch: entry.video, queue: queue,
                 poster: entry.video.poster)
    }
}

struct DownloadRow: View {
    let entry: DownloadEntry
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                LandscapeArtwork(candidates: ArtworkURL.landscapeCandidates(for: entry.video), maxPixel: 600)
                    .frame(width: 96, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.video.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let episode = entry.video.episodeLabel {
                        Text(episode).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    status
                }
                Spacer(minLength: 0)
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(entry.phase == .failed ? Color.orange : Color.white.opacity(0.85))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var symbol: String {
        switch entry.phase {
        case .done: return "play.circle.fill"
        case .failed: return "arrow.clockwise.circle.fill"
        case .downloading: return entry.paused == true ? "play.circle" : "pause.circle"
        }
    }

    private var progressText: String {
        let paused = entry.paused == true
        let sizes: String
        if entry.total > 0 {
            sizes = "\(DownloadsSection.size(entry.received)) of \(DownloadsSection.size(entry.total))"
        } else {
            sizes = paused ? "Tap to resume" : "Starting…"
        }
        return paused ? "Paused · " + sizes : sizes
    }

    @ViewBuilder
    private var status: some View {
        switch entry.phase {
        case .done:
            Text("Downloaded · \(DownloadsSection.size(entry.total))")
                .font(.caption2).foregroundStyle(.secondary)
        case .failed:
            Text("\(entry.error ?? "Failed") · Tap to retry")
                .font(.caption2).foregroundStyle(.orange).lineLimit(2)
        case .downloading:
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: entry.fraction)
                    .tint(.blue)
                Text(progressText)
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}
