import Foundation
import XCTest
import VeleCore

final class LanguageTagTests: XCTestCase {
    func testRejectsEmptyMalformedAndUnknownTags() {
        let rejected = [
            "",
            " ",
            "   \t\n ",
            "-US",
            "_US",
            "en-",
            "en_",
            "en--US",
            "en__US",
            "en-_US",
            "e",
            "abcd",
            "e1",
            "12",
            "en-123456789",
            "en US",
            "en-u$",
            "é-US",
            "en-U\u{0301}S",
            "und",
            "UND",
            "und-US",
            "mul",
            "mul-Hans",
            "mis",
            "mis-GB",
            "zxx",
            "zxx-Latn",
        ]

        for raw in rejected {
            XCTAssertNil(LanguageTag(raw), "Expected tag \(raw.debugDescription) to be unknown/invalid")
            XCTAssertNil(
                LanguageTag.matchLevel(preferred: raw, track: raw),
                "Unknown tag \(raw.debugDescription) must not match itself"
            )
            XCTAssertNil(LanguageTag.matchLevel(preferred: raw, track: "en"))
            XCTAssertNil(LanguageTag.matchLevel(preferred: "en", track: raw))
        }

        XCTAssertNil(LanguageTag.matchLevel(preferred: "-US", track: " "))
        XCTAssertNil(LanguageTag.matchLevel(preferred: nil, track: "en"))
        XCTAssertNil(LanguageTag.matchLevel(preferred: "en", track: nil))
    }

    func testNormalizationAndSubtagBoundaries() {
        let tag = LanguageTag("  ENG_us  ")
        XCTAssertEqual(tag?.canonical, "en-us")
        XCTAssertEqual(tag?.primaryLanguage, "en")
        XCTAssertNil(tag?.script)

        let boundary = LanguageTag("en-1-12345678")
        XCTAssertEqual(boundary?.canonical, "en-1-12345678")

        // "und" as a non-primary subtag does not make a valid primary unknown.
        let nonPrimaryUnd = LanguageTag("en-und")
        XCTAssertEqual(nonPrimaryUnd?.canonical, "en-und")
        XCTAssertEqual(nonPrimaryUnd?.primaryLanguage, "en")
    }

    func testAliasesInBothDirectionsWithCaseUnderscoreAndRegion() {
        let requiredGroups: [[String]] = [
            ["zh", "zho", "chi"],
            ["ja", "jpn"],
            ["ko", "kor"],
            ["en", "eng"],
            ["fr", "fra", "fre"],
            ["de", "deu", "ger"],
            ["es", "spa"],
            ["it", "ita"],
            ["pt", "por"],
            ["ru", "rus"],
            ["ar", "ara"],
            ["hi", "hin"],
            ["nl", "nld", "dut"],
            ["sv", "swe"],
            ["pl", "pol"],
            ["tr", "tur"],
            ["th", "tha"],
            ["vi", "vie"],
            ["id", "ind"],
            ["ms", "msa", "may"],
        ]

        for group in requiredGroups {
            let expectedPrimary = group[0]
            for lhs in group {
                for rhs in group {
                    XCTAssertEqual(LanguageTag(lhs)?.primaryLanguage, expectedPrimary)
                    XCTAssertEqual(
                        LanguageTag.matchLevel(preferred: lhs, track: rhs),
                        .exact,
                        "Expected \(lhs) and \(rhs) to be exact matches"
                    )
                    XCTAssertEqual(
                        LanguageTag.matchLevel(preferred: " \(lhs.uppercased())_US ", track: "\(rhs)-us"),
                        .exact,
                        "Expected \(lhs)_US and \(rhs)-us to be exact matches"
                    )
                    XCTAssertEqual(
                        LanguageTag.matchLevel(preferred: "\(lhs)-US", track: "\(rhs)_GB"),
                        .sameLanguage,
                        "Expected \(lhs)-US and \(rhs)_GB to match at sameLanguage"
                    )
                }
            }
        }

        XCTAssertEqual(LanguageTag.matchLevel(preferred: "eng-US", track: "en-us"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "en-us", track: "ENG_US"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "ger_AT", track: "deu-DE"), .sameLanguage)
    }

