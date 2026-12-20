//
//  MoonfinFast.swift
//  Moonfin 3.2.0 的 macOS 原生重写（Flutter/Dart → SwiftUI + URLSession + AVPlayer）
//
//  Build (macOS 15+, Apple Silicon):
//    swiftc -O -swift-version 5 -parse-as-library MoonfinFast.swift -o MoonfinFast \
//      -framework SwiftUI -framework AppKit -framework AVKit -framework AVFoundation
//  Run:
//    ./MoonfinFast
//
//  打包成 .app（可选）:
//    mkdir -p MoonfinFast.app/Contents/MacOS
//    cp MoonfinFast MoonfinFast.app/Contents/MacOS/MoonfinFast
//    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
//      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
//      '<plist version="1.0"><dict>' \
//      '<key>CFBundleExecutable</key><string>MoonfinFast</string>' \
//      '<key>CFBundleIdentifier</key><string>org.moonfin.fast</string>' \
//      '<key>CFBundleName</key><string>MoonfinFast</string>' \
//      '<key>CFBundlePackageType</key><string>APPL</string>' \
//      '<key>LSMinimumSystemVersion</key><string>15.0</string>' \
//      '<key>NSHighResolutionCapable</key><true/>' \
//      '</dict></plist>' > MoonfinFast.app/Contents/Info.plist
//    open MoonfinFast.app
//
//  设计要点（对照 3.2.0 的性能病灶）:
//   1. URLSession 走 HTTP/2 多路复用：同一连接并行发所有 API 请求，不再每个请求一次 TCP+TLS。
//   2. 首页 6 路并行 + 逐行回填（TaskGroup），不用 6 槽串行队列；首屏先读磁盘 JSON 缓存立刻出画。
//   3. 图片走 CGImageSourceCreateThumbnailAtIndex 直接解码到目标像素 + 内存/磁盘两级缓存。
//   4. 启动零串行 await 链：无 prefs/SQLite/shader 预热；窗口出来即渲染。
//   5. 播放用系统 AVPlayer（硬解、HLS 原生支持），进度每 5s 上报 /Sessions/Playing/Progress。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - 常量

let MFClientName = "MoonfinFast"
let MFClientVersion = "1.0.0"
let MFDeviceIdKey = "moonfinfast.deviceId"
let MFSessionKey = "moonfinfast.session"

func mfDeviceId() -> String {
    if let id = UserDefaults.standard.string(forKey: MFDeviceIdKey), !id.isEmpty { return id }
    let id = UUID().uuidString
    UserDefaults.standard.set(id, forKey: MFDeviceIdKey)
    return id
}

func mfHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 0x100000001b3
    }
    return String(h, radix: 16)
}

func mfNormalizeBase(_ url: URL) -> String {
    var s = url.absoluteString
    while s.hasSuffix("/") { s.removeLast() }
    return s
}

func mfAuthHeader(token: String?) -> String {
    var h = "MediaBrowser Client=\"\(MFClientName)\", Device=\"Mac\", DeviceId=\"\(mfDeviceId())\", Version=\"\(MFClientVersion)\""
    if let token, !token.isEmpty { h += ", Token=\"\(token)\"" }
    return h
}

// MARK: - 错误

enum MFError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .badURL(let s): return "地址无效：\(s)"
        case .http(let code, let body): return "HTTP \(code) \(body)"
        case .decoding(let s): return "解析失败：\(s)"
        }
    }
}

// MARK: - 会话

struct MFSession: Codable, Equatable {
    var serverURL: String
    var serverName: String
    var serverId: String
    var userId: String
    var userName: String
    var token: String
}

// MARK: - 媒体条目

struct MFItem: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var type: String
    var collectionType: String?
    var seriesId: String?
    var seriesName: String?
    var parentIndexNumber: Int?
    var indexNumber: Int?
    var productionYear: Int?
    var overview: String?
    var runtimeTicks: Int64?
    var positionTicks: Int64?
    var playedPercentage: Double?
    var played: Bool?
    var primaryTag: String?
    var backdropTag: String?
    var thumbTag: String?
    var parentThumbItemId: String?
    var parentThumbTag: String?
    var communityRating: Double?
    var container: String?

    init?(json: [String: Any]) {
        guard let id = json["Id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        self.name = (json["Name"] as? String) ?? ""
        self.type = (json["Type"] as? String) ?? ""
        self.collectionType = json["CollectionType"] as? String
        self.seriesId = json["SeriesId"] as? String
        self.seriesName = json["SeriesName"] as? String
        self.parentIndexNumber = (json["ParentIndexNumber"] as? NSNumber)?.intValue
        self.indexNumber = (json["IndexNumber"] as? NSNumber)?.intValue
        self.productionYear = (json["ProductionYear"] as? NSNumber)?.intValue
        self.overview = json["Overview"] as? String
        self.runtimeTicks = (json["RunTimeTicks"] as? NSNumber)?.int64Value
        let ud = json["UserData"] as? [String: Any]
        self.positionTicks = (ud?["PlaybackPositionTicks"] as? NSNumber)?.int64Value
        self.playedPercentage = (ud?["PlayedPercentage"] as? NSNumber)?.doubleValue
        self.played = ud?["Played"] as? Bool
        let tags = json["ImageTags"] as? [String: Any]
        self.primaryTag = tags?["Primary"] as? String
        self.backdropTag = (json["BackdropImageTags"] as? [Any])?.first as? String
        self.thumbTag = tags?["Thumb"] as? String
        self.parentThumbItemId = json["ParentThumbItemId"] as? String
        self.parentThumbTag = json["ParentThumbImageTag"] as? String
        self.communityRating = (json["CommunityRating"] as? NSNumber)?.doubleValue
        self.container = json["Container"] as? String
    }
}

