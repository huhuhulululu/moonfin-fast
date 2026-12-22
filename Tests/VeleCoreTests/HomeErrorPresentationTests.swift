import Foundation
import XCTest
@testable import VeleCore

final class HomeErrorPresentationTests: XCTestCase {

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
            libraries: [VeleItem] = [],
            resumeItems: [VeleItem] = [],
            nextUpItems: [VeleItem] = [],
            latestByParent: [String: [VeleItem]] = [:]
        ) {
            self.shouldFailViews = shouldFailViews
            self.libraries = libraries
            self.resumeItems = resumeItems
            self.nextUpItems = nextUpItems
            self.latestByParent = latestByParent
        }

        func configure(
            shouldFailViews: Bool,
            libraries: [VeleItem] = [],
            resumeItems: [VeleItem] = [],
            nextUpItems: [VeleItem] = [],
            latestByParent: [String: [VeleItem]] = [:]
        ) {
            lock.withLock {
                self.shouldFailViews = shouldFailViews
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
            lock.withLock {
                _resumeCalls += 1
                return resumeItems
            }
        }

        func nextUp(limit: Int) async throws -> [VeleItem] {
            lock.withLock {
                _nextUpCalls += 1
                return nextUpItems
            }
        }

        func latest(parentId: String, limit: Int) async throws -> [VeleItem] {
            lock.withLock {
                _latestCalls += 1
                return latestByParent[parentId] ?? []
            }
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
                    await self.refreshHome()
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

        func activateHome() async {
            let initial = controller.activate(session: session, source: dataSource)
            applySnapshot(initial)
            await controller.waitForCurrentRefresh()
            applySnapshot(controller.currentSnapshot())
        }

        func refreshHome() async {
            if homeState.isLoading { return }
            let initial = controller.refresh(session: session, source: dataSource)
            applySnapshot(initial)
            await controller.waitForCurrentRefresh()
            applySnapshot(controller.currentSnapshot())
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
    func testE1_OtherErrorOnlyWithoutRows_DoesNotShowFullPageFailureOrRefreshHome() async {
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
            await harness.searchFlow.waitForRefresh()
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
    func testE1_OtherErrorOnlyWithRows_DismissesWithoutRefreshingHome() async {
        let lib = makeLibrary()
        let item = makeItem(id: "item-1")
        let dataSource = CountingHomeDataSource(
            shouldFailViews: false,
            libraries: [lib],
            resumeItems: [item]
        )
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        await harness.activateHome()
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
            await harness.searchFlow.waitForRefresh()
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
    func testE2_HomeErrorOnlyWithoutRows_RetryRefreshesAndClearsHomeError() async {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        await harness.activateHome()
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
        await harness.searchFlow.waitForRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertEqual(dataSource.viewsCalls, 1)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertFalse(harness.homeState.rows.isEmpty)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    @MainActor
    func testE2_HomeErrorOnlyWithRows_BannerRetryRefreshesAndClearsHomeError() async {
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
        await harness.searchFlow.waitForRefresh()

        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertTrue(harness.presentation().presentedErrors.isEmpty)
    }

    // MARK: - E3: Both home error and other error

    @MainActor
    func testE3_BothErrorsWithoutRows_HomeRetryClearsOnlyHomeErrorAndKeepsOtherError() async {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        await harness.activateHome()
        let initialHomeError = try? XCTUnwrap(harness.homeState.homeError)
        XCTAssertNotNil(initialHomeError)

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
        await harness.searchFlow.waitForRefresh()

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
    func testE3_BothErrorsWithoutRows_DismissingOtherErrorLeavesHomeErrorWithZeroCalls() async {
        let dataSource = CountingHomeDataSource(shouldFailViews: true)
        let harness = Harness(dataSource: dataSource)
        defer { harness.cleanup() }

        await harness.activateHome()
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
        await harness.searchFlow.waitForRefresh()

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
    func testE3_BothErrorsWithRows_ShownAsSeparateBannersWithIndependentActions() async {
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
        await harness.searchFlow.waitForRefresh()
        XCTAssertEqual(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.otherError)
        XCTAssertEqual(harness.homeState.homeError, "Synthetic home banner failure")

        harness.homeState.setOtherError("Synthetic playback error")
        let retryResult = harness.perform(homeBanner.action)
        await harness.searchFlow.waitForRefresh()
        XCTAssertEqual(retryResult, .refreshHome)
        XCTAssertGreaterThan(dataSource.totalHomeCalls, 0)
        XCTAssertNil(harness.homeState.homeError)
        XCTAssertEqual(harness.homeState.otherError, "Synthetic playback error")
    }

    // MARK: - E4: Search error with and without home/other errors

    @MainActor
    func testE4_SearchErrorRetry_RerunsSearchOnlyAcrossAllHomeErrorCombinations() async {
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
                await harness.activateHome()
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
            await harness.searchFlow.waitForCompletion(of: initialToken)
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
            await harness.searchFlow.waitForCompletion(of: retryToken)
            await harness.searchFlow.waitForRefresh()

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
}
