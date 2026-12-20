import Foundation

public final class LocalRemux {
    private let startSeconds: Double
    private var dir: URL?
    private var process: Process?
    private var server: LocalFileServer?

    public init(startSeconds: Double) { self.startSeconds = startSeconds }

    // 直连流可能 302 到 CDN 域名；ffmpeg 自己跟 302 后 Range 会错乱
    // （读到 ~100KB 就 "File ended prematurely"），先由 URLSession 跟到最终地址再交给 ffmpeg。
    private func resolveRedirect(_ url: URL) async -> URL {
        var req = URLRequest(url: url)
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.timeoutInterval = 10
        let cfg = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        if let (_, resp) = try? await session.data(for: req), let u = resp.url { return u }
        return url
    }

    public func start(sourceURL: URL) async throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") else { throw RemuxError.ffmpegMissing }
        let finalURL = await resolveRedirect(sourceURL)
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("org.vele.app/remux", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let d = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        dir = d

        var args = ["-hide_banner", "-loglevel", "error", "-nostdin"]
        if startSeconds > 1 { args += ["-ss", String(format: "%.3f", startSeconds)] }
        args += ["-i", finalURL.absoluteString,
                 "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-c", "copy", "-tag:v", "hvc1",
                 "-f", "hls", "-hls_time", "6", "-hls_list_size", "0", "-hls_playlist_type", "event",
                 "-hls_segment_filename", d.appendingPathComponent("seg_%05d.ts").path,
                 d.appendingPathComponent("index.m3u8").path]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p

        let srv = LocalFileServer(dir: d)
        try srv.start()
        server = srv
        guard let url = URL(string: "http://127.0.0.1:\(srv.port)/index.m3u8") else { throw RemuxError.badURL }
        return url
    }

    public func waitReady(timeout: TimeInterval = 30) async -> Bool {
        guard let d = dir else { return false }
        let playlist = d.appendingPathComponent("index.m3u8")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: playlist, encoding: .utf8), text.contains(".ts") { return true }
            if let p = process, !p.isRunning { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    public func stop() {
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        server?.stop()
        server = nil
        if let d = dir {
            // ffmpeg 收到 SIGTERM 后可能还会补写最后一个分片，删目录要晚一点重试一次
            try? FileManager.default.removeItem(at: d)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                try? FileManager.default.removeItem(at: d)
            }
        }
        dir = nil
    }
}
