import Foundation
import XCTest
@testable import VeleCore

final class SideBySideDefaultsTests: XCTestCase {
    private func makeThrowAwayDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "org.vele.test.sidebyside.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeSampleSessionData(userId: String = "user-1", token: String = "tok-1") throws -> Data {
        let session = VeleSession(
            serverURL: "http://127.0.0.1:8096",
            serverName: "SyntheticServer",
            serverId: "srv-1",
            userId: userId,
            userName: "SyntheticUser",
            token: token
        )
        return try JSONEncoder().encode(session)
    }

    func testFirstStartCopiesSessionAndDeviceIdAndSetsMarker() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sessionData = try makeSampleSessionData()
        let deviceId = "device-\(UUID().uuidString)"
        let sources = [
            SideBySideDefaultsSource(
                domain: SideBySideDefaults.mainBundleId,
                sessionData: sessionData,
                deviceId: deviceId
            )
        ]

        XCTAssertTrue(SideBySideDefaults.shouldSeed(defaults: defaults, bundleId: "org.vele.app.next"))
        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: sources
        )

        XCTAssertEqual(defaults.data(forKey: veleSessionKey), sessionData)
        XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), deviceId)
        XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))
        XCTAssertFalse(SideBySideDefaults.shouldSeed(defaults: defaults, bundleId: "org.vele.app.next"))
    }

    func testFirstStartFallsBackAcrossMultipleSources() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let primarySession = try makeSampleSessionData(userId: "u-primary", token: "t-primary")
        let fallbackSession = try makeSampleSessionData(userId: "u-fallback", token: "t-fallback")
        let fallbackDevice = "device-fallback-\(UUID().uuidString)"

        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: [
                SideBySideDefaultsSource(
                    domain: SideBySideDefaults.mainBundleId,
                    sessionData: primarySession,
                    deviceId: ""
                ),
                SideBySideDefaultsSource(
                    domain: veleLegacyDefaultsDomain,
                    sessionData: fallbackSession,
                    deviceId: fallbackDevice
                ),
            ]
        )

        XCTAssertEqual(defaults.data(forKey: veleSessionKey), primarySession)
        XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), fallbackDevice)
        XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))
    }

    func testLogoutAndSecondStartDoesNotReseed() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sessionData = try makeSampleSessionData()
        let deviceId = "device-\(UUID().uuidString)"
        let sources = [
            SideBySideDefaultsSource(
                domain: SideBySideDefaults.mainBundleId,
                sessionData: sessionData,
                deviceId: deviceId
            )
        ]

        // First launch copies session and device ID.
        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: sources
        )
        XCTAssertEqual(defaults.data(forKey: veleSessionKey), sessionData)
        XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), deviceId)

        // User logs out in the side-by-side copy.
        defaults.removeObject(forKey: veleSessionKey)
        XCTAssertNil(defaults.data(forKey: veleSessionKey))

        // Second launch must not re-copy the session.
        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: sources
        )
        XCTAssertNil(defaults.data(forKey: veleSessionKey))
        XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), deviceId)
        XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))
    }

    func testNothingToCopyAtFirstSetsMarkerAndIgnoresLaterSources() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // First start has nothing available to copy.
        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: [
                SideBySideDefaultsSource(
                    domain: SideBySideDefaults.mainBundleId,
                    sessionData: nil,
                    deviceId: nil
                )
            ]
        )

        XCTAssertNil(defaults.data(forKey: veleSessionKey))
        XCTAssertNil(defaults.string(forKey: veleDeviceIdKey))
        XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))

        // Later start sees populated sources, but must still copy nothing.
        let laterSession = try makeSampleSessionData(userId: "u-later", token: "t-later")
        let laterDevice = "device-later-\(UUID().uuidString)"
        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: [
                SideBySideDefaultsSource(
                    domain: SideBySideDefaults.mainBundleId,
                    sessionData: laterSession,
                    deviceId: laterDevice
                )
            ]
        )

        XCTAssertNil(defaults.data(forKey: veleSessionKey))
        XCTAssertNil(defaults.string(forKey: veleDeviceIdKey))
    }

    func testPresentValuesAreNeverOverwritten() throws {
        // Case 1: both session and deviceId already present
        do {
            let (defaults, suiteName) = try makeThrowAwayDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let existingSession = try makeSampleSessionData(userId: "existing", token: "tok-existing")
            let existingDevice = "device-existing"
            let sourceSession = try makeSampleSessionData(userId: "source", token: "tok-source")
            let sourceDevice = "device-source"

            defaults.set(existingSession, forKey: veleSessionKey)
            defaults.set(existingDevice, forKey: veleDeviceIdKey)

            SideBySideDefaults.seedIfNeeded(
                defaults: defaults,
                bundleId: "org.vele.app.next",
                sources: [
                    SideBySideDefaultsSource(
                        domain: SideBySideDefaults.mainBundleId,
                        sessionData: sourceSession,
                        deviceId: sourceDevice
                    )
                ]
            )

            XCTAssertEqual(defaults.data(forKey: veleSessionKey), existingSession)
            XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), existingDevice)
            XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))

            // A later logout after present values stays logged out.
            defaults.removeObject(forKey: veleSessionKey)
            SideBySideDefaults.seedIfNeeded(
                defaults: defaults,
                bundleId: "org.vele.app.next",
                sources: [
                    SideBySideDefaultsSource(
                        domain: SideBySideDefaults.mainBundleId,
                        sessionData: sourceSession,
                        deviceId: sourceDevice
                    )
                ]
            )
            XCTAssertNil(defaults.data(forKey: veleSessionKey))
        }

        // Case 2: only session present -> fills missing deviceId without touching session
        do {
            let (defaults, suiteName) = try makeThrowAwayDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let existingSession = try makeSampleSessionData(userId: "existing", token: "tok-existing")
            let sourceSession = try makeSampleSessionData(userId: "source", token: "tok-source")
            let sourceDevice = "device-source"

            defaults.set(existingSession, forKey: veleSessionKey)

            SideBySideDefaults.seedIfNeeded(
                defaults: defaults,
                bundleId: "org.vele.app.next",
                sources: [
                    SideBySideDefaultsSource(
                        domain: SideBySideDefaults.mainBundleId,
                        sessionData: sourceSession,
                        deviceId: sourceDevice
                    )
                ]
            )

            XCTAssertEqual(defaults.data(forKey: veleSessionKey), existingSession)
            XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), sourceDevice)
            XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))
        }

        // Case 3: only deviceId present -> fills missing session without touching deviceId
        do {
            let (defaults, suiteName) = try makeThrowAwayDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let existingDevice = "device-existing"
            let sourceSession = try makeSampleSessionData(userId: "source", token: "tok-source")
            let sourceDevice = "device-source"

            defaults.set(existingDevice, forKey: veleDeviceIdKey)

            SideBySideDefaults.seedIfNeeded(
                defaults: defaults,
                bundleId: "org.vele.app.next",
                sources: [
                    SideBySideDefaultsSource(
                        domain: SideBySideDefaults.mainBundleId,
                        sessionData: sourceSession,
                        deviceId: sourceDevice
                    )
                ]
            )

            XCTAssertEqual(defaults.data(forKey: veleSessionKey), sourceSession)
            XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), existingDevice)
            XCTAssertTrue(defaults.bool(forKey: veleSideBySideSeededKey))
        }
    }

    func testMainAppNeverCopiesFromItself() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sessionData = try makeSampleSessionData()
        let deviceId = "device-\(UUID().uuidString)"

        XCTAssertFalse(SideBySideDefaults.shouldSeed(defaults: defaults, bundleId: "org.vele.app"))

        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app",
            sources: [
                SideBySideDefaultsSource(
                    domain: "org.vele.app",
                    sessionData: sessionData,
                    deviceId: deviceId
                ),
                SideBySideDefaultsSource(
                    domain: nil,
                    sessionData: sessionData,
                    deviceId: deviceId
                ),
            ]
        )

        XCTAssertNil(defaults.data(forKey: veleSessionKey))
        XCTAssertNil(defaults.string(forKey: veleDeviceIdKey))
        XCTAssertFalse(defaults.bool(forKey: veleSideBySideSeededKey))
    }

    func testSkipsSourceMatchingCurrentSideBySideBundleId() throws {
        let (defaults, suiteName) = try makeThrowAwayDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let selfSession = try makeSampleSessionData(userId: "self", token: "tok-self")
        let mainSession = try makeSampleSessionData(userId: "main", token: "tok-main")

        SideBySideDefaults.seedIfNeeded(
            defaults: defaults,
            bundleId: "org.vele.app.next",
            sources: [
                SideBySideDefaultsSource(
                    domain: "org.vele.app.next",
                    sessionData: selfSession,
                    deviceId: "device-self"
                ),
                SideBySideDefaultsSource(
                    domain: "org.vele.app",
                    sessionData: mainSession,
                    deviceId: "device-main"
                ),
            ]
        )

        XCTAssertEqual(defaults.data(forKey: veleSessionKey), mainSession)
        XCTAssertEqual(defaults.string(forKey: veleDeviceIdKey), "device-main")
    }
}
