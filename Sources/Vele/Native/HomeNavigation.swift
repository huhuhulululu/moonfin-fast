import AppKit
import Combine
import SwiftUI
import VeleCore

@MainActor
final class HomeSearchCoordinator: ObservableObject {
    typealias SearchHandler = @MainActor (String) async throws -> [VeleItem]

    @Published private(set) var searchState = HomeSearchState()
    @Published private(set) var searchResults: [VeleItem] = []
    @Published private(set) var isSearching = false

    private(set) weak var hostWindow: NSWindow?
    private let customPerformSearch: SearchHandler?
    private weak var boundAppState: AppState?
    private var flow: HomeSearchFlow<VeleItem>?
    private var sessionCancellable: AnyCancellable?

    init(
        hostWindow: NSWindow? = nil,
        performSearch: SearchHandler? = nil
    ) {
        self.hostWindow = hostWindow
        self.customPerformSearch = performSearch
    }

    func setHostWindow(_ window: NSWindow?) {
        if hostWindow !== window {
            hostWindow = window
        }
    }

    func bind(appState: AppState) {
        if boundAppState === appState, flow != nil {
            if sessionCancellable == nil {
                observeSession(of: appState)
            }
            handleSessionChange(to: HomeSearchSessionKey(session: appState.session))
            return
        }
        sessionCancellable?.cancel()
        sessionCancellable = nil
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
        observeSession(of: appState)
    }

    private func observeSession(of appState: AppState) {
        sessionCancellable?.cancel()
        sessionCancellable = appState.$session
            .dropFirst()
            .sink { [weak self] newSession in
                self?.handleSessionChange(to: HomeSearchSessionKey(session: newSession))
            }
    }

    func handleSessionChange(to sessionKey: HomeSearchSessionKey?) {
        if flow?.syncSession(sessionKey) == true {
            HomeWindowSearchFocus.endToolbarSearchInteraction(in: hostWindow)
        }
    }

    func deactivate() {
        sessionCancellable?.cancel()
        sessionCancellable = nil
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
        HomeWindowSearchFocus.focusToolbarSearchField(in: hostWindow)
    }

    @discardableResult
    func submitSearch() -> HomeSearchToken? {
        flow?.submitSearch()
    }

    func clearSearch() {
        _ = flow?.clear()
        HomeWindowSearchFocus.endToolbarSearchInteraction(in: hostWindow)
    }

    func escapeSearch() {
        _ = flow?.escape()
        HomeWindowSearchFocus.endToolbarSearchInteraction(in: hostWindow)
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
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack {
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
        }
        .searchable(
            text: coordinator.queryBinding,
            isPresented: coordinator.searchFocusedBinding,
            placement: .toolbar,
            prompt: "搜索电影 / 剧集"
        )
        .onSubmit(of: .search) {
            coordinator.submitSearch()
        }
        .modifier(
            HomeCommandsModifier(
                canHandleEscape: coordinator.searchState.canHandleEscape,
                isModalPresented: state.detail != nil || state.playback != nil,
                onHostWindowChange: { coordinator.setHostWindow($0) },
                onFocusSearch: { coordinator.focusSearch() },
                onEscape: { coordinator.escapeSearch() }
            )
        )
        .onChange(of: HomeSearchSessionKey(session: state.session)) { _, newSessionKey in
            coordinator.handleSessionChange(to: newSessionKey)
        }
        .onAppear {
            coordinator.bind(appState: state)
        }
        .onDisappear {
            coordinator.deactivate()
        }
    }
}
