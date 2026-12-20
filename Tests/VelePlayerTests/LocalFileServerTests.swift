import Darwin
import Foundation
import Network
import XCTest
@testable import VelePlayer

final class LocalFileServerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-player-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func tcpSockets(in state: String) throws -> [Int32: String] {
        let pid = ProcessInfo.processInfo.processIdentifier
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:\(state)", "-Ffn"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        // lsof exits 1 with empty output when the process has no matching sockets.
        if proc.terminationStatus != 0 && !(proc.terminationStatus == 1 && outData.isEmpty) {
            XCTFail("lsof exited with status \(proc.terminationStatus)")
        }

        let output = String(data: outData, encoding: .utf8) ?? ""
        var sockets: [Int32: String] = [:]
        var descriptor: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.first == "f" {
                descriptor = Int32(line.dropFirst())
            } else if line.first == "n", let descriptor {
                sockets[descriptor] = String(line.dropFirst())
            }
        }
        return sockets
    }

    private func listeningTCPAddressesForCurrentProcess() throws -> [String] {
        Array(try tcpSockets(in: "LISTEN").values)
    }

    private func listeningAddresses(forPort port: UInt16) throws -> [String] {
        let suffix = ":\(port)"
        return try listeningTCPAddressesForCurrentProcess().filter { $0.hasSuffix(suffix) }
    }

    private func connectToIPv4Loopback(port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    private func assertConnectionRefused(port: UInt16) throws {
        do {
            let fd = try connectToIPv4Loopback(port: port)
            Darwin.close(fd)
            XCTFail("Unexpected connection after shutdown")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ECONNREFUSED)
        }
    }

    // A1: Bound local listening address is explicitly 127.0.0.1, never wildcard.
    func testBindsExplicitlyToIPv4LoopbackNotWildcard() throws {
        let dir = try makeTempDir()
        let server = LocalFileServer(dir: dir)
        defer { server.stop() }

        try server.start()
        let boundPort = server.port
        XCTAssertGreaterThan(boundPort, 0)

        let boundAddresses = try listeningAddresses(forPort: boundPort)
        XCTAssertEqual(boundAddresses, ["127.0.0.1:\(boundPort)"])
        for address in boundAddresses {
            XCTAssertFalse(address.hasPrefix("*:"), "Unexpected wildcard listener: \(address)")
            XCTAssertFalse(address.hasPrefix("0.0.0.0:"), "Unexpected IPv4 wildcard listener: \(address)")
            XCTAssertFalse(address.hasPrefix("[::]:"), "Unexpected IPv6 wildcard listener: \(address)")
        }

        server.stop()
        XCTAssertEqual(server.port, 0)
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
    }

    // A2: Serves synthetic HLS playlist and Range requests over 127.0.0.1 and stops cleanly.
    func testServesPlaylistAndRangeOverLoopbackAndStopsCleanly() async throws {
        let dir = try makeTempDir()
        let playlistText = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        seg_00000.ts
        #EXT-X-ENDLIST
        """
        let playlistData = Data(playlistText.utf8)
        let segmentData = Data((0..<256).map { UInt8($0) })
        try playlistData.write(to: dir.appendingPathComponent("index.m3u8"))
        try segmentData.write(to: dir.appendingPathComponent("seg_00000.ts"))

        let server = LocalFileServer(dir: dir)
        defer { server.stop() }
        try server.start()
        let boundPort = server.port
        XCTAssertGreaterThan(boundPort, 0)

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var endpoint = URLComponents()
        endpoint.scheme = "http"
        endpoint.host = "127.0.0.1"
        endpoint.port = Int(boundPort)
        let baseURL = try XCTUnwrap(endpoint.url)

        // Playlist fetch
        let playlistURL = baseURL.appendingPathComponent("index.m3u8")
        let (fetchedPlaylist, playlistResp) = try await session.data(from: playlistURL)
        let playlistHTTP = try XCTUnwrap(playlistResp as? HTTPURLResponse)
        XCTAssertEqual(playlistHTTP.statusCode, 200)
        XCTAssertEqual(playlistHTTP.value(forHTTPHeaderField: "Content-Type"), "application/vnd.apple.mpegurl")
        XCTAssertEqual(playlistHTTP.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(playlistHTTP.value(forHTTPHeaderField: "Content-Length"), "\(playlistData.count)")
        XCTAssertEqual(fetchedPlaylist, playlistData)

        // Closed Range request on segment
        let segmentURL = baseURL.appendingPathComponent("seg_00000.ts")
        var rangeReq = URLRequest(url: segmentURL)
        rangeReq.setValue("bytes=10-49", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await session.data(for: rangeReq)
        let partialHTTP = try XCTUnwrap(partialResp as? HTTPURLResponse)
        XCTAssertEqual(partialHTTP.statusCode, 206)
        XCTAssertEqual(partialHTTP.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")
        XCTAssertEqual(partialHTTP.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(partialHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 10-49/256")
        XCTAssertEqual(partialHTTP.value(forHTTPHeaderField: "Content-Length"), "40")
        XCTAssertEqual(partialData, segmentData.subdata(in: 10..<50))

        // Open-ended Range request on segment
        var tailReq = URLRequest(url: segmentURL)
        tailReq.setValue("bytes=200-", forHTTPHeaderField: "Range")
        let (tailData, tailResp) = try await session.data(for: tailReq)
        let tailHTTP = try XCTUnwrap(tailResp as? HTTPURLResponse)
        XCTAssertEqual(tailHTTP.statusCode, 206)
        XCTAssertEqual(tailHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 200-255/256")
        XCTAssertEqual(tailHTTP.value(forHTTPHeaderField: "Content-Length"), "56")
        XCTAssertEqual(tailData, segmentData.subdata(in: 200..<256))

        // Missing file returns 404
        let missingURL = baseURL.appendingPathComponent("missing.ts")
        let (_, missingResp) = try await session.data(from: missingURL)
        let missingHTTP = try XCTUnwrap(missingResp as? HTTPURLResponse)
        XCTAssertEqual(missingHTTP.statusCode, 404)

        // Stop releases the listening socket
        server.stop()
        XCTAssertEqual(server.port, 0)
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
    }

    // A3: Forced partial startup timeout throws and leaves no listening port behind.
    func testStartupTimeoutThrowsAndLeavesNoListeningPort() throws {
        let dir = try makeTempDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let observedLock = NSLock()
        var observedPort: UInt16?

        let server = LocalFileServer(
            dir: dir,
            startupTimeout: 0.35,
            allowReadyTransition: false,
            onListenerState: { state, port in
                if case .ready = state, let port, port != 0 {
                    observedLock.lock()
                    observedPort = port
                    observedLock.unlock()
                }
            }
        )
        defer { server.stop() }

        XCTAssertThrowsError(try server.start()) { error in
            guard case RemuxError.serverStartFailed = error else {
                XCTFail("Expected RemuxError.serverStartFailed, got \(error)")
                return
            }
        }

        XCTAssertEqual(server.port, 0)
        observedLock.lock()
        let boundDuringStartup = observedPort
        observedLock.unlock()

        if let leakedPort = boundDuringStartup {
            XCTAssertTrue(try listeningAddresses(forPort: leakedPort).isEmpty)
            try assertConnectionRefused(port: leakedPort)
        }
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
    }

    // A3: Ready-without-port failure cancels the listener and leaves no listening port behind.
    func testReadyWithoutPortThrowsAndLeavesNoListeningPort() throws {
        let dir = try makeTempDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let observedLock = NSLock()
        var observedPort: UInt16?

        let server = LocalFileServer(
            dir: dir,
            resolvePort: { _ in nil },
            onListenerState: { state, port in
                if case .ready = state, let port, port != 0 {
                    observedLock.lock()
                    observedPort = port
                    observedLock.unlock()
                }
            }
        )
        defer { server.stop() }

        XCTAssertThrowsError(try server.start()) { error in
            guard case RemuxError.serverStartFailed = error else {
                XCTFail("Expected RemuxError.serverStartFailed, got \(error)")
                return
            }
        }

        XCTAssertEqual(server.port, 0)
        observedLock.lock()
        let boundDuringStartup = observedPort
        observedLock.unlock()

        let leakedPort = try XCTUnwrap(boundDuringStartup, "Expected NWListener to reach ready state")
        XCTAssertTrue(try listeningAddresses(forPort: leakedPort).isEmpty)
        try assertConnectionRefused(port: leakedPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
    }

    func testFailedStartupClosesAcceptedConnectionsBeforeThrowing() throws {
        var clients: [Int32] = []
        var accepted: [Int32] = []
        defer { for client in clients { Darwin.close(client) } }

        let server = LocalFileServer(dir: try makeTempDir(), resolvePort: { listener in
            do {
                let port = try XCTUnwrap(listener.port?.rawValue)
                for _ in 0..<3 {
                    clients.append(try self.connectToIPv4Loopback(port: port))
                }
                // 确认每个客户端都有服务端描述符，避免只测到监听器的连接队列。
                let deadline = ContinuousClock.now + .seconds(2)
                repeat {
                    let sockets = try self.tcpSockets(in: "ESTABLISHED")
                    accepted = sockets.filter { $0.value.hasPrefix("127.0.0.1:\(port)->") }.map(\.key)
                } while accepted.count < clients.count && ContinuousClock.now < deadline
                XCTAssertEqual(accepted.count, clients.count)
            } catch {
                XCTFail("Could not establish an idle connection: \(error)")
            }
            return nil
        })
        defer { server.stop() }

        do {
            try server.start()
            XCTFail("Expected startup to fail without a port")
        } catch RemuxError.serverStartFailed {
            // 抛错后立即采样，不给异步清理额外的等待时间。
            let allClosed = accepted.allSatisfy { Darwin.fcntl($0, F_GETFD) == -1 && errno == EBADF }
            let allDisconnected = clients.allSatisfy { client in
                var byte: UInt8 = 0
                let count = Darwin.recv(client, &byte, 1, MSG_DONTWAIT)
                return count == 0 || (count == -1 && errno == ECONNRESET)
            }
            XCTAssertTrue(allClosed, "仍有已接受连接的描述符未关闭")
            XCTAssertTrue(allDisconnected, "仍有空闲客户端未收到 EOF 或连接重置")
        }
    }

    // Fail-closed: if loopback binding fails (port already occupied), start() throws without falling back to wildcard.
    func testLoopbackBindConflictFailsClosedWithoutWildcardFallback() throws {
        let dir = try makeTempDir()
        let occupier = LocalFileServer(dir: dir)
        defer { occupier.stop() }
        try occupier.start()

        let busyPort = try XCTUnwrap(NWEndpoint.Port(rawValue: occupier.port))
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let conflicting = LocalFileServer(
            dir: dir,
            bindPort: busyPort,
            startupTimeout: 0.3
        )
        defer { conflicting.stop() }

        XCTAssertThrowsError(try conflicting.start()) { error in
            guard case RemuxError.serverStartFailed = error else {
                XCTFail("Expected RemuxError.serverStartFailed, got \(error)")
                return
            }
        }

        XCTAssertEqual(conflicting.port, 0)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertEqual(try listeningAddresses(forPort: occupier.port), ["127.0.0.1:\(occupier.port)"])
    }
}
