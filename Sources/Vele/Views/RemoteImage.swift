import AppKit
import SwiftUI

struct RemoteImage: View {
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
            let img = await ImageCache.shared.image(for: u, maxPixel: mp)
            await MainActor.run { self.image = img }
        }
    }
}
