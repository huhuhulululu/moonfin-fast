import Foundation
import XCTest
import VeleCore

final class AudioTrackSelectionTests: XCTestCase {
    private typealias Track = AudioTrackSelection.Track

    // MARK: - Reading MediaStreams

    func testReadsSortsAndFiltersMixedExternalAndDamagedEntries() {
        let mediaSource: [String: Any] = [
            "MediaStreams": [
                "not-a-dictionary",
                NSNull(),
                ["Type": "Video", "Index": 0, "Language": "eng", "IsDefault": true],
                ["Type": "Audio", "Index": 7, "Language": "jpn", "IsDefault": false, "IsExternal": false],
                ["Type": "Audio", "Index": 2, "Language": "eng", "IsDefault": true, "IsExternal": true],
                ["Type": "Subtitle", "Index": 4, "Language": "zh-Hans", "IsDefault": true],
                ["Type": "Audio", "Index": -1, "Language": "fra"],
                ["Type": "Audio", "Index": 1.5, "Language": "deu"],
                ["Type": "Audio", "Index": Double.nan, "Language": "spa"],
                ["Type": "Audio", "Index": Double.infinity, "Language": "ita"],
                ["Type": "Audio", "Index": 1e30, "Language": "rus"],
                ["Type": "Audio", "Index": true, "Language": "kor"],
                ["Type": "Audio", "Index": false, "Language": "por"],
                ["Type": "Audio", "Index": "3", "Language": "tha"],
                ["Type": "Audio", "Language": "vie"],
                ["Type": "Audio", "Index": 5, "IsDefault": true],
                ["Type": "Audio", "Index": 0, "Language": "eng"],
                ["Type": "Audio", "Index": 3.0, "Language": 123, "IsDefault": 1, "IsExternal": "true"],
            ] as [Any],
        ]

        let tracks = AudioTrackSelection.audioTracks(fromMediaSource: mediaSource)

        XCTAssertEqual(tracks, [
            Track(streamIndex: 0, audioPosition: 0, languageTag: "eng", isDefault: false),
            Track(streamIndex: 3, audioPosition: 1, languageTag: nil, isDefault: false),
            Track(streamIndex: 5, audioPosition: 2, languageTag: nil, isDefault: true),
            Track(streamIndex: 7, audioPosition: 3, languageTag: "jpn", isDefault: false),
        ])
    }

    func testReadsJSONSerializedMediaStreamsWithoutBoolNumberConfusion() throws {
        let json = """
        {
          "MediaStreams": [
            {"Type": "Audio", "Index": true, "Language": "kor"},
            {"Type": "Audio", "Index": false, "Language": "fra"},
            {"Type": "Audio", "Index": 2.5, "Language": "deu"},
            {"Type": "Audio", "Index": 4, "Language": "zh-CN", "IsDefault": true, "IsExternal": false},
            {"Type": "Audio", "Index": 1, "Language": "eng", "IsDefault": 1, "IsExternal": 0},
            {"Type": "Audio", "Index": 2, "Language": "jpn", "IsExternal": true}
          ]
        }
        """
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let mediaSource = try XCTUnwrap(object as? [String: Any])

        let tracks = AudioTrackSelection.audioTracks(fromMediaSource: mediaSource)

        XCTAssertEqual(tracks, [
            Track(streamIndex: 1, audioPosition: 0, languageTag: "eng", isDefault: false),
            Track(streamIndex: 4, audioPosition: 1, languageTag: "zh-CN", isDefault: true),
        ])
    }

