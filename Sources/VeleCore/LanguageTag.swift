import Foundation

/// Parsed and canonicalized BCP 47-style language tag used for track matching.
///
/// Normalization ignores letter case, surrounding whitespace, and underscore vs.
/// hyphen separators, and maps ISO 639-2 three-letter codes (both T and B) to
/// their canonical ISO 639-1 two-letter primary language when known.
public struct LanguageTag: Equatable, Hashable, Sendable {
    /// Quality of match between a preferred language tag and a track language tag,
    /// ordered from lowest (`differentScript`) to highest (`exact`).
    public enum MatchLevel: Int, Equatable, Hashable, Comparable, Sendable {
        /// Same canonical primary language, but conflicting scripts (for example `zh-Hans` vs. `zh-Hant`).
        case differentScript = 1
        /// Same canonical primary language without a script conflict.
        case sameLanguage = 2
        /// Identical canonical tag after normalization and language-code aliasing.
        case exact = 3

        public static func < (lhs: MatchLevel, rhs: MatchLevel) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Canonical lowercase hyphen-separated tag with canonical primary language.
    public let canonical: String

    /// Canonical primary language subtag (2-letter ISO 639-1 when mapped, otherwise lowercase 2-3 letters).
    public let primaryLanguage: String

    /// Effective lowercase 4-letter script (explicit script subtag, or inferred for Chinese regions), if known.
    public let script: String?

    /// Parses and validates a raw language tag.
    ///
    /// Returns `nil` for empty or malformed tags and for unknown primary languages
    /// (`und`, `mul`, `mis`, `zxx`).
    public init?(_ rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        var parts: [String] = []
        var current: [UInt8] = []
        current.reserveCapacity(8)

        func flushPart() -> Bool {
            guard !current.isEmpty, current.count <= 8 else {
                return false
            }
            parts.append(String(decoding: current, as: UTF8.self))
            current.removeAll(keepingCapacity: true)
            return true
        }

        for byte in trimmed.utf8 {
            if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") {
                guard flushPart() else { return nil }
                continue
            }
            if byte >= UInt8(ascii: "A"), byte <= UInt8(ascii: "Z") {
                current.append(byte + 32)
            } else if (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                        || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) {
                current.append(byte)
            } else {
                return nil
            }
        }
        guard flushPart() else {
            return nil
        }

        let rawPrimary = parts[0]
        guard (2...3).contains(rawPrimary.utf8.count), Self.isAllASCIILetters(rawPrimary) else {
            return nil
        }
        guard !Self.unknownPrimaryLanguages.contains(rawPrimary) else {
            return nil
        }

        let canonicalPrimary = Self.primaryLanguageAliases[rawPrimary] ?? rawPrimary
        parts[0] = canonicalPrimary

        self.primaryLanguage = canonicalPrimary
        self.canonical = parts.joined(separator: "-")
        self.script = Self.extractScript(primaryLanguage: canonicalPrimary, subtags: parts.dropFirst())
    }

    /// Evaluates the match level between this tag and another valid tag.
    public func matchLevel(against other: LanguageTag) -> MatchLevel? {
        if canonical == other.canonical {
            return .exact
        }
        guard primaryLanguage == other.primaryLanguage else {
            return nil
        }
        if let lhsScript = script, let rhsScript = other.script, lhsScript != rhsScript {
            return .differentScript
        }
        return .sameLanguage
    }

    /// Convenience helper that parses both tags and returns their match level, or `nil`
    /// if either tag is missing, invalid, unknown, or refers to a different language.
    public static func matchLevel(preferred: String?, track: String?) -> MatchLevel? {
        guard let preferred,
              let track,
              let preferredTag = LanguageTag(preferred),
              let trackTag = LanguageTag(track) else {
            return nil
        }
        return preferredTag.matchLevel(against: trackTag)
    }

    private static let unknownPrimaryLanguages: Set<String> = [
        "und", "mul", "mis", "zxx",
    ]

    /// Maps ISO 639-2/T and ISO 639-2/B three-letter codes to canonical ISO 639-1 two-letter codes.
    private static let primaryLanguageAliases: [String: String] = [
        // Required core languages
        "zho": "zh", "chi": "zh", // Chinese
        "jpn": "ja",              // Japanese
        "kor": "ko",              // Korean
        "eng": "en",              // English
        "fra": "fr", "fre": "fr", // French
        "deu": "de", "ger": "de", // German
        "spa": "es",              // Spanish
        "ita": "it",              // Italian
        "por": "pt",              // Portuguese
        "rus": "ru",              // Russian
        "ara": "ar",              // Arabic
        "hin": "hi",              // Hindi
        "nld": "nl", "dut": "nl", // Dutch
        "swe": "sv",              // Swedish
        "pol": "pl",              // Polish
        "tur": "tr",              // Turkish
        "tha": "th",              // Thai
        "vie": "vi",              // Vietnamese
        "ind": "id",              // Indonesian
        "msa": "ms", "may": "ms", // Malay
        // Additional common ISO 639-2 T/B languages
        "ces": "cs", "cze": "cs", // Czech
        "dan": "da",              // Danish
        "ell": "el", "gre": "el", // Greek
        "fin": "fi",              // Finnish
        "heb": "he",              // Hebrew
        "hun": "hu",              // Hungarian
        "nor": "no",              // Norwegian
        "nob": "nb",              // Norwegian Bokmal
        "nno": "nn",              // Norwegian Nynorsk
        "ron": "ro", "rum": "ro", // Romanian
        "ukr": "uk",              // Ukrainian
        "fas": "fa", "per": "fa", // Persian
        "ben": "bn",              // Bengali
        "hrv": "hr",              // Croatian
        "srp": "sr",              // Serbian
        "slk": "sk", "slo": "sk", // Slovak
        "bul": "bg",              // Bulgarian
        "cat": "ca",              // Catalan
        "tgl": "tl",              // Tagalog
        "isl": "is", "ice": "is", // Icelandic
        "sqi": "sq", "alb": "sq", // Albanian
        "eus": "eu", "baq": "eu", // Basque
        "cym": "cy", "wel": "cy", // Welsh
        "hye": "hy", "arm": "hy", // Armenian
        "kat": "ka", "geo": "ka", // Georgian
        "mya": "my", "bur": "my", // Burmese
        "bod": "bo", "tib": "bo", // Tibetan
        "mkd": "mk", "mac": "mk", // Macedonian
        "mri": "mi", "mao": "mi", // Maori
    ]

    private static func isAllASCIILetters(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")
        }
    }

    private static func extractScript(
        primaryLanguage: String,
        subtags: ArraySlice<String>
    ) -> String? {
        var inferredChineseScript: String?
        for subtag in subtags {
            let length = subtag.utf8.count
            if length == 1 {
                break
            }
            if length == 4, isAllASCIILetters(subtag) {
                return subtag
            }
            if primaryLanguage == "zh", inferredChineseScript == nil, length == 2, isAllASCIILetters(subtag) {
                switch subtag {
                case "tw", "hk", "mo":
                    inferredChineseScript = "hant"
                case "cn", "sg":
                    inferredChineseScript = "hans"
                default:
                    break
                }
            }
        }
        return inferredChineseScript
    }
}
