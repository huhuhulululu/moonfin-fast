import Foundation
import XCTest
@testable import VeleCore

final class ImageURLsTests: XCTestCase {
    private lazy var sampleSession = VeleSession(
        serverURL: MockServer.baseURL.absoluteString,
        serverName: "fixture",
        serverId: "fixture",
        userId: "fixture",
        userName: "fixture",
        token: UUID().uuidString
    )

    private func makeClient() -> VeleClient {
        MockServer.client(session: sampleSession)
    }

    private func makeItem(_ json: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws -> VeleItem {
        try XCTUnwrap(VeleItem(json: json), "Expected valid VeleItem from synthetic JSON", file: file, line: line)
    }

    private func tagQueryValue(from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "tag" })?
            .value
    }

    private func assertHasTag(_ url: URL?, context: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let url else { return }
        let tag = tagQueryValue(from: url)
        XCTAssertNotNil(tag, "Produced URL lacks tag parameter (\(context)): \(url.absoluteString)", file: file, line: line)
        XCTAssertFalse(tag?.isEmpty ?? true, "Produced URL has empty tag parameter (\(context)): \(url.absoluteString)", file: file, line: line)
        XCTAssertTrue(url.absoluteString.contains("tag="), "Produced URL lacks tag= (\(context)): \(url.absoluteString)", file: file, line: line)
        XCTAssertFalse(url.path.contains("/Items//Images/"), "Produced URL has empty itemId (\(context)): \(url.absoluteString)", file: file, line: line)
    }

    // MARK: - Card URL fallback branches

    func testCardURLUsesOwnPrimaryTagFirst() throws {
        let client = makeClient()
        let item = try makeItem([
            "Id": "item-own",
            "Name": "item-own",
            "Type": "Episode",
            "SeriesId": "series-1",
            "ImageTags": ["Primary": "ownP1"],
            "SeriesPrimaryImageTag": "seriesP1",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1", "parentB2"]
        ])

        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: item, client: client))
        XCTAssertTrue(url.path.hasSuffix("/Items/item-own/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: url), "ownP1")
        assertHasTag(url, context: "own primary")
    }

    func testCardURLFallsBackToSeriesPrimaryImageTag() throws {
        let client = makeClient()
        // Episode with only SeriesId + SeriesPrimaryImageTag
        let onlySeries = try makeItem([
            "Id": "ep-series-only",
            "Name": "item-series-only",
            "Type": "Episode",
            "SeriesId": "series-1",
            "SeriesPrimaryImageTag": "seriesP1"
        ])

        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: onlySeries, client: client))
        XCTAssertTrue(url.path.hasSuffix("/Items/series-1/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: url), "seriesP1")
        assertHasTag(url, context: "series primary only")

        // SeriesPrimaryImageTag takes precedence over ParentThumb and ParentBackdrop
        let withParents = try makeItem([
            "Id": "ep-series-priority",
            "Name": "item-series-priority",
            "Type": "Episode",
            "SeriesId": "series-2",
            "SeriesPrimaryImageTag": "seriesP2",
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2",
            "ParentBackdropItemId": "series-2",
            "ParentBackdropImageTags": ["parentB2"]
        ])

        let priorityURL = try XCTUnwrap(VeleImageURLs.cardURL(for: withParents, client: client))
        XCTAssertTrue(priorityURL.path.hasSuffix("/Items/series-2/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: priorityURL), "seriesP2")
        assertHasTag(priorityURL, context: "series primary priority")
    }

    func testCardURLFallsBackToParentThumb() throws {
        let client = makeClient()
        let onlyParentThumb = try makeItem([
            "Id": "ep-pthumb",
            "Name": "item-pthumb",
            "Type": "Episode",
            "SeriesId": "series-1",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1"
        ])

        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: onlyParentThumb, client: client))
        XCTAssertTrue(url.path.hasSuffix("/Items/series-1/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: url), "parentT1")
        assertHasTag(url, context: "parent thumb only")

        // ParentThumb takes precedence over ParentBackdrop
        let withParentBackdrop = try makeItem([
            "Id": "ep-pthumb-priority",
            "Name": "item-pthumb-priority",
            "Type": "Episode",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1"]
        ])

        let priorityURL = try XCTUnwrap(VeleImageURLs.cardURL(for: withParentBackdrop, client: client))
        XCTAssertTrue(priorityURL.path.hasSuffix("/Items/series-1/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: priorityURL), "parentT1")
        assertHasTag(priorityURL, context: "parent thumb priority")
    }

    func testCardURLFallsBackToParentBackdropFirstTag() throws {
        let client = makeClient()
        let onlyParentBackdrop = try makeItem([
            "Id": "ep-pbd",
            "Name": "item-pbd",
            "Type": "Episode",
            "SeriesId": "series-1",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1", "parentB2"]
        ])

        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: onlyParentBackdrop, client: client))
        XCTAssertTrue(url.path.hasSuffix("/Items/series-1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: url), "parentB1")
        assertHasTag(url, context: "parent backdrop only")
    }

    func testCardURLAndBackdropURLReturnNilWhenNoTagExists() throws {
        let client = makeClient()
        let bare = try makeItem([
            "Id": "movie-none",
            "Name": "item-none",
            "Type": "Movie"
        ])

        XCTAssertNil(VeleImageURLs.cardURL(for: bare, client: client))
        XCTAssertNil(VeleImageURLs.backdropURL(for: bare, client: client))
        XCTAssertNil(VeleImageURLs.thumbURL(for: bare, client: client))
        XCTAssertNil(VeleImageURLs.imageURL(for: bare, type: "Primary", client: client))
        XCTAssertNil(VeleImageURLs.imageURL(for: bare, type: "Backdrop", client: client))
        XCTAssertNil(VeleImageURLs.imageURL(for: bare, type: "Thumb", client: client))
    }

    // MARK: - Backdrop URL fallback order

    func testBackdropURLFallbackOrder() throws {
        let client = makeClient()

        // 1. Own Backdrop beats ParentBackdrop and ParentThumb
        let own = try makeItem([
            "Id": "m-bd-own",
            "Name": "item-bd-own",
            "Type": "Movie",
            "BackdropImageTags": ["ownB1", "ownB2"],
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1"],
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1"
        ])
        let ownURL = try XCTUnwrap(VeleImageURLs.backdropURL(for: own, client: client))
        XCTAssertTrue(ownURL.path.hasSuffix("/Items/m-bd-own/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: ownURL), "ownB1")

        // 2. ParentBackdrop beats ParentThumb
        let parentBackdrop = try makeItem([
            "Id": "ep-bd-parent",
            "Name": "item-bd-parent",
            "Type": "Episode",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1", "parentB2"],
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1"
        ])
        let pbURL = try XCTUnwrap(VeleImageURLs.backdropURL(for: parentBackdrop, client: client))
        XCTAssertTrue(pbURL.path.hasSuffix("/Items/series-1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: pbURL), "parentB1")

        // 3. ParentThumb when neither own Backdrop nor ParentBackdrop exists
        let parentThumb = try makeItem([
            "Id": "ep-bd-thumb",
            "Name": "item-bd-thumb",
            "Type": "Episode",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1"
        ])
        let ptURL = try XCTUnwrap(VeleImageURLs.backdropURL(for: parentThumb, client: client))
        XCTAssertTrue(ptURL.path.hasSuffix("/Items/series-1/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: ptURL), "parentT1")

        // 4. Nil when only Primary / SeriesPrimaryImageTag exists (no backdrop or parent thumb)
        let primaryOnly = try makeItem([
            "Id": "ep-bd-nil",
            "Name": "item-bd-nil",
            "Type": "Episode",
            "SeriesId": "series-1",
            "ImageTags": ["Primary": "ownP1"],
            "SeriesPrimaryImageTag": "seriesP1"
        ])
        XCTAssertNil(VeleImageURLs.backdropURL(for: primaryOnly, client: client))
    }

    // MARK: - Property-style check: no produced URL lacks tag=

    func testNoProducedURLOmitsTagParameter() throws {
        let client = makeClient()
        var items: [VeleItem] = []

        // Exhaustive 2^9 matrix over presence/absence of every image-related field
        let bitCount = 9
        for mask in 0..<(1 << bitCount) {
            var json: [String: Any] = [
                "Id": "item-\(mask)",
                "Name": "item-\(mask)",
                "Type": (mask & 1) == 0 ? "Episode" : "Movie"
            ]
            var imageTags: [String: String] = [:]
            if (mask & (1 << 0)) != 0 { imageTags["Primary"] = "p-\(mask)" }
            if (mask & (1 << 1)) != 0 { imageTags["Thumb"] = "t-\(mask)" }
            if !imageTags.isEmpty { json["ImageTags"] = imageTags }
            if (mask & (1 << 2)) != 0 { json["BackdropImageTags"] = ["b-\(mask)"] }
            if (mask & (1 << 3)) != 0 { json["SeriesId"] = "s-\(mask)" }
            if (mask & (1 << 4)) != 0 { json["SeriesPrimaryImageTag"] = "sp-\(mask)" }
            if (mask & (1 << 5)) != 0 { json["ParentThumbItemId"] = "pt-id-\(mask)" }
            if (mask & (1 << 6)) != 0 { json["ParentThumbImageTag"] = "pt-\(mask)" }
            if (mask & (1 << 7)) != 0 { json["ParentBackdropItemId"] = "pb-id-\(mask)" }
            if (mask & (1 << 8)) != 0 { json["ParentBackdropImageTags"] = ["pb-\(mask)"] }
            items.append(try makeItem(json))
        }

        // Targeted edge cases with empty strings and empty arrays
        let edgePayloads: [[String: Any]] = [
            ["Id": "edge-1", "Name": "item-e1", "Type": "Movie", "ImageTags": ["Primary": "", "Thumb": ""], "BackdropImageTags": [""]],
            ["Id": "edge-2", "Name": "item-e2", "Type": "Episode", "SeriesId": "", "SeriesPrimaryImageTag": "sp1"],
            ["Id": "edge-3", "Name": "item-e3", "Type": "Episode", "SeriesId": "s1", "SeriesPrimaryImageTag": ""],
            ["Id": "edge-4", "Name": "item-e4", "Type": "Episode", "ParentThumbItemId": "", "ParentThumbImageTag": "pt1"],
            ["Id": "edge-5", "Name": "item-e5", "Type": "Episode", "ParentThumbItemId": "s1", "ParentThumbImageTag": ""],
            ["Id": "edge-6", "Name": "item-e6", "Type": "Episode", "ParentBackdropItemId": "", "ParentBackdropImageTags": ["pb1"]],
            ["Id": "edge-7", "Name": "item-e7", "Type": "Episode", "ParentBackdropItemId": "s1", "ParentBackdropImageTags": [""]],
            ["Id": "edge-8", "Name": "item-e8", "Type": "Episode", "ParentBackdropItemId": "s1", "ParentBackdropImageTags": [] as [String]]
        ]
        for payload in edgePayloads {
            items.append(try makeItem(payload))
        }

        var violations: [String] = []
        let checks: [(String, (VeleItem) -> URL?)] = [
            ("cardURL", { VeleImageURLs.cardURL(for: $0, client: client) }),
            ("backdropURL", { VeleImageURLs.backdropURL(for: $0, client: client) }),
            ("thumbURL", { VeleImageURLs.thumbURL(for: $0, client: client) }),
            ("imageURL(Primary)", { VeleImageURLs.imageURL(for: $0, type: "Primary", client: client) }),
            ("imageURL(Backdrop)", { VeleImageURLs.imageURL(for: $0, type: "Backdrop", client: client) }),
            ("imageURL(Thumb)", { VeleImageURLs.imageURL(for: $0, type: "Thumb", client: client) }),
            ("imageURL(Logo)", { VeleImageURLs.imageURL(for: $0, type: "Logo", client: client) }),
        ]

        for item in items {
            for (label, produce) in checks {
                guard let url = produce(item) else { continue }
                let tag = tagQueryValue(from: url)
                let hasValidTag = (tag.map { !$0.isEmpty } ?? false) && url.absoluteString.contains("tag=")
                let hasValidPath = !url.path.contains("/Items//Images/")
                if !hasValidTag || !hasValidPath {
                    violations.append("\(label) \(item.id): \(url.path)?\(url.query ?? "")")
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Found \(violations.count) untagged/invalid URLs; first: \(violations.first ?? "")"
        )
    }

    // MARK: - Backward-compatible decoding & cache roundtrip (A3)

    func testDecodingLegacyCachedItemJSONWithoutNewFieldsStillWorks() throws {
        let legacyJSON = """
        {
            "id": "legacy-1",
            "name": "item-legacy",
            "type": "Episode",
            "seriesId": "s1",
            "seriesName": "series-1",
            "parentIndexNumber": 1,
            "indexNumber": 2,
            "primaryTag": "pLegacy",
            "backdropTag": "bLegacy",
            "parentThumbItemId": "s1",
            "parentThumbTag": "ptLegacy"
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(VeleItem.self, from: data)
        XCTAssertEqual(decoded.id, "legacy-1")
        XCTAssertEqual(decoded.name, "item-legacy")
        XCTAssertEqual(decoded.type, "Episode")
        XCTAssertEqual(decoded.seriesId, "s1")
        XCTAssertEqual(decoded.primaryTag, "pLegacy")
        XCTAssertEqual(decoded.backdropTag, "bLegacy")
        XCTAssertEqual(decoded.parentThumbItemId, "s1")
        XCTAssertEqual(decoded.parentThumbTag, "ptLegacy")
        XCTAssertNil(decoded.seriesPrimaryImageTag)
        XCTAssertNil(decoded.parentBackdropItemId)
        XCTAssertNil(decoded.parentBackdropTag)

        // Server JSON without the new fields also decodes cleanly
        let serverItem = try makeItem([
            "Id": "server-legacy",
            "Name": "item-server-legacy",
            "Type": "Movie",
            "ImageTags": ["Primary": "pOld"]
        ])
        XCTAssertEqual(serverItem.id, "server-legacy")
        XCTAssertEqual(serverItem.primaryTag, "pOld")
        XCTAssertNil(serverItem.seriesPrimaryImageTag)
        XCTAssertNil(serverItem.parentBackdropItemId)
        XCTAssertNil(serverItem.parentBackdropTag)
    }

    func testCodableRoundtripPreservesNewImageFallbackFields() throws {
        let client = makeClient()
        let seriesEpisode = try makeItem([
            "Id": "ep-rt-series",
            "Name": "item-rt-series",
            "Type": "Episode",
            "SeriesId": "s1",
            "SeriesPrimaryImageTag": "sp-rt"
        ])
        let encodedSeries = try JSONEncoder().encode(seriesEpisode)
        let decodedSeries = try JSONDecoder().decode(VeleItem.self, from: encodedSeries)
        XCTAssertEqual(decodedSeries.seriesPrimaryImageTag, "sp-rt")
        let seriesCard = try XCTUnwrap(VeleImageURLs.cardURL(for: decodedSeries, client: client))
        XCTAssertTrue(seriesCard.path.hasSuffix("/Items/s1/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: seriesCard), "sp-rt")

        let backdropEpisode = try makeItem([
            "Id": "ep-rt-pb",
            "Name": "item-rt-pb",
            "Type": "Episode",
            "ParentBackdropItemId": "s2",
            "ParentBackdropImageTags": ["pb-rt-1", "pb-rt-2"]
        ])
        let encodedBackdrop = try JSONEncoder().encode(backdropEpisode)
        let decodedBackdrop = try JSONDecoder().decode(VeleItem.self, from: encodedBackdrop)
        XCTAssertEqual(decodedBackdrop.parentBackdropItemId, "s2")
        XCTAssertEqual(decodedBackdrop.parentBackdropTag, "pb-rt-1")
        let backdropCard = try XCTUnwrap(VeleImageURLs.cardURL(for: decodedBackdrop, client: client))
        XCTAssertTrue(backdropCard.path.hasSuffix("/Items/s2/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: backdropCard), "pb-rt-1")
    }

    // MARK: - Mock server integration (A4)

    func testMockServerImageFallbackItems() async throws {
        let session = try await MockServer.login()
        let client = MockServer.client(session: session)
        let latest = try await client.latest(parentId: "lib2", limit: 20)
        let byId = Dictionary(uniqueKeysWithValues: latest.map { ($0.id, $0) })

        let own = try XCTUnwrap(byId["m-own"])
        let ownCard = try XCTUnwrap(VeleImageURLs.cardURL(for: own, client: client))
        XCTAssertTrue(ownCard.path.hasSuffix("/Items/m-own/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: ownCard), "tagOwn")

        let seriesEp = try XCTUnwrap(byId["e2"])
        let seriesCard = try XCTUnwrap(VeleImageURLs.cardURL(for: seriesEp, client: client))
        XCTAssertTrue(seriesCard.path.hasSuffix("/Items/s1/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: seriesCard), "sp1")

        let pThumb = try XCTUnwrap(byId["e-pthumb"])
        let pThumbCard = try XCTUnwrap(VeleImageURLs.cardURL(for: pThumb, client: client))
        XCTAssertTrue(pThumbCard.path.hasSuffix("/Items/s1/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: pThumbCard), "pt2")

        let pBackdrop = try XCTUnwrap(byId["e-pbackdrop"])
        let pBackdropCard = try XCTUnwrap(VeleImageURLs.cardURL(for: pBackdrop, client: client))
        XCTAssertTrue(pBackdropCard.path.hasSuffix("/Items/s1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: pBackdropCard), "pb1")
        let pBackdropHero = try XCTUnwrap(VeleImageURLs.backdropURL(for: pBackdrop, client: client))
        XCTAssertTrue(pBackdropHero.path.hasSuffix("/Items/s1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: pBackdropHero), "pb1")

        let noTags = try XCTUnwrap(byId["m-notags"])
        XCTAssertNil(VeleImageURLs.cardURL(for: noTags, client: client))
        XCTAssertNil(VeleImageURLs.backdropURL(for: noTags, client: client))

        // Verify no item returned by mock server ever produces an untagged URL
        for item in latest {
            assertHasTag(VeleImageURLs.cardURL(for: item, client: client), context: "mock card \(item.id)")
            assertHasTag(VeleImageURLs.backdropURL(for: item, client: client), context: "mock backdrop \(item.id)")
            assertHasTag(VeleImageURLs.thumbURL(for: item, client: client), context: "mock thumb \(item.id)")
        }
    }
}
