import Foundation

public struct HomeSearchToken: Hashable, Sendable {
    public let generation: UInt64
    public let query: String

    public init(generation: UInt64, query: String) {
        self.generation = generation
        self.query = query
    }
}

public enum HomeRetryAction: Equatable, Sendable {
    case none
    case refreshHome
    case retrySearch(HomeSearchToken)
}

public struct HomeSearchState: Equatable, Sendable {
    public var query: String
    public private(set) var activeQuery: String
    public var isSearchFocused: Bool
    public private(set) var searchError: String?
    public private(set) var hasCompletedSearch: Bool
    public private(set) var generation: UInt64
    public private(set) var activeToken: HomeSearchToken?
    public private(set) var refreshRevision: UInt64
    public private(set) var focusRevision: UInt64

    public init(
        query: String = "",
        activeQuery: String = "",
        isSearchFocused: Bool = false,
        searchError: String? = nil,
        hasCompletedSearch: Bool = false,
        generation: UInt64 = 0,
        activeToken: HomeSearchToken? = nil,
        refreshRevision: UInt64 = 0,
        focusRevision: UInt64 = 0
    ) {
        self.query = query
        self.activeQuery = activeQuery
        self.isSearchFocused = isSearchFocused
        self.searchError = searchError
        self.hasCompletedSearch = hasCompletedSearch
        self.generation = generation
        self.activeToken = activeToken
        self.refreshRevision = refreshRevision
        self.focusRevision = focusRevision
    }

    public var isSearching: Bool {
        activeToken != nil
    }

    public var isShowingSearch: Bool {
        !activeQuery.isEmpty
    }

    public var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var canHandleEscape: Bool {
        isSearchFocused || !query.isEmpty || isShowingSearch || isSearching || searchError != nil
    }

    public mutating func focusSearch() {
        isSearchFocused = true
        focusRevision &+= 1
    }

    @discardableResult
    public mutating func updateQuery(_ newQuery: String) -> Bool {
        query = newQuery
        if trimmedQuery.isEmpty && (isShowingSearch || isSearching || searchError != nil || hasCompletedSearch) {
            _ = clear(keepFocus: isSearchFocused)
            return true
        }
        return false
    }

    @discardableResult
    public mutating func submitSearch() -> HomeSearchToken? {
        let trimmed = trimmedQuery
        if trimmed.isEmpty {
            _ = clear(keepFocus: false)
            return nil
        }
        generation &+= 1
        let token = HomeSearchToken(generation: generation, query: trimmed)
        activeQuery = trimmed
        activeToken = token
        searchError = nil
        hasCompletedSearch = false
        return token
    }

    @discardableResult
    public mutating func clear(keepFocus: Bool = false) -> UInt64 {
        generation &+= 1
        query = ""
        activeQuery = ""
        activeToken = nil
        searchError = nil
        hasCompletedSearch = false
        if !keepFocus {
            isSearchFocused = false
        }
        return generation
    }

    @discardableResult
    public mutating func escape() -> UInt64 {
        clear(keepFocus: false)
    }

    @discardableResult
    public mutating func completeSearch(token: HomeSearchToken) -> Bool {
        guard activeToken == token else { return false }
        activeToken = nil
        searchError = nil
        hasCompletedSearch = true
        return true
    }

    @discardableResult
    public mutating func failSearch(token: HomeSearchToken, message: String) -> Bool {
        guard activeToken == token else { return false }
        activeToken = nil
        searchError = message
        hasCompletedSearch = false
        return true
    }

    @discardableResult
    public mutating func requestRefresh() -> UInt64 {
        refreshRevision &+= 1
        return refreshRevision
    }

    public mutating func retry(hasHomeError: Bool) -> HomeRetryAction {
        if searchError != nil && !activeQuery.isEmpty {
            query = activeQuery
            if let token = submitSearch() {
                return .retrySearch(token)
            }
        }
        if hasHomeError {
            _ = requestRefresh()
            return .refreshHome
        }
        return .none
    }
}

@MainActor
public final class HomeSearchFlow<Item: Sendable> {
    public private(set) var state: HomeSearchState
    private let onStateChange: (HomeSearchState) -> Void
    private let onResultsChange: ([Item]) -> Void
    private let onLoadingChange: (Bool) -> Void
    private let performSearch: (String) async throws -> [Item]
    private let performRefresh: () async -> Void

