import Foundation
import XCTest
@testable import Vele
@testable import VeleCore

final class HomeWindowSearchTests: XCTestCase {
    private enum SyntheticError: LocalizedError {
        case searchFailed

        var errorDescription: String? {
            "synthetic search failure"
        }
    }

    @MainActor
    private final class ControlledSearchBackend {
        private var continuations: [String: [CheckedContinuation<[VeleItem], Error>]] = [:]
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        private(set) var receivedQueries: [String] = []

        func search(_ query: String) async throws -> [VeleItem] {
            receivedQueries.append(query)
            return try await withCheckedThrowingContinuation { continuation in
                continuations[query, default: []].append(continuation)
                let pending = waiters.removeValue(forKey: query) ?? []
                for waiter in pending {
                    waiter.resume()
                }
            }
        }

        func waitUntilStarted(_ query: String) async {
            if !(continuations[query]?.isEmpty ?? true) {
                return
            }
            await withCheckedContinuation { continuation in
                waiters[query, default: []].append(continuation)
            }
        }

        func resume(_ query: String, with result: Result<[VeleItem], Error>) {
            guard var queue = continuations[query], !queue.isEmpty else {
                XCTFail("No pending search continuation for query: \(query)")
                return
            }
            let continuation = queue.removeFirst()
            continuations[query] = queue
            continuation.resume(with: result)
        }
    }

