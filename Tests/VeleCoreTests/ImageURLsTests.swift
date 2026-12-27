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

    private func hasTagParameter(in url: URL) -> Bool {
        guard let tag = tagQueryValue(from: url),
              !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return url.absoluteString.contains("tag=")
    }

    private func hasEmptyOrBlankItemId(in url: URL) -> Bool {
        let path = url.path
        guard let itemsRange = path.range(of: "/Items/"),
              let imagesRange = path.range(of: "/Images/", range: itemsRange.upperBound..<path.endIndex) else {
            return false
        }
        let itemIdSegment = String(path[itemsRange.upperBound..<imagesRange.lowerBound])
        return itemIdSegment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func formatFailureMessage(
        reason: String,
        itemId: String,
        branch: String,
        tagPresent: Bool
    ) -> String {
        "\(reason) (item=\(itemId), branch=\(branch), tagPresent=\(tagPresent))"
    }

    private func urlTagFailure(for url: URL, itemId: String, branch: String) -> String? {
        let tagPresent = hasTagParameter(in: url)
        if !tagPresent {
            return formatFailureMessage(
                reason: "Produced URL lacks tag parameter",
                itemId: itemId,
                branch: branch,
                tagPresent: false
            )
        }
        if hasEmptyOrBlankItemId(in: url) {
            return formatFailureMessage(
                reason: "Produced URL has empty itemId",
                itemId: itemId,
                branch: branch,
                tagPresent: true
            )
        }
        return nil
    }

    private func unexpectedURLFailure(for url: URL, itemId: String, branch: String) -> String {
        formatFailureMessage(
            reason: "Expected nil URL",
            itemId: itemId,
            branch: branch,
            tagPresent: hasTagParameter(in: url)
        )
    }

    private func propertyFailureMessage(violations: [String]) -> String {
        "Found \(violations.count) untagged/invalid URLs; first: \(violations.first ?? "none")"
    }

    private func assertHasTag(
        _ url: URL?,
        itemId: String,
        branch: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let url else { return }
        if let failure = urlTagFailure(for: url, itemId: itemId, branch: branch) {
            XCTFail(failure, file: file, line: line)
        }
    }

    private func assertNilURL(
        _ url: URL?,
        itemId: String,
        branch: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if let url {
            XCTFail(unexpectedURLFailure(for: url, itemId: itemId, branch: branch), file: file, line: line)
        }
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
        assertHasTag(url, itemId: item.id, branch: "cardURL/own-primary")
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
        assertHasTag(url, itemId: onlySeries.id, branch: "cardURL/series-primary")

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
        assertHasTag(priorityURL, itemId: withParents.id, branch: "cardURL/series-primary-priority")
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
        assertHasTag(url, itemId: onlyParentThumb.id, branch: "cardURL/parent-thumb")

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
        assertHasTag(priorityURL, itemId: withParentBackdrop.id, branch: "cardURL/parent-thumb-priority")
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
        assertHasTag(url, itemId: onlyParentBackdrop.id, branch: "cardURL/parent-backdrop")
    }

    func testCardURLAndBackdropURLReturnNilWhenNoTagExists() throws {
        let client = makeClient()
        let bare = try makeItem([
            "Id": "movie-none",
            "Name": "item-none",
            "Type": "Movie"
        ])

        assertNilURL(VeleImageURLs.cardURL(for: bare, client: client), itemId: bare.id, branch: "cardURL/none")
        assertNilURL(VeleImageURLs.backdropURL(for: bare, client: client), itemId: bare.id, branch: "backdropURL/none")
        assertNilURL(VeleImageURLs.thumbURL(for: bare, client: client), itemId: bare.id, branch: "thumbURL/none")
        assertNilURL(VeleImageURLs.imageURL(for: bare, type: "Primary", client: client), itemId: bare.id, branch: "imageURL(Primary)/none")
        assertNilURL(VeleImageURLs.imageURL(for: bare, type: "Backdrop", client: client), itemId: bare.id, branch: "imageURL(Backdrop)/none")
        assertNilURL(VeleImageURLs.imageURL(for: bare, type: "Thumb", client: client), itemId: bare.id, branch: "imageURL(Thumb)/none")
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
        assertNilURL(VeleImageURLs.backdropURL(for: primaryOnly, client: client), itemId: primaryOnly.id, branch: "backdropURL/none")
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
            ["Id": "edge-8", "Name": "item-e8", "Type": "Episode", "ParentBackdropItemId": "s1", "ParentBackdropImageTags": [] as [String]],
            ["Id": "   ", "Name": "item-ws-id", "Type": "Movie", "ImageTags": ["Primary": "p1", "Thumb": "t1"], "BackdropImageTags": ["b1"]],
            ["Id": "edge-ws-1", "Name": "item-ws-1", "Type": "Movie", "ImageTags": ["Primary": "   ", "Thumb": "\t\n"], "BackdropImageTags": [" \t "]],
            ["Id": "edge-ws-2", "Name": "item-ws-2", "Type": "Episode", "SeriesId": "   ", "SeriesPrimaryImageTag": "sp1"],
            ["Id": "edge-ws-3", "Name": "item-ws-3", "Type": "Episode", "SeriesId": "s1", "SeriesPrimaryImageTag": " \t\n "],
            ["Id": "edge-ws-4", "Name": "item-ws-4", "Type": "Episode", "ParentThumbItemId": "\t ", "ParentThumbImageTag": "pt1"],
            ["Id": "edge-ws-5", "Name": "item-ws-5", "Type": "Episode", "ParentThumbItemId": "s1", "ParentThumbImageTag": "   "],
            ["Id": "edge-ws-6", "Name": "item-ws-6", "Type": "Episode", "ParentBackdropItemId": " \n ", "ParentBackdropImageTags": ["pb1"]],
            ["Id": "edge-ws-7", "Name": "item-ws-7", "Type": "Episode", "ParentBackdropItemId": "s1", "ParentBackdropImageTags": ["   "]]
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
            for (branch, produce) in checks {
                guard let url = produce(item) else { continue }
                if let failure = urlTagFailure(for: url, itemId: item.id, branch: branch) {
                    violations.append(failure)
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            propertyFailureMessage(violations: violations)
        )
    }

    func testFailureMessagesOmitServerURLAndToken() throws {
        let client = makeClient()
        let baseURLString = MockServer.baseURL.absoluteString
        let token = sampleSession.token

        let untaggedURL = try XCTUnwrap(
            client.imageURL(itemId: "ep-untagged", type: "Primary", tag: nil, maxWidth: 320)
        )
        XCTAssertTrue(untaggedURL.absoluteString.contains(baseURLString), "Fixture URL should include mock base URL")
        XCTAssertTrue(untaggedURL.absoluteString.contains(token), "Fixture URL should include session token")

        var emptyTagComponents = try XCTUnwrap(URLComponents(url: untaggedURL, resolvingAgainstBaseURL: false))
        emptyTagComponents.queryItems = (emptyTagComponents.queryItems ?? []) + [URLQueryItem(name: "tag", value: "")]
        let emptyTagURL = try XCTUnwrap(emptyTagComponents.url)

        let emptyIdURL = try XCTUnwrap(
            client.imageURL(itemId: "", type: "Primary", tag: "tag-1", maxWidth: 320)
        )

        let untaggedMsg = try XCTUnwrap(
            urlTagFailure(for: untaggedURL, itemId: "ep-untagged", branch: "cardURL/series-primary")
        )
        let emptyTagMsg = try XCTUnwrap(
            urlTagFailure(for: emptyTagURL, itemId: "ep-empty-tag", branch: "cardURL/own-primary")
        )
        let emptyIdMsg = try XCTUnwrap(
            urlTagFailure(for: emptyIdURL, itemId: "ep-empty-id", branch: "cardURL/parent-thumb")
        )
        let unexpectedNilMsg = unexpectedURLFailure(
            for: untaggedURL,
            itemId: "movie-none",
            branch: "cardURL/none"
        )
        let propertyMsg = propertyFailureMessage(violations: [untaggedMsg, emptyTagMsg])

        let cases: [(message: String, sourceURL: URL, itemId: String, branch: String, tagPresent: Bool)] = [
            (untaggedMsg, untaggedURL, "ep-untagged", "cardURL/series-primary", false),
            (emptyTagMsg, emptyTagURL, "ep-empty-tag", "cardURL/own-primary", false),
            (emptyIdMsg, emptyIdURL, "ep-empty-id", "cardURL/parent-thumb", true),
            (unexpectedNilMsg, untaggedURL, "movie-none", "cardURL/none", false),
            (propertyMsg, untaggedURL, "ep-untagged", "cardURL/series-primary", false)
        ]

        for entry in cases {
            XCTAssertTrue(entry.message.contains("item=\(entry.itemId)"), "Failure message should include item id")
            XCTAssertTrue(entry.message.contains("branch=\(entry.branch)"), "Failure message should include branch")
            XCTAssertTrue(
                entry.message.contains("tagPresent=\(entry.tagPresent)"),
                "Failure message should report whether tag parameter was present"
            )
            XCTAssertFalse(entry.message.contains(baseURLString), "Failure message must not contain mock base URL")
            if let host = MockServer.baseURL.host, !host.isEmpty {
                XCTAssertFalse(entry.message.contains(host), "Failure message must not contain mock server host")
            }
            XCTAssertFalse(entry.message.contains(token), "Failure message must not contain session token")
            XCTAssertFalse(entry.message.contains("api_key"), "Failure message must not contain api_key")
            XCTAssertFalse(entry.message.contains(entry.sourceURL.absoluteString), "Failure message must not contain raw URL")
            if let query = entry.sourceURL.query, !query.isEmpty {
                XCTAssertFalse(entry.message.contains(query), "Failure message must not contain URL query")
            }
        }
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
        assertNilURL(VeleImageURLs.cardURL(for: noTags, client: client), itemId: noTags.id, branch: "mock/cardURL/none")
        assertNilURL(VeleImageURLs.backdropURL(for: noTags, client: client), itemId: noTags.id, branch: "mock/backdropURL/none")

        // Verify no item returned by mock server ever produces an untagged URL
        for item in latest {
            assertHasTag(VeleImageURLs.cardURL(for: item, client: client), itemId: item.id, branch: "mock/cardURL")
            assertHasTag(VeleImageURLs.backdropURL(for: item, client: client), itemId: item.id, branch: "mock/backdropURL")
            assertHasTag(VeleImageURLs.thumbURL(for: item, client: client), itemId: item.id, branch: "mock/thumbURL")
        }
    }

    // MARK: - Whitespace-only tags and item IDs across all fallback levels

    func testCardURLSkipsWhitespaceOnlyTagsAndIdsAtEveryFallbackLevel() throws {
        let client = makeClient()

        // Level 1 blank own primary tag -> falls back to level 2 (series primary)
        let blankOwnTag = try makeItem([
            "Id": "ep-ws-own-tag",
            "Name": "item-ws-own-tag",
            "Type": "Episode",
            "ImageTags": ["Primary": "   \t\n  "],
            "SeriesId": "series-1",
            "SeriesPrimaryImageTag": "seriesP1",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "parentT1",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1"]
        ])
        let fromBlankOwnTag = try XCTUnwrap(VeleImageURLs.cardURL(for: blankOwnTag, client: client))
        XCTAssertTrue(fromBlankOwnTag.path.hasSuffix("/Items/series-1/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: fromBlankOwnTag), "seriesP1")
        assertHasTag(fromBlankOwnTag, itemId: blankOwnTag.id, branch: "cardURL/blank-own-tag")

        // Level 1 blank own item id -> falls back to level 2 (series primary)
        let blankOwnId = VeleItem(
            id: "   ",
            name: "item-ws-own-id",
            type: "Episode",
            seriesId: "series-1",
            primaryTag: "ownP1",
            seriesPrimaryImageTag: "seriesP1"
        )
        let fromBlankOwnId = try XCTUnwrap(VeleImageURLs.cardURL(for: blankOwnId, client: client))
        XCTAssertTrue(fromBlankOwnId.path.hasSuffix("/Items/series-1/Images/Primary"))
        XCTAssertEqual(tagQueryValue(from: fromBlankOwnId), "seriesP1")
        assertHasTag(fromBlankOwnId, itemId: "blank-own-id", branch: "cardURL/blank-own-id")

        // Level 2 blank series primary tag -> falls back to level 3 (parent thumb)
        let blankSeriesTag = try makeItem([
            "Id": "ep-ws-series-tag",
            "Name": "item-ws-series-tag",
            "Type": "Episode",
            "ImageTags": ["Primary": "  "],
            "SeriesId": "series-1",
            "SeriesPrimaryImageTag": " \t ",
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2",
            "ParentBackdropItemId": "series-3",
            "ParentBackdropImageTags": ["parentB3"]
        ])
        let fromBlankSeriesTag = try XCTUnwrap(VeleImageURLs.cardURL(for: blankSeriesTag, client: client))
        XCTAssertTrue(fromBlankSeriesTag.path.hasSuffix("/Items/series-2/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: fromBlankSeriesTag), "parentT2")
        assertHasTag(fromBlankSeriesTag, itemId: blankSeriesTag.id, branch: "cardURL/blank-series-tag")

        // Level 2 blank series id -> falls back to level 3 (parent thumb)
        let blankSeriesId = try makeItem([
            "Id": "ep-ws-series-id",
            "Name": "item-ws-series-id",
            "Type": "Episode",
            "SeriesId": "\n\t  ",
            "SeriesPrimaryImageTag": "seriesP1",
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2"
        ])
        let fromBlankSeriesId = try XCTUnwrap(VeleImageURLs.cardURL(for: blankSeriesId, client: client))
        XCTAssertTrue(fromBlankSeriesId.path.hasSuffix("/Items/series-2/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: fromBlankSeriesId), "parentT2")
        assertHasTag(fromBlankSeriesId, itemId: blankSeriesId.id, branch: "cardURL/blank-series-id")

        // Level 3 blank parent thumb tag -> falls back to level 4 (parent backdrop)
        let blankParentThumbTag = try makeItem([
            "Id": "ep-ws-pthumb-tag",
            "Name": "item-ws-pthumb-tag",
            "Type": "Episode",
            "SeriesId": " ",
            "SeriesPrimaryImageTag": " ",
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "   ",
            "ParentBackdropItemId": "series-3",
            "ParentBackdropImageTags": ["parentB3"]
        ])
        let fromBlankPThumbTag = try XCTUnwrap(VeleImageURLs.cardURL(for: blankParentThumbTag, client: client))
        XCTAssertTrue(fromBlankPThumbTag.path.hasSuffix("/Items/series-3/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: fromBlankPThumbTag), "parentB3")
        assertHasTag(fromBlankPThumbTag, itemId: blankParentThumbTag.id, branch: "cardURL/blank-pthumb-tag")

        // Level 3 blank parent thumb id -> falls back to level 4 (parent backdrop)
        let blankParentThumbId = try makeItem([
            "Id": "ep-ws-pthumb-id",
            "Name": "item-ws-pthumb-id",
            "Type": "Episode",
            "ParentThumbItemId": "  \t ",
            "ParentThumbImageTag": "parentT2",
            "ParentBackdropItemId": "series-3",
            "ParentBackdropImageTags": ["parentB3"]
        ])
        let fromBlankPThumbId = try XCTUnwrap(VeleImageURLs.cardURL(for: blankParentThumbId, client: client))
        XCTAssertTrue(fromBlankPThumbId.path.hasSuffix("/Items/series-3/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: fromBlankPThumbId), "parentB3")
        assertHasTag(fromBlankPThumbId, itemId: blankParentThumbId.id, branch: "cardURL/blank-pthumb-id")

        // Level 4 blank parent backdrop tag or id -> returns nil
        let blankParentBackdropTag = try makeItem([
            "Id": "ep-ws-pbd-tag",
            "Name": "item-ws-pbd-tag",
            "Type": "Episode",
            "ParentBackdropItemId": "series-3",
            "ParentBackdropImageTags": ["   "]
        ])
        assertNilURL(
            VeleImageURLs.cardURL(for: blankParentBackdropTag, client: client),
            itemId: blankParentBackdropTag.id,
            branch: "cardURL/blank-pbd-tag"
        )

        let blankParentBackdropId = try makeItem([
            "Id": "ep-ws-pbd-id",
            "Name": "item-ws-pbd-id",
            "Type": "Episode",
            "ParentBackdropItemId": " \n ",
            "ParentBackdropImageTags": ["parentB3"]
        ])
        assertNilURL(
            VeleImageURLs.cardURL(for: blankParentBackdropId, client: client),
            itemId: blankParentBackdropId.id,
            branch: "cardURL/blank-pbd-id"
        )
    }

    func testBackdropAndThumbURLSkipWhitespaceOnlyTagsAndIdsAtEveryLevel() throws {
        let client = makeClient()

        // Backdrop level 1 blank own tag -> falls back to parent backdrop
        let blankOwnBackdropTag = try makeItem([
            "Id": "ep-bd-ws-1",
            "Name": "item-bd-ws-1",
            "Type": "Episode",
            "BackdropImageTags": ["   "],
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": ["parentB1"],
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2"
        ])
        let bdFromBlankOwnTag = try XCTUnwrap(VeleImageURLs.backdropURL(for: blankOwnBackdropTag, client: client))
        XCTAssertTrue(bdFromBlankOwnTag.path.hasSuffix("/Items/series-1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: bdFromBlankOwnTag), "parentB1")

        // Backdrop level 1 blank own id -> falls back to parent backdrop
        let blankOwnBackdropId = VeleItem(
            id: " \t ",
            name: "item-bd-ws-own-id",
            type: "Episode",
            backdropTag: "ownB1",
            parentBackdropItemId: "series-1",
            parentBackdropTag: "parentB1"
        )
        let bdFromBlankOwnId = try XCTUnwrap(VeleImageURLs.backdropURL(for: blankOwnBackdropId, client: client))
        XCTAssertTrue(bdFromBlankOwnId.path.hasSuffix("/Items/series-1/Images/Backdrop"))
        XCTAssertEqual(tagQueryValue(from: bdFromBlankOwnId), "parentB1")

        // Backdrop level 2 blank parent backdrop tag / id -> falls back to parent thumb
        let blankParentBackdropTag = try makeItem([
            "Id": "ep-bd-ws-2",
            "Name": "item-bd-ws-2",
            "Type": "Episode",
            "BackdropImageTags": ["\n"],
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": [" \t "],
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2"
        ])
        let bdFromBlankPBTag = try XCTUnwrap(VeleImageURLs.backdropURL(for: blankParentBackdropTag, client: client))
        XCTAssertTrue(bdFromBlankPBTag.path.hasSuffix("/Items/series-2/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: bdFromBlankPBTag), "parentT2")

        let blankParentBackdropId = try makeItem([
            "Id": "ep-bd-ws-3",
            "Name": "item-bd-ws-3",
            "Type": "Episode",
            "ParentBackdropItemId": "   ",
            "ParentBackdropImageTags": ["parentB1"],
            "ParentThumbItemId": "series-2",
            "ParentThumbImageTag": "parentT2"
        ])
        let bdFromBlankPBId = try XCTUnwrap(VeleImageURLs.backdropURL(for: blankParentBackdropId, client: client))
        XCTAssertTrue(bdFromBlankPBId.path.hasSuffix("/Items/series-2/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: bdFromBlankPBId), "parentT2")

        // Backdrop level 3 blank parent thumb -> nil
        let blankParentThumb = try makeItem([
            "Id": "ep-bd-ws-4",
            "Name": "item-bd-ws-4",
            "Type": "Episode",
            "ParentThumbItemId": "   ",
            "ParentThumbImageTag": "parentT2"
        ])
        assertNilURL(VeleImageURLs.backdropURL(for: blankParentThumb, client: client), itemId: blankParentThumb.id, branch: "backdropURL/blank-pthumb-id")

        // Thumb level 1 blank parent thumb id/tag -> falls back to own thumb
        let blankParentThumbForThumb = try makeItem([
            "Id": "ep-th-ws-1",
            "Name": "item-th-ws-1",
            "Type": "Episode",
            "ParentThumbItemId": "   ",
            "ParentThumbImageTag": "parentT1",
            "ImageTags": ["Thumb": "ownT1"]
        ])
        let thFallback1 = try XCTUnwrap(VeleImageURLs.thumbURL(for: blankParentThumbForThumb, client: client))
        XCTAssertTrue(thFallback1.path.hasSuffix("/Items/ep-th-ws-1/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: thFallback1), "ownT1")

        let blankParentThumbTagForThumb = try makeItem([
            "Id": "ep-th-ws-2",
            "Name": "item-th-ws-2",
            "Type": "Episode",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "\t\n ",
            "ImageTags": ["Thumb": "ownT2"]
        ])
        let thFallback2 = try XCTUnwrap(VeleImageURLs.thumbURL(for: blankParentThumbTagForThumb, client: client))
        XCTAssertTrue(thFallback2.path.hasSuffix("/Items/ep-th-ws-2/Images/Thumb"))
        XCTAssertEqual(tagQueryValue(from: thFallback2), "ownT2")

        // Thumb level 2 blank own thumb id/tag -> nil
        let blankOwnThumbTag = try makeItem([
            "Id": "ep-th-ws-3",
            "Name": "item-th-ws-3",
            "Type": "Episode",
            "ImageTags": ["Thumb": "   "]
        ])
        assertNilURL(VeleImageURLs.thumbURL(for: blankOwnThumbTag, client: client), itemId: blankOwnThumbTag.id, branch: "thumbURL/blank-own-tag")

        let blankOwnThumbId = VeleItem(
            id: "   ",
            name: "item-th-ws-4",
            type: "Episode",
            thumbTag: "ownT3"
        )
        assertNilURL(VeleImageURLs.thumbURL(for: blankOwnThumbId, client: client), itemId: "blank-own-thumb-id", branch: "thumbURL/blank-own-id")
    }

    func testAllBlankLevelsReturnNilAcrossAllImageURLHelpers() throws {
        let client = makeClient()
        let allBlank = VeleItem(
            id: "   \t ",
            name: "item-all-blank",
            type: "Episode",
            seriesId: "  ",
            primaryTag: " \n ",
            backdropTag: "\t",
            thumbTag: "   ",
            parentThumbItemId: " ",
            parentThumbTag: "  \t\n",
            seriesPrimaryImageTag: "   ",
            parentBackdropItemId: "\n ",
            parentBackdropTag: "  "
        )

        assertNilURL(VeleImageURLs.cardURL(for: allBlank, client: client), itemId: "all-blank", branch: "cardURL/all-blank")
        assertNilURL(VeleImageURLs.backdropURL(for: allBlank, client: client), itemId: "all-blank", branch: "backdropURL/all-blank")
        assertNilURL(VeleImageURLs.thumbURL(for: allBlank, client: client), itemId: "all-blank", branch: "thumbURL/all-blank")
        assertNilURL(VeleImageURLs.imageURL(for: allBlank, type: "Primary", client: client), itemId: "all-blank", branch: "imageURL(Primary)/all-blank")
        assertNilURL(VeleImageURLs.imageURL(for: allBlank, type: "Backdrop", client: client), itemId: "all-blank", branch: "imageURL(Backdrop)/all-blank")
        assertNilURL(VeleImageURLs.imageURL(for: allBlank, type: "Thumb", client: client), itemId: "all-blank", branch: "imageURL(Thumb)/all-blank")

        // Non-blank item id with blank tags across all levels also returns nil
        let validIdAllBlankTags = try makeItem([
            "Id": "ep-valid-id-blank-tags",
            "Name": "item-valid-id-blank-tags",
            "Type": "Episode",
            "SeriesId": "series-1",
            "ImageTags": ["Primary": "   ", "Thumb": "\t"],
            "BackdropImageTags": [" \n "],
            "SeriesPrimaryImageTag": "  ",
            "ParentThumbItemId": "series-1",
            "ParentThumbImageTag": "   ",
            "ParentBackdropItemId": "series-1",
            "ParentBackdropImageTags": [" \t "]
        ])
        assertNilURL(VeleImageURLs.cardURL(for: validIdAllBlankTags, client: client), itemId: validIdAllBlankTags.id, branch: "cardURL/all-blank-tags")
        assertNilURL(VeleImageURLs.backdropURL(for: validIdAllBlankTags, client: client), itemId: validIdAllBlankTags.id, branch: "backdropURL/all-blank-tags")
        assertNilURL(VeleImageURLs.thumbURL(for: validIdAllBlankTags, client: client), itemId: validIdAllBlankTags.id, branch: "thumbURL/all-blank-tags")
        assertNilURL(VeleImageURLs.imageURL(for: validIdAllBlankTags, type: "Primary", client: client), itemId: validIdAllBlankTags.id, branch: "imageURL(Primary)/all-blank-tags")
    }
}