    private var inFlightTasks: [HomeSearchToken: Task<Void, Never>] = [:]
    private var refreshTask: Task<Void, Never>?

    public init(
        initialState: HomeSearchState = HomeSearchState(),
        onStateChange: @escaping (HomeSearchState) -> Void,
        onResultsChange: @escaping ([Item]) -> Void,
        onLoadingChange: @escaping (Bool) -> Void,
        performSearch: @escaping (String) async throws -> [Item],
        performRefresh: @escaping () async -> Void
    ) {
        self.state = initialState
        self.onStateChange = onStateChange
        self.onResultsChange = onResultsChange
        self.onLoadingChange = onLoadingChange
        self.performSearch = performSearch
        self.performRefresh = performRefresh
    }

    public func focusSearch() {
        state.focusSearch()
        onStateChange(state)
    }

    public func setSearchFocused(_ focused: Bool) {
        guard state.isSearchFocused != focused else { return }
        state.isSearchFocused = focused
        onStateChange(state)
    }

    public func updateQuery(_ newQuery: String) {
        guard state.query != newQuery else { return }
        let cleared = state.updateQuery(newQuery)
        if cleared {
            cancelAllSearchTasks()
            onResultsChange([])
            onLoadingChange(false)
        }
        onStateChange(state)
    }

    @discardableResult
    public func submitSearch() -> HomeSearchToken? {
        cancelAllSearchTasks()
        guard let token = state.submitSearch() else {
            onResultsChange([])
            onLoadingChange(false)
            onStateChange(state)
            return nil
        }
        onResultsChange([])
        onLoadingChange(true)
        onStateChange(state)
        startSearchTask(for: token)
        return token
    }

    @discardableResult
    public func clear(keepFocus: Bool = false) -> UInt64 {
        let gen = state.clear(keepFocus: keepFocus)
        cancelAllSearchTasks()
        onResultsChange([])
        onLoadingChange(false)
        onStateChange(state)
        return gen
    }

    @discardableResult
    public func escape() -> UInt64 {
        clear(keepFocus: false)
    }

    @discardableResult
    public func refresh() -> UInt64 {
        let revision = state.requestRefresh()
        onStateChange(state)
        refreshTask?.cancel()
        refreshTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        return revision
    }

    @discardableResult
    public func retry(hasHomeError: Bool) -> HomeRetryAction {
        let action = state.retry(hasHomeError: hasHomeError)
        switch action {
        case .none:
            return .none
        case .refreshHome:
            onStateChange(state)
            refreshTask?.cancel()
            refreshTask = Task { @MainActor [weak self] in
                await self?.performRefresh()
            }
            return .refreshHome
        case .retrySearch(let token):
            cancelAllSearchTasks()
            onResultsChange([])
            onLoadingChange(true)
            onStateChange(state)
            startSearchTask(for: token)
            return .retrySearch(token)
        }
    }

    public func cancelAll() {
        cancelAllSearchTasks()
        refreshTask?.cancel()
        refreshTask = nil
        _ = state.clear(keepFocus: false)
        onResultsChange([])
        onLoadingChange(false)
        onStateChange(state)
    }

    public func waitForCompletion(of token: HomeSearchToken) async {
        await inFlightTasks[token]?.value
    }

    public func waitForRefresh() async {
        await refreshTask?.value
    }

    private func cancelAllSearchTasks() {
        for task in inFlightTasks.values {
            task.cancel()
        }
    }

    private func startSearchTask(for token: HomeSearchToken) {
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.executeSearch(token: token)
        }
        inFlightTasks[token] = task
    }

    private func executeSearch(token: HomeSearchToken) async {
        defer {
            inFlightTasks.removeValue(forKey: token)
        }
        do {
            let items = try await performSearch(token.query)
            guard state.completeSearch(token: token) else { return }
            onResultsChange(items)
            onLoadingChange(state.isSearching)
            onStateChange(state)
        } catch {
            let message = error.localizedDescription.isEmpty ? "搜索失败" : error.localizedDescription
            guard state.failSearch(token: token, message: message) else { return }
            onResultsChange([])
            onLoadingChange(state.isSearching)
            onStateChange(state)
        }
    }
}
