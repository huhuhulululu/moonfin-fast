import AppKit
import Darwin
import Foundation
import XCTest
@testable import Vele
@testable import VeleCore
import VelePlayer

final class ServerSwitchTests: XCTestCase {
    private static let png1x1 = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2d8AAAAASUVORK5CYII="
    )!

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "vele.tests.server-switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-server-switch-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeSession(url: URL, serverId: String, userId: String, token: String) -> VeleSession {
        VeleSession(
            serverURL: url.absoluteString,
            serverName: "Server-\(serverId)",
            serverId: serverId,
            userId: userId,
            userName: userId,
            token: token
        )
    }

    private func makeStubConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SwitchStubURLProtocol.self]
        return cfg
    }

    // MARK: - 1. ImageCache sends no cookies and stores none

    func testImageLoaderSendsNoCookiesAndStoresNoneAcrossTwoLoopbackServers() async throws {
        let sharedStorage = HTTPCookieStorage.shared
        let sharedBefore = Set((sharedStorage.cookies ?? []).map(\.name))
        let sentinelName = "vele_img_shared_sentinel"
        let sentinel = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "127.0.0.1",
            .path: "/",
            .name: sentinelName,
            .value: "should_not_send",
        ]))
        sharedStorage.setCookie(sentinel)
        defer {
            sharedStorage.deleteCookie(sentinel)
            for cookie in sharedStorage.cookies ?? [] where !sharedBefore.contains(cookie.name) {
                sharedStorage.deleteCookie(cookie)
            }
        }

        let serverA = try ImageCookieLoopbackServer { request in
            if request.path.contains("/Images/") {
                return .init(
                    status: 200,
                    contentType: "image/png",
                    setCookies: ["img_cookie_a=from_img_a; Path=/"],
                    body: Self.png1x1
                )
            }
            return .init(
                status: 200,
                contentType: "application/json",
                setCookies: ["srv_a=cookie_a; Path=/"],
                body: Data(#"{"Items":[]}"#.utf8)
            )
        }
        let serverB = try ImageCookieLoopbackServer { request in
            if request.path.contains("/Images/") {
                return .init(
                    status: 200,
                    contentType: "image/png",
                    setCookies: ["img_cookie_b=from_img_b; Path=/"],
                    body: Self.png1x1
                )
            }
            return .init(
                status: 200,
                contentType: "application/json",
                setCookies: ["srv_b=cookie_b; Path=/"],
                body: Data(#"{"Items":[]}"#.utf8)
            )
        }
        defer {
            serverA.stop()
            serverB.stop()
        }

        // Prime both clients so their in-memory sessions hold server cookies.
        let clientA = VeleClient(
            baseURL: serverA.baseURL,
            session: makeSession(url: serverA.baseURL, serverId: "a", userId: "ua", token: "tok-a"),
            deviceId: "dev-a"
        )
        let clientB = VeleClient(
            baseURL: serverB.baseURL,
            session: makeSession(url: serverB.baseURL, serverId: "b", userId: "ub", token: "tok-b"),
            deviceId: "dev-b"
        )
        _ = try await clientA.views()
        _ = try await clientB.views()

        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let imageCache = ImageCache(directory: dir, diagnostics: VeleDiagnostics(), configuration: nil)

        let imgA1 = try XCTUnwrap(clientA.imageURL(itemId: "m1", type: "Primary", tag: "t1"))
        let imgA2 = try XCTUnwrap(clientA.imageURL(itemId: "m2", type: "Primary", tag: "t2"))
        let imgB1 = try XCTUnwrap(clientB.imageURL(itemId: "m3", type: "Primary", tag: "t3"))

        let loadedA1 = await imageCache.image(for: imgA1, maxPixel: 64)
        let loadedA2 = await imageCache.image(for: imgA2, maxPixel: 64)
        let loadedB1 = await imageCache.image(for: imgB1, maxPixel: 64)
        XCTAssertNotNil(loadedA1)
        XCTAssertNotNil(loadedA2)
        XCTAssertNotNil(loadedB1)

        let imageReqsA = serverA.requests.filter { $0.path.contains("/Images/") }
        let imageReqsB = serverB.requests.filter { $0.path.contains("/Images/") }
        XCTAssertEqual(imageReqsA.count, 2)
        XCTAssertEqual(imageReqsB.count, 1)
        for req in imageReqsA + imageReqsB {
            XCTAssertNil(req.headers["cookie"], "Image request must carry no cookies, got \(req.headers["cookie"] ?? "")")
        }

        let sharedNames = Set((sharedStorage.cookies ?? []).map(\.name))
        for forbidden in ["srv_a", "srv_b", "img_cookie_a", "img_cookie_b"] {
            XCTAssertFalse(sharedNames.contains(forbidden), "Shared cookie storage must stay clean of \(forbidden)")
        }
    }

    // MARK: - 2. Late PlaybackInfo after account change or logout sets neither playback nor error

    @MainActor
    func testLatePlaybackInfoAfterAccountChangeSetsNeitherPlaybackNorError() async throws {
        defer { SwitchStubURLProtocol.reset() }

        let (defaults, suite) = makeIsolatedDefaults()
        let cacheDir = makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let urlA = URL(string: "https://server-a.invalid")!
        let urlB = URL(string: "https://server-b.invalid")!
        let sessionA = makeSession(url: urlA, serverId: "a", userId: "ua", token: "tok-a")
        let sessionB = makeSession(url: urlB, serverId: "b", userId: "ub", token: "tok-b")
        let cfg = makeStubConfiguration()

        let playbackGate = AsyncStubGate()
        SwitchStubURLProtocol.setHandler { req, respond in
            if req.url.host == "server-a.invalid", req.url.path.contains("/PlaybackInfo") {
                playbackGate.park(request: req, respond: respond)
                return
            }
            respond(200, Data(#"{"Items":[]}"#.utf8))
        }

        let state = AppState(
            defaults: defaults,
            cache: VeleCache(root: cacheDir),
            loginHandler: { url, _, _ in
                url.host == "server-b.invalid" ? sessionB : sessionA
            },
            clientFactory: { url, session in
                VeleClient(baseURL: url, session: session, deviceId: "dev", configuration: cfg)
            }
        )

        // Start on Account A.
        try await state.login(server: urlA.absoluteString, username: "ua", password: "pw")
        XCTAssertEqual(state.session, sessionA)

        // Scenario 1: Late PlaybackInfo succeeds after switching to Account B -> playback stays nil.
        let itemA = VeleItem(id: "item-a", name: "Movie A", type: "Movie", container: "mp4")
        let startTask = Task { await state.startPlayback(itemA) }
        await playbackGate.waitForArrival(count: 1)

        try await state.login(server: urlB.absoluteString, username: "ub", password: "pw")
        XCTAssertEqual(state.session, sessionB)

        playbackGate.releaseNext(
            status: 200,
            body: Data(#"{"MediaSources":[{"Id":"src-a","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8)
        )
        await startTask.value

        XCTAssertNil(state.playback, "Late PlaybackInfo after account switch must not set playback")
        XCTAssertNil(state.otherError, "Late PlaybackInfo after account switch must not set otherError")
        XCTAssertNil(state.errorText, "Late PlaybackInfo after account switch must not set errorText")

        // Scenario 2: Late PlaybackInfo that would fail URL construction -> sets neither playback nor error.
        try await state.login(server: urlA.absoluteString, username: "ua", password: "pw")
        let errorStartTask = Task { await state.startPlayback(itemA) }
        await playbackGate.waitForArrival(count: 2)

        try await state.login(server: urlB.absoluteString, username: "ub", password: "pw")
        playbackGate.releaseNext(
            status: 200,
            body: Data(#"{"MediaSources":[{"Id":"src-a","Container":"mkv","SupportsDirectPlay":false,"TranscodingUrl":"http://[::1"}]}"#.utf8)
        )
        await errorStartTask.value

        XCTAssertNil(state.playback)
        XCTAssertNil(state.otherError)
        XCTAssertNil(state.errorText)
    }

    @MainActor
    func testLatePlaybackInfoAfterLogoutSetsNeitherPlaybackNorError() async throws {
        defer { SwitchStubURLProtocol.reset() }

        let (defaults, suite) = makeIsolatedDefaults()
        let cacheDir = makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let urlA = URL(string: "https://server-a.invalid")!
        let sessionA = makeSession(url: urlA, serverId: "a", userId: "ua", token: "tok-a")
        let cfg = makeStubConfiguration()

        let playbackGate = AsyncStubGate()
        SwitchStubURLProtocol.setHandler { req, respond in
            if req.url.path.contains("/PlaybackInfo") {
                playbackGate.park(request: req, respond: respond)
                return
            }
            respond(200, Data(#"{"Items":[]}"#.utf8))
        }

        let state = AppState(
            defaults: defaults,
            cache: VeleCache(root: cacheDir),
            loginHandler: { _, _, _ in sessionA },
            clientFactory: { url, session in
                VeleClient(baseURL: url, session: session, deviceId: "dev", configuration: cfg)
            }
        )

        // Case 1: Late playable PlaybackInfo after logout.
        try await state.login(server: urlA.absoluteString, username: "ua", password: "pw")
        let itemA = VeleItem(id: "item-a", name: "Movie A", type: "Movie", container: "mp4")
        let task1 = Task { await state.startPlayback(itemA) }
        await playbackGate.waitForArrival(count: 1)

        state.logout()
        XCTAssertNil(state.session)

        playbackGate.releaseNext(
            status: 200,
            body: Data(#"{"MediaSources":[{"Id":"src-a","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8)
        )
        await task1.value
        XCTAssertNil(state.playback)
        XCTAssertNil(state.otherError)
        XCTAssertNil(state.errorText)

        // Case 2: Late malformed TranscodingUrl (would otherwise set "无法构造播放地址") after logout.
        try await state.login(server: urlA.absoluteString, username: "ua", password: "pw")
        let task2 = Task { await state.startPlayback(itemA) }
        await playbackGate.waitForArrival(count: 2)

        state.logout()
        playbackGate.releaseNext(
            status: 200,
            body: Data(#"{"MediaSources":[{"Id":"src-a","Container":"mkv","SupportsDirectPlay":false,"TranscodingUrl":"http://[::1"}]}"#.utf8)
        )
        await task2.value
        XCTAssertNil(state.playback)
        XCTAssertNil(state.otherError)
        XCTAssertNil(state.errorText)
    }

    // MARK: - 3. Overlapping logins: only the last one counts

    @MainActor
    func testOverlappingLoginsOnlyLastOneCounts() async throws {
        defer { SwitchStubURLProtocol.reset() }

        let (defaults, suite) = makeIsolatedDefaults()
        let cacheDir = makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let urlA = URL(string: "https://server-a.invalid")!
        let urlB = URL(string: "https://server-b.invalid")!
        let sessionA = makeSession(url: urlA, serverId: "a", userId: "ua", token: "tok-a")
        let sessionB = makeSession(url: urlB, serverId: "b", userId: "ub", token: "tok-b")
        let cfg = makeStubConfiguration()

        SwitchStubURLProtocol.setHandler { _, respond in
            respond(200, Data(#"{"Items":[]}"#.utf8))
        }

        let loginGate = LoginGate()
        let state = AppState(
            defaults: defaults,
            cache: VeleCache(root: cacheDir),
            loginHandler: { url, username, _ in
                try await loginGate.awaitDecision(for: url.host ?? username)
            },
            clientFactory: { url, session in
                VeleClient(baseURL: url, session: session, deviceId: "dev", configuration: cfg)
            }
        )

        // Ordering 1: First login starts, second login starts and completes first, first finishes late.
        let firstLogin = Task { try await state.login(server: urlA.absoluteString, username: "ua", password: "pw") }
        await loginGate.waitForArrival(key: "server-a.invalid")

        let secondLogin = Task { try await state.login(server: urlB.absoluteString, username: "ub", password: "pw") }
        await loginGate.waitForArrival(key: "server-b.invalid")

        loginGate.resume(key: "server-b.invalid", with: .success(sessionB))
        try await secondLogin.value
        XCTAssertEqual(state.session, sessionB)

        loginGate.resume(key: "server-a.invalid", with: .success(sessionA))
        try await firstLogin.value
        XCTAssertEqual(state.session, sessionB, "Late first login must not overwrite second login")
        XCTAssertEqual(state.client?.session, sessionB)
        let persisted = try XCTUnwrap(defaults.data(forKey: veleSessionKey))
        XCTAssertEqual(try JSONDecoder().decode(VeleSession.self, from: persisted), sessionB)

        // Ordering 2: First login starts, second login starts, first answers BEFORE second -> still ignored.
        state.logout()
        let earlyFirst = Task { try await state.login(server: urlA.absoluteString, username: "ua", password: "pw") }
        await loginGate.waitForArrival(key: "server-a.invalid")

        let pendingSecond = Task { try await state.login(server: urlB.absoluteString, username: "ub", password: "pw") }
        await loginGate.waitForArrival(key: "server-b.invalid")

        loginGate.resume(key: "server-a.invalid", with: .success(sessionA))
        try await earlyFirst.value
        XCTAssertNil(state.session, "Superseded first login finishing early must not activate")

        loginGate.resume(key: "server-b.invalid", with: .success(sessionB))
        try await pendingSecond.value
        XCTAssertEqual(state.session, sessionB)

        // Ordering 3: Second login fails; first login succeeding late must still be ignored.
        state.logout()
        let staleSuccess = Task { try await state.login(server: urlA.absoluteString, username: "ua", password: "pw") }
        await loginGate.waitForArrival(key: "server-a.invalid")

        let failingSecond = Task { try await state.login(server: urlB.absoluteString, username: "ub", password: "pw") }
        await loginGate.waitForArrival(key: "server-b.invalid")

        loginGate.resume(key: "server-b.invalid", with: .failure(VeleError.http(401, "bad password")))
        do {
            try await failingSecond.value
            XCTFail("Latest failing login should throw")
        } catch VeleError.http(401, _) {}

        loginGate.resume(key: "server-a.invalid", with: .success(sessionA))
        try await staleSuccess.value
        XCTAssertNil(state.session, "Superseded login must not activate after latest login failed")
    }

    // MARK: - 4. Playback reports always go to originating server/user, never to another account

    @MainActor
    func testPlaybackReportsGoToOriginatingServerOnlyAfterAccountChangeAndLogout() async throws {
        defer { SwitchStubURLProtocol.reset() }

        let (defaults, suite) = makeIsolatedDefaults()
        let cacheDir = makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let urlA = URL(string: "https://server-a.invalid")!
        let urlB = URL(string: "https://server-b.invalid")!
        let sessionA = makeSession(url: urlA, serverId: "a", userId: "ua", token: "tok-a")
        let sessionB = makeSession(url: urlB, serverId: "b", userId: "ub", token: "tok-b")
        let cfg = makeStubConfiguration()

        let recorded = SwitchLockedArray<SwitchStubURLProtocol.CapturedRequest>()
        SwitchStubURLProtocol.setHandler { req, respond in
            recorded.append(req)
            if req.url.path.contains("/PlaybackInfo") {
                respond(200, Data(#"{"MediaSources":[{"Id":"src-a","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8))
                return
            }
            if req.url.path.hasPrefix("/Sessions/Playing") {
                respond(204, Data())
                return
            }
            respond(200, Data(#"{"Items":[]}"#.utf8))
        }

        let state = AppState(
            defaults: defaults,
            cache: VeleCache(root: cacheDir),
            loginHandler: { url, _, _ in
                url.host == "server-b.invalid" ? sessionB : sessionA
            },
            clientFactory: { url, session in
                VeleClient(baseURL: url, session: session, deviceId: "dev", configuration: cfg)
            }
        )

        try await state.login(server: urlA.absoluteString, username: "ua", password: "pw")
        let itemA = VeleItem(id: "item-a", name: "Movie A", type: "Movie", container: "mp4")
        await state.startPlayback(itemA)
        let reqA = try XCTUnwrap(state.playback)

        // Switch directly to Server B while playback request from Server A is still reporting.
        try await state.login(server: urlB.absoluteString, username: "ub", password: "pw")
        XCTAssertEqual(state.session, sessionB)

        await state.reportStart(reqA, positionSeconds: 10)
        await state.reportProgress(reqA, positionSeconds: 25, isPaused: false)
        await state.reportStopped(reqA, positionSeconds: 40)

        let playingAfterSwitch = recorded.snapshot().filter { $0.url.path.hasPrefix("/Sessions/Playing") }
        XCTAssertEqual(
            playingAfterSwitch.map(\.url.path),
            ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"]
        )
        XCTAssertTrue(playingAfterSwitch.allSatisfy { $0.url.host == "server-a.invalid" })
        XCTAssertTrue(playingAfterSwitch.allSatisfy { ($0.authorization ?? "").contains("tok-a") })
        XCTAssertFalse(playingAfterSwitch.contains { $0.url.host == "server-b.invalid" })

        // After logout (and even after logging into Server B again), reports never go to Server B.
        state.logout()
        await state.reportStopped(reqA, positionSeconds: 45)
        try await state.login(server: urlB.absoluteString, username: "ub", password: "pw")
        await state.reportProgress(reqA, positionSeconds: 50, isPaused: true)

        let serverBReports = recorded.snapshot().filter {
            $0.url.host == "server-b.invalid" && $0.url.path.hasPrefix("/Sessions/Playing")
        }
        XCTAssertTrue(serverBReports.isEmpty, "Server B must never receive Server A's playback reports")
    }
}

// MARK: - Helpers

private final class SwitchLockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.withLock { items.append(item) }
    }

    func snapshot() -> [Element] {
        lock.withLock { items }
    }
}

private final class AsyncStubGate: @unchecked Sendable {
    typealias Responder = @Sendable (Int, Data) -> Void

    private let lock = NSLock()
    private var arrivalCount = 0
    private var pending: [Responder] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func park(request: SwitchStubURLProtocol.CapturedRequest, respond: @escaping Responder) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            arrivalCount += 1
            pending.append(respond)
            let matched = waiters.filter { arrivalCount >= $0.0 }.map(\.1)
            waiters.removeAll { arrivalCount >= $0.0 }
            return matched
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    func waitForArrival(count target: Int) async {
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = lock.withLock {
                if arrivalCount >= target { return true }
                waiters.append((target, continuation))
                return false
            }
            if alreadyReached {
                continuation.resume()
            }
        }
    }

    func releaseNext(status: Int, body: Data) {
        let responder: Responder? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            return pending.removeFirst()
        }
        DispatchQueue.global().async {
            responder?(status, body)
        }
    }
}

private final class LoginGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String: [CheckedContinuation<VeleSession, Error>]] = [:]
    private var arrivalWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func awaitDecision(for key: String) async throws -> VeleSession {
        try await withCheckedThrowingContinuation { continuation in
            let waitersToResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                pending[key, default: []].append(continuation)
                let w = arrivalWaiters.removeValue(forKey: key) ?? []
                return w
            }
            for waiter in waitersToResume {
                waiter.resume()
            }
        }
    }

    func waitForArrival(key: String) async {
        await withCheckedContinuation { continuation in
            let alreadyArrived: Bool = lock.withLock {
                if !(pending[key]?.isEmpty ?? true) { return true }
                arrivalWaiters[key, default: []].append(continuation)
                return false
            }
            if alreadyArrived {
                continuation.resume()
            }
        }
    }

    func resume(key: String, with result: Result<VeleSession, Error>) {
        let continuation: CheckedContinuation<VeleSession, Error>? = lock.withLock {
            guard var list = pending[key], !list.isEmpty else { return nil }
            let next = list.removeFirst()
            pending[key] = list
            return next
        }
        guard let continuation else {
            XCTFail("No pending login continuation for \(key)")
            return
        }
        continuation.resume(with: result)
    }
}

private final class SwitchStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let method: String
        let url: URL
        let authorization: String?
    }

    typealias Responder = @Sendable (Int, Data) -> Void
    typealias Handler = @Sendable (CapturedRequest, @escaping Responder) -> Void

    private static let lock = NSLock()
    private static var handler: Handler?

    private let stateLock = NSLock()
    private var stopped = false

    static func setHandler(_ newHandler: Handler?) {
        lock.withLock { handler = newHandler }
    }

    static func reset() {
        setHandler(nil)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let captured = CapturedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            authorization: request.value(forHTTPHeaderField: "Authorization")
        )
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        currentHandler(captured) { [weak self] status, body in
            guard let self else { return }
            let isStopped = self.stateLock.withLock { self.stopped }
            guard !isStopped else { return }
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: [:]
            ) else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                self.client?.urlProtocol(self, didLoad: body)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stateLock.withLock { stopped = true }
    }
}

private final class ImageCookieLoopbackServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
    }

    struct Reply: Sendable {
        let status: Int
        let contentType: String
        let setCookies: [String]
        let body: Data
    }

    let baseURL: URL
    private let queue = DispatchQueue(label: "vele.tests.image-cookie-loopback")
    private let listener: DispatchSourceRead
    private var received: [Request] = []
    private var stopped = false

    var requests: [Request] { queue.sync { received } }

    init(respond: @escaping @Sendable (Request) -> Reply) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.socketError() }

        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(len)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        addr.sin_port = 0

        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, len) == 0
                    && Darwin.listen(fd, 16) == 0
                    && Darwin.getsockname(fd, sa, &len) == 0
                    && Darwin.fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        guard ok, let url = URL(string: "http://127.0.0.1:\(port)") else {
            let err = Self.socketError()
            Darwin.close(fd)
            throw err
        }
        self.baseURL = url
        self.listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.listener.setCancelHandler { Darwin.close(fd) }
        self.listener.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            while true {
                let cfd = Darwin.accept(fd, nil, nil)
                if cfd < 0 { break }
                defer { Darwin.close(cfd) }
                guard let req = try? Self.readRequest(cfd) else { continue }
                self.received.append(req)
                let reply = respond(req)
                try? Self.sendReply(reply, to: cfd)
            }
        }
        self.listener.resume()
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            listener.cancel()
        }
    }

    deinit { stop() }

    private static func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func readRequest(_ cfd: Int32) throws -> Request {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        let len = socklen_t(MemoryLayout<timeval>.size)
        guard Darwin.fcntl(cfd, F_SETFL, 0) == 0,
              Darwin.setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &timeout, len) == 0,
              Darwin.setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &timeout, len) == 0 else {
            throw socketError()
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let n = Darwin.recv(cfd, &buffer, buffer.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw URLError(.cannotParseResponse) }
            data.append(contentsOf: buffer.prefix(n))
        }
        let headerRange = data.range(of: separator)!
        let headerText = String(decoding: data[..<headerRange.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { throw URLError(.cannotParseResponse) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return Request(method: String(parts[0]), path: path, headers: headers)
    }

    private static func sendReply(_ reply: Reply, to cfd: Int32) throws {
        var enabled: Int32 = 1
        _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var head = "HTTP/1.1 \(reply.status) Test\r\nContent-Type: \(reply.contentType)\r\n"
        for cookie in reply.setCookies { head += "Set-Cookie: \(cookie)\r\n" }
        head += "Content-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
        let wire = Data(head.utf8) + reply.body
        try wire.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.send(cfd, start.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw socketError() }
                offset += n
            }
        }
    }
}