    private var savedMigrationDone: Any?
    private var savedSessionData: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedMigrationDone = defaults.object(forKey: veleMigrationDoneKey)
        savedSessionData = defaults.object(forKey: veleSessionKey)
        defaults.set(true, forKey: veleMigrationDoneKey)
        defaults.removeObject(forKey: veleSessionKey)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        if let savedMigrationDone {
            defaults.set(savedMigrationDone, forKey: veleMigrationDoneKey)
        } else {
            defaults.removeObject(forKey: veleMigrationDoneKey)
        }
        if let savedSessionData {
            defaults.set(savedSessionData, forKey: veleSessionKey)
        } else {
            defaults.removeObject(forKey: veleSessionKey)
        }
        super.tearDown()
    }

    private func syntheticSession(
        serverURL: String = "https://example.invalid/server-a",
        serverName: String = "Server A",
        serverId: String = "server-a",
        userId: String = "user-a",
        userName: String = "User A",
        token: String = "token-a"
    ) -> VeleSession {
        VeleSession(
            serverURL: serverURL,
            serverName: serverName,
            serverId: serverId,
            userId: userId,
            userName: userName,
            token: token
        )
    }

    private func syntheticItem(id: String, name: String) -> VeleItem {
        VeleItem(id: id, name: name, type: "Movie")
    }

    @MainActor
    private func makeSharedAppState(session: VeleSession) -> AppState {
        let appState = AppState()
        appState.session = session
        return appState
    }

    @MainActor
    private func makeCoordinator(
        appState: AppState,
        backend: ControlledSearchBackend
    ) -> HomeSearchCoordinator {
        let coordinator = HomeSearchCoordinator(performSearch: { query in
            try await backend.search(query)
        })
        coordinator.bind(appState: appState)
        return coordinator
    }

    @MainActor
    private func startSearch(
        _ query: String,
        in coordinator: HomeSearchCoordinator,
        backend: ControlledSearchBackend
    ) async throws -> HomeSearchToken {
        coordinator.queryBinding.wrappedValue = query
        let token = try XCTUnwrap(coordinator.submitSearch(), "Expected search token for query '\(query)'")
        await backend.waitUntilStarted(query)
        return token
    }

    @MainActor
    private func completeSearch(
        _ query: String,
        items: [VeleItem],
        in coordinator: HomeSearchCoordinator,
        backend: ControlledSearchBackend
    ) async throws {
        let token = try await startSearch(query, in: coordinator, backend: backend)
        backend.resume(query, with: .success(items))
        await coordinator.waitForSearchCompletion(of: token)
    }

    // MARK: - W1: Clear or Escape in one window never alters another window's finished results

    @MainActor
    func testW1WindowBClearAndEscapeLeaveWindowAResultsAndStateUnchanged() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [
            syntheticItem(id: "a-1", name: "Synthetic Alpha One"),
            syntheticItem(id: "a-2", name: "Synthetic Alpha Two"),
        ]
        let itemsB = [
            syntheticItem(id: "b-1", name: "Synthetic Beta One"),
        ]

        try await completeSearch("alpha", items: itemsA, in: coordinatorA, backend: backendA)
        let snapshotStateA = coordinatorA.searchState
        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertFalse(coordinatorA.isSearching)

        // B clears while A has finished search results.
        coordinatorB.clearSearch()
        XCTAssertEqual(coordinatorA.searchResults, itemsA, "Window B clear must not erase Window A results")
        XCTAssertEqual(coordinatorA.searchState, snapshotStateA)
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)

        // B performs its own search and presses Escape.
        try await completeSearch("beta", items: itemsB, in: coordinatorB, backend: backendB)
        XCTAssertEqual(coordinatorA.searchResults, itemsA, "Window B search must not overwrite Window A results")
        XCTAssertEqual(coordinatorB.searchResults, itemsB)

        coordinatorB.escapeSearch()
        XCTAssertEqual(coordinatorA.searchResults, itemsA, "Window B Escape must not erase Window A results")
        XCTAssertEqual(coordinatorA.searchState, snapshotStateA)
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)
    }

    @MainActor
    func testW1SwappedWindowAClearAndEscapeLeaveWindowBResultsAndStateUnchanged() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [
            syntheticItem(id: "a-1", name: "Synthetic Alpha One"),
        ]
        let itemsB = [
            syntheticItem(id: "b-1", name: "Synthetic Beta One"),
            syntheticItem(id: "b-2", name: "Synthetic Beta Two"),
        ]

        try await completeSearch("beta", items: itemsB, in: coordinatorB, backend: backendB)
        let snapshotStateB = coordinatorB.searchState
        XCTAssertEqual(coordinatorB.searchResults, itemsB)
        XCTAssertFalse(coordinatorB.isSearching)

        // A clears while B has finished search results.
        coordinatorA.clearSearch()
        XCTAssertEqual(coordinatorB.searchResults, itemsB, "Window A clear must not erase Window B results")
        XCTAssertEqual(coordinatorB.searchState, snapshotStateB)
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)

        // A performs its own search and presses Escape.
        try await completeSearch("alpha", items: itemsA, in: coordinatorA, backend: backendA)
        XCTAssertEqual(coordinatorB.searchResults, itemsB, "Window A search must not overwrite Window B results")
        XCTAssertEqual(coordinatorA.searchResults, itemsA)

        coordinatorA.escapeSearch()
        XCTAssertEqual(coordinatorB.searchResults, itemsB, "Window A Escape must not erase Window B results")
        XCTAssertEqual(coordinatorB.searchState, snapshotStateB)
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
    }

    // MARK: - W2: Clearing one window while another window is loading

    @MainActor
    func testW2WindowBClearLeavesWindowALoadingAndReceivesResultsWhileBStaysEmpty() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [syntheticItem(id: "a-loading", name: "Synthetic Loading Result")]

        let tokenA = try await startSearch("alpha", in: coordinatorA, backend: backendA)
        XCTAssertTrue(coordinatorA.isSearching)
        XCTAssertTrue(coordinatorA.searchState.isSearching)
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])

        // B clears while A is loading.
        coordinatorB.clearSearch()
        XCTAssertTrue(coordinatorA.isSearching, "Window B clear must not turn off Window A loading state")
        XCTAssertTrue(coordinatorA.searchState.isSearching)
        XCTAssertEqual(coordinatorA.searchState.activeQuery, "alpha")
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])

        // A finishes and gets its results while B stays empty.
        backendA.resume("alpha", with: .success(itemsA))
        await coordinatorA.waitForSearchCompletion(of: tokenA)

        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertTrue(coordinatorA.searchState.hasCompletedSearch)
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [], "Window B must stay empty when Window A completes")
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)
    }

    @MainActor
    func testW2SwappedWindowAClearLeavesWindowBLoadingAndReceivesResultsWhileAStaysEmpty() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsB = [syntheticItem(id: "b-loading", name: "Synthetic Swapped Loading Result")]

        let tokenB = try await startSearch("beta", in: coordinatorB, backend: backendB)
        XCTAssertTrue(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, [])

        // A clears while B is loading.
        coordinatorA.clearSearch()
        XCTAssertTrue(coordinatorB.isSearching, "Window A clear must not turn off Window B loading state")
        XCTAssertTrue(coordinatorB.searchState.isSearching)
        XCTAssertEqual(coordinatorB.searchState.activeQuery, "beta")
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, [])

        // B finishes and gets its results while A stays empty.
        backendB.resume("beta", with: .success(itemsB))
        await coordinatorB.waitForSearchCompletion(of: tokenB)

        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, itemsB)
        XCTAssertTrue(coordinatorB.searchState.hasCompletedSearch)
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, [], "Window A must stay empty when Window B completes")
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
    }

    // MARK: - W3: Session change (logout and account switch) clears every window and drops late replies

    @MainActor
    func testW3LogoutClearsBothWindowsImmediatelyAndDropsLateOldSessionReplies() async throws {
        let sessionA = syntheticSession(
            serverURL: "https://example.invalid/server-a",
            serverId: "server-a",
            userId: "user-a",
            token: "token-a"
        )
        let appState = makeSharedAppState(session: sessionA)
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [syntheticItem(id: "a-res", name: "Synthetic A Result")]
        let itemsB = [syntheticItem(id: "b-res", name: "Synthetic B Result")]
        let staleA = [syntheticItem(id: "a-stale", name: "Synthetic A Stale")]
        let staleB = [syntheticItem(id: "b-stale", name: "Synthetic B Stale")]

        // Keep an older slow request pending in each window while a newer request completes with results.
        let slowTokenA = try await startSearch("slow-a", in: coordinatorA, backend: backendA)
        try await completeSearch("fast-a", items: itemsA, in: coordinatorA, backend: backendA)

        let slowTokenB = try await startSearch("slow-b", in: coordinatorB, backend: backendB)
        try await completeSearch("fast-b", items: itemsB, in: coordinatorB, backend: backendB)

        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertEqual(coordinatorB.searchResults, itemsB)

        // Logout clears both windows immediately.
        appState.logout()

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)

        // Late replies from the old session arrive afterwards in each window and are dropped.
        backendA.resume("slow-a", with: .success(staleA))
        backendB.resume("slow-b", with: .success(staleB))
        await coordinatorA.waitForSearchCompletion(of: slowTokenA)
        await coordinatorB.waitForSearchCompletion(of: slowTokenB)

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
        XCTAssertNil(coordinatorA.searchState.searchError)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)
        XCTAssertNil(coordinatorB.searchState.searchError)

        // Also verify logout while searches are actively in flight in both windows.
        appState.session = sessionA
        let inFlightA = try await startSearch("inflight-a", in: coordinatorA, backend: backendA)
        let inFlightB = try await startSearch("inflight-b", in: coordinatorB, backend: backendB)
        XCTAssertTrue(coordinatorA.isSearching)
        XCTAssertTrue(coordinatorB.isSearching)

        appState.logout()
        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)

        backendA.resume("inflight-a", with: .success(staleA))
        backendB.resume("inflight-b", with: .success(staleB))
        await coordinatorA.waitForSearchCompletion(of: inFlightA)
        await coordinatorB.waitForSearchCompletion(of: inFlightB)

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
    }

    @MainActor
    func testW3AccountSwitchClearsBothWindowsImmediatelyAndDropsLateOldSessionReplies() async throws {
        let sessionA = syntheticSession(
            serverURL: "https://example.invalid/server-a",
            serverName: "Server A",
            serverId: "server-a",
            userId: "user-a",
            userName: "User A",
            token: "token-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://example.invalid/server-b",
            serverName: "Server B",
            serverId: "server-b",
            userId: "user-b",
            userName: "User B",
            token: "token-b"
        )
        let appState = makeSharedAppState(session: sessionA)
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [syntheticItem(id: "acctA-1", name: "Synthetic Account A One")]
        let itemsB = [syntheticItem(id: "acctA-2", name: "Synthetic Account A Two")]
        let staleA = [syntheticItem(id: "acctA-stale-1", name: "Synthetic Account A Stale One")]
        let staleB = [syntheticItem(id: "acctA-stale-2", name: "Synthetic Account A Stale Two")]

        let slowTokenA = try await startSearch("slow-switch-a", in: coordinatorA, backend: backendA)
        try await completeSearch("fast-switch-a", items: itemsA, in: coordinatorA, backend: backendA)

        let slowTokenB = try await startSearch("slow-switch-b", in: coordinatorB, backend: backendB)
        try await completeSearch("fast-switch-b", items: itemsB, in: coordinatorB, backend: backendB)

        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertEqual(coordinatorB.searchResults, itemsB)

        // Account switch clears both windows immediately.
        appState.session = sessionB

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)

        // Late replies from account A arrive after switch and are dropped.
        backendA.resume("slow-switch-a", with: .success(staleA))
        backendB.resume("slow-switch-b", with: .success(staleB))
        await coordinatorA.waitForSearchCompletion(of: slowTokenA)
        await coordinatorB.waitForSearchCompletion(of: slowTokenB)

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertFalse(coordinatorA.searchState.isShowingSearch)
        XCTAssertNil(coordinatorA.searchState.searchError)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorB.searchState.isShowingSearch)
        XCTAssertNil(coordinatorB.searchState.searchError)

        // Also verify account switch while searches are actively in flight in both windows.
        let inFlightA = try await startSearch("inflight-switch-a", in: coordinatorA, backend: backendA)
        let inFlightB = try await startSearch("inflight-switch-b", in: coordinatorB, backend: backendB)
        XCTAssertTrue(coordinatorA.isSearching)
        XCTAssertTrue(coordinatorB.isSearching)

        appState.session = sessionA
        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)

        backendA.resume("inflight-switch-a", with: .success(staleA))
        backendB.resume("inflight-switch-b", with: .success(staleB))
        await coordinatorA.waitForSearchCompletion(of: inFlightA)
        await coordinatorB.waitForSearchCompletion(of: inFlightB)

        XCTAssertEqual(coordinatorA.searchResults, [])
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertFalse(coordinatorB.isSearching)
    }

    // MARK: - W4 (Control): Single window search, clear, and retry after failure

    @MainActor
    func testW4ControlSingleWindowSearchClearAndRetryAfterFailure() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backend = ControlledSearchBackend()
        let coordinator = makeCoordinator(appState: appState, backend: backend)

        let firstResults = [syntheticItem(id: "ctrl-1", name: "Synthetic Control One")]
        let retryResults = [syntheticItem(id: "ctrl-2", name: "Synthetic Control Two")]

        // Search succeeds.
        let token1 = try await startSearch("alpha", in: coordinator, backend: backend)
        XCTAssertTrue(coordinator.isSearching)
        XCTAssertEqual(coordinator.searchResults, [])

        backend.resume("alpha", with: .success(firstResults))
        await coordinator.waitForSearchCompletion(of: token1)

        XCTAssertFalse(coordinator.isSearching)
        XCTAssertEqual(coordinator.searchResults, firstResults)
        XCTAssertTrue(coordinator.searchState.isShowingSearch)
        XCTAssertTrue(coordinator.searchState.hasCompletedSearch)
        XCTAssertNil(coordinator.searchState.searchError)

        // Clear resets state and results.
        coordinator.clearSearch()
        XCTAssertFalse(coordinator.isSearching)
        XCTAssertEqual(coordinator.searchResults, [])
        XCTAssertFalse(coordinator.searchState.isShowingSearch)
        XCTAssertEqual(coordinator.searchState.query, "")

        // Failure followed by retry recovers.
        let failedToken = try await startSearch("flaky", in: coordinator, backend: backend)
        backend.resume("flaky", with: .failure(SyntheticError.searchFailed))
        await coordinator.waitForSearchCompletion(of: failedToken)

        XCTAssertFalse(coordinator.isSearching)
        XCTAssertEqual(coordinator.searchResults, [])
        XCTAssertEqual(coordinator.searchState.searchError, "synthetic search failure")
        XCTAssertEqual(coordinator.searchState.activeQuery, "flaky")

        let retryAction = coordinator.retry(hasHomeError: false)
        guard case .retrySearch(let retryToken) = retryAction else {
            return XCTFail("Expected retrySearch action")
        }
        await backend.waitUntilStarted("flaky")
        XCTAssertTrue(coordinator.isSearching)
        XCTAssertNil(coordinator.searchState.searchError)

        backend.resume("flaky", with: .success(retryResults))
        await coordinator.waitForSearchCompletion(of: retryToken)

        XCTAssertFalse(coordinator.isSearching)
        XCTAssertNil(coordinator.searchState.searchError)
        XCTAssertTrue(coordinator.searchState.hasCompletedSearch)
        XCTAssertEqual(coordinator.searchResults, retryResults)
    }

    // MARK: - Additional F3 isolation: new query, failure, and late reply across windows

    @MainActor
    func testWindowBNewQueryFailureAndLateReplyNeverAffectWindowA() async throws {
        let appState = makeSharedAppState(session: syntheticSession())
        let backendA = ControlledSearchBackend()
        let backendB = ControlledSearchBackend()
        let coordinatorA = makeCoordinator(appState: appState, backend: backendA)
        let coordinatorB = makeCoordinator(appState: appState, backend: backendB)

        let itemsA = [syntheticItem(id: "iso-a", name: "Synthetic Iso A")]
        let itemsB = [syntheticItem(id: "iso-b", name: "Synthetic Iso B")]
        let staleB = [syntheticItem(id: "iso-b-stale", name: "Synthetic Iso B Stale")]

        try await completeSearch("alpha", items: itemsA, in: coordinatorA, backend: backendA)
        let snapshotStateA = coordinatorA.searchState

        // New query in B starts loading; A remains unchanged and not loading.
        let failedTokenB = try await startSearch("beta-fail", in: coordinatorB, backend: backendB)
        XCTAssertTrue(coordinatorB.isSearching)
        XCTAssertFalse(coordinatorA.isSearching)
        XCTAssertEqual(coordinatorA.searchResults, itemsA)

        // Failure in B does not affect A.
        backendB.resume("beta-fail", with: .failure(SyntheticError.searchFailed))
        await coordinatorB.waitForSearchCompletion(of: failedTokenB)
        XCTAssertEqual(coordinatorB.searchState.searchError, "synthetic search failure")
        XCTAssertEqual(coordinatorB.searchResults, [])
        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertEqual(coordinatorA.searchState, snapshotStateA)
        XCTAssertFalse(coordinatorA.isSearching)

        // Superseded slow query in B delivers a late reply after B's newer query completes.
        let slowTokenB = try await startSearch("beta-slow", in: coordinatorB, backend: backendB)
        try await completeSearch("beta-fast", items: itemsB, in: coordinatorB, backend: backendB)
        XCTAssertEqual(coordinatorB.searchResults, itemsB)
        XCTAssertEqual(coordinatorA.searchResults, itemsA)

        backendB.resume("beta-slow", with: .success(staleB))
        await coordinatorB.waitForSearchCompletion(of: slowTokenB)
        XCTAssertEqual(coordinatorB.searchResults, itemsB)
        XCTAssertEqual(coordinatorA.searchResults, itemsA)
        XCTAssertEqual(coordinatorA.searchState, snapshotStateA)
        XCTAssertFalse(coordinatorA.isSearching)
    }
}
