import Foundation
import SwiftUI
import VeleCore
import VelePlayer

@MainActor
final class AppState: ObservableObject {
    @Published var session: VeleSession?
    @Published var rows: [VeleHomeRow] = []
    @Published var libraries: [VeleItem] = []
    @Published var isLoading = false
    @Published private(set) var homeError: String?
    @Published private(set) var otherError: String?
    @Published private(set) var errorText: String?
    @Published var searchResults: [VeleItem] = []
    @Published var searching = false
    @Published var detail: VeleItem?
    @Published var playback: PlaybackRequest?
    @Published var firstPaintMs: Int = -1
    @Published var refreshMs: Int = -1
    private(set) var refreshFailures: [String] = []

    typealias LoginHandler = @Sendable (URL, String, String) async throws -> VeleSession
    typealias ClientFactory = (URL, VeleSession) -> VeleClient

    let launchUptime = ProcessInfo.processInfo.systemUptime
    var client: VeleClient?
    private let defaults: UserDefaults
    private let cache: VeleCache
    private let homeController: VeleHomeController
    private let loginHandler: LoginHandler
    private let clientFactory: ClientFactory
    private var homeState = VeleHomeState()
    private var snapshotTask: Task<Void, Never>?
    private var refreshStartUptime: TimeInterval?
    private var accountGeneration: UInt64 = 0
    private var loginGeneration: UInt64 = 0

    convenience init() {
        veleMigrateLegacyDefaults()
        self.init(
            defaults: .standard,
            cache: .shared,
            restoreStoredSession: true
        )
    }

    init(
        defaults: UserDefaults,
        cache: VeleCache,
        restoreStoredSession: Bool = false,
        loginHandler: @escaping LoginHandler = { url, username, password in
            try await VeleClient.login(baseURL: url, username: username, password: password)
        },
        clientFactory: @escaping ClientFactory = { url, session in
            VeleClient(baseURL: url, session: session)
        }
    ) {
        self.defaults = defaults
        self.cache = cache
        self.homeController = VeleHomeController(cache: cache)
        self.loginHandler = loginHandler
        self.clientFactory = clientFactory
        let stream = homeController.snapshots()
        snapshotTask = Task { [weak self] in
            for await snapshot in stream {
                guard let self else { break }
                self.applySnapshot(snapshot)
            }
        }
        if restoreStoredSession,
           let data = defaults.data(forKey: veleSessionKey),
           let s = try? JSONDecoder().decode(VeleSession.self, from: data),
           let url = URL(string: s.serverURL) {
            let c = clientFactory(url, s)
            session = s
            client = c
            refreshStartUptime = ProcessInfo.processInfo.systemUptime
            let initial = homeController.activate(session: s, source: c)
            applySnapshot(initial)
        }
    }

    deinit {
        snapshotTask?.cancel()
    }

    func login(server: String, username: String, password: String) async throws {
        loginGeneration &+= 1
        let attemptGeneration = loginGeneration

        var s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s) else { throw VeleError.badURL(s) }

        let newSession: VeleSession
        do {
            newSession = try await loginHandler(url, username, password)
        } catch {
            guard attemptGeneration == loginGeneration else { return }
            throw error
        }
        guard attemptGeneration == loginGeneration else { return }