struct MFHomeRow: Codable, Identifiable {
    var id: String
    var title: String
    var items: [MFItem]
}

// MARK: - Jellyfin 客户端

final class MFClient {
    let baseURL: URL
    let session: MFSession
    private let http: URLSession

    init(baseURL: URL, session: MFSession) {
        self.baseURL = baseURL
        self.session = session
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        self.http = URLSession(configuration: cfg)
    }

    func endpoint(_ path: String, query: [String: String] = [:]) -> URL? {
        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + path
        if !query.isEmpty {
            comp.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comp.url
    }

    func request(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil) async throws -> Any {
        guard let url = endpoint(path, query: query) else { throw MFError.badURL(path) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(mfAuthHeader(token: session.token), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await http.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else { throw MFError.http(-1, "无响应") }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw MFError.http(httpResp.statusCode, String(data: data.prefix(300), encoding: .utf8) ?? "")
        }
        if data.isEmpty { return [String: Any]() }
        return try JSONSerialization.jsonObject(with: data)
    }

    static func publicInfo(baseURL: URL) async throws -> [String: Any] {
        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw MFError.badURL(baseURL.absoluteString) }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + "/System/Info/Public"
        guard let url = comp.url else { throw MFError.badURL(baseURL.absoluteString) }
        var req = URLRequest(url: url)
        req.setValue(mfAuthHeader(token: nil), forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            throw MFError.http((resp as? HTTPURLResponse)?.statusCode ?? -1, "")
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func login(baseURL: URL, username: String, password: String) async throws -> MFSession {
        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw MFError.badURL(baseURL.absoluteString) }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + "/Users/AuthenticateByName"
        guard let url = comp.url else { throw MFError.badURL(baseURL.absoluteString) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(mfAuthHeader(token: nil), forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else { throw MFError.http(-1, "无响应") }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw MFError.http(httpResp.statusCode, String(data: data.prefix(300), encoding: .utf8) ?? "")
        }
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = j["AccessToken"] as? String,
              let user = j["User"] as? [String: Any],
              let userId = user["Id"] as? String else {
            throw MFError.decoding("登录响应缺少 AccessToken / User")
        }
        let userName = (user["Name"] as? String) ?? username
        let serverId = (j["ServerId"] as? String) ?? ""
        var serverName = baseURL.host ?? baseURL.absoluteString
        if let info = try? await publicInfo(baseURL: baseURL), let n = info["ServerName"] as? String, !n.isEmpty {
            serverName = n
        }
        return MFSession(serverURL: mfNormalizeBase(baseURL), serverName: serverName, serverId: serverId,
                         userId: userId, userName: userName, token: token)
    }

    private func items(from any: Any) -> [MFItem] {
        if let dict = any as? [String: Any], let arr = dict["Items"] as? [[String: Any]] {
            return arr.compactMap { MFItem(json: $0) }
        }
        if let arr = any as? [[String: Any]] {
            return arr.compactMap { MFItem(json: $0) }
        }
        return []
    }

    // MARK: 首页数据

    func views() async throws -> [MFItem] {
        items(from: try await request("GET", "/Users/\(session.userId)/Views"))
    }

    func resume(limit: Int = 20) async throws -> [MFItem] {
        let q = ["UserId": session.userId, "Limit": "\(limit)", "MediaTypes": "Video",
                 "Fields": "Overview,ProductionYear", "EnableImageTypes": "Primary,Thumb,Backdrop", "ImageTypeLimit": "1"]
        return items(from: try await request("GET", "/Users/\(session.userId)/Items/Resume", query: q))
    }

    func nextUp(limit: Int = 20) async throws -> [MFItem] {
        let q = ["UserId": session.userId, "Limit": "\(limit)", "Fields": "Overview,ProductionYear",
                 "EnableImageTypes": "Primary,Thumb,Backdrop", "ImageTypeLimit": "1"]
        return items(from: try await request("GET", "/Shows/NextUp", query: q))
    }

    func latest(parentId: String, limit: Int = 20) async throws -> [MFItem] {
        let q = ["UserId": session.userId, "ParentId": parentId, "Limit": "\(limit)", "Fields": "Overview,ProductionYear",
                 "EnableImageTypes": "Primary,Thumb,Backdrop", "ImageTypeLimit": "1"]
        do {
            return items(from: try await request("GET", "/Items/Latest", query: q))
        } catch MFError.http(let code, _) where code == 404 {
            // Emby 4.x 没有 /Items/Latest，最新条目在 /Users/{id}/Items/Latest
            return items(from: try await request("GET", "/Users/\(session.userId)/Items/Latest", query: q))
        }
    }

    func items(parentId: String? = nil, includeTypes: String? = nil, searchTerm: String? = nil,
               sortBy: String = "SortName", sortDescending: Bool = false, limit: Int = 60,
               recursive: Bool = true) async throws -> [MFItem] {
        var q: [String: String] = [
            "UserId": session.userId,
            "Limit": "\(limit)",
            "Recursive": recursive ? "true" : "false",
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Backdrop,Thumb",
            "ImageTypeLimit": "1",
            "SortBy": sortBy,
            "SortOrder": sortDescending ? "Descending" : "Ascending",
            "IncludeItemTypes": includeTypes ?? "Movie,Series"
        ]
        if let parentId, !parentId.isEmpty { q["ParentId"] = parentId }
        if let searchTerm, !searchTerm.isEmpty { q["SearchTerm"] = searchTerm }
        return items(from: try await request("GET", "/Users/\(session.userId)/Items", query: q))
    }

    func item(id: String) async throws -> MFItem? {
        let any = try await request("GET", "/Users/\(session.userId)/Items/\(id)")
        if let d = any as? [String: Any] { return MFItem(json: d) }
        return nil
    }

    func seasons(seriesId: String) async throws -> [MFItem] {
        let q = ["UserId": session.userId, "Fields": "Overview,ProductionYear",
                 "EnableImageTypes": "Primary,Backdrop", "ImageTypeLimit": "1"]
        return items(from: try await request("GET", "/Shows/\(seriesId)/Seasons", query: q))
    }

    func episodes(seriesId: String, seasonId: String) async throws -> [MFItem] {
        let q = ["UserId": session.userId, "SeasonId": seasonId, "Fields": "Overview,ProductionYear",
                 "EnableImageTypes": "Primary,Thumb,Backdrop", "ImageTypeLimit": "1", "SortBy": "IndexNumber"]
        return items(from: try await request("GET", "/Shows/\(seriesId)/Episodes", query: q))
    }

    // MARK: 图片

    func imageURL(itemId: String, type: String, tag: String? = nil, maxWidth: Int? = nil, maxHeight: Int? = nil) -> URL? {
        var q: [String: String] = ["quality": "90", "api_key": session.token]
        if let tag, !tag.isEmpty { q["tag"] = tag }
        if let maxWidth { q["maxWidth"] = "\(maxWidth)" }
        if let maxHeight { q["maxHeight"] = "\(maxHeight)" }
        return endpoint("/Items/\(itemId)/Images/\(type)", query: q)
    }

    // MARK: 播放

    func playbackInfo(itemId: String) async throws -> [String: Any] {
        let profile: [String: Any] = [
            "Name": "MoonfinFast",
            "MaxStreamingBitrate": 120_000_000,
            "DirectPlayProfiles": [
                ["Container": "mp4,m4v,mov", "Type": "Video",
                 "VideoCodec": "h264,hevc", "AudioCodec": "aac,ac3,eac3,mp3,alac,flac"]
            ],
            "TranscodingProfiles": [
                ["Container": "ts", "Type": "Video", "Protocol": "hls", "VideoCodec": "h264",
                 "AudioCodec": "aac", "Context": "Streaming", "MaxAudioChannels": "2"]
            ],
            "SubtitleProfiles": [
                ["Format": "vtt", "Method": "External"]
            ]
        ]
        let body: [String: Any] = ["UserId": session.userId, "DeviceProfile": profile, "AutoOpenLiveStream": true]
        let any = try await request("POST", "/Items/\(itemId)/PlaybackInfo", query: ["UserId": session.userId], body: body)
        return any as? [String: Any] ?? [:]
    }

    func directStreamURL(itemId: String, mediaSourceId: String, playSessionId: String) -> URL? {
        let q = ["Static": "true", "MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId, "api_key": session.token]
        return endpoint("/Videos/\(itemId)/stream", query: q)
    }

    func hlsURL(itemId: String, mediaSourceId: String, playSessionId: String) -> URL? {
        let q = ["MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId, "api_key": session.token,
                 "VideoCodec": "h264", "AudioCodec": "aac", "SegmentContainer": "ts", "MinSegments": "1",
                 "BreakOnNonKeyFrames": "True"]
        return endpoint("/Videos/\(itemId)/master.m3u8", query: q)
    }

    func playbackURL(itemId: String, mediaSourceId: String, container: String, supportsDirectPlay: Bool,
                     transcodingURL: String?, playSessionId: String) -> URL? {
        let c = container.lowercased()
        let directContainer = c.contains("mp4") || c.contains("m4v") || c.contains("mov")
        if supportsDirectPlay && directContainer,
           let u = directStreamURL(itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId) {
            return u
        }
        if let t = transcodingURL, !t.isEmpty {
            var s = t
            if !s.contains("api_key=") {
                s += (s.contains("?") ? "&" : "?") + "api_key=\(session.token)"
            }
            if s.hasPrefix("http://") || s.hasPrefix("https://") { return URL(string: s) }
            return URL(string: mfNormalizeBase(baseURL) + (s.hasPrefix("/") ? s : "/" + s))
        }
        if directContainer, let u = directStreamURL(itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId) {
            return u
        }
        return hlsURL(itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId)
    }

    func reportStart(itemId: String, mediaSourceId: String, playSessionId: String, positionTicks: Int64) async {
        let body: [String: Any] = [
            "ItemId": itemId, "MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks, "IsPaused": false, "IsMuted": false, "CanSeek": true,
            "PlayMethod": "DirectPlay", "RepeatMode": "RepeatNone"
        ]
        _ = try? await request("POST", "/Sessions/Playing", body: body)
    }

    func reportProgress(itemId: String, mediaSourceId: String, playSessionId: String, positionTicks: Int64, isPaused: Bool) async {
        let body: [String: Any] = [
            "ItemId": itemId, "MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks, "IsPaused": isPaused, "IsMuted": false, "CanSeek": true,
            "PlayMethod": "DirectPlay", "EventName": "TimeUpdate"
        ]
        _ = try? await request("POST", "/Sessions/Playing/Progress", body: body)
    }

    func reportStopped(itemId: String, mediaSourceId: String, playSessionId: String, positionTicks: Int64) async {
        let body: [String: Any] = [
            "ItemId": itemId, "MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks
        ]
        _ = try? await request("POST", "/Sessions/Playing/Stopped", body: body)
    }
}

// MARK: - 磁盘缓存

final class MFCache {
    static let shared = MFCache()
    private let fm = FileManager.default
    let root: URL

    private init() {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        root = base.appendingPathComponent("io.moonfin.fast", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func homeFile(_ session: MFSession) -> URL {
        root.appendingPathComponent("home_\(session.serverId)_\(session.userId).json")
    }

    func loadHome(session: MFSession) -> [MFHomeRow]? {
        guard let data = try? Data(contentsOf: homeFile(session)) else { return nil }
        return try? JSONDecoder().decode([MFHomeRow].self, from: data)
    }

    func saveHome(_ rows: [MFHomeRow], session: MFSession) {
        guard let data = try? JSONEncoder().encode(rows) else { return }
        try? data.write(to: homeFile(session), options: .atomic)
    }

    func clear(session: MFSession) {
        try? fm.removeItem(at: homeFile(session))
    }
}

// MARK: - SwiftUI 应用

#if canImport(SwiftUI)

import SwiftUI
import AppKit
import AVFoundation
import AVKit
import ImageIO
import Network

func mfDownsample(_ data: Data, maxPixel: Int) -> NSImage? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width), height: CGFloat(cg.height)))
}

final class MFImageCache {
    static let shared = MFImageCache()
    private let mem = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private let dir: URL
    private let http: URLSession

    private init() {
        dir = MFCache.shared.root.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        http = URLSession(configuration: cfg)
    }

    func image(for url: URL?, maxPixel: Int) async -> NSImage? {
        guard let url else { return nil }
        let keyString = "\(url.absoluteString)|\(maxPixel)"
        let key = keyString as NSString
        if let hit = mem.object(forKey: key) { return hit }
        let file = dir.appendingPathComponent(mfHash(keyString) + ".img")
        if let data = try? Data(contentsOf: file), let img = mfDownsample(data, maxPixel: maxPixel) {
            mem.setObject(img, forKey: key)
            return img
        }
        lock.lock()
        if let t = inflight[keyString] {
            lock.unlock()
            return await t.value
        }
        let http = self.http
        let task = Task<NSImage?, Never> { () -> NSImage? in
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            guard let (data, resp) = try? await http.data(for: req),
                  let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { return nil }
            try? data.write(to: file, options: .atomic)
            return mfDownsample(data, maxPixel: maxPixel)
        }
        inflight[keyString] = task
        lock.unlock()
        let img = await task.value
        lock.lock()
        inflight.removeValue(forKey: keyString)
        lock.unlock()
        if let img { mem.setObject(img, forKey: key) }
        return img
    }
}

// MARK: 状态

struct MFRowResult {
    let id: String
    let title: String
    let items: [MFItem]
}

struct MFRowSpec {
    let id: String
    let title: String
    let load: () async -> [MFItem]
}

struct MFPlaybackRequest: Identifiable {
    let id = UUID()
    let item: MFItem
    let url: URL
    let mediaSourceId: String
    let playSessionId: String
    // true = url 是服务端直连流（mkv 等 AVPlayer 不认的容器），由本机 ffmpeg -c copy 转封成 HLS 再喂 AVPlayer
    let localRemux: Bool
}

@MainActor
final class MFAppState: ObservableObject {
    @Published var session: MFSession?
    @Published var rows: [MFHomeRow] = []
    @Published var libraries: [MFItem] = []
    @Published var isLoading = false
    @Published var errorText: String?
    @Published var searchResults: [MFItem] = []
    @Published var searching = false
    @Published var detail: MFItem?
    @Published var playback: MFPlaybackRequest?
    @Published var firstPaintMs: Int = -1
    @Published var refreshMs: Int = -1

    let launchUptime = ProcessInfo.processInfo.systemUptime
    var client: MFClient?

    init() {
        if let data = UserDefaults.standard.data(forKey: MFSessionKey),
           let s = try? JSONDecoder().decode(MFSession.self, from: data),
           let url = URL(string: s.serverURL) {
            session = s
            client = MFClient(baseURL: url, session: s)
            if let cached = MFCache.shared.loadHome(session: s) {
                rows = cached
                firstPaintMs = Int((ProcessInfo.processInfo.systemUptime - launchUptime) * 1000)
            }
        }
        Task { await self.refresh() }
    }

    func login(server: String, username: String, password: String) async throws {
        var s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s) else { throw MFError.badURL(s) }
        let newSession = try await MFClient.login(baseURL: url, username: username, password: password)
        if let data = try? JSONEncoder().encode(newSession) {
            UserDefaults.standard.set(data, forKey: MFSessionKey)
        }
        session = newSession
        client = MFClient(baseURL: url, session: newSession)
        rows = []
        libraries = []
        firstPaintMs = -1
        refreshMs = -1
        await refresh()
    }

    func logout() {
        if let s = session { MFCache.shared.clear(session: s) }
        UserDefaults.standard.removeObject(forKey: MFSessionKey)
        session = nil
        client = nil
        rows = []
        libraries = []
        searchResults = []
        detail = nil
        playback = nil
        errorText = nil
    }

    private func applyRow(_ r: MFRowResult) {
        let row = MFHomeRow(id: r.id, title: r.title, items: r.items)
        if let i = rows.firstIndex(where: { $0.id == row.id }) {
            rows[i] = row
        } else {
            rows.append(row)
        }
        if firstPaintMs < 0 {
            firstPaintMs = Int((ProcessInfo.processInfo.systemUptime - launchUptime) * 1000)
        }
    }

    func refresh() async {
        guard let client = self.client, let session = self.session else { return }
        if isLoading { return }
        isLoading = true
        errorText = nil
        let t0 = ProcessInfo.processInfo.systemUptime

        do {
            libraries = try await client.views()
        } catch {
            errorText = "连接失败：\(error.localizedDescription)"
            isLoading = false
            return
        }

        var specs: [MFRowSpec] = []
        specs.append(MFRowSpec(id: "resume", title: "继续观看") { (try? await client.resume(limit: 20)) ?? [] })
        specs.append(MFRowSpec(id: "nextup", title: "接下来") { (try? await client.nextUp(limit: 20)) ?? [] })
        let libs = libraries.filter {
            let ct = ($0.collectionType ?? "").lowercased()
            return ct == "movies" || ct == "tvshows"
        }.prefix(4)
        for lib in libs {
            specs.append(MFRowSpec(id: "latest-\(lib.id)", title: "最新 · \(lib.name)") {
                (try? await client.latest(parentId: lib.id, limit: 20)) ?? []
            })
        }

        await withTaskGroup(of: MFRowResult?.self) { group in
            var it = specs.makeIterator()
            var active = 0
            while let spec = it.next() {
                if active >= 6 {
                    if let outer = await group.next(), let r = outer {
                        await MainActor.run { self.applyRow(r) }
                    }
                    active -= 1
                }
                group.addTask {
                    let items = await spec.load()
                    if items.isEmpty { return nil }
                    return MFRowResult(id: spec.id, title: spec.title, items: items)
                }
                active += 1
            }
            while active > 0 {
                if let outer = await group.next(), let r = outer {
                    await MainActor.run { self.applyRow(r) }
                }
                active -= 1
            }
        }

        refreshMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
        MFCache.shared.saveHome(rows, session: session)
        isLoading = false
    }

    func search(_ term: String) async {
        guard let client = self.client else { return }
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { searchResults = []; return }
        searching = true
        defer { searching = false }
        do {
            searchResults = try await client.items(searchTerm: t, limit: 60)
        } catch {
            searchResults = []
        }
    }

    func open(_ item: MFItem) {
        detail = item
    }

    func imageURL(for item: MFItem, type: String, maxWidth: Int? = 320) -> URL? {
        guard let client = self.client else { return nil }
        switch type {
        case "Backdrop":
            if let tag = item.backdropTag {
                return client.imageURL(itemId: item.id, type: "Backdrop", tag: tag, maxWidth: 1200)
            }
            if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
                return client.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: 600)
            }
            return client.imageURL(itemId: item.id, type: "Backdrop", maxWidth: 1200)
        case "Thumb":
            if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
                return client.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: maxWidth)
            }
            return client.imageURL(itemId: item.id, type: "Thumb", tag: item.thumbTag, maxWidth: maxWidth)
        default:
            return client.imageURL(itemId: item.id, type: type, tag: item.primaryTag, maxWidth: maxWidth)
        }
    }

    func cardImageURL(for item: MFItem) -> URL? {
        if item.primaryTag != nil { return imageURL(for: item, type: "Primary", maxWidth: 320) }
        if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
            return client?.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: 400)
        }
        return imageURL(for: item, type: "Primary", maxWidth: 320)
    }

    func startPlayback(_ item: MFItem) async {
        guard let client = self.client else { return }
        let playSessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var mediaSourceId = item.id
        var container = item.container ?? ""
        var transcodingURL: String? = nil
        var supportsDirectPlay = (item.container ?? "").lowercased().contains("mp4")
        if let info = try? await client.playbackInfo(itemId: item.id),
           let sources = info["MediaSources"] as? [[String: Any]],
           let first = sources.first {
            if let sid = first["Id"] as? String { mediaSourceId = sid }
            if let c = first["Container"] as? String { container = c }
            transcodingURL = first["TranscodingUrl"] as? String
            if let sp = first["SupportsDirectPlay"] as? Bool { supportsDirectPlay = sp }
        }
        guard let url = client.playbackURL(itemId: item.id, mediaSourceId: mediaSourceId, container: container,
                                           supportsDirectPlay: supportsDirectPlay, transcodingURL: transcodingURL,
                                           playSessionId: playSessionId) else {
            errorText = "无法构造播放地址"
            return
        }
        // 服务端转码/封装被关（TranscodingUrl 为空）且容器 AVPlayer 不认（mkv 等）→ 走本地 ffmpeg 转封装
        let c = container.lowercased()
        let directContainer = c.contains("mp4") || c.contains("m4v") || c.contains("mov")
        if transcodingURL == nil, !directContainer,
           let direct = client.directStreamURL(itemId: item.id, mediaSourceId: mediaSourceId, playSessionId: playSessionId) {
            playback = MFPlaybackRequest(item: item, url: direct, mediaSourceId: mediaSourceId,
                                         playSessionId: playSessionId, localRemux: true)
            return
        }
        playback = MFPlaybackRequest(item: item, url: url, mediaSourceId: mediaSourceId,
                                     playSessionId: playSessionId, localRemux: false)
    }

    func reportStart(_ req: MFPlaybackRequest, positionSeconds: Double) async {
        guard let client = self.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStart(itemId: req.item.id, mediaSourceId: req.mediaSourceId,
                                 playSessionId: req.playSessionId, positionTicks: ticks)
    }

    func reportProgress(_ req: MFPlaybackRequest, positionSeconds: Double, isPaused: Bool) async {
        guard let client = self.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportProgress(itemId: req.item.id, mediaSourceId: req.mediaSourceId,
                                    playSessionId: req.playSessionId, positionTicks: ticks, isPaused: isPaused)
    }

    func reportStopped(_ req: MFPlaybackRequest, positionSeconds: Double) async {
        guard let client = self.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStopped(itemId: req.item.id, mediaSourceId: req.mediaSourceId,
                                   playSessionId: req.playSessionId, positionTicks: ticks)
    }
}

