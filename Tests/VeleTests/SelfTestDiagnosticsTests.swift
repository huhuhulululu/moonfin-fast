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

        // Diagnostics recorded: 2 network hits, 4 tagged failed image loads, 4 placeholders (3 untagged/blank + 1 nil).
        XCTAssertEqual(
            diag.snapshot().images,
            VeleDiagnostics.ImageCounters(network: 2, failed: 4, placeholder: 4)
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

    func testImageCacheClassifiesFailedAndPlaceholderByTag() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let diag = VeleDiagnostics()
        let cache = ImageCache(directory: dir, diagnostics: diag) { _ in
            throw StubError.notFound
        }

        let untaggedURLs = [
            URL(string: "http://127.0.0.1/Items/m1/Images/Primary?maxWidth=320")!,
            URL(string: "http://127.0.0.1/Items/m2/Images/Primary?tag=")!,
            URL(string: "http://127.0.0.1/Items/m3/Images/Primary?tag=%20")!,
        ]
        for url in untaggedURLs {
            XCTAssertFalse(ImageCache.hasNonEmptyImageTag(url))
            XCTAssertEqual(ImageCache.hasNonEmptyImageTag(url), SelfTestRunner.hasNonEmptyImageTag(url))
            let img = await cache.image(for: url, maxPixel: 360)
            XCTAssertNil(img)
        }
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(failed: 0, placeholder: 3))

        let taggedURLs = [
            URL(string: "http://127.0.0.1/Items/m4/Images/Primary?tag=p4")!,
            URL(string: "http://127.0.0.1/Items/series1/Images/Primary?tag=s1")!,
            URL(string: "http://127.0.0.1/Items/m5/Images/Backdrop?tag=b5")!,
            URL(string: "http://127.0.0.1/Items/s2/Images/Thumb?tag=th2")!,
        ]
        for url in taggedURLs {
            XCTAssertTrue(ImageCache.hasNonEmptyImageTag(url))
            XCTAssertEqual(ImageCache.hasNonEmptyImageTag(url), SelfTestRunner.hasNonEmptyImageTag(url))
            let img = await cache.image(for: url, maxPixel: 360)
            XCTAssertNil(img)
        }
        XCTAssertEqual(diag.snapshot().images, VeleDiagnostics.ImageCounters(failed: 4, placeholder: 3))
    }

    func testRefreshStateDecisionRules() {
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: -1, isLoading: true, homeError: nil),
            .running
        )
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 0, isLoading: true, homeError: nil),
            .running
        )
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 120, isLoading: true, homeError: "synthetic error"),
            .running
        )

        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 0, isLoading: false, homeError: nil),
            .succeeded
        )
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 240, isLoading: false, homeError: nil),
            .succeeded
        )

        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 0, isLoading: false, homeError: "synthetic error"),
            .failed
        )
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: 185, isLoading: false, homeError: "synthetic error"),
            .failed
        )
        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: -1, isLoading: false, homeError: "synthetic error"),
            .failed
        )

        XCTAssertEqual(
            SelfTestRunner.refreshState(refreshMs: -1, isLoading: false, homeError: nil),
            .running
        )
    }

    func testNormalizedRowIdsUseEligibleLibraryPositions() {
        let libraries = [
            VeleItem(id: "lib-music", name: "Audio", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "lib-alpha", name: "Alpha", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "lib-beta", name: "Beta", type: "CollectionFolder", collectionType: "tvshows"),
            VeleItem(id: "lib-gamma", name: "Gamma", type: "CollectionFolder", collectionType: "movies"),
        ]
        let rows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: []),
            VeleHomeRow(id: "latest-lib-beta", title: "最新 · Beta", items: []),
            VeleHomeRow(id: "latest-lib-gamma", title: "最新 · Gamma", items: []),
        ]

        let ids = SelfTestRunner.normalizedRowIds(for: rows, libraries: libraries)
        XCTAssertEqual(ids, ["resume", "latest-1", "latest-2"])
        for id in ids {
            XCTAssertFalse(id.contains("lib-"))
            XCTAssertFalse(id.contains("Beta"))
            XCTAssertFalse(id.contains("Gamma"))
        }

        // Legacy cached latest row with empty libraries still gets a generic latest-0 identifier.
        let fallbackIds = SelfTestRunner.normalizedRowIds(
            for: [VeleHomeRow(id: "latest-cached-secret", title: "Cached", items: [])],
            libraries: []
        )
        XCTAssertEqual(fallbackIds, ["latest-0"])
    }

    func testReportUsesRefreshFailuresAndIgnoresEndpointRecords() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let libraries = [
            VeleItem(id: "lib-1", name: "Library A", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "lib-2", name: "Library B", type: "CollectionFolder", collectionType: "music"),
        ]
        let cancelledRemovedEndpoints = [
            VeleDiagnostics.EndpointRecord(name: "views", ms: 10, status: 200),
            VeleDiagnostics.EndpointRecord(name: "resume", ms: 12, status: 200),
            VeleDiagnostics.EndpointRecord(name: "nextup", ms: 14, status: 200),
            VeleDiagnostics.EndpointRecord(name: "latest", ms: 15, status: -1),
            VeleDiagnostics.EndpointRecord(name: "latest", ms: 16, status: 200),
        ]
        let windowInfo = SelfTestReport.WindowInfo(visible: true, width: 1280, height: 800)

        // 1. Clean refresh with cancelled removed library (-1 in endpoints) writes empty refreshFailures.
        let okReport = SelfTestRunner.makeReport(
            bundleId: "org.vele.app.next",
            pid: 42,
            launchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            binarySha256: String(repeating: "a", count: 64),
            window: windowInfo,
            firstPaintMs: 50,
            refreshMs: 120,
            libraries: libraries,
            rows: [],
            diagnostics: VeleDiagnostics.Snapshot(
                endpoints: cancelledRemovedEndpoints,
                images: VeleDiagnostics.ImageCounters()
            ),
            refreshFailures: [],
            refreshState: .succeeded
        )
        let okPath = dir.appendingPathComponent("ok.json").path
        try SelfTestRunner.writeReport(okReport, to: okPath)
        let okJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: okPath))) as? [String: Any]
        )
        XCTAssertEqual(okJSON["version"] as? Int, 1)
        let okHome = try XCTUnwrap(okJSON["home"] as? [String: Any])
        XCTAssertEqual(okHome["libraries"] as? Int, 2)
        XCTAssertEqual(okHome["refreshFailures"] as? [String], [])

        // 2. Refresh error with empty refreshFailures falls back to ["home"].
        let homeErrorReport = SelfTestRunner.makeReport(
            bundleId: "org.vele.app.next",
            pid: 42,
            launchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            binarySha256: String(repeating: "a", count: 64),
            window: windowInfo,
            firstPaintMs: 50,
            refreshMs: 120,
            libraries: libraries,
            rows: [],
            diagnostics: VeleDiagnostics.Snapshot(endpoints: [], images: VeleDiagnostics.ImageCounters()),
            refreshFailures: [],
            refreshState: .failed
        )
        XCTAssertEqual(homeErrorReport.home.refreshFailures, ["home"])

        // 3. Refresh error with non-empty refreshFailures preserves the list without adding "home".
        let viewsFailReport = SelfTestRunner.makeReport(
            bundleId: "org.vele.app.next",
            pid: 42,
            launchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            binarySha256: String(repeating: "a", count: 64),
            window: windowInfo,
            firstPaintMs: 50,
            refreshMs: 120,
            libraries: libraries,
            rows: [],
            diagnostics: VeleDiagnostics.Snapshot(endpoints: [], images: VeleDiagnostics.ImageCounters()),
            refreshFailures: ["views"],
            refreshState: .failed
        )
        XCTAssertEqual(viewsFailReport.home.refreshFailures, ["views"])

        // 4. Failed call in refreshFailures is preserved even when all endpoint records are 200.
        let all200 = [
            VeleDiagnostics.EndpointRecord(name: "views", ms: 10, status: 200),
            VeleDiagnostics.EndpointRecord(name: "resume", ms: 12, status: 200),
            VeleDiagnostics.EndpointRecord(name: "nextup", ms: 14, status: 200),
            VeleDiagnostics.EndpointRecord(name: "latest", ms: 16, status: 200),
        ]
        let latestFailReport = SelfTestRunner.makeReport(
            bundleId: "org.vele.app.next",
            pid: 42,
            launchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            binarySha256: String(repeating: "a", count: 64),
            window: windowInfo,
            firstPaintMs: 50,
            refreshMs: 120,
            libraries: libraries,
            rows: [],
            diagnostics: VeleDiagnostics.Snapshot(endpoints: all200, images: VeleDiagnostics.ImageCounters()),
            refreshFailures: ["latest-0"],
            refreshState: .succeeded
        )
        XCTAssertEqual(latestFailReport.home.refreshFailures, ["latest-0"])
    }

    func testReportAndAcceptScriptIntegration() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let acceptScript = repoRoot.appendingPathComponent("scripts/accept.sh")
        let pngData = try makeValidPNGData()
        let pngHex = pngData.map { String(format: "%02x", $0) }.joined()

        let libraries = [
            VeleItem(id: "lib-0", name: "Library 0", type: "CollectionFolder", collectionType: "movies"),
        ]
        let rows = [
            SelfTestReport.RowInfo(
                id: "latest-0",
                items: 1,
                realPosters: 1,
                placeholders: 0,
                failedImages: 0
            ),
        ]
        let diagnostics = VeleDiagnostics.Snapshot(
            endpoints: [
                VeleDiagnostics.EndpointRecord(name: "views", ms: 10, status: 200),
                VeleDiagnostics.EndpointRecord(name: "resume", ms: 12, status: 200),
                VeleDiagnostics.EndpointRecord(name: "nextup", ms: 14, status: 200),
            ],
            images: VeleDiagnostics.ImageCounters(network: 1, failed: 1, placeholder: 0)
        )

        func runCase(name: String, refreshFailures: [String], expectedPass: Bool) throws {
            let caseDir = dir.appendingPathComponent(name, isDirectory: true)
            let acceptDir = caseDir.appendingPathComponent("accept", isDirectory: true)
            let appDir = caseDir.appendingPathComponent("Candidate.app", isDirectory: true)
            let binaryURL = appDir.appendingPathComponent("Contents/MacOS/Vele")
            try FileManager.default.createDirectory(at: acceptDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: binaryURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let templateURL = caseDir.appendingPathComponent("template-report.json")
            let report = SelfTestRunner.makeReport(
                bundleId: "org.vele.app.next",
                pid: 1,
                launchedAt: Date(timeIntervalSince1970: 1_700_000_000),
                binarySha256: String(repeating: "0", count: 64),
                window: SelfTestReport.WindowInfo(visible: true, width: 1280, height: 800),
                firstPaintMs: 40,
                refreshMs: 90,
                libraries: libraries,
                rows: rows,
                diagnostics: diagnostics,
                refreshFailures: refreshFailures,
                refreshState: .succeeded
            )
            try SelfTestRunner.writeReport(report, to: templateURL.path)

            let script = """
            #!/usr/bin/env python3
            import hashlib, json, os, pathlib, sys
            assert sys.argv[1] == "--selftest" and sys.argv[3] == "--snapshot"
            data = json.loads(pathlib.Path(\(String(reflecting: templateURL.path))).read_text())
            data["pid"] = os.getpid()
            data["binarySha256"] = hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest()
            pathlib.Path(sys.argv[2]).write_text(json.dumps(data))
            pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("\(pngHex)"))
            """
            try script.write(to: binaryURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [
                "-c",
                "function /usr/bin/log { return 0; }; source \"$1\"",
                "bash",
                acceptScript.path,
            ]
            var env = ProcessInfo.processInfo.environment
            env["VELE_NEXT_APP"] = appDir.path
            env["VELE_ACCEPT_DIR"] = acceptDir.path
            proc.environment = env
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            try proc.run()
            proc.waitUntilExit()

            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(proc.terminationStatus, expectedPass ? 0 : 1, "\(name): \(output)")

            let resultData = try Data(contentsOf: acceptDir.appendingPathComponent("accept-result.json"))
            let resultObj = try XCTUnwrap(JSONSerialization.jsonObject(with: resultData) as? [String: Any])
            XCTAssertEqual(resultObj["pass"] as? Bool, expectedPass, name)

            let checks = try XCTUnwrap(resultObj["checks"] as? [[String: Any]])
            let homeCheck = try XCTUnwrap(checks.first(where: { ($0["name"] as? String) == "home refresh" }))
            XCTAssertEqual(homeCheck["pass"] as? Bool, expectedPass, name)
            let failedImagesCheck = try XCTUnwrap(
                checks.first(where: { ($0["name"] as? String) == "failedImages <= 0" })
            )
            XCTAssertEqual(failedImagesCheck["pass"] as? Bool, true, name)
        }

        try runCase(name: "refresh-failed-with-images-failed-1", refreshFailures: ["latest-0"], expectedPass: false)
        try runCase(name: "refresh-ok-with-images-failed-1", refreshFailures: [], expectedPass: true)
    }
}
