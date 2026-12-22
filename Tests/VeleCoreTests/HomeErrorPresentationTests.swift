import Foundation
import XCTest
@testable import VeleCore

final class HomeErrorPresentationTests: XCTestCase {

    private struct WaitTimeoutError: LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    private final class BoundedWaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var opTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var continuation: CheckedContinuation<Void, Error>?

        func start(
            continuation: CheckedContinuation<Void, Error>,
            timeoutNanos: UInt64,
            timeoutMessage: String,
            operation: @escaping @Sendable () async -> Void
        ) {
            lock.withLock {
                self.continuation = continuation
            }
            let op = Task { [weak self] in
                await operation()
                self?.complete(with: .success(()))
            }
            let timer = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: timeoutNanos)
                } catch {
                    return
                }
                self?.complete(with: .failure(WaitTimeoutError(description: timeoutMessage)))
            }
            let alreadyDone: Bool = lock.withLock {
                self.opTask = op
                self.timeoutTask = timer
                return resumed
            }
            if alreadyDone {
                op.cancel()
                timer.cancel()
            }
        }

        private func complete(with result: Result<Void, Error>) {
            let (cont, op, timer): (
                CheckedContinuation<Void, Error>?,
                Task<Void, Never>?,
                Task<Void, Never>?
            ) = lock.withLock {
                guard !resumed else { return (nil, nil, nil) }
                resumed = true
                let c = continuation
                continuation = nil
                let o = opTask
                let t = timeoutTask
                opTask = nil
                timeoutTask = nil
                return (c, o, t)
            }
            if case .failure = result {
                op?.cancel()
            }
            timer?.cancel()
            cont?.resume(with: result)
        }
    }

    private static func awaitBounded(
        seconds: TimeInterval = 5,
        description: String,
        operation: @escaping @Sendable () async -> Void
    ) async throws {
        let timeoutNanos = UInt64(max(0.05, seconds) * 1_000_000_000)
        let message = "Timed out after \(seconds)s waiting for \(description)"
        let state = BoundedWaitState()
        try await withCheckedThrowingContinuation { continuation in
            state.start(
                continuation: continuation,
                timeoutNanos: timeoutNanos,
                timeoutMessage: message,
                operation: operation
            )
        }
    }

    private enum SyntheticError: LocalizedError {
        case homeUnavailable
        case searchUnavailable

        var errorDescription: String? {
            switch self {
            case .homeUnavailable:
                return "synthetic home failure"
            case .searchUnavailable:
                return "synthetic search failure"
            }
        }
    }

    private final class CountingHomeDataSource: VeleHomeDataSource, @unchecked Sendable {
        private let lock = NSLock()
        private var shouldFailViews: Bool
        private var shouldFailRows: Bool
        private var libraries: [VeleItem]
        private var resumeItems: [VeleItem]
        private var nextUpItems: [VeleItem]
        private var latestByParent: [String: [VeleItem]]

        private var _viewsCalls = 0
        private var _resumeCalls = 0
        private var _nextUpCalls = 0
        private var _latestCalls = 0

        init(
            shouldFailViews: Bool = false,
            shouldFailRows: Bool = false,
            libraries: [VeleItem] = [],
            resumeItems: [VeleItem] = [],
            nextUpItems: [VeleItem] = [],
            latestByParent: [String: [VeleItem]] = [:]
        ) {
            self.shouldFailViews = shouldFailViews
            self.shouldFailRows = shouldFailRows
            self.libraries = libraries
            self.resumeItems = resumeItems
            self.nextUpItems = nextUpItems
            self.latestByParent = latestByParent
        }

        func configure(
            shouldFailViews: Bool,
            shouldFailRows: Bool = false,
            libraries: [VeleItem] = [],
            resumeItems: [VeleItem] = [],
            nextUpItems: [VeleItem] = [],
            latestByParent: [String: [VeleItem]] = [:]
        ) {
            lock.withLock {
                self.shouldFailViews = shouldFailViews
                self.shouldFailRows = shouldFailRows
                self.libraries = libraries
                self.resumeItems = resumeItems
                self.nextUpItems = nextUpItems
                self.latestByParent = latestByParent
            }
        }

        func resetCounts() {
            lock.withLock {
                _viewsCalls = 0
                _resumeCalls = 0
                _nextUpCalls = 0
                _latestCalls = 0
            }
        }

        var viewsCalls: Int { lock.withLock { _viewsCalls } }
        var resumeCalls: Int { lock.withLock { _resumeCalls } }
        var nextUpCalls: Int { lock.withLock { _nextUpCalls } }
        var latestCalls: Int { lock.withLock { _latestCalls } }
        var totalHomeCalls: Int {
            lock.withLock { _viewsCalls + _resumeCalls + _nextUpCalls + _latestCalls }
        }

        func views() async throws -> [VeleItem] {
            let (fail, libs): (Bool, [VeleItem]) = lock.withLock {
                _viewsCalls += 1
                return (shouldFailViews, libraries)
            }
            if fail {
                throw SyntheticError.homeUnavailable
            }
            return libs
        }

        func resume(limit: Int) async throws -> [VeleItem] {
            let (fail, items): (Bool, [VeleItem]) = lock.withLock {
                _resumeCalls += 1
                return (shouldFailRows, resumeItems)
            }
            if fail {
                throw SyntheticError.homeUnavailable
            }
            return items
        }

        func nextUp(limit: Int) async throws -> [VeleItem] {
            let (fail, items): (Bool, [VeleItem]) = lock.withLock {
                _nextUpCalls += 1
                return (shouldFailRows, nextUpItems)
            }
            if fail {
                throw SyntheticError.homeUnavailable
            }
            return items
        }

        func latest(parentId: String, limit: Int) async throws -> [VeleItem] {
            let (fail, items): (Bool, [VeleItem]) = lock.withLock {
                _latestCalls += 1
                return (shouldFailRows, latestByParent[parentId] ?? [])
            }
            if fail {
                throw SyntheticError.homeUnavailable
            }
            return items
        }
    }

    @MainActor
    private final class Harness {
        let session: VeleSession
        let cacheRoot: URL
        let cache: VeleCache
        let dataSource: CountingHomeDataSource
        let controller: VeleHomeController
        var homeState = VeleHomeState()
        var searchResults: [VeleItem] = []
        var isSearching = false
        var searchQueries: [String] = []
        var nextSearchResult: Result<[VeleItem], Error> = .success([])
        private(set) var searchFlow: HomeSearchFlow<VeleItem>!

        init(dataSource: CountingHomeDataSource) {
            self.session = VeleSession(
                serverURL: "https://example.invalid",
                serverName: "Synthetic Server",
                serverId: "srv-1",
                userId: "user-1",
                userName: "Synthetic User",
                token: "tok-synthetic-1"
            )
            self.cacheRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("vele-home-error-presentation-\(UUID().uuidString)", isDirectory: true)
            self.cache = VeleCache(root: cacheRoot)
            self.dataSource = dataSource
            self.controller = VeleHomeController(cache: cache)

            self.searchFlow = HomeSearchFlow<VeleItem>(
                currentSession: { [session] in
                    HomeSearchSessionKey(session: session)
                },
                onStateChange: { _ in },
                onResultsChange: { [weak self] items in
                    self?.searchResults = items
                },
                onLoadingChange: { [weak self] loading in
                    self?.isSearching = loading
                },
                performSearch: { [weak self] query in
                    guard let self else { return [] }
                    self.searchQueries.append(query)
                    return try self.nextSearchResult.get()
                },
                performRefresh: { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.refreshHome()
                    } catch {
                        XCTFail("Bounded wait failed during searchFlow refresh: \(error.localizedDescription)")
                    }
                }
            )
        }

        func cleanup() {
            searchFlow.cancelAll()
            _ = controller.logout(clearCache: true)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        func applySnapshot(_ snapshot: VeleHomeSnapshot) {
            homeState.applySnapshot(
                snapshot,
                isCurrentGeneration: controller.isCurrentGeneration(snapshot.generation)
            )
        }

        func activateHome() async throws {
            let initial = controller.activate(session: session, source: dataSource)
            applySnapshot(initial)
            let controller = self.controller
            try await HomeErrorPresentationTests.awaitBounded(
                description: "VeleHomeController activate refresh"
            ) {
                await controller.waitForCurrentRefresh()
            }
            applySnapshot(controller.currentSnapshot())
        }

        func refreshHome() async throws {
            if homeState.isLoading { return }
            let initial = controller.refresh(session: session, source: dataSource)
            applySnapshot(initial)
            let controller = self.controller
            try await HomeErrorPresentationTests.awaitBounded(
                description: "VeleHomeController refresh"
            ) {
                await controller.waitForCurrentRefresh()
            }
            applySnapshot(controller.currentSnapshot())
        }

        func waitForSearchFlowRefresh() async throws {
            let flow = self.searchFlow!
            try await HomeErrorPresentationTests.awaitBounded(
                description: "HomeSearchFlow refresh completion"
            ) { @MainActor in
                await flow.waitForRefresh()
            }
        }

        func waitForSearchCompletion(of token: HomeSearchToken) async throws {
            let flow = self.searchFlow!
            try await HomeErrorPresentationTests.awaitBounded(
                description: "HomeSearchFlow search completion for '\(token.query)'"
            ) { @MainActor in
                await flow.waitForCompletion(of: token)
            }
        }

        func presentation() -> HomeErrorPresentation {
            HomeErrorPresentation(homeState: homeState, searchState: searchFlow.state)
        }

        @discardableResult
        func perform(_ action: HomeErrorAction) -> HomeRetryAction {
            action.perform(
                searchFlow: searchFlow,
                dismissOtherError: { [weak self] in
                    self?.homeState.setOtherError(nil)
                }
            )
        }
    }

    private func makeLibrary(id: String = "lib-1", name: String = "Library 1") -> VeleItem {
        VeleItem(id: id, name: name, type: "CollectionFolder", collectionType: "movies")
    }

    private func makeItem(id: String, name: String? = nil) -> VeleItem {
        VeleItem(id: id, name: name ?? "Item \(id)", type: "Movie")
    }

    // MARK: - E1: Other error only

    @MainActor
    func testE1_OtherErrorOnlyWithoutRows_DoesNotShowFullPageFailureOrRefreshHome() async throws {
        let dataSource = CountingHomeDataSource(shouldFailViews: false)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        harness.homeState.setOtherError("Synthetic playback error")
        dataSource.resetCounts()

        let presentation = harness.presentation()
        XCTAssertFalse(
            presentation.showsFullPageHomeFailure,
            "An other error alone with no rows must not present as a full-page home load failure"
        )
        XCTAssertEqual(presentation.presentedErrors.count, 1)
        XCTAssertEqual(presentation.presentedErrors.first?.kind, .other)
        XCTAssertEqual(presentation.presentedErrors.first?.message, "Synthetic playback error")
        XCTAssertEqual(presentation.offeredActions, [.dismissOtherError])

        for action in presentation.offeredActions {
            _ = harness.perform(action)
            try await harness.waitForSearchFlowRefresh()
        }

        XCTAssertEqual(
            dataSource.totalHomeCalls,
            0,
            "Running every offered action for an other error only must make zero home endpoint calls"
        )
        XCTAssertNil(
            harness.homeState.otherError,
            "Dismissing the other error must clear otherError"
        )
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    @MainActor
    func testE1_OtherErrorOnlyWithRows_DismissesWithoutRefreshingHome() async throws {
        let lib = makeLibrary()
        let item = makeItem(id: "item-1")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item]
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        try await harness.activateHome()
        XCTAssertFalse(harness.homeState.rows.isEmpty)
        XCTAssertNil(harness.homeState.homeError)

        harness.homeState.setOtherError("Synthetic playback error")
        dataSource.resetCounts()

        let presentation = harness.presentation()
        XCTAssertFalse(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.banners.count, 1)
        XCTAssertEqual(presentation.banners.first?.kind, .other)
        XCTAssertEqual(presentation.banners.first?.message, "Synthetic playback error")
        XCTAssertEqual(presentation.offeredActions, [.dismissOtherError])

        for action in presentation.offeredActions {
            _ = harness.perform(action)
            try await harness.waitForSearchFlowRefresh()
        }

        XCTAssertEqual(
            dataSource.totalHomeCalls,
            0,
            "Running every offered action for an other error with rows must make zero home endpoint calls"
        )
        XCTAssertNil(harness.homeState.otherError)
        XCTAssertFalse(harness.homeState.rows.isEmpty)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    // MARK: - E2: Home error only

    @MainActor
    func testE2_HomeErrorOnlyWithoutRows_RetryRefreshesAndClearsHomeError() async throws {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        try await harness.activateHome()
        XCTAssertTrue(harness.homeState.rows.isEmpty)
        XCTAssertNotNil(harness.homeState.homeError)
        XCTAssertNil(harness.homeState.otherError)

        let presentation = harness.presentation()
        XCTAssertTrue(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.fullPageHomeFailure?.kind, .home)
        XCTAssertEqual(presentation.fullPageHomeFailure?.message, harness.homeState.homeError)
        XCTAssertEqual(presentation.fullPageHomeFailure?.action, .retryHome)
        XCTAssertTrue(presentation.banners.isEmpty)

        let lib = makeLibrary()
        let item = makeItem(id: "item-recovered")
        dataSource.configure(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item],
            latestByParent: [lib.id: [item]]
        )
        dataSource.resetCounts()

        let retryResult = harness.perform(presentation.fullPageHomeFailure!.action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertEqual(dataSource.viewsCalls, 1)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertFalse(harness.homeState.rows.isEmpty)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    @MainActor
    func testE2_HomeErrorOnlyWithRows_BannerRetryRefreshesAndClearsHomeError() async throws {
        let lib = makeLibrary()
        let item = makeItem(id: "item-1")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item]
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        harness.homeState.applySnapshot(
            VeleHomeSnapshot(
                generation: 0,
                session: harness.session,
                rows: [VeleHomeRow(id: "resume", title: VeleHomeLoader.resumeTitle, items: [item])],
                libraries: [lib],
                isLoading: false,
                fromCache: false,
                errorMessage: "Synthetic home banner failure"
            )
        )
        dataSource.resetCounts()

        let presentation = harness.presentation()
        XCTAssertFalse(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.banners.count, 1)
        XCTAssertEqual(presentation.banners.first?.kind, .home)
        XCTAssertEqual(presentation.banners.first?.action, .retryHome)

        let retryResult = harness.perform(presentation.banners[0].action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    // MARK: - E3: Both home error and other error

    @MainActor
    func testE3_BothErrorsWithoutRows_HomeRetryClearsOnlyHomeErrorAndKeepsOtherError() async throws {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        try await harness.activateHome()
        let initialHomeError = try XCTUnwrap(harness.homeState.homeError)

        harness.homeState.setOtherError("Synthetic playback error")
        let presentation = harness.presentation()

        XCTAssertEqual(
            presentation.presentedErrors.count,
            2,
            "Both home error and other error must be displayed separately"
        )
        XCTAssertTrue(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.fullPageHomeFailure?.kind, .home)
        XCTAssertEqual(presentation.fullPageHomeFailure?.message, initialHomeError)
        XCTAssertEqual(presentation.fullPageHomeFailure?.action, .retryHome)
        XCTAssertEqual(presentation.banners.count, 1)
        XCTAssertEqual(presentation.banners.first?.kind, .other)
        XCTAssertEqual(presentation.banners.first?.message, "Synthetic playback error")
        XCTAssertEqual(presentation.banners.first?.action, .dismissOtherError)

        let lib = makeLibrary()
        let item = makeItem(id: "item-2")
        dataSource.configure(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item]
        )
        dataSource.resetCounts()

        let retryResult = harness.perform(presentation.fullPageHomeFailure!.action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.homeError, "Successful home retry must clear homeError")
        XCTAssertEqual(
            harness.homeState.otherError,
            "Synthetic playback error",
            "Home retry must leave otherError intact"
        )

        let afterRetry = harness.presentation()
        XCTAssertFalse(afterRetry.showsFullPageHomeFailure)
        XCTAssertEqual(afterRetry.presentedErrors.count, 1)
        XCTAssertEqual(afterRetry.presentedErrors.first?.kind, .other)
        XCTAssertEqual(afterRetry.presentedErrors.first?.action, .dismissOtherError)
    }

    @MainActor
    func testE3_BothErrorsWithoutRows_DismissingOtherErrorLeavesHomeErrorWithZeroCalls() async throws {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        try await harness.activateHome()
        guard let initialHomeError = harness.homeState.homeError else {
            return XCTFail("Expected homeError after failed activation")
        }
        harness.homeState.setOtherError("Synthetic playback error")

        let presentation = harness.presentation()
        XCTAssertEqual(presentation.presentedErrors.count, 2)
        guard let otherItem = presentation.presentedErrors.first(where: { $0.kind == .other }) else {
            return XCTFail("Expected separate other error item when both errors are present")
        }
        XCTAssertEqual(otherItem.action, .dismissOtherError)

        dataSource.resetCounts()
        let result = harness.perform(otherItem.action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(result, .none)
        XCTAssertEqual(
            dataSource.totalHomeCalls,
            0,
            "Dismissing other error must make zero home endpoint calls"
        )
        XCTAssertNil(harness.homeState.otherError)
        XCTAssertEqual(
            harness.homeState.homeError,
            initialHomeError,
            "Dismissing other error must leave homeError intact"
        )

        let afterDismiss = harness.presentation()
        XCTAssertTrue(afterDismiss.showsFullPageHomeFailure)
        XCTAssertEqual(afterDismiss.fullPageHomeFailure?.message, initialHomeError)
        XCTAssertTrue(afterDismiss.banners.isEmpty)
    }

    @MainActor
    func testE3_BothErrorsWithRows_ShownAsSeparateBannersWithIndependentActions() async throws {
        let lib = makeLibrary()
        let item = makeItem(id: "item-row")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item]
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        harness.homeState.applySnapshot(
            VeleHomeSnapshot(
                generation: 0,
                session: harness.session,
                rows: [VeleHomeRow(id: "resume", title: VeleHomeLoader.resumeTitle, items: [item])],
                libraries: [lib],
                isLoading: false,
                fromCache: false,
                errorMessage: "Synthetic home banner failure"
            )
        )
        harness.homeState.setOtherError("Synthetic playback error")

        let presentation = harness.presentation()
        XCTAssertFalse(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.banners.count, 2)
        guard let otherBanner = presentation.banners.first(where: { $0.kind == .other }),
              let homeBanner = presentation.banners.first(where: { $0.kind == .home }) else {
            return XCTFail("Expected separate home and other error banners")
        }
        XCTAssertEqual(otherBanner.action, .dismissOtherError)
        XCTAssertEqual(homeBanner.action, .retryHome)

        dataSource.resetCounts()
        _ = harness.perform(otherBanner.action)
        try await harness.waitForSearchFlowRefresh()
        XCTAssertEqual(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.otherError)
        XCTAssertEqual(harness.homeState.homeError, "Synthetic home banner failure")

        harness.homeState.setOtherError("Synthetic playback error")
        let retryResult = harness.perform(homeBanner.action)
        try await harness.waitForSearchFlowRefresh()
        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertEqual(harness.homeState.otherError, "Synthetic playback error")
    }

    // MARK: - E4: Search error with and without home/other errors

    @MainActor
    func testE4_SearchErrorRetry_RerunsSearchOnlyAcrossAllHomeErrorCombinations() async throws {
        let combinations: [(name: String, failHome: Bool, otherError: String?)] = [
            ("none", false, nil),
            ("homeOnly", true, nil),
            ("otherOnly", false, "Synthetic playback error"),
            ("both", true, "Synthetic playback error"),
        ]

        for combo in combinations {
            let dataSource = CountingHomeDataSource(shouldFailViews: combo.failHome)
            let harness = Harness(dataSource: dataSource)
            defer { harness.cleanup() }

            if combo.failHome {
                try await harness.activateHome()
                XCTAssertNotNil(harness.homeState.homeError, "Setup failed for \(combo.name)")
            }
            if let otherError = combo.otherError {
                harness.homeState.setOtherError(otherError)
            }
            let expectedHomeError = harness.homeState.homeError
            let expectedOtherError = harness.homeState.otherError
            dataSource.resetCounts()

            harness.nextSearchResult = .failure(SyntheticError.searchUnavailable)
            harness.searchFlow.updateQuery("alpha")
            guard let initialToken = harness.searchFlow.submitSearch() else {
                XCTFail("Expected initial search token for \(combo.name)")
                continue
            }
            try await harness.waitForSearchCompletion(of: initialToken)
            XCTAssertNotNil(harness.searchFlow.state.searchError, "Expected search error for \(combo.name)")

            let presentation = harness.presentation()
            guard let searchFailure = presentation.searchFailure else {
                XCTFail("Expected searchFailure presentation for \(combo.name)")
                continue
            }
            XCTAssertEqual(searchFailure.kind, .search)
            XCTAssertEqual(searchFailure.action, .retrySearch)
            XCTAssertNil(presentation.fullPageHomeFailure)
            XCTAssertTrue(presentation.banners.isEmpty)

            let expectedItem = makeItem(id: "search-hit-1", name: "Synthetic Hit")
            harness.nextSearchResult = .success([expectedItem])

            let retryAction = harness.perform(searchFailure.action)
            guard case .retrySearch(let retryToken) = retryAction else {
                XCTFail("Expected .retrySearch for \(combo.name), got \(retryAction)")
                continue
            }
            try await harness.waitForSearchCompletion(of: retryToken)
            try await harness.waitForSearchFlowRefresh()

            XCTAssertEqual(
                harness.searchQueries,
                ["alpha", "alpha"],
                "Search retry must re-run search for \(combo.name)"
            )
            XCTAssertNil(harness.searchFlow.state.searchError)
            XCTAssertEqual(harness.searchResults.map(\.id), ["search-hit-1"])
            XCTAssertEqual(
                dataSource.totalHomeCalls,
                0,
                "Search retry must make zero home endpoint calls for \(combo.name)"
            )
            XCTAssertEqual(harness.homeState.homeError, expectedHomeError)
            XCTAssertEqual(harness.homeState.otherError, expectedOtherError)
        }
    }

    // MARK: - E5: Rows present and a failed refresh through the real controller

    @MainActor
    func testE5_RowsPresentAndFailedRefresh_KeepsRowsShowsHomeBannerAndRetryClearsIt() async throws {
        let lib = makeLibrary()
        let initialItem = makeItem(id: "item-initial")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: false,
            shouldFailRows: false,
            libraries: [lib],
            resumeItems: [initialItem],
            latestByParent: [lib.id: [initialItem]]
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        try await harness.activateHome()
        XCTAssertEqual(harness.homeState.rows.map(\.id), ["resume", "latest-lib-1"])
        XCTAssertEqual(harness.homeState.rows.first?.items.map(\.id), ["item-initial"])
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)

        dataSource.configure(shouldFailViews: true, shouldFailRows: true)
        dataSource.resetCounts()

        try await harness.refreshHome()

        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertEqual(dataSource.viewsCalls, 1)
        XCTAssertEqual(
            harness.homeState.rows.map(\.id),
            ["resume", "latest-lib-1"],
            "Failed refresh through real VeleHomeController must keep existing rows on screen"
        )
        XCTAssertEqual(harness.homeState.rows.first?.items.map(\.id), ["item-initial"])
        let homeError = try XCTUnwrap(
            harness.homeState.homeError,
            "Failed refresh through real VeleHomeController must retain homeError even when rows exist"
        )
        XCTAssertNil(harness.homeState.otherError)

        let presentation = harness.presentation()
        XCTAssertFalse(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.banners.count, 1)
        let homeBanner = try XCTUnwrap(presentation.banners.first)
        XCTAssertEqual(homeBanner.kind, .home)
        XCTAssertEqual(homeBanner.message, homeError)
        XCTAssertEqual(homeBanner.action, .retryHome)

        let refreshedItem = makeItem(id: "item-refreshed")
        dataSource.configure(
            shouldFailViews: false,
            shouldFailRows: false,
            libraries: [lib],
            resumeItems: [refreshedItem],
            latestByParent: [lib.id: [refreshedItem]]
        )
        dataSource.resetCounts()

        let retryResult = harness.perform(homeBanner.action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertEqual(dataSource.viewsCalls, 1)
        XCTAssertNil(harness.homeState.homeError, "Successful retry must clear homeError")
        XCTAssertEqual(harness.homeState.rows.map(\.id), ["resume", "latest-lib-1"])
        XCTAssertEqual(harness.homeState.rows.first?.items.map(\.id), ["item-refreshed"])
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    @MainActor
    func testE5_CachedRowsOnColdActivateAndFailedRefresh_KeepsRowsShowsHomeBannerAndRetryClearsIt() async throws {
        let lib = makeLibrary()
        let cachedItem = makeItem(id: "item-cached")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: true,
            shouldFailRows: true
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        let cachedRows = [
            VeleHomeRow(id: VeleHomeLoader.resumeRowId, title: VeleHomeLoader.resumeTitle, items: [cachedItem]),
            VeleHomeRow(
                id: VeleHomeLoader.latestRowId(for: lib.id),
                title: VeleHomeLoader.latestRowTitle(for: lib.name),
                items: [cachedItem]
            ),
        ]
        harness.cache.saveLibraries([lib], session: harness.session)
        harness.cache.saveHome(cachedRows, session: harness.session)

        try await harness.activateHome()

        XCTAssertEqual(
            harness.homeState.rows.map(\.id),
            ["resume", "latest-lib-1"],
            "Cached rows loaded on activation must stay on screen when background refresh fails"
        )
        XCTAssertEqual(harness.homeState.rows.first?.items.map(\.id), ["item-cached"])
        let homeError = try XCTUnwrap(
            harness.homeState.homeError,
            "Failed refresh with cached rows must retain homeError"
        )

        let presentation = harness.presentation()
        XCTAssertFalse(presentation.showsFullPageHomeFailure)
        XCTAssertEqual(presentation.banners.count, 1)
        let homeBanner = try XCTUnwrap(presentation.banners.first)
        XCTAssertEqual(homeBanner.kind, .home)
        XCTAssertEqual(homeBanner.message, homeError)
        XCTAssertEqual(homeBanner.action, .retryHome)

        let freshItem = makeItem(id: "item-fresh")
        dataSource.configure(
            shouldFailViews: false,
            shouldFailRows: false,
            libraries: [lib],
            resumeItems: [freshItem],
            latestByParent: [lib.id: [freshItem]]
        )
        dataSource.resetCounts()

        let retryResult = harness.perform(homeBanner.action)
        try await harness.waitForSearchFlowRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertEqual(dataSource.viewsCalls, 1)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertEqual(harness.homeState.rows.first?.items.map(\.id), ["item-fresh"])
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }
}
