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
    internal struct LegacyFileOps: Sendable {
        let isRegularFile: @Sendable (URL) -> Bool
        let onDiskName: @Sendable (URL) -> String?
        let removeItem: @Sendable (URL) -> Void

        static let live = LegacyFileOps(
            isRegularFile: { url in
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular else {
                    return false
                }
                return true
            },
            onDiskName: { url in
                guard let name = try? url.resourceValues(forKeys: [.nameKey]).name else {
                    return nil
                }
                let parentPath = url.deletingLastPathComponent().path
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parentPath),
                      entries.contains(where: { $0.utf8.elementsEqual(name.utf8) }) else {
                    return nil
                }
                return name
            },
            removeItem: { url in
                try? FileManager.default.removeItem(at: url)
            }
        )
    }

    public static let shared = VeleCache()
    private let fm = FileManager.default
    private let lock = NSLock()
    public let root: URL
    private let legacyFileOps: LegacyFileOps

    public convenience init(root: URL? = nil) {
        self.init(root: root, legacyFileOps: .live)
    }

    internal init(root: URL? = nil, legacyFileOps: LegacyFileOps) {
        self.legacyFileOps = legacyFileOps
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

    private func isValidLegacyKeyComponent(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("."),
              !value.hasSuffix("."),
              !value.contains("..") else {
            return false
        }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isDigit = (0x30...0x39).contains(v)
            let isUpper = (0x41...0x5A).contains(v)
            let isLower = (0x61...0x7A).contains(v)
            if !(isDigit || isUpper || isLower || scalar == "-" || scalar == ".") {
                return false
            }
        }
        return true
    }

    private func legacyHomeTarget(_ session: VeleSession) -> (url: URL, filename: String)? {
        guard isValidLegacyKeyComponent(session.serverId),
              isValidLegacyKeyComponent(session.userId) else {
            return nil
        }
        let filename = "home_\(session.serverId)_\(session.userId).json"
        let candidate = root.appendingPathComponent(filename, isDirectory: false)
        let standardizedRootPath = root.standardizedFileURL.path
        let standardizedCandidate = candidate.standardizedFileURL
        guard standardizedCandidate.lastPathComponent.utf8.elementsEqual(filename.utf8),
              standardizedCandidate.deletingLastPathComponent().path == standardizedRootPath else {
            return nil
        }
        let resolvedRootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedParentPath = standardizedCandidate
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard resolvedParentPath == resolvedRootPath else {
            return nil
        }
        return (standardizedCandidate, filename)
    }

    internal func legacyHomeFile(_ session: VeleSession) -> URL? {
        legacyHomeTarget(session)?.url
    }

    private func removeRegularFileIfPresent(at url: URL, expectedFilename: String) {
        guard legacyFileOps.isRegularFile(url),
              let onDiskName = legacyFileOps.onDiskName(url),
              onDiskName.utf8.elementsEqual(expectedFilename.utf8) else {
            return
        }
        legacyFileOps.removeItem(url)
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
            if let legacy = legacyHomeTarget(session) {
                removeRegularFileIfPresent(at: legacy.url, expectedFilename: legacy.filename)
            }
        }
    }
}
