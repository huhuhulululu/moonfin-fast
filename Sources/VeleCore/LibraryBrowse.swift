import Foundation

// MARK: - Sort & Filter Models

public enum LibraryBrowseSortOrder: String, Codable, Hashable, Sendable {
    case ascending = "Ascending"
    case descending = "Descending"
}

/// Known sort keys are the eight constants defined on this type.
/// Leading and trailing whitespace is trimmed; any value that does not exactly
/// match one of the eight known keys falls back to `SortName`, including when
/// decoded from JSON.
public struct LibraryBrowseSortField: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    private static let knownRawValues: Set<String> = [
        "SortName",
        "DateCreated",
        "PremiereDate",
        "CommunityRating",
        "ProductionYear",
        "DatePlayed",
        "Runtime",
        "Random",
    ]

    public init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawValue = Self.knownRawValues.contains(trimmed) ? trimmed : "SortName"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let sortName = LibraryBrowseSortField(rawValue: "SortName")
    public static let dateCreated = LibraryBrowseSortField(rawValue: "DateCreated")
    public static let premiereDate = LibraryBrowseSortField(rawValue: "PremiereDate")
    public static let communityRating = LibraryBrowseSortField(rawValue: "CommunityRating")
    public static let productionYear = LibraryBrowseSortField(rawValue: "ProductionYear")
    public static let datePlayed = LibraryBrowseSortField(rawValue: "DatePlayed")
    public static let runtime = LibraryBrowseSortField(rawValue: "Runtime")
    public static let random = LibraryBrowseSortField(rawValue: "Random")
}

public struct LibraryBrowseSort: Codable, Hashable, Sendable {
    public var field: LibraryBrowseSortField
    public var order: LibraryBrowseSortOrder

    public init(
        field: LibraryBrowseSortField = .sortName,
        order: LibraryBrowseSortOrder = .ascending
    ) {
        self.field = field
        self.order = order
    }
}

public struct LibraryBrowseFilterFlag: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static let isUnplayed = LibraryBrowseFilterFlag(rawValue: "IsUnplayed")
    public static let isPlayed = LibraryBrowseFilterFlag(rawValue: "IsPlayed")
    public static let isFavorite = LibraryBrowseFilterFlag(rawValue: "IsFavorite")
    public static let isResumable = LibraryBrowseFilterFlag(rawValue: "IsResumable")
    public static let likes = LibraryBrowseFilterFlag(rawValue: "Likes")
    public static let dislikes = LibraryBrowseFilterFlag(rawValue: "Dislikes")
}

public struct LibraryBrowseFilter: Codable, Hashable, Sendable {
    public static let none = LibraryBrowseFilter()

    public let flags: Set<LibraryBrowseFilterFlag>
    public let includeItemTypes: [String]?
    public let genres: [String]
    public let years: [Int]
    public let isPlayed: Bool?
    public let isFavorite: Bool?
    public let searchTerm: String?
    public let recursive: Bool

    public init(
        flags: Set<LibraryBrowseFilterFlag> = [],
        includeItemTypes: [String]? = nil,
        genres: [String] = [],
        years: [Int] = [],
        isPlayed: Bool? = nil,
        isFavorite: Bool? = nil,
        searchTerm: String? = nil,
        recursive: Bool = true
    ) {
        self.flags = Set(flags.filter { !$0.rawValue.isEmpty })
        self.includeItemTypes = includeItemTypes.map(Self.normalizeStrings)
        self.genres = Self.normalizeStrings(genres)
        self.years = Array(Set(years)).sorted()
        self.isPlayed = isPlayed
        self.isFavorite = isFavorite
        let trimmedSearch = searchTerm?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.searchTerm = (trimmedSearch?.isEmpty == false) ? trimmedSearch : nil
        self.recursive = recursive
    }

    private static func normalizeStrings(_ values: [String]) -> [String] {
        let cleaned = values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(Set(cleaned)).sorted()
    }
}

