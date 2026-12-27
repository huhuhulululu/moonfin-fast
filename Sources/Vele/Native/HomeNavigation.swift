import Combine
import SwiftUI
import VeleCore

enum HomeFocus: Hashable {
    case sidebar
    case content(HomeSidebarModel.FocusTarget)
}

@MainActor
final class HomeSearchCoordinator: ObservableObject {
    typealias SearchHandler = @MainActor (String) async throws -> [VeleItem]
    typealias RefreshHandler = @MainActor () async -> Void

    @Published private(set) var searchState = HomeSearchState()
    @Published private(set) var searchResults: [VeleItem] = []
    @Published private(set) var isSearching = false
    @Published var sidebar = HomeSidebarModel()
    @Published private(set) var contentFocusTarget: HomeSidebarModel.FocusTarget?
    @Published private(set) var contentFocusRevision: UInt64 = 0
    @Published private(set) var sidebarFocusRevision: UInt64 = 0
    private(set) var pendingContentFocus: HomeSidebarModel.FocusTarget?
    private var pendingContentScroll = false
    private var hadRows = false

    private let customPerformSearch: SearchHandler?
    private let customPerformRefresh: RefreshHandler?
    private weak var boundAppState: AppState?
    private var flow: HomeSearchFlow<VeleItem>?
    private var homeSubscription: AnyCancellable?

    init(
        performSearch: SearchHandler? = nil,
        performRefresh: RefreshHandler? = nil
    ) {
        self.customPerformSearch = performSearch
        self.customPerformRefresh = performRefresh
    }

    func bind(appState: AppState) {
        if boundAppState === appState, flow != nil {
            if homeSubscription == nil {
                observeHome(of: appState)
            }
            handleSessionChange(to: HomeSearchSessionKey(session: appState.session))
            return
        }
        homeSubscription?.cancel()
        homeSubscription = nil
        flow?.cancelAll()
        boundAppState = appState
        let performSearch = self.customPerformSearch ?? { [weak appState] query in
            guard let client = appState?.client else {
                throw VeleError.http(-1, "未连接服务器")
            }
            return try await client.items(searchTerm: query, limit: 60)
        }
        let performRefresh = self.customPerformRefresh ?? { [weak appState] in
            await appState?.refresh()
        }
        flow = HomeSearchFlow<VeleItem>(
            currentSession: { [weak appState] in
                HomeSearchSessionKey(session: appState?.session)
            },
            onStateChange: { [weak self] newState in
                self?.searchState = newState
            },
            onResultsChange: { [weak self] items in
                self?.searchResults = items
            },
            onLoadingChange: { [weak self] loading in
                self?.isSearching = loading
            },
            performSearch: performSearch,
            performRefresh: performRefresh
        )
        observeHome(of: appState)
    }

    private func observeHome(of appState: AppState) {
        hadRows = !appState.rows.isEmpty
        let core = appState.$session.combineLatest(appState.$libraries, appState.$rows)
        let status = appState.$isLoading.combineLatest(appState.$homeError, appState.$otherError)
        homeSubscription = core
            .combineLatest(status)
            .sink { [weak self] coreValues, statusValues in
                guard let self else { return }
                let (session, libraries, rows) = coreValues
                let (isLoading, homeError, otherError) = statusValues
                let rowsPresenceChanged = self.hadRows != !rows.isEmpty
                self.hadRows = !rows.isEmpty
                let sessionChanged = self.handleSessionChange(to: HomeSearchSessionKey(session: session))
                self.sidebar.update(session: session, libraries: libraries, rows: rows)
                if sessionChanged || self.searchState.isShowingSearch {
                    self.clearContentFocus()
                    return
                }
                let bannerIDs = self.currentBannerIDs(
                    rows: rows,
                    libraries: libraries,
                    isLoading: isLoading,
                    homeError: homeError,
                    otherError: otherError
                )
                if let bannerReplacement = self.sidebar.bannerRemovalFocusTarget(
                    from: self.contentFocusTarget,
                    rows: rows,
                    bannerIDs: bannerIDs
                ) {
                    self.requestContentFocus(bannerReplacement, shouldScroll: true)
                } else if rowsPresenceChanged,
                          let current = self.contentFocusTarget,
                          let bannerID = current.bannerID,
                          bannerIDs.contains(bannerID) {
                    self.requestContentFocus(current)
                } else if let upgraded = self.sidebar.upgradedFocusTarget(
                    from: self.contentFocusTarget,
                    rows: rows
                ) {
                    self.requestContentFocus(upgraded)
                } else if let current = self.contentFocusTarget,
                          !self.sidebar.focusOrder(
                              rows: rows,
                              isLoading: isLoading,
                              bannerIDs: bannerIDs
                          ).contains(current) {
                    self.clearContentFocus()
                }
            }
    }

