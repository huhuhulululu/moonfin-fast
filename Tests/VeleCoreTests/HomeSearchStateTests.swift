import Foundation
import XCTest
@testable import VeleCore

final class HomeSearchStateTests: XCTestCase {
    private enum SyntheticError: LocalizedError {
        case searchFailed

        var errorDescription: String? {
            "synthetic search failure"
        }
    }

    @MainActor
    private final class SearchSink {
        var session: VeleSession?
        var latestState = HomeSearchState()
        var results: [VeleItem] = []
        var searching = false
        var refreshCount = 0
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

    private func syntheticItem(id: String, name: String) -> VeleItem {
        VeleItem(id: id, name: name, type: "Movie")
    }

    @MainActor
    private func makeFlow(
        backend: ControlledSearchBackend,
        sink: SearchSink
    ) -> HomeSearchFlow<VeleItem> {
        HomeSearchFlow<VeleItem>(
            onStateChange: { state in
                sink.latestState = state
            },
            onResultsChange: { items in
                sink.results = items
            },
            onLoadingChange: { loading in
                sink.searching = loading
            },
            performSearch: { query in
                try await backend.search(query)
            },
            performRefresh: {
                sink.refreshCount += 1
            }
        )
    }

    @MainActor
    func testFocusSearchSetsFocusAndIncrementsRevision() {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)

        XCTAssertFalse(flow.state.isSearchFocused)
        XCTAssertEqual(flow.state.focusRevision, 0)

        flow.focusSearch()
        XCTAssertTrue(flow.state.isSearchFocused)
        XCTAssertTrue(sink.latestState.isSearchFocused)
        XCTAssertEqual(flow.state.focusRevision, 1)

        flow.focusSearch()
        XCTAssertTrue(flow.state.isSearchFocused)
        XCTAssertEqual(flow.state.focusRevision, 2)

        flow.setSearchFocused(false)
        XCTAssertFalse(flow.state.isSearchFocused)
    }

    @MainActor
    func testEscapeClearsSearchAndRestoresHome() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let expected = [syntheticItem(id: "item-1", name: "Synthetic One")]

        flow.focusSearch()
        flow.updateQuery("alpha")
        guard let token = flow.submitSearch() else {
            return XCTFail("Expected search token")
        }
        await backend.waitUntilStarted("alpha")
        backend.resume("alpha", with: .success(expected))
        await flow.waitForCompletion(of: token)

        XCTAssertEqual(sink.results, expected)
        XCTAssertTrue(flow.state.isShowingSearch)
        XCTAssertTrue(flow.state.canHandleEscape)

        flow.escape()

