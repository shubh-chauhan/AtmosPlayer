import Foundation
import Compression

// MARK: - Stremio's watched field

/// Stremio keeps a series' watched episodes as one string:
/// `<anchor video id>:<anchor length>:<base64 of a zlib-compressed bitfield>`.
/// Bit i (least significant bit first) is the i-th video of the title's video list, and the
/// anchor lets the list grow (new episodes) without the bits shifting.
enum WatchedBitfield {
    /// Nil when the field can't be read with this episode list (its anchor isn't in it): that is
    /// not the same as "nothing watched", and must never be written back as such.
    static func decode(_ field: String, videoIds: [String]) -> Set<String>? {
        // Video ids contain ":", so split from the right.
        guard let lastColon = field.lastIndex(of: ":") else { return nil }
        let packed = String(field[field.index(after: lastColon)...])
        let head = field[..<lastColon]
        guard let secondColon = head.lastIndex(of: ":"),
              let anchorLength = Int(head[head.index(after: secondColon)...]) else { return nil }
        let anchor = String(head[..<secondColon])
        // What Stremio writes when every mark was taken off.
        if anchor == "undefined" { return [] }
        guard let compressed = Data(base64Encoded: packed), let bytes = inflate(compressed),
              let anchorIndex = videoIds.firstIndex(of: anchor) else { return nil }
        let offset = anchorLength - anchorIndex - 1
        let bitCount = bytes.count * 8
        var watched = Set<String>()
        for (i, id) in videoIds.enumerated() {
            let previous = i + offset
            guard previous >= 0, previous < bitCount else { continue }
            if bytes[previous / 8] & (1 << UInt8(previous % 8)) != 0 { watched.insert(id) }
        }
        return watched
    }

    static func encode(_ watched: Set<String>, videoIds: [String]) -> String? {
        guard !videoIds.isEmpty else { return nil }
        var bytes = [UInt8](repeating: 0, count: (videoIds.count + 7) / 8)
        var last = -1
        for (i, id) in videoIds.enumerated() where watched.contains(id) {
            bytes[i / 8] |= 1 << UInt8(i % 8)
            last = i
        }
        guard let packed = deflate(Data(bytes)) else { return nil }
        let anchorIndex = max(last, 0)
        let anchor = last >= 0 ? videoIds[anchorIndex] : "undefined"
        return "\(anchor):\(anchorIndex + 1):\(packed.base64EncodedString())"
    }

    // zlib = 2-byte header + raw deflate + Adler-32. Apple's Compression speaks raw deflate.

    private static func inflate(_ data: Data) -> [UInt8]? {
        guard data.count > 2 else { return nil }
        let body = [UInt8](data.dropFirst(2))
        let capacity = 1 << 16
        var output = [UInt8](repeating: 0, count: capacity)
        let written = compression_decode_buffer(&output, capacity, body, body.count, nil, COMPRESSION_ZLIB)
        guard written > 0 else { return nil }
        return Array(output.prefix(written))
    }

    private static func deflate(_ data: Data) -> Data? {
        let input = [UInt8](data)
        let capacity = input.count + 64
        var output = [UInt8](repeating: 0, count: capacity)
        let written = compression_encode_buffer(&output, capacity, input, input.count, nil, COMPRESSION_ZLIB)
        guard written > 0 else { return nil }
        var result = Data([0x78, 0x9C])
        result.append(contentsOf: output.prefix(written))
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in input {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        let adler = (b << 16) | a
        result.append(contentsOf: [UInt8(adler >> 24), UInt8((adler >> 16) & 0xff), UInt8((adler >> 8) & 0xff), UInt8(adler & 0xff)])
        return result
    }
}

// MARK: - Store

/// Which movies and episodes are watched, kept in step with the Stremio account both ways.
/// Whichever side changed a title last wins.
@MainActor
final class WatchedStore: ObservableObject {
    static let shared = WatchedStore()

    struct Record: Codable {
        /// Watched video ids (a movie uses its own id).
        var videos: Set<String> = []
        var changed: Date = .distantPast
        /// Stremio's copy, decoded once the title's episode list is known.
        var remoteField: String?
        var remoteChanged: Date = .distantPast
        /// What Trakt has as watched, kept so a newer Stremio copy can't drop it.
        var trakt: Set<String>?

        /// Something of this title was watched, here or (not read yet) in Stremio.
        var seen: Bool { !videos.isEmpty || (remoteField.map { !$0.hasPrefix("undefined:") } ?? false) }
    }

    @Published private(set) var records: [String: Record] = [:]
    /// Set by the app: sends a title's watched state to Stremio.
    /// `changed`/`on` is what this change did, so Stremio's own marks are kept around it.
    var onChange: ((_ metaId: String, _ type: String, _ watched: Set<String>, _ videoIds: [String]?,
                    _ changed: [String], _ on: Bool) -> Void)?
    /// Set by the app: marks changed by hand (not by finishing playback, which Trakt's
    /// scrobble already records), for Trakt's history.
    var onMarkByHand: ((_ metaId: String, _ type: String, _ ids: [String], _ watched: Bool) -> Void)?