public struct LibraryBrowseQuery: Equatable, Hashable, Sendable {
    public let libraryId: String
    public let sort: LibraryBrowseSort
    public let filter: LibraryBrowseFilter
    /// Page size clamped into the range 1...500.
    public let pageSize: Int

    /// Creates a library browse query, clamping `pageSize` into 1...500.
    public init(
        libraryId: String,
        sort: LibraryBrowseSort = LibraryBrowseSort(),
        filter: LibraryBrowseFilter = .none,
        pageSize: Int = 60
    ) {
        self.libraryId = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sort = sort
        self.filter = filter
        self.pageSize = min(max(1, pageSize), 500)
    }
}

// MARK: - Page Envelope & State

public struct LibraryBrowsePage: Equatable, Sendable {
    public let items: [VeleItem]
    public let startIndex: Int
    public let totalRecordCount: Int?
    public let requestedLimit: Int
    public let nextStartIndex: Int
    public let hasMore: Bool

    public init(
        items: [VeleItem],
        startIndex: Int,
        totalRecordCount: Int?,
        requestedLimit: Int,
        nextStartIndex: Int,
        hasMore: Bool
    ) {
        self.items = items
        self.startIndex = startIndex
        self.totalRecordCount = totalRecordCount
        self.requestedLimit = requestedLimit
        self.nextStartIndex = nextStartIndex
        self.hasMore = hasMore
    }
}

public struct LibraryBrowseState: Equatable, Sendable {
    public let query: LibraryBrowseQuery
    public let items: [VeleItem]
    public let nextStartIndex: Int
    public let totalRecordCount: Int?
    public let hasMore: Bool
    public let isLoading: Bool

    public init(
        query: LibraryBrowseQuery,
        items: [VeleItem],
        nextStartIndex: Int,
        totalRecordCount: Int?,
        hasMore: Bool,
        isLoading: Bool
    ) {
        self.query = query
        self.items = items
        self.nextStartIndex = nextStartIndex
        self.totalRecordCount = totalRecordCount
        self.hasMore = hasMore
        self.isLoading = isLoading
    }
}

// MARK: - Transport & Parsing

public extension VeleClient {
    func browseLibraryPage(
        query: LibraryBrowseQuery,
        startIndex: Int = 0
    ) async throws -> LibraryBrowsePage {
        guard !session.userId.isEmpty else {
            throw VeleError.badURL("missing userId")
        }
        guard !query.libraryId.isEmpty else {
            throw VeleError.badURL("missing libraryId")
        }
        guard startIndex >= 0 else {
            throw VeleError.badURL("negative StartIndex: \(startIndex)")
        }

        let params = LibraryBrowseCodec.queryParameters(
            userId: session.userId,
            query: query,
            startIndex: startIndex
        )
        let raw = try await request("GET", "/Users/\(session.userId)/Items", query: params)
        return try LibraryBrowseCodec.parsePage(
            from: raw,
            requestedStartIndex: startIndex,
            requestedLimit: query.pageSize
        )
    }
}

enum LibraryBrowseCodec {
    static func queryParameters(
        userId: String,
        query: LibraryBrowseQuery,
        startIndex: Int
    ) -> [String: String] {
        var params: [String: String] = [
            "UserId": userId,
            "ParentId": query.libraryId,
            "StartIndex": "\(startIndex)",
            "Limit": "\(query.pageSize)",
            "Recursive": query.filter.recursive ? "true" : "false",
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Backdrop,Thumb",
            "ImageTypeLimit": "1",
            "SortBy": query.sort.field.rawValue,
            "SortOrder": query.sort.order.rawValue,
        ]

        if let includeItemTypes = query.filter.includeItemTypes {
            if !includeItemTypes.isEmpty {
                params["IncludeItemTypes"] = includeItemTypes.joined(separator: ",")
            }
        } else {
            params["IncludeItemTypes"] = "Movie,Series"
        }

        if !query.filter.flags.isEmpty {
            params["Filters"] = query.filter.flags
                .map(\.rawValue)
                .sorted()
                .joined(separator: ",")
        }

        if !query.filter.genres.isEmpty {
            params["Genres"] = query.filter.genres.joined(separator: "|")
        }

        if !query.filter.years.isEmpty {
            params["Years"] = query.filter.years.map(String.init).joined(separator: ",")
        }

        if let isPlayed = query.filter.isPlayed {
            params["IsPlayed"] = isPlayed ? "true" : "false"
        }

        if let isFavorite = query.filter.isFavorite {
            params["IsFavorite"] = isFavorite ? "true" : "false"
        }

        if let searchTerm = query.filter.searchTerm, !searchTerm.isEmpty {
            params["SearchTerm"] = searchTerm
        }

        return params
    }

