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
/// origins. The catalog therefore pins one `serverURL` per scope: the first one configured. The
/// caller uses the session returned by the catalog for requests and for the cache, never the one
/// it passed in.
public final class VeleServerCatalog: @unchecked Sendable {
    private struct Active {
        let scope: VeleServerScope
        let session: VeleSession
    }

    // Different UserDefaults objects can refer to the same suite. Serialize whole operations
    // in this process and read the suite on each access, including reads from defaults observers.
    private static let lock = NSRecursiveLock()
    private static let importedLegacySessionKey = "vele.serverCatalog.importedLegacySession"
    private static let sessionEntryPrefix = "\(veleServerCatalogSessionsKey)."
    private let defaults: UserDefaults

    public let cache: VeleCache

    public var activeScope: VeleServerScope? {
        Self.lock.withLock { active?.scope }
    }

    public var activeSession: VeleSession? {
        Self.lock.withLock { active?.session }
    }

    public var configuredScopes: [VeleServerScope] {
        Self.lock.withLock { sortedScopes(scopesFromSessionEntries()) }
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
        Self.lock.withLock {
            let activated = activateLocked(scope)
            reconcileScopeIndexIfNeeded()
            return activated
        }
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
            clearCacheSpellings(for: scope, baseSession: session)
            // Other accounts on this origin may still need these spellings for their own logout.
            if !scopesFromSessionEntries().contains(where: { $0 != scope && $0.normalizedOrigin == scope.normalizedOrigin }) {
                defaults.removeObject(forKey: scope.equivalentURLsKey)
            }
            reconcileScopeIndexIfNeeded()
        }
    }

    // MARK: - Address hygiene

    /// Drops user info and query from a server address; path, port, fragment and trailing slashes stay.
    static func addressForStorage(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }

        if var components = URLComponents(string: trimmed),
           let scheme = components.scheme, !scheme.isEmpty {
            components.user = nil
            components.password = nil
            components.query = nil
            components.queryItems = nil
            if let rebuilt = components.string, !rebuilt.isEmpty {
                return rebuilt
            }
        }
        return stripSensitiveAddressFallback(trimmed)
    }

    /// Strips credentials and query without re-encoding path or fragment bytes.
    static func spellingForAliasTracking(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }
        return stripSensitiveAddressFallback(trimmed)
    }

    private static func stripSensitiveAddressFallback(_ trimmed: String) -> String {
        let fragment: String?
        let withoutFragment: String
        if let fragmentIndex = trimmed.firstIndex(of: "#") {
            withoutFragment = String(trimmed[..<fragmentIndex])
            fragment = String(trimmed[fragmentIndex...])
        } else {
            withoutFragment = trimmed
            fragment = nil
        }

        var base = withoutFragment
        if let queryIndex = base.firstIndex(of: "?") {
            base = String(base[..<queryIndex])
        }
        base = stripUserInfoFromAuthority(base)
        if let fragment {
            return base + fragment
        }
        return base
    }

    private static func stripUserInfoFromAuthority(_ value: String) -> String {
        guard let schemeRange = value.range(of: "://") else { return value }
        let prefix = value[..<schemeRange.upperBound]
        let afterScheme = value[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let remainder = afterScheme[authorityEnd...]
        guard let atIndex = authority.lastIndex(of: "@") else { return value }
        let hostPart = authority[authority.index(after: atIndex)...]
        return String(prefix) + String(hostPart) + String(remainder)
    }

    private func prepareSession(_ session: VeleSession) -> (prepared: VeleSession, rawURL: String) {
        let rawURL = session.serverURL
        var prepared = session
        prepared.serverURL = Self.addressForStorage(rawURL)
        return (prepared, rawURL)
    }

    private func clearCacheForSensitiveSpelling(rawURL: String, template: VeleSession) {
        let clean = Self.addressForStorage(rawURL)
        guard !rawURL.utf8.elementsEqual(clean.utf8) else { return }
        var spelling = template
        spelling.serverURL = rawURL
        cache.clear(session: spelling)
    }

    // MARK: - Scope discovery

    private func sortedScopes(_ scopes: [VeleServerScope]) -> [VeleServerScope] {
        scopes.sorted {
            ($0.normalizedOrigin, $0.serverId, $0.userId) < ($1.normalizedOrigin, $1.serverId, $1.userId)
        }
    }

    private func scopesFromSessionEntries() -> [VeleServerScope] {
        let prefix = Self.sessionEntryPrefix
        return defaults.dictionaryRepresentation().keys.compactMap { key in
            guard key.hasPrefix(prefix) else { return nil }
            guard let data = defaults.data(forKey: key),
                  let session = try? JSONDecoder().decode(VeleSession.self, from: data) else { return nil }
            return VeleServerScope(session: session)
        }
    }

    private var storedScopes: [VeleServerScope] {
        decode([VeleServerScope].self, forKey: veleServerCatalogSessionsKey) ?? []
    }

    private func reconcileScopeIndexIfNeeded() {
        let fromEntries = scopesFromSessionEntries()
        let indexed = storedScopes
        guard Set(fromEntries) != Set(indexed) else { return }
        store(sortedScopes(fromEntries), forKey: veleServerCatalogSessionsKey)
    }

    private func storedSession(for scope: VeleServerScope) -> VeleSession? {
        guard var session = decode(VeleSession.self, forKey: scope.sessionKey) else { return nil }
        session.serverURL = Self.addressForStorage(session.serverURL)
        return session
    }

    private func rawStoredSession(for scope: VeleServerScope) -> VeleSession? {
        decode(VeleSession.self, forKey: scope.sessionKey)
    }

    private func equivalentURLs(for scope: VeleServerScope) -> [String] {
        (decode([String].self, forKey: scope.equivalentURLsKey) ?? []).map(Self.spellingForAliasTracking)
    }

    private func equivalentURLsRaw(for scope: VeleServerScope) -> [String] {
        decode([String].self, forKey: scope.equivalentURLsKey) ?? []
    }

    private func storeCleanEquivalentURLs(_ urls: [String], for scope: VeleServerScope) {
        var seen: [Array<UInt8>] = []
        var clean: [String] = []
        for url in urls {
            let stripped = Self.spellingForAliasTracking(url)
            let bytes = Array(stripped.utf8)
            if seen.contains(where: { $0.elementsEqual(bytes) }) { continue }
            seen.append(bytes)
            clean.append(stripped)
        }
        store(clean, forKey: scope.equivalentURLsKey)
    }

    private func clearCacheSpellings(for scope: VeleServerScope, baseSession: VeleSession) {
        var session = baseSession
        cache.clear(session: session)
        if let rawPinned = rawStoredSession(for: scope)?.serverURL,
           !rawPinned.utf8.elementsEqual(session.serverURL.utf8) {
            session.serverURL = rawPinned
            cache.clear(session: session)
            session.serverURL = baseSession.serverURL
        }
        for url in equivalentURLsRaw(for: scope) {
            session.serverURL = url
            guard VeleServerScope(session: session) == scope else { continue }
            cache.clear(session: session)
        }
        session.serverURL = baseSession.serverURL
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
        let (prepared, rawIncomingURL) = prepareSession(session)
        let scope = VeleServerScope(session: prepared)
        clearCacheForSensitiveSpelling(rawURL: rawIncomingURL, template: prepared)

        guard let existingRaw = rawStoredSession(for: scope) else {
            store(prepared, forKey: scope.sessionKey)
            reconcileScopeIndexIfNeeded()
            return scope
        }

        let pinnedClean = Self.addressForStorage(existingRaw.serverURL)
        let aliasSpelling = Self.spellingForAliasTracking(rawIncomingURL)
        if !pinnedClean.utf8.elementsEqual(aliasSpelling.utf8) {
            var aliases = equivalentURLsRaw(for: scope)
            aliases.append(aliasSpelling)
            storeCleanEquivalentURLs(aliases, for: scope)
        } else {
            storeCleanEquivalentURLs(equivalentURLsRaw(for: scope), for: scope)
        }

        if replaceExisting {
            var stored = prepared
            stored.serverURL = pinnedClean
            store(stored, forKey: scope.sessionKey)
        }
        reconcileScopeIndexIfNeeded()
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