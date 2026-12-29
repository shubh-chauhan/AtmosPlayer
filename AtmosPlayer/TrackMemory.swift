import Foundation
import EngineBundle

/// The audio track and subtitles you picked for a title, so the next time it plays (Resume
/// tomorrow, the next episode of the same show) it starts with them again. Only choices made in
/// the track panel are remembered; titles you never touched keep the language preferences.
/// Kept per movie or per show, on this device.
struct TrackChoice: Codable, Equatable {
    /// A track as the file describes it. Matched by name, language and format, so the same
    /// choice carries over to a different file or release of the title.
    struct Track: Codable, Equatable {
        var index: Int
        var name: String
        var language: String?
        var codec: String
        var channels: Int
        var isCommentary: Bool
        /// Only the foreign lines, or with sound descriptions (nil: saved by an older version).
        var isForced: Bool?
        var isHearingImpaired: Bool?
    }

    enum Subtitle: Codable, Equatable {
        case off
        case embedded(Track)
        /// An online subtitle from an addon: its link, and its language to fall back on when the
        /// addon hands out a different link next time.
        case online(url: String, language: String)
    }

    var audio: Track?
    var subtitle: Subtitle?
    /// Dolby Vision on or off for this title; nil follows Settings.
    var dolbyVision: Bool?
    var updated = Date()
}

@MainActor
enum TrackMemory {
    private static let key = "player.trackChoices"
    private static let limit = 400

    static func choice(for title: String) -> TrackChoice? { all[title] }

    static func remember(audio track: TrackInfo, for title: String) {
        update(title) { $0.audio = TrackChoice.Track(track) }
    }

    static func remember(subtitle: TrackChoice.Subtitle, for title: String) {
        update(title) { $0.subtitle = subtitle }
    }

    /// Kept only while it differs from Settings, so a title doesn't hold on to an old default.
    static func remember(dolbyVision on: Bool, for title: String) {
        update(title) { $0.dolbyVision = on == VideoPreferences.dolbyVisionOn ? nil : on }
    }

    /// The track in `tracks` that best matches the remembered one, or nil if none is close.
    static func match(_ wanted: TrackChoice.Track, in tracks: [TrackInfo]) -> TrackInfo? {
        func score(_ t: TrackInfo) -> Int {
            var s = 0
            if t.language?.lowercased() == wanted.language?.lowercased() { s += 8 }
            else if wanted.language != nil { return 0 }
            // Remembered without a language: a track that has one is only the same if it's named so.
            else if t.name != wanted.name { return 0 }
            if t.isCommentary != wanted.isCommentary { return 0 }
            if t.name == wanted.name { s += 4 }
            if t.codec == wanted.codec { s += 2 }
            if t.channels == wanted.channels { s += 1 }
            if t.id == wanted.index { s += 1 }
            guard s > 0 else { return 0 }
            if t.isForced == (wanted.isForced ?? false) { s += 6 }
            if t.isHearingImpaired == (wanted.isHearingImpaired ?? false) { s += 3 }
            return s
        }
        let best = tracks.map { ($0, score($0)) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }
        return best?.0
    }

    // MARK: Storage

    private static var all: [String: TrackChoice] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([String: TrackChoice].self, from: data) else { return [:] }
            return decoded
        }
        set {
            var kept = newValue
            if kept.count > limit {
                let oldest = kept.sorted { $0.value.updated < $1.value.updated }.prefix(kept.count - limit)
                for (title, _) in oldest { kept[title] = nil }
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key)
        }
    }

    private static func update(_ title: String, _ change: (inout TrackChoice) -> Void) {
        var choices = all
        var choice = choices[title] ?? TrackChoice()
        change(&choice)
        choice.updated = Date()
        choices[title] = choice
        all = choices
    }
}

extension TrackChoice.Track {
    init(_ track: TrackInfo) {
        self.init(index: track.id, name: track.name, language: track.language, codec: track.codec,
                  channels: track.channels, isCommentary: track.isCommentary,
                  isForced: track.isForced, isHearingImpaired: track.isHearingImpaired)
    }
}
