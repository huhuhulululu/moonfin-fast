import Foundation

public struct VeleRowResult: Sendable {
    public let id: String
    public let title: String
    public let items: [VeleItem]

    public init(id: String, title: String, items: [VeleItem]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

public struct VeleRowSpec {
    public let id: String
    public let title: String
    public let load: () async -> [VeleItem]

    public init(id: String, title: String, load: @escaping () async -> [VeleItem]) {
        self.id = id
        self.title = title
        self.load = load
    }
}

public enum VeleHomeLoader {
    public static func rowSpecs(client: VeleClient, libraries: [VeleItem]) -> [VeleRowSpec] {
        var specs: [VeleRowSpec] = []
        specs.append(VeleRowSpec(id: "resume", title: "继续观看") {
            (try? await client.resume(limit: 20)) ?? []
        })
        specs.append(VeleRowSpec(id: "nextup", title: "接下来") {
            (try? await client.nextUp(limit: 20)) ?? []
        })
        let libs = libraries.filter {
            let ct = ($0.collectionType ?? "").lowercased()
            return ct == "movies" || ct == "tvshows"
        }.prefix(4)
        for lib in libs {
            specs.append(VeleRowSpec(id: "latest-\(lib.id)", title: "最新 · \(lib.name)") {
                (try? await client.latest(parentId: lib.id, limit: 20)) ?? []
            })
        }
        return specs
    }

    public static func loadRows(
        specs: [VeleRowSpec],
        maxConcurrency: Int = 6,
        onRow: @escaping (VeleRowResult) async -> Void
    ) async {
        let limit = max(1, maxConcurrency)
        await withTaskGroup(of: VeleRowResult?.self) { group in
            var it = specs.makeIterator()
            var active = 0
            while let spec = it.next() {
                if active >= limit {
                    if let outer = await group.next(), let r = outer {
                        await onRow(r)
                    }
                    active -= 1
                }
                group.addTask {
                    let items = await spec.load()
                    if items.isEmpty { return nil }
                    return VeleRowResult(id: spec.id, title: spec.title, items: items)
                }
                active += 1
            }
            while active > 0 {
                if let outer = await group.next(), let r = outer {
                    await onRow(r)
                }
                active -= 1
            }
        }
    }
}
