import Foundation
import XCTest
@testable import VeleCore

private final class ServerDirectorySummaryObserver: NSObject, XCTestObservation {
    var executedTests = 0
    var failureCount = 0

    func testCaseWillStart(_ testCase: XCTestCase) {
        guard testCase is ServerDirectoryTests else { return }
        executedTests += 1
    }

    func testCase(
        _ testCase: XCTestCase,
        didFailWithDescription description: String,
        inFile filePath: String?,
        atLine lineNumber: Int
    ) {
        guard testCase is ServerDirectoryTests else { return }
        failureCount += 1
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        print("TEST_SUMMARY tests=\(executedTests) failures=\(failureCount)")
        print("REQUEST none")
    }
}

final class ServerDirectoryTests: XCTestCase {
    private static let summaryObserver = ServerDirectorySummaryObserver()
    private static var didRegisterObserver = false

    override class func setUp() {
        super.setUp()
        if !didRegisterObserver {
            XCTestObservationCenter.shared.addTestObserver(summaryObserver)
            didRegisterObserver = true
        }
    }

    private func makeSession(
        serverURL: String,
        serverId: String,
        userId: String,
        token: String
    ) -> VeleSession {
        VeleSession(
            serverURL: serverURL,
            serverName: "fixture",
            serverId: serverId,
            userId: userId,
            userName: "fixture",
            token: token
        )
    }

    private func isolatedDefaultsSuite() -> UserDefaults {
        let name = "org.vele.test.serverDirectory.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else {
            XCTFail("failed to create UserDefaults suite")
            fatalError("failed to create UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
        }
        return defaults
    }

