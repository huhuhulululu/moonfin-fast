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

final class ImageCache {
    static let shared = ImageCache()
    private let mem = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private let dir: URL
    private let http: URLSession

    private init() {
        dir = VeleCache.shared.root.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        http = URLSession(configuration: cfg)
    }

    func image(for url: URL?, maxPixel: Int) async -> NSImage? {
        guard let url else { return nil }
        let keyString = "\(url.absoluteString)|\(maxPixel)"
        let key = keyString as NSString
        if let hit = mem.object(forKey: key) { return hit }
        let file = dir.appendingPathComponent(veleHash(keyString) + ".img")
        if let data = try? Data(contentsOf: file), let img = veleDownsample(data, maxPixel: maxPixel) {
            mem.setObject(img, forKey: key)
            return img
        }
        let task: Task<NSImage?, Never> = lock.withLock {
            if let existing = inflight[keyString] {
                return existing
            }
            let http = self.http
            let created = Task<NSImage?, Never> { () -> NSImage? in
                var req = URLRequest(url: url)
                req.timeoutInterval = 15
                guard let (data, resp) = try? await http.data(for: req),
                      let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { return nil }
                try? data.write(to: file, options: .atomic)
                return veleDownsample(data, maxPixel: maxPixel)
            }
            inflight[keyString] = created
            return created
        }
        let img = await task.value
        lock.withLock {
            _ = inflight.removeValue(forKey: keyString)
        }
        if let img { mem.setObject(img, forKey: key) }
        return img
    }
}
