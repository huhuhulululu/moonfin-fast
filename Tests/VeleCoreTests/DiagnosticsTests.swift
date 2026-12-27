import Foundation
import XCTest
@testable import VeleCore

#if canImport(Darwin)
import Darwin
private let socketStreamType = SOCK_STREAM
private let posixSocket = Darwin.socket
private let posixClose = Darwin.close
private let posixBind = Darwin.bind
private let posixListen = Darwin.listen
private let posixAccept = Darwin.accept
private let posixShutdown = Darwin.shutdown
private let posixShutdownRDWR = SHUT_RDWR
private let posixRead = Darwin.read
private let posixWrite = Darwin.write
private let posixSetsockopt = Darwin.setsockopt
private let posixGetsockname = Darwin.getsockname
#elseif canImport(Glibc)
import Glibc
private let socketStreamType = Int32(SOCK_STREAM.rawValue)
private let posixSocket = Glibc.socket
private let posixClose = Glibc.close
private let posixBind = Glibc.bind
private let posixListen = Glibc.listen
private let posixAccept = Glibc.accept
private let posixShutdown = Glibc.shutdown
private let posixShutdownRDWR = Int32(SHUT_RDWR)
private let posixRead = Glibc.read
private let posixWrite = Glibc.write
private let posixSetsockopt = Glibc.setsockopt
private let posixGetsockname = Glibc.getsockname
#endif

final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let body: Data

        static func json(_ status: Int = 200, _ object: Any) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            return Response(status: status, body: data)
        }

        static func text(_ status: Int, _ text: String = "") -> Response {
            Response(status: status, body: Data(text.utf8))
        }
    }

    typealias Handler = @Sendable (_ method: String, _ target: String) -> Response

    let port: UInt16
    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    private let listenFD: Int32
    private let handler: Handler
    private let lock = NSLock()
    private var stopped = false
    private var activeClientFDs: Set<Int32> = []
    private let acceptQueue = DispatchQueue(label: "vele.test.loopback.accept")
    private let clientQueue = DispatchQueue(label: "vele.test.loopback.client", attributes: .concurrent)

    init(handler: @escaping Handler) throws {
        self.handler = handler
        let fd = posixSocket(AF_INET, socketStreamType, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }

        var reuse: Int32 = 1
        _ = posixSetsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                posixBind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            _ = posixClose(fd)
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }

        guard posixListen(fd, 64) == 0 else {
            _ = posixClose(fd)
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                posixGetsockname(fd, sa, &boundLen)
            }
        }
        guard nameResult == 0 else {
            _ = posixClose(fd)
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    static func allocateUnusedPort() throws -> UInt16 {
        let fd = posixSocket(AF_INET, socketStreamType, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }
        defer { _ = posixClose(fd) }

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                posixBind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                posixGetsockname(fd, sa, &boundLen)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: "LoopbackHTTPServer", code: Int(errno))
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    func stop() {
        let clientsToShutdown: [Int32] = lock.withLock {
            if stopped { return [] }
            stopped = true
            return Array(activeClientFDs)
        }
        _ = posixShutdown(listenFD, posixShutdownRDWR)
        _ = posixClose(listenFD)
        for cfd in clientsToShutdown {
            _ = posixShutdown(cfd, posixShutdownRDWR)
        }
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func acceptLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    posixAccept(listenFD, sa, &clientLen)
                }
            }
            if cfd < 0 {
                if isStopped() { break }
                continue
            }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = posixSetsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            lock.withLock { _ = activeClientFDs.insert(cfd) }
            clientQueue.async { [weak self] in
                self?.serveClient(cfd)
            }
        }
    }

    private func serveClient(_ cfd: Int32) {
        defer {
            _ = lock.withLock { activeClientFDs.remove(cfd) }
            _ = posixClose(cfd)
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerDelimiter = Data("\r\n\r\n".utf8)

        while !isStopped() {
            var headerRange = buffer.range(of: headerDelimiter)
            while headerRange == nil {
                let n = posixRead(cfd, &chunk, chunk.count)
                if n <= 0 { return }
                buffer.append(chunk, count: n)
                headerRange = buffer.range(of: headerDelimiter)
            }
            guard let range = headerRange else { return }
            let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            guard let headerText = String(data: headerData, encoding: .utf8) else { return }
            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return }
            let method = String(parts[0])
            let target = String(parts[1])

            var contentLength = 0
            var closeAfter = false
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                    if key == "content-length", let parsed = Int(val), parsed > 0 {
                        contentLength = parsed
                    } else if key == "connection", val.contains("close") {
                        closeAfter = true
                    }
                }
            }

            let bodyStart = range.upperBound
            let totalNeeded = bodyStart + contentLength
            while buffer.count < totalNeeded {
                let n = posixRead(cfd, &chunk, chunk.count)
                if n <= 0 { return }
                buffer.append(chunk, count: n)
            }
            buffer.removeSubrange(buffer.startIndex..<totalNeeded)

            let response = handler(method, target)
            let reason = Self.reasonPhrase(for: response.status)
            let connectionHeader = closeAfter ? "close" : "keep-alive"
            let head = "HTTP/1.1 \(response.status) \(reason)\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(response.body.count)\r\n"
                + "Connection: \(connectionHeader)\r\n\r\n"
            var wire = Data(head.utf8)
            wire.append(response.body)

            let ok = wire.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < raw.count {
                    #if canImport(Glibc)
                    let sent = Glibc.send(cfd, base.advanced(by: written), raw.count - written, Int32(MSG_NOSIGNAL))
                    #else
                    let sent = posixWrite(cfd, base.advanced(by: written), raw.count - written)
                    #endif
                    if sent <= 0 { return false }
                    written += sent
                }
                return true
            }
            if !ok || closeAfter { return }
        }
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