    func testJSONZeroAndOneAreValidIndicesAndNumericFlagsAreIgnored() throws {
        let json = """
        {
          "MediaStreams": [
            {"Type": "Audio", "Index": 1, "Language": "jpn"},
            {"Type": "Audio", "Index": 0, "Language": "eng"},
            {"Type": "Audio", "Index": 4, "IsDefault": 1},
            {"Type": "Audio", "Index": 5, "IsExternal": 1, "IsDefault": true}
          ]
        }
        """
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let mediaSource = try XCTUnwrap(object as? [String: Any])
        let tracks = AudioTrackSelection.audioTracks(fromMediaSource: mediaSource)

        XCTAssertEqual(tracks, [
            Track(streamIndex: 0, audioPosition: 0, languageTag: "eng", isDefault: false),
            Track(streamIndex: 1, audioPosition: 1, languageTag: "jpn", isDefault: false),
            Track(streamIndex: 4, audioPosition: 2, languageTag: nil, isDefault: false),
            Track(streamIndex: 5, audioPosition: 3, languageTag: nil, isDefault: true),
        ])
        XCTAssertEqual(AudioTrackSelection.selectedTrack(preferredLanguageTag: nil, tracks: tracks)?.streamIndex, 5)
    }

    func testWholeNumberIndicesKeepPrecisionAndSourceOrderForTies() {
        let streams: [[String: Any]] = [
            ["Type": "Audio", "Index": Int.max],
            ["Type": "Audio", "Index": UInt64.max],
            ["Type": "Audio", "Index": Int8(1), "Language": "eng"],
            ["Type": "Audio", "Index": Float(1), "Language": "jpn"],
        ]
        let tracks = AudioTrackSelection.audioTracks(fromMediaSource: ["MediaStreams": streams])
        XCTAssertEqual(tracks, [
            Track(streamIndex: 1, audioPosition: 0, languageTag: "eng", isDefault: false),
            Track(streamIndex: 1, audioPosition: 1, languageTag: "jpn", isDefault: false),
            Track(streamIndex: Int.max, audioPosition: 2, languageTag: nil, isDefault: false),
        ])
    }

    func testMissingOrBrokenMediaStreamsYieldsEmptyList() {
        XCTAssertEqual(AudioTrackSelection.audioTracks(fromMediaSource: [:]), [])
        XCTAssertEqual(AudioTrackSelection.audioTracks(fromMediaSource: ["MediaStreams": NSNull()]), [])
        XCTAssertEqual(AudioTrackSelection.audioTracks(fromMediaSource: ["MediaStreams": "broken"]), [])
        XCTAssertEqual(AudioTrackSelection.audioTracks(fromMediaSource: ["MediaStreams": ["Index": 0]]), [])
        XCTAssertEqual(AudioTrackSelection.audioTracks(fromMediaSource: ["MediaStreams": []]), [])
    }

    // MARK: - Selecting an Audio Track

    func testEmptyTrackListReturnsNil() {
        XCTAssertNil(AudioTrackSelection.selectedTrack(preferredLanguageTag: "en", tracks: []))
        XCTAssertNil(AudioTrackSelection.selectedTrack(preferredLanguageTag: nil, tracks: []))
    }

    func testExactTagWinsOverEarlierDefaultOfSameMainLanguage() {
        let gbDefault = Track(streamIndex: 1, audioPosition: 0, languageTag: "en-GB", isDefault: true)
        let usExact = Track(streamIndex: 2, audioPosition: 1, languageTag: "ENG_us", isDefault: false)

        let selected = AudioTrackSelection.selectedTrack(
            preferredLanguageTag: "en-US",
            tracks: [gbDefault, usExact]
        )
        XCTAssertEqual(selected, usExact)
    }

    func testSameLanguageWinsOverEarlierDefaultOfDifferentScript() {
        let hantDefault = Track(streamIndex: 1, audioPosition: 0, languageTag: "zh-Hant", isDefault: true)
        let cnMatch = Track(streamIndex: 2, audioPosition: 1, languageTag: "zho-CN", isDefault: false)

        let selected = AudioTrackSelection.selectedTrack(
            preferredLanguageTag: "zh-Hans",
            tracks: [hantDefault, cnMatch]
        )
        XCTAssertEqual(selected, cnMatch)
    }

