import Foundation
import Network

// MARK: - 本地 HLS 转封装
// 服务端禁转码/封装（EnableVideoPlaybackTranscoding / EnablePlaybackRemuxing = false）时，
// 用 ffmpeg -c copy（不重编码）把直连流封成 event HLS，由本机 127.0.0.1 临时 HTTP 服务喂给 AVPlayer。

public enum RemuxError: LocalizedError {
    case ffmpegMissing
    case serverStartFailed
    case badURL

    public var errorDescription: String? {
        switch self {
        case .ffmpegMissing: return "未找到 /opt/homebrew/bin/ffmpeg（brew install ffmpeg）"
        case .serverStartFailed: return "本地 HLS 服务启动失败"
        case .badURL: return "直连地址无效"
        }
    }
}

public final class LocalFileServer {
    private let dir: URL
    private let bindPort: NWEndpoint.Port
    private let startupTimeout: TimeInterval
    private let allowReadyTransition: Bool
    private let resolvePort: (NWListener) -> UInt16?
    private let onListenerState: ((NWListener.State, UInt16?) -> Void)?

    private let lifecycleLock = NSLock()
    private var running: (listener: NWListener, connections: HLSConnections, port: UInt16)?

    public var port: UInt16 {
        lifecycleLock.withLock { running?.port ?? 0 }
    }

    public convenience init(dir: URL) {
        self.init(dir: dir, bindPort: .any)
    }

    internal init(
        dir: URL,
        bindPort: NWEndpoint.Port = .any,
        startupTimeout: TimeInterval = 5,
        allowReadyTransition: Bool = true,
        resolvePort: @escaping (NWListener) -> UInt16? = { $0.port?.rawValue },
        onListenerState: ((NWListener.State, UInt16?) -> Void)? = nil
    ) {
        self.dir = dir
        self.bindPort = bindPort
        self.startupTimeout = startupTimeout
        self.allowReadyTransition = allowReadyTransition
        self.resolvePort = resolvePort
        self.onListenerState = onListenerState
    }

    deinit {
        stop()
    }

    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()

        guard let loopback = IPv4Address("127.0.0.1") else { throw RemuxError.serverStartFailed }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(loopback), port: bindPort)
        guard let listener = try? NWListener(using: parameters) else { throw RemuxError.serverStartFailed }

        let ready = DispatchSemaphore(value: 0)
        let connections = HLSConnections(dir: dir)
        listener.stateUpdateHandler = { [weak listener, allowReadyTransition, onListenerState] state in
            onListenerState?(state, listener?.port?.rawValue)
            switch state {
            case .ready where allowReadyTransition, .failed:
                ready.signal()
            case .cancelled:
                connections.listenerCancelled()
            default:
                break
            }
        }
        connections.start(listener)

        guard ready.wait(timeout: .now() + startupTimeout) == .success,
              case .ready = listener.state,
              let port = resolvePort(listener), port != 0 else {
            connections.cancelAndWait(listener)
            throw RemuxError.serverStartFailed
        }
        running = (listener, connections, port)
    }

    public func stop() {
        lifecycleLock.withLock { stopLocked() }
    }

    private func stopLocked() {
        guard let running else { return }
        running.connections.cancelAndWait(running.listener)
        self.running = nil
    }
}

// 每次启动独享一个串行回调队列。只有回调读写 active，调用线程可以在队列外等清理完成。
private final class HLSConnections {
    private let queue = DispatchQueue(label: "org.vele.app.localserver")
    private let finished = DispatchGroup()
    private let dir: URL
    private var active: [ObjectIdentifier: NWConnection] = [:]

    init(dir: URL) {
        self.dir = dir
    }

    func start(_ listener: NWListener) {
        finished.enter()
        listener.newConnectionHandler = handle
        listener.start(queue: queue)
    }

    func cancelAndWait(_ listener: NWListener) {
        withExtendedLifetime(self) {
            listener.cancel()
            finished.wait()
        }
    }

    func listenerCancelled() {
        // .cancelled 是监听器最后一次回调，此时所有已接受的连接都已加入等待组。
        for connection in active.values {
            connection.forceCancel()
        }
        finished.leave()
    }

    private func handle(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        active[id] = conn
        finished.enter()
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed:
                self.active[id]?.cancel()
            case .cancelled:
                self.active.removeValue(forKey: id)
                self.finished.leave()
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(conn, buffer: Data(), tries: 0)
    }

    private func receive(_ conn: NWConnection, buffer: Data, tries: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self, err == nil else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.range(of: Data("\r\n\r\n".utf8)) == nil && !done && tries < 8 {
                self.receive(conn, buffer: buf, tries: tries + 1)
                return
            }
            self.respond(conn, request: buf)
        }
    }

    private func respond(_ conn: NWConnection, request: Data) {
        let text = String(data: request, encoding: .utf8) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let rawPath = String(parts[1])
        let name = rawPath.components(separatedBy: "?").first?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        guard !name.isEmpty, !name.contains(".."), !name.contains("/") else {
            send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data())
            return
        }
        let file = dir.appendingPathComponent(name)
        guard let body = try? Data(contentsOf: file) else {
            send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data())
            return
        }
        let ctype: String
        if name.hasSuffix(".m3u8") { ctype = "application/vnd.apple.mpegurl" }
        else if name.hasSuffix(".ts") { ctype = "video/mp2t" }
        else { ctype = "application/octet-stream" }

        var rangeStart = 0
        var rangeEnd = max(0, body.count - 1)
        var partial = false
        if let rl = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let eq = rl.firstIndex(of: "=") {
            let v = rl[rl.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            let ab = v.split(separator: "-", omittingEmptySubsequences: false)
            if ab.count == 2, let a = Int(ab[0]), body.count > 0 {
                rangeStart = min(max(0, a), body.count - 1)
                if let b = Int(ab[1]) { rangeEnd = min(b, body.count - 1) } else { rangeEnd = body.count - 1 }
                partial = true
            }
        }
        let slice: Data
        if partial && rangeEnd >= rangeStart {
            slice = body.subdata(in: rangeStart..<(rangeEnd + 1))
        } else {
            slice = body
            rangeStart = 0
            rangeEnd = max(0, body.count - 1)
            partial = false
        }
        var headers = ["Content-Type": ctype, "Accept-Ranges": "bytes", "Content-Length": "\(slice.count)"]
        if partial { headers["Content-Range"] = "bytes \(rangeStart)-\(rangeEnd)/\(body.count)" }
        send(conn, status: partial ? "206 Partial Content" : "200 OK", headers: headers, body: slice)
    }

    private func send(_ conn: NWConnection, status: String, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}
