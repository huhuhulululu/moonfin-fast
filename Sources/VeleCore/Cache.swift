import Foundation

package final class InFlightDownloads<Output> {
    private let lock = NSLock()
    private var tasks: [String: Task<Output, Never>] = [:]

    package init() {}

    package func task(for key: String, download: @escaping @Sendable () async -> Output) -> Task<Output, Never> {
        lock.withLock {
            if let existing = tasks[key] { return existing }
            let task = Task { await download() }
            tasks[key] = task
            return task
        }
    }

    package func finish(_ task: Task<Output, Never>, for key: String) {
        lock.withLock {
            // A slower waiter can resume after a retry has taken the same key.
            guard tasks[key] == task else { return }
            tasks[key] = nil
        }
    }
}

public final class VeleCache: @unchecked Sendable {
    public static let shared = VeleCache()
    private let fm = FileManager.default
    private let lock = NSLock()
    public let root: URL

    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.root = base.appendingPathComponent("org.vele.app", isDirectory: true)
        }
        try? fm.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    private func sessionKey(_ session: VeleSession) -> String {
        veleHash("\(session.serverURL)\u{1F}\(session.serverId)\u{1F}\(session.userId)")
    }

    private func homeFile(_ session: VeleSession) -> URL {
        root.appendingPathComponent("home_\(sessionKey(session)).json")
    }

    private func librariesFile(_ session: VeleSession) -> URL {
        root.appendingPathComponent("libraries_\(sessionKey(session)).json")
    }

    public func loadHome(session: VeleSession) -> [VeleHomeRow]? {
        lock.withLock {
            guard let data = try? Data(contentsOf: homeFile(session)) else { return nil }
            return try? JSONDecoder().decode([VeleHomeRow].self, from: data)
        }
    }

    public func saveHome(_ rows: [VeleHomeRow], session: VeleSession) {
        lock.withLock {
            guard let data = try? JSONEncoder().encode(rows) else { return }
            try? data.write(to: homeFile(session), options: .atomic)
        }
    }

    public func loadLibraries(session: VeleSession) -> [VeleItem]? {
        lock.withLock {
            guard let data = try? Data(contentsOf: librariesFile(session)) else { return nil }
            return try? JSONDecoder().decode([VeleItem].self, from: data)
        }
    }

    public func saveLibraries(_ libraries: [VeleItem], session: VeleSession) {
        lock.withLock {
            guard let data = try? JSONEncoder().encode(libraries) else { return }
            try? data.write(to: librariesFile(session), options: .atomic)
        }
    }

    public func clear(session: VeleSession) {
        lock.withLock {
            try? fm.removeItem(at: homeFile(session))
            try? fm.removeItem(at: librariesFile(session))
        }
    }
}
