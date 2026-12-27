import Foundation
import XCTest
import VeleCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Glibc)
private let fixtureStreamSocket = Int32(SOCK_STREAM.rawValue)
#else
private let fixtureStreamSocket = SOCK_STREAM
#endif

#if canImport(Darwin)
private let fixtureSendFlags: Int32 = 0
#else
private let fixtureSendFlags = Int32(MSG_NOSIGNAL)
#endif

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
}

/// Synthetic favorites service that lives inside the test process. It listens on 127.0.0.1 with a
/// system-assigned port, keeps one favorite flag per known item and records every request it gets.
private final class FavoriteLoopbackServer: @unchecked Sendable {
    struct Request: Equatable {
        let method: String
        /// Raw request target, so an unexpected query string or extra path segment shows up.
        let target: String
        let userId: String?
        let itemId: String?
        let authorization: String?
        let body: Data
    }

    let userId: String
    let token: String
    let baseURL: URL

    private let listener: Int32
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var stopping = false
    private var states: [String: Bool]
    private var rejections: [String: Int] = [:]
    /// When set, successful favorite routes return this payload and may skip updating `states`.
    private var successOverrides: [String: (payload: String, mutate: Bool)] = [:]
    private var recorded: [Request] = []

    init(userId: String, token: String, favorites: [String: Bool]) throws {
        let listener = socket(AF_INET, fixtureStreamSocket, 0)
        guard listener >= 0 else { throw FixtureError(description: "socket failed: errno \(errno)") }

        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(listener, generic, length) == 0
                    && listen(listener, 16) == 0
                    && getsockname(listener, generic, &length) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard listening, port != 0, let baseURL = URL(string: "http://127.0.0.1:\(port)") else {
            let code = errno
            close(listener)
            throw FixtureError(description: "could not listen on 127.0.0.1: errno \(code)")
        }

        self.userId = userId
        self.token = token
        self.baseURL = baseURL
        self.listener = listener
        self.states = favorites
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var favorites: [String: Bool] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }

    /// Makes every later request for `itemId` fail with `status`, leaving its state untouched.
    func reject(itemId: String, status: Int) {
        lock.lock()
        defer { lock.unlock() }
        rejections[itemId] = status
    }

    /// Forces the next successful answers for `itemId` to use `payload`. When `mutate` is false the
    /// stored favorite flag is left as-is even though POST or DELETE was accepted.
    func overrideSuccess(itemId: String, payload: String, mutate: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        successOverrides[itemId] = (payload, mutate)
    }

    func stop() {
        lock.lock()
        let alreadyStopping = stopping
        stopping = true
        lock.unlock()
        guard !alreadyStopping else { return }
        // Bounded, so an accept loop that never comes back cannot hang the suite.
        _ = finished.wait(timeout: .now() + 5)
        close(listener)
    }