    static func parsePage(
        from raw: Any,
        requestedStartIndex: Int,
        requestedLimit: Int
    ) throws -> LibraryBrowsePage {
        let itemDicts: [[String: Any]]
        let totalRecordCount: Int?
        let responseStartIndex: Int?

        if let dict = raw as? [String: Any] {
            guard let rawArray = dict["Items"] as? [Any] else {
                throw VeleError.decoding("图书馆响应缺少 Items 数组")
            }
            var parsedDicts: [[String: Any]] = []
            parsedDicts.reserveCapacity(rawArray.count)
            for element in rawArray {
                guard let itemDict = element as? [String: Any] else {
                    throw VeleError.decoding("图书馆响应 Items 元素格式无效")
                }
                parsedDicts.append(itemDict)
            }
            itemDicts = parsedDicts
            totalRecordCount = intValue(dict["TotalRecordCount"])
            responseStartIndex = intValue(dict["StartIndex"])
        } else if let array = raw as? [[String: Any]] {
            itemDicts = array
            totalRecordCount = nil
            responseStartIndex = nil
        } else {
            throw VeleError.decoding("图书馆响应格式无效")
        }

        var items: [VeleItem] = []
        items.reserveCapacity(itemDicts.count)
        for itemDict in itemDicts {
            if let item = VeleItem(json: itemDict) {
                items.append(item)
            }
        }

        let effectiveStartIndex = responseStartIndex
            .flatMap { $0 >= requestedStartIndex ? $0 : nil } ?? requestedStartIndex
        let (sum, overflow) = effectiveStartIndex.addingReportingOverflow(itemDicts.count)
        let nextStartIndex = overflow ? Int.max : sum

        let hasMore: Bool
        if itemDicts.isEmpty || overflow {
            hasMore = false
        } else if let total = totalRecordCount, total > 0 {
            hasMore = nextStartIndex < total
        } else {
            hasMore = itemDicts.count >= requestedLimit
        }

        return LibraryBrowsePage(
            items: items,
            startIndex: effectiveStartIndex,
            totalRecordCount: totalRecordCount,
            requestedLimit: requestedLimit,
            nextStartIndex: nextStartIndex,
            hasMore: hasMore
        )
    }

    #if !canImport(Darwin)
    private static let boolObjCType = String(cString: NSNumber(value: true).objCType)
    private static let intObjCType = String(cString: NSNumber(value: 0).objCType)
    #endif

    private static func intValue(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if type(of: raw) == Bool.self {
            return nil
        }
        #if canImport(Darwin)
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            return number.intValue
        }
        return raw as? Int
        #else
        if let number = raw as? NSNumber {
            // Use objCType when Linux Foundation distinguishes Bool from Int; otherwise prefer the number.
            if boolObjCType != intObjCType, String(cString: number.objCType) == boolObjCType {
                return nil
            }
            return number.intValue
        }
        return raw as? Int
        #endif
    }
}

// MARK: - Stateful Paginated Browser