// MARK: 视图

struct MFRemoteImage: View {
    let url: URL?
    var maxPixel: Int = 360
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.06))
            if let image = self.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .clipped()
        .task(id: url?.absoluteString) {
            let u = self.url
            let mp = self.maxPixel
            guard let u = u else {
                await MainActor.run { self.image = nil }
                return
            }
            let img = await MFImageCache.shared.image(for: u, maxPixel: mp)
            await MainActor.run { self.image = img }
        }
    }
}

struct MFCard: View {
    @EnvironmentObject var state: MFAppState
    let item: MFItem
    @State private var hover = false

    var body: some View {
        Button {
            self.state.open(item)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomLeading) {
                    MFRemoteImage(url: state.cardImageURL(for: item), maxPixel: 360)
                        .frame(width: 176, height: 264)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    if let p = item.playedPercentage, p > 0, p < 100 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Color.black.opacity(0.45))
                                Rectangle().fill(Color.accentColor)
                                    .frame(width: geo.size.width * CGFloat(p / 100.0))
                            }
                        }
                        .frame(height: 4)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(hover ? 0.55 : 0), lineWidth: 2)
                )
                Text(item.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .frame(width: 176, alignment: .leading)
                Text(cardSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 176, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in self.hover = hovering }
    }

    private var cardSubtitle: String {
        if item.type == "Episode" {
            return String(format: "S%02dE%02d", item.parentIndexNumber ?? 0, item.indexNumber ?? 0)
        }
        if let y = item.productionYear, y > 0 { return String(y) }
        return item.type
    }
}

