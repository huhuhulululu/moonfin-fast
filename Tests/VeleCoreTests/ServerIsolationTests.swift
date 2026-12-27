import Dispatch
import Foundation
import XCTest
@testable import VeleCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class ServerIsolationTests: XCTestCase {
    private static let sharedSentinelName = "vele_shared_sentinel_test"
    private static let sharedSentinelValue = "shared_val_99"

    private func makeSession(baseURL: URL, userId: String = "user-a", token: String = "tok-a") -> VeleSession {
        VeleSession(
            serverURL: baseURL.absoluteString,
            serverName: "SyntheticServer",
            serverId: "srv-1",
            userId: userId,
            userName: userId,
            token: token
        )
    }

    private func makeStubConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [IsolationStubURLProtocol.self]
        return cfg
    }

    private func cookieHeaderNamesAndValues(_ header: String?) -> [String: String] {
        guard let header, !header.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in header.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                result[String(parts[0])] = String(parts[1])
            }
        }
        return result
    }

    // MARK: - 1. Per-client, login, and publicInfo cookie isolation on loopback

    func testLoopbackCookieIsolationAcrossTwoPortsAndConfirmedWrites() async throws {
        let sharedStorage = HTTPCookieStorage.shared
        let sharedBefore = Set((sharedStorage.cookies ?? []).map(\.name))

        let serverA = try CookieLoopbackServer { request in
            switch request.path {
            case "/Users/AuthenticateByName":
                return .json(
                    200,
                    #"{"AccessToken":"tok-a","ServerId":"srv-a","User":{"Id":"ua","Name":"UserA"}}"#,
                    setCookies: ["login_a=from_login_a; Path=/"]
                )
            case "/System/Info/Public":
                return .json(
                    200,
                    #"{"ServerName":"ServerA"}"#,
                    setCookies: ["pub_a=from_pub_a; Path=/"]
                )
            case "/Users/ua/Views":
                return .json(
                    200,
                    #"{"Items":[]}"#,
                    setCookies: ["sid=alpha; Path=/"]
                )
            case "/Shows/NextUp":
                return .json(200, #"{"Items":[]}"#)
            case "/Users/ua/FavoriteItems/item-1":
                return .json(200, #"{"IsFavorite":true}"#)
            case "/Users/ua/PlayedItems/item-1":
                return .json(200, #"{"Played":true}"#)
            default:
                return .json(404, #"{}"#)
            }
        }
        let serverB = try CookieLoopbackServer { request in
            switch request.path {
            case "/Users/AuthenticateByName":
                return .json(
                    200,
                    #"{"AccessToken":"tok-b","ServerId":"srv-b","User":{"Id":"ub","Name":"UserB"}}"#,
                    setCookies: ["login_b=from_login_b; Path=/"]
                )
            case "/System/Info/Public":
                return .json(
                    200,
                    #"{"ServerName":"ServerB"}"#,
                    setCookies: ["pub_b=from_pub_b; Path=/"]
                )
            case "/Users/ub/Views":
                return .json(
                    200,
                    #"{"Items":[]}"#,
                    setCookies: ["sid=beta; Path=/"]
                )
            case "/Shows/NextUp":
                return .json(200, #"{"Items":[]}"#)
            case "/Users/ub/FavoriteItems/item-1":
                return .json(200, #"{"IsFavorite":true}"#)
            case "/Users/ub/PlayedItems/item-1":
                return .json(200, #"{"Played":true}"#)
            default:
                return .json(404, #"{}"#)
            }
        }
        defer {
            serverA.stop()
            serverB.stop()
            for cookie in sharedStorage.cookies ?? [] where !sharedBefore.contains(cookie.name) {
                sharedStorage.deleteCookie(cookie)
            }
        }

        // Seed shared cookie storage with a sentinel cookie for 127.0.0.1 to prove nothing reads from it.
        let sentinelCookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "127.0.0.1",
            .path: "/",
            .name: Self.sharedSentinelName,
            .value: Self.sharedSentinelValue,
        ]))
        sharedStorage.setCookie(sentinelCookie)
        defer { sharedStorage.deleteCookie(sentinelCookie) }

        let sessionA = try await VeleClient.login(
            baseURL: serverA.baseURL,
            username: "ua",
            password: "pw-a",
            deviceId: "dev-a"
        )
        let sessionB = try await VeleClient.login(
            baseURL: serverB.baseURL,
            username: "ub",
            password: "pw-b",
            deviceId: "dev-b"
        )

        // Verify publicInfo inside login did not receive login's cookie or shared sentinel.
        let pubReqA = try XCTUnwrap(serverA.requests.first { $0.path == "/System/Info/Public" })
        XCTAssertNil(pubReqA.headers["cookie"], "publicInfo must not carry login or shared cookies")
        let pubReqB = try XCTUnwrap(serverB.requests.first { $0.path == "/System/Info/Public" })
        XCTAssertNil(pubReqB.headers["cookie"], "publicInfo must not carry login or shared cookies")

        // Create two independent clients on 127.0.0.1 with different ports.
        let clientA = VeleClient(baseURL: serverA.baseURL, session: sessionA, deviceId: "dev-a")
        let clientB = VeleClient(baseURL: serverB.baseURL, session: sessionB, deviceId: "dev-b")

        // First ordinary request sets each server's own cookie and must see no prior cookies.
        _ = try await clientA.views()
        _ = try await clientB.views()

        let viewsReqA = try XCTUnwrap(serverA.requests.first { $0.path == "/Users/ua/Views" })
        XCTAssertNil(viewsReqA.headers["cookie"], "clientA first request must not see login, publicInfo, or shared cookies")
        let viewsReqB = try XCTUnwrap(serverB.requests.first { $0.path == "/Users/ub/Views" })
        XCTAssertNil(viewsReqB.headers["cookie"], "clientB first request must not see clientA, login, publicInfo, or shared cookies")

        // Subsequent ordinary requests and confirmed writes carry ONLY each client's own cookie.
        _ = try await clientA.nextUp(limit: 5)
        _ = try await clientB.nextUp(limit: 5)
        _ = try await clientA.setFavorite(itemId: "item-1", to: .favorite)
        _ = try await clientB.setFavorite(itemId: "item-1", to: .favorite)
        _ = try await clientA.setPlayed(itemId: "item-1", played: true)
        _ = try await clientB.setPlayed(itemId: "item-1", played: true)

        for path in ["/Shows/NextUp", "/Users/ua/FavoriteItems/item-1", "/Users/ua/PlayedItems/item-1"] {
            let req = try XCTUnwrap(serverA.requests.last { $0.path == path }, "missing serverA \(path)")
            let cookies = cookieHeaderNamesAndValues(req.headers["cookie"])
            XCTAssertEqual(cookies, ["sid": "alpha"], "serverA \(path) should carry only clientA cookie")
        }
        for path in ["/Shows/NextUp", "/Users/ub/FavoriteItems/item-1", "/Users/ub/PlayedItems/item-1"] {
            let req = try XCTUnwrap(serverB.requests.last { $0.path == path }, "missing serverB \(path)")
            let cookies = cookieHeaderNamesAndValues(req.headers["cookie"])
            XCTAssertEqual(cookies, ["sid": "beta"], "serverB \(path) should carry only clientB cookie")
        }

        // Shared cookie storage stays completely free of all server/login/publicInfo cookies.
        let sharedNames = Set((sharedStorage.cookies ?? []).map(\.name))
        for forbidden in ["sid", "login_a", "login_b", "pub_a", "pub_b"] {
            XCTAssertFalse(sharedNames.contains(forbidden), "HTTPCookieStorage.shared leaked \(forbidden)")
        }
    }

    // MARK: - 2. Real loopback delegate blocks write redirects while GET & publicInfo still follow

    func testLoopbackRedirectsBlockedForAllWritesAndFollowedForGETAndPublicInfo() async throws {
        let server = try CookieLoopbackServer { request in
            if request.path == "/redirected" {
                return .json(200, #"{"ServerName":"Followed","Items":[]}"#)
            }
            return .redirect(307, location: "/redirected", body: "blocked")
        }
        defer { server.stop() }

        let session = makeSession(baseURL: server.baseURL, userId: "u1", token: "tok-secret")
        let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "dev-1")

        do {
            _ = try await VeleClient.login(baseURL: server.baseURL, username: "u1", password: "pw-secret", deviceId: "dev-1")
            XCTFail("login must not follow redirect on non-80 port")
        } catch VeleError.http(307, _) {}

        do {
            _ = try await client.playbackInfo(itemId: "m1")
            XCTFail("playbackInfo must not follow redirect on non-80 port")
        } catch VeleError.http(307, _) {}

        await client.reportStart(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 10)
        await client.reportProgress(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 20, isPaused: false)
        await client.reportStopped(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 30)

        XCTAssertFalse(
            server.requests.contains { $0.path == "/redirected" },
            "No write redirect should ever reach /redirected"
        )

        // GET and publicInfo continue following redirects as before.
        let info = try await VeleClient.publicInfo(baseURL: server.baseURL, deviceId: "dev-1")
        XCTAssertEqual(info["ServerName"] as? String, "Followed")

        let read = try await client.request("GET", "/read") as? [String: Any]
        XCTAssertEqual(read?["ServerName"] as? String, "Followed")
        XCTAssertEqual(server.requests.filter { $0.path == "/redirected" }.count, 2)
    }

    // MARK: - 3. Allowed write redirect exception (http:80 -> https:443 on 307/308)

    func testAllowedHTTPSUpgradeExceptionAcrossAllWriteOperations() async throws {
        defer { IsolationStubURLProtocol.reset() }

        let baseURLs = [
            URL(string: "http://example.invalid")!,
            URL(string: "http://example.invalid:80")!,
        ]
        let httpsPorts: [String] = ["", ":443"]
        let statuses = [307, 308]

        for baseURL in baseURLs {
            for httpsPort in httpsPorts {
                for status in statuses {
                    try await verifyAllowedUpgradeForFavorites(baseURL: baseURL, httpsPort: httpsPort, status: status)
                    try await verifyAllowedUpgradeForPlayed(baseURL: baseURL, httpsPort: httpsPort, status: status)
                    try await verifyAllowedUpgradeForLogin(baseURL: baseURL, httpsPort: httpsPort, status: status)
                    try await verifyAllowedUpgradeForPlaybackInfo(baseURL: baseURL, httpsPort: httpsPort, status: status)
                    try await verifyAllowedUpgradeForReports(baseURL: baseURL, httpsPort: httpsPort, status: status)
                }
            }
        }
    }

    private func verifyAllowedUpgradeForFavorites(baseURL: URL, httpsPort: String, status: Int) async throws {
        for targetState in [FavoriteState.favorite, FavoriteState.notFavorite] {
            let expectedMethod = targetState == .favorite ? "POST" : "DELETE"
            let expectedBool = targetState == .favorite
            let diag = VeleDiagnostics()
            let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

            IsolationStubURLProtocol.setHandler { req in
                recorded.append(req)
                if req.url.scheme == "http" {
                    let location = "https://example.invalid\(httpsPort)\(req.url.path)"
                    return .init(status: status, headers: ["Location": location], body: Data())
                }
                return .init(status: 200, headers: [:], body: Data(#"{"IsFavorite":\#(expectedBool)}"#.utf8))
            }

            let session = makeSession(baseURL: baseURL, userId: "u1", token: "tok-fav")
            let client = VeleClient(
                baseURL: baseURL,
                session: session,
                deviceId: "dev-fav",
                diagnostics: diag,
                configuration: makeStubConfiguration()
            )
            let confirmed = try await client.setFavorite(itemId: "item-1", to: targetState)
            XCTAssertEqual(confirmed, targetState)

            let requests = recorded.snapshot()
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests[0].url.scheme, "http")
            XCTAssertEqual(requests[1].url.scheme, "https")
            XCTAssertEqual(requests[0].method, expectedMethod)
            XCTAssertEqual(requests[1].method, expectedMethod)
            XCTAssertEqual(requests[0].authorization, requests[1].authorization)
            XCTAssertTrue(requests[1].authorization?.contains("tok-fav") == true)
            XCTAssertEqual(requests[0].body, requests[1].body)

            let records = diag.snapshot().endpoints
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0].status, 200)
        }
    }

    private func verifyAllowedUpgradeForPlayed(baseURL: URL, httpsPort: String, status: Int) async throws {
        for played in [true, false] {
            let expectedMethod = played ? "POST" : "DELETE"
            let diag = VeleDiagnostics()
            let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

            IsolationStubURLProtocol.setHandler { req in
                recorded.append(req)
                if req.url.scheme == "http" {
                    let location = "https://example.invalid\(httpsPort)\(req.url.path)"
                    return .init(status: status, headers: ["Location": location], body: Data())
                }
                return .init(status: 200, headers: [:], body: Data(#"{"Played":\#(played)}"#.utf8))
            }

            let session = makeSession(baseURL: baseURL, userId: "u1", token: "tok-played")
            let client = VeleClient(
                baseURL: baseURL,
                session: session,
                deviceId: "dev-played",
                diagnostics: diag,
                configuration: makeStubConfiguration()
            )
            let confirmed = try await client.setPlayed(itemId: "item-1", played: played)
            XCTAssertEqual(confirmed, played)

            let requests = recorded.snapshot()
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests[0].method, expectedMethod)
            XCTAssertEqual(requests[1].method, expectedMethod)
            XCTAssertEqual(requests[0].authorization, requests[1].authorization)
            XCTAssertTrue(requests[1].authorization?.contains("tok-played") == true)
            XCTAssertEqual(requests[0].body, requests[1].body)

            let records = diag.snapshot().endpoints
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0].status, 200)
        }
    }

    private func verifyAllowedUpgradeForLogin(baseURL: URL, httpsPort: String, status: Int) async throws {
        let diag = VeleDiagnostics()
        let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

        IsolationStubURLProtocol.setHandler { req in
            recorded.append(req)
            if req.url.path == "/System/Info/Public" {
                return .init(status: 200, headers: [:], body: Data(#"{"ServerName":"UpgradedServer"}"#.utf8))
            }
            if req.url.scheme == "http" {
                let location = "https://example.invalid\(httpsPort)\(req.url.path)"
                return .init(status: status, headers: ["Location": location], body: Data())
            }
            return .init(
                status: 200,
                headers: [:],
                body: Data(#"{"AccessToken":"tok-from-https","ServerId":"srv-https","User":{"Id":"u-https","Name":"UserH"}}"#.utf8)
            )
        }

        let session = try await VeleClient.login(
            baseURL: baseURL,
            username: "u-https",
            password: "pw-login-secret",
            deviceId: "dev-login",
            diagnostics: diag,
            configuration: makeStubConfiguration()
        )
        XCTAssertEqual(session.token, "tok-from-https")
        XCTAssertEqual(session.userId, "u-https")
        XCTAssertEqual(session.serverName, "UpgradedServer")

        let loginRequests = recorded.snapshot().filter { $0.url.path == "/Users/AuthenticateByName" }
        XCTAssertEqual(loginRequests.count, 2)
        XCTAssertEqual(loginRequests[0].url.scheme, "http")
        XCTAssertEqual(loginRequests[1].url.scheme, "https")
        XCTAssertEqual(loginRequests[0].method, "POST")
        XCTAssertEqual(loginRequests[1].method, "POST")
        XCTAssertEqual(loginRequests[0].authorization, loginRequests[1].authorization)
        XCTAssertEqual(loginRequests[0].body, loginRequests[1].body)
        XCTAssertTrue(String(decoding: loginRequests[1].body ?? Data(), as: UTF8.self).contains("pw-login-secret"))

        let loginRecords = diag.snapshot().endpoints.filter { $0.name == "login" }
        XCTAssertEqual(loginRecords.count, 1)
        XCTAssertEqual(loginRecords[0].status, 200)
    }

    private func verifyAllowedUpgradeForPlaybackInfo(baseURL: URL, httpsPort: String, status: Int) async throws {
        let diag = VeleDiagnostics()
        let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

        IsolationStubURLProtocol.setHandler { req in
            recorded.append(req)
            if req.url.scheme == "http" {
                let querySuffix = req.url.query.map { "?\($0)" } ?? ""
                let location = "https://example.invalid\(httpsPort)\(req.url.path)\(querySuffix)"
                return .init(status: status, headers: ["Location": location], body: Data())
            }
            return .init(
                status: 200,
                headers: [:],
                body: Data(#"{"MediaSources":[{"Id":"src-https","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8)
            )
        }

        let session = makeSession(baseURL: baseURL, userId: "u1", token: "tok-pb")
        let client = VeleClient(
            baseURL: baseURL,
            session: session,
            deviceId: "dev-pb",
            diagnostics: diag,
            configuration: makeStubConfiguration()
        )
        let info = try await client.playbackInfo(itemId: "m1")
        let sources = try XCTUnwrap(info["MediaSources"] as? [[String: Any]])
        XCTAssertEqual(sources.first?["Id"] as? String, "src-https")

        let requests = recorded.snapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].method, "POST")
        XCTAssertEqual(requests[1].method, "POST")
        XCTAssertEqual(requests[0].url.query, requests[1].url.query)
        XCTAssertEqual(requests[0].authorization, requests[1].authorization)
        XCTAssertTrue(requests[1].authorization?.contains("tok-pb") == true)
        XCTAssertNotNil(requests[1].body)
        XCTAssertEqual(requests[0].body, requests[1].body)

        let records = diag.snapshot().endpoints
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].name, "playback_info")
        XCTAssertEqual(records[0].status, 200)
    }

    private func verifyAllowedUpgradeForReports(baseURL: URL, httpsPort: String, status: Int) async throws {
        let reportSpecs: [(String, String, (VeleClient) async -> Void)] = [
            ("playing_start", "/Sessions/Playing", { client in
                await client.reportStart(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 100)
            }),
            ("playing_progress", "/Sessions/Playing/Progress", { client in
                await client.reportProgress(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 200, isPaused: true)
            }),
            ("playing_stopped", "/Sessions/Playing/Stopped", { client in
                await client.reportStopped(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 300)
            }),
        ]

        for (endpointName, expectedPath, action) in reportSpecs {
            let diag = VeleDiagnostics()
            let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

            IsolationStubURLProtocol.setHandler { req in
                recorded.append(req)
                if req.url.scheme == "http" {
                    let location = "https://example.invalid\(httpsPort)\(req.url.path)"
                    return .init(status: status, headers: ["Location": location], body: Data())
                }
                return .init(status: 204, headers: [:], body: Data())
            }

            let session = makeSession(baseURL: baseURL, userId: "u1", token: "tok-rep")
            let client = VeleClient(
                baseURL: baseURL,
                session: session,
                deviceId: "dev-rep",
                diagnostics: diag,
                configuration: makeStubConfiguration()
            )
            await action(client)

            let requests = recorded.snapshot()
            XCTAssertEqual(requests.count, 2, endpointName)
            XCTAssertEqual(requests[0].url.path, expectedPath, endpointName)
            XCTAssertEqual(requests[1].url.path, expectedPath, endpointName)
            XCTAssertEqual(requests[0].method, "POST", endpointName)
            XCTAssertEqual(requests[1].method, "POST", endpointName)
            XCTAssertEqual(requests[0].authorization, requests[1].authorization, endpointName)
            XCTAssertTrue(requests[1].authorization?.contains("tok-rep") == true, endpointName)
            XCTAssertNotNil(requests[1].body, endpointName)
            XCTAssertEqual(requests[0].body, requests[1].body, endpointName)

            let records = diag.snapshot().endpoints
            XCTAssertEqual(records.count, 1, endpointName)
            XCTAssertEqual(records[0].name, endpointName)
            XCTAssertEqual(records[0].status, 204)
        }
    }

    // MARK: - 4. Refused write redirects, credential protection, and Chinese HTTPS guidance

    func testRefusedRedirectsSendExactlyOneRequestAndShowHTTPSTextOnlyWhenPoint4SaysSo() async throws {
        defer { IsolationStubURLProtocol.reset() }

        struct Case {
            let name: String
            let baseURL: String
            let status: Int
            let location: String
            let expectHTTPSText: Bool
        }

        let cases: [Case] = [
            Case(
                name: "another host",
                baseURL: "http://first.invalid",
                status: 307,
                location: "https://second.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: false
            ),
            Case(
                name: "port 8096 to 8920 (307)",
                baseURL: "http://example.invalid:8096",
                status: 307,
                location: "https://example.invalid:8920/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "port 8096 to 8920 (308)",
                baseURL: "http://example.invalid:8096",
                status: 308,
                location: "https://example.invalid:8920/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "https to http",
                baseURL: "https://example.invalid",
                status: 307,
                location: "http://example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: false
            ),
            Case(
                name: "another path (https)",
                baseURL: "http://example.invalid",
                status: 307,
                location: "https://example.invalid/other/path?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "another path (http)",
                baseURL: "http://example.invalid",
                status: 307,
                location: "http://example.invalid/other/path?UserId=u1",
                expectHTTPSText: false
            ),
            Case(
                name: "another query (https)",
                baseURL: "http://example.invalid",
                status: 307,
                location: "https://example.invalid/Items/m1/PlaybackInfo?UserId=other",
                expectHTTPSText: true
            ),
            Case(
                name: "another query (http)",
                baseURL: "http://example.invalid",
                status: 307,
                location: "http://example.invalid/Items/m1/PlaybackInfo?UserId=other",
                expectHTTPSText: false
            ),
            Case(
                name: "location with user name",
                baseURL: "http://example.invalid",
                status: 307,
                location: "https://user@example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "location with user name and password",
                baseURL: "http://example.invalid",
                status: 308,
                location: "https://user:pass@example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "301 to https same host",
                baseURL: "http://example.invalid",
                status: 301,
                location: "https://example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "302 to https same host",
                baseURL: "http://example.invalid",
                status: 302,
                location: "https://example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
            Case(
                name: "303 to https same host",
                baseURL: "http://example.invalid",
                status: 303,
                location: "https://example.invalid/Items/m1/PlaybackInfo?UserId=u1",
                expectHTTPSText: true
            ),
        ]

        for testCase in cases {
            let diag = VeleDiagnostics()
            let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()
            let baseURL = try XCTUnwrap(URL(string: testCase.baseURL))

            IsolationStubURLProtocol.setHandler { req in
                recorded.append(req)
                return .init(status: testCase.status, headers: ["Location": testCase.location], body: Data("raw-body".utf8))
            }

            let session = makeSession(baseURL: baseURL, userId: "u1", token: "tok-refused-secret")
            let client = VeleClient(
                baseURL: baseURL,
                session: session,
                deviceId: "dev-refused",
                diagnostics: diag,
                configuration: makeStubConfiguration()
            )

            do {
                _ = try await client.playbackInfo(itemId: "m1")
                XCTFail("Expected refused redirect for \(testCase.name)")
            } catch VeleError.http(let code, let message) {
                XCTAssertEqual(code, testCase.status, testCase.name)
                if testCase.expectHTTPSText {
                    XCTAssertEqual(message, veleHTTPSRequiredMessage, testCase.name)
                    XCTAssertTrue(message.contains("HTTPS"), testCase.name)
                    XCTAssertTrue(message.contains("https://"), testCase.name)
                } else {
                    XCTAssertEqual(message, "raw-body", testCase.name)
                    XCTAssertFalse(message.contains("https://"), testCase.name)
                }
            }

            let requests = recorded.snapshot()
            XCTAssertEqual(requests.count, 1, testCase.name)

            let records = diag.snapshot().endpoints
            XCTAssertEqual(records.count, 1, testCase.name)
            XCTAssertEqual(records[0].name, "playback_info", testCase.name)
            XCTAssertEqual(records[0].status, testCase.status, testCase.name)
        }
    }

    func testAnotherHostRedirectNeverSendsPasswordOrTokenToTarget() async throws {
        defer { IsolationStubURLProtocol.reset() }

        let secretPassword = "pw-never-leak-other-host"
        let secretToken = "tok-never-leak-other-host"
        let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

        IsolationStubURLProtocol.setHandler { req in
            recorded.append(req)
            return .init(
                status: 307,
                headers: ["Location": "https://other.invalid\(req.url.path)"],
                body: Data("moved".utf8)
            )
        }

        let baseURL = URL(string: "http://first.invalid")!
        do {
            _ = try await VeleClient.login(
                baseURL: baseURL,
                username: "u1",
                password: secretPassword,
                deviceId: "dev-1",
                configuration: makeStubConfiguration()
            )
            XCTFail("login redirect to another host must fail")
        } catch VeleError.http(307, let message) {
            XCTAssertFalse(message.contains("https://"))
        }

        let client = VeleClient(
            baseURL: baseURL,
            session: makeSession(baseURL: baseURL, userId: "u1", token: secretToken),
            deviceId: "dev-1",
            configuration: makeStubConfiguration()
        )
        do {
            _ = try await client.setFavorite(itemId: "item-1", to: .favorite)
            XCTFail("confirmedWrite redirect to another host must fail")
        } catch VeleError.http(307, let message) {
            XCTAssertFalse(message.contains("https://"))
        }

        let requests = recorded.snapshot()
        XCTAssertEqual(requests.count, 2)
        let otherHostRequests = requests.filter { $0.url.host == "other.invalid" }
        XCTAssertTrue(otherHostRequests.isEmpty, "Target host must receive zero requests")
        for req in otherHostRequests {
            XCTAssertFalse((req.authorization ?? "").contains(secretToken))
            XCTAssertFalse(String(decoding: req.body ?? Data(), as: UTF8.self).contains(secretPassword))
        }
    }

    func testSecondRedirectAfterAllowedUpgradeIsRefusedAndRecordsSingleDiagnostic() async throws {
        defer { IsolationStubURLProtocol.reset() }

        let diag = VeleDiagnostics()
        let recorded = LockedArray<IsolationStubURLProtocol.CapturedRequest>()

        IsolationStubURLProtocol.setHandler { req in
            recorded.append(req)
            if req.url.scheme == "http" {
                return .init(
                    status: 307,
                    headers: ["Location": "https://example.invalid\(req.url.path)"],
                    body: Data()
                )
            }
            return .init(
                status: 308,
                headers: ["Location": "https://example.invalid/second-hop"],
                body: Data("second-redirect".utf8)
            )
        }

        let baseURL = URL(string: "http://example.invalid")!
        let client = VeleClient(
            baseURL: baseURL,
            session: makeSession(baseURL: baseURL, userId: "u1", token: "tok-hop"),
            deviceId: "dev-hop",
            diagnostics: diag,
            configuration: makeStubConfiguration()
        )

        do {
            _ = try await client.setFavorite(itemId: "item-1", to: .favorite)
            XCTFail("Second redirect after allowed upgrade must be refused")
        } catch VeleError.http(let code, let message) {
            XCTAssertEqual(code, 308)
            XCTAssertEqual(message, "second-redirect")
            XCTAssertFalse(message.contains("https://"))
        }

        let requests = recorded.snapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url.scheme, "http")
        XCTAssertEqual(requests[1].url.scheme, "https")
        XCTAssertFalse(requests.contains { $0.url.path == "/second-hop" })

        let records = diag.snapshot().endpoints
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].status, 308)
    }
}

