import Foundation

public enum SubtitleLanguageSelection {
    public struct Track<ID: Hashable & Sendable>: Equatable, Sendable {
        public let id: ID
        public let languageTag: String?

        public init(id: ID, languageTag: String?) {
            self.id = id
            self.languageTag = languageTag
        }
    }

    public static func selectedTrackIdentifier<ID: Hashable & Sendable>(
        preferredLanguageTag: String?,
        tracks: [Track<ID>]
    ) -> ID? {
        guard let preferredLanguageTag else {
            return nil
        }
        guard !tracks.isEmpty else {
            return nil
        }

        let normalizedPreferred = normalizeTag(preferredLanguageTag)
        guard !normalizedPreferred.isEmpty else {
            return nil
        }
        let preferredPrimary = primaryLanguage(in: normalizedPreferred)

        if let fullMatch = tracks.first(where: { track in
            guard let tag = track.languageTag else { return false }
            return normalizeTag(tag) == normalizedPreferred
        }) {
            return fullMatch.id
        }

        if let primaryMatch = tracks.first(where: { track in
            guard let tag = track.languageTag else { return false }
            return primaryLanguage(in: normalizeTag(tag)) == preferredPrimary
        }) {
            return primaryMatch.id
        }

        return nil
    }

    private static func normalizeTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let hyphenated = trimmed.replacingOccurrences(of: "_", with: "-")
        return asciiLowercased(hyphenated)
    }

    private static func primaryLanguage(in normalizedTag: String) -> String {
        guard let hyphenIndex = normalizedTag.firstIndex(of: "-") else {
            return normalizedTag
        }
        return String(normalizedTag[..<hyphenIndex])
    }

    private static func asciiLowercased(_ value: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if scalar >= "A", scalar <= "Z" {
                output.append(UnicodeScalar(scalar.value + 32)!)
            } else {
                output.append(scalar)
            }
        }
        return String(output)
    }
}