import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public final class VeleClient {
    public let baseURL: URL
    public let session: VeleSession
    private let deviceId: String?
    private let http: URLSession
    private let diagnostics: VeleDiagnostics

    public convenience init(
        baseURL: URL,
        session: VeleSession,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared
    ) {
        self.init(
            baseURL: baseURL,
            session: session,
            deviceId: deviceId,
            diagnostics: diagnostics,
            configuration: nil
        )
    }

    init(
        baseURL: URL,
        session: VeleSession,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared,
        configuration: URLSessionConfiguration?
    ) {
        self.baseURL = baseURL
        self.session = session
        self.deviceId = deviceId
        self.diagnostics = diagnostics
        let cfg = Self.makeSessionConfiguration(from: configuration)
        // Linux 的 FoundationNetworking 在重定向时会从会话查找任务代理。
        self.http = URLSession(
            configuration: cfg,
            delegate: WriteRedirectDelegate(allowGETRedirects: true),
            delegateQueue: nil
        )
    }

    deinit {
        http.finishTasksAndInvalidate()
    }

    static func makeSessionConfiguration(from base: URLSessionConfiguration? = nil) -> URLSessionConfiguration {
        let cfg: URLSessionConfiguration
        if let base, let copied = base.copy() as? URLSessionConfiguration {
            cfg = copied
            let fresh = URLSessionConfiguration.ephemeral
            cfg.httpCookieStorage = fresh.httpCookieStorage
            cfg.urlCredentialStorage = fresh.urlCredentialStorage
        } else {
            cfg = URLSessionConfiguration.ephemeral
        }
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return cfg
    }

    public func endpoint(_ path: String, query: [String: String] = [:]) -> URL? {
        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + path
        if !query.isEmpty {
            comp.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comp.url
    }

    public func request(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil) async throws -> Any {
        let endpointName = VeleDiagnostics.endpointName(forPath: path)
        let startedAt = ProcessInfo.processInfo.systemUptime
        var recordedStatus = -1
        defer {
            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            diagnostics.recordEndpoint(name: endpointName, ms: max(0, elapsedMs), status: recordedStatus)
        }

        guard let url = endpoint(path, query: query) else { throw VeleError.badURL(path) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(veleAuthHeader(token: session.token, deviceId: deviceId), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let isGET = method.uppercased() == "GET"
        let data: Data
        let httpResp: HTTPURLResponse
        let finalURL: URL
        if isGET {
            let (rawData, resp) = try await http.data(for: req)
            guard let parsedResp = resp as? HTTPURLResponse else { throw VeleError.http(-1, "无响应") }
            data = rawData
            httpResp = parsedResp
            finalURL = parsedResp.url ?? url
        } else {
            (data, httpResp, finalURL) = try await performWriteRequest(req, using: http)
        }
        let statusCode = httpResp.statusCode
        guard (200..<300).contains(statusCode) else {
            recordedStatus = statusCode
            let message = isGET
                ? (String(data: data.prefix(300), encoding: .utf8) ?? "")
                : writeHTTPErrorMessage(for: finalURL, response: httpResp, bodyData: data)
            throw VeleError.http(statusCode, message)
        }
        if data.isEmpty {
            recordedStatus = statusCode
            return [String: Any]()
        }
        let parsed = try JSONSerialization.jsonObject(with: data)
        recordedStatus = statusCode
        return parsed
    }

    /// 后续所有需要服务器明确确认结果的写入都通过此入口发送。
    func confirmedWrite(_ method: String, _ path: String) async throws -> Any {
        let endpointName = VeleDiagnostics.endpointName(forPath: path)
        let startedAt = ProcessInfo.processInfo.systemUptime
        var recordedStatus = -1
        defer {
            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            diagnostics.recordEndpoint(name: endpointName, ms: max(0, elapsedMs), status: recordedStatus)
        }

        guard let endpoint = endpoint(path),
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw VeleError.badURL(path)
        }
        components.query = nil
        guard let url = components.url else { throw VeleError.badURL(path) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(veleAuthHeader(token: session.token, deviceId: deviceId), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let httpResponse: HTTPURLResponse
        let finalURL: URL
        if method.uppercased() == "GET" {
            let writes = URLSession(
                configuration: http.configuration,
                delegate: WriteRedirectDelegate(allowGETRedirects: false),
                delegateQueue: nil
            )
            defer { writes.finishTasksAndInvalidate() }
            (data, httpResponse, finalURL) = try await performWriteRequest(request, using: writes)
        } else {
            (data, httpResponse, finalURL) = try await performWriteRequest(request, using: http)
        }
        let statusCode = httpResponse.statusCode
        guard (200..<300).contains(statusCode) else {
            recordedStatus = statusCode
            throw VeleError.http(
                statusCode,
                writeHTTPErrorMessage(for: finalURL, response: httpResponse, bodyData: data)
            )
        }
        if data.isEmpty {
            recordedStatus = statusCode
            return [String: Any]()
        }
        let decoded = try decodeConfirmedWrite(data)
        recordedStatus = statusCode
        return decoded
    }

    public static func publicInfo(
        baseURL: URL,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared
    ) async throws -> [String: Any] {
        try await publicInfo(
            baseURL: baseURL,
            deviceId: deviceId,
            diagnostics: diagnostics,
            configuration: nil
        )
    }

    static func publicInfo(
        baseURL: URL,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared,
        configuration: URLSessionConfiguration?
    ) async throws -> [String: Any] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var recordedStatus = -1
        defer {
            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            diagnostics.recordEndpoint(name: "public_info", ms: max(0, elapsedMs), status: recordedStatus)
        }

        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw VeleError.badURL(baseURL.absoluteString) }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + "/System/Info/Public"
        guard let url = comp.url else { throw VeleError.badURL(baseURL.absoluteString) }
        var req = URLRequest(url: url)
        req.setValue(veleAuthHeader(token: nil, deviceId: deviceId), forHTTPHeaderField: "Authorization")

        let infoSession = URLSession(configuration: makeSessionConfiguration(from: configuration))
        defer { infoSession.finishTasksAndInvalidate() }
        let (data, resp) = try await infoSession.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else {
            throw VeleError.http(-1, "")
        }
        let statusCode = httpResp.statusCode
        guard (200..<300).contains(statusCode) else {
            recordedStatus = statusCode
            throw VeleError.http(statusCode, "")
        }
        if data.isEmpty {
            recordedStatus = statusCode
            return [:]
        }
        do {
            let parsed = try JSONSerialization.jsonObject(with: data)
            recordedStatus = statusCode
            return parsed as? [String: Any] ?? [:]
        } catch {
            return [:]
        }
    }

    public static func login(
        baseURL: URL,
        username: String,
        password: String,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared
    ) async throws -> VeleSession {
        try await login(
            baseURL: baseURL,
            username: username,
            password: password,
            deviceId: deviceId,
            diagnostics: diagnostics,
            configuration: nil
        )
    }

    static func login(
        baseURL: URL,
        username: String,
        password: String,
        deviceId: String? = nil,
        diagnostics: VeleDiagnostics = .shared,
        configuration: URLSessionConfiguration?
    ) async throws -> VeleSession {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var recordedStatus = -1
        var loginRecorded = false
        let recordLogin: () -> Void = {
            guard !loginRecorded else { return }
            loginRecorded = true
            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            diagnostics.recordEndpoint(name: "login", ms: max(0, elapsedMs), status: recordedStatus)
        }
        defer {
            recordLogin()
        }

        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw VeleError.badURL(baseURL.absoluteString) }
        var p = comp.path
        if p.hasSuffix("/") { p.removeLast() }
        comp.path = p + "/Users/AuthenticateByName"
        guard let url = comp.url else { throw VeleError.badURL(baseURL.absoluteString) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(veleAuthHeader(token: nil, deviceId: deviceId), forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])

        let loginSession = URLSession(
            configuration: makeSessionConfiguration(from: configuration),
            delegate: WriteRedirectDelegate(allowGETRedirects: false),
            delegateQueue: nil
        )
        defer { loginSession.finishTasksAndInvalidate() }
        let (data, httpResp, finalURL) = try await performWriteRequest(req, using: loginSession)
        let statusCode = httpResp.statusCode
        guard (200..<300).contains(statusCode) else {
            recordedStatus = statusCode
            throw VeleError.http(
                statusCode,
                writeHTTPErrorMessage(for: finalURL, response: httpResp, bodyData: data)
            )
        }
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = j["AccessToken"] as? String,
              let user = j["User"] as? [String: Any],
              let userId = user["Id"] as? String else {
            throw VeleError.decoding("登录响应缺少 AccessToken / User")
        }
        let userName = (user["Name"] as? String) ?? username
        let serverId = (j["ServerId"] as? String) ?? ""
        recordedStatus = statusCode
        recordLogin()

        var serverName = baseURL.host ?? baseURL.absoluteString
        if let info = try? await publicInfo(
            baseURL: baseURL,
            deviceId: deviceId,
            diagnostics: diagnostics,
            configuration: configuration
        ),
           let n = info["ServerName"] as? String, !n.isEmpty {
            serverName = n
        }
        return VeleSession(
            serverURL: veleNormalizeBase(baseURL),
            serverName: serverName,
            serverId: serverId,
            userId: userId,
            userName: userName,
            token: token
        )
    }

    private func items(from any: Any) -> [VeleItem] {
        if let dict = any as? [String: Any], let arr = dict["Items"] as? [[String: Any]] {
            return arr.compactMap { VeleItem(json: $0) }
        }
        if let arr = any as? [[String: Any]] {
            return arr.compactMap { VeleItem(json: $0) }
        }
        return []
    }

    // MARK: Home Data

    public func views() async throws -> [VeleItem] {
        items(from: try await request("GET", "/Users/\(session.userId)/Views"))
    }

    public func resume(limit: Int = 20) async throws -> [VeleItem] {
        let q = [
            "UserId": session.userId,
            "Limit": "\(limit)",
            "MediaTypes": "Video",
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Thumb,Backdrop",
            "ImageTypeLimit": "1"
        ]
        return items(from: try await request("GET", "/Users/\(session.userId)/Items/Resume", query: q))
    }

    public func nextUp(limit: Int = 20) async throws -> [VeleItem] {
        let q = [
            "UserId": session.userId,
            "Limit": "\(limit)",
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Thumb,Backdrop",
            "ImageTypeLimit": "1"
        ]
        return items(from: try await request("GET", "/Shows/NextUp", query: q))
    }

    public func latest(parentId: String, limit: Int = 20) async throws -> [VeleItem] {
        let q = [
            "UserId": session.userId,
            "ParentId": parentId,
            "Limit": "\(limit)",
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Thumb,Backdrop",
            "ImageTypeLimit": "1"
        ]
        do {
            return items(from: try await request("GET", "/Items/Latest", query: q))
        } catch VeleError.http(let code, _) where code == 404 {
            // Emby 4.x exposes latest items at /Users/{id}/Items/Latest instead of /Items/Latest
            return items(from: try await request("GET", "/Users/\(session.userId)/Items/Latest", query: q))
        }
    }

    public func items(
        parentId: String? = nil,
        includeTypes: String? = nil,
        searchTerm: String? = nil,
        sortBy: String = "SortName",
        sortDescending: Bool = false,
        limit: Int = 60,
        recursive: Bool = true
    ) async throws -> [VeleItem] {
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

    public func item(id: String) async throws -> VeleItem? {
        let any = try await request("GET", "/Users/\(session.userId)/Items/\(id)")
        if let d = any as? [String: Any] { return VeleItem(json: d) }
        return nil
    }

    public func seasons(seriesId: String) async throws -> [VeleItem] {
        let q = [
            "UserId": session.userId,
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Backdrop",
            "ImageTypeLimit": "1"
        ]
        return items(from: try await request("GET", "/Shows/\(seriesId)/Seasons", query: q))
    }

    public func episodes(seriesId: String, seasonId: String) async throws -> [VeleItem] {
        let q = [
            "UserId": session.userId,
            "SeasonId": seasonId,
            "Fields": "Overview,ProductionYear",
            "EnableImageTypes": "Primary,Thumb,Backdrop",
            "ImageTypeLimit": "1",
            "SortBy": "IndexNumber"
        ]
        return items(from: try await request("GET", "/Shows/\(seriesId)/Episodes", query: q))
    }

    // MARK: Images

    public func imageURL(
        itemId: String,
        type: String,
        tag: String? = nil,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil
    ) -> URL? {
        var q: [String: String] = ["quality": "90", "api_key": session.token]
        if let tag, !tag.isEmpty { q["tag"] = tag }
        if let maxWidth { q["maxWidth"] = "\(maxWidth)" }
        if let maxHeight { q["maxHeight"] = "\(maxHeight)" }
        return endpoint("/Items/\(itemId)/Images/\(type)", query: q)
    }

    // MARK: Playback

    public func playbackInfo(itemId: String) async throws -> [String: Any] {
        let profile: [String: Any] = [
            "Name": veleClientName,
            "MaxStreamingBitrate": 120_000_000,
            "DirectPlayProfiles": [
                [
                    "Container": "mp4,m4v,mov",
                    "Type": "Video",
                    "VideoCodec": "h264,hevc",
                    "AudioCodec": "aac,ac3,eac3,mp3,alac,flac"
                ]
            ],
            "TranscodingProfiles": [
                [
                    "Container": "ts",
                    "Type": "Video",
                    "Protocol": "hls",
                    "VideoCodec": "h264",
                    "AudioCodec": "aac",
                    "Context": "Streaming",
                    "MaxAudioChannels": "2"
                ]
            ],
            "SubtitleProfiles": [
                ["Format": "vtt", "Method": "External"]
            ]
        ]
        let body: [String: Any] = [
            "UserId": session.userId,
            "DeviceProfile": profile,
            "AutoOpenLiveStream": true
        ]
        let any = try await request("POST", "/Items/\(itemId)/PlaybackInfo", query: ["UserId": session.userId], body: body)
        return any as? [String: Any] ?? [:]
    }

    public func directStreamURL(itemId: String, mediaSourceId: String, playSessionId: String) -> URL? {
        let q = [
            "Static": "true",
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "api_key": session.token
        ]
        return endpoint("/Videos/\(itemId)/stream", query: q)
    }

    public func hlsURL(itemId: String, mediaSourceId: String, playSessionId: String) -> URL? {
        let q = [
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "api_key": session.token,
            "VideoCodec": "h264",
            "AudioCodec": "aac",
            "SegmentContainer": "ts",
            "MinSegments": "1",
            "BreakOnNonKeyFrames": "True"
        ]
        return endpoint("/Videos/\(itemId)/master.m3u8", query: q)
    }

    public func playbackURL(
        itemId: String,
        mediaSourceId: String,
        container: String,
        supportsDirectPlay: Bool,
        transcodingURL: String?,
        playSessionId: String
    ) -> URL? {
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
            return URL(string: veleNormalizeBase(baseURL) + (s.hasPrefix("/") ? s : "/" + s))
        }
        if directContainer,
           let u = directStreamURL(itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId) {
            return u
        }
        return hlsURL(itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId)
    }

    public func reportStart(itemId: String, mediaSourceId: String, playSessionId: String, positionTicks: Int64) async {
        let body: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks,
            "IsPaused": false,
            "IsMuted": false,
            "CanSeek": true,
            "PlayMethod": "DirectPlay",
            "RepeatMode": "RepeatNone"
        ]
        _ = try? await request("POST", "/Sessions/Playing", body: body)
    }

    public func reportProgress(
        itemId: String,
        mediaSourceId: String,
        playSessionId: String,
        positionTicks: Int64,
        isPaused: Bool
    ) async {
        let body: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks,
            "IsPaused": isPaused,
            "IsMuted": false,
            "CanSeek": true,
            "PlayMethod": "DirectPlay",
            "EventName": "TimeUpdate"
        ]
        _ = try? await request("POST", "/Sessions/Playing/Progress", body: body)
    }

    public func reportStopped(itemId: String, mediaSourceId: String, playSessionId: String, positionTicks: Int64) async {
        let body: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "PositionTicks": positionTicks
        ]
        _ = try? await request("POST", "/Sessions/Playing/Stopped", body: body)
    }
}
