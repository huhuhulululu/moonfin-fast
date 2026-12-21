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
}
