import SwiftUI
import VeleCore

struct DetailView: View {
    @EnvironmentObject var state: AppState
    let item: VeleItem
    @Environment(\.dismiss) private var dismiss

    @State private var seasons: [VeleItem] = []
    @State private var episodes: [VeleItem] = []
    @State private var selectedSeason: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                RemoteImage(
                    url: state.imageURL(for: item, type: "Backdrop"),
                    maxPixel: 1400,
                    placeholderTitle: item.name,
                    placeholderSystemImage: RemoteImage.symbolName(for: item.type)
                )
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                HStack(alignment: .top, spacing: 18) {
                    RemoteImage(
                        url: state.cardImageURL(for: item),
                        maxPixel: 480,
                        placeholderTitle: item.name,
                        placeholderSystemImage: RemoteImage.symbolName(for: item.type)
                    )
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
                            EpisodeRowView(item: ep)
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
            PlayerView(request: req)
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
