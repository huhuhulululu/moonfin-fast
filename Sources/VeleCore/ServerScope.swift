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
        let address = VeleServerCatalog.addressForStorage(session.serverURL)
        self.init(
            normalizedOrigin: HomeSearchSessionKey.normalizeOrigin(address),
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
/// origins. The catalog pins the first spelling per scope after removing user info and query.
/// The caller uses the session returned by the catalog for requests and for the cache, never the
/// one it passed in.
public final class VeleServerCatalog: @unchecked Sendable {
    private struct Entry {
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
        Self.lock.withLock { scopesFromSessionEntries() }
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
            let scope = configureLocked(session).scope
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
            let scopes = reconcileScopeIndexIfNeeded()
            guard let session = storedSession(for: scope, repair: true) else { return false }
            updateAliases(for: Entry(scope: scope, session: session), among: scopes)
            guard !session.token.isEmpty else { return false }
            storedActiveScope = scope
            return true
        }
    }

    /// Configures the session and makes its scope active. A session without a token leaves no
    /// active scope.
    public func activate(session: VeleSession) {
        Self.lock.withLock {
            let scope = configureLocked(session).scope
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

            let entry = configureLocked(session, replaceExisting: false)
            if active == nil && !entry.session.token.isEmpty {
                storedActiveScope = entry.scope
            }
            defaults.set(true, forKey: Self.importedLegacySessionKey)
        }
    }

    /// Clears the active session, its stored token and its scope's cache files. The server stays
    /// configured, but needs a new login before it can be activated again.
    public func logout() {
        Self.lock.withLock {
            let scopes = reconcileScopeIndexIfNeeded()
            guard let current = active else { return }
            var session = current.session
            session.token = ""
            store(session, forKey: current.scope.sessionKey)
            storedActiveScope = nil

            // The unhashed legacy home file has only server and user IDs. It cannot be assigned
            // to an origin and is never read. Logging out any scope with those IDs may delete it.
            cache.clear(session: session)
            updateAliases(for: current, among: scopes, loggingOut: true)
        }
    }

    // MARK: - Address hygiene

    // Work on the original text even for malformed addresses. Rebuilding with URLComponents
    // can percent-encode the path or fragment and change the cache filename.
    static func addressForStorage(_ raw: String) -> String {
        guard raw.unicodeScalars.contains("?") || raw.unicodeScalars.contains("@") else { return raw }
        var address = raw
        let beforeFragment = raw.unicodeScalars.prefix { $0 != "#" }
        if let query = beforeFragment.firstIndex(of: "?") {
            address.unicodeScalars.removeSubrange(query..<beforeFragment.endIndex)
        }

        let base = address.unicodeScalars.prefix { $0 != "#" }
        guard let slash = base.firstIndex(of: "/"),
              base[slash...].starts(with: "//".unicodeScalars),
              base[..<slash].last == ":" || base[..<slash].allSatisfy({ $0.properties.isWhitespace })
        else { return address }

        let authority = base[slash...].dropFirst(2).prefix { $0 != "/" }
        if let at = authority.lastIndex(of: "@") {
            address.unicodeScalars.removeSubrange(authority.startIndex...at)
        }
        return address
    }

    private func cleanSession(_ raw: VeleSession) -> VeleSession {
        var session = raw
        session.serverURL = Self.addressForStorage(raw.serverURL)
        if !session.serverURL.utf8.elementsEqual(raw.serverURL.utf8) {
            cache.clear(session: raw)
        }
        return session
    }

    // MARK: - Scope discovery

    private func scopesFromSessionEntries() -> [VeleServerScope] {
        let decoder = JSONDecoder()
        return defaults.dictionaryRepresentation().compactMap { key, value -> VeleServerScope? in
            guard key.hasPrefix(Self.sessionEntryPrefix), let data = value as? Data,
                  let session = try? decoder.decode(VeleSession.self, from: data) else { return nil }
            let scope = VeleServerScope(session: session)
            return scope.sessionKey == key ? scope : nil
        }.sorted {
            ($0.normalizedOrigin, $0.serverId, $0.userId) < ($1.normalizedOrigin, $1.serverId, $1.userId)
        }
    }

    private func reconcileScopeIndexIfNeeded() -> [VeleServerScope] {
        let scopes = scopesFromSessionEntries()
        if scopes.isEmpty && defaults.object(forKey: veleServerCatalogSessionsKey) == nil { return scopes }
        if decode([VeleServerScope].self, forKey: veleServerCatalogSessionsKey) != scopes {
            store(scopes, forKey: veleServerCatalogSessionsKey)
        }
        return scopes
    }

    private func storedSession(for scope: VeleServerScope, repair: Bool = false) -> VeleSession? {
        guard let raw = decode(VeleSession.self, forKey: scope.sessionKey),
              VeleServerScope(session: raw) == scope else { return nil }
        let session = cleanSession(raw)
        if repair && !raw.serverURL.utf8.elementsEqual(session.serverURL.utf8) {
            store(session, forKey: scope.sessionKey)
        }
        return session
    }

    // Aliases are shared by all accounts at this origin, but each has its own cache files.
    private func updateAliases(
        for entry: Entry, among scopes: [VeleServerScope], adding alias: String? = nil, loggingOut: Bool = false
    ) {
        let key = entry.scope.equivalentURLsKey
        let stored = decode([String].self, forKey: key) ?? []
        var urls = stored
        if let alias { urls.append(alias) }
        guard !urls.isEmpty else { return }

        let origin = entry.scope.normalizedOrigin
        let peers = scopes.filter { $0.normalizedOrigin == origin }
        var seen = Set<Data>()
        var cleaned: [String] = []
        for raw in urls {
            let address = Self.addressForStorage(raw)
            guard HomeSearchSessionKey.normalizeOrigin(address) == origin else { continue }
            if !raw.utf8.elementsEqual(address.utf8) {
                var spelling = entry.session
                spelling.serverURL = raw
                for peer in peers {
                    spelling.serverId = peer.serverId
                    spelling.userId = peer.userId
                    cache.clear(session: spelling)
                }
            }
            guard seen.insert(Data(address.utf8)).inserted else { continue }
            cleaned.append(address)
            if loggingOut {
                var spelling = entry.session
                spelling.serverURL = address
                cache.clear(session: spelling)
            }
        }
        if loggingOut && peers.count == 1 {
            defaults.removeObject(forKey: key)
        } else if !cleaned.elementsEqual(stored, by: { $0.utf8.elementsEqual($1.utf8) }) {
            store(cleaned, forKey: key)
        }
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

    private var active: Entry? {
        guard let scope = storedActiveScope, let session = storedSession(for: scope),
              !session.token.isEmpty else { return nil }
        return Entry(scope: scope, session: session)
    }

    private func configureLocked(_ session: VeleSession, replaceExisting: Bool = true) -> Entry {
        let incoming = cleanSession(session)
        let scope = VeleServerScope(session: incoming)
        var stored = incoming
        if let existing = storedSession(for: scope) {
            if !replaceExisting { stored = existing }
            stored.serverURL = existing.serverURL
        }
        store(stored, forKey: scope.sessionKey)
        let entry = Entry(scope: scope, session: stored)
        let alias = stored.serverURL.utf8.elementsEqual(incoming.serverURL.utf8) ? nil : incoming.serverURL
        let scopes = reconcileScopeIndexIfNeeded()
        updateAliases(for: entry, among: scopes, adding: alias)
        return entry
    }

    private func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func store<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
