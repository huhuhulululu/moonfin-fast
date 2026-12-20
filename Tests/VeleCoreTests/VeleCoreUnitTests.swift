import Foundation
import XCTest
@testable import VeleCore

final class VeleCoreUnitTests: XCTestCase {
    private var baseURL: URL {
        let port = ProcessInfo.processInfo.environment["VELE_MOCK_PORT"] ?? "18096"
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func testAuthHeaderUsesVeleClientName() {
        let header = veleAuthHeader(token: "tok-test", deviceId: "dev-1")
        XCTAssertTrue(header.contains("Client=\"Vele\""))
        XCTAssertTrue(header.contains("DeviceId=\"dev-1\""))
        XCTAssertTrue(header.contains("Token=\"tok-test\""))

        let anonHeader = veleAuthHeader(token: nil, deviceId: "dev-1")
        XCTAssertTrue(anonHeader.contains("Client=\"Vele\""))
        XCTAssertFalse(anonHeader.contains("Token="))
    }

    func testCacheDirectoryUsesVeleBundleId() {
        XCTAssertEqual(VeleCache.shared.root.lastPathComponent, "org.vele.app")
    }

    func testLegacyDefaultsMigrationOneTime() throws {
        let suffix = UUID().uuidString
        let targetSuite = "org.vele.test.target.\(suffix)"
        let legacyDomain = "org.vele.test.legacy.\(suffix)"
        guard let target = UserDefaults(suiteName: targetSuite),
              let legacy = UserDefaults(suiteName: legacyDomain) else {
            XCTFail("failed to create test UserDefaults suites")
            return
        }
        defer {
            target.removePersistentDomain(forName: targetSuite)
            legacy.removePersistentDomain(forName: legacyDomain)
        }

        let sampleSession = VeleSession(
            serverURL: "http://127.0.0.1:8096",
            serverName: "TestServer",
            serverId: "srv-test",
            userId: "u-test",
            userName: "tester",
            token: "tok-test"
        )
        let sessionData = try JSONEncoder().encode(sampleSession)
        legacy.set("legacy-dev-42", forKey: veleLegacyDeviceIdKey)
        legacy.set(sessionData, forKey: veleLegacySessionKey)

        veleMigrateLegacyDefaults(to: target, legacyDomain: legacyDomain)
        XCTAssertEqual(target.string(forKey: veleDeviceIdKey), "legacy-dev-42")
        let migratedData = target.data(forKey: veleSessionKey)
        XCTAssertNotNil(migratedData)
        let decoded = try migratedData.map { try JSONDecoder().decode(VeleSession.self, from: $0) }
        XCTAssertEqual(decoded, sampleSession)

        // Removing session (logout) must not resurrect legacy session on next launch
        target.removeObject(forKey: veleSessionKey)
        veleMigrateLegacyDefaults(to: target, legacyDomain: legacyDomain)
        XCTAssertNil(target.data(forKey: veleSessionKey))
    }

    func testLegacyDefaultsMigrationPreservesExistingValues() throws {
        let suffix = UUID().uuidString
        let targetSuite = "org.vele.test.target2.\(suffix)"
        let legacyDomain = "org.vele.test.legacy2.\(suffix)"
        guard let target = UserDefaults(suiteName: targetSuite),
              let legacy = UserDefaults(suiteName: legacyDomain) else {
            XCTFail("failed to create test UserDefaults suites")
            return
        }
        defer {
            target.removePersistentDomain(forName: targetSuite)
            legacy.removePersistentDomain(forName: legacyDomain)
        }

        target.set("existing-dev", forKey: veleDeviceIdKey)
        legacy.set("legacy-dev-99", forKey: veleLegacyDeviceIdKey)

        veleMigrateLegacyDefaults(to: target, legacyDomain: legacyDomain)
        XCTAssertEqual(target.string(forKey: veleDeviceIdKey), "existing-dev")
    }

    func testImageURLSelection() {
        let session = VeleSession(
            serverURL: "http://127.0.0.1:8096",
            serverName: "TestServer",
            serverId: "srv1",
            userId: "u1",
            userName: "tester",
            token: "tok123"
        )
        let client = VeleClient(baseURL: URL(string: "http://127.0.0.1:8096")!, session: session)

        let movie = VeleItem(
            id: "m1",
            name: "Sample Movie",
            type: "Movie",
            primaryTag: "pTag",
            backdropTag: "bTag"
        )
        let cardURL = VeleImageURLs.cardURL(for: movie, client: client)
        XCTAssertEqual(cardURL?.absoluteString.contains("/Items/m1/Images/Primary"), true)
        XCTAssertEqual(cardURL?.absoluteString.contains("tag=pTag"), true)
        XCTAssertEqual(cardURL?.absoluteString.contains("maxWidth=320"), true)

        let backdropURL = VeleImageURLs.backdropURL(for: movie, client: client)
        XCTAssertEqual(backdropURL?.absoluteString.contains("/Items/m1/Images/Backdrop"), true)
        XCTAssertEqual(backdropURL?.absoluteString.contains("tag=bTag"), true)
        XCTAssertEqual(backdropURL?.absoluteString.contains("maxWidth=1200"), true)

        let episode = VeleItem(
            id: "e1",
            name: "Episode 1",
            type: "Episode",
            parentThumbItemId: "s1",
            parentThumbTag: "pt1"
        )
        let epCard = VeleImageURLs.cardURL(for: episode, client: client)
        XCTAssertEqual(epCard?.absoluteString.contains("/Items/s1/Images/Thumb"), true)
        XCTAssertEqual(epCard?.absoluteString.contains("tag=pt1"), true)
        XCTAssertEqual(epCard?.absoluteString.contains("maxWidth=400"), true)

        let epBackdrop = VeleImageURLs.backdropURL(for: episode, client: client)
        XCTAssertEqual(epBackdrop?.absoluteString.contains("/Items/s1/Images/Thumb"), true)
        XCTAssertEqual(epBackdrop?.absoluteString.contains("maxWidth=600"), true)

        let epThumb = VeleImageURLs.thumbURL(for: episode, maxWidth: 320, client: client)
        XCTAssertEqual(epThumb?.absoluteString.contains("/Items/s1/Images/Thumb"), true)
        XCTAssertEqual(epThumb?.absoluteString.contains("maxWidth=320"), true)
    }

    func testHomeLoaderBuildsSpecsAndLoadsConcurrently() async throws {
        let session = try await VeleClient.login(baseURL: baseURL, username: "alice", password: "secret")
        let client = VeleClient(baseURL: baseURL, session: session)
        let views = try await client.views()
        let specs = VeleHomeLoader.rowSpecs(client: client, libraries: views)
        // resume + nextup + movies + tvshows (music excluded)
        XCTAssertEqual(specs.map(\.id), ["resume", "nextup", "latest-lib1", "latest-lib2"])

        let collector = RowCollector()
        await VeleHomeLoader.loadRows(specs: specs, maxConcurrency: 6) { row in
            await collector.append(row)
        }
        let ids = await collector.ids()
        XCTAssertEqual(Set(ids), Set(["resume", "nextup", "latest-lib1", "latest-lib2"]))
    }
}

private actor RowCollector {
    private var rows: [VeleRowResult] = []
    func append(_ row: VeleRowResult) { rows.append(row) }
    func ids() -> [String] { rows.map(\.id) }
}
