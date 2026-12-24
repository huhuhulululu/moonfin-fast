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

public final class VeleServerCatalog: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var sessionsByScope: [VeleServerScope: VeleSession]

    public let cache: VeleCache

    public private(set) var activeScope: VeleServerScope?
    public private(set) var activeSession: VeleSession?

    public var configuredScopes: [VeleServerScope] {
        lock.withLock {
            sessionsByScope.keys.sorted {
                $0.normalizedOrigin != $1.normalizedOrigin
                    ? $0.normalizedOrigin < $1.normalizedOrigin
                    : ($0.serverId != $1.serverId ? $0.serverId < $1.serverId : $0.userId < $1.userId)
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
        self.sessionsByScope = [:]
        self.activeScope = nil
        self.activeSession = nil
        restoreFromDefaults()
    }

    public func configure(_ session: VeleSession) {
        let scope = VeleServerScope(session: session)
        lock.withLock {
            sessionsByScope[scope] = session
            persistLocked()
        }
    }

    public func session(for scope: VeleServerScope) -> VeleSession? {
        lock.withLock { sessionsByScope[scope] }
    }

    @discardableResult
    public func activate(_ scope: VeleServerScope) -> Bool {
        lock.withLock {
            guard let session = sessionsByScope[scope] else { return false }
            activeScope = scope
            activeSession = session
            persistActiveScopeLocked()
            return true
        }
    }

    public func activate(session: VeleSession) {
        configure(session)
        _ = activate(VeleServerScope(session: session))
    }

    public func logout() {
        lock.withLock {
            if let session = activeSession {
                cache.clear(session: session)
            }
            activeScope = nil
            activeSession = nil
            persistActiveScopeLocked()
        }
    }

    private func restoreFromDefaults() {
        lock.withLock {
            if let data = defaults.data(forKey: veleServerCatalogSessionsKey),
               let decoded = try? JSONDecoder().decode([VeleSession].self, from: data) {
                var map: [VeleServerScope: VeleSession] = [:]
                for session in decoded {
                    map[VeleServerScope(session: session)] = session
                }
                sessionsByScope = map
            }

            if let data = defaults.data(forKey: veleServerCatalogActiveScopeKey),
               let scope = try? JSONDecoder().decode(VeleServerScope.self, from: data),
               let session = sessionsByScope[scope] {
                activeScope = scope
                activeSession = session
            } else {
                activeScope = nil
                activeSession = nil
            }
        }
    }

    private func persistLocked() {
        let ordered = sessionsByScope.keys.sorted {
            $0.normalizedOrigin != $1.normalizedOrigin
                ? $0.normalizedOrigin < $1.normalizedOrigin
                : ($0.serverId != $1.serverId ? $0.serverId < $1.serverId : $0.userId < $1.userId)
        }
        let sessions = ordered.compactMap { sessionsByScope[$0] }
        if let data = try? JSONEncoder().encode(sessions) {
            defaults.set(data, forKey: veleServerCatalogSessionsKey)
        }
        persistActiveScopeLocked()
    }

    private func persistActiveScopeLocked() {
        if let scope = activeScope, let data = try? JSONEncoder().encode(scope) {
            defaults.set(data, forKey: veleServerCatalogActiveScopeKey)
        } else {
            defaults.removeObject(forKey: veleServerCatalogActiveScopeKey)
        }
    }
}