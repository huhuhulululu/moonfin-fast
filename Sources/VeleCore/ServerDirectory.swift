import Foundation

public struct ServerScope: Equatable, Hashable, Sendable, Codable {
    public var serverURL: String
    public var serverId: String
    public var userId: String

    public init(serverURL: String, serverId: String, userId: String) {
        self.serverURL = serverURL
        self.serverId = serverId
        self.userId = userId
    }

    public init(session: VeleSession) {
        self.serverURL = session.serverURL
        self.serverId = session.serverId
        self.userId = session.userId
    }

    public static func storageKey(serverURL: String, serverId: String, userId: String) -> String {
        veleHash("\(serverURL)\u{1F}\(serverId)\u{1F}\(userId)")
    }

    public var storageKey: String {
        Self.storageKey(serverURL: serverURL, serverId: serverId, userId: userId)
    }
}

public final class ServerDirectory: @unchecked Sendable {
    private enum Backend {
        case file(URL)
        case defaults(UserDefaults)
    }

    private struct PersistedState: Codable {
        var sessions: [String: VeleSession]
        var activeStorageKey: String?
    }

    private static let persistenceKey = "vele.serverDirectory.state"

    private let backend: Backend
    private let lock = NSLock()

    public init(storeFileURL: URL) {
        backend = .file(storeFileURL)
    }

    public init(defaults: UserDefaults) {
        precondition(
            defaults !== UserDefaults.standard,
            "ServerDirectory must use an isolated UserDefaults suite, not .standard"
        )
        backend = .defaults(defaults)
    }

    public func configuredScopes() -> [ServerScope] {
        lock.lock()
        defer { lock.unlock() }
        let state = loadStateUnlocked()
        return state.sessions.values.map { ServerScope(session: $0) }
            .sorted { $0.storageKey < $1.storageKey }
    }

    @discardableResult
    public func switchTo(scope: ServerScope) -> VeleSession {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        let key = scope.storageKey
        guard let session = state.sessions[key] else {
            preconditionFailure("switchTo requires a configured scope")
        }
        state.activeStorageKey = key
        saveStateUnlocked(state)
        return session
    }

    @discardableResult
    public func logoutActive() -> ServerScope? {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        guard let activeKey = state.activeStorageKey,
              let session = state.sessions.removeValue(forKey: activeKey) else {
            return nil
        }
        state.activeStorageKey = nil
        saveStateUnlocked(state)
        return ServerScope(session: session)
    }

    @discardableResult
    public func importLegacySession(_ session: VeleSession) -> ServerScope {
        lock.lock()
        defer { lock.unlock() }
        var state = loadStateUnlocked()
        let scope = ServerScope(session: session)
        let key = scope.storageKey
        if state.sessions[key] == nil {
            state.sessions[key] = session
            saveStateUnlocked(state)
        }
        return scope
    }

    private func loadStateUnlocked() -> PersistedState {
        switch backend {
        case .file(let url):
            guard let data = try? Data(contentsOf: url),
                  !data.isEmpty,
                  let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
                return PersistedState(sessions: [:], activeStorageKey: nil)
            }
            return decoded
        case .defaults(let defaults):
            guard let data = defaults.data(forKey: Self.persistenceKey),
                  !data.isEmpty,
                  let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
                return PersistedState(sessions: [:], activeStorageKey: nil)
            }
            return decoded
        }
    }

    private func saveStateUnlocked(_ state: PersistedState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        switch backend {
        case .file(let url):
            let parent = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        case .defaults(let defaults):
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }
}