import AppKit
import Foundation
import ImageIO
import VeleCore

func veleDownsample(_ data: Data, maxPixel: Int) -> NSImage? {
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

private struct LoadedImage: @unchecked Sendable {
    let image: NSImage
}

private enum ImageLoadError: Error {
    case httpStatus(Int)
    case decodeFailed
}

final class ImageCache {
    static let shared = ImageCache()
    private let mem = NSCache<NSString, NSImage>()
    private let coordinator: ImageRequestCoordinator<LoadedImage>
    private let dir: URL
    private let http: URLSession

    private init() {
        let imagesDir = VeleCache.shared.root.appendingPathComponent("images", isDirectory: true)
        dir = imagesDir
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg)
        http = session
        coordinator = ImageRequestCoordinator<LoadedImage> { key in
            var req = URLRequest(url: key.url)
            req.timeoutInterval = 15
            let (data, resp) = try await session.data(for: req)
            try Task.checkCancellation()
            guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
                throw ImageLoadError.httpStatus((resp as? HTTPURLResponse)?.statusCode ?? -1)
            }
            guard let img = veleDownsample(data, maxPixel: key.maxPixel) else {
                throw ImageLoadError.decodeFailed
            }
            try Task.checkCancellation()
            let file = imagesDir.appendingPathComponent(veleHash(key.storageKey) + ".img")
            try? data.write(to: file, options: .atomic)
            return LoadedImage(image: img)
        }
    }

    func image(for url: URL?, maxPixel: Int) async -> NSImage? {
        await image(for: url, maxPixel: maxPixel, version: nil, sessionScope: nil)
    }

    func image(
        for url: URL?,
        maxPixel: Int,
        version: String?,
        sessionScope: String?
    ) async -> NSImage? {
        guard let url else { return nil }
        let requestKey = ImageRequestKey(
            url: url,
            maxPixel: maxPixel,
            version: version,
            sessionScope: sessionScope
        )
        let keyString = requestKey.storageKey
        let key = keyString as NSString
        if let hit = mem.object(forKey: key) { return hit }
        let file = dir.appendingPathComponent(veleHash(keyString) + ".img")
        if let data = try? Data(contentsOf: file), let img = veleDownsample(data, maxPixel: maxPixel) {
            mem.setObject(img, forKey: key)
            return img
        }
        guard let loaded = try? await coordinator.load(for: requestKey) else { return nil }
        mem.setObject(loaded.image, forKey: key)
        return loaded.image
    }
}
