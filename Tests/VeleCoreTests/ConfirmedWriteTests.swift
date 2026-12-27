import Dispatch
import Foundation
import VeleCore
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class ConfirmedWriteTests: XCTestCase {
    private enum Action: String, CaseIterable {
        case favorite = "IsFavorite"
        case played = "Played"

        var path: String {
            switch self {
            case .favorite: return "/Users/a/FavoriteItems/i"
            case .played: return "/Users/a/PlayedItems/i"
            }
        }

        func perform(on client: VeleClient, set: Bool) async throws {
            switch self {
            case .favorite:
                let target: FavoriteState = set ? .favorite : .notFavorite
                let confirmed = try await client.setFavorite(itemId: "i", to: target)
                XCTAssertEqual(confirmed, target)
            case .played:
                let confirmed = try await client.setPlayed(itemId: "i", played: set)
                XCTAssertEqual(confirmed, set)
            }
        }
    }

    private func client(at url: URL, user: String = "a") -> VeleClient {
        let session = VeleSession(
            serverURL: url.absoluteString, serverName: "", serverId: "",
            userId: user, userName: "", token: "fixture-\(user)"
        )
        return VeleClient(baseURL: url, session: session, deviceId: "fixture-device")
    }

    func testRedirectNeverReachesSuccessfulDestination() async throws {
        for status in [301, 302, 303, 307, 308] {
            try await checkRedirect(status: status, location: "/destination")
        }
    }

    func testRedirectWithoutLocationStillThrowsHTTP() async throws {
        for status in [307, 399] {
            try await checkRedirect(status: status, location: nil)
        }
    }

    private func checkRedirect(status: Int, location: String?) async throws {
        for action in Action.allCases {
            for set in [true, false] {
                let initial = [action.path: !set]
                let server = try WriteServer(states: initial) { request, states in
                    if request.target == "/destination" {
                        // 即使重定向把方法改成 GET，目的地也会确认所请求的状态。
                        states[action.path] = set
                        return Reply(json: #"{"\#(action.rawValue)":\#(set)}"#)
                    }
                    return Reply(status: status, location: location, body: Data("redirect".utf8))
                }
                let method = set ? "POST" : "DELETE"
                let context = "\(status) \(method) \(action.path)"
                do {
                    try await action.perform(on: client(at: server.baseURL), set: set)
                    XCTFail("不应确认重定向的写入 \(context)")
                } catch VeleError.http(let code, let message) {
                    XCTAssertEqual(code, status, context)
                    if status == 399 { XCTAssertEqual(message, "redirect", context) }
                }
                XCTAssertEqual(server.requests.map(\.method), [method], context)
                XCTAssertEqual(server.requests.map(\.target), [action.path], context)
                XCTAssertEqual(server.states, initial, context)
            }
        }
    }

    func testOrdinaryRequestStillFollowsRedirectAfterConfirmedWrite() async throws {
        let server = try WriteServer { request, _ in
            if request.target == "/destination" { return Reply(json: #"{"Played":true}"#) }
            return Reply(status: 307, location: "/destination")
        }
        let client = client(at: server.baseURL)
        do {
            _ = try await client.setPlayed(itemId: "i", played: true)
            XCTFail("写入不应跟随重定向")
        } catch VeleError.http(307, _) {}
        let result = try await client.request("GET", "/read") as? [String: Bool]
        XCTAssertEqual(result, ["Played": true])
        XCTAssertEqual(server.requests.map(\.target), [Action.played.path, "/read", "/destination"])
    }

    func testDuplicateKeysAtAnyDepthRejectConfirmation() async throws {
        for action in Action.allCases {
            let field = action.rawValue
            let escaped = action == .favorite ? #"\u0049sFavorite"# : #"Pla\u0079ed"#
            let replies = [
                #"{"\#(field)":false,"\#(field)":true}"#,
                #"{"\#(field)":true,"\#(field)":false}"#,
                #"{"\#(field)":true,"\#(field)":true}"#,
                #"{"\#(field)":true,"\#(escaped)" : true}"#,
                #"{"\#(field)":true,"extra":[{"inner":{"x":1,"x":1}}]}"#,
                #"{"\#(field)":true,"x":0,"inner":{"y":1},"\u0078":1}"#,
                #"{"\#(field)":true,"extra":{"😀":null,"\ud83d\ude00":0}}"#
            ]
            for reply in replies {
                try await checkDecodingFailure(Data(reply.utf8), action: action, context: reply)
            }
        }
    }

    func testSeparateObjectsAndEscapedTextAreNotDuplicates() async throws {
        let reply = #"""
        {"\u0049sFavorite":true, "Played":true,
         "text":"\"Played\":true, \"Played\":false, {\\} \\" ,
         "nested":[{"IsFavorite":false, "Played":false}, {"IsFavorite":true, "Played":true}]}
        """#
        let server = try WriteServer { _, _ in Reply(json: reply) }
        let client = client(at: server.baseURL)
        for action in Action.allCases {
            try await action.perform(on: client, set: true)
        }
    }

    func testOnlyValidUTF8JSONCanConfirmWrites() async throws {
        let json = #"{"IsFavorite":true,"Played":true}"#
        var invalidUTF8 = Data(#"{"IsFavorite":true,"Played":true,"text":""#.utf8)
        invalidUTF8.append(0xff)
        invalidUTF8.append(contentsOf: #""}"#.utf8)
        for action in Action.allCases {
            for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian] {
                let data = try XCTUnwrap(json.data(using: encoding))
                try await checkDecodingFailure(data, action: action, context: encoding.description)
            }
            try await checkDecodingFailure(invalidUTF8, action: action, context: "无效 UTF-8")
            let trailingComma = Data(#"{"IsFavorite":true,"Played":true,"extra":[1, ]}"#.utf8)
            try await checkDecodingFailure(trailingComma, action: action, context: "多余的逗号")
            let rawNewline = Data(#"{"IsFavorite":true,"Played":true,"text":"a\#nb"}"#.utf8)
            try await checkDecodingFailure(rawNewline, action: action, context: "未转义的换行符")
        }
    }

    private func checkDecodingFailure(_ body: Data, action: Action, context: String) async throws {
        let server = try WriteServer { _, _ in Reply(status: 200, body: body) }
        do {
            try await action.perform(on: client(at: server.baseURL), set: true)
            XCTFail("应拒绝 \(action) 响应 \(context)")
        } catch VeleError.decoding {
            XCTAssertEqual(server.requests.map(\.target), [action.path])
        } catch {
            XCTFail("\(action) 响应 \(context) 应抛出解码错误，实际为 \(error)")
        }
    }

    func testSlashWithCombiningMarkCannotCrossPathSegments() async throws {
        let server = try WriteServer { _, _ in Reply(json: #"{"IsFavorite":true}"#) }
        let invalid = "a/\u{301}b"
        for (user, item) in [(invalid, "i"), ("a", invalid)] {
            let client = client(at: server.baseURL, user: user)
            do {
                _ = try await client.setFavorite(itemId: item, to: .favorite)
                XCTFail("应拒绝含斜杠的路径段")
            } catch VeleError.badURL {}
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testTwoUsersSetAndClearFavoritesIndependently() async throws {
        let first = "/Users/a/FavoriteItems/i"
        let second = "/Users/b/FavoriteItems/i"
        let server = try WriteServer(states: [first: false, second: false]) { request, states in
            guard states[request.target] != nil else { return Reply(status: 404) }
            let favorite = request.method == "POST"
            states[request.target] = favorite
            return Reply(json: #"{"IsFavorite":\#(favorite)}"#)
        }
        let url = server.baseURL.appending(queryItems: [URLQueryItem(name: "unused", value: "1")])
        let a = client(at: url, user: "a")
        let b = client(at: url, user: "b")
        try await Action.favorite.perform(on: a, set: true)
        XCTAssertEqual(server.states, [first: true, second: false])
        try await Action.favorite.perform(on: b, set: true)
        XCTAssertEqual(server.states, [first: true, second: true])
        try await Action.favorite.perform(on: a, set: false)
        XCTAssertEqual(server.states, [first: false, second: true])

        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "POST", "DELETE"])
        XCTAssertEqual(requests.map(\.target), [first, second, first])
        let expected = ["a", "b", "a"].map { veleAuthHeader(token: "fixture-\($0)", deviceId: "fixture-device") }
        XCTAssertEqual(requests.compactMap { $0.headers["authorization"] }, expected)
        for request in requests {
            XCTAssertEqual(request.headers["accept"], "application/json")
            XCTAssertNil(request.headers["content-type"])
        }
    }
}

private struct Reply {
    let status: Int
    let location: String?
    let body: Data

    init(status: Int, location: String? = nil, body: Data = Data()) {
        self.status = status
        self.location = location
        self.body = body
    }

    init(json: String) {
        self.init(status: 200, body: Data(json.utf8))
    }
}

private final class WriteServer {
    struct Request {
        let method: String
        let target: String
        let headers: [String: String]
    }

    let baseURL: URL
    private let queue = DispatchQueue(label: "ConfirmedWriteTests")
    private let listener: DispatchSourceRead
    private var received: [Request] = []
    private var stored: [String: Bool]

    var requests: [Request] { queue.sync { received } }
    var states: [String: Bool] { queue.sync { stored } }

    init(states: [String: Bool] = [:], respond: @escaping (Request, inout [String: Bool]) -> Reply) throws {
        #if canImport(Darwin)
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw Self.socketError() }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #if canImport(Darwin)
        address.sin_len = UInt8(length)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        address.sin_port = 0
        let listening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(descriptor, socketAddress, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, socketAddress, &length) == 0
                    && fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard listening, let url = URL(string: "http://127.0.0.1:\(port)") else {
            let error = Self.socketError()
            close(descriptor)
            throw error
        }
        baseURL = url
        stored = states
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        listener.setCancelHandler { close(descriptor) }
        listener.setEventHandler { [weak self] in
            guard let self else { return }
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else { return }
            defer { close(connection) }
            do {
                let request = try Self.readRequest(connection)
                self.received.append(request)
                let reply = respond(request, &self.stored)
                try Self.sendReply(reply, to: connection)
            } catch {
                XCTFail("回环服务器处理请求失败 \(error)")
            }
        }
        listener.resume()
    }

    deinit { listener.cancel() }

    private static func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func readRequest(_ connection: Int32) throws -> Request {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(connection, F_SETFL, 0) == 0,
              setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0,
              setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, length) == 0 else {
            throw socketError()
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = recv(connection, &buffer, buffer.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw URLError(.cannotParseResponse) }
            data.append(contentsOf: buffer.prefix(count))
        }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3 else { throw URLError(.cannotParseResponse) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw URLError(.cannotParseResponse) }
            headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        return Request(method: String(parts[0]), target: String(parts[1]), headers: headers)
    }

    private static func sendReply(_ reply: Reply, to connection: Int32) throws {
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw socketError()
        }
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var head = "HTTP/1.1 \(reply.status) Test\r\nContent-Type: application/json\r\n"
        if let location = reply.location { head += "Location: \(location)\r\n" }
        head += "Content-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
        let response = Data(head.utf8) + reply.body
        try response.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(connection, start.advanced(by: offset), bytes.count - offset, flags)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw socketError() }
                offset += count
            }
        }
    }
}
