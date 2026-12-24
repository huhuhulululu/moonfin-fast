import Foundation

public struct VeleServerScope: Hashable, Codable, Sendable, Equatable {
    public let normalizedOrigin: String
    public let serverId: String
    public let userId: String

    public init(normalizedOrigin: String, serverId: String, userId: String) {
        self.normalizedOrigin = normalizedOrigin
        self.serverId = serverId
        self.userId = userId
    }

    public init(session: VeleSession) {
        self.init(
            normalizedOrigin: HomeSearchSessionKey.normalizeOrigin(session.serverURL),
            serverId: session.serverId,
            userId: session.userId
        )
    }
}

public let veleServerCatalogSessionsKey = "vele.serverCatalog.sessions"
public let veleServerCatalogActiveScopeKey = "vele.serverCatalog.activeScope"
public let veleServerCatalogEquivalentURLsKey = "vele.serverCatalog.equivalentURLs"

/// Configured servers and the active one, persisted in an injected suite.
///
/// `VeleCache` keys its files on the exact `serverURL` string, while a scope compares normalized
/// origins. The catalog therefore pins one `serverURL` per scope: the first one configured. Read and
/// write the cache with the session returned by `activeSession` or `session(for:)`, so every
/// spelling of the same origin shares one set of files.
public final class VeleServerCatalog: @unchecked Sendable {
    private struct Active {
        let scope: VeleServerScope
        let session: VeleSession
    }

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var sessionsByScope: [VeleServerScope: VeleSession] = [:]
    /// Other spellings of a scope's origin seen since its last logout. A caller may have written
    /// cache files under them, so logout clears those too.
    private var equivalentURLs: Set<String> = []
    private var active: Active?

    public let cache: VeleCache

    public var activeScope: VeleServerScope? {
        lock.withLock { active?.scope }
    }

    public var activeSession: VeleSession? {
        lock.withLock { active?.session }
    }

    public var configuredScopes: [VeleServerScope] {
        lock.withLock { sortedScopesLocked() }
    }

    public init(defaults: UserDefaults, cache: VeleCache) {
        precondition(
            defaults !== UserDefaults.standard,
            "VeleServerCatalog must use an isolated UserDefaults suite, not .standard"
        )
        self.defaults = defaults
        self.cache = cache
        restoreFromDefaults()
    }

    /// Adds the server, or replaces the stored session of its scope. If that scope is active, the
    /// active session is updated as well; without a token it stops being active.
    public func configure(_ session: VeleSession) {
        lock.withLock {
            let scope = configureLocked(session)
            if active?.scope == scope {
                activateLocked(scope)
            }
            persistLocked()
        }
    }

    /// The stored session with the scope's pinned `serverURL`. Its token is empty after a logout.
    public func session(for scope: VeleServerScope) -> VeleSession? {
        lock.withLock { sessionsByScope[scope] }
    }

    /// Returns false, leaving the active scope unchanged, when the scope is not configured or has
    /// no token because it was logged out.
    @discardableResult
    public func activate(_ scope: VeleServerScope) -> Bool {
        lock.withLock {
            guard let session = sessionsByScope[scope], !session.token.isEmpty else { return false }
            activateLocked(scope)
            persistLocked()
            return true
        }
    }

    /// Configures the session and makes its scope active. A session without a token leaves no
    /// active scope.
    public func activate(session: VeleSession) {
        lock.withLock {
            activateLocked(configureLocked(session))
            persistLocked()
        }
    }

    /// Clears the active session, its stored token and its scope's cache files. The server stays
    /// configured, but needs a new login before it can be activated again.
    public func logout() {
        lock.withLock {
            guard let current = active else { return }
            cache.clear(session: current.session)
            for url in equivalentURLs {
                var alias = current.session
                alias.serverURL = url
                guard VeleServerScope(session: alias) == current.scope else { continue }
                cache.clear(session: alias)
            }
            // The same spelling can belong to another account on this server, so forget it only
            // when no other configured scope shares the origin.
            let origin = current.scope.normalizedOrigin
            if !sessionsByScope.keys.contains(where: { $0 != current.scope && $0.normalizedOrigin == origin }) {
                equivalentURLs = equivalentURLs.filter { HomeSearchSessionKey.normalizeOrigin($0) != origin }
            }
            sessionsByScope[current.scope]?.token = ""
            active = nil
            persistLocked()
        }
    }

    private func configureLocked(_ session: VeleSession) -> VeleServerScope {
        let scope = VeleServerScope(session: session)
        var stored = session
        if let pinnedURL = sessionsByScope[scope]?.serverURL, pinnedURL != session.serverURL {
            equivalentURLs.insert(session.serverURL)
            stored.serverURL = pinnedURL
        }
        sessionsByScope[scope] = stored
        return scope
    }

    private func activateLocked(_ scope: VeleServerScope) {
        if let session = sessionsByScope[scope], !session.token.isEmpty {
            active = Active(scope: scope, session: session)
        } else {
            active = nil
        }
    }

    private func sortedScopesLocked() -> [VeleServerScope] {
        sessionsByScope.keys.sorted {
            ($0.normalizedOrigin, $0.serverId, $0.userId) < ($1.normalizedOrigin, $1.serverId, $1.userId)
        }
    }

    private func restoreFromDefaults() {
        lock.withLock {
            for session in decode([VeleSession].self, forKey: veleServerCatalogSessionsKey) ?? [] {
                sessionsByScope[VeleServerScope(session: session)] = session
            }
            equivalentURLs = Set(decode([String].self, forKey: veleServerCatalogEquivalentURLsKey) ?? [])
            if let scope = decode(VeleServerScope.self, forKey: veleServerCatalogActiveScopeKey) {
                activateLocked(scope)
            }
        }
    }

    private func persistLocked() {
        store(sortedScopesLocked().compactMap { sessionsByScope[$0] }, forKey: veleServerCatalogSessionsKey)
        store(equivalentURLs.sorted(), forKey: veleServerCatalogEquivalentURLsKey)
        if let scope = active?.scope {
            store(scope, forKey: veleServerCatalogActiveScopeKey)
        } else {
            defaults.removeObject(forKey: veleServerCatalogActiveScopeKey)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func store<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