final class DiagnosticsTests: XCTestCase {
    func testWindowMustOverlapAScreenWithPositiveArea() {
        let screens = [CGRect(x: -200, y: 0, width: 100, height: 100),
                       CGRect(x: 0, y: 0, width: 100, height: 100)]
        func visible(_ x: CGFloat) -> Bool {
            VeleDiagnostics.intersectsScreen(CGRect(x: x, y: 10, width: 30, height: 30), screens: screens)
        }
        XCTAssertFalse(visible(1100))
        XCTAssertFalse(visible(100))
        XCTAssertFalse(visible(-80))
        XCTAssertTrue(visible(-110))
        XCTAssertTrue(visible(99))
    }

    func testInitialSnapshotIsEmpty() {
        let diag = VeleDiagnostics()
        let snap = diag.snapshot()
        XCTAssertTrue(snap.endpoints.isEmpty)
        XCTAssertEqual(snap.images, VeleDiagnostics.ImageCounters())
    }

    func testRecordEndpointImageOutcomesAndReset() {
        let diag = VeleDiagnostics()
        diag.recordEndpoint(name: "views", ms: 42, status: 200)
        diag.recordEndpoint(name: "resume", ms: -5, status: 500)

        for outcome in VeleDiagnostics.ImageOutcome.allCases {
            diag.recordImage(outcome: outcome)
        }
        diag.recordImage(outcome: .memory)
        diag.recordImage(outcome: .network)

        let snap = diag.snapshot()
        XCTAssertEqual(snap.endpoints, [
            VeleDiagnostics.EndpointRecord(name: "views", ms: 42, status: 200),
            VeleDiagnostics.EndpointRecord(name: "resume", ms: 0, status: 500),
        ])
        XCTAssertEqual(
            snap.images,
            VeleDiagnostics.ImageCounters(memory: 2, disk: 1, network: 2, failed: 1, placeholder: 1)
        )

        diag.reset()
        let cleared = diag.snapshot()
        XCTAssertTrue(cleared.endpoints.isEmpty)
        XCTAssertEqual(cleared.images, VeleDiagnostics.ImageCounters())
    }

