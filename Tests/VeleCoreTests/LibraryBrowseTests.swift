import Dispatch
import Foundation
import XCTest
@testable import VeleCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// MARK: - Synthetic In-Process Loopback HTTP Server

private struct RecordedBrowseRequest: Sendable {
    let method: String
    let path: String
    let authorization: String?
    let query: [String: String]

    var libraryId: String? { query["ParentId"] }
    var startIndex: Int? { query["StartIndex"].flatMap(Int.init) }
    var limit: Int? { query["Limit"].flatMap(Int.init) }
    var sortBy: String? { query["SortBy"] }
    var sortOrder: String? { query["SortOrder"] }
    var filters: String? { query["Filters"] }
    var includeItemTypes: String? { query["IncludeItemTypes"] }
    var genres: String? { query["Genres"] }
    var years: String? { query["Years"] }
    var isPlayed: String? { query["IsPlayed"] }
    var isFavorite: String? { query["IsFavorite"] }
    var searchTerm: String? { query["SearchTerm"] }
    var recursive: String? { query["Recursive"] }
}

private struct SyntheticFixtureItem: Codable, Sendable {
    let id: String
    let name: String
    let type: String
    let productionYear: Int
    let communityRating: Double
    let dateCreatedOrder: Int
    let genres: [String]
    let played: Bool
    let favorite: Bool
    let overview: String

    func toJellyfinJSON() -> [String: Any] {
        [
            "Id": id,
            "Name": name,
            "Type": type,
            "ProductionYear": productionYear,
            "CommunityRating": communityRating,
            "Overview": overview,
            "UserData": [
                "Played": played,
                "IsFavorite": favorite,
            ],
            "ImageTags": [
                "Primary": "tag-\(id)",
            ],
        ]
    }
}

private struct SyntheticHTTPResponse: Sendable {
    let statusCode: Int
    let reason: String
    let body: Data

    static func json(_ object: Any, statusCode: Int = 200, reason: String = "OK") -> SyntheticHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return SyntheticHTTPResponse(statusCode: statusCode, reason: reason, body: data)
    }

    static func error(_ statusCode: Int, reason: String, message: String) -> SyntheticHTTPResponse {
        SyntheticHTTPResponse(statusCode: statusCode, reason: reason, body: Data(message.utf8))
    }
}

private final class SyntheticLibraryServer: @unchecked Sendable {
    enum FailureMode: Sendable {
        case httpError(Int, String)
        case malformedEnvelope
    }

    private let fixturesDirectory: URL
    private let lock = NSLock()
    private var recorded: [RecordedBrowseRequest] = []
    private var queuedFailures: [FailureMode] = []
    private var omitTotalRecordCount: Bool = false
    private var maxServerPageSize: Int?
    private var perRequestDelay: TimeInterval = 0
    private var onRequestEntered: ((@Sendable (RecordedBrowseRequest) -> Void))?
    private var stopped = false
    private let listenFD: Int32
    private let acceptExited = DispatchSemaphore(value: 0)
    private let connectionGroup = DispatchGroup()
    private let connectionQueue = DispatchQueue(label: "vele.tests.library-browse.conn", attributes: .concurrent)

    let boundHost: String
    let port: UInt16

