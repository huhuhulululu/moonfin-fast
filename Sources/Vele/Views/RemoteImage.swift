import AppKit
import SwiftUI

struct RemoteImage: View {
    let url: URL?
    var maxPixel: Int = 360
    var placeholderTitle: String = ""
    var placeholderSystemImage: String = "film"
    @State private var image: NSImage?

    static func symbolName(for itemType: String) -> String {
        switch itemType {
        case "Episode", "Series", "Season":
            return "tv"
        default:
            return "film"
        }
    }

    var body: some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.06))
            if url != nil, let image = self.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else if url == nil {
                VStack(spacing: 4) {
                    Image(systemName: placeholderSystemImage)
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.secondary)
                    if !placeholderTitle.isEmpty {
                        Text(placeholderTitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .padding(6)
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
            let img = await ImageCache.shared.image(for: u, maxPixel: mp)
            await MainActor.run { self.image = img }
        }
    }
}