    func currentBannerIDs(
        rows: [VeleHomeRow],
        libraries: [VeleItem],
        isLoading: Bool,
        homeError: String?,
        otherError: String?
    ) -> [String] {
        HomeErrorPresentation(
            homeState: VeleHomeState(
                rows: rows,
                libraries: libraries,
                isLoading: isLoading,
                homeError: homeError,
                otherError: otherError
            ),
            searchState: searchState
        ).banners.map(\.id)
    }

    @discardableResult
    func handleSessionChange(to sessionKey: HomeSearchSessionKey?) -> Bool {
        let changed = flow?.syncSession(sessionKey) ?? false
        if changed {
            sidebar.clearSearchMark()
        }
        return changed
    }

    func deactivate() {
        homeSubscription?.cancel()
        homeSubscription = nil
        flow?.cancelAll()
    }

    var canHandleEscape: Bool {
        searchState.canHandleEscape || sidebar.isSearchMarked
    }

    var queryBinding: Binding<String> {
        Binding(
            get: { self.searchState.query },
            set: { newValue in
                let hadActiveSearch = self.searchState.isShowingSearch
                    || self.searchState.isSearching
                    || self.searchState.searchError != nil
                    || self.searchState.hasCompletedSearch
                self.flow?.updateQuery(newValue)
                if hadActiveSearch && !self.searchState.isShowingSearch {
                    self.sidebar.clearSearchMark()
                }
            }
        )
    }

    var searchFocusedBinding: Binding<Bool> {
        Binding(
            get: { self.searchState.isSearchFocused },
            set: { focused in
                let wasFocused = self.searchState.isSearchFocused
                self.flow?.setSearchFocused(focused)
                if wasFocused && !focused && !self.searchState.isShowingSearch {
                    self.sidebar.clearSearchMark()
                }
            }
        )
    }

    func focusSearch() {
        clearContentFocus()
        flow?.focusSearch()
    }

    func clearContentFocus() {
        contentFocusTarget = nil
        pendingContentFocus = nil
        pendingContentScroll = false
    }

    @discardableResult
    func submitSearch() -> HomeSearchToken? {
        flow?.submitSearch()
    }

    func clearSearch() {
        sidebar.clearSearchMark()
        _ = flow?.clear()
    }

    func escapeSearch() {
        sidebar.clearSearchMark()
        _ = flow?.escape()
    }

    func refreshHome() {
        guard boundAppState?.isLoading != true else { return }
        _ = flow?.refresh()
    }

    @discardableResult
    func retry(hasHomeError: Bool) -> HomeRetryAction {
        flow?.retry(hasHomeError: hasHomeError) ?? .none
    }

    func cancelAll() {
        sidebar.clearSearchMark()
        flow?.cancelAll()
    }

    func waitForSearchCompletion(of token: HomeSearchToken) async {
        await flow?.waitForCompletion(of: token)
    }

