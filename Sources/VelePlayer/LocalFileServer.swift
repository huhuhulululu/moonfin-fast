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
    private let queue = DispatchQueue(label: "org.vele.app.localserver")
    private var listener: NWListener?
    public private(set) var port: UInt16 = 0

    public init(dir: URL) { self.dir = dir }

    public func start() throws {
        let l = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        l.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let p = l.port?.rawValue else {
            l.cancel()
            throw RemuxError.serverStartFailed
        }
        port = p
        listener = l
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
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
