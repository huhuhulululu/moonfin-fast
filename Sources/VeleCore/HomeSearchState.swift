import Foundation

public struct HomeSearchSessionKey: Hashable, Sendable {
    private let origin: String
    private let serverId: String
    private let userId: String

    public init(origin: String, serverId: String, userId: String) {
        self.origin = Self.normalizeOrigin(origin)
        self.serverId = serverId
        self.userId = userId
    }

    public init(session: VeleSession) {
        self.init(
            origin: session.serverURL,
            serverId: session.serverId,
            userId: session.userId
        )
    }

    public init?(session: VeleSession?) {
        guard let session else { return nil }
        self.init(session: session)
    }

    public static func normalizeOrigin(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
           let host = components.host?.lowercased(), !host.isEmpty {
            let formattedHost: String
            if host.contains(":"), !host.hasPrefix("[") {
                formattedHost = "[\(host)]"
            } else {
                formattedHost = host
            }

            let portSuffix: String
            if let port = components.port {
                let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
                portSuffix = isDefaultPort ? "" : ":\(port)"
            } else {
                portSuffix = ""
            }

            var path = components.percentEncodedPath
            while path.hasSuffix("/") {
                path.removeLast()
            }

            return "\(scheme)://\(formattedHost)\(portSuffix)\(path)"
        }

        // Fallback for non-standard URL strings: strip query, fragment, and userinfo.
        var stripped = trimmed
        if let fragmentIndex = stripped.firstIndex(of: "#") {
            stripped = String(stripped[..<fragmentIndex])
        }
        if let queryIndex = stripped.firstIndex(of: "?") {
            stripped = String(stripped[..<queryIndex])
        }
        if let schemeRange = stripped.range(of: "://") {
            let afterScheme = stripped[schemeRange.upperBound...]
            let authorityEnd = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
            let authority = afterScheme[..<authorityEnd]
            if let atIndex = authority.lastIndex(of: "@") {
                let hostPart = afterScheme[afterScheme.index(after: atIndex)...]
                stripped = String(stripped[..<schemeRange.upperBound]) + String(hostPart)
            }
        }
        while stripped.hasSuffix("/") {
            stripped.removeLast()
        }
        return stripped.lowercased()
    }
}

extension HomeSearchSessionKey: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "HomeSearchSessionKey(<redacted>)"
    }

    public var debugDescription: String {
        "HomeSearchSessionKey(<redacted>)"
    }
}

public struct HomeSearchToken: Hashable, Sendable {
    public let generation: UInt64
    public let query: String
    public let session: HomeSearchSessionKey?