    @discardableResult
    func chooseSidebar(_ destination: HomeSidebarModel.Destination) -> HomeSidebarModel.Action? {
        guard let action = sidebar.choose(destination) else { return nil }
        clearContentFocus()
        if action == .markSearch {
            return action
        }
        if searchState.canHandleEscape {
            clearSearch()
        }
        return action
    }

    @discardableResult
    func activateSidebar(
        _ destination: HomeSidebarModel.Destination,
        rows: [VeleHomeRow]
    ) -> HomeSidebarModel.Action? {
        guard let action = sidebar.activate(destination) else { return nil }
        clearContentFocus()
        if action == .focusSearch {
            focusSearch()
            return action
        }
        if searchState.canHandleEscape {
            clearSearch()
        }
        if let target = sidebar.contentFocusTarget(for: destination, rows: rows) {
            requestContentFocus(target)
        }
        return action
    }

    @discardableResult
    func pressSidebar(_ destination: HomeSidebarModel.Destination) -> HomeSidebarModel.Action? {
        if destination == .search {
            return activateSidebar(.search, rows: [])
        }
        return chooseSidebar(destination)
    }

    @discardableResult
    func tabFromSidebar(bannerIDs: [String]) -> HomeSidebarModel.FocusTarget? {
        guard let target = sidebar.sidebarTabFocusTarget(
            isShowingSearch: searchState.isShowingSearch,
            bannerIDs: bannerIDs
        ) else {
            return nil
        }
        requestContentFocus(target)
        return target
    }

    @discardableResult
    func moveContentFocus(
        from current: HomeSidebarModel.FocusTarget,
        forward: Bool,
        rows: [VeleHomeRow],
        isLoading: Bool,
        bannerIDs: [String] = []
    ) -> HomeSidebarModel.FocusTarget? {
        if let next = sidebar.nextFocusTarget(
            from: current,
            forward: forward,
            rows: rows,
            isLoading: isLoading,
            bannerIDs: bannerIDs
        ) {
            requestContentFocus(next)
            return next
        }
        if !forward {
            requestSidebarFocus()
        } else {
            contentFocusTarget = nil
            pendingContentFocus = nil
            pendingContentScroll = false
        }
        return nil
    }

    func syncFocus(_ focus: HomeFocus?) {
        switch focus {
        case .content(let target):
            contentFocusTarget = target
            if pendingContentFocus == target {
                pendingContentFocus = nil
            }
        case .sidebar:
            contentFocusTarget = nil
            pendingContentFocus = nil
            pendingContentScroll = false
        case nil:
            if pendingContentFocus == nil {
                contentFocusTarget = nil
            }
        }
    }

    func requestContentFocus(
        _ target: HomeSidebarModel.FocusTarget,
        shouldScroll: Bool = false
    ) {
        contentFocusTarget = target
        pendingContentFocus = target
        pendingContentScroll = pendingContentScroll || shouldScroll
        contentFocusRevision &+= 1
    }

    func consumeContentScrollRequest() -> Bool {
        let shouldScroll = pendingContentScroll
        pendingContentScroll = false
        return shouldScroll
    }

    func requestSidebarFocus() {
        contentFocusTarget = nil
        pendingContentFocus = nil
        pendingContentScroll = false
        sidebarFocusRevision &+= 1
    }
}

