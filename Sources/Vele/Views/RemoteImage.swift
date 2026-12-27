import AppKit
import SwiftUI

@MainActor
final class RemoteImageModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case image(NSImage)
        case placeholder
    }

    private enum Outcome: Equatable {
        case image(NSImage)
        case failed
    }

    private struct LoadedResult: Equatable {
        let urlString: String
        let maxPixel: Int
        let outcome: Outcome
    }

    @Published private var loadedResult: LoadedResult?
    private var activeRequestID: UInt64 = 0

    nonisolated init() {}

    func phase(for url: URL?, maxPixel: Int) -> Phase {
        guard let url else { return .placeholder }
        guard let loadedResult,
              loadedResult.urlString == url.absoluteString,
              loadedResult.maxPixel == maxPixel else {
            return .loading
        }
        switch loadedResult.outcome {
        case .image(let image):
            return .image(image)
        case .failed:
            return .placeholder
        }
    }

    func load(
        url: URL?,
        maxPixel: Int,
        loader: @escaping RemoteImage.Loader
    ) async {
        activeRequestID &+= 1
        let requestID = activeRequestID
        guard let url else {
            loadedResult = nil
            return
        }
        let urlString = url.absoluteString
        if let loadedResult,
           loadedResult.urlString == urlString,
           loadedResult.maxPixel == maxPixel,
           case .image = loadedResult.outcome {
            return
        }
        loadedResult = nil
        let image = await loader(url, maxPixel)
        guard !Task.isCancelled, activeRequestID == requestID else {
            return
        }
        if let image {
            loadedResult = LoadedResult(urlString: urlString, maxPixel: maxPixel, outcome: .image(image))
        } else {
            loadedResult = LoadedResult(urlString: urlString, maxPixel: maxPixel, outcome: .failed)
        }
    }
}

struct RemoteImage: View {
    typealias Loader = @MainActor (URL, Int) async -> NSImage?
    typealias Phase = RemoteImageModel.Phase

    private struct LoadKey: Equatable {
        let urlString: String?
        let maxPixel: Int
    }

    let url: URL?
    var maxPixel: Int = 360
    var placeholderTitle: String = ""
    var placeholderSystemImage: String = "film"
    var loadImage: Loader = RemoteImage.defaultLoadImage
    @StateObject private var model: RemoteImageModel

    static let defaultLoadImage: Loader = { url, maxPixel in
        await ImageCache.shared.image(for: url, maxPixel: maxPixel)
    }

    init(
        url: URL?,
        maxPixel: Int = 360,
        placeholderTitle: String = "",
        placeholderSystemImage: String = "film",
        loadImage: @escaping Loader = RemoteImage.defaultLoadImage,
        model: @autoclosure @escaping () -> RemoteImageModel = RemoteImageModel()
    ) {
        self.url = url
        self.maxPixel = maxPixel
        self.placeholderTitle = placeholderTitle
        self.placeholderSystemImage = placeholderSystemImage
        self.loadImage = loadImage
        self._model = StateObject(wrappedValue: model())
    }

    static func symbolName(for itemType: String) -> String {
        switch itemType {
        case "Episode", "Series", "Season":
            return "tv"
        default:
            return "film"
        }
    }

    var body: some View {
        let phase = model.phase(for: url, maxPixel: maxPixel)
        ZStack {
            Rectangle().fill(Color.white.opacity(0.06))
            switch phase {
            case .loading:
                EmptyView()
            case .image(let image):
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            case .placeholder:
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
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(placeholderTitle)
            }
        }
        .clipped()
        .task(id: LoadKey(urlString: url?.absoluteString, maxPixel: maxPixel)) {
            await model.load(url: url, maxPixel: maxPixel, loader: loadImage)
        }
    }
}