    func testDefaultTrackWinsWithinBestMatchLevelOtherwiseFirstOfLevel() {
        // Default wins within sameLanguage level.
        let gbFirst = Track(streamIndex: 1, audioPosition: 0, languageTag: "en-GB", isDefault: false)
        let auDefault = Track(streamIndex: 2, audioPosition: 1, languageTag: "en-AU", isDefault: true)
        let frDefault = Track(streamIndex: 3, audioPosition: 2, languageTag: "fr", isDefault: true)
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "en-CA", tracks: [gbFirst, auDefault, frDefault]),
            auDefault
        )

        // First track of best level wins when none of that level is default.
        let auPlain = Track(streamIndex: 2, audioPosition: 1, languageTag: "en-AU", isDefault: false)
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "en-CA", tracks: [gbFirst, auPlain, frDefault]),
            gbFirst
        )

        // Default wins within exact level over earlier non-default exact track.
        let exactFirst = Track(streamIndex: 1, audioPosition: 0, languageTag: "en-US", isDefault: false)
        let exactDefault = Track(streamIndex: 2, audioPosition: 1, languageTag: "eng_us", isDefault: true)
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "en-US", tracks: [exactFirst, exactDefault]),
            exactDefault
        )

        // Default wins within differentScript level when no better level exists.
        let twFirst = Track(streamIndex: 1, audioPosition: 0, languageTag: "zh-TW", isDefault: false)
        let hkDefault = Track(streamIndex: 2, audioPosition: 1, languageTag: "zh-HK", isDefault: true)
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "zh-Hans", tracks: [twFirst, hkDefault]),
            hkDefault
        )
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "zh-Hans", tracks: [frDefault, twFirst]),
            twFirst
        )
    }

    func testWithoutPreferenceOrWithoutMatchFallsBackToDefaultThenFirst() {
        let first = Track(streamIndex: 1, audioPosition: 0, languageTag: "und", isDefault: false)
        let secondDefault = Track(streamIndex: 2, audioPosition: 1, languageTag: "en", isDefault: true)
        let third = Track(streamIndex: 3, audioPosition: 2, languageTag: "fr", isDefault: false)

        // Missing, empty, malformed, and unknown preferences all fall back to default.
        for pref in [nil, "", " ", "-US", "und", "en--US"] as [String?] {
            XCTAssertEqual(
                AudioTrackSelection.selectedTrack(preferredLanguageTag: pref, tracks: [first, secondDefault, third]),
                secondDefault
            )
        }

        // Valid preference with no matching track falls back to default.
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "ja", tracks: [first, secondDefault, third]),
            secondDefault
        )

        // Without any default track, falls back to the first track.
        let secondPlain = Track(streamIndex: 2, audioPosition: 1, languageTag: "en", isDefault: false)
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: nil, tracks: [first, secondPlain, third]),
            first
        )
        XCTAssertEqual(
            AudioTrackSelection.selectedTrack(preferredLanguageTag: "ja", tracks: [first, secondPlain, third]),
            first
        )
    }

    func testReadAndSelectFromMediaSourceEndToEnd() {
        let mediaSource: [String: Any] = [
            "MediaStreams": [
                ["Type": "Video", "Index": 0],
                ["Type": "Audio", "Index": 4, "Language": "chi_HANS", "IsDefault": false],
                ["Type": "Audio", "Index": 2, "Language": "eng", "IsDefault": true],
                ["Type": "Audio", "Index": 3, "Language": "zh-Hans", "IsDefault": true, "IsExternal": true],
            ],
        ]

        let tracks = AudioTrackSelection.audioTracks(fromMediaSource: mediaSource)
        let chosen = AudioTrackSelection.selectedTrack(preferredLanguageTag: "zh-Hans", tracks: tracks)

        XCTAssertEqual(chosen, Track(streamIndex: 4, audioPosition: 1, languageTag: "chi_HANS", isDefault: false))
    }
}