struct HomeNavigation<Content: View>: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: HomeSearchCoordinator
    @Binding var homePosition: ScrollPosition
    var focus: FocusState<HomeFocus?>.Binding
    @ViewBuilder let content: () -> Content
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationSplitView {
            HomeSidebar(
                model: coordinator.sidebar,
                isShowingSearch: coordinator.searchState.isShowingSearch,
                focus: focus,
                choose: choose,
                activate: activate,
                press: press,
                escape: { coordinator.escapeSearch() },
                tabToContent: tabFromSidebar
            )
        } detail: {
            content()
                .navigationTitle("Vele")
                .navigationSubtitle(state.session?.serverName ?? "")
                .toolbar {
                    HomeToolbar(
                        firstPaintMs: state.firstPaintMs,
                        refreshMs: state.refreshMs,
                        isHomeLoading: state.isLoading,
                        isSearching: coordinator.isSearching,
                        isShowingSearch: coordinator.searchState.isShowingSearch,
                        onClearSearch: { coordinator.clearSearch() },
                        onRefresh: { coordinator.refreshHome() },
                        onLogout: {
                            coordinator.cancelAll()
                            state.logout()
                        }
                    )
                }
                .searchable(
                    text: coordinator.queryBinding,
                    isPresented: coordinator.searchFocusedBinding,
                    placement: .toolbar,
                    prompt: "搜索电影 / 剧集"
                )
                .searchFocused($searchFocused)
                .onSubmit(of: .search) {
                    coordinator.submitSearch()
                }
        }
        .modifier(
            HomeCommandsModifier(
                canHandleEscape: coordinator.canHandleEscape,
                isModalPresented: state.detail != nil || state.playback != nil,
                onFocusSearch: { coordinator.focusSearch() },
                onEscape: { coordinator.escapeSearch() }
            )
        )
        .onChange(of: coordinator.searchState.focusRevision) { _, _ in
            searchFocused = true
        }
        .onChange(of: coordinator.searchState.isSearchFocused) { _, focused in
            if !focused { searchFocused = false }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { coordinator.clearContentFocus() }
        }
        .onChange(of: coordinator.contentFocusRevision) { _, _ in
            if let target = coordinator.contentFocusTarget {
                if coordinator.consumeContentScrollRequest() {
                    if target.bannerID != nil {
                        homePosition.scrollTo(edge: .top)
                    } else if let rowID = target.rowID {
                        homePosition.scrollTo(id: rowID)
                    }
                }
                focus.wrappedValue = .content(target)
            }
        }
        .onChange(of: coordinator.sidebarFocusRevision) { _, _ in
            focus.wrappedValue = .sidebar
        }
        .onChange(of: focus.wrappedValue) { _, newFocus in
            coordinator.syncFocus(newFocus)
            if newFocus == nil, let pending = coordinator.pendingContentFocus {
                focus.wrappedValue = .content(pending)
            }
        }
        .onChange(of: HomeSearchSessionKey(session: state.session)) { _, newSessionKey in
            coordinator.handleSessionChange(to: newSessionKey)
            homePosition.scrollTo(edge: .top)
        }
        .onAppear {
            coordinator.bind(appState: state)
        }
        .onDisappear {
            coordinator.deactivate()
        }
    }

    private func choose(_ destination: HomeSidebarModel.Destination) {
        guard let action = coordinator.chooseSidebar(destination) else { return }
        applyScroll(action)
    }

    private func activate(_ destination: HomeSidebarModel.Destination) {
        guard let action = coordinator.activateSidebar(destination, rows: state.rows) else { return }
        applyScroll(action)
    }

    private func press(_ destination: HomeSidebarModel.Destination) {
        guard let action = coordinator.pressSidebar(destination) else { return }
        applyScroll(action)
    }

    private func tabFromSidebar() -> Bool {
        let bannerIDs = coordinator.currentBannerIDs(
            rows: state.rows,
            libraries: state.libraries,
            isLoading: state.isLoading,
            homeError: state.homeError,
            otherError: state.otherError
        )
        guard let target = coordinator.tabFromSidebar(bannerIDs: bannerIDs) else {
            return false
        }
        homePosition.scrollTo(edge: .top)
        focus.wrappedValue = .content(target)
        return true
    }

    private func applyScroll(_ action: HomeSidebarModel.Action) {
        switch action {
        case .markSearch, .focusSearch:
            return
        case .scrollToTop:
            homePosition.scrollTo(edge: .top)
        case .scrollToRow(let id):
            homePosition.scrollTo(id: id, anchor: .top)
        }
    }
}
