import Combine
import SwiftUI
import VeleCore

@MainActor
final class HomeSearchCoordinator: ObservableObject {
    typealias SearchHandler = @MainActor (String) async throws -> [VeleItem]

    @Published private(set) var searchState = HomeSearchState()
    @Published private(set) var searchResults: [VeleItem] = []
    @Published private(set) var isSearching = false
    @Published var sidebar = HomeSidebarModel()

    private let customPerformSearch: SearchHandler?
    private weak var boundAppState: AppState?
    private var flow: HomeSearchFlow<VeleItem>?
    private var homeSubscription: AnyCancellable?

    init(performSearch: SearchHandler? = nil) {
        self.customPerformSearch = performSearch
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
            performRefresh: { [weak appState] in
                await appState?.refresh()
            }
        )
        observeHome(of: appState)
    }

    private func observeHome(of appState: AppState) {
        homeSubscription = appState.$session
            .combineLatest(appState.$libraries, appState.$rows)
            .sink { [weak self] session, libraries, rows in
                self?.handleSessionChange(to: HomeSearchSessionKey(session: session))
                self?.sidebar.update(session: session, libraries: libraries, rows: rows)
            }
    }

    func handleSessionChange(to sessionKey: HomeSearchSessionKey?) {
        flow?.syncSession(sessionKey)
    }

    func deactivate() {
        homeSubscription?.cancel()
        homeSubscription = nil
        flow?.cancelAll()
    }

    var queryBinding: Binding<String> {
        Binding(
            get: { self.searchState.query },
            set: { self.flow?.updateQuery($0) }
        )
    }

    var searchFocusedBinding: Binding<Bool> {
        Binding(
            get: { self.searchState.isSearchFocused },
            set: { self.flow?.setSearchFocused($0) }
        )
    }

    func focusSearch() {
        flow?.focusSearch()
    }

    @discardableResult
    func submitSearch() -> HomeSearchToken? {
        flow?.submitSearch()
    }

    func clearSearch() {
        _ = flow?.clear()
    }

    func escapeSearch() {
        _ = flow?.escape()
    }

    func refreshHome() {
        _ = flow?.refresh()
    }

    @discardableResult
    func retry(hasHomeError: Bool) -> HomeRetryAction {
        flow?.retry(hasHomeError: hasHomeError) ?? .none
    }

    func cancelAll() {
        flow?.cancelAll()
    }

    func waitForSearchCompletion(of token: HomeSearchToken) async {
        await flow?.waitForCompletion(of: token)
    }
}

struct HomeNavigation<Content: View>: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: HomeSearchCoordinator
    @Binding var homePosition: ScrollPosition
    @ViewBuilder let content: () -> Content
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationSplitView {
            HomeSidebar(
                model: coordinator.sidebar,
                isShowingSearch: coordinator.searchState.isShowingSearch,
                choose: choose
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
                canHandleEscape: coordinator.searchState.canHandleEscape,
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
        guard let action = coordinator.sidebar.choose(destination) else { return }
        switch action {
        case .focusSearch:
            coordinator.focusSearch()
            return
        case .scrollToTop:
            homePosition.scrollTo(edge: .top)
        case .scrollToRow(let id):
            homePosition.scrollTo(id: id, anchor: .top)
        }
        if coordinator.searchState.canHandleEscape {
            coordinator.clearSearch()
        }
    }
}
