import Foundation

public struct HomeSidebarModel: Sendable {
    public static let loadingSectionMessage = "正在加载最新内容…"
    public static let emptySectionMessage = "此处暂无最新内容可展示。"

    public enum Destination: Hashable, Sendable {
        case home
        case library(String)
        case search
    }

    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: Destination
        public let title: String
        public let isEnabled: Bool

        public init(id: Destination, title: String, isEnabled: Bool = true) {
            self.id = id
            self.title = title
            self.isEnabled = isEnabled
        }
    }

    public enum Action: Equatable, Sendable {
        case scrollToTop
        case scrollToRow(String)
        case markSearch
        case focusSearch
    }

    public struct LibraryPlaceholder: Identifiable, Equatable, Sendable {
        public let id: String
        public let libraryID: String
        public let title: String
        public let message: String

        public var accessibilityLabel: String {
            "\(title)，\(message)"
        }
    }

    public enum HomeSection: Identifiable, Sendable {
        case row(VeleHomeRow)
        case placeholder(LibraryPlaceholder)

        public var id: String {
            switch self {
            case .row(let row): row.id
            case .placeholder(let placeholder): placeholder.id
            }
        }
    }

    public enum FocusTarget: Hashable, Sendable {
        case banner(String)
        case card(rowID: String, itemID: String)
        case section(String)
        case fullPage

        public var rowID: String? {
            switch self {
            case .banner: nil
            case .card(let rowID, _): rowID
            case .section(let rowID): rowID
            case .fullPage: nil
            }
        }

        public var bannerID: String? {
            switch self {
            case .banner(let id): id
            case .card, .section, .fullPage: nil
            }
        }
    }

    public private(set) var serverName = ""
    public private(set) var entries: [Entry] = []
    public private(set) var homeSelection: Destination = .home
    public private(set) var isSearchMarked = false
    private var sessionKey: HomeSearchSessionKey?
    private var libraryOrder: [String: Int] = [:]

    public init() {}

    public mutating func update(session: VeleSession?, libraries: [VeleItem], rows: [VeleHomeRow]) {
        let newKey = HomeSearchSessionKey(session: session)
        var seen = Set<String>()
        var order: [String: Int] = [:]
        var items = [Entry(id: .home, title: "首页", isEnabled: true)]
        for library in libraries where seen.insert(library.id).inserted {
            order[library.id] = order.count
            items.append(Entry(
                id: .library(library.id),
                title: library.name.isEmpty ? "未命名媒体库" : library.name,
                isEnabled: true
            ))
        }
        items.append(Entry(id: .search, title: "搜索", isEnabled: true))

        entries = items
        libraryOrder = order
        serverName = session?.serverName ?? ""
        if newKey != sessionKey {
            homeSelection = .home
            isSearchMarked = false
        } else if !contains(homeSelection) {
            homeSelection = .home
        }
        sessionKey = newKey
    }

    public func selection(isShowingSearch: Bool) -> Destination {
        (isShowingSearch || isSearchMarked) ? .search : homeSelection
    }

    public var selectedLibraryTitle: String? {
        guard case .library(let id) = homeSelection else { return nil }
        return entries.first(where: { $0.id == .library(id) })?.title
    }

    public func fullPageAccessibilityLabel(text: String) -> String {
        if let title = selectedLibraryTitle {
            return "\(title)，\(text)"
        }
        return text
    }

    public func fullPageAccessibilityLabel(isLoading: Bool, failureMessage: String?) -> String {
        let text: String
        if isLoading {
            text = "正在并行加载首页…"
        } else if let failureMessage {
            text = "加载失败，\(failureMessage)"
        } else {
            text = "暂无内容，当前媒体库暂无可展示的影片。"
        }
        return fullPageAccessibilityLabel(text: text)
    }

    public mutating func choose(_ destination: Destination) -> Action? {
        guard contains(destination) else { return nil }
        switch destination {
        case .search:
            isSearchMarked = true
            return .markSearch
        case .home:
            isSearchMarked = false
            homeSelection = .home
            return .scrollToTop
        case .library(let id):
            isSearchMarked = false
            homeSelection = destination
            return .scrollToRow(VeleHomeLoader.latestRowId(for: id))
        }
    }

    public mutating func activate(_ destination: Destination) -> Action? {
        guard contains(destination) else { return nil }
        switch destination {
        case .search:
            isSearchMarked = true
            return .focusSearch
        case .home, .library:
            return choose(destination)
        }
    }

    public mutating func clearSearchMark() {
        isSearchMarked = false
    }

    public func activePlaceholder(rows: [VeleHomeRow], isLoading: Bool) -> LibraryPlaceholder? {
        guard !rows.isEmpty,
              case .library(let libraryID) = homeSelection,
              let entry = entries.first(where: { $0.id == .library(libraryID) }) else {
            return nil
        }
        let rowID = VeleHomeLoader.latestRowId(for: libraryID)
        guard !rows.contains(where: { $0.id == rowID }) else { return nil }
        return LibraryPlaceholder(
            id: rowID,
            libraryID: libraryID,
            title: entry.title,
            message: isLoading ? Self.loadingSectionMessage : Self.emptySectionMessage
        )
    }

    public func homeSections(rows: [VeleHomeRow], isLoading: Bool) -> [HomeSection] {
        guard !rows.isEmpty else { return [] }
        var sections = rows.map(HomeSection.row)
        guard let placeholder = activePlaceholder(rows: rows, isLoading: isLoading),
              let targetOrder = libraryOrder[placeholder.libraryID] else {
            return sections
        }
        let insertionIndex = rows.firstIndex { row in
            guard let otherID = libraryID(fromRowID: row.id),
                  let otherOrder = libraryOrder[otherID] else {
                return false
            }
            return otherOrder > targetOrder
        } ?? rows.endIndex
        sections.insert(.placeholder(placeholder), at: insertionIndex)
        return sections
    }

    public func contentFocusTarget(for destination: Destination, rows: [VeleHomeRow]) -> FocusTarget? {
        guard contains(destination) else { return nil }
        switch destination {
        case .search:
            return nil
        case .home:
            guard !rows.isEmpty else { return .fullPage }
            if let row = rows.first(where: { !$0.items.isEmpty }), let first = row.items.first {
                return .card(rowID: row.id, itemID: first.id)
            }
            return .section(rows[0].id)
        case .library(let id):
            guard !rows.isEmpty else { return .fullPage }
            let rowID = VeleHomeLoader.latestRowId(for: id)
            if let row = rows.first(where: { $0.id == rowID }), let first = row.items.first {
                return .card(rowID: row.id, itemID: first.id)
            }
            return .section(rowID)
        }
    }

    public func sidebarTabFocusTarget(
        isShowingSearch: Bool,
        bannerIDs: [String]
    ) -> FocusTarget? {
        guard !isShowingSearch, let first = bannerIDs.first else { return nil }
        return .banner(first)
    }

    public func bannerRemovalFocusTarget(
        from current: FocusTarget?,
        rows: [VeleHomeRow],
        bannerIDs: [String]
    ) -> FocusTarget? {
        guard case .banner(let id) = current else { return nil }
        guard !bannerIDs.contains(id) else { return nil }
        if let first = bannerIDs.first {
            return .banner(first)
        }
        return contentFocusTarget(for: homeSelection, rows: rows)
    }

    public func upgradedFocusTarget(from current: FocusTarget?, rows: [VeleHomeRow]) -> FocusTarget? {
        guard let current else { return nil }
        switch current {
        case .banner, .card:
            return nil
        case .section(let rowID):
            guard let row = rows.first(where: { $0.id == rowID }),
                  let first = row.items.first else {
                return nil
            }
            return .card(rowID: row.id, itemID: first.id)
        case .fullPage:
            guard !rows.isEmpty else { return nil }
            return contentFocusTarget(for: homeSelection, rows: rows)
        }
    }

    public func focusOrder(
        rows: [VeleHomeRow],
        isLoading: Bool,
        bannerIDs: [String] = []
    ) -> [FocusTarget] {
        var targets: [FocusTarget] = []
        var seenBanners = Set<String>()
        for id in bannerIDs where seenBanners.insert(id).inserted {
            targets.append(.banner(id))
        }
        guard !rows.isEmpty else {
            targets.append(.fullPage)
            return targets
        }
        for section in homeSections(rows: rows, isLoading: isLoading) {
            switch section {
            case .row(let row):
                if row.items.isEmpty {
                    targets.append(.section(row.id))
                } else {
                    for item in row.items {
                        targets.append(.card(rowID: row.id, itemID: item.id))
                    }
                }
            case .placeholder(let placeholder):
                targets.append(.section(placeholder.id))
            }
        }
        return targets
    }

    public func nextFocusTarget(
        from current: FocusTarget,
        forward: Bool,
        rows: [VeleHomeRow],
        isLoading: Bool,
        bannerIDs: [String] = []
    ) -> FocusTarget? {
        let targets = focusOrder(rows: rows, isLoading: isLoading, bannerIDs: bannerIDs)
        guard let index = targets.firstIndex(of: current) else { return nil }
        if forward {
            let nextIndex = index + 1
            return nextIndex < targets.count ? targets[nextIndex] : nil
        } else {
            return index > 0 ? targets[index - 1] : nil
        }
    }

    private func contains(_ destination: Destination) -> Bool {
        entries.contains { $0.id == destination }
    }

    private func libraryID(fromRowID rowID: String) -> String? {
        guard rowID.hasPrefix(VeleHomeLoader.latestRowPrefix) else { return nil }
        return String(rowID.dropFirst(VeleHomeLoader.latestRowPrefix.count))
    }
}
