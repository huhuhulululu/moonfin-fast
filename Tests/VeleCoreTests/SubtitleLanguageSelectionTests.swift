import Foundation
import XCTest
import VeleCore

final class SubtitleLanguageSelectionTests: XCTestCase {
    private typealias Track = SubtitleLanguageSelection.Track<String>

    private func select(_ preferred: String?, _ tracks: [Track]) -> String? {
        SubtitleLanguageSelection.selectedTrackIdentifier(
            preferredLanguageTag: preferred,
            tracks: tracks
        )
    }

    // MARK: - Baseline tests preserved unchanged from PR 30

    func testFullTagMatchBeatsEarlierPrimaryLanguageCandidate() {
        let tracks = [
            Track(id: "pt-PT", languageTag: "pt-PT"),
            Track(id: "pt-BR", languageTag: "PT_br"),
        ]
        XCTAssertEqual(select("pt-BR", tracks), "pt-BR")
    }

    func testPrimaryLanguageAndSameTierOrder() {
        XCTAssertEqual(select("pt-BR", [Track(id: "only", languageTag: "pt-PT")]), "only")
        let enTracks = [
            Track(id: "first", languageTag: "en-US"),
            Track(id: "second", languageTag: "en-GB"),
        ]
        XCTAssertEqual(select("en-CA", enTracks), "first")
    }

    func testNilWhenPreferenceMissingEmptyOrNoMatch() {
        let one = [Track(id: "a", languageTag: "en")]
        XCTAssertNil(select(nil, one))
        XCTAssertNil(select("en", []))
        XCTAssertNil(select("de-DE", [Track(id: "fr", languageTag: "fr-FR")]))
    }

    func testIgnoresUntaggedTracks() {
        let mixed = [
            Track(id: "untagged", languageTag: nil),
            Track(id: "en", languageTag: "en"),
        ]
        XCTAssertEqual(select("en", mixed), "en")
        XCTAssertNil(select("en", [Track(id: "x", languageTag: nil)]))
    }

    func testNormalizationWhitespaceUnderscoreAndPrimaryWithoutHyphen() {
        XCTAssertEqual(select("en-us", [Track(id: "en", languageTag: "  en-US  ")]), "en")
        let zh = [
            Track(id: "plain", languageTag: "ZH"),
            Track(id: "region", languageTag: "zh-TW"),
        ]
        XCTAssertEqual(select("zh", zh), "plain")
    }

    // MARK: - Malformed and unknown tags

    func testMalformedEmptyAndUnknownTagsNeverMatch() {
        XCTAssertNil(select("-US", [Track(id: "space", languageTag: " ")]))
        XCTAssertNil(select("", [Track(id: "en", languageTag: "en"), Track(id: "empty", languageTag: "")]))
        XCTAssertNil(select("   ", [Track(id: "space", languageTag: " ")]))
        XCTAssertNil(select("und", [Track(id: "und", languageTag: "und")]))
        XCTAssertNil(select("mul", [Track(id: "mul", languageTag: "MUL")]))
        XCTAssertNil(select("mis", [Track(id: "mis", languageTag: "mis-US")]))
        XCTAssertNil(select("zxx", [Track(id: "zxx", languageTag: "zxx")]))
        XCTAssertNil(select("en--US", [Track(id: "bad", languageTag: "en--US"), Track(id: "en", languageTag: "en-US")]))

        let tracksWithBrokenFirst = [
            Track(id: "space", languageTag: " "),
            Track(id: "leading", languageTag: "-US"),
            Track(id: "und", languageTag: "und"),
            Track(id: "double", languageTag: "en--US"),
            Track(id: "eng", languageTag: "eng"),
        ]
        XCTAssertEqual(select("en", tracksWithBrokenFirst), "eng")
    }

    // MARK: - Language code aliases and outside-table codes

    func testAliasesInBothDirectionsAndOutsideTableCodes() {
        XCTAssertEqual(select("en", [Track(id: "eng", languageTag: "ENG")]), "eng")
        XCTAssertEqual(select("eng", [Track(id: "en", languageTag: "en")]), "en")
        XCTAssertEqual(
            select("en-US", [
                Track(id: "gb", languageTag: "en-GB"),
                Track(id: "us", languageTag: "  ENG_us "),
            ]),
            "us"
        )
        XCTAssertEqual(
            select("chi-TW", [
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "tw", languageTag: "ZHO_tw"),
            ]),
            "tw"
        )
        XCTAssertEqual(
            select("ger", [
                Track(id: "de-at", languageTag: "de-AT"),
                Track(id: "deu", languageTag: "DEU"),
            ]),
            "deu"
        )

        let unknownTableTracks = [
            Track(id: "en", languageTag: "en"),
            Track(id: "tlh", languageTag: "TLH"),
        ]
        XCTAssertEqual(select("tlh", unknownTableTracks), "tlh")
        XCTAssertNil(select("qaa", unknownTableTracks))
    }

    // MARK: - Scripts and Chinese ordering

    func testChineseScriptLevelsInSeveralOrders() {
        // For zh-Hans, zh-CN and zh are on the same level (sameLanguage), so earlier wins.
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "plain", languageTag: "zh"),
            ]),
            "cn"
        )
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "plain", languageTag: "zh"),
                Track(id: "cn", languageTag: "zh-CN"),
            ]),
            "plain"
        )

        // Same-language non-conflicting tracks beat earlier conflicting-script tracks.
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "hant", languageTag: "zh-Hant"),
                Track(id: "tw", languageTag: "zh-TW"),
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "plain", languageTag: "zh"),
            ]),
            "cn"
        )
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "hant", languageTag: "zh-Hant"),
                Track(id: "plain", languageTag: "zho"),
                Track(id: "sg", languageTag: "zh-SG"),
            ]),
            "plain"
        )

        // Exact tag beats both earlier sameLanguage and differentScript tracks.
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "hant", languageTag: "zh-Hant"),
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "exact", languageTag: "chi_HANS"),
            ]),
            "exact"
        )

        // Conflicting script is taken only when no better level exists; earlier wins.
        XCTAssertEqual(
            select("zh-Hans", [
                Track(id: "en", languageTag: "en"),
                Track(id: "hant", languageTag: "zh-Hant"),
                Track(id: "tw", languageTag: "zh-TW"),
            ]),
            "hant"
        )

        // Traditional preference with HK/MO/TW vs CN/SG.
        XCTAssertEqual(
            select("zh-Hant", [
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "sg", languageTag: "zh-SG"),
                Track(id: "hk", languageTag: "zh-HK"),
            ]),
            "hk"
        )
        XCTAssertEqual(
            select("zh-Hant", [
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "sg", languageTag: "zh-SG"),
            ]),
            "cn"
        )
        XCTAssertEqual(
            select("zh-TW", [
                Track(id: "cn", languageTag: "zh-CN"),
                Track(id: "mo", languageTag: "zh-MO"),
            ]),
            "mo"
        )
    }
}
