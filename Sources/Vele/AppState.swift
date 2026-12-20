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
    @Published var errorText: String?
    @Published var searchResults: [VeleItem] = []
    @Published var searching = false
    @Published var detail: VeleItem?
    @Published var playback: PlaybackRequest?
    @Published var firstPaintMs: Int = -1
    @Published var refreshMs: Int = -1

    let launchUptime = ProcessInfo.processInfo.systemUptime
    var client: VeleClient?

    init() {
        veleMigrateLegacyDefaults()
        if let data = UserDefaults.standard.data(forKey: veleSessionKey),
           let s = try? JSONDecoder().decode(VeleSession.self, from: data),
           let url = URL(string: s.serverURL) {
            session = s
            client = VeleClient(baseURL: url, session: s)
            if let cached = VeleCache.shared.loadHome(session: s) {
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
        guard let url = URL(string: s) else { throw VeleError.badURL(s) }
        let newSession = try await VeleClient.login(baseURL: url, username: username, password: password)
        if let data = try? JSONEncoder().encode(newSession) {
            UserDefaults.standard.set(data, forKey: veleSessionKey)
        }
        session = newSession
        client = VeleClient(baseURL: url, session: newSession)
        rows = []
        libraries = []
        firstPaintMs = -1
        refreshMs = -1
        await refresh()
    }

    func logout() {
        if let s = session { VeleCache.shared.clear(session: s) }
        UserDefaults.standard.removeObject(forKey: veleSessionKey)
        session = nil
        client = nil
        rows = []
        libraries = []
        searchResults = []
        detail = nil
        playback = nil
        errorText = nil
    }

    private func applyRow(_ r: VeleRowResult) {
        let row = VeleHomeRow(id: r.id, title: r.title, items: r.items)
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

        let specs = VeleHomeLoader.rowSpecs(client: client, libraries: libraries)
        await VeleHomeLoader.loadRows(specs: specs, maxConcurrency: 6) { [weak self] result in
            await MainActor.run {
                self?.applyRow(result)
            }
        }

        refreshMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
        VeleCache.shared.saveHome(rows, session: session)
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
        guard let url = client.playbackURL(
            itemId: item.id,
            mediaSourceId: mediaSourceId,
            container: container,
            supportsDirectPlay: supportsDirectPlay,
            transcodingURL: transcodingURL,
            playSessionId: playSessionId
        ) else {
            errorText = "无法构造播放地址"
            return
        }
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
                localRemux: true
            )
            return
        }
        playback = PlaybackRequest(
            item: item,
            url: url,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            localRemux: false
        )
    }

    func reportStart(_ req: PlaybackRequest, positionSeconds: Double) async {
        guard let client = self.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStart(
            itemId: req.item.id,
            mediaSourceId: req.mediaSourceId,
            playSessionId: req.playSessionId,
            positionTicks: ticks
        )
    }

    func reportProgress(_ req: PlaybackRequest, positionSeconds: Double, isPaused: Bool) async {
        guard let client = self.client else { return }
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
        guard let client = self.client else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        await client.reportStopped(
            itemId: req.item.id,
            mediaSourceId: req.mediaSourceId,
            playSessionId: req.playSessionId,
            positionTicks: ticks
        )
    }
}