struct MFRowView: View {
    let row: MFHomeRow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(row.title)
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 24)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(row.items) { item in
                        MFCard(item: item)
                    }
                }
                .padding(.horizontal, 24)
            }
        }
    }
}

struct MFSearchGrid: View {
    let title: String
    let items: [MFItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 24)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 176), spacing: 14, alignment: .top)],
                      alignment: .leading, spacing: 18) {
                ForEach(items) { item in
                    MFCard(item: item)
                }
            }
            .padding(.horizontal, 24)
        }
    }
}

struct MFEpisodeRow: View {
    @EnvironmentObject var state: MFAppState
    let item: MFItem

    var body: some View {
        HStack(spacing: 12) {
            MFRemoteImage(url: state.cardImageURL(for: item), maxPixel: 220)
                .frame(width: 120, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "S%02dE%02d · %@", item.parentIndexNumber ?? 0, item.indexNumber ?? 0, item.name))
                    .font(.system(size: 13, weight: .semibold))
                if let o = item.overview, !o.isEmpty {
                    Text(o).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            Button("播放") {
                Task { await self.state.startPlayback(item) }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
    }
}

struct MFDetailView: View {
    @EnvironmentObject var state: MFAppState
    let item: MFItem
    @Environment(\.dismiss) private var dismiss

    @State private var seasons: [MFItem] = []
    @State private var episodes: [MFItem] = []
    @State private var selectedSeason: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MFRemoteImage(url: state.imageURL(for: item, type: "Backdrop"), maxPixel: 1400)
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                HStack(alignment: .top, spacing: 18) {
                    MFRemoteImage(url: state.cardImageURL(for: item), maxPixel: 480)
                        .frame(width: 200, height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(item.name)
                            .font(.system(size: 30, weight: .heavy))
                        if let meta = metaLine {
                            Text(meta).foregroundStyle(.secondary)
                        }
                        if let overview = item.overview, !overview.isEmpty {
                            Text(overview).font(.system(size: 13)).lineLimit(10)
                        }
                        HStack(spacing: 10) {
                            Button {
                                Task { await self.state.startPlayback(item) }
                            } label: {
                                Label("播放", systemImage: "play.fill")
                            }
                            .controlSize(.large)
                            Button("关闭") { self.dismiss() }
                        }
                    }
                }
                if !seasons.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(seasons) { s in
                                Button {
                                    Task { await self.selectSeason(s.id) }
                                } label: {
                                    Text(s.name)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 8)
                                            .fill(selectedSeason == s.id ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if !episodes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(episodes) { ep in
                            MFEpisodeRow(item: ep)
                        }
                    }
                }
            }
            .padding(24)
        }
        .frame(minWidth: 860, minHeight: 620)
        .background(Color(red: 0.06, green: 0.06, blue: 0.08))
        .preferredColorScheme(.dark)
        .task { await self.loadDetails() }
        .sheet(item: $state.playback) { req in
            MFPlayerView(request: req)
                .environmentObject(self.state)
        }
    }

    private var metaLine: String? {
        var parts: [String] = []
        if let y = item.productionYear, y > 0 { parts.append(String(y)) }
        if let r = item.communityRating, r > 0 { parts.append(String(format: "★ %.1f", r)) }
        if item.type == "Series" { parts.append("剧集") }
        if let t = item.runtimeTicks, t > 0 { parts.append("\(Int(Double(t) / 600_000_000.0)) 分钟") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func loadDetails() async {
        guard let client = state.client else { return }
        if item.type == "Series" {
            if let list = try? await client.seasons(seriesId: item.id) {
                seasons = list
                if let first = list.first {
                    selectedSeason = first.id
                    if let eps = try? await client.episodes(seriesId: item.id, seasonId: first.id) {
                        episodes = eps
                    }
                }
            }
        } else if item.type == "Season", let sid = item.seriesId {
            if let eps = try? await client.episodes(seriesId: sid, seasonId: item.id) {
                episodes = eps
            }
        }
    }

    private func selectSeason(_ seasonId: String) async {
        guard let client = state.client else { return }
        selectedSeason = seasonId
        let sid = item.seriesId ?? item.id
        if let eps = try? await client.episodes(seriesId: sid, seasonId: seasonId) {
            episodes = eps
        }
    }
}

// MARK: - 本地 HLS 转封装
// 该 Emby 账号关了服务端转码/封装（EnableVideoPlaybackTranscoding / EnablePlaybackRemuxing = false），
// HLS 请求会 400 "User does not have video remuxing permission"。原版 Moonfin 靠自带 libmpv 本地解 mkv；
// 这里用 ffmpeg -c copy（不重编码）把直连流封成 event HLS，由本机 127.0.0.1 临时 HTTP 服务喂给 AVPlayer。

enum MFRemuxError: LocalizedError {
    case ffmpegMissing
    case serverStartFailed
    case badURL

    var errorDescription: String? {
        switch self {
        case .ffmpegMissing: return "未找到 /opt/homebrew/bin/ffmpeg（brew install ffmpeg）"
        case .serverStartFailed: return "本地 HLS 服务启动失败"
        case .badURL: return "直连地址无效"
        }
    }
}

final class MFLocalFileServer {
    private let dir: URL
    private let queue = DispatchQueue(label: "io.moonfin.fast.localserver")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(dir: URL) { self.dir = dir }

    func start() throws {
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
            throw MFRemuxError.serverStartFailed
        }
        port = p
        listener = l
    }

    func stop() {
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

final class MFLocalRemux {
    private let startSeconds: Double
    private var dir: URL?
    private var process: Process?
    private var server: MFLocalFileServer?

    init(startSeconds: Double) { self.startSeconds = startSeconds }

    // Emby 的直连流会 302 到 CDN 域名（如 hxdcf.hxdemby.com）；ffmpeg 自己跟 302 后 Range 会错乱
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

    func start(sourceURL: URL) async throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") else { throw MFRemuxError.ffmpegMissing }
        let finalURL = await resolveRedirect(sourceURL)
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.moonfin.fast/remux", isDirectory: true)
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

        let srv = MFLocalFileServer(dir: d)
        try srv.start()
        server = srv
        guard let url = URL(string: "http://127.0.0.1:\(srv.port)/index.m3u8") else { throw MFRemuxError.badURL }
        return url
    }

    func waitReady(timeout: TimeInterval = 30) async -> Bool {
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

    func stop() {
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

struct MFPlayerView: View {
    @EnvironmentObject var state: MFAppState
    let request: MFPlaybackRequest
    @Environment(\.dismiss) private var dismiss

    @State private var player = AVPlayer()
    @State private var timer: Timer?
    @State private var started = false
    @State private var remux: MFLocalRemux?
    @State private var preparing = false
    @State private var errorText: String?
    @State private var reportOffset: Double = 0
    @State private var lastPosition: Double = 0
    @State private var timeObserver: Any?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VideoPlayer(player: player)
                    .onAppear { self.start() }
                    .onDisappear { self.stop() }
                if preparing {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("本地转封装中（-c copy，无重编码）…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.6)))
                }
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(.red)
                        .padding(16)
                }
            }
            HStack(spacing: 12) {
                Text(request.item.name)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("关闭") {
                    self.stop()
                    self.dismiss()
                }
            }
            .padding(12)
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func start() {
        guard !started else { return }
        started = true
        let startSeconds = Double(request.item.positionTicks ?? 0) / 10_000_000.0
        if request.localRemux {
            preparing = true
            let r = MFLocalRemux(startSeconds: startSeconds)
            remux = r
            Task {
                do {
                    let playlist = try await r.start(sourceURL: request.url)
                    let ok = await r.waitReady(timeout: 30)
                    if !ok {
                        await MainActor.run {
                            self.preparing = false
                            self.errorText = "ffmpeg 转封装失败（检查 /opt/homebrew/bin/ffmpeg 与直连流）"
                        }
                        return
                    }
                    await MainActor.run {
                        self.preparing = false
                        self.beginPlayback(url: playlist, seekSeconds: 0, offset: startSeconds, liveEvent: true)
                    }
                } catch {
                    await MainActor.run {
                        self.preparing = false
                        self.errorText = "本地转封装启动失败: \(error.localizedDescription)"
                    }
                }
            }
        } else {
            beginPlayback(url: request.url, seekSeconds: startSeconds, offset: 0, liveEvent: false)
        }
    }

    private func beginPlayback(url: URL, seekSeconds: Double, offset: Double, liveEvent: Bool) {
        reportOffset = offset
        lastPosition = 0
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        player.play()
        // sheet 被上层一起关掉时 currentTime 可能已归零，持续记录最后已知位置，stop() 取 max
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { t in
            let s = t.seconds
            if s.isFinite && s > self.lastPosition { self.lastPosition = s }
        }
        if seekSeconds > 5 {
            player.seek(to: CMTime(seconds: seekSeconds, preferredTimescale: 600))
        }
        if liveEvent {
            // EVENT 型 HLS（未 ENDLIST）AVPlayer 会贴到已生成的最新边缘，ready 后拉回开头（= 续播点）
            Task {
                for _ in 0..<160 {
                    let st = await MainActor.run { item.status }
                    if st != .unknown { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                await MainActor.run {
                    if item.status == .readyToPlay {
                        self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.player.play()
                    } else if item.status == .failed {
                        self.errorText = "播放失败: \(item.error?.localizedDescription ?? "unknown")"
                    }
                }
            }
        }
        Task { await state.reportStart(request, positionSeconds: offset + seekSeconds) }
        let req = request
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            let pos = self.player.currentTime().seconds
            if pos.isFinite && pos > self.lastPosition { self.lastPosition = pos }
            let paused = self.player.timeControlStatus == .paused
            Task { await self.state.reportProgress(req, positionSeconds: self.reportOffset + pos, isPaused: paused) }
        }
    }

    private func stop() {
        guard started else { return }
        started = false
        timer?.invalidate()
        timer = nil
        if let o = timeObserver {
            player.removeTimeObserver(o)
            timeObserver = nil
        }
        let ct = player.currentTime().seconds
        let pos = max(ct.isFinite ? ct : 0, lastPosition)
        player.pause()
        remux?.stop()
        remux = nil
        var absolute = reportOffset + pos
        // 起播失败（pos=0）时不要把续播点清成 0，保留原进度
        if absolute < 1, let pt = request.item.positionTicks, pt > 0 {
            absolute = Double(pt) / 10_000_000.0
        }
        Task { await state.reportStopped(request, positionSeconds: absolute) }
    }
}

struct MFLoginView: View {
    @EnvironmentObject var state: MFAppState
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Moonfin Fast")
                .font(.system(size: 38, weight: .heavy, design: .rounded))
            Text("原生 macOS 客户端 · SwiftUI + URLSession(HTTP/2) + AVPlayer")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                TextField("服务器地址，如 http://192.168.1.10:8096", text: $server)
                    .textFieldStyle(.roundedBorder)
                TextField("用户名", text: $username)
                    .textFieldStyle(.roundedBorder)
                SecureField("密码", text: $password)
                    .textFieldStyle(.roundedBorder)
            }
            .frame(width: 380)
            Button {
                Task { await self.connect() }
            } label: {
                Text(busy ? "连接中…" : "连接")
                    .frame(width: 380)
            }
            .controlSize(.large)
            .disabled(busy || server.isEmpty || username.isEmpty)
            if let error = self.error {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.system(size: 12))
                    .frame(width: 380)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        .preferredColorScheme(.dark)
    }

    private func connect() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await state.login(server: server, username: username, password: password)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct MFHomeView: View {
    @EnvironmentObject var state: MFAppState
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.2)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if !state.searchResults.isEmpty {
                        MFSearchGrid(title: "搜索：\(query)", items: state.searchResults)
                    }
                    if state.rows.isEmpty {
                        VStack(spacing: 12) {
                            if state.isLoading {
                                ProgressView()
                                Text("正在并行加载首页…").foregroundStyle(.secondary)
                            } else if let err = state.errorText {
                                Text(err).foregroundStyle(.red)
                                Button("重试") { Task { await self.state.refresh() } }
                            } else {
                                Text("暂无内容").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 120)
                    }
                    ForEach(state.rows) { row in
                        MFRowView(row: row)
                    }
                }
                .padding(.vertical, 20)
            }
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.08))
        .preferredColorScheme(.dark)
        .sheet(item: $state.detail) { item in
            MFDetailView(item: item)
                .environmentObject(self.state)
        }
        .task {
            if self.state.rows.isEmpty && !self.state.isLoading {
                await self.state.refresh()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Moonfin Fast")
                .font(.system(size: 17, weight: .heavy, design: .rounded))
            if let s = state.session {
                Text(s.serverName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if state.firstPaintMs >= 0 {
                Text("首屏 \(state.firstPaintMs) ms")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.green)
            }
            if state.refreshMs >= 0 {
                Text("刷新 \(state.refreshMs) ms")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            TextField("搜索电影 / 剧集", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onSubmit {
                    Task { await self.state.search(self.query) }
                }
            if state.searching {
                ProgressView().controlSize(.small)
            }
            Button("刷新") {
                Task { await self.state.refresh() }
            }
            Button("退出") {
                self.state.logout()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }
}

struct MFRootView: View {
    @EnvironmentObject var state: MFAppState

    var body: some View {
        Group {
            if state.session == nil {
                MFLoginView()
            } else {
                MFHomeView()
            }
        }
        .frame(minWidth: 1040, minHeight: 680)
        .preferredColorScheme(.dark)
    }
}

@main
struct MFMoonfinFastApp: App {
    @StateObject private var state = MFAppState()

    var body: some Scene {
        WindowGroup {
            MFRootView()
                .environmentObject(state)
        }
        .defaultSize(width: 1320, height: 840)
    }
}

#endif