    public init(
        generation: UInt64,
        query: String,
        session: HomeSearchSessionKey? = nil
    ) {
        self.generation = generation
        self.query = query
        self.session = session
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
    public mutating func submitSearch(session: HomeSearchSessionKey? = nil) -> HomeSearchToken? {
        let trimmed = trimmedQuery
        if trimmed.isEmpty {
            _ = clear(keepFocus: false)
            return nil
        }
        generation &+= 1
        let token = HomeSearchToken(generation: generation, query: trimmed, session: session)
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
    public mutating func completeSearch(
        token: HomeSearchToken,
        currentSession: HomeSearchSessionKey?
    ) -> Bool {
        guard token.session == currentSession, activeToken == token else { return false }
        activeToken = nil
        searchError = nil
        hasCompletedSearch = true
        return true
    }

    @discardableResult
    public mutating func completeSearch(token: HomeSearchToken) -> Bool {
        completeSearch(token: token, currentSession: token.session)
    }

    @discardableResult
    public mutating func failSearch(
        token: HomeSearchToken,
        message: String,
        currentSession: HomeSearchSessionKey?
    ) -> Bool {
        guard token.session == currentSession, activeToken == token else { return false }
        activeToken = nil
        searchError = message
        hasCompletedSearch = false
        return true
    }

    @discardableResult
    public mutating func failSearch(token: HomeSearchToken, message: String) -> Bool {
        failSearch(token: token, message: message, currentSession: token.session)
    }

    @discardableResult
    public mutating func requestRefresh() -> UInt64 {
        refreshRevision &+= 1
        return refreshRevision
    }

    public mutating func retry(
        hasHomeError: Bool,
        session: HomeSearchSessionKey? = nil
    ) -> HomeRetryAction {
        if searchError != nil && !activeQuery.isEmpty {
            query = activeQuery
            if let token = submitSearch(session: session) {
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
    public private(set) var activeSession: HomeSearchSessionKey?
    private let currentSessionProvider: (() -> HomeSearchSessionKey?)?
    private let onStateChange: (HomeSearchState) -> Void
    private let onResultsChange: ([Item]) -> Void
    private let onLoadingChange: (Bool) -> Void
    private let performSearch: (String) async throws -> [Item]
    private let performRefresh: () async -> Void

    private var inFlightTasks: [HomeSearchToken: Task<Void, Never>] = [:]
    private var refreshTask: Task<Void, Never>?

    public init(
        initialState: HomeSearchState = HomeSearchState(),
        currentSession: (() -> HomeSearchSessionKey?)? = nil,
        onStateChange: @escaping (HomeSearchState) -> Void,
        onResultsChange: @escaping ([Item]) -> Void,
        onLoadingChange: @escaping (Bool) -> Void,
        performSearch: @escaping (String) async throws -> [Item],
        performRefresh: @escaping () async -> Void
    ) {
        self.state = initialState
        self.currentSessionProvider = currentSession
        self.activeSession = currentSession?()
        self.onStateChange = onStateChange
        self.onResultsChange = onResultsChange
        self.onLoadingChange = onLoadingChange
        self.performSearch = performSearch
        self.performRefresh = performRefresh
    }

    private var liveSession: HomeSearchSessionKey? {
        if let currentSessionProvider {
            return currentSessionProvider()
        }
        return activeSession
    }

    @discardableResult
    public func syncSession(_ newSession: HomeSearchSessionKey?) -> Bool {
        guard activeSession != newSession else { return false }
        activeSession = newSession
        resetForSessionChange()
        return true
    }

    @discardableResult
    public func syncSession() -> Bool {
        guard let currentSessionProvider else { return false }
        return syncSession(currentSessionProvider())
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
        var sessionChanged = false
        if let currentSessionProvider {
            let resolved = currentSessionProvider()
            if activeSession != resolved {
                activeSession = resolved
                sessionChanged = true
                cancelAllSearchTasks()
                refreshTask?.cancel()
                refreshTask = nil
                _ = state.clear(keepFocus: state.isSearchFocused)
                onResultsChange([])
                onLoadingChange(false)
            }
        }
        guard state.query != newQuery else {
            if sessionChanged {
                onStateChange(state)
            }
            return
        }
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
        if syncSession() {
            return nil
        }
        let resolvedSession: HomeSearchSessionKey?
        if let currentSessionProvider {
            guard let current = currentSessionProvider() else {
                resetForSessionChange()
                return nil
            }
            resolvedSession = current
        } else {
            resolvedSession = activeSession
        }

        cancelAllSearchTasks()
        guard let token = state.submitSearch(session: resolvedSession) else {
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
        _ = syncSession()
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
        if syncSession() {
            return .none
        }
        if currentSessionProvider != nil, activeSession == nil {
            return .none
        }
        let action = state.retry(hasHomeError: hasHomeError, session: activeSession)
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
        if let currentSessionProvider {
            activeSession = currentSessionProvider()
        }
        resetForSessionChange()
    }

    public func waitForCompletion(of token: HomeSearchToken) async {
        await inFlightTasks[token]?.value
    }

    public func waitForRefresh() async {
        await refreshTask?.value
    }

    private func resetForSessionChange() {
        cancelAllSearchTasks()
        refreshTask?.cancel()
        refreshTask = nil
        _ = state.clear(keepFocus: false)
        onResultsChange([])
        onLoadingChange(false)
        onStateChange(state)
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
            let current = liveSession
            guard current == token.session,
                  state.completeSearch(token: token, currentSession: current) else {
                return
            }
            onResultsChange(items)
            onLoadingChange(state.isSearching)
            onStateChange(state)
        } catch {
            let current = liveSession
            let message = error.localizedDescription.isEmpty ? "搜索失败" : error.localizedDescription
            guard current == token.session,
                  state.failSearch(token: token, message: message, currentSession: current) else {
                return
            }
            onResultsChange([])
            onLoadingChange(state.isSearching)
            onStateChange(state)
        }
    }
}
