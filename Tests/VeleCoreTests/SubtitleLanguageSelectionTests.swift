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
}