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
    private static let loopbackHostString = "127.0.0.1"
    private static let defaultStartupTimeout: TimeInterval = 5
    private static let cancelWaitTimeout: TimeInterval = 2

    private let dir: URL
    private let queue = DispatchQueue(label: "org.vele.app.localserver")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()
    private let bindPort: NWEndpoint.Port
    private let startupTimeout: TimeInterval
    private let allowReadyTransition: Bool
    private let resolvePort: (NWListener) -> UInt16?
    private let onListenerState: ((NWListener.State, UInt16?) -> Void)?

    private var listener: NWListener?
    private var cancelSemaphore: DispatchSemaphore?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    public private(set) var port: UInt16 = 0

    public convenience init(dir: URL) {
        self.init(
            dir: dir,
            bindPort: .any,
            startupTimeout: Self.defaultStartupTimeout,
            allowReadyTransition: true,
            resolvePort: { $0.port?.rawValue },
            onListenerState: nil
        )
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
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func start() throws {
        stop()

        guard let loopbackAddress = IPv4Address(Self.loopbackHostString) else {
            throw RemuxError.serverStartFailed
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(loopbackAddress), port: bindPort)

        let l: NWListener
        do {
            l = try NWListener(using: parameters)
        } catch {
            throw RemuxError.serverStartFailed
        }

        let ready = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var isReady = false
        var startupSignaled = false
        var cancelSignaled = false

        let signalStartup: () -> Void = {
            if !startupSignaled {
                startupSignaled = true
                ready.signal()
            }
        }
        let signalCancel: () -> Void = {
            if !cancelSignaled {
                cancelSignaled = true
                cancelled.signal()
            }
        }

        l.stateUpdateHandler = { [weak self, weak l] state in
            self?.onListenerState?(state, l?.port?.rawValue)
            lock.lock()
            switch state {
            case .ready:
                if self?.allowReadyTransition ?? false {
                    isReady = true
                    signalStartup()
                }
            case .failed:
                signalStartup()
            case .cancelled:
                signalStartup()
                signalCancel()
            default:
                break
            }
            lock.unlock()
        }
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        l.start(queue: queue)

        let waited = ready.wait(timeout: .now() + startupTimeout)
        lock.lock()
        let becameReady = isReady
        lock.unlock()

        guard waited == .success, becameReady, let p = resolvePort(l), p != 0 else {
            tearDown(listener: l, cancelled: cancelled)
            throw RemuxError.serverStartFailed
        }

        stateLock.lock()
        listener = l
        cancelSemaphore = cancelled
        port = p
        stateLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        let l = listener
        let cancelled = cancelSemaphore
        listener = nil
        cancelSemaphore = nil
        port = 0
        stateLock.unlock()

        if let l, let cancelled {
            tearDown(listener: l, cancelled: cancelled)
        } else {
            cancelActiveConnections()
        }
    }

    private func tearDown(listener l: NWListener, cancelled: DispatchSemaphore) {
        l.newConnectionHandler = nil
        l.cancel()
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            _ = cancelled.wait(timeout: .now() + Self.cancelWaitTimeout)
        }
        l.stateUpdateHandler = nil
        cancelActiveConnections()
    }

    private func cancelActiveConnections() {
        stateLock.lock()
        let connections = Array(activeConnections.values)
        activeConnections.removeAll()
        stateLock.unlock()
        for conn in connections {
            conn.cancel()
        }
    }

    private func close(_ conn: NWConnection) {
        stateLock.lock()
        activeConnections.removeValue(forKey: ObjectIdentifier(conn))
        stateLock.unlock()
        conn.cancel()
    }

    private func handle(_ conn: NWConnection) {
        stateLock.lock()
        activeConnections[ObjectIdentifier(conn)] = conn
        stateLock.unlock()
        conn.start(queue: queue)
        receive(conn, buffer: Data(), tries: 0)
    }

    private func receive(_ conn: NWConnection, buffer: Data, tries: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.range(of: Data("\r\n\r\n".utf8)) == nil && !done && err == nil && tries < 8 {
                self.receive(conn, buffer: buf, tries: tries + 1)
                return
            }
            self.respond(conn, request: buf)
        }
    }

    private func respond(_ conn: NWConnection, request: Data) {
        let text = String(data: request, encoding: .utf8) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { close(conn); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { close(conn); return }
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
        conn.send(content: out, completion: .contentProcessed { [weak self] _ in
            if let self {
                self.close(conn)
            } else {
                conn.cancel()
            }
        })
    }
}
