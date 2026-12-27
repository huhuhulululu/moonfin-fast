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

        struct RawEntry {
            let streamIndex: Int
            let originalOrder: Int
            let languageTag: String?
            let isDefault: Bool
        }

        var entries: [RawEntry] = []
        entries.reserveCapacity(rawStreams.count)

        for (order, raw) in rawStreams.enumerated() {
            guard let stream = raw as? [String: Any] else {
                continue
            }
            guard (stream["Type"] as? String) == "Audio" else {
                continue
            }
            if boolFlag(stream["IsExternal"]) {
                continue
            }
            guard let streamIndex = nonNegativeWholeNumber(stream["Index"]) else {
                continue
            }

            let languageTag = stream["Language"] as? String
            let isDefault = boolFlag(stream["IsDefault"])
            entries.append(
                RawEntry(
                    streamIndex: streamIndex,
                    originalOrder: order,
                    languageTag: languageTag,
                    isDefault: isDefault
                )
            )
        }

        entries.sort { lhs, rhs in
            if lhs.streamIndex != rhs.streamIndex {
                return lhs.streamIndex < rhs.streamIndex
            }
            return lhs.originalOrder < rhs.originalOrder
        }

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
        guard !tracks.isEmpty else {
            return nil
        }

        if let preferredLanguageTag,
           let preferred = LanguageTag(preferredLanguageTag) {
            var bestLevel: LanguageTag.MatchLevel?
            var firstAtBestLevel: Track?
            var defaultAtBestLevel: Track?

            for track in tracks {
                guard let rawTag = track.languageTag,
                      let trackTag = LanguageTag(rawTag),
                      let level = preferred.matchLevel(against: trackTag) else {
                    continue
                }
                if let currentBest = bestLevel {
                    if level > currentBest {
                        bestLevel = level
                        firstAtBestLevel = track
                        defaultAtBestLevel = track.isDefault ? track : nil
                    } else if level == currentBest, defaultAtBestLevel == nil, track.isDefault {
                        defaultAtBestLevel = track
                    }
                } else {
                    bestLevel = level
                    firstAtBestLevel = track
                    defaultAtBestLevel = track.isDefault ? track : nil
                }
            }

            if let chosen = defaultAtBestLevel ?? firstAtBestLevel {
                return chosen
            }
        }

        return tracks.first(where: { $0.isDefault }) ?? tracks.first
    }

    private static func isBoolean(_ value: Any) -> Bool {
        #if canImport(ObjectiveC)
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        return value is Bool
        #else
        if value is Bool {
            return true
        }
        if let number = value as? NSNumber {
            return String(cString: number.objCType) == "B"
        }
        return false
        #endif
    }

    private static func boolFlag(_ raw: Any?) -> Bool {
        guard let value = raw, isBoolean(value) else {
            return false
        }
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return false
    }

    private static func nonNegativeWholeNumber(_ raw: Any?) -> Int? {
        guard let value = raw, !isBoolean(value) else {
            return nil
        }

        let parsed: Int?
        switch value {
        case let v as Int:
            parsed = v
        case let v as Int64:
            parsed = Int(exactly: v)
        case let v as Int32:
            parsed = Int(exactly: v)
        case let v as Int16:
            parsed = Int(exactly: v)
        case let v as Int8:
            parsed = Int(exactly: v)
        case let v as UInt:
            parsed = Int(exactly: v)
        case let v as UInt64:
            parsed = Int(exactly: v)
        case let v as UInt32:
            parsed = Int(exactly: v)
        case let v as UInt16:
            parsed = Int(exactly: v)
        case let v as UInt8:
            parsed = Int(exactly: v)
        case let v as Double:
            parsed = Int(exactly: v)
        case let v as Float:
            parsed = Int(exactly: v)
        case let number as NSNumber:
            let objCType = String(cString: number.objCType)
            switch objCType {
            case "f", "d":
                parsed = Int(exactly: number.doubleValue)
            case "Q":
                parsed = Int(exactly: number.uint64Value)
            default:
                parsed = Int(exactly: number.int64Value)
            }
        default:
            parsed = nil
        }

        guard let result = parsed, result >= 0 else {
            return nil
        }
        return result
    }
}