    private let key = "watched.v1"

    private init() {
        records = DiskStore.load(key, as: [String: Record].self) ?? [:]
    }

    func isWatched(_ videoId: String, metaId: String) -> Bool {
        records[metaId]?.videos.contains(videoId) ?? false
    }

    func watchedCount(metaId: String) -> Int { records[metaId]?.videos.count ?? 0 }

    /// Marks videos watched or unwatched here and in Stremio. `videoIds` is the title's full
    /// episode list in the addon's order (nil for movies).
    func set(_ ids: [String], watched: Bool, metaId: String, type: String, videoIds: [String]?,
             byHand: Bool = true) {
        var record = records[metaId] ?? Record()
        if watched {
            record.videos.formUnion(ids)
        } else if type == "movie" {
            // One film, whichever ids its marks came under (the list's or its own page's).
            record.videos = []
            record.trakt = record.trakt.map { _ in [] }
        } else {
            record.videos.subtract(ids)
            record.trakt?.subtract(ids)
        }
        record.changed = Date()
        records[metaId] = record
        save()
        onChange?(metaId, type, record.videos, videoIds, ids, watched)
        // Trakt counts every mark it is sent as another play, so what it has already is left out.
        let news = watched ? ids.filter { !(record.trakt?.contains($0) ?? false) } : ids
        if byHand, !news.isEmpty { onMarkByHand?(metaId, type, news, watched) }
    }

    /// A movie or episode played to the end.
    func markFinished(_ ref: VideoRef) {
        guard !isWatched(ref.videoId, metaId: ref.metaId) else { return }
        set([ref.videoId], watched: true, metaId: ref.metaId, type: ref.type, videoIds: nil, byHand: false)
    }

    /// From a Trakt sync: what Trakt has as watched for a title is added here, and what it had
    /// last time and no longer has is taken off. Marks Trakt never had stay. (Stremio isn't
    /// written to; a later Stremio copy keeps these marks.)
    func adoptTrakt(metaId: String, ids: Set<String>) {
        var record = records[metaId] ?? Record()
        guard record.trakt != ids || !ids.isSubset(of: record.videos) else { return }
        record.videos.subtract((record.trakt ?? []).subtracting(ids))
        record.trakt = ids
        record.videos.formUnion(ids)
        records[metaId] = record
        save()
    }

    /// Titles Trakt had marks for and no longer lists at all. `series` picks the kind that was read.
    func dropFromTrakt(notIn listed: Set<String>, series: Bool) {
        for (metaId, record) in records {
            guard let had = record.trakt, !had.isEmpty, !listed.contains(metaId), had.contains(metaId) != series else { continue }
            adoptTrakt(metaId: metaId, ids: [])
        }
    }

    /// Trakt was disconnected: its ✓ marks stay, but no longer hold against Stremio's.
    func forgetTrakt() {
        guard records.values.contains(where: { $0.trakt != nil }) else { return }
        for id in records.keys { records[id]?.trakt = nil }
        save()
    }

    /// Many changes, one save.
    func batch(_ work: () -> Void) {
        batching = true
        work()
        batching = false
        if unsaved { save() }
    }

    private var batching = false
    private var unsaved = false

    /// From a Stremio sync. Movies apply at once; a series' field waits for its episode list.
    func adoptRemote(metaId: String, type: String, field: String?, movieWatched: Bool, modified: Date) {
        var record = records[metaId] ?? Record()
        guard modified > record.changed else { return }
        if type == "movie" {
            // A mark made on the title's page may be under that page's own id: kept beside this one.
            let remote: Set<String> = movieWatched ? record.videos.union([metaId]) : []
            let videos = remote.union(record.trakt ?? [])
            guard videos != record.videos else { return }
            record.videos = videos
            record.changed = modified
        } else {
            guard let field, !field.isEmpty, field != record.remoteField else { return }
            record.remoteField = field
            record.remoteChanged = modified
        }
        records[metaId] = record
        save()
    }

    /// Called when a title page knows the episode list: applies a newer Stremio copy.
    func reconcile(metaId: String, videoIds: [String]) {
        guard var record = records[metaId], let field = record.remoteField,
              record.remoteChanged > record.changed,
              let theirs = WatchedBitfield.decode(field, videoIds: videoIds) else { return }
        // Marks for episodes this list doesn't have (added from TMDB or TVmaze) can't be in
        // Stremio's copy, so they're kept rather than wiped.
        record.videos = theirs.union(record.trakt ?? [])
            .union(record.videos.subtracting(videoIds))
        record.changed = record.remoteChanged
        records[metaId] = record
        save()
    }

    func clearAll() {
        records = [:]
        DiskStore.remove(key)
    }

    private func save() {
        unsaved = batching
        guard !batching else { return }
        DiskStore.save(records, key)
    }
}