public actor LibraryBrowser {
    private let client: VeleClient
    private var query: LibraryBrowseQuery
    private var items: [VeleItem] = []
    private var seenItemIDs: Set<String> = []
    private var nextStartIndex: Int = 0
    private var totalRecordCount: Int?
    private var hasMore: Bool = true
    private var generation: UInt64 = 0
    private var inFlight: (generation: UInt64, task: Task<LibraryBrowsePage?, Error>)?

    public init(client: VeleClient, query: LibraryBrowseQuery) {
        self.client = client
        self.query = query
    }

    public init(
        client: VeleClient,
        libraryId: String,
        sort: LibraryBrowseSort = LibraryBrowseSort(),
        filter: LibraryBrowseFilter = .none,
        pageSize: Int = 60
    ) {
        self.client = client
        self.query = LibraryBrowseQuery(
            libraryId: libraryId,
            sort: sort,
            filter: filter,
            pageSize: pageSize
        )
    }

    public var state: LibraryBrowseState {
        LibraryBrowseState(
            query: query,
            items: items,
            nextStartIndex: nextStartIndex,
            totalRecordCount: totalRecordCount,
            hasMore: hasMore,
            isLoading: inFlight?.generation == generation
        )
    }

    public func setLibrary(_ libraryId: String) {
        let updated = LibraryBrowseQuery(
            libraryId: libraryId,
            sort: query.sort,
            filter: query.filter,
            pageSize: query.pageSize
        )
        updateQuery(updated)
    }

    public func setSort(_ sort: LibraryBrowseSort) {
        let updated = LibraryBrowseQuery(
            libraryId: query.libraryId,
            sort: sort,
            filter: query.filter,
            pageSize: query.pageSize
        )
        updateQuery(updated)
    }

    public func setFilter(_ filter: LibraryBrowseFilter) {
        let updated = LibraryBrowseQuery(
            libraryId: query.libraryId,
            sort: query.sort,
            filter: filter,
            pageSize: query.pageSize
        )
        updateQuery(updated)
    }

    public func setPageSize(_ pageSize: Int) {
        let updated = LibraryBrowseQuery(
            libraryId: query.libraryId,
            sort: query.sort,
            filter: query.filter,
            pageSize: pageSize
        )
        updateQuery(updated)
    }

    public func updateQuery(_ newQuery: LibraryBrowseQuery) {
        guard newQuery != query else { return }
        query = newQuery
        reset()
    }

    public func reset() {
        generation &+= 1
        inFlight?.task.cancel()
        inFlight = nil
        items = []
        seenItemIDs = []
        nextStartIndex = 0
        totalRecordCount = nil
        hasMore = true
    }

    public func loadNextPage() async throws -> LibraryBrowsePage? {
        if let existing = inFlight, existing.generation == generation {
            return try await existing.task.value
        }
        guard hasMore else { return nil }

        let requestGeneration = generation
        let requestQuery = query
        let requestStartIndex = nextStartIndex
        let client = self.client

        let task = Task<LibraryBrowsePage?, Error> { [weak self] in
            do {
                let page = try await client.browseLibraryPage(
                    query: requestQuery,
                    startIndex: requestStartIndex
                )
                guard let self else { return nil }
                return await self.finishLoad(page: page, for: requestGeneration)
            } catch {
                if let self {
                    await self.failLoad(for: requestGeneration)
                }
                throw error
            }
        }
        inFlight = (requestGeneration, task)
        return try await task.value
    }

    private func finishLoad(
        page: LibraryBrowsePage,
        for requestGeneration: UInt64
    ) -> LibraryBrowsePage? {
        guard generation == requestGeneration else { return nil }
        if inFlight?.generation == requestGeneration {
            inFlight = nil
        }
        for item in page.items where seenItemIDs.insert(item.id).inserted {
            items.append(item)
        }
        nextStartIndex = page.nextStartIndex
        totalRecordCount = page.totalRecordCount
        hasMore = page.hasMore
        return page
    }

    private func failLoad(for requestGeneration: UInt64) {
        if inFlight?.generation == requestGeneration {
            inFlight = nil
        }
    }
}
