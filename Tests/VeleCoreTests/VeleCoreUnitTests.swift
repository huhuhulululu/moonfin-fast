import Foundation
import XCTest
@testable import VeleCore

final class VeleCoreUnitTests: XCTestCase {
    private let sampleSession = VeleSession(
        serverURL: MockServer.baseURL.absoluteString,
        serverName: "fixture",
        serverId: "fixture",
        userId: "fixture",
        userName: "fixture",
        token: UUID().uuidString
    )

    func testAuthHeaderUsesVeleClientName() {
        let value = UUID().uuidString
        let header = veleAuthHeader(token: value, deviceId: MockServer.deviceId)
        XCTAssertTrue(header.contains("Client=\"Vele\""))
        XCTAssertTrue(header.contains("DeviceId=\"\(MockServer.deviceId)\""))
        XCTAssertTrue(header.contains("Token=\"\(value)\""))

        let anonHeader = veleAuthHeader(token: nil, deviceId: MockServer.deviceId)
        XCTAssertTrue(anonHeader.contains("Client=\"Vele\""))
        XCTAssertFalse(anonHeader.contains("Token="))
    }

    func testCacheDirectoryUsesVeleBundleId() {
        XCTAssertEqual(VeleCache.shared.root.lastPathComponent, "org.vele.app")
    }

    func testLateWaiterCannotRemoveImageRetry() async {
        let downloads = InFlightDownloads<Int?>()
        let key = "image"
        let first = downloads.task(for: key) { nil }
        let waiter = downloads.task(for: key) { 1 }
        XCTAssertEqual(first, waiter)

        let failed = await first.value
        XCTAssertNil(failed)
        downloads.finish(first, for: key)

        // Hold the retry open until the last waiter for the failed task resumes.
        let (stream, gate) = AsyncStream<Int>.makeStream()
        let retry = downloads.task(for: key) {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        XCTAssertNotEqual(first, retry)
        _ = await waiter.value
        downloads.finish(waiter, for: key)
        let joined = downloads.task(for: key) { 2 }
        XCTAssertEqual(joined, retry)

        gate.yield(3)
        gate.finish()
        let result = await joined.value
        XCTAssertEqual(result, 3)
        downloads.finish(joined, for: key)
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

        let sessionData = try JSONEncoder().encode(sampleSession)
        legacy.set(MockServer.deviceId, forKey: veleLegacyDeviceIdKey)
        legacy.set(sessionData, forKey: veleLegacySessionKey)

        let deviceId = veleDeviceId(defaults: target, legacyDomain: legacyDomain)
        XCTAssertTrue(deviceId == MockServer.deviceId)
        XCTAssertTrue(target.string(forKey: veleDeviceIdKey) == deviceId)
        let migratedData = target.data(forKey: veleSessionKey)
        XCTAssertNotNil(migratedData)
        let decoded = try migratedData.map { try JSONDecoder().decode(VeleSession.self, from: $0) }
        XCTAssertTrue(decoded == sampleSession)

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

        target.set(MockServer.deviceId, forKey: veleDeviceIdKey)
        legacy.set(UUID().uuidString, forKey: veleLegacyDeviceIdKey)

        veleMigrateLegacyDefaults(to: target, legacyDomain: legacyDomain)
        XCTAssertTrue(target.string(forKey: veleDeviceIdKey) == MockServer.deviceId)
    }

    func testImageURLSelection() {
        let client = MockServer.client(session: sampleSession)

        let movie = VeleItem(
            id: "m1",
            name: "item-1",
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
            name: "item-2",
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
        let session = try await MockServer.login()
        let client = MockServer.client(session: session)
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
