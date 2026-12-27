import AppKit
import Foundation
import XCTest
@testable import Vele
import VeleCore

final class SelfTestDiagnosticsTests: XCTestCase {
    private enum StubError: Error {
        case notFound
    }

    private actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            if open { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func signal() {
            open = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }
    }

    private actor Counter {
        private var value = 0
        private var reachedWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func increment() -> Int {
            value += 1
            let remaining = reachedWaiters.filter { entry in
                if value >= entry.target {
                    entry.continuation.resume()
                    return false
                }
                return true
            }
            reachedWaiters = remaining
            return value
        }

        func count() -> Int {
            value
        }

        func waitUntil(atLeast target: Int) async {
            if value >= target { return }
            await withCheckedContinuation { continuation in
                reachedWaiters.append((target, continuation))
            }
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-img-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidPNGData() throws -> Data {
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 4,
                pixelsHigh: 4,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        rep.setColor(NSColor(deviceRed: 0.1, green: 0.4, blue: 0.8, alpha: 1.0), atX: 0, y: 0)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func waitForWaiters(
        in cache: ImageCache,
        url: URL,
        maxPixel: Int,
        count expected: Int,
        timeoutSeconds: TimeInterval = 5.0
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while cache.inFlightWaiterCount(for: url, maxPixel: maxPixel) < expected {
            if Date() >= deadline {
                XCTFail("Timed out waiting for \(expected) in-flight waiters")
                return
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testImageCacheRecordsNetworkMemoryDiskAndFailedOutcomes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = try makeValidPNGData()
        let diag = VeleDiagnostics()
        let loadCounter = Counter()
        let okURL = URL(string: "http://127.0.0.1/Items/m1/Images/Primary?tag=t1")!
        let failURL = URL(string: "http://127.0.0.1/Items/m2/Images/Primary?tag=t2")!
        let corruptURL = URL(string: "http://127.0.0.1/Items/m3/Images/Primary?tag=t3")!

        let cache1 = ImageCache(directory: dir, diagnostics: diag) { url in
            _ = await loadCounter.increment()
            if url == okURL {
                return png
            }
            if url == corruptURL {
                return Data("not-an-image".utf8)
            }
            throw StubError.notFound
        }

        // 1. Network hit
        let first = await cache1.image(for: okURL, maxPixel: 360)
        XCTAssertNotNil(first)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(network: 1))

        // 2. Memory hit
        let second = await cache1.image(for: okURL, maxPixel: 360)
        XCTAssertNotNil(second)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(memory: 1, network: 1))
        let countAfterMem = await loadCounter.count()
        XCTAssertEqual(countAfterMem, 1)

        // 3. Disk hit using a fresh ImageCache sharing the same folder
        let cache2 = ImageCache(directory: dir, diagnostics: diag) { _ in
            XCTFail("Disk hit should not invoke loader")
            throw StubError.notFound
        }
        let fromDisk = await cache2.image(for: okURL, maxPixel: 360)
        XCTAssertNotNil(fromDisk)
        XCTAssertEqual(
            diag.snapshot().images,
            VeleDiagnostics.ImageCounters(memory: 1, disk: 1, network: 1)
        )

        // 4. Failed (404 error) and failed (decode failure)
        let failed404 = await cache1.image(for: failURL, maxPixel: 360)
        XCTAssertNil(failed404)
        let failedDecode = await cache1.image(for: corruptURL, maxPixel: 360)
        XCTAssertNil(failedDecode)
        XCTAssertEqual(
            diag.snapshot().images,
            VeleDiagnostics.ImageCounters(memory: 1, disk: 1, network: 1, failed: 2)
        )
    }

    func testImageCacheCancelledCallRecordsNothing() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = try makeValidPNGData()
        let diag = VeleDiagnostics()
        let started = Counter()
        let gate = Gate()
        let slowURL = URL(string: "http://127.0.0.1/Items/slow/Images/Primary?tag=slow")!
        let cachedURL = URL(string: "http://127.0.0.1/Items/cached/Images/Primary?tag=cached")!

        let cache = ImageCache(directory: dir, diagnostics: diag) { url in
            if url == cachedURL {
                return png
            }
            _ = await started.increment()
            await gate.wait()
            try Task.checkCancellation()
            return png
        }

        // Prime memory cache so we can verify an already-cancelled call does not record memory.
        let primed = await cache.image(for: cachedURL, maxPixel: 360)
        XCTAssertNotNil(primed)
        diag.reset()

        // Already-cancelled task records nothing.
        let preCancelled = Task<NSImage?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.image(for: cachedURL, maxPixel: 360)
        }
        let preResult = await preCancelled.value
        XCTAssertNil(preResult)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters())

        // In-flight task cancelled before completion records nothing.
        let inFlight = Task<NSImage?, Never> {
            await cache.image(for: slowURL, maxPixel: 360)
        }
        await started.waitUntil(atLeast: 1)
        inFlight.cancel()
        await gate.signal()
        let cancelledResult = await inFlight.value
        XCTAssertNil(cancelledResult)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters())
    }

    func testImageCacheSharedLoadRecordsOutcomeForEachCaller() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = try makeValidPNGData()
        let diag = VeleDiagnostics()
        let successURL = URL(string: "http://127.0.0.1/Items/shared-ok/Images/Primary?tag=ok")!
        let failureURL = URL(string: "http://127.0.0.1/Items/shared-fail/Images/Primary?tag=bad")!
        let successLoads = Counter()
        let failureLoads = Counter()
        let successGate = Gate()
        let failureGate = Gate()

        let cache = ImageCache(directory: dir, diagnostics: diag) { url in
            if url == successURL {
                _ = await successLoads.increment()
                await successGate.wait()
                return png
            }
            _ = await failureLoads.increment()
            await failureGate.wait()
            throw StubError.notFound
        }

        // Two callers share one successful network load -> both record .network.
        let taskA = Task { await cache.image(for: successURL, maxPixel: 360) }
        let taskB = Task { await cache.image(for: successURL, maxPixel: 360) }
        await successLoads.waitUntil(atLeast: 1)
        try await waitForWaiters(in: cache, url: successURL, maxPixel: 360, count: 2)
        await successGate.signal()
        let resA = await taskA.value
        let resB = await taskB.value
        XCTAssertNotNil(resA)
        XCTAssertNotNil(resB)
        let okLoadCount = await successLoads.count()
        XCTAssertEqual(okLoadCount, 1)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(network: 2))

        // Two callers share one failing load -> both record .failed.
        let failA = Task { await cache.image(for: failureURL, maxPixel: 360) }
        let failB = Task { await cache.image(for: failureURL, maxPixel: 360) }
        await failureLoads.waitUntil(atLeast: 1)
        try await waitForWaiters(in: cache, url: failureURL, maxPixel: 360, count: 2)
        await failureGate.signal()
        let failResA = await failA.value
        let failResB = await failB.value
        XCTAssertNil(failResA)
        XCTAssertNil(failResB)
        let badLoadCount = await failureLoads.count()
        XCTAssertEqual(badLoadCount, 1)
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(network: 2, failed: 2))
    }

    func testImageCacheSharedLoadCancelledWaiterRecordsNothingWhilePeerRecordsNetwork() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = try makeValidPNGData()
        let diag = VeleDiagnostics()
        let sharedURL = URL(string: "http://127.0.0.1/Items/shared-cancel/Images/Primary?tag=sc")!
        let loads = Counter()
        let gate = Gate()

        let cache = ImageCache(directory: dir, diagnostics: diag) { _ in
            _ = await loads.increment()
            await gate.wait()
            return png
        }

        let surviving = Task { await cache.image(for: sharedURL, maxPixel: 360) }
        let cancelled = Task { await cache.image(for: sharedURL, maxPixel: 360) }
        await loads.waitUntil(atLeast: 1)
        try await waitForWaiters(in: cache, url: sharedURL, maxPixel: 360, count: 2)
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        XCTAssertNil(cancelledResult)

        await gate.signal()
        let survivingResult = await surviving.value
        XCTAssertNotNil(survivingResult)

        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(network: 1))
    }

    func testPosterCheckRulesForTaggedUntaggedAndNilAddresses() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = try makeValidPNGData()
        let diag = VeleDiagnostics()

        let okPrimary = URL(string: "http://127.0.0.1/Items/m1/Images/Primary?tag=p1")!
        let okUntagged = URL(string: "http://127.0.0.1/Items/m2/Images/Primary?maxWidth=320")!
        let failMoviePrimary = URL(string: "http://127.0.0.1/Items/m3/Images/Primary?tag=p3")!
        let failSeriesPrimary = URL(string: "http://127.0.0.1/Items/series1/Images/Primary?tag=s1")!
        let failBackdrop = URL(string: "http://127.0.0.1/Items/m4/Images/Backdrop?tag=b4")!
        let failThumb = URL(string: "http://127.0.0.1/Items/s2/Images/Thumb?tag=th2")!
        let failNoTag = URL(string: "http://127.0.0.1/Items/m5/Images/Primary?maxWidth=320")!
        let failEmptyTag = URL(string: "http://127.0.0.1/Items/m6/Images/Primary?tag=")!
        let failBlankTag = URL(string: "http://127.0.0.1/Items/m7/Images/Primary?tag=%20")!

        let cache = ImageCache(directory: dir, diagnostics: diag) { url in
            if url == okPrimary || url == okUntagged {
                return png
            }
            throw StubError.notFound
        }

        let urls: [URL?] = [
            okPrimary,         // realPoster (network)
            okUntagged,        // realPoster (network)
            failMoviePrimary,  // failedImage (tagged 404)
            failSeriesPrimary, // failedImage (series image tagged 404)
            failBackdrop,      // failedImage (backdrop tagged 404)
            failThumb,         // failedImage (thumb tagged 404)
            failNoTag,         // placeholder (no tag 404)
            failEmptyTag,      // placeholder (empty tag 404)
            failBlankTag,      // placeholder (blank tag 404)
            nil,               // placeholder (no address -> records placeholder in diagnostics)
        ]

        let counts = await SelfTestRunner.countPosters(
            urls: urls,
            imageCache: cache,
            diagnostics: diag,
            maxConcurrency: 4
        )

        XCTAssertEqual(counts.realPosters, 2)
        XCTAssertEqual(counts.failedImages, 4)
        XCTAssertEqual(counts.placeholders, 4)

        // Diagnostics recorded: 2 network hits, 7 failed image loads, 1 nil-address placeholder.
        XCTAssertEqual(
            diag.snapshot().images,
            VeleDiagnostics.ImageCounters(network: 2, failed: 7, placeholder: 1)
        )
    }

    func testPosterCheckWithoutAddressRecordsPlaceholder() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let diag = VeleDiagnostics()
        let cache = ImageCache(directory: dir, diagnostics: diag) { _ in
            XCTFail("Loader must not be called for nil URL")
            throw StubError.notFound
        }

        let counts = await SelfTestRunner.countPosters(
            urls: [nil, nil],
            imageCache: cache,
            diagnostics: diag
        )

        XCTAssertEqual(counts, SelfTestRunner.PosterCounts(realPosters: 0, placeholders: 2, failedImages: 0))
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(placeholder: 2))
    }
}