    var baseURL: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = boundHost
        components.port = Int(port)
        return components.url!
    }

    init(fixturesDirectory: URL) throws {
        self.fixturesDirectory = fixturesDirectory

        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif

        let fd = Self.sysSocket(AF_INET, sockType, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var reuse: Int32 = 1
        _ = withUnsafePointer(to: &reuse) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, ptr, socklen_t(MemoryLayout<Int32>.size))
        }

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Self.sysBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            _ = Self.sysClose(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        guard Self.sysListen(fd, 32) == 0 else {
            let err = errno
            _ = Self.sysClose(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Self.sysGetsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            _ = Self.sysClose(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        let ipHostOrder = UInt32(bigEndian: boundAddr.sin_addr.s_addr)
        self.boundHost = "\((ipHostOrder >> 24) & 0xff).\((ipHostOrder >> 16) & 0xff).\((ipHostOrder >> 8) & 0xff).\(ipHostOrder & 0xff)"
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        self.listenFD = fd

        let acceptQueue = DispatchQueue(label: "vele.tests.library-browse.accept")
        acceptQueue.async { [weak self] in
            self?.runAcceptLoop()
        }
    }

    func stop() {
        let shouldWait: Bool = lock.withLock {
            if stopped { return false }
            stopped = true
            return true
        }
        guard shouldWait else { return }
        _ = acceptExited.wait(timeout: .now() + 5)
        _ = connectionGroup.wait(timeout: .now() + 5)
    }

    deinit {
        stop()
    }

    func setOmitTotalRecordCount(_ omit: Bool) {
        lock.withLock { omitTotalRecordCount = omit }
    }

    func setMaxServerPageSize(_ cap: Int?) {
        lock.withLock { maxServerPageSize = cap }
    }

    func setPerRequestDelay(_ delay: TimeInterval) {
        lock.withLock { perRequestDelay = delay }
    }

    func setOnRequestEntered(_ handler: (@Sendable (RecordedBrowseRequest) -> Void)?) {
        lock.withLock { onRequestEntered = handler }
    }

    func enqueueFailure(_ failure: FailureMode) {
        lock.withLock { queuedFailures.append(failure) }
    }

    func recordedRequests() -> [RecordedBrowseRequest] {
        lock.withLock { recorded }
    }

    func clearRecordedRequests() {
        lock.withLock { recorded.removeAll() }
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func runAcceptLoop() {
        defer {
            _ = Self.sysClose(listenFD)
            acceptExited.signal()
        }

        while !isStopped() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 25)
            if ready <= 0 {
                continue
            }
            if (pfd.revents & Int16(POLLIN)) == 0 {
                continue
            }
            let clientFD = Self.sysAccept(listenFD, nil, nil)
            if clientFD < 0 {
                continue
            }
            connectionGroup.enter()
            connectionQueue.async { [weak self] in
                defer { self?.connectionGroup.leave() }
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer {
            _ = Self.sysShutdown(clientFD, Int32(SHUT_WR))
            _ = Self.sysClose(clientFD)
        }

        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }
        #endif

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        withUnsafePointer(to: &timeout) { ptr in
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        guard let request = readHTTPRequest(clientFD) else {
            return
        }

        let (failure, omitTotal, maxPageSize, delay, hook): (FailureMode?, Bool, Int?, TimeInterval, (@Sendable (RecordedBrowseRequest) -> Void)?) = lock.withLock {
            recorded.append(request)
            let nextFailure = queuedFailures.isEmpty ? nil : queuedFailures.removeFirst()
            return (nextFailure, omitTotalRecordCount, maxServerPageSize, perRequestDelay, onRequestEntered)
        }

        hook?(request)
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }

        let response = buildResponse(
            for: request,
            failure: failure,
            omitTotal: omitTotal,
            maxPageSize: maxPageSize
        )
        writeHTTPResponse(response, to: clientFD)
    }

    private func readHTTPRequest(_ fd: Int32) -> RecordedBrowseRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerDelimiter = Data([13, 10, 13, 10]) // \r\n\r\n

        while buffer.count < 65_536 {
            let count = chunk.withUnsafeMutableBytes { ptr in
                Self.sysRecv(fd, ptr.baseAddress, ptr.count, 0)
            }
            if count <= 0 {
                break
            }
            buffer.append(contentsOf: chunk[0..<count])
            if buffer.range(of: headerDelimiter) != nil {
                break
            }
        }

        guard let headerText = String(data: buffer, encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return nil
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return nil
        }

        let method = String(parts[0])
        let rawTarget = String(parts[1])

        var authorization: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "authorization" {
                    authorization = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
        }

        let components = URLComponents(string: "http://127.0.0.1\(rawTarget)")
        let path = components?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        return RecordedBrowseRequest(
            method: method,
            path: path,
            authorization: authorization,
            query: query
        )
    }

    private func buildResponse(
        for request: RecordedBrowseRequest,
        failure: FailureMode?,
        omitTotal: Bool,
        maxPageSize: Int?
    ) -> SyntheticHTTPResponse {
        if let failure {
            switch failure {
            case .httpError(let code, let message):
                return .error(code, reason: "Synthetic Failure", message: message)
            case .malformedEnvelope:
                return .json(["Unexpected": "payload"])
            }
        }

        guard request.method == "GET",
              request.path.hasPrefix("/Users/"),
              request.path.hasSuffix("/Items") else {
            return .error(404, reason: "Not Found", message: "unknown path")
        }

        guard let parentId = request.libraryId, !parentId.isEmpty else {
            return .error(400, reason: "Bad Request", message: "missing ParentId")
        }

        let fixtureURL = fixturesDirectory.appendingPathComponent("\(parentId).json")
        guard let fixtureData = try? Data(contentsOf: fixtureURL),
              var items = try? JSONDecoder().decode([SyntheticFixtureItem].self, from: fixtureData) else {
            return .error(404, reason: "Not Found", message: "unknown library \(parentId)")
        }

        // Apply filters
        if let includeTypes = request.includeItemTypes, !includeTypes.isEmpty {
            let allowed = Set(includeTypes.split(separator: ",").map(String.init))
            items = items.filter { allowed.contains($0.type) }
        }

        if let filtersRaw = request.filters, !filtersRaw.isEmpty {
            let flags = Set(filtersRaw.split(separator: ",").map(String.init))
            if flags.contains("IsUnplayed") {
                items = items.filter { !$0.played }
            }
            if flags.contains("IsPlayed") {
                items = items.filter { $0.played }
            }
            if flags.contains("IsFavorite") {
                items = items.filter { $0.favorite }
            }
        }

        if let genresRaw = request.genres, !genresRaw.isEmpty {
            let required = Set(genresRaw.split(separator: "|").map(String.init))
            items = items.filter { !required.isDisjoint(with: $0.genres) }
        }

        if let yearsRaw = request.years, !yearsRaw.isEmpty {
            let allowedYears = Set(yearsRaw.split(separator: ",").compactMap { Int($0) })
            items = items.filter { allowedYears.contains($0.productionYear) }
        }

        if let isPlayedRaw = request.isPlayed {
            let wantPlayed = isPlayedRaw.lowercased() == "true"
            items = items.filter { $0.played == wantPlayed }
        }

        if let isFavoriteRaw = request.isFavorite {
            let wantFavorite = isFavoriteRaw.lowercased() == "true"
            items = items.filter { $0.favorite == wantFavorite }
        }

        if let searchTerm = request.searchTerm, !searchTerm.isEmpty {
            let needle = searchTerm.lowercased()
            items = items.filter { $0.name.lowercased().contains(needle) }
        }

        // Apply sorting
        let descending = request.sortOrder == "Descending"
        let sortBy = request.sortBy ?? "SortName"
        items.sort { lhs, rhs in
            let orderedAscending: Bool
            switch sortBy {
            case "DateCreated":
                orderedAscending = lhs.dateCreatedOrder < rhs.dateCreatedOrder
            case "CommunityRating":
                if lhs.communityRating != rhs.communityRating {
                    orderedAscending = lhs.communityRating < rhs.communityRating
                } else {
                    orderedAscending = lhs.id < rhs.id
                }
            case "ProductionYear":
                if lhs.productionYear != rhs.productionYear {
                    orderedAscending = lhs.productionYear < rhs.productionYear
                } else {
                    orderedAscending = lhs.id < rhs.id
                }
            default:
                if lhs.name != rhs.name {
                    orderedAscending = lhs.name < rhs.name
                } else {
                    orderedAscending = lhs.id < rhs.id
                }
            }
            return descending ? !orderedAscending : orderedAscending
        }

        let total = items.count
        let startIndex = max(0, request.startIndex ?? 0)
        let requestedLimit = max(0, request.limit ?? items.count)
        let limit = maxPageSize.map { min(requestedLimit, max(0, $0)) } ?? requestedLimit

        let pageSlice: [SyntheticFixtureItem]
        if startIndex >= items.count || limit == 0 {
            pageSlice = []
        } else {
            let end = min(items.count, startIndex + limit)
            pageSlice = Array(items[startIndex..<end])
        }

        var envelope: [String: Any] = [
            "Items": pageSlice.map { $0.toJellyfinJSON() },
            "StartIndex": startIndex,
        ]
        if !omitTotal {
            envelope["TotalRecordCount"] = total
        }
        return .json(envelope)
    }

    private func writeHTTPResponse(_ response: SyntheticHTTPResponse, to fd: Int32) {
        let header =
            "HTTP/1.1 \(response.statusCode) \(response.reason)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(response.body.count)\r\n" +
            "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(response.body)

        payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < payload.count {
                #if canImport(Darwin)
                let flags: Int32 = 0
                #else
                let flags: Int32 = Int32(MSG_NOSIGNAL)
                #endif
                let sent = Self.sysSend(fd, base.advanced(by: totalSent), payload.count - totalSent, flags)
                if sent <= 0 {
                    break
                }
                totalSent += sent
            }
        }
    }

    // Platform-disambiguated POSIX wrappers
    private static func sysSocket(_ domain: Int32, _ type: Int32, _ proto: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.socket(domain, type, proto)
        #elseif canImport(Glibc)
        Glibc.socket(domain, type, proto)
        #else
        Musl.socket(domain, type, proto)
        #endif
    }

    private static func sysBind(_ fd: Int32, _ addr: UnsafePointer<sockaddr>, _ len: socklen_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.bind(fd, addr, len)
        #elseif canImport(Glibc)
        Glibc.bind(fd, addr, len)
        #else
        Musl.bind(fd, addr, len)
        #endif
    }

    private static func sysListen(_ fd: Int32, _ backlog: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.listen(fd, backlog)
        #elseif canImport(Glibc)
        Glibc.listen(fd, backlog)
        #else
        Musl.listen(fd, backlog)
        #endif
    }

    private static func sysAccept(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: UnsafeMutablePointer<socklen_t>?) -> Int32 {
        #if canImport(Darwin)
        Darwin.accept(fd, addr, len)
        #elseif canImport(Glibc)
        Glibc.accept(fd, addr, len)
        #else
        Musl.accept(fd, addr, len)
        #endif
    }

    private static func sysGetsockname(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>, _ len: UnsafeMutablePointer<socklen_t>) -> Int32 {
        #if canImport(Darwin)
        Darwin.getsockname(fd, addr, len)
        #elseif canImport(Glibc)
        Glibc.getsockname(fd, addr, len)
        #else
        Musl.getsockname(fd, addr, len)
        #endif
    }

    private static func sysRecv(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        Darwin.recv(fd, buf, len, flags)
        #elseif canImport(Glibc)
        Glibc.recv(fd, buf, len, flags)
        #else
        Musl.recv(fd, buf, len, flags)
        #endif
    }

    private static func sysSend(_ fd: Int32, _ buf: UnsafeRawPointer?, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        Darwin.send(fd, buf, len, flags)
        #elseif canImport(Glibc)
        Glibc.send(fd, buf, len, flags)
        #else
        Musl.send(fd, buf, len, flags)
        #endif
    }

    private static func sysShutdown(_ fd: Int32, _ how: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.shutdown(fd, how)
        #elseif canImport(Glibc)
        Glibc.shutdown(fd, how)
        #else
        Musl.shutdown(fd, how)
        #endif
    }

    private static func sysClose(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #else
        Musl.close(fd)
        #endif
    }
}

