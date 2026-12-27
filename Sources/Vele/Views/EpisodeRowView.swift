import SwiftUI
import VeleCore

struct EpisodeRowView: View {
    @EnvironmentObject var state: AppState
    let item: VeleItem

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(
                url: state.cardImageURL(for: item),
                maxPixel: 220,
                placeholderTitle: item.name,
                placeholderSystemImage: RemoteImage.symbolName(for: item.type)
            )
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
