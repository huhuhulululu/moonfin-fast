import Combine
import SwiftUI
import VeleCore

@MainActor
final class HomeSearchCoordinator: ObservableObject {
    @Published private(set) var searchState = HomeSearchState()

    private weak var boundAppState: AppState?
    private var flow: HomeSearchFlow<VeleItem>?
    private var sessionCancellable: AnyCancellable?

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
        flow = HomeSearchFlow<VeleItem>(
            currentSession: { [weak appState] in
                HomeSearchSessionKey(session: appState?.session)
            },
            onStateChange: { [weak self] newState in
                self?.searchState = newState
            },
            onResultsChange: { [weak appState] items in
                appState?.searchResults = items
            },
            onLoadingChange: { [weak appState] loading in
                appState?.searching = loading
            },
            performSearch: { [weak appState] query in
                guard let client = appState?.client else {
                    throw VeleError.http(-1, "未连接服务器")
                }
                return try await client.items(searchTerm: query, limit: 60)
            },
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
            HomeWindowSearchFocus.endToolbarSearchInteraction()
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
    }

    func submitSearch() {
        _ = flow?.submitSearch()
    }

    func clearSearch() {
        _ = flow?.clear()
        HomeWindowSearchFocus.endToolbarSearchInteraction()
    }

    func escapeSearch() {
        _ = flow?.escape()
        HomeWindowSearchFocus.endToolbarSearchInteraction()
    }

    func refreshHome() {
        _ = flow?.refresh()
    }

    func retry(hasHomeError: Bool) {
        _ = flow?.retry(hasHomeError: hasHomeError)
    }

    func cancelAll() {
        flow?.cancelAll()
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
                        isSearching: coordinator.searchState.isSearching,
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
                onFocusSearch: { coordinator.focusSearch() },
                onEscape: { coordinator.escapeSearch() }
            )
        )
        .onChange(of: coordinator.searchState.focusRevision) { _, _ in
            HomeWindowSearchFocus.focusToolbarSearchField()
        }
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
