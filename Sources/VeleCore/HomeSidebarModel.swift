import Foundation

public struct HomeSidebarModel: Sendable {
    public enum Destination: Hashable, Sendable {
        case home
        case library(String)
        case search
    }

    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: Destination
        public let title: String
        public let isEnabled: Bool
    }

    public enum Action: Equatable, Sendable {
        case scrollToTop
        case scrollToRow(String)
        case focusSearch
    }

    public private(set) var serverName = ""
    public private(set) var entries: [Entry] = []
    private var sessionKey: HomeSearchSessionKey?
    private var homeSelection: Destination = .home

    public init() {}

    public mutating func update(session: VeleSession?, libraries: [VeleItem], rows: [VeleHomeRow]) {
        let newKey = HomeSearchSessionKey(session: session)
        let rowIDs = Set(rows.map(\.id))
        var seen = Set<String>()
        var items = [Entry(id: .home, title: "首页", isEnabled: true)]
        for library in libraries where seen.insert(library.id).inserted {
            let rowID = VeleHomeLoader.latestRowId(for: library.id)
            items.append(Entry(
                id: .library(library.id),
                title: library.name.isEmpty ? "未命名媒体库" : library.name,
                isEnabled: rowIDs.contains(rowID)
            ))
        }
        items.append(Entry(id: .search, title: "搜索", isEnabled: true))

        entries = items
        serverName = session?.serverName ?? ""
        if newKey != sessionKey || !isEnabled(homeSelection) {
            homeSelection = .home
        }
        sessionKey = newKey
    }

    public func selection(isShowingSearch: Bool) -> Destination {
        isShowingSearch ? .search : homeSelection
    }

    public mutating func choose(_ destination: Destination) -> Action? {
        guard isEnabled(destination) else { return nil }
        switch destination {
        case .search:
            return .focusSearch
        case .home:
            homeSelection = .home
            return .scrollToTop
        case .library(let id):
            homeSelection = destination
            return .scrollToRow(VeleHomeLoader.latestRowId(for: id))
        }
    }

    private func isEnabled(_ destination: Destination) -> Bool {
        entries.contains { $0.id == destination && $0.isEnabled }
    }
}
