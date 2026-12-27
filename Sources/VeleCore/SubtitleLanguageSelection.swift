import Foundation

/// Pure subtitle track selection for a single preferred language tag.
///
/// Multiple ordered language preferences and subtitle forced/default flags are
/// intentionally out of scope here; callers inside `VeleCore` can use
/// `LanguageTag.MatchLevel` directly when layering those rules later.
public enum SubtitleLanguageSelection {
    public struct Track<ID: Hashable & Sendable>: Equatable, Sendable {
        public let id: ID
        public let languageTag: String?

        public init(id: ID, languageTag: String?) {
            self.id = id
            self.languageTag = languageTag
        }
    }

    /// Selects the first track at the highest `LanguageTag.MatchLevel` for
    /// `preferredLanguageTag`, or `nil` when no track matches or the preference
    /// is missing, invalid, or unknown.
    public static func selectedTrackIdentifier<ID: Hashable & Sendable>(
        preferredLanguageTag: String?,
        tracks: [Track<ID>]
    ) -> ID? {
        guard let preferredLanguageTag,
              let preferred = LanguageTag(preferredLanguageTag),
              !tracks.isEmpty else {
            return nil
        }

        var bestMatch: (id: ID, level: LanguageTag.MatchLevel)?
        for track in tracks {
            guard let rawTag = track.languageTag,
                  let trackTag = LanguageTag(rawTag),
                  let level = preferred.matchLevel(against: trackTag) else {
                continue
            }
            if level == .exact {
                return track.id
            }
            if let current = bestMatch {
                if level > current.level {
                    bestMatch = (track.id, level)
                }
            } else {
                bestMatch = (track.id, level)
            }
        }
        return bestMatch?.id
    }
}