    private var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    private func acceptLoop() {
        defer { finished.signal() }
        while !shouldStop {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 50) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            serve(connection)
            close(connection)
        }
    }

    private func serve(_ connection: Int32) {
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let chunkSize = 4096
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var received = Data()
        // A client that stops sending must not park the accept loop, so wait for bytes with a deadline.
        func receiveMore() -> Bool {
            var descriptor = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 5000) > 0 else { return false }
            let count = recv(connection, &chunk, chunkSize, 0)
            guard count > 0 else { return false }
            received.append(contentsOf: chunk[0..<count])
            return true
        }

        let separator = Data("\r\n\r\n".utf8)
        var headEnd = received.range(of: separator)
        while headEnd == nil {
            guard receiveMore() else { return }
            headEnd = received.range(of: separator)
        }
        guard let headEnd else { return }

        var lines = String(decoding: received[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count == 3 else { return }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[line[..<colon].lowercased()] = value
        }

        let declaredLength = Int(headers["content-length"] ?? "") ?? 0
        while received.count - headEnd.upperBound < declaredLength {
            guard receiveMore() else { return }
        }
        let body = Data(received[headEnd.upperBound...])

        let (status, payload) = respond(method: requestLine[0], target: requestLine[1], headers: headers, body: body)
        let response = Data((
            "HTTP/1.1 \(status) \(status < 300 ? "OK" : "Rejected")\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(payload.utf8.count)\r\n"
                + "Connection: close\r\n\r\n"
                + payload
        ).utf8)
        response.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let sent = send(connection, base + offset, bytes.count - offset, fixtureSendFlags)
                guard sent > 0 else { return }
                offset += sent
            }
        }
    }

    private func respond(method: String, target: String, headers: [String: String], body: Data) -> (Int, String) {
        // Only "/Users/{userId}/FavoriteItems/{itemId}" addresses an item; anything else is unknown.
        let parts = target.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let addressed = parts.count == 5 && parts[0].isEmpty && parts[1] == "Users" && parts[3] == "FavoriteItems"
        let pathUser = addressed ? parts[2] : nil
        let pathItem = addressed ? parts[4] : nil

        lock.lock()
        defer { lock.unlock() }
        recorded.append(Request(
            method: method,
            target: target,
            userId: pathUser,
            itemId: pathItem,
            authorization: headers["authorization"],
            body: body
        ))

        // The fixture reads bodies by Content-Length only, so refuse anything it could misrecord.
        guard headers["transfer-encoding"] == nil else { return (501, #"{"error":"unsupported body"}"#) }
        guard headers["authorization"]?.contains("Token=\"\(token)\"") == true else {
            return (401, #"{"error":"unauthenticated"}"#)
        }
        guard let pathUser, let pathItem else { return (404, #"{"error":"unknown route"}"#) }
        guard pathUser == userId else { return (403, #"{"error":"foreign user"}"#) }
        guard states[pathItem] != nil else { return (404, #"{"error":"unknown item"}"#) }
        if let status = rejections[pathItem] { return (status, #"{"error":"rejected"}"#) }

        let override = successOverrides.removeValue(forKey: pathItem)
        let mutate = override?.mutate ?? true
        switch method {
        case "POST":
            if mutate { states[pathItem] = true }
        case "DELETE":
            if mutate { states[pathItem] = false }
        default: return (405, #"{"error":"unsupported method"}"#)
        }
        if let override {
            return (200, override.payload)
        }
        return (200, states[pathItem] == true ? #"{"IsFavorite":true}"# : #"{"IsFavorite":false}"#)
    }
}

final class FavoriteActionTests: XCTestCase {
    private struct Fixture {
        let server: FavoriteLoopbackServer
        let client: VeleClient
        let deviceId: String
    }

    private enum Outcome {
        case reached(FavoriteState)
        case failed(Error)
    }

    private let targetItem = "fixture-item-target"
    private let keptFavorite = "fixture-item-kept-favorite"
    private let keptPlain = "fixture-item-kept-plain"
    private var servers: [FavoriteLoopbackServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers.removeAll()
        super.tearDown()
    }

    // MARK: Fixture

    /// Starts a private service holding the target item plus two bystanders, one in each state, so
    /// a request that touched anything but the target is visible whichever way it was changed.
    private func makeFixture(targetIsFavorite: Bool) throws -> Fixture {
        let server = try FavoriteLoopbackServer(
            userId: "fixture-user-\(UUID().uuidString)",
            token: "fixture-token-\(UUID().uuidString)",
            favorites: [targetItem: targetIsFavorite, keptFavorite: true, keptPlain: false]
        )
        servers.append(server)
        let deviceId = "fixture-device-\(UUID().uuidString)"
        let client = makeClient(server, userId: server.userId, token: server.token, deviceId: deviceId)
        return Fixture(server: server, client: client, deviceId: deviceId)
    }

    private func makeClient(_ server: FavoriteLoopbackServer, userId: String, token: String, deviceId: String) -> VeleClient {
        let session = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "fixture",
            serverId: "fixture",
            userId: userId,
            userName: "fixture",
            token: token
        )
        return VeleClient(baseURL: server.baseURL, session: session, deviceId: deviceId)
    }

    private func attempt(_ client: VeleClient, itemId: String, target: FavoriteState) async -> Outcome {
        do {
            return .reached(try await client.setFavorite(itemId: itemId, to: target))
        } catch {
            return .failed(error)
        }
    }

    // MARK: Assertions

    /// Every recorded request must use the expected method and address this session's user and the
    /// given item, authenticated by the existing header and without a body.
    private func assertRequests(
        _ fixture: Fixture,
        are methods: [String],
        forItem itemId: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let session = fixture.client.session
        let requests = fixture.server.requests
        XCTAssertEqual(requests.map(\.method), methods, file: file, line: line)
        for request in requests {
            XCTAssertEqual(request.userId, session.userId, "user id in path", file: file, line: line)
            XCTAssertEqual(request.itemId, itemId, "item id in path", file: file, line: line)
            XCTAssertEqual(
                request.target, "/Users/\(session.userId)/FavoriteItems/\(itemId)", "request target", file: file, line: line
            )
            XCTAssertEqual(
                request.authorization,
                veleAuthHeader(token: session.token, deviceId: fixture.deviceId),
                "Authorization header",
                file: file,
                line: line
            )
            XCTAssertEqual(request.body, Data(), "request body", file: file, line: line)
        }
    }

    private func assertFavorites(
        _ server: FavoriteLoopbackServer,
        targetIsFavorite: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            server.favorites,
            [targetItem: targetIsFavorite, keptFavorite: true, keptPlain: false],
            "target item state, with the other items untouched",
            file: file,
            line: line
        )
    }

    private func assertRejected(
        _ outcome: Outcome,
        withStatus status: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failed(let error) = outcome else {
            return XCTFail("a rejected call must not be reported as success: \(outcome)", file: file, line: line)
        }
        guard let veleError = error as? VeleError, case .http(let code, _) = veleError else {
            return XCTFail("expected VeleError.http, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(code, status, file: file, line: line)
    }

    /// Unconfirmed means `VeleError.decoding`, so a caller can tell it from an opposite state.
    private func assertUnconfirmed(
        _ outcome: Outcome,
        _ context: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failed(let error) = outcome else {
            return XCTFail(
                "unconfirmed favorite must not be reported as success: \(outcome) \(context)", file: file, line: line
            )
        }
        guard let veleError = error as? VeleError, case .decoding = veleError else {
            return XCTFail("expected VeleError.decoding, got \(error) \(context)", file: file, line: line)
        }
    }

    private func assertOppositeState(
        _ outcome: Outcome,
        requested: FavoriteState,
        confirmed: FavoriteState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failed(let error) = outcome else {
            return XCTFail("opposite favorite state must not be reported as success: \(outcome)", file: file, line: line)
        }
        guard let favoriteError = error as? FavoriteActionError, case .oppositeState(let req, let conf) = favoriteError else {
            return XCTFail("expected FavoriteActionError.oppositeState, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(req, requested, file: file, line: line)
        XCTAssertEqual(conf, confirmed, file: file, line: line)
    }

    // MARK: Server answer decides returned state

    func testSettingFavoriteWhenServerStillSaysNotFavoriteMustNotReportFavorite() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":false}"#, mutate: false)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertOppositeState(outcome, requested: .favorite, confirmed: .notFavorite)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    func testSettingFavoriteWhenServerSaysOppositeThrowsOppositeState() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":false}"#)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertOppositeState(outcome, requested: .favorite, confirmed: .notFavorite)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testClearingFavoriteWhenServerSaysOppositeThrowsOppositeState() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":true}"#)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .notFavorite)

        assertOppositeState(outcome, requested: .notFavorite, confirmed: .favorite)
        assertRequests(fixture, are: ["DELETE"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    func testConfirmedFavoriteStateFromServerAnswerWhenSetting() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":true}"#)

        let reached = try await fixture.client.setFavorite(itemId: targetItem, to: .favorite)

        XCTAssertEqual(reached, .favorite)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testConfirmedFavoriteStateFromServerAnswerWhenClearing() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":false}"#)

        let reached = try await fixture.client.setFavorite(itemId: targetItem, to: .notFavorite)

        XCTAssertEqual(reached, .notFavorite)
        assertRequests(fixture, are: ["DELETE"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    func testMissingIsFavoriteFieldThrowsUnconfirmed() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{}"#)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertUnconfirmed(outcome)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testNonBooleanIsFavoriteFieldThrowsUnconfirmed() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":"yes"}"#)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertUnconfirmed(outcome)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testEmptySuccessBodyThrowsUnconfirmed() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: "")

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertUnconfirmed(outcome)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testDamagedJSONThrowsUnconfirmed() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":tr"#)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertUnconfirmed(outcome)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testNumbersAndNullInIsFavoriteAreUnconfirmedInBothDirections() async throws {
        // 1 and 0 are numbers, not the JSON literals true and false, so they confirm nothing.
        for value in ["1", "0", "1.0", "null"] {
            for target in [FavoriteState.favorite, .notFavorite] {
                let fixture = try makeFixture(targetIsFavorite: target != .favorite)
                fixture.server.overrideSuccess(itemId: targetItem, payload: #"{"IsFavorite":\#(value)}"#)

                let outcome = await attempt(fixture.client, itemId: targetItem, target: target)

                assertUnconfirmed(outcome, "for IsFavorite \(value) and target \(target)")
                assertRequests(fixture, are: [target == .favorite ? "POST" : "DELETE"], forItem: targetItem)
            }
        }
    }

    // MARK: Transport failure

    func testTransportFailureSurfacesAsRequestThrewIt() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        // Closes the listening port, so every later connection is refused.
        fixture.server.stop()

        var direct: Error?
        do {
            _ = try await fixture.client.request("POST", "/Users/\(fixture.server.userId)/FavoriteItems/\(targetItem)")
        } catch {
            direct = error
        }
        guard let direct else { return XCTFail("the request to a closed port must fail") }

        for target in [FavoriteState.favorite, .notFavorite] {
            let outcome = await attempt(fixture.client, itemId: targetItem, target: target)
            guard case .failed(let error) = outcome else {
                XCTFail("a transport failure must not be reported as success: \(outcome)")
                continue
            }
            XCTAssertFalse(error is VeleError, "transport failure must not be rewritten: \(error)")
            XCTAssertFalse(error is FavoriteActionError, "transport failure is no opposite state: \(error)")
            XCTAssertTrue(type(of: error) == type(of: direct), "\(type(of: error)) is not \(type(of: direct))")
            XCTAssertEqual(error.localizedDescription, direct.localizedDescription)
        }
        XCTAssertEqual(fixture.server.requests, [])
    }

    // MARK: Reaching the target state

    func testSettingFavoritePostsForTargetItemAndReportsFavorite() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)

        let reached = try await fixture.client.setFavorite(itemId: targetItem, to: .favorite)

        XCTAssertEqual(reached, .favorite)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testClearingFavoriteDeletesForTargetItemAndReportsNotFavorite() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)

        let reached = try await fixture.client.setFavorite(itemId: targetItem, to: .notFavorite)

        XCTAssertEqual(reached, .notFavorite)
        assertRequests(fixture, are: ["DELETE"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    // MARK: Server rejection

    func testRejectedFavoriteSurfacesVeleErrorAndIsNotReportedAsSuccess() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        fixture.server.reject(itemId: targetItem, status: 403)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .favorite)

        assertRejected(outcome, withStatus: 403)
        assertRequests(fixture, are: ["POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    func testRejectedClearSurfacesVeleErrorAndIsNotReportedAsSuccess() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)
        fixture.server.reject(itemId: targetItem, status: 500)

        let outcome = await attempt(fixture.client, itemId: targetItem, target: .notFavorite)

        assertRejected(outcome, withStatus: 500)
        assertRequests(fixture, are: ["DELETE"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testRequestWithoutThisSessionsTokenIsRejectedAndChangesNothing() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)
        let stale = makeClient(
            fixture.server,
            userId: fixture.server.userId,
            token: "fixture-stale-\(UUID().uuidString)",
            deviceId: fixture.deviceId
        )

        let outcome = await attempt(stale, itemId: targetItem, target: .favorite)

        assertRejected(outcome, withStatus: 401)
        XCTAssertEqual(fixture.server.requests.map(\.method), ["POST"])
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    // MARK: Repeating the same target state

    func testRepeatingFavoriteOnAlreadyFavoriteItemPostsAgainForThatItemOnly() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)

        let first = try await fixture.client.setFavorite(itemId: targetItem, to: .favorite)
        let second = try await fixture.client.setFavorite(itemId: targetItem, to: .favorite)

        XCTAssertEqual([first, second], [.favorite, .favorite])
        assertRequests(fixture, are: ["POST", "POST"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: true)
    }

    func testRepeatingNotFavoriteOnAlreadyClearedItemDeletesAgainForThatItemOnly() async throws {
        let fixture = try makeFixture(targetIsFavorite: false)

        let first = try await fixture.client.setFavorite(itemId: targetItem, to: .notFavorite)
        let second = try await fixture.client.setFavorite(itemId: targetItem, to: .notFavorite)

        XCTAssertEqual([first, second], [.notFavorite, .notFavorite])
        assertRequests(fixture, are: ["DELETE", "DELETE"], forItem: targetItem)
        assertFavorites(fixture.server, targetIsFavorite: false)
    }

    // MARK: Ids that would address something else

    func testIdsThatAreNotOnePathSegmentAreRefusedBeforeAnyRequest() async throws {
        let fixture = try makeFixture(targetIsFavorite: true)
        let dotSegmentUser = makeClient(
            fixture.server, userId: "..", token: fixture.server.token, deviceId: fixture.deviceId
        )
        var attempts: [(client: VeleClient, itemId: String)] = [(dotSegmentUser, targetItem)]
        for itemId in ["", ".", "..", "\(targetItem)/..", "../\(keptFavorite)"] {
            attempts.append((fixture.client, itemId))
        }

        for (client, itemId) in attempts {
            for target in [FavoriteState.favorite, .notFavorite] {
                let outcome = await attempt(client, itemId: itemId, target: target)
                guard case .failed(let error) = outcome, let veleError = error as? VeleError, case .badURL = veleError else {
                    XCTFail("expected VeleError.badURL for user \(client.session.userId) item \(itemId), got \(outcome)")
                    continue
                }
            }
        }

        XCTAssertEqual(fixture.server.requests, [], "nothing may be sent for an id that leaves the item path")
        assertFavorites(fixture.server, targetIsFavorite: true)
    }
}