    private func tempStoreURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-server-directory-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("store.json")
    }

    func testStorageKeyEqualsVeleHashOfSeparatedFields() {
        let url = "http://origin-a"
        let serverId = "server-a"
        let userId = "user-a"
        let expected = veleHash("\(url)\u{1F}\(serverId)\u{1F}\(userId)")
        XCTAssertEqual(ServerScope.storageKey(serverURL: url, serverId: serverId, userId: userId), expected)
        // Negative: wrong field order must not match the canonical key.
        let wrongOrder = veleHash("\(serverId)\u{1F}\(url)\u{1F}\(userId)")
        XCTAssertNotEqual(ServerScope.storageKey(serverURL: url, serverId: serverId, userId: userId), wrongOrder)
    }

    func testSameUserIdDifferentServerIdAreDistinctScopes() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let url = "http://origin-a"
        let userId = "user-a"
        let sessionA = makeSession(serverURL: url, serverId: "server-a", userId: userId, token: "token-a")
        let sessionB = makeSession(serverURL: url, serverId: "server-b", userId: userId, token: "token-b")
        let scopeA = directory.importLegacySession(sessionA)
        let scopeB = directory.importLegacySession(sessionB)
        XCTAssertNotEqual(scopeA, scopeB)
        XCTAssertEqual(Set(directory.configuredScopes()), Set([scopeA, scopeB]))
    }

    func testSameUserIdDifferentServerURLAreDistinctScopes() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let serverId = "server-a"
        let userId = "user-a"
        let sessionA = makeSession(serverURL: "http://origin-a", serverId: serverId, userId: userId, token: "token-a")
        let sessionB = makeSession(serverURL: "http://origin-b", serverId: serverId, userId: userId, token: "token-b")
        let scopeA = directory.importLegacySession(sessionA)
        let scopeB = directory.importLegacySession(sessionB)
        XCTAssertNotEqual(scopeA, scopeB)
        XCTAssertEqual(directory.configuredScopes().count, 2)
    }

    func testDifferentUserIdsAreDistinctScopes() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let sessionA = makeSession(
            serverURL: "http://origin-a",
            serverId: "server-a",
            userId: "user-a",
            token: "token-a"
        )
        let sessionB = makeSession(
            serverURL: "http://origin-a",
            serverId: "server-a",
            userId: "user-b",
            token: "token-b"
        )
        let scopeA = directory.importLegacySession(sessionA)
        let scopeB = directory.importLegacySession(sessionB)
        XCTAssertNotEqual(scopeA, scopeB)
        XCTAssertEqual(directory.configuredScopes().count, 2)
    }

    func testSwitchToDoesNotRemoveOtherConfiguredSessions() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let scopeA = directory.importLegacySession(
            makeSession(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a", token: "token-a")
        )
        let scopeB = directory.importLegacySession(
            makeSession(serverURL: "http://origin-b", serverId: "server-b", userId: "user-b", token: "token-b")
        )
        let active = directory.switchTo(scope: scopeB)
        XCTAssertEqual(active.token, "token-b")
        XCTAssertEqual(Set(directory.configuredScopes()), Set([scopeA, scopeB]))
        let restoredA = directory.switchTo(scope: scopeA)
        XCTAssertEqual(restoredA.token, "token-a")
        XCTAssertEqual(Set(directory.configuredScopes()), Set([scopeA, scopeB]))
    }

    func testLogoutActiveRemovesOnlyActiveSession() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let scopeA = directory.importLegacySession(
            makeSession(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a", token: "token-a")
        )
        let scopeB = directory.importLegacySession(
            makeSession(serverURL: "http://origin-b", serverId: "server-b", userId: "user-b", token: "token-b")
        )
        _ = directory.switchTo(scope: scopeB)
        let loggedOut = directory.logoutActive()
        XCTAssertEqual(loggedOut, scopeB)
        XCTAssertEqual(directory.configuredScopes(), [scopeA])
        XCTAssertNil(directory.logoutActive())
    }

    func testReopenedDirectoryRestoresScopesAndActivePointer() {
        let defaults = isolatedDefaultsSuite()
        let scopeA = ServerScope(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a")
        let scopeB = ServerScope(serverURL: "http://origin-b", serverId: "server-b", userId: "user-b")
        let sessionA = makeSession(
            serverURL: scopeA.serverURL,
            serverId: scopeA.serverId,
            userId: scopeA.userId,
            token: "token-a"
        )
        let sessionB = makeSession(
            serverURL: scopeB.serverURL,
            serverId: scopeB.serverId,
            userId: scopeB.userId,
            token: "token-b"
        )
        let first = ServerDirectory(defaults: defaults)
        XCTAssertEqual(first.importLegacySession(sessionA), scopeA)
        XCTAssertEqual(first.importLegacySession(sessionB), scopeB)
        _ = first.switchTo(scope: scopeB)

        let second = ServerDirectory(defaults: defaults)
        XCTAssertEqual(Set(second.configuredScopes()), Set([scopeA, scopeB]))
        let loggedOut = second.logoutActive()
        XCTAssertEqual(loggedOut, scopeB)
        XCTAssertEqual(second.configuredScopes(), [scopeA])
        XCTAssertEqual(second.switchTo(scope: scopeA).token, "token-a")
    }

    func testFileStoreReopenPreservesSurvivingScopeAfterLogout() {
        let storeURL = tempStoreURL()
        let scopeA = ServerScope(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a")
        let scopeB = ServerScope(serverURL: "http://origin-b", serverId: "server-b", userId: "user-b")
        let first = ServerDirectory(storeFileURL: storeURL)
        _ = first.importLegacySession(
            makeSession(
                serverURL: scopeA.serverURL,
                serverId: scopeA.serverId,
                userId: scopeA.userId,
                token: "token-a"
            )
        )
        _ = first.importLegacySession(
            makeSession(
                serverURL: scopeB.serverURL,
                serverId: scopeB.serverId,
                userId: scopeB.userId,
                token: "token-b"
            )
        )
        _ = first.switchTo(scope: scopeB)

        let second = ServerDirectory(storeFileURL: storeURL)
        XCTAssertEqual(second.logoutActive(), scopeB)
        let third = ServerDirectory(storeFileURL: storeURL)
        XCTAssertEqual(third.configuredScopes(), [scopeA])
    }

    func testImportLegacySessionDoesNotOverwriteExistingScope() {
        let defaults = isolatedDefaultsSuite()
        let directory = ServerDirectory(defaults: defaults)
        let scope = directory.importLegacySession(
            makeSession(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a", token: "token-first")
        )
        _ = directory.importLegacySession(
            makeSession(serverURL: "http://origin-a", serverId: "server-a", userId: "user-a", token: "token-second")
        )
        XCTAssertEqual(directory.switchTo(scope: scope).token, "token-first")
    }
}