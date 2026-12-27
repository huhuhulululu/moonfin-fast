import SwiftUI
import VeleCore

struct MediaCard: View {
    @EnvironmentObject var state: AppState
    let item: VeleItem
    @State private var hover = false

    var body: some View {
        Button {
            self.state.open(item)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomLeading) {
                    RemoteImage(
                        url: state.cardImageURL(for: item),
                        maxPixel: 360,
                        placeholderTitle: item.name,
                        placeholderSystemImage: RemoteImage.symbolName(for: item.type)
                    )
                        .frame(width: 176, height: 264)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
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