// MARK: - Acceptance Tests

final class LibraryBrowseTests: XCTestCase {
    private var tempDir: URL!
    private var server: SyntheticLibraryServer!
    private var client: VeleClient!
    private var session: VeleSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-library-browse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        tempDir = root
        try writeSyntheticFixtures(into: root)

        server = try SyntheticLibraryServer(fixturesDirectory: root)
        session = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "SyntheticServer",
            serverId: "synthetic-srv-1",
            userId: "synthetic-user-1",
            userName: "SyntheticUser",
            token: "synthetic-token-1"
        )
        client = VeleClient(
            baseURL: server.baseURL,
            session: session,
            deviceId: "synthetic-device-\(UUID().uuidString)"
        )
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        client = nil
        session = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func writeSyntheticFixtures(into directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let alphaItems: [SyntheticFixtureItem] = [
            SyntheticFixtureItem(
                id: "alpha-1",
                name: "Item A1",
                type: "Movie",
                productionYear: 2021,
                communityRating: 7.4,
                dateCreatedOrder: 4,
                genres: ["Drama", "Sci-Fi"],
                played: false,
                favorite: true,
                overview: "Synthetic overview alpha-1"
            ),
            SyntheticFixtureItem(
                id: "alpha-2",
                name: "Item A2",
                type: "Movie",
                productionYear: 2022,
                communityRating: 8.9,
                dateCreatedOrder: 2,
                genres: ["Action"],
                played: true,
                favorite: false,
                overview: "Synthetic overview alpha-2"
            ),
            SyntheticFixtureItem(
                id: "alpha-3",
                name: "Item A3",
                type: "Series",
                productionYear: 2023,
                communityRating: 8.1,
                dateCreatedOrder: 5,
                genres: ["Drama"],
                played: false,
                favorite: false,
                overview: "Synthetic overview alpha-3"
            ),
            SyntheticFixtureItem(
                id: "alpha-4",
                name: "Item A4",
                type: "Movie",
                productionYear: 2024,
                communityRating: 9.2,
                dateCreatedOrder: 1,
                genres: ["Sci-Fi"],
                played: false,
                favorite: true,
                overview: "Synthetic overview alpha-4"
            ),
            SyntheticFixtureItem(
                id: "alpha-5",
                name: "Item A5",
                type: "Movie",
                productionYear: 2024,
                communityRating: 6.5,
                dateCreatedOrder: 3,
                genres: ["Drama"],
                played: false,
                favorite: false,
                overview: "Synthetic overview alpha-5"
            ),
        ]

        let betaItems: [SyntheticFixtureItem] = [
            SyntheticFixtureItem(
                id: "beta-1",
                name: "Item B1",
                type: "Series",
                productionYear: 2020,
                communityRating: 8.0,
                dateCreatedOrder: 1,
                genres: ["Comedy"],
                played: false,
                favorite: true,
                overview: "Synthetic overview beta-1"
            ),
            SyntheticFixtureItem(
                id: "beta-2",
                name: "Item B2",
                type: "Series",
                productionYear: 2024,
                communityRating: 7.8,
                dateCreatedOrder: 2,
                genres: ["Drama"],
                played: false,
                favorite: false,
                overview: "Synthetic overview beta-2"
            ),
        ]

        let fourItemLibrary: [SyntheticFixtureItem] = Array(alphaItems.prefix(4))
        let emptyLibrary: [SyntheticFixtureItem] = []

        try encoder.encode(alphaItems).write(to: directory.appendingPathComponent("lib-alpha.json"))
        try encoder.encode(betaItems).write(to: directory.appendingPathComponent("lib-beta.json"))
        try encoder.encode(fourItemLibrary).write(to: directory.appendingPathComponent("lib-four.json"))
        try encoder.encode(emptyLibrary).write(to: directory.appendingPathComponent("lib-empty.json"))
    }

    // MARK: - Acceptance Tests

    func testServerBindsOnlyLoopbackEphemeralPort() {
        XCTAssertEqual(server.boundHost, "127.0.0.1")
        XCTAssertGreaterThan(server.port, 0)
        XCTAssertEqual(server.baseURL.host, "127.0.0.1")
    }

    func testTwoPagesPreserveServerOrderWithNoMissingOrDuplicateItems() async throws {
        let sort = LibraryBrowseSort(field: .communityRating, order: .descending)
        let filter = LibraryBrowseFilter(
            flags: [.isUnplayed],
            includeItemTypes: ["Movie", "Series"],
            genres: ["Drama", "Sci-Fi"]
        )
        // Matching lib-alpha items (unplayed, Movie/Series, Drama or Sci-Fi), sorted by CommunityRating desc:
        // alpha-4 (9.2), alpha-3 (8.1), alpha-1 (7.4), alpha-5 (6.5) -> 4 items across 2 pages of 2.
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            sort: sort,
            filter: filter,
            pageSize: 2
        )

        let page1 = try await browser.loadNextPage()
        let unwrappedPage1 = try XCTUnwrap(page1)
        XCTAssertEqual(unwrappedPage1.startIndex, 0)
        XCTAssertEqual(unwrappedPage1.totalRecordCount, 4)
        XCTAssertEqual(unwrappedPage1.requestedLimit, 2)
        XCTAssertEqual(unwrappedPage1.nextStartIndex, 2)
        XCTAssertTrue(unwrappedPage1.hasMore)
        XCTAssertEqual(unwrappedPage1.items.map(\.id), ["alpha-4", "alpha-3"])
        XCTAssertEqual(unwrappedPage1.items.first?.primaryTag, "tag-alpha-4")
        XCTAssertEqual(unwrappedPage1.items.first?.productionYear, 2024)

        let page2 = try await browser.loadNextPage()
        let unwrappedPage2 = try XCTUnwrap(page2)
        XCTAssertEqual(unwrappedPage2.startIndex, 2)
        XCTAssertEqual(unwrappedPage2.totalRecordCount, 4)
        XCTAssertEqual(unwrappedPage2.nextStartIndex, 4)
        XCTAssertFalse(unwrappedPage2.hasMore)
        XCTAssertEqual(unwrappedPage2.items.map(\.id), ["alpha-1", "alpha-5"])

        let state = await browser.state
        let combinedIDs = state.items.map(\.id)
        XCTAssertEqual(combinedIDs, ["alpha-4", "alpha-3", "alpha-1", "alpha-5"])
        XCTAssertEqual(Set(combinedIDs).count, 4, "two pages must have no duplicates")
        XCTAssertEqual(state.totalRecordCount, 4)
        XCTAssertEqual(state.nextStartIndex, 4)
        XCTAssertFalse(state.hasMore)

        // Calling again after reaching TotalRecordCount issues no further request.
        let page3 = try await browser.loadNextPage()
        XCTAssertNil(page3)

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 2)

        XCTAssertEqual(requests[0].method, "GET")
        XCTAssertEqual(requests[0].path, "/Users/synthetic-user-1/Items")
        XCTAssertEqual(requests[0].authorization?.contains("Token=\"synthetic-token-1\""), true)
        XCTAssertEqual(requests[0].libraryId, "lib-alpha")
        XCTAssertEqual(requests[0].startIndex, 0)
        XCTAssertEqual(requests[0].limit, 2)
        XCTAssertEqual(requests[0].sortBy, "CommunityRating")
        XCTAssertEqual(requests[0].sortOrder, "Descending")
        XCTAssertEqual(requests[0].filters, "IsUnplayed")
        XCTAssertEqual(requests[0].includeItemTypes, "Movie,Series")
        XCTAssertEqual(requests[0].genres, "Drama|Sci-Fi")

        XCTAssertEqual(requests[1].libraryId, "lib-alpha")
        XCTAssertEqual(requests[1].startIndex, 2)
        XCTAssertEqual(requests[1].limit, 2)
        XCTAssertEqual(requests[1].sortBy, "CommunityRating")
        XCTAssertEqual(requests[1].sortOrder, "Descending")
        XCTAssertEqual(requests[1].filters, "IsUnplayed")
        XCTAssertEqual(requests[1].genres, "Drama|Sci-Fi")
    }

    func testShortPageStopsFurtherRequests() async throws {
        // Omit TotalRecordCount so termination is driven purely by the short page.
        server.setOmitTotalRecordCount(true)

        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: LibraryBrowseFilter(includeItemTypes: ["Movie"]),
            pageSize: 3
        )
        // 4 movies in lib-alpha: page 1 returns 3, page 2 returns 1 (short page).
        let page1 = try await browser.loadNextPage()
        XCTAssertEqual(page1?.items.map(\.id), ["alpha-1", "alpha-2", "alpha-4"])
        XCTAssertEqual(page1?.hasMore, true)

        let page2 = try await browser.loadNextPage()
        XCTAssertEqual(page2?.items.map(\.id), ["alpha-5"])
        XCTAssertEqual(page2?.hasMore, false)

        // Subsequent calls must issue no further requests.
        let page3 = try await browser.loadNextPage()
        let page4 = try await browser.loadNextPage()
        XCTAssertNil(page3)
        XCTAssertNil(page4)

        let state = await browser.state
        XCTAssertEqual(state.items.map(\.id), ["alpha-1", "alpha-2", "alpha-4", "alpha-5"])
        XCTAssertFalse(state.hasMore)

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.startIndex), [0, 3])
        XCTAssertEqual(requests.map(\.limit), [3, 3])
        XCTAssertEqual(requests.map(\.includeItemTypes), ["Movie", "Movie"])
    }

    func testEmptyPageStopsFurtherRequests() async throws {
        // Case 1: Exact-multiple pages without TotalRecordCount -> 3rd page is empty -> stops further requests.
        server.setOmitTotalRecordCount(true)
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-four",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: .none,
            pageSize: 2
        )

        let page1 = try await browser.loadNextPage()
        XCTAssertEqual(page1?.items.map(\.id), ["alpha-1", "alpha-2"])
        XCTAssertEqual(page1?.hasMore, true)

        let page2 = try await browser.loadNextPage()
        XCTAssertEqual(page2?.items.map(\.id), ["alpha-3", "alpha-4"])
        XCTAssertEqual(page2?.hasMore, true)

        let page3 = try await browser.loadNextPage()
        XCTAssertEqual(page3?.items, [])
        XCTAssertEqual(page3?.hasMore, false)

        // Must issue no further request after empty page.
        let page4 = try await browser.loadNextPage()
        let page5 = try await browser.loadNextPage()
        XCTAssertNil(page4)
        XCTAssertNil(page5)

        let state = await browser.state
        XCTAssertEqual(state.items.map(\.id), ["alpha-1", "alpha-2", "alpha-3", "alpha-4"])
        XCTAssertEqual(Set(state.items.map(\.id)).count, 4)
        XCTAssertFalse(state.hasMore)
        XCTAssertEqual(server.recordedRequests().count, 3)
        XCTAssertEqual(server.recordedRequests().map(\.startIndex), [0, 2, 4])

        // Case 2: Immediately empty library stops after a single request.
        server.clearRecordedRequests()
        server.setOmitTotalRecordCount(false)

        let emptyBrowser = LibraryBrowser(
            client: client,
            libraryId: "lib-empty",
            pageSize: 10
        )
        let firstEmpty = try await emptyBrowser.loadNextPage()
        XCTAssertEqual(firstEmpty?.items, [])
        XCTAssertEqual(firstEmpty?.totalRecordCount, 0)
        XCTAssertEqual(firstEmpty?.hasMore, false)

        let secondEmpty = try await emptyBrowser.loadNextPage()
        XCTAssertNil(secondEmpty)
        XCTAssertEqual(server.recordedRequests().count, 1)
        XCTAssertEqual(server.recordedRequests().first?.libraryId, "lib-empty")
        XCTAssertEqual(server.recordedRequests().first?.startIndex, 0)
    }

    func testFailureDoesNotAdvanceOrSkipPage() async throws {
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-four",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: .none,
            pageSize: 2
        )

        // Page 1 succeeds (offset 0 -> items alpha-1, alpha-2)
        let page1 = try await browser.loadNextPage()
        XCTAssertEqual(page1?.items.map(\.id), ["alpha-1", "alpha-2"])

        // Inject HTTP 500 on page 2 (offset 2)
        server.enqueueFailure(.httpError(500, "synthetic outage"))
        do {
            _ = try await browser.loadNextPage()
            XCTFail("Expected HTTP 500 failure")
        } catch VeleError.http(let code, _) {
            XCTAssertEqual(code, 500)
        }

        // Cursor and accumulated items must remain untouched at offset 2.
        var state = await browser.state
        XCTAssertEqual(state.nextStartIndex, 2)
        XCTAssertTrue(state.hasMore)
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.items.map(\.id), ["alpha-1", "alpha-2"])

        // Inject malformed 200 envelope (missing Items) on retry at offset 2.
        server.enqueueFailure(.malformedEnvelope)
        do {
            _ = try await browser.loadNextPage()
            XCTFail("Expected decoding failure for malformed envelope")
        } catch VeleError.decoding {
            // Expected
        }

        state = await browser.state
        XCTAssertEqual(state.nextStartIndex, 2)
        XCTAssertTrue(state.hasMore)
        XCTAssertEqual(state.items.map(\.id), ["alpha-1", "alpha-2"])

        // Retry succeeds at offset 2 without skipping a page.
        let page2 = try await browser.loadNextPage()
        XCTAssertEqual(page2?.startIndex, 2)
        XCTAssertEqual(page2?.items.map(\.id), ["alpha-3", "alpha-4"])
        XCTAssertEqual(page2?.hasMore, false)

        state = await browser.state
        XCTAssertEqual(state.items.map(\.id), ["alpha-1", "alpha-2", "alpha-3", "alpha-4"])
        XCTAssertEqual(Set(state.items.map(\.id)).count, 4)

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.map(\.startIndex), [0, 2, 2, 2])
        XCTAssertEqual(requests.map(\.limit), [2, 2, 2, 2])
    }

    func testChangingLibrarySortOrFilterStartsAgainAtOffsetZero() async throws {
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: .none,
            pageSize: 2
        )

        // Advance to offset 2 on lib-alpha
        let initialPage1 = try await browser.loadNextPage()
        XCTAssertEqual(initialPage1?.items.map(\.id), ["alpha-1", "alpha-2"])
        let initialPage2 = try await browser.loadNextPage()
        XCTAssertEqual(initialPage2?.items.map(\.id), ["alpha-3", "alpha-4"])

        // Setting the exact same sort is a no-op and must not reset offset.
        await browser.setSort(LibraryBrowseSort(field: .sortName, order: .ascending))
        let unchangedState = await browser.state
        XCTAssertEqual(unchangedState.nextStartIndex, 4)
        XCTAssertEqual(unchangedState.items.count, 4)

        // 1. Change sort -> resets to offset 0 and clears previous items.
        let dateSort = LibraryBrowseSort(field: .dateCreated, order: .descending)
        await browser.setSort(dateSort)
        let afterSortReset = await browser.state
        XCTAssertEqual(afterSortReset.nextStartIndex, 0)
        XCTAssertTrue(afterSortReset.items.isEmpty)
        XCTAssertTrue(afterSortReset.hasMore)

        let sortedPage1 = try await browser.loadNextPage()
        XCTAssertEqual(sortedPage1?.startIndex, 0)
        XCTAssertEqual(sortedPage1?.items.map(\.id), ["alpha-3", "alpha-1"])

        // 2. Change filter -> resets to offset 0 and sends filter query values.
        let yearAndFavFilter = LibraryBrowseFilter(
            flags: [.isFavorite],
            includeItemTypes: ["Movie"],
            years: [2024],
            isPlayed: false,
            isFavorite: true
        )
        await browser.setFilter(yearAndFavFilter)
        let afterFilterReset = await browser.state
        XCTAssertEqual(afterFilterReset.nextStartIndex, 0)
        XCTAssertTrue(afterFilterReset.items.isEmpty)
        XCTAssertTrue(afterFilterReset.hasMore)

        let filteredPage1 = try await browser.loadNextPage()
        XCTAssertEqual(filteredPage1?.startIndex, 0)
        XCTAssertEqual(filteredPage1?.totalRecordCount, 1)
        XCTAssertEqual(filteredPage1?.items.map(\.id), ["alpha-4"])
        XCTAssertEqual(filteredPage1?.hasMore, false)

        // Even after reaching end (hasMore == false), changing library resets to offset 0 and hasMore == true.
        // 3. Change library -> resets to offset 0, switches ParentId, keeps current sort & filter unless updated.
        await browser.updateQuery(
            LibraryBrowseQuery(
                libraryId: "lib-beta",
                sort: LibraryBrowseSort(field: .productionYear, order: .descending),
                filter: LibraryBrowseFilter(includeItemTypes: ["Series"]),
                pageSize: 2
            )
        )
        let afterLibraryReset = await browser.state
        XCTAssertEqual(afterLibraryReset.nextStartIndex, 0)
        XCTAssertTrue(afterLibraryReset.items.isEmpty)
        XCTAssertTrue(afterLibraryReset.hasMore)

        let betaPage1 = try await browser.loadNextPage()
        XCTAssertEqual(betaPage1?.startIndex, 0)
        XCTAssertEqual(betaPage1?.items.map(\.id), ["beta-2", "beta-1"])

        // Also test setLibrary directly after advancing.
        await browser.setLibrary("lib-four")
        let afterSetLibrary = await browser.state
        XCTAssertEqual(afterSetLibrary.nextStartIndex, 0)
        XCTAssertTrue(afterSetLibrary.items.isEmpty)
        let fourPage1 = try await browser.loadNextPage()
        XCTAssertEqual(fourPage1?.startIndex, 0)
        XCTAssertEqual(fourPage1?.items.map(\.id), ["alpha-3"])

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 6)

        // Requests 0..1: lib-alpha SortName Ascending offsets 0, 2
        XCTAssertEqual(requests[0].libraryId, "lib-alpha")
        XCTAssertEqual(requests[0].startIndex, 0)
        XCTAssertEqual(requests[1].startIndex, 2)

        // Request 2: lib-alpha DateCreated Descending offset 0
        XCTAssertEqual(requests[2].libraryId, "lib-alpha")
        XCTAssertEqual(requests[2].startIndex, 0)
        XCTAssertEqual(requests[2].sortBy, "DateCreated")
        XCTAssertEqual(requests[2].sortOrder, "Descending")

        // Request 3: lib-alpha filtered offset 0
        XCTAssertEqual(requests[3].libraryId, "lib-alpha")
        XCTAssertEqual(requests[3].startIndex, 0)
        XCTAssertEqual(requests[3].filters, "IsFavorite")
        XCTAssertEqual(requests[3].includeItemTypes, "Movie")
        XCTAssertEqual(requests[3].years, "2024")
        XCTAssertEqual(requests[3].isPlayed, "false")
        XCTAssertEqual(requests[3].isFavorite, "true")

        // Request 4: lib-beta ProductionYear Descending offset 0
        XCTAssertEqual(requests[4].libraryId, "lib-beta")
        XCTAssertEqual(requests[4].startIndex, 0)
        XCTAssertEqual(requests[4].sortBy, "ProductionYear")
        XCTAssertEqual(requests[4].sortOrder, "Descending")
        XCTAssertEqual(requests[4].includeItemTypes, "Series")

        // Request 5: lib-four via setLibrary offset 0
        XCTAssertEqual(requests[5].libraryId, "lib-four")
        XCTAssertEqual(requests[5].startIndex, 0)
        XCTAssertEqual(requests[5].sortBy, "ProductionYear")
        XCTAssertEqual(requests[5].sortOrder, "Descending")
        XCTAssertEqual(requests[5].includeItemTypes, "Series")
    }

    func testChangingQueryWhileRequestInFlightIgnoresStalePage() async throws {
        final class AsyncSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var signaled = false
            private var continuations: [CheckedContinuation<Void, Never>] = []

            func signal() {
                let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                    if signaled { return [] }
                    signaled = true
                    let copy = continuations
                    continuations.removeAll()
                    return copy
                }
                for continuation in pending {
                    continuation.resume()
                }
            }

            func wait() async {
                await withCheckedContinuation { continuation in
                    let alreadySignaled: Bool = lock.withLock {
                        if signaled { return true }
                        continuations.append(continuation)
                        return false
                    }
                    if alreadySignaled {
                        continuation.resume()
                    }
                }
            }
        }

        let requestArrived = AsyncSignal()
        server.setPerRequestDelay(0.2)
        server.setOnRequestEntered { request in
            if request.libraryId == "lib-alpha" {
                requestArrived.signal()
            }
        }

        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            pageSize: 2
        )

        let slowTask = Task {
            try await browser.loadNextPage()
        }

        // Wait until the lib-alpha HTTP request has actually reached the server.
        await requestArrived.wait()

        // Switch library while lib-alpha request is in flight.
        server.setPerRequestDelay(0)
        await browser.setLibrary("lib-beta")

        // Wait for the superseded task to finish (it will cancel or return nil).
        _ = try? await slowTask.value

        let stateBeforeNewLoad = await browser.state
        XCTAssertEqual(stateBeforeNewLoad.query.libraryId, "lib-beta")
        XCTAssertEqual(stateBeforeNewLoad.nextStartIndex, 0)
        XCTAssertTrue(stateBeforeNewLoad.items.isEmpty)

        let betaPage = try await browser.loadNextPage()
        XCTAssertEqual(betaPage?.startIndex, 0)
        XCTAssertEqual(betaPage?.items.map(\.id), ["beta-1", "beta-2"])

        let finalState = await browser.state
        XCTAssertEqual(finalState.items.map(\.id), ["beta-1", "beta-2"])
    }

    func testInvalidInputsRejectWithoutNetworkRequest() async throws {
        let emptyLibraryBrowser = LibraryBrowser(client: client, libraryId: "   ", pageSize: 5)
        do {
            _ = try await emptyLibraryBrowser.loadNextPage()
            XCTFail("Expected badURL error for empty libraryId")
        } catch VeleError.badURL {
            // Expected
        }

        let validQuery = LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: 2)
        do {
            _ = try await client.browseLibraryPage(query: validQuery, startIndex: -1)
            XCTFail("Expected badURL error for negative StartIndex")
        } catch VeleError.badURL {
            // Expected
        }

        XCTAssertTrue(server.recordedRequests().isEmpty)
    }

    func testEnvelopeIntParsingHandlesZeroOneAndBooleans() throws {
        let zeroJSON = try JSONSerialization.jsonObject(
            with: Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8)
        )
        let zeroPage = try LibraryBrowseCodec.parsePage(from: zeroJSON, requestedStartIndex: 0, requestedLimit: 10)
        XCTAssertEqual(zeroPage.totalRecordCount, 0)
        XCTAssertEqual(zeroPage.startIndex, 0)

        let oneJSON = try JSONSerialization.jsonObject(
            with: Data(#"{"Items":[{"Id":"id-1","Name":"Item 1","Type":"Movie"}],"TotalRecordCount":1,"StartIndex":1}"#.utf8)
        )
        let onePage = try LibraryBrowseCodec.parsePage(from: oneJSON, requestedStartIndex: 0, requestedLimit: 10)
        XCTAssertEqual(onePage.totalRecordCount, 1)
        XCTAssertEqual(onePage.startIndex, 1)

        let boolJSON = try JSONSerialization.jsonObject(
            with: Data(#"{"Items":[],"TotalRecordCount":true,"StartIndex":true}"#.utf8)
        )
        let boolPage = try LibraryBrowseCodec.parsePage(from: boolJSON, requestedStartIndex: 0, requestedLimit: 10)
        XCTAssertNil(boolPage.totalRecordCount)
        XCTAssertEqual(boolPage.startIndex, 0)

        let falseJSON = try JSONSerialization.jsonObject(
            with: Data(#"{"Items":[],"TotalRecordCount":false,"StartIndex":false}"#.utf8)
        )
        let falsePage = try LibraryBrowseCodec.parsePage(from: falseJSON, requestedStartIndex: 4, requestedLimit: 10)
        XCTAssertNil(falsePage.totalRecordCount)
        XCTAssertEqual(falsePage.startIndex, 4)
    }

    func testServerCappedShortPagesLoadAllItemsInOrderWithoutExtraRequest() async throws {
        // Server caps each page to 1 entry even though client asks for 2 (5 total items in lib-alpha).
        server.setMaxServerPageSize(1)

        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: .none,
            pageSize: 2
        )

        var collectedIDs: [String] = []
        for expectedOffset in 0..<5 {
            let page = try await browser.loadNextPage()
            let unwrapped = try XCTUnwrap(page)
            XCTAssertEqual(unwrapped.startIndex, expectedOffset)
            XCTAssertEqual(unwrapped.nextStartIndex, expectedOffset + 1)
            XCTAssertEqual(unwrapped.totalRecordCount, 5)
            XCTAssertEqual(unwrapped.items.count, 1)
            XCTAssertEqual(unwrapped.hasMore, expectedOffset < 4)
            collectedIDs.append(contentsOf: unwrapped.items.map(\.id))
        }

        // Next call stops without issuing an extra request.
        let afterEnd = try await browser.loadNextPage()
        XCTAssertNil(afterEnd)

        let expectedIDs = ["alpha-1", "alpha-2", "alpha-3", "alpha-4", "alpha-5"]
        XCTAssertEqual(collectedIDs, expectedIDs)

        let state = await browser.state
        XCTAssertEqual(state.items.map(\.id), expectedIDs)
        XCTAssertEqual(Set(state.items.map(\.id)).count, 5)
        XCTAssertEqual(state.nextStartIndex, 5)
        XCTAssertEqual(state.totalRecordCount, 5)
        XCTAssertFalse(state.hasMore)

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests.map(\.startIndex), [0, 1, 2, 3, 4])
        XCTAssertEqual(requests.map(\.limit), [2, 2, 2, 2, 2])
    }

    func testLastPageEndsExactlyAtTotalAndOffsetBeyondTotalReturnsEmpty() async throws {
        // 4 items in lib-four, requested limit 3, server caps pages at 2 -> pages [0..<2] and [2..<4].
        server.setMaxServerPageSize(2)

        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-four",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: .none,
            pageSize: 3
        )

        let page1 = try await browser.loadNextPage()
        XCTAssertEqual(page1?.items.map(\.id), ["alpha-1", "alpha-2"])
        XCTAssertEqual(page1?.nextStartIndex, 2)
        XCTAssertEqual(page1?.totalRecordCount, 4)
        XCTAssertEqual(page1?.hasMore, true)

        let page2 = try await browser.loadNextPage()
        XCTAssertEqual(page2?.items.map(\.id), ["alpha-3", "alpha-4"])
        XCTAssertEqual(page2?.nextStartIndex, 4)
        XCTAssertEqual(page2?.totalRecordCount, 4)
        XCTAssertEqual(page2?.hasMore, false)

        let page3 = try await browser.loadNextPage()
        XCTAssertNil(page3)
        XCTAssertEqual(server.recordedRequests().count, 2)
        XCTAssertEqual(server.recordedRequests().map(\.startIndex), [0, 2])

        // Offset at and beyond total gives an empty page with hasMore == false.
        server.setMaxServerPageSize(nil)
        let query = LibraryBrowseQuery(libraryId: "lib-four", pageSize: 2)

        let atTotal = try await client.browseLibraryPage(query: query, startIndex: 4)
        XCTAssertTrue(atTotal.items.isEmpty)
        XCTAssertEqual(atTotal.totalRecordCount, 4)
        XCTAssertEqual(atTotal.startIndex, 4)
        XCTAssertEqual(atTotal.nextStartIndex, 4)
        XCTAssertFalse(atTotal.hasMore)

        let beyondTotal = try await client.browseLibraryPage(query: query, startIndex: 10)
        XCTAssertTrue(beyondTotal.items.isEmpty)
        XCTAssertEqual(beyondTotal.totalRecordCount, 4)
        XCTAssertEqual(beyondTotal.startIndex, 10)
        XCTAssertEqual(beyondTotal.nextStartIndex, 10)
        XCTAssertFalse(beyondTotal.hasMore)
    }

    func testParsePageRulesForShortPageUnreadableEntryEmptyAndOverflow() throws {
        let validItem: [String: Any] = ["Id": "item-1", "Name": "Item 1", "Type": "Movie"]
        let unreadableItem: [String: Any] = ["Name": "Missing Id"]

        // Fault A example: offset 0, total 5, limit 2, one entry returned -> nextStartIndex 1, hasMore true.
        let faultAPage = try LibraryBrowseCodec.parsePage(
            from: ["Items": [validItem], "StartIndex": 0, "TotalRecordCount": 5],
            requestedStartIndex: 0,
            requestedLimit: 2
        )
        XCTAssertEqual(faultAPage.items.map(\.id), ["item-1"])
        XCTAssertEqual(faultAPage.nextStartIndex, 1)
        XCTAssertTrue(faultAPage.hasMore)

        // Page whose only entry is unreadable still advances using raw entry count when total remains.
        let unreadablePage = try LibraryBrowseCodec.parsePage(
            from: ["Items": [unreadableItem], "StartIndex": 0, "TotalRecordCount": 5],
            requestedStartIndex: 0,
            requestedLimit: 2
        )
        XCTAssertTrue(unreadablePage.items.isEmpty)
        XCTAssertEqual(unreadablePage.nextStartIndex, 1)
        XCTAssertTrue(unreadablePage.hasMore)

        // Empty answer ends the list regardless of TotalRecordCount.
        let emptyWithTotal = try LibraryBrowseCodec.parsePage(
            from: ["Items": [], "StartIndex": 0, "TotalRecordCount": 5],
            requestedStartIndex: 0,
            requestedLimit: 2
        )
        XCTAssertTrue(emptyWithTotal.items.isEmpty)
        XCTAssertEqual(emptyWithTotal.nextStartIndex, 0)
        XCTAssertFalse(emptyWithTotal.hasMore)

        // Unusable totals (missing, non-number, 0, negative) fall back to comparing raw entry count to limit.
        let unusableTotals: [Any?] = [nil, "not-a-number", 0, -3]
        for rawTotal in unusableTotals {
            var shortEnvelope: [String: Any] = ["Items": [validItem], "StartIndex": 0]
            var fullEnvelope: [String: Any] = ["Items": [validItem, unreadableItem], "StartIndex": 0]
            if let rawTotal {
                shortEnvelope["TotalRecordCount"] = rawTotal
                fullEnvelope["TotalRecordCount"] = rawTotal
            }
            let shortPage = try LibraryBrowseCodec.parsePage(
                from: shortEnvelope,
                requestedStartIndex: 0,
                requestedLimit: 2
            )
            XCTAssertEqual(shortPage.nextStartIndex, 1)
            XCTAssertFalse(shortPage.hasMore)

            let fullPage = try LibraryBrowseCodec.parsePage(
                from: fullEnvelope,
                requestedStartIndex: 0,
                requestedLimit: 2
            )
            XCTAssertEqual(fullPage.nextStartIndex, 2)
            XCTAssertTrue(fullPage.hasMore)
        }

        // Near Int.max does not trap; overflow clamps nextStartIndex to Int.max and sets hasMore to false.
        let overflowFromRequested = try LibraryBrowseCodec.parsePage(
            from: ["Items": [validItem, validItem], "TotalRecordCount": Int.max],
            requestedStartIndex: Int.max - 1,
            requestedLimit: 2
        )
        XCTAssertEqual(overflowFromRequested.nextStartIndex, Int.max)
        XCTAssertFalse(overflowFromRequested.hasMore)

        let overflowFromResponseStart = try LibraryBrowseCodec.parsePage(
            from: ["Items": [validItem], "StartIndex": Int.max, "TotalRecordCount": Int.max],
            requestedStartIndex: 0,
            requestedLimit: 1
        )
        XCTAssertEqual(overflowFromResponseStart.startIndex, Int.max)
        XCTAssertEqual(overflowFromResponseStart.nextStartIndex, Int.max)
        XCTAssertFalse(overflowFromResponseStart.hasMore)

        let exactIntMax = try LibraryBrowseCodec.parsePage(
            from: ["Items": [validItem], "StartIndex": Int.max - 1, "TotalRecordCount": Int.max],
            requestedStartIndex: Int.max - 1,
            requestedLimit: 2
        )
        XCTAssertEqual(exactIntMax.nextStartIndex, Int.max)
        XCTAssertFalse(exactIntMax.hasMore)
    }

    func testSortFieldAllowlistAndJSONDecodingFallback() async throws {
        let invalidInputs = ["Unknown", "Bad,Key", "sortname", "dateCreated", "COMMUNITYRATING", "   ", ""]
        for raw in invalidInputs {
            let field = LibraryBrowseSortField(rawValue: raw)
            XCTAssertEqual(field, .sortName)
            XCTAssertEqual(field.rawValue, "SortName")

            let encoded = try JSONEncoder().encode(raw)
            let decoded = try JSONDecoder().decode(LibraryBrowseSortField.self, from: encoded)
            XCTAssertEqual(decoded, .sortName)
            XCTAssertEqual(decoded.rawValue, "SortName")
        }

        // Trimmed known key succeeds both directly and from JSON.
        XCTAssertEqual(LibraryBrowseSortField(rawValue: "  DateCreated \n"), .dateCreated)
        let trimmedDecoded = try JSONDecoder().decode(
            LibraryBrowseSortField.self,
            from: Data(#""  Runtime  ""#.utf8)
        )
        XCTAssertEqual(trimmedDecoded, .runtime)

        let sortWithUnknown = try JSONDecoder().decode(
            LibraryBrowseSort.self,
            from: Data(#"{"field":"Bad,Key","order":"Descending"}"#.utf8)
        )
        XCTAssertEqual(sortWithUnknown.field, .sortName)
        XCTAssertEqual(sortWithUnknown.order, .descending)

        // Verify invalid keys go out on the wire as SortName.
        for raw in ["Unknown", "Bad,Key", "dateCreated"] {
            let query = LibraryBrowseQuery(
                libraryId: "lib-alpha",
                sort: LibraryBrowseSort(field: LibraryBrowseSortField(rawValue: raw), order: .ascending),
                pageSize: 1
            )
            _ = try await client.browseLibraryPage(query: query, startIndex: 0)
        }
        let fallbackRequests = server.recordedRequests()
        XCTAssertEqual(fallbackRequests.map(\.sortBy), ["SortName", "SortName", "SortName"])

        // Verify all eight known keys go out unchanged.
        server.clearRecordedRequests()
        let knownFields: [(LibraryBrowseSortField, String)] = [
            (.sortName, "SortName"),
            (.dateCreated, "DateCreated"),
            (.premiereDate, "PremiereDate"),
            (.communityRating, "CommunityRating"),
            (.productionYear, "ProductionYear"),
            (.datePlayed, "DatePlayed"),
            (.runtime, "Runtime"),
            (.random, "Random"),
        ]
        for (field, expectedWireValue) in knownFields {
            let roundTripped = try JSONDecoder().decode(
                LibraryBrowseSortField.self,
                from: try JSONEncoder().encode(field)
            )
            XCTAssertEqual(roundTripped.rawValue, expectedWireValue)

            let query = LibraryBrowseQuery(
                libraryId: "lib-alpha",
                sort: LibraryBrowseSort(field: field, order: .ascending),
                pageSize: 1
            )
            _ = try await client.browseLibraryPage(query: query, startIndex: 0)
        }
        XCTAssertEqual(
            server.recordedRequests().map(\.sortBy),
            knownFields.map(\.1)
        )
    }

    func testPageSizeIsClampedIntoOneThroughFiveHundred() async throws {
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: -5).pageSize, 1)
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: 0).pageSize, 1)
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: 1).pageSize, 1)
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: 500).pageSize, 500)
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: 501).pageSize, 500)
        XCTAssertEqual(LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: Int.max).pageSize, 500)

        for requestedSize in [-5, 0, Int.max] {
            let query = LibraryBrowseQuery(libraryId: "lib-alpha", pageSize: requestedSize)
            _ = try await client.browseLibraryPage(query: query, startIndex: 0)
        }

        XCTAssertEqual(server.recordedRequests().map(\.limit), [1, 1, 500])
    }

    func testFilterWithoutMatchReturnsEmptyListAfterSingleRequest() async throws {
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-alpha",
            sort: LibraryBrowseSort(field: .sortName, order: .ascending),
            filter: LibraryBrowseFilter(genres: ["Documentary"], years: [1999]),
            pageSize: 10
        )

        let page1 = try await browser.loadNextPage()
        XCTAssertEqual(page1?.items, [])
        XCTAssertEqual(page1?.totalRecordCount, 0)
        XCTAssertEqual(page1?.hasMore, false)

        let page2 = try await browser.loadNextPage()
        XCTAssertNil(page2)

        let state = await browser.state
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertEqual(state.totalRecordCount, 0)
        XCTAssertFalse(state.hasMore)
        XCTAssertEqual(server.recordedRequests().count, 1)
    }

    func testSearchTermWithSpaceAndReservedCharactersReachesServerWithQueryParameters() async throws {
        let searchItems: [SyntheticFixtureItem] = [
            SyntheticFixtureItem(
                id: "search-1",
                name: "Alpha & #1 Special",
                type: "Movie",
                productionYear: 2023,
                communityRating: 8.5,
                dateCreatedOrder: 1,
                genres: ["Sci-Fi"],
                played: false,
                favorite: true,
                overview: "Synthetic overview search-1"
            ),
            SyntheticFixtureItem(
                id: "search-2",
                name: "Alpha Plain",
                type: "Movie",
                productionYear: 2023,
                communityRating: 7.0,
                dateCreatedOrder: 2,
                genres: ["Sci-Fi"],
                played: false,
                favorite: true,
                overview: "Synthetic overview search-2"
            ),
        ]
        try JSONEncoder().encode(searchItems)
            .write(to: tempDir.appendingPathComponent("lib-search.json"))

        let searchTerm = "Alpha & #1"
        let browser = LibraryBrowser(
            client: client,
            libraryId: "lib-search",
            sort: LibraryBrowseSort(field: .premiereDate, order: .descending),
            filter: LibraryBrowseFilter(
                flags: [.isFavorite],
                includeItemTypes: ["Movie"],
                genres: ["Sci-Fi"],
                years: [2023],
                isPlayed: false,
                isFavorite: true,
                searchTerm: searchTerm,
                recursive: false
            ),
            pageSize: 10
        )

        let page = try await browser.loadNextPage()
        XCTAssertEqual(page?.items.map(\.id), ["search-1"])
        XCTAssertEqual(page?.totalRecordCount, 1)
        XCTAssertEqual(page?.hasMore, false)

        let requests = server.recordedRequests()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.libraryId, "lib-search")
        XCTAssertEqual(request.sortBy, "PremiereDate")
        XCTAssertEqual(request.sortOrder, "Descending")
        XCTAssertEqual(request.filters, "IsFavorite")
        XCTAssertEqual(request.includeItemTypes, "Movie")
        XCTAssertEqual(request.genres, "Sci-Fi")
        XCTAssertEqual(request.years, "2023")
        XCTAssertEqual(request.isPlayed, "false")
        XCTAssertEqual(request.isFavorite, "true")
        XCTAssertEqual(request.recursive, "false")
        XCTAssertEqual(request.searchTerm, searchTerm)
    }
}
