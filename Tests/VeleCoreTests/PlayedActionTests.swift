import Dispatch
import Foundation
import VeleCore
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class PlayedActionTests: XCTestCase {
    private let token = "fixture-token"
    private let deviceId = "fixture-device"

    private func client(at baseURL: URL, userId: String = "u") -> VeleClient {
        let session = VeleSession(
            serverURL: baseURL.absoluteString,
            serverName: "",
            serverId: "",
            userId: userId,
            userName: "",
            token: token
        )
        return VeleClient(baseURL: baseURL, session: session, deviceId: deviceId)
    }

    func testMarkPlayedPostsOncePerCall() async throws {
        try await checkRepeatedAction(played: true, method: "POST", response: #"{"Played":true}"#)
    }

    func testMarkUnplayedDeletesOncePerCall() async throws {
        try await checkRepeatedAction(played: false, method: "DELETE", response: #"{"Played":false}"#)
    }

    private func checkRepeatedAction(played: Bool, method: String, response: String) async throws {
        let server = try PlayedHTTPServer(body: response)
        let client = client(at: server.baseURL)

        for call in 1...2 {
            let confirmed = try await client.setPlayed(itemId: "i", played: played)
            XCTAssertEqual(confirmed, played)
            let requests = server.requests
            XCTAssertEqual(requests.count, call)
            let request = try XCTUnwrap(requests.last)
            XCTAssertEqual(request.method, method)
            // 比较原始请求目标，连空查询串的问号也会被检测出来。
            XCTAssertEqual(request.target, "/Users/u/PlayedItems/i")
            XCTAssertEqual(request.headers["authorization"], veleAuthHeader(token: token, deviceId: deviceId))
            XCTAssertNil(request.headers["transfer-encoding"])
            XCTAssertTrue(request.body.isEmpty)
        }
    }

    func testIdentifiersRemainSinglePathSegmentsUnderBasePath() async throws {
        let server = try PlayedHTTPServer(status: 201, body: #"{"Played":true,"UserData":{"Played":false}}"#)
        let client = client(at: server.baseURL.appendingPathComponent("api"), userId: "u.1")
        let confirmed = try await client.setPlayed(itemId: "i ?#%", played: true)

        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.requests.map(\.target), ["/api/Users/u.1/PlayedItems/i%20%3F%23%25"])
    }

    func testOppositeConfirmationReportsBothStates() async throws {
        for requested in [true, false] {
            let server = try PlayedHTTPServer(body: #"{"Played":\#(!requested)}"#)
            let client = client(at: server.baseURL)
            do {
                _ = try await client.setPlayed(itemId: "i", played: requested)
                XCTFail("服务器确认了相反的状态")
            } catch let error as PlayedActionError {
                XCTAssertEqual(error, .stateMismatch(requested: requested, confirmed: !requested))
            }
            XCTAssertEqual(server.requests.count, 1)
        }
    }

    func testOnlyJSONBooleansCanConfirmPlayed() async throws {
        for value in ["0", "1", "0.0", "1.0", "2", #""true""#, #""false""#, #""1""#, "null", "[]", "{}"] {
            try await checkDecodingFailure(body: #"{"Played":\#(value)}"#)
        }
    }

    func testPlayedMustBePresentAtTopLevelWithExactSpelling() async throws {
        for body in ["{}", #"{"played":true}"#, #"{"UserData":{"Played":true}}"#, #"{"PlayCount":1}"#] {
            try await checkDecodingFailure(body: body)
        }
    }

    func testEmptyDamagedAndNonObjectResponsesFailDecoding() async throws {
        try await checkDecodingFailure(status: 204, body: "")
        for body in ["", " ", #"{"Played":true"#, #"[{"Played":true}]"#, "true", "null"] {
            try await checkDecodingFailure(body: body)
        }
    }

    private func checkDecodingFailure(status: Int = 200, body: String) async throws {
        let server = try PlayedHTTPServer(status: status, body: body)
        let client = client(at: server.baseURL)
        for played in [true, false] {
            do {
                let state = try await client.setPlayed(itemId: "i", played: played)
                XCTFail("HTTP \(status) \(body) 无法确认状态 \(state)")
            } catch VeleError.decoding {
                // 只接受解码错误，类型不对也不能视为状态冲突。
            }
        }
        XCTAssertEqual(server.requests.count, 2)
    }

    func testHTTPFailurePreservesStatusAndBodyBeforeDecoding() async throws {
        for (status, body) in [(300, #"{"Played":true}"#), (404, "missing"), (503, "")] {
            let server = try PlayedHTTPServer(status: status, body: body)
            let client = client(at: server.baseURL)
            do {
                _ = try await client.setPlayed(itemId: "i", played: true)
                XCTFail("HTTP \(status) 应抛出错误")
            } catch VeleError.http(let code, let message) {
                XCTAssertEqual(code, status)
                XCTAssertEqual(message, body)
            }
            XCTAssertEqual(server.requests.count, 1)
        }
    }

    func testInterruptedTransferPreservesRequestError() async throws {
        // 读完请求即断开连接，避免不完整的响应体被当作损坏的 JSON。
        let server = try PlayedHTTPServer(body: nil)
        let client = client(at: server.baseURL)
        // Darwin 与 Linux 对连接中断的映射可能不同，以同平台的 request 为准。
        let expected: NSError
        do {
            _ = try await client.request("POST", "/Users/u/PlayedItems/i")
            return XCTFail("连接中断时 request 应抛出错误")
        } catch {
            expected = error as NSError
            XCTAssertEqual(expected.domain, NSURLErrorDomain)
            XCTAssertNotEqual(expected.code, URLError.timedOut.rawValue)
        }
        XCTAssertEqual(server.requests.count, 1)
        do {
            _ = try await client.setPlayed(itemId: "i", played: true)
            XCTFail("应传递连接中断错误")
        } catch {
            let actual = error as NSError
            XCTAssertEqual(actual.domain, expected.domain)
            XCTAssertEqual(actual.code, expected.code)
        }
        XCTAssertEqual(server.requests.count, 2)
    }

    func testInvalidUserAndItemIdsSendNoRequests() async throws {
        let server = try PlayedHTTPServer(body: #"{"Played":true}"#)
        defer { XCTAssertTrue(server.requests.isEmpty) }
        for invalid in ["", ".", "..", "/", "/a", "a/", "a/b", "a/\u{301}b"] {
            for (userId, itemId) in [(invalid, "i"), ("u", invalid)] {
                let client = client(at: server.baseURL, userId: userId)
                for played in [true, false] {
                    do {
                        _ = try await client.setPlayed(itemId: itemId, played: played)
                        XCTFail("应拒绝无效路径段 \(invalid)")
                    } catch VeleError.badURL {
                        // 必须在网络调用前拒绝。
                    }
                }
            }
        }
    }
}

// MARK: - 进程内 HTTP 服务器

private func playedSocketError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

private func bindPlayedSocket() throws -> (Int32, URL) {
    #if canImport(Darwin)
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard descriptor >= 0 else { throw playedSocketError() }

    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    #if canImport(Darwin)
    address.sin_len = UInt8(length)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    address.sin_port = 0

    let result = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
            guard bind(descriptor, socketAddress, length) == 0 else { return Int32(-1) }
            return getsockname(descriptor, socketAddress, &length)
        }
    }
    guard result == 0 else {
        let error = playedSocketError()
        close(descriptor)
        throw error
    }

    var components = URLComponents()
    components.scheme = "http"
    components.host = "127.0.0.1"
    components.port = Int(UInt16(bigEndian: address.sin_port))
    guard let url = components.url else {
        close(descriptor)
        throw URLError(.badURL)
    }
    return (descriptor, url)
}

private final class PlayedHTTPServer {
    let baseURL: URL
    private let queue = DispatchQueue(label: "PlayedHTTPServer")
    private let listener: DispatchSourceRead
    private var received: [Request] = []

    var requests: [Request] {
        queue.sync { received }
    }

    init(status: Int = 200, body: String?) throws {
        let (descriptor, url) = try bindPlayedSocket()
        baseURL = url
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, listen(descriptor, 8) == 0 else {
            let error = playedSocketError()
            close(descriptor)
            throw error
        }
        let response = body.map { body in
            "HTTP/1.1 \(status) Test\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
                + "Connection: close\r\n\r\n\(body)"
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        listener.setEventHandler { [weak self] in
            self?.serve(descriptor, response: response)
        }
        listener.setCancelHandler { close(descriptor) }
        listener.resume()
    }

    deinit {
        listener.cancel()
    }

    private func serve(_ descriptor: Int32, response: String?) {
        let connection = accept(descriptor, nil, nil)
        guard connection >= 0 else { return }
        defer { close(connection) }
        do {
            // Darwin 会继承监听套接字的非阻塞标志，读写改用有时限的阻塞模式。
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            let length = socklen_t(MemoryLayout<timeval>.size)
            guard fcntl(connection, F_SETFL, 0) == 0,
                  setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0,
                  setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, length) == 0 else {
                throw playedSocketError()
            }
            received.append(try Request(connection: connection))
            if let response {
                try sendResponse(response, to: connection)
            }
        } catch {
            XCTFail("回环服务器处理请求失败：\(error)")
        }
    }

    private func sendResponse(_ response: String, to connection: Int32) throws {
        #if canImport(Darwin)
        var enabled: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, size) == 0 else {
            throw playedSocketError()
        }
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        try Data(response.utf8).withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(connection, start.advanced(by: offset), bytes.count - offset, flags)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw playedSocketError() }
                offset += count
            }
        }
    }

    struct Request {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data

        init(connection: Int32) throws {
            var data = Data()
            let separator = Data("\r\n\r\n".utf8)
            while data.range(of: separator) == nil {
                try Self.readMore(connection, into: &data)
            }
            let boundary = try XCTUnwrap(data.range(of: separator))
            let head = String(decoding: data[..<boundary.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines[0].split(separator: " ")
            guard parts.count == 3 else { throw URLError(.cannotParseResponse) }
            method = String(parts[0])
            target = String(parts[1])

            var fields = [String: String]()
            for line in lines.dropFirst() {
                let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { throw URLError(.cannotParseResponse) }
                fields[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
            }
            headers = fields
            let length = try XCTUnwrap(Int(fields["content-length"] ?? "0"))
            while data.count - boundary.upperBound < length {
                try Self.readMore(connection, into: &data)
            }
            body = data.suffix(from: boundary.upperBound)
        }

        private static func readMore(_ connection: Int32, into data: inout Data) throws {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = recv(connection, &buffer, buffer.count, 0)
            if count < 0 && errno == EINTR { return }
            guard count > 0 else { throw count == 0 ? POSIXError(.ECONNRESET) : playedSocketError() }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