        XCTAssertEqual(flow.state.query, "")
        XCTAssertEqual(flow.state.activeQuery, "")
        XCTAssertFalse(flow.state.isSearchFocused)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(flow.state.hasCompletedSearch)
        XCTAssertFalse(flow.state.canHandleEscape)
        XCTAssertNil(flow.state.searchError)
        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
    }

    @MainActor
    func testRefreshTriggersRefreshAndIncrementsRevision() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)

        let rev1 = flow.refresh()
        await flow.waitForRefresh()
        XCTAssertEqual(rev1, 1)
        XCTAssertEqual(flow.state.refreshRevision, 1)
        XCTAssertEqual(sink.refreshCount, 1)

        let rev2 = flow.refresh()
        await flow.waitForRefresh()
        XCTAssertEqual(rev2, 2)
        XCTAssertEqual(flow.state.refreshRevision, 2)
        XCTAssertEqual(sink.refreshCount, 2)
    }

    @MainActor
    func testSearchErrorThenRetryRecovers() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let recovered = [syntheticItem(id: "item-2", name: "Synthetic Two")]

        flow.updateQuery("gamma")
        guard let failedToken = flow.submitSearch() else {
            return XCTFail("Expected search token")
        }
        await backend.waitUntilStarted("gamma")
        backend.resume("gamma", with: .failure(SyntheticError.searchFailed))
        await flow.waitForCompletion(of: failedToken)

        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertEqual(flow.state.searchError, "synthetic search failure")
        XCTAssertEqual(flow.state.activeQuery, "gamma")
        XCTAssertEqual(sink.results, [])

        let action = flow.retry(hasHomeError: false)
        guard case .retrySearch(let retryToken) = action else {
            return XCTFail("Expected retrySearch action")
        }
        XCTAssertNil(flow.state.searchError)
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)

        await backend.waitUntilStarted("gamma")
        backend.resume("gamma", with: .success(recovered))
        await flow.waitForCompletion(of: retryToken)

        XCTAssertNil(flow.state.searchError)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertTrue(flow.state.hasCompletedSearch)
        XCTAssertEqual(sink.results, recovered)
    }

    @MainActor
    func testHomeErrorRetryTriggersRefresh() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)

        XCTAssertEqual(flow.retry(hasHomeError: false), .none)
        XCTAssertEqual(sink.refreshCount, 0)

        XCTAssertEqual(flow.retry(hasHomeError: true), .refreshHome)
        await flow.waitForRefresh()
        XCTAssertEqual(sink.refreshCount, 1)
        XCTAssertEqual(flow.state.refreshRevision, 1)
    }

    @MainActor
    func testClearEndsLoadingImmediatelyAndLateSuccessNeverReappears() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let staleItems = [syntheticItem(id: "stale-1", name: "Stale One")]

        flow.updateQuery("slow-query")
        guard let token = flow.submitSearch() else {
            return XCTFail("Expected search token")
        }
        await backend.waitUntilStarted("slow-query")
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)

        // Clear while in-flight: loading must end immediately without waiting for completion.
        flow.clear()
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(flow.state.isShowingSearch)

        // Late success of the cleared search must not restore results or touch state.
        backend.resume("slow-query", with: .success(staleItems))
        await flow.waitForCompletion(of: token)

        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(flow.state.hasCompletedSearch)
        XCTAssertNil(flow.state.searchError)
    }

    @MainActor
    func testEscapeEndsLoadingImmediatelyAndLateFailureCannotMutateState() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)

        flow.focusSearch()
        flow.updateQuery("slow-fail")
        guard let token = flow.submitSearch() else {
            return XCTFail("Expected search token")
        }
        await backend.waitUntilStarted("slow-fail")
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)

        flow.escape()
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isSearchFocused)
        XCTAssertEqual(sink.results, [])

        backend.resume("slow-fail", with: .failure(SyntheticError.searchFailed))
        await flow.waitForCompletion(of: token)

        XCTAssertNil(flow.state.searchError)
        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
    }

    @MainActor
    func testLateSuccessOfOlderSearchCannotOverwriteNewerOrResetSpinner() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let olderItems = [syntheticItem(id: "old-1", name: "Older Item")]
        let newerItems = [syntheticItem(id: "new-1", name: "Newer Item")]

        flow.updateQuery("older")
        guard let olderToken = flow.submitSearch() else {
            return XCTFail("Expected older token")
        }
        await backend.waitUntilStarted("older")

        flow.updateQuery("newer")
        guard let newerToken = flow.submitSearch() else {
            return XCTFail("Expected newer token")
        }
        await backend.waitUntilStarted("newer")
        XCTAssertEqual(flow.state.activeQuery, "newer")
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)

        // Older search finishes late while newer search is still loading.
        backend.resume("older", with: .success(olderItems))
        await flow.waitForCompletion(of: olderToken)

        XCTAssertEqual(sink.results, [])
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)
        XCTAssertEqual(flow.state.activeQuery, "newer")

        // Newer search finishes cleanly.
        backend.resume("newer", with: .success(newerItems))
        await flow.waitForCompletion(of: newerToken)

        XCTAssertEqual(sink.results, newerItems)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertTrue(flow.state.hasCompletedSearch)
    }

    @MainActor
    func testLateFailureOfOlderSearchCannotResetNewerSpinnerOrEraseNewerResults() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let oldestItems = [syntheticItem(id: "oldest-1", name: "Oldest Item")]
        let newerItems = [syntheticItem(id: "new-2", name: "Newer Result")]

        flow.updateQuery("oldest")
        guard let oldestToken = flow.submitSearch() else {
            return XCTFail("Expected oldest token")
        }
        await backend.waitUntilStarted("oldest")

        flow.updateQuery("middle")
        guard let middleToken = flow.submitSearch() else {
            return XCTFail("Expected middle token")
        }
        await backend.waitUntilStarted("middle")

        flow.updateQuery("latest")
        guard let latestToken = flow.submitSearch() else {
            return XCTFail("Expected latest token")
        }
        await backend.waitUntilStarted("latest")

        // Middle fails while latest is still loading: must not reset spinner or set error.
        backend.resume("middle", with: .failure(SyntheticError.searchFailed))
        await flow.waitForCompletion(of: middleToken)

        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)
        XCTAssertNil(flow.state.searchError)

        // Latest succeeds.
        backend.resume("latest", with: .success(newerItems))
        await flow.waitForCompletion(of: latestToken)
        XCTAssertEqual(sink.results, newerItems)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)

        // Oldest arrives after latest succeeded: must neither overwrite nor erase latest results.
        backend.resume("oldest", with: .success(oldestItems))
        await flow.waitForCompletion(of: oldestToken)

        XCTAssertEqual(sink.results, newerItems)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertNil(flow.state.searchError)
    }

    @MainActor
    func testLateFailureAfterNewerSearchSucceededCannotEraseNewerResults() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let newerItems = [syntheticItem(id: "new-3", name: "Fresh Result")]

        flow.updateQuery("first")
        guard let firstToken = flow.submitSearch() else {
            return XCTFail("Expected first token")
        }
        await backend.waitUntilStarted("first")

        flow.updateQuery("second")
        guard let secondToken = flow.submitSearch() else {
            return XCTFail("Expected second token")
        }
        await backend.waitUntilStarted("second")

        backend.resume("second", with: .success(newerItems))
        await flow.waitForCompletion(of: secondToken)
        XCTAssertEqual(sink.results, newerItems)

        backend.resume("first", with: .failure(SyntheticError.searchFailed))
        await flow.waitForCompletion(of: firstToken)

        XCTAssertEqual(sink.results, newerItems)
        XCTAssertNil(flow.state.searchError)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
    }

    @MainActor
    func testEmptyQueryUpdateClearsInFlightSearchAndBlocksLateResult() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)
        let staleItems = [syntheticItem(id: "stale-2", name: "Stale Two")]

        flow.focusSearch()
        flow.updateQuery("delta")
        guard let token = flow.submitSearch() else {
            return XCTFail("Expected token")
        }
        await backend.waitUntilStarted("delta")

        flow.updateQuery("")
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertTrue(flow.state.isSearchFocused)
        XCTAssertEqual(sink.results, [])

        backend.resume("delta", with: .success(staleItems))
        await flow.waitForCompletion(of: token)

        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
    }

    @MainActor
    func testEmptySearchCompletionSetsCompletedState() async {
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        let flow = makeFlow(backend: backend, sink: sink)

        flow.updateQuery("no-match")
        guard let token = flow.submitSearch() else {
            return XCTFail("Expected token")
        }
        await backend.waitUntilStarted("no-match")
        backend.resume("no-match", with: .success([]))
        await flow.waitForCompletion(of: token)

        XCTAssertTrue(flow.state.isShowingSearch)
        XCTAssertTrue(flow.state.hasCompletedSearch)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertNil(flow.state.searchError)
        XCTAssertEqual(sink.results, [])
    }

    private func syntheticSession(
        serverURL: String,
        serverId: String,
        userId: String,
        token: String = "synthetic-token"
    ) -> VeleSession {
        VeleSession(
            serverURL: serverURL,
            serverName: "SyntheticServer",
            serverId: serverId,
            userId: userId,
            userName: "synthetic-user",
            token: token
        )
    }

    @MainActor
    private func makeScopedFlow(
        backend: ControlledSearchBackend,
        sink: SearchSink,
        onStateChange: ((HomeSearchState) -> Void)? = nil
    ) -> HomeSearchFlow<VeleItem> {
        HomeSearchFlow<VeleItem>(
            currentSession: {
                HomeSearchSessionKey(session: sink.session)
            },
            onStateChange: { state in
                if let onStateChange {
                    onStateChange(state)
                } else {
                    sink.latestState = state
                }
            },
            onResultsChange: { items in
                sink.results = items
            },
            onLoadingChange: { loading in
                sink.searching = loading
            },
            performSearch: { query in
                try await backend.search(query)
            },
            performRefresh: {
                sink.refreshCount += 1
            }
        )
    }

    /// Mirrors production HomeNavigation `.onChange(of: HomeSearchSessionKey(session: state.session))`.
    @MainActor
    private func simulateViewSessionCallback(
        sink: SearchSink,
        flow: HomeSearchFlow<VeleItem>
    ) {
        _ = flow.syncSession(HomeSearchSessionKey(session: sink.session))
    }

    // A1 [pre-callback race]: same userId, different server -> late success and late failure rejected; B state unchanged.
    @MainActor
    func testA1SameUserDifferentServerRejectsLateSuccessAndFailure_PreCallbackRace() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1",
            token: "tok-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://server-b.example.invalid",
            serverId: "srv-b",
            userId: "user-1",
            token: "tok-b"
        )
        let staleItemA = [syntheticItem(id: "a-item-1", name: "Synthetic A")]

        // Subcase 1: late success from A after switching to B (pre-callback race).
        do {
            let backend = ControlledSearchBackend()
            let sink = SearchSink()
            sink.session = sessionA
            let flow = makeScopedFlow(backend: backend, sink: sink)

            flow.updateQuery("alpha")
            guard let tokenA = flow.submitSearch() else {
                return XCTFail("Expected tokenA")
            }
            await backend.waitUntilStarted("alpha")

            sink.session = sessionB
            backend.resume("alpha", with: .success(staleItemA))
            await flow.waitForCompletion(of: tokenA)

            XCTAssertEqual(sink.results, [], "A1 late success must not publish A results into B")
            XCTAssertFalse(flow.state.hasCompletedSearch, "A1 late success must not mark B search completed")
            XCTAssertNil(flow.state.searchError)
        }

        // Subcase 2: late failure from A after switching to B (pre-callback race).
        do {
            let backend = ControlledSearchBackend()
            let sink = SearchSink()
            sink.session = sessionA
            let flow = makeScopedFlow(backend: backend, sink: sink)

            flow.updateQuery("alpha-fail")
            guard let tokenA = flow.submitSearch() else {
                return XCTFail("Expected tokenA")
            }
            await backend.waitUntilStarted("alpha-fail")

            sink.session = sessionB
            backend.resume("alpha-fail", with: .failure(SyntheticError.searchFailed))
            await flow.waitForCompletion(of: tokenA)

            XCTAssertEqual(sink.results, [], "A1 late failure must not publish into B")
            XCTAssertNil(flow.state.searchError, "A1 late failure must not set error in B")
            XCTAssertFalse(flow.state.hasCompletedSearch)
        }
    }

    // A2 [pre-callback race]: same server identity, changed origin -> late success and late failure rejected.
    @MainActor
    func testA2SameServerChangedOriginRejectsLateSuccessAndFailure_PreCallbackRace() async {
        let sessionOrigin1 = syntheticSession(
            serverURL: "https://media.example.invalid:8443",
            serverId: "srv-1",
            userId: "user-1",
            token: "tok-1"
        )
        let sessionOrigin2 = syntheticSession(
            serverURL: "https://media.example.invalid:9443",
            serverId: "srv-1",
            userId: "user-1",
            token: "tok-2"
        )
        let staleItemA = [syntheticItem(id: "origin-a-1", name: "Synthetic Origin A")]

        // Subcase 1: late success.
        do {
            let backend = ControlledSearchBackend()
            let sink = SearchSink()
            sink.session = sessionOrigin1
            let flow = makeScopedFlow(backend: backend, sink: sink)

            flow.updateQuery("origin-ok")
            guard let tokenA = flow.submitSearch() else {
                return XCTFail("Expected tokenA")
            }
            await backend.waitUntilStarted("origin-ok")

            sink.session = sessionOrigin2
            backend.resume("origin-ok", with: .success(staleItemA))
            await flow.waitForCompletion(of: tokenA)

            XCTAssertEqual(sink.results, [], "A2 late success must not publish across origin change")
            XCTAssertFalse(flow.state.hasCompletedSearch)
            XCTAssertNil(flow.state.searchError)
        }

        // Subcase 2: late failure.
        do {
            let backend = ControlledSearchBackend()
            let sink = SearchSink()
            sink.session = sessionOrigin1
            let flow = makeScopedFlow(backend: backend, sink: sink)

            flow.updateQuery("origin-fail")
            guard let tokenA = flow.submitSearch() else {
                return XCTFail("Expected tokenA")
            }
            await backend.waitUntilStarted("origin-fail")

            sink.session = sessionOrigin2
            backend.resume("origin-fail", with: .failure(SyntheticError.searchFailed))
            await flow.waitForCompletion(of: tokenA)

            XCTAssertEqual(sink.results, [])
            XCTAssertNil(flow.state.searchError, "A2 late failure must not set error across origin change")
            XCTAssertFalse(flow.state.hasCompletedSearch)
        }
    }

    // A3 [post-callback control]: different user -> late completion rejected.
    @MainActor
    func testA3DifferentUserRejectsLateCompletion_PostCallbackControl() async {
        let sessionA = syntheticSession(
            serverURL: "https://media.example.invalid",
            serverId: "srv-1",
            userId: "user-1",
            token: "tok-1"
        )
        let sessionB = syntheticSession(
            serverURL: "https://media.example.invalid",
            serverId: "srv-1",
            userId: "user-2",
            token: "tok-2"
        )
        let staleItemA = [syntheticItem(id: "u1-item", name: "Synthetic User One")]

        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        sink.session = sessionA
        let flow = makeScopedFlow(backend: backend, sink: sink)

        flow.updateQuery("user-q")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("user-q")

        sink.session = sessionB
        simulateViewSessionCallback(sink: sink, flow: flow)

        backend.resume("user-q", with: .success(staleItemA))
        await flow.waitForCompletion(of: tokenA)

        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(flow.state.hasCompletedSearch)
        XCTAssertNil(flow.state.searchError)
    }

    // A4 [post-callback control]: logout -> late completion rejected and state reset.
    @MainActor
    func testA4LogoutRejectsLateCompletionAndResetsState_PostCallbackControl() async {
        let sessionA = syntheticSession(
            serverURL: "https://media.example.invalid",
            serverId: "srv-1",
            userId: "user-1",
            token: "tok-1"
        )
        let staleItemA = [syntheticItem(id: "logout-item", name: "Synthetic Logout")]

        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        sink.session = sessionA
        let flow = makeScopedFlow(backend: backend, sink: sink)

        flow.focusSearch()
        flow.updateQuery("logout-q")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("logout-q")

        sink.session = nil
        simulateViewSessionCallback(sink: sink, flow: flow)

        XCTAssertEqual(flow.state.query, "")
        XCTAssertEqual(flow.state.activeQuery, "")
        XCTAssertFalse(flow.state.isSearchFocused)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(sink.searching)
        XCTAssertEqual(sink.results, [])

        backend.resume("logout-q", with: .success(staleItemA))
        await flow.waitForCompletion(of: tokenA)

        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(flow.state.hasCompletedSearch)
        XCTAssertNil(flow.state.searchError)
    }

    // A5 [pre-callback race]: two flows bound to the same shared AppState-like sink; B issues newer query while A is pending -> B results and spinner unaffected by A completion.
    @MainActor
    func testA5NewerQueryInSessionBUnaffectedByLateCompletionFromA_PreCallbackRace() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1",
            token: "tok-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://server-b.example.invalid",
            serverId: "srv-b",
            userId: "user-1",
            token: "tok-b"
        )
        let itemsA = [syntheticItem(id: "a-1", name: "Synthetic A")]
        let itemsB = [syntheticItem(id: "b-1", name: "Synthetic B")]

        let backend = ControlledSearchBackend()
        let sharedSink = SearchSink()
        sharedSink.session = sessionA

        var stateA = HomeSearchState()
        let flowA = makeScopedFlow(backend: backend, sink: sharedSink) { stateA = $0 }

        flowA.updateQuery("query-a")
        guard let tokenA = flowA.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("query-a")
        XCTAssertTrue(sharedSink.searching)

        // Session switches to B before flowA receives any view-level callback.
        sharedSink.session = sessionB

        var stateB = HomeSearchState()
        let flowB = makeScopedFlow(backend: backend, sink: sharedSink) { stateB = $0 }

        flowB.updateQuery("query-b")
        guard let tokenB = flowB.submitSearch() else {
            return XCTFail("Expected tokenB")
        }
        await backend.waitUntilStarted("query-b")
        XCTAssertTrue(sharedSink.searching)
        XCTAssertEqual(sharedSink.results, [])

        // A's stale query finishes late while B is still loading.
        backend.resume("query-a", with: .success(itemsA))
        await flowA.waitForCompletion(of: tokenA)

        XCTAssertEqual(sharedSink.results, [], "A5 late success from A must not overwrite B pending results")
        XCTAssertTrue(sharedSink.searching, "A5 late completion from A must not turn off B spinner")
        XCTAssertTrue(stateB.isSearching)
        XCTAssertEqual(stateB.activeQuery, "query-b")
        _ = stateA

        // B finishes cleanly.
        backend.resume("query-b", with: .success(itemsB))
        await flowB.waitForCompletion(of: tokenB)

        XCTAssertEqual(sharedSink.results, itemsB)
        XCTAssertFalse(sharedSink.searching)
        XCTAssertTrue(stateB.hasCompletedSearch)
        XCTAssertNil(stateB.searchError)

        // Late failure from another stale session-A flow after B succeeded must not erase B results or error state.
        let sharedSink2 = SearchSink()
        sharedSink2.session = sessionA
        let flowA2 = makeScopedFlow(backend: backend, sink: sharedSink2) { _ in }
        flowA2.updateQuery("query-a-fail")
        guard let tokenA2 = flowA2.submitSearch() else {
            return XCTFail("Expected tokenA2")
        }
        await backend.waitUntilStarted("query-a-fail")

        sharedSink2.session = sessionB
        var stateB2 = HomeSearchState()
        let flowB2 = makeScopedFlow(backend: backend, sink: sharedSink2) { stateB2 = $0 }
        flowB2.updateQuery("query-b-ok")
        guard let tokenB2 = flowB2.submitSearch() else {
            return XCTFail("Expected tokenB2")
        }
        await backend.waitUntilStarted("query-b-ok")
        backend.resume("query-b-ok", with: .success(itemsB))
        await flowB2.waitForCompletion(of: tokenB2)

        backend.resume("query-a-fail", with: .failure(SyntheticError.searchFailed))
        await flowA2.waitForCompletion(of: tokenA2)

        XCTAssertEqual(sharedSink2.results, itemsB)
        XCTAssertFalse(sharedSink2.searching)
        XCTAssertNil(stateB2.searchError)
    }

    // A5-control [post-callback control]: single flow issues newer query in B while A is pending.
    @MainActor
    func testA5SingleFlowNewerQueryInSessionBUnaffectedByLateCompletionFromA_PostCallbackControl() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1",
            token: "tok-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://server-b.example.invalid",
            serverId: "srv-b",
            userId: "user-1",
            token: "tok-b"
        )
        let itemsA = [syntheticItem(id: "a-single", name: "Synthetic A Single")]
        let itemsB = [syntheticItem(id: "b-single", name: "Synthetic B Single")]

        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        sink.session = sessionA
        let flow = makeScopedFlow(backend: backend, sink: sink)

        flow.updateQuery("single-a")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("single-a")

        sink.session = sessionB
        simulateViewSessionCallback(sink: sink, flow: flow)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
        XCTAssertEqual(sink.results, [])

        flow.updateQuery("single-b")
        guard let tokenB = flow.submitSearch() else {
            return XCTFail("Expected tokenB")
        }
        await backend.waitUntilStarted("single-b")
        XCTAssertTrue(sink.searching)
        XCTAssertEqual(sink.results, [])

        backend.resume("single-a", with: .success(itemsA))
        await flow.waitForCompletion(of: tokenA)

        XCTAssertEqual(sink.results, [])
        XCTAssertTrue(sink.searching)
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertEqual(flow.state.activeQuery, "single-b")

        backend.resume("single-b", with: .success(itemsB))
        await flow.waitForCompletion(of: tokenB)

        XCTAssertEqual(sink.results, itemsB)
        XCTAssertFalse(sink.searching)
        XCTAssertTrue(flow.state.hasCompletedSearch)
        XCTAssertNil(flow.state.searchError)
    }

    func testSessionKeyNormalizesOriginExcludesSecretsAndRedactsDescription() {
        let base = syntheticSession(
            serverURL: "https://MEDIA.EXAMPLE.INVALID:443/base/",
            serverId: "srv-alpha",
            userId: "user-alpha",
            token: "secret-token-one"
        )
        let equivalent = syntheticSession(
            serverURL: "https://cred-user:cred-pass@media.example.invalid/base?api_key=secret#frag",
            serverId: "srv-alpha",
            userId: "user-alpha",
            token: "secret-token-two"
        )
        let differentPort = syntheticSession(
            serverURL: "https://media.example.invalid:8443/base",
            serverId: "srv-alpha",
            userId: "user-alpha",
            token: "secret-token-one"
        )
        let differentServer = syntheticSession(
            serverURL: "https://media.example.invalid/base",
            serverId: "srv-beta",
            userId: "user-alpha",
            token: "secret-token-one"
        )
        let differentUser = syntheticSession(
            serverURL: "https://media.example.invalid/base",
            serverId: "srv-alpha",
            userId: "user-beta",
            token: "secret-token-one"
        )

        let keyBase = HomeSearchSessionKey(session: base)
        let keyEquivalent = HomeSearchSessionKey(session: equivalent)
        XCTAssertEqual(keyBase, keyEquivalent)
        XCTAssertNotEqual(keyBase, HomeSearchSessionKey(session: differentPort))
        XCTAssertNotEqual(keyBase, HomeSearchSessionKey(session: differentServer))
        XCTAssertNotEqual(keyBase, HomeSearchSessionKey(session: differentUser))
        XCTAssertNil(HomeSearchSessionKey(session: nil))

        let text = "\(keyBase) \(String(reflecting: keyBase))"
        XCTAssertFalse(text.contains("secret-token-one"))
        XCTAssertFalse(text.contains("srv-alpha"))
        XCTAssertFalse(text.contains("user-alpha"))
        XCTAssertFalse(text.contains("example.invalid"))
    }

    @MainActor
    func testSessionChangeCancelsInFlightTaskAndResetsSearchState() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1"
        )
        let sessionB = syntheticSession(
            serverURL: "https://server-b.example.invalid",
            serverId: "srv-b",
            userId: "user-1"
        )

        let sink = SearchSink()
        sink.session = sessionA
        var started = false
        var observedCancellation = false
        var startWaiter: CheckedContinuation<Void, Never>?
        var finishContinuation: CheckedContinuation<[VeleItem], Error>?

        let flow = HomeSearchFlow<VeleItem>(
            currentSession: { HomeSearchSessionKey(session: sink.session) },
            onStateChange: { sink.latestState = $0 },
            onResultsChange: { sink.results = $0 },
            onLoadingChange: { sink.searching = $0 },
            performSearch: { _ in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        finishContinuation = continuation
                        started = true
                        startWaiter?.resume()
                        startWaiter = nil
                    }
                } onCancel: {
                    Task { @MainActor in
                        observedCancellation = true
                    }
                }
            },
            performRefresh: {}
        )

        flow.focusSearch()
        flow.updateQuery("cancel-check")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        if !started {
            await withCheckedContinuation { continuation in
                startWaiter = continuation
            }
        }

        sink.session = sessionB
        let changed = flow.syncSession(HomeSearchSessionKey(session: sessionB))
        XCTAssertTrue(changed)
        XCTAssertEqual(flow.state.query, "")
        XCTAssertEqual(flow.state.activeQuery, "")
        XCTAssertFalse(flow.state.isSearchFocused)
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(flow.state.isShowingSearch)
        XCTAssertFalse(sink.searching)
        XCTAssertEqual(sink.results, [])

        finishContinuation?.resume(returning: [syntheticItem(id: "cancelled-a", name: "Cancelled A")])
        await flow.waitForCompletion(of: tokenA)

        XCTAssertTrue(observedCancellation, "Session change must cancel the in-flight search task")
        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(sink.searching)
    }

    @MainActor
    func testPreCallbackLogoutRejectsLateCompletionAndBlocksNewSubmission() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1"
        )
        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        sink.session = sessionA
        let flow = makeScopedFlow(backend: backend, sink: sink)

        flow.updateQuery("pre-logout")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("pre-logout")

        // Logout occurs before view callback runs.
        sink.session = nil
        backend.resume("pre-logout", with: .success([syntheticItem(id: "stale", name: "Stale")]))
        await flow.waitForCompletion(of: tokenA)

        XCTAssertEqual(sink.results, [])
        XCTAssertFalse(flow.state.hasCompletedSearch)
        XCTAssertNil(flow.state.searchError)

        // Submitting while logged out must clear and return nil.
        flow.updateQuery("after-logout")
        XCTAssertNil(flow.submitSearch())
        XCTAssertFalse(flow.state.isSearching)
        XCTAssertFalse(sink.searching)
    }

    @MainActor
    func testDelayedSessionCallbackDoesNotCancelNewerQueryAlreadySubmittedInSessionB() async {
        let sessionA = syntheticSession(
            serverURL: "https://server-a.example.invalid",
            serverId: "srv-a",
            userId: "user-1"
        )
        let sessionB = syntheticSession(
            serverURL: "https://server-b.example.invalid",
            serverId: "srv-b",
            userId: "user-1"
        )
        let itemsB = [syntheticItem(id: "b-fresh", name: "Fresh B")]

        let backend = ControlledSearchBackend()
        let sink = SearchSink()
        sink.session = sessionA
        let flow = makeScopedFlow(backend: backend, sink: sink)

        flow.updateQuery("q-a")
        guard let tokenA = flow.submitSearch() else {
            return XCTFail("Expected tokenA")
        }
        await backend.waitUntilStarted("q-a")

        // Switch to B, and B submits before SwiftUI onChange fires.
        sink.session = sessionB
        flow.updateQuery("q-b")
        guard let tokenB = flow.submitSearch() else {
            return XCTFail("Expected tokenB")
        }
        await backend.waitUntilStarted("q-b")

        // Delayed view onChange callback fires for B: must NOT kill B's in-flight query.
        simulateViewSessionCallback(sink: sink, flow: flow)
        XCTAssertTrue(flow.state.isSearching)
        XCTAssertTrue(sink.searching)
        XCTAssertEqual(flow.state.activeQuery, "q-b")

        backend.resume("q-a", with: .success([syntheticItem(id: "a-stale", name: "Stale A")]))
        await flow.waitForCompletion(of: tokenA)
        XCTAssertEqual(sink.results, [])
        XCTAssertTrue(sink.searching)

        backend.resume("q-b", with: .success(itemsB))
        await flow.waitForCompletion(of: tokenB)
        XCTAssertEqual(sink.results, itemsB)
        XCTAssertFalse(sink.searching)
        XCTAssertTrue(flow.state.hasCompletedSearch)
    }
}