    func testValidCodeOutsideTableMatchesItselfAndNothingElse() {
        XCTAssertEqual(LanguageTag("tlh")?.canonical, "tlh")
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "tlh", track: "TLH"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "tlh-Latn", track: "TLH_latn"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "tlh-Latn", track: "tlh"), .sameLanguage)
        XCTAssertNil(LanguageTag.matchLevel(preferred: "tlh", track: "en"))
        XCTAssertNil(LanguageTag.matchLevel(preferred: "tlh", track: "qaa"))
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "qaa", track: "QAA"), .exact)
    }

    func testScriptExtractionAndConflictLevels() {
        // Explicit 4-letter scripts on non-Chinese tags.
        XCTAssertEqual(LanguageTag("sr-Latn")?.script, "latn")
        XCTAssertEqual(LanguageTag("sr-Cyrl")?.script, "cyrl")
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "sr-Latn", track: "sr-Latn"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "sr-Latn", track: "sr-Latn-RS"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "sr-Latn", track: "sr"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "sr", track: "sr-Cyrl"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "sr-Latn", track: "sr-Cyrl"), .differentScript)

        // 4-char numeric variant and extension/private-use subtags are not scripts.
        XCTAssertNil(LanguageTag("de-1901")?.script)
        XCTAssertNil(LanguageTag("zh-x-hant")?.script)
        XCTAssertNil(LanguageTag("zh-x-tw")?.script)
        XCTAssertNil(LanguageTag("en-TW")?.script)
        XCTAssertNil(LanguageTag("en-CN")?.script)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "en-TW", track: "en-CN"), .sameLanguage)

        // Chinese region inference without explicit script.
        for hantTag in ["zh-TW", "zh-HK", "zh-MO", "chi_tw", "zho-HK", "zh-mo"] {
            XCTAssertEqual(LanguageTag(hantTag)?.script, "hant", hantTag)
        }
        for hansTag in ["zh-CN", "zh-SG", "zho_cn", "chi-SG"] {
            XCTAssertEqual(LanguageTag(hansTag)?.script, "hans", hansTag)
        }
        for neutralTag in ["zh", "zho", "chi", "zh-US"] {
            XCTAssertNil(LanguageTag(neutralTag)?.script, neutralTag)
            XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: neutralTag), .sameLanguage)
            XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hant", track: neutralTag), .sameLanguage)
            XCTAssertEqual(LanguageTag.matchLevel(preferred: neutralTag, track: "zh-TW"), .sameLanguage)
            XCTAssertEqual(LanguageTag.matchLevel(preferred: neutralTag, track: "zh-CN"), .sameLanguage)
        }

        // Explicit script overrides Chinese region.
        XCTAssertEqual(LanguageTag("zh-Hans-TW")?.script, "hans")
        XCTAssertEqual(LanguageTag("zh-Hant-CN")?.script, "hant")
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans-TW", track: "zh-TW"), .differentScript)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans-TW", track: "zh-CN"), .sameLanguage)

        // Chinese script match levels.
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zho_hans"), .exact)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-CN"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-SG"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-Hant"), .differentScript)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-TW"), .differentScript)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-HK"), .differentScript)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-Hans", track: "zh-MO"), .differentScript)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-TW", track: "zh-HK"), .sameLanguage)
        XCTAssertEqual(LanguageTag.matchLevel(preferred: "zh-TW", track: "zh-CN"), .differentScript)

        // Match level ordering: exact > sameLanguage > differentScript.
        XCTAssertTrue(LanguageTag.MatchLevel.exact > .sameLanguage)
        XCTAssertTrue(LanguageTag.MatchLevel.sameLanguage > .differentScript)
    }
}
