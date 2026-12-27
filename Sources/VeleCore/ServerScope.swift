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

private extension VeleServerScope {
    // Base64 keeps the separator out of each component. Canonically equal Swift strings
    // must address the same entry even when their UTF-8 spellings differ.
    static func keyComponent(_ value: String) -> String {
        Data(value.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()
    }

    var sessionKey: String {
        let suffix = [normalizedOrigin, serverId, userId].map(Self.keyComponent).joined(separator: ".")
        return "\(veleServerCatalogSessionsKey).\(suffix)"
    }

    var equivalentURLsKey: String {
        "\(veleServerCatalogEquivalentURLsKey).\(Self.keyComponent(normalizedOrigin))"
    }
}

/// Configured servers and the active one, persisted in an injected suite.
/// The catalog does not isolate cookies or requests between servers.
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

    // Different UserDefaults objects can refer to the same suite. Serialize whole operations
    // in this process and read the suite on each access, including reads from defaults observers.
    private static let lock = NSRecursiveLock()
    private static let importedLegacySessionKey = "vele.serverCatalog.importedLegacySession"
    private let defaults: UserDefaults

    public let cache: VeleCache

    public var activeScope: VeleServerScope? {
        Self.lock.withLock { active?.scope }
    }

    public var activeSession: VeleSession? {
        Self.lock.withLock { active?.session }
    }

    public var configuredScopes: [VeleServerScope] {
        Self.lock.withLock {
            storedScopes.sorted {
                ($0.normalizedOrigin, $0.serverId, $0.userId) < ($1.normalizedOrigin, $1.serverId, $1.userId)
            }
        }
    }

    public init(defaults: UserDefaults, cache: VeleCache) {
        precondition(
            defaults !== UserDefaults.standard,
            "VeleServerCatalog must use an isolated UserDefaults suite, not .standard"
        )
        self.defaults = defaults
        self.cache = cache
    }

    /// Adds the server, or replaces the stored session of its scope. If that scope is active, the
    /// active session is updated as well; without a token it stops being active.
    public func configure(_ session: VeleSession) {
        Self.lock.withLock {
            let scope = configureLocked(session)
            if session.token.isEmpty && storedActiveScope == scope {
                storedActiveScope = nil
            }
        }
    }

    /// The stored session with the scope's pinned `serverURL`. Its token is empty after a logout.
    public func session(for scope: VeleServerScope) -> VeleSession? {
        Self.lock.withLock { storedSession(for: scope) }
    }

    /// Returns false, leaving the active scope unchanged, when the scope is not configured or has
    /// no token because it was logged out.
    @discardableResult
    public func activate(_ scope: VeleServerScope) -> Bool {
        Self.lock.withLock { activateLocked(scope) }
    }

    /// Configures the session and makes its scope active. A session without a token leaves no
    /// active scope.
    public func activate(session: VeleSession) {
        Self.lock.withLock {
            let scope = configureLocked(session)
            storedActiveScope = session.token.isEmpty ? nil : scope
        }
    }

    /// At app startup the caller will pass the old `veleSessionKey` value. The first usable
    /// value counts once per suite, even if its scope already has a session or was logged out.
    public func importLegacySession(_ data: Data?) {
        Self.lock.withLock {
            guard !defaults.bool(forKey: Self.importedLegacySessionKey),
                  let data, let session = try? JSONDecoder().decode(VeleSession.self, from: data),
                  !session.token.isEmpty else { return }

            let scope = configureLocked(session, replaceExisting: false)
            if active == nil {
                _ = activateLocked(scope)
            }
            defaults.set(true, forKey: Self.importedLegacySessionKey)
        }
    }

    /// Clears the active session, its stored token and its scope's cache files. The server stays
    /// configured, but needs a new login before it can be activated again.
    public func logout() {
        Self.lock.withLock {
            guard let current = active else { return }
            let scope = current.scope
            var session = current.session
            session.token = ""
            store(session, forKey: scope.sessionKey)
            storedActiveScope = nil

            // The unhashed legacy home file has only server and user IDs. It cannot be assigned
            // to an origin and is never read. Logging out any scope with those IDs may delete it.
            cache.clear(session: session)
            for url in equivalentURLs(for: scope) {
                session.serverURL = url
                guard VeleServerScope(session: session) == scope else { continue }
                cache.clear(session: session)
            }
            // Other accounts on this origin may still need these spellings for their own logout.
            if !storedScopes.contains(where: { $0 != scope && $0.normalizedOrigin == scope.normalizedOrigin }) {
                defaults.removeObject(forKey: scope.equivalentURLsKey)
            }
        }
    }

    // Only the index of scopes is shared. Tokens live exclusively in individual session entries.
    private var storedScopes: [VeleServerScope] {
        decode([VeleServerScope].self, forKey: veleServerCatalogSessionsKey) ?? []
    }

    private func storedSession(for scope: VeleServerScope) -> VeleSession? {
        decode(VeleSession.self, forKey: scope.sessionKey)
    }

    private func equivalentURLs(for scope: VeleServerScope) -> [String] {
        decode([String].self, forKey: scope.equivalentURLsKey) ?? []
    }

    private var storedActiveScope: VeleServerScope? {
        get { decode(VeleServerScope.self, forKey: veleServerCatalogActiveScopeKey) }
        set {
            if let newValue {
                store(newValue, forKey: veleServerCatalogActiveScopeKey)
            } else {
                defaults.removeObject(forKey: veleServerCatalogActiveScopeKey)
            }
        }
    }

    private var active: Active? {
        guard let scope = storedActiveScope, let session = storedSession(for: scope),
              !session.token.isEmpty else { return nil }
        return Active(scope: scope, session: session)
    }

    private func configureLocked(_ session: VeleSession, replaceExisting: Bool = true) -> VeleServerScope {
        let scope = VeleServerScope(session: session)
        guard let existing = storedSession(for: scope) else {
            store(session, forKey: scope.sessionKey)
            var scopes = storedScopes
            if !scopes.contains(scope) {
                scopes.append(scope)
                store(scopes, forKey: veleServerCatalogSessionsKey)
            }
            return scope
        }

        // Cache filenames depend on the exact bytes, including canonically equivalent spellings.
        let spelling = session.serverURL.utf8
        if !existing.serverURL.utf8.elementsEqual(spelling) {
            var aliases = equivalentURLs(for: scope)
            if !aliases.contains(where: { $0.utf8.elementsEqual(spelling) }) {
                aliases.append(session.serverURL)
                store(aliases, forKey: scope.equivalentURLsKey)
            }
        }
        if replaceExisting {
            var stored = session
            stored.serverURL = existing.serverURL
            store(stored, forKey: scope.sessionKey)
        }
        return scope
    }

    private func activateLocked(_ scope: VeleServerScope) -> Bool {
        guard let session = storedSession(for: scope), !session.token.isEmpty else { return false }
        storedActiveScope = scope
        return true
    }

    private func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func store<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