    func testConcurrentRecordingIsThreadSafe() async {
        let diag = VeleDiagnostics()
        let workers = 16
        let iterationsPerWorker = 50
        let outcomes = VeleDiagnostics.ImageOutcome.allCases

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    for i in 0..<iterationsPerWorker {
                        diag.recordEndpoint(name: "ep-\(worker % 4)", ms: i, status: 200)
                        let outcome = outcomes[i % outcomes.count]
                        diag.recordImage(outcome: outcome)
                        if i % 10 == 0 {
                            _ = diag.snapshot()
                        }
                    }
                }
            }
        }

        let snap = diag.snapshot()
        let expectedTotal = workers * iterationsPerWorker
        XCTAssertEqual(snap.endpoints.count, VeleDiagnostics.maxEndpointRecords)

        let expectedPerOutcome = expectedTotal / outcomes.count
        XCTAssertEqual(snap.images.memory, expectedPerOutcome)
        XCTAssertEqual(snap.images.disk, expectedPerOutcome)
        XCTAssertEqual(snap.images.network, expectedPerOutcome)
        XCTAssertEqual(snap.images.failed, expectedPerOutcome)
        XCTAssertEqual(snap.images.placeholder, expectedPerOutcome)
    }

    func testSnapshotEncodingAndDecodingSchema() throws {
        let diag = Diagnostics()
        diag.recordEndpoint(name: "views", ms: 18, status: 200)
        diag.recordEndpoint(name: "latest", ms: 95, status: 200)
        diag.recordImage(outcome: .memory)
        diag.recordImage(outcome: .disk)
        diag.recordImage(outcome: .disk)
        diag.recordImage(outcome: .network)
        diag.recordImage(outcome: .failed)
        diag.recordImage(outcome: .placeholder)

        let original = diag.snapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(original)

        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let endpoints = try XCTUnwrap(raw["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.count, 2)
        XCTAssertEqual(endpoints[0]["name"] as? String, "views")
        XCTAssertEqual(endpoints[0]["ms"] as? Int, 18)
        XCTAssertEqual(endpoints[0]["status"] as? Int, 200)

        let images = try XCTUnwrap(raw["images"] as? [String: Int])
        XCTAssertEqual(images["memory"], 1)
        XCTAssertEqual(images["disk"], 2)
        XCTAssertEqual(images["network"], 1)
        XCTAssertEqual(images["failed"], 1)
        XCTAssertEqual(images["placeholder"], 1)

        let decoded = try JSONDecoder().decode(VeleDiagnostics.Snapshot.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testEndpointRingBufferKeepsLatest500InOrder() {
        let diag = VeleDiagnostics()
        for i in 1...501 {
            diag.recordEndpoint(name: "nextup", ms: i, status: 200)
        }
        let snap = diag.snapshot()
        XCTAssertEqual(snap.endpoints.count, 500)
        XCTAssertEqual(snap.endpoints.first?.ms, 2)
        XCTAssertEqual(snap.endpoints.last?.ms, 501)

        for i in 502...1005 {
            diag.recordEndpoint(name: "views", ms: i, status: 200)
        }
        let snap2 = diag.snapshot()
        XCTAssertEqual(snap2.endpoints.count, 500)
        XCTAssertEqual(snap2.endpoints.first?.ms, 506)
        XCTAssertEqual(snap2.endpoints.last?.ms, 1005)
    }

    func testEndpointNameClassifiesKnownAndUnknownPathsWithoutLeakingUserText() {
        let cases: [(String, String)] = [
            ("/System/Info/Public", "public_info"),
            ("/Users/AuthenticateByName", "login"),
            ("/Users/secret-user-1/Views", "views"),
            ("/Users/secret-user-1/Items/Resume?api_key=tok-9", "resume"),
            ("/Shows/NextUp?UserId=secret-user-1", "nextup"),
            ("/Items/Latest", "latest"),
            ("/Users/secret-user-1/Items/Latest", "latest"),
            ("/Users/secret-user-1/Items?SearchTerm=private-query", "items"),
            ("/Users/secret-user-1/Items/secret-item-2", "item"),
            ("/Shows/secret-series-3/Seasons", "seasons"),
            ("/Shows/secret-series-3/Episodes", "episodes"),
            ("/Items/secret-item-2/PlaybackInfo", "playback_info"),
            ("/Sessions/Playing", "playing_start"),
            ("/Sessions/Playing/Progress", "playing_progress"),
            ("/Sessions/Playing/Stopped", "playing_stopped"),
            ("/Custom/secret-user-1/secret-host.local?token=tok-9", "other"),
            ("", "other"),
        ]

        for (path, expected) in cases {
            let name = VeleDiagnostics.endpointName(forPath: path)
            XCTAssertEqual(name, expected, "path=\(path)")
            XCTAssertFalse(name.contains("secret"))
            XCTAssertFalse(name.contains("tok-9"))
            XCTAssertFalse(name.contains("private-query"))
        }
    }

    func testClientRecordsSuccess404NoConnectionAndRedactsNames() async throws {
        let secretUserId = "uid-synthetic-941"
        let secretItemId = "iid-synthetic-852"
        let secretSeriesId = "sid-synthetic-763"
        let secretToken = "tok-synthetic-674"
        let secretQuery = "qry-synthetic-585"
        let deviceId = "dev-synthetic-496"

        let server = try LoopbackHTTPServer { method, target in
            let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            switch (method, path) {
            case ("GET", "/System/Info/Public"):
                return .json(200, ["ServerName": "LocalTestServer"])
            case ("POST", "/Users/AuthenticateByName"):
                return .json(200, [
                    "AccessToken": secretToken,
                    "ServerId": "srv-local",
                    "User": ["Id": secretUserId, "Name": "tester"],
                ])
            case ("GET", "/Users/\(secretUserId)/Views"):
                return .json(200, ["Items": [["Id": "lib-1", "Name": "Movies", "Type": "CollectionFolder", "CollectionType": "movies"]]])
            case ("GET", "/Users/\(secretUserId)/Items/\(secretItemId)"):
                return .json(200, ["Id": secretItemId, "Name": "Sample", "Type": "Movie"])
            case ("GET", "/Users/\(secretUserId)/Items/missing-404"):
                return .text(404, "not found")
            case ("GET", "/Shows/\(secretSeriesId)/Seasons"):
                return .json(200, ["Items": []])
            case ("GET", "/Unknown/\(secretUserId)/Custom"):
                return .json(200, ["ok": true])
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }

        let diag = VeleDiagnostics()

        // 1. publicInfo success
        let info = try await VeleClient.publicInfo(baseURL: server.baseURL, deviceId: deviceId, diagnostics: diag)
        XCTAssertEqual(info["ServerName"] as? String, "LocalTestServer")

        // 2. login success (records login then public_info)
        let session = try await VeleClient.login(
            baseURL: server.baseURL,
            username: "tester",
            password: "pw",
            deviceId: deviceId,
            diagnostics: diag
        )
        XCTAssertEqual(session.token, secretToken)
        XCTAssertEqual(session.userId, secretUserId)

        let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: deviceId, diagnostics: diag)

        // 3. request success across known and unknown paths
        let views = try await client.views()
        XCTAssertEqual(views.count, 1)
        let fetched = try await client.item(id: secretItemId)
        XCTAssertEqual(fetched?.id, secretItemId)
        _ = try await client.seasons(seriesId: secretSeriesId)
        _ = try await client.request("GET", "/Unknown/\(secretUserId)/Custom", query: ["q": secretQuery])

        // 4. 404 preserves VeleError.http(404, _) and records status 404
        do {
            _ = try await client.item(id: "missing-404")
            XCTFail("Expected HTTP 404")
        } catch VeleError.http(let code, _) {
            XCTAssertEqual(code, 404)
        }

        // 5. No connection records status -1 for request, publicInfo and login
        let closedPort = try LoopbackHTTPServer.allocateUnusedPort()
        let closedURL = URL(string: "http://127.0.0.1:\(closedPort)")!
        let closedClient = VeleClient(baseURL: closedURL, session: session, deviceId: deviceId, diagnostics: diag)

        do {
            _ = try await closedClient.views()
            XCTFail("Expected connection failure for request")
        } catch {}

        do {
            _ = try await VeleClient.publicInfo(baseURL: closedURL, deviceId: deviceId, diagnostics: diag)
            XCTFail("Expected connection failure for publicInfo")
        } catch {}

        do {
            _ = try await VeleClient.login(
                baseURL: closedURL,
                username: "tester",
                password: "pw",
                deviceId: deviceId,
                diagnostics: diag
            )
            XCTFail("Expected connection failure for login")
        } catch {}

        let records = diag.snapshot().endpoints
        let expected: [(String, Int)] = [
            ("public_info", 200),
            ("login", 200),
            ("public_info", 200),
            ("views", 200),
            ("item", 200),
            ("seasons", 200),
            ("other", 200),
            ("item", 404),
            ("views", -1),
            ("public_info", -1),
            ("login", -1),
        ]
        XCTAssertEqual(records.count, expected.count)
        for (record, exp) in zip(records, expected) {
            XCTAssertEqual(record.name, exp.0)
            XCTAssertEqual(record.status, exp.1)
            XCTAssertGreaterThanOrEqual(record.ms, 0)
        }

        let forbiddenSubstrings = [
            secretUserId,
            secretItemId,
            secretSeriesId,
            secretToken,
            secretQuery,
            deviceId,
            "127.0.0.1",
            "\(server.port)",
            "\(closedPort)",
        ]
        for record in records {
            for forbidden in forbiddenSubstrings {
                XCTAssertFalse(
                    record.name.contains(forbidden),
                    "Endpoint name \(record.name) leaked \(forbidden)"
                )
            }
        }
    }

    func testClient501CallsKeepLatest500() async throws {
        let server = try LoopbackHTTPServer { _, _ in
            .json(200, ["Items": []])
        }
        defer { server.stop() }

        let diag = VeleDiagnostics()
        let session = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "Local",
            serverId: "srv",
            userId: "u1",
            userName: "u1",
            token: "t1"
        )
        let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "d1", diagnostics: diag)

        _ = try await client.views()
        for _ in 0..<500 {
            _ = try await client.nextUp(limit: 1)
        }

        let records = diag.snapshot().endpoints
        XCTAssertEqual(records.count, 500)
        XCTAssertTrue(records.allSatisfy { $0.name == "nextup" && $0.status == 200 })
    }

    func testClientRecordsDamaged200AsMinusOneAndEmpty2xxWithStatus() async throws {
        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var publicInfoResponse: LoopbackHTTPServer.Response = .text(200, "{damaged")
            var loginResponse: LoopbackHTTPServer.Response = .text(200, "{damaged")

            func setPublicInfo(_ response: LoopbackHTTPServer.Response) {
                lock.withLock { publicInfoResponse = response }
            }

            func getPublicInfo() -> LoopbackHTTPServer.Response {
                lock.withLock { publicInfoResponse }
            }

            func setLogin(_ response: LoopbackHTTPServer.Response) {
                lock.withLock { loginResponse = response }
            }

            func getLogin() -> LoopbackHTTPServer.Response {
                lock.withLock { loginResponse }
            }
        }

        let box = ModeBox()
        let server = try LoopbackHTTPServer { method, target in
            let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            switch (method, path) {
            case ("GET", "/Users/u1/Views"):
                return .text(200, "{damaged")
            case ("GET", "/Users/u1/Items/empty-200"):
                return .text(200, "")
            case ("GET", "/Users/u1/Items/empty-204"):
                return .text(204, "")
            case ("POST", "/Users/u1/FavoriteItems/damaged"):
                return .text(200, "{damaged")
            case ("POST", "/Users/u1/FavoriteItems/dup-keys"):
                return .text(200, "{\"IsFavorite\":true,\"IsFavorite\":false}")
            case ("POST", "/Users/u1/FavoriteItems/empty-204"):
                return .text(204, "")
            case ("GET", "/System/Info/Public"):
                return box.getPublicInfo()
            case ("POST", "/Users/AuthenticateByName"):
                return box.getLogin()
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }

        let diag = VeleDiagnostics()
        let session = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "Local",
            serverId: "srv",
            userId: "u1",
            userName: "u1",
            token: "t1"
        )
        let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "d1", diagnostics: diag)

        // 1. request: damaged 200 throws and records -1; empty 200 and 204 succeed with their status.
        do {
            _ = try await client.views()
            XCTFail("Expected damaged 200 JSON to throw")
        } catch {}

        let empty200 = try await client.request("GET", "/Users/u1/Items/empty-200")
        XCTAssertTrue((empty200 as? [String: Any])?.isEmpty == true)

        let empty204 = try await client.request("GET", "/Users/u1/Items/empty-204")
        XCTAssertTrue((empty204 as? [String: Any])?.isEmpty == true)

        // 2. confirmedWrite: damaged 200 and duplicate-key 200 throw and record -1; empty 204 records 204.
        do {
            _ = try await client.confirmedWrite("POST", "/Users/u1/FavoriteItems/damaged")
            XCTFail("Expected damaged confirmedWrite 200 JSON to throw")
        } catch {}

        do {
            _ = try await client.confirmedWrite("POST", "/Users/u1/FavoriteItems/dup-keys")
            XCTFail("Expected duplicate-key confirmedWrite 200 JSON to throw")
        } catch {}

        let writeEmpty204 = try await client.confirmedWrite("POST", "/Users/u1/FavoriteItems/empty-204")
        XCTAssertTrue((writeEmpty204 as? [String: Any])?.isEmpty == true)

        // 3. publicInfo: damaged 200 returns [:] without throwing and records -1; empty 200/204 record status.
        box.setPublicInfo(.text(200, "{damaged"))
        let damagedInfo = try await VeleClient.publicInfo(baseURL: server.baseURL, deviceId: "d1", diagnostics: diag)
        XCTAssertTrue(damagedInfo.isEmpty)

        box.setPublicInfo(.text(200, ""))
        let emptyInfo200 = try await VeleClient.publicInfo(baseURL: server.baseURL, deviceId: "d1", diagnostics: diag)
        XCTAssertTrue(emptyInfo200.isEmpty)

        box.setPublicInfo(.text(204, ""))
        let emptyInfo204 = try await VeleClient.publicInfo(baseURL: server.baseURL, deviceId: "d1", diagnostics: diag)
        XCTAssertTrue(emptyInfo204.isEmpty)

        // 4. login: damaged 200 and 200 missing required fields throw and record -1.
        box.setLogin(.text(200, "{damaged"))
        do {
            _ = try await VeleClient.login(
                baseURL: server.baseURL,
                username: "u1",
                password: "pw",
                deviceId: "d1",
                diagnostics: diag
            )
            XCTFail("Expected damaged login 200 JSON to throw")
        } catch {}

        box.setLogin(.json(200, ["ServerId": "srv"]))
        do {
            _ = try await VeleClient.login(
                baseURL: server.baseURL,
                username: "u1",
                password: "pw",
                deviceId: "d1",
                diagnostics: diag
            )
            XCTFail("Expected login missing AccessToken/User to throw")
        } catch VeleError.decoding {
            // Expected decoding error.
        }

        let records = diag.snapshot().endpoints
        let expected: [(String, Int)] = [
            ("views", -1),
            ("item", 200),
            ("item", 204),
            ("other", -1),
            ("other", -1),
            ("other", 204),
            ("public_info", -1),
            ("public_info", 200),
            ("public_info", 204),
            ("login", -1),
            ("login", -1),
        ]
        XCTAssertEqual(records.count, expected.count)
        for (record, exp) in zip(records, expected) {
            XCTAssertEqual(record.name, exp.0)
            XCTAssertEqual(record.status, exp.1)
        }
    }
}
