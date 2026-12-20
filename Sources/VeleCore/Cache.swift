import Foundation

public final class VeleCache {
    public static let shared = VeleCache()
    private let fm = FileManager.default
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

    private func homeFile(_ session: VeleSession) -> URL {
        root.appendingPathComponent("home_\(session.serverId)_\(session.userId).json")
    }

    public func loadHome(session: VeleSession) -> [VeleHomeRow]? {
        guard let data = try? Data(contentsOf: homeFile(session)) else { return nil }
        return try? JSONDecoder().decode([VeleHomeRow].self, from: data)
    }

    public func saveHome(_ rows: [VeleHomeRow], session: VeleSession) {
        guard let data = try? JSONEncoder().encode(rows) else { return }
        try? data.write(to: homeFile(session), options: .atomic)
    }

    public func clear(session: VeleSession) {
        try? fm.removeItem(at: homeFile(session))
    }
}
