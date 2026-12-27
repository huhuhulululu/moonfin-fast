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

final class ImageCache: @unchecked Sendable {
    typealias DataLoader = @Sendable (URL) async throws -> Data

    static let shared = ImageCache()
    private let mem = NSCache<NSString, NSImage>()
    private let coordinator: ImageRequestCoordinator<LoadedImage>
    private let dir: URL
    private let http: URLSession?
    private let diagnostics: VeleDiagnostics

    static func makeSessionConfiguration(from base: URLSessionConfiguration? = nil) -> URLSessionConfiguration {
        let cfg = (base?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return cfg
    }

    private convenience init() {
        let imagesDir = VeleCache.shared.root.appendingPathComponent("images", isDirectory: true)
        self.init(directory: imagesDir, diagnostics: .shared, configuration: nil)
    }

    convenience init(
        directory: URL,
        diagnostics: VeleDiagnostics = .shared,
        negativeTTL: TimeInterval = 15,
        configuration: URLSessionConfiguration? = nil
    ) {
        let session = URLSession(configuration: Self.makeSessionConfiguration(from: configuration))
        self.init(
            directory: directory,
            diagnostics: diagnostics,
            negativeTTL: negativeTTL,
            http: session,
            dataLoader: { url in
                var req = URLRequest(url: url)
                req.timeoutInterval = 15
                req.httpShouldHandleCookies = false
                let (data, resp) = try await session.data(for: req)
                try Task.checkCancellation()
                guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
                    throw ImageLoadError.httpStatus((resp as? HTTPURLResponse)?.statusCode ?? -1)
                }
                return data
            }
        )
    }

    deinit {
        http?.finishTasksAndInvalidate()
    }

    convenience init(
        directory: URL,
        diagnostics: VeleDiagnostics = .shared,
        negativeTTL: TimeInterval = 15,
        dataLoader: @escaping DataLoader
    ) {
        self.init(
            directory: directory,
            diagnostics: diagnostics,
            negativeTTL: negativeTTL,
            http: nil,
            dataLoader: dataLoader
        )
    }

    private init(
        directory: URL,
        diagnostics: VeleDiagnostics,
        negativeTTL: TimeInterval = 15,
        http: URLSession?,
        dataLoader: @escaping DataLoader
    ) {
        self.dir = directory
        self.diagnostics = diagnostics
        self.http = http
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.coordinator = ImageRequestCoordinator<LoadedImage>(negativeTTL: negativeTTL) { key in
            let data = try await dataLoader(key.url)
            try Task.checkCancellation()
            guard let img = veleDownsample(data, maxPixel: key.maxPixel) else {
                throw ImageLoadError.decodeFailed
            }
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(veleHash(key.storageKey) + ".img")
            try? data.write(to: file, options: .atomic)
            return LoadedImage(image: img)
        }
    }

    static func hasNonEmptyImageTag(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return false
        }
        return queryItems.contains { item in
            item.name.caseInsensitiveCompare("tag") == .orderedSame
                && !(item.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    func image(for url: URL?, maxPixel: Int) async -> NSImage? {
        await image(for: url, maxPixel: maxPixel, version: nil, sessionScope: nil)
    }

    func inFlightWaiterCount(for url: URL, maxPixel: Int) -> Int {
        coordinator.waiterCount(for: ImageRequestKey(url: url, maxPixel: maxPixel))
    }

    func image(
        for url: URL?,
        maxPixel: Int,
        version: String?,
        sessionScope: String?
    ) async -> NSImage? {
        guard let url else { return nil }
        guard !Task.isCancelled else { return nil }
        let requestKey = ImageRequestKey(
            url: url,
            maxPixel: maxPixel,
            version: version,
            sessionScope: sessionScope
        )
        let keyString = requestKey.storageKey
        let key = keyString as NSString
        if let hit = mem.object(forKey: key) {
            diagnostics.recordImage(outcome: .memory)
            return hit
        }
        let file = dir.appendingPathComponent(veleHash(keyString) + ".img")
        if let data = try? Data(contentsOf: file), let img = veleDownsample(data, maxPixel: maxPixel) {
            guard !Task.isCancelled else { return nil }
            mem.setObject(img, forKey: key)
            diagnostics.recordImage(outcome: .disk)
            return img
        }
        do {
            let loaded = try await coordinator.load(for: requestKey)
            guard !Task.isCancelled else { return nil }
            mem.setObject(loaded.image, forKey: key)
            diagnostics.recordImage(outcome: .network)
            return loaded.image
        } catch {
            if Self.isCancellationError(error) || Task.isCancelled {
                return nil
            }
            diagnostics.recordImage(outcome: Self.hasNonEmptyImageTag(url) ? .failed : .placeholder)
            return nil
        }
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}