// MARK: - Helpers

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.withLock { items.append(item) }
    }

    func snapshot() -> [Element] {
        lock.withLock { items }
    }
}

private final class IsolationStubURLProtocol: URLProtocol {
    struct CapturedRequest: Sendable {
        let method: String
        let url: URL
        let authorization: String?
        let body: Data?
    }

    struct StubResponse: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    typealias Handler = @Sendable (CapturedRequest) -> StubResponse

    private static let lock = NSLock()
    private static var handler: Handler?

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
        let body = Self.extractBody(from: request)
        let captured = CapturedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: body
        )
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let stub = currentHandler(captured)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: stub.status,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class CookieLoopbackServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let target: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    struct Reply: Sendable {
        let status: Int
        let location: String?
        let setCookies: [String]
        let body: Data

        static func json(_ status: Int, _ text: String, setCookies: [String] = []) -> Reply {
            Reply(status: status, location: nil, setCookies: setCookies, body: Data(text.utf8))
        }

        static func redirect(_ status: Int, location: String, body: String = "") -> Reply {
            Reply(status: status, location: location, setCookies: [], body: Data(body.utf8))
        }
    }

    let baseURL: URL
    private let queue = DispatchQueue(label: "vele.tests.cookie-loopback")
    private let listener: DispatchSourceRead
    private var received: [Request] = []
    private var stopped = false

    var requests: [Request] { queue.sync { received } }

    init(respond: @escaping @Sendable (Request) -> Reply) throws {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw Self.socketError() }

        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        #if canImport(Darwin)
        addr.sin_len = UInt8(len)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        addr.sin_port = 0

        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0
                    && listen(fd, 16) == 0
                    && getsockname(fd, sa, &len) == 0
                    && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        guard ok, let url = URL(string: "http://127.0.0.1:\(port)") else {
            let err = Self.socketError()
            close(fd)
            throw err
        }
        self.baseURL = url
        self.listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.listener.setCancelHandler { close(fd) }
        self.listener.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            while true {
                let cfd = accept(fd, nil, nil)
                if cfd < 0 { break }
                defer { close(cfd) }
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
        guard fcntl(cfd, F_SETFL, 0) == 0,
              setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &timeout, len) == 0,
              setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &timeout, len) == 0 else {
            throw socketError()
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let n = recv(cfd, &buffer, buffer.count, 0)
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
        var contentLength = 0
        for line in lines.dropFirst() where !line.isEmpty {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            headers[key] = value
            if key == "content-length", let parsed = Int(value), parsed > 0 {
                contentLength = parsed
            }
        }
        let bodyStart = headerRange.upperBound
        let needed = bodyStart + contentLength
        while data.count < needed {
            let n = recv(cfd, &buffer, buffer.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        let body = data.count >= needed ? Data(data[bodyStart..<needed]) : Data(data[bodyStart...])
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return Request(method: String(parts[0]), target: target, path: path, headers: headers, body: body)
    }

    private static func sendReply(_ reply: Reply, to cfd: Int32) throws {
        #if canImport(Darwin)
        var enabled: Int32 = 1
        _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var head = "HTTP/1.1 \(reply.status) Test\r\nContent-Type: application/json\r\n"
        if let location = reply.location { head += "Location: \(location)\r\n" }
        for cookie in reply.setCookies { head += "Set-Cookie: \(cookie)\r\n" }
        head += "Content-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
        let wire = Data(head.utf8) + reply.body
        try wire.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let n = send(cfd, start.advanced(by: offset), bytes.count - offset, flags)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw socketError() }
                offset += n
            }
        }
    }
}
