import CoreFoundation
import Foundation

/// Reading and preferred-language selection for internal audio tracks of a media source.
public enum AudioTrackSelection {
    public struct Track: Equatable, Hashable, Sendable {
        /// Stream `Index` reported by the media server.
        public let streamIndex: Int
        /// Zero-based position among the file's internal audio tracks ordered by `streamIndex`.
        public let audioPosition: Int
        /// Raw `Language` string from the stream entry, if present.
        public let languageTag: String?
        /// Whether the stream entry carries `IsDefault == true`.
        public let isDefault: Bool

        public init(
            streamIndex: Int,
            audioPosition: Int,
            languageTag: String?,
            isDefault: Bool
        ) {
            self.streamIndex = streamIndex
            self.audioPosition = audioPosition
            self.languageTag = languageTag
            self.isDefault = isDefault
        }
    }

    /// Extracts internal audio tracks from a media source dictionary, sorted by
    /// stream `Index` and numbered sequentially from `0` by `audioPosition`.
    ///
    /// Non-audio streams, external streams, and entries without a non-negative
    /// whole number `Index` are omitted and do not advance `audioPosition`.
    /// Missing or malformed `MediaStreams` values yield an empty array.
    public static func audioTracks(fromMediaSource mediaSource: [String: Any]) -> [Track] {
        guard let rawStreams = mediaSource["MediaStreams"] as? [Any] else {
            return []
        }

        var entries: [(streamIndex: Int, languageTag: String?, isDefault: Bool)] = []
        entries.reserveCapacity(rawStreams.count)
        for case let stream as [String: Any] in rawStreams {
            guard stream["Type"] as? String == "Audio",
                  !boolFlag(stream["IsExternal"]),
                  let streamIndex = nonNegativeWholeNumber(stream["Index"]) else {
                continue
            }
            entries.append((streamIndex, stream["Language"] as? String, boolFlag(stream["IsDefault"])))
        }

        // Swift's stable sort preserves source order for duplicate indices.
        entries.sort { $0.streamIndex < $1.streamIndex }
        return entries.enumerated().map { position, entry in
            Track(
                streamIndex: entry.streamIndex,
                audioPosition: position,
                languageTag: entry.languageTag,
                isDefault: entry.isDefault
            )
        }
    }

    /// Selects the preferred audio track for `preferredLanguageTag`.
    ///
    /// Among tracks at the best `LanguageTag.MatchLevel`, the first track with
    /// `isDefault` wins, otherwise the first track at that level. Without a valid
    /// preference or without any match, the first default track wins, otherwise
    /// the first track. Returns `nil` when `tracks` is empty.
    public static func selectedTrack(
        preferredLanguageTag: String?,
        tracks: [Track]
    ) -> Track? {
        var best: (track: Track, level: LanguageTag.MatchLevel)?
        if let preferred = preferredLanguageTag.flatMap(LanguageTag.init) {
            for track in tracks {
                guard let trackTag = track.languageTag.flatMap(LanguageTag.init),
                      let level = preferred.matchLevel(against: trackTag) else {
                    continue
                }
                if let best {
                    let winsTie = level == best.level && track.isDefault && !best.track.isDefault
                    guard level > best.level || winsTie else {
                        continue
                    }
                }
                best = (track, level)
            }
        }
        return best?.track ?? tracks.first(where: \.isDefault) ?? tracks.first
    }

    // JSONSerialization bridges booleans and numbers to NSNumber. A cast to Bool
    // also succeeds for numeric 0 and 1, so check the underlying type first.
    private static func boolFlag(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return false
        }
        return number.boolValue
    }

    private static func nonNegativeWholeNumber(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let index = Int(exactly: number), index >= 0 else {
            return nil
        }
        return index
    }
}
