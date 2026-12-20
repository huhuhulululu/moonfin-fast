import Foundation
import XCTest
@testable import VeleCore

enum MockServer {
    static let deviceId = "fixture-\(UUID().uuidString)"
    private static let port = ProcessInfo.processInfo.environment["VELE_MOCK_PORT"].flatMap(UInt16.init)
    static let baseURL: URL = {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port.map(Int.init)
        return components.url!
    }()

    static func login(password: String = "valid") async throws -> VeleSession {
        _ = try XCTUnwrap(port, "Run with python3 Tests/run_core_tests.py")
        return try await VeleClient.login(baseURL: baseURL, username: "fixture", password: password, deviceId: deviceId)
    }

    static func client(session: VeleSession) -> VeleClient {
        VeleClient(baseURL: baseURL, session: session, deviceId: deviceId)
    }
}

final class VeleClientTests: XCTestCase {
    private func makeClient() async throws -> (VeleSession, VeleClient) {
        let session = try await MockServer.login()
        return (session, MockServer.client(session: session))
    }

    // Assertions 1-5: login rejection and session fields
    func testLoginRejectsBadPassword() async throws {
        do {
            _ = try await MockServer.login(password: "invalid")
            XCTFail("bad password should fail")
        } catch VeleError.http(401, _) {
            // Expected rejection
        }
    }

    func testLoginSessionFields() async throws {
        let session = try await MockServer.login()
        XCTAssertTrue(session.token == "accepted", "login token")
        XCTAssertEqual(session.userId, "fixture", "login userId")
        XCTAssertEqual(session.serverName, "MockJellyfin", "serverName from /System/Info/Public")
        XCTAssertEqual(session.serverId, "srv1", "serverId")
    }

    // Assertion 6: views collectionType
    func testViews() async throws {
        let (_, client) = try await makeClient()
        let views = try await client.views()
        XCTAssertEqual(views.count, 3)
        XCTAssertEqual(views.first?.collectionType, "movies", "views collectionType")
    }

    // Assertions 7-9: resume positionTicks, playedPercentage, image tags
    func testResume() async throws {
        let (_, client) = try await makeClient()
        let resume = try await client.resume(limit: 20)
        XCTAssertEqual(resume.count, 1)
        XCTAssertEqual(resume[0].positionTicks, 1234567890, "resume positionTicks")
        XCTAssertEqual(resume[0].playedPercentage, 42.5, "resume playedPercentage")
        XCTAssertEqual(resume[0].primaryTag, "tagA", "resume primary tag")
        XCTAssertEqual(resume[0].backdropTag, "bdA", "resume backdrop tag")
    }

    // Assertion 10: nextUp parentThumbItemId
    func testNextUp() async throws {
        let (_, client) = try await makeClient()
        let next = try await client.nextUp(limit: 20)
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next[0].parentThumbItemId, "s1", "nextup parentThumbItemId")
    }

    // Assertions 11-12: latest array form and Emby 4.x 404 fallback
    func testLatestAndEmbyFallback() async throws {
        let (_, client) = try await makeClient()
        let latest = try await client.latest(parentId: "lib1", limit: 20)
        XCTAssertEqual(latest.count, 1)
        XCTAssertEqual(latest[0].name, "item-2", "latest array form")

        let embyLatest = try await client.latest(parentId: "lib3", limit: 20)
        XCTAssertEqual(embyLatest.count, 1)
        XCTAssertEqual(embyLatest[0].name, "item-3", "emby latest fallback /Users/{id}/Items/Latest")
    }

    // Assertions 13-15: search, seasons, episodes
    func testSearchSeasonsAndEpisodes() async throws {
        let (_, client) = try await makeClient()
        let search = try await client.items(searchTerm: "query", limit: 60)
        XCTAssertEqual(search.count, 1)
        XCTAssertEqual(search[0].name, "item-query", "search items")

        let seasons = try await client.seasons(seriesId: "s1")
        XCTAssertEqual(seasons.count, 1)
        XCTAssertEqual(seasons[0].id, "se1", "seasons")

        let eps = try await client.episodes(seriesId: "s1", seasonId: "se1")
        XCTAssertEqual(eps.count, 1)
        XCTAssertEqual(eps[0].indexNumber, 1, "episodes")
    }

    // Assertions 16-20: playbackInfo, transcode URL, direct stream URL
    func testPlaybackInfoAndURLs() async throws {
        let (_, client) = try await makeClient()
        let info = try await client.playbackInfo(itemId: "m1")
        let src = (info["MediaSources"] as? [[String: Any]])?.first
        XCTAssertEqual(src?["Container"] as? String, "mkv", "playbackInfo container")

        let turl = client.playbackURL(
            itemId: "m1",
            mediaSourceId: "m1src",
            container: "mkv",
            supportsDirectPlay: false,
            transcodingURL: src?["TranscodingUrl"] as? String,
            playSessionId: "ps1"
        )
        XCTAssertEqual(turl?.absoluteString.contains("master.m3u8"), true, "transcode url path")
        XCTAssertEqual(turl?.absoluteString.contains("api_key=\(client.session.token)"), true, "transcode url api_key")

        let durl = client.playbackURL(
            itemId: "m2",
            mediaSourceId: "m2",
            container: "mp4",
            supportsDirectPlay: true,
            transcodingURL: nil,
            playSessionId: "ps2"
        )
        XCTAssertEqual(durl?.absoluteString.contains("/Videos/m2/stream"), true, "direct url path")
        XCTAssertEqual(durl?.absoluteString.contains("Static=true"), true, "direct url Static")
    }

    // Assertions 21-23: imageURL path, maxWidth, api_key
    func testImageURL() async throws {
        let (_, client) = try await makeClient()
        let img = client.imageURL(itemId: "m1", type: "Primary", tag: "tagA", maxWidth: 320)
        XCTAssertEqual(img?.absoluteString.contains("/Items/m1/Images/Primary"), true, "image url path")
        XCTAssertEqual(img?.absoluteString.contains("maxWidth=320"), true, "image url maxWidth")
        XCTAssertEqual(img?.absoluteString.contains("api_key=\(client.session.token)"), true, "image url api_key")
    }

    // Playback progress reporting endpoints
    func testPlaybackReporting() async throws {
        let (_, client) = try await makeClient()
        await client.reportStart(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 10)
        await client.reportProgress(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 20, isPaused: false)
        await client.reportStopped(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 30)
    }

    // Assertions 24-25: cache roundtrip and clear
    func testCacheRoundtripAndClear() async throws {
        let (session, client) = try await makeClient()
        let resume = try await client.resume(limit: 20)
        let rows = [VeleHomeRow(id: "resume", title: "继续观看", items: resume)]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = VeleCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        cache.saveHome(rows, session: session)
        let loaded = cache.loadHome(session: session)
        XCTAssertEqual(loaded?.first?.items.first?.id, "m1", "cache roundtrip")
        cache.clear(session: session)
        XCTAssertNil(cache.loadHome(session: session), "cache clear")
    }
}