        if let data = try? JSONEncoder().encode(newSession) {
            defaults.set(data, forKey: veleSessionKey)
        }
        let newClient = clientFactory(url, newSession)
        accountGeneration &+= 1
        session = newSession
        client = newClient
        homeState.resetForSessionChange()
        syncHomeState()
        searchResults = []
        detail = nil
        playback = nil
        firstPaintMs = -1
        refreshMs = -1
        refreshStartUptime = ProcessInfo.processInfo.systemUptime
        let initial = homeController.activate(session: newSession, source: newClient)
        applySnapshot(initial)
        await homeController.waitForCurrentRefresh()
    }

    func logout() {
        loginGeneration &+= 1
        accountGeneration &+= 1
        let previousSession = session
        homeController.logout(clearCache: true)
        if let previousSession {
            cache.clear(session: previousSession)
        }
        defaults.removeObject(forKey: veleSessionKey)
        session = nil
        client = nil
        homeState.resetForSessionChange()
        syncHomeState()
        searchResults = []
        detail = nil
        playback = nil
        firstPaintMs = -1
        refreshMs = -1
        refreshStartUptime = nil
    }

    func setOtherError(_ message: String?) {
        homeState.setOtherError(message)
        syncHomeState()
    }

    private func syncHomeState() {
        rows = homeState.rows
        libraries = homeState.libraries
        isLoading = homeState.isLoading
        homeError = homeState.homeError
        otherError = homeState.otherError
        errorText = homeState.errorText
        refreshFailures = homeState.refreshFailures
    }

    private func applySnapshot(_ snapshot: VeleHomeSnapshot) {
        guard homeState.applySnapshot(
            snapshot,
            isCurrentGeneration: homeController.isCurrentGeneration(snapshot.generation)
        ) else { return }
        syncHomeState()
        if !snapshot.rows.isEmpty && firstPaintMs < 0 {
            firstPaintMs = Int((ProcessInfo.processInfo.systemUptime - launchUptime) * 1000)
        }
        if !snapshot.isLoading, let t0 = refreshStartUptime {
            refreshMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
            refreshStartUptime = nil
        }
    }

    func refresh() async {
        guard let client = self.client, let session = self.session else { return }
        if isLoading { return }
        refreshStartUptime = ProcessInfo.processInfo.systemUptime
        let initial = homeController.refresh(session: session, source: client)
        applySnapshot(initial)
        await homeController.waitForCurrentRefresh()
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

    func open(_ item: VeleItem) {
        detail = item
    }

    func imageURL(for item: VeleItem, type: String, maxWidth: Int? = 320) -> URL? {
        guard let client = self.client else { return nil }
        return VeleImageURLs.imageURL(for: item, type: type, maxWidth: maxWidth, client: client)
    }

    func cardImageURL(for item: VeleItem) -> URL? {
        guard let client = self.client else { return nil }
        return VeleImageURLs.cardURL(for: item, client: client)
    }

    func startPlayback(_ item: VeleItem) async {
        guard let client = self.client, let capturedSession = self.session else { return }
        let capturedGeneration = accountGeneration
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
        guard accountGeneration == capturedGeneration,
              self.client === client,
              self.session == capturedSession else {
            return
        }
        guard let url = client.playbackURL(
            itemId: item.id,
            mediaSourceId: mediaSourceId,
            container: container,
            supportsDirectPlay: supportsDirectPlay,
            transcodingURL: transcodingURL,
            playSessionId: playSessionId
        ) else {
            setOtherError("无法构造播放地址")
            return
        }
        setOtherError(nil)
        // 服务端转码/封装被关（TranscodingUrl 为空）且容器 AVPlayer 不认（mkv 等）→ 走本地 ffmpeg 转封装
        let c = container.lowercased()
        let directContainer = c.contains("mp4") || c.contains("m4v") || c.contains("mov")
        if transcodingURL == nil, !directContainer,
           let direct = client.directStreamURL(itemId: item.id, mediaSourceId: mediaSourceId, playSessionId: playSessionId) {
            playback = PlaybackRequest(
                item: item,
                url: direct,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                localRemux: true,
                client: client
            )
            return
        }
        playback = PlaybackRequest(
            item: item,
            url: url,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            localRemux: false,
            client: client
        )
    }

    func reportStart(_ req: PlaybackRequest, positionSeconds: Double) async {
        guard let client = req.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStart(
            itemId: req.item.id,
            mediaSourceId: req.mediaSourceId,
            playSessionId: req.playSessionId,
            positionTicks: ticks
        )
    }

    func reportProgress(_ req: PlaybackRequest, positionSeconds: Double, isPaused: Bool) async {
        guard let client = req.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportProgress(
            itemId: req.item.id,
            mediaSourceId: req.mediaSourceId,
            playSessionId: req.playSessionId,
            positionTicks: ticks,
            isPaused: isPaused
        )
    }

    func reportStopped(_ req: PlaybackRequest, positionSeconds: Double) async {
        guard let client = req.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStopped(
            itemId: req.item.id,
            mediaSourceId: req.mediaSourceId,
            playSessionId: req.playSessionId,
            positionTicks: ticks
        )
    }
}
