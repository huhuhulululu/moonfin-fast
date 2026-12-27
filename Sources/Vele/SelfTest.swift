import AppKit
import CryptoKit
import Foundation
import VeleCore

struct SelfTestConfig: Sendable {
    let outputPath: String
    let snapshotPath: String?
    let timeout: TimeInterval
    // Capture the executable at startup, before the refresh can outlive a deployment.
    let binarySha256 = SelfTestRunner.computeBinarySha256()

    static func parseOrExit(arguments: [String]) -> SelfTestConfig? {
        var outputPath: String?
        var snapshotPath: String?
        var timeout: TimeInterval = 40.0
        var hasSelfTest = false

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--selftest" {
                hasSelfTest = true
                guard i + 1 < arguments.count, !arguments[i + 1].isEmpty else {
                    SelfTestRunner.failStderr("selftest: missing path for --selftest")
                    exit(2)
                }
                outputPath = arguments[i + 1]
                i += 2
            } else if arg.hasPrefix("--selftest=") {
                hasSelfTest = true
                let val = String(arg.dropFirst("--selftest=".count))
                guard !val.isEmpty else {
                    SelfTestRunner.failStderr("selftest: missing path for --selftest")
                    exit(2)
                }
                outputPath = val
                i += 1
            } else if arg == "--snapshot" {
                guard i + 1 < arguments.count, !arguments[i + 1].isEmpty else {
                    SelfTestRunner.failStderr("selftest: missing path for --snapshot")
                    exit(2)
                }
                snapshotPath = arguments[i + 1]
                i += 2
            } else if arg.hasPrefix("--snapshot=") {
                let val = String(arg.dropFirst("--snapshot=".count))
                guard !val.isEmpty else {
                    SelfTestRunner.failStderr("selftest: missing path for --snapshot")
                    exit(2)
                }
                snapshotPath = val
                i += 1
            } else if arg == "--selftest-timeout" {
                guard i + 1 < arguments.count,
                      let parsed = Double(arguments[i + 1]),
                      parsed.isFinite, parsed > 0 else {
                    SelfTestRunner.failStderr("selftest: invalid value for --selftest-timeout")
                    exit(2)
                }
                timeout = parsed
                i += 2
            } else if arg.hasPrefix("--selftest-timeout=") {
                let raw = String(arg.dropFirst("--selftest-timeout=".count))
                guard let parsed = Double(raw), parsed.isFinite, parsed > 0 else {
                    SelfTestRunner.failStderr("selftest: invalid value for --selftest-timeout")
                    exit(2)
                }
                timeout = parsed
                i += 1
            } else {
                i += 1
            }
        }

        guard hasSelfTest, let out = outputPath else { return nil }
        return SelfTestConfig(outputPath: out, snapshotPath: snapshotPath, timeout: timeout)
    }
}

struct SelfTestReport: Codable {
    struct WindowInfo: Codable {
        let visible: Bool
        let width: Int
        let height: Int
    }

    struct TimingInfo: Codable {
        let firstPaintMs: Int
        let refreshMs: Int
        let endpoints: [VeleDiagnostics.EndpointRecord]
    }

    struct RowInfo: Codable {
        let id: String
        let items: Int
        let realPosters: Int
        let placeholders: Int
        let failedImages: Int
    }

    struct HomeInfo: Codable {
        let libraries: Int
        let rows: [RowInfo]
        let refreshFailures: [String]
    }

    let version: Int
    let bundleId: String
    let pid: Int32
    let launchedAtISO: String
    let binarySha256: String
    let window: WindowInfo
    let timing: TimingInfo
    let home: HomeInfo
    let images: VeleDiagnostics.ImageCounters
}

private final class SelfTestExitGate: @unchecked Sendable {
    static let shared = SelfTestExitGate()
    private let lock = NSLock()
    private var finished = false

    func finish(code: Int32, message: String? = nil) -> Never {
        let shouldExit: Bool = lock.withLock {
            if finished { return false }
            finished = true
            return true
        }
        if !shouldExit {
            // Another thread is already terminating the process.
            Thread.sleep(forTimeInterval: 1.0)
            _exit(code)
        }
        if let message, !message.isEmpty {
            SelfTestRunner.failStderr(message)
        }
        fflush(stdout)
        fflush(stderr)
        exit(code)
    }
}

enum SelfTestRunner {
    @MainActor private static var started = false

    static func failStderr(_ message: String) {
        if let data = (message + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    static func armWatchdog(config: SelfTestConfig) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + config.timeout) {
            SelfTestExitGate.shared.finish(
                code: 1,
                message: "selftest: timed out after \(Int(config.timeout.rounded()))s"
            )
        }
    }

    enum RefreshState: Equatable, Sendable {
        case running
        case succeeded
        case failed
    }

    static func refreshState(
        refreshMs: Int,
        isLoading: Bool,
        homeError: String?
    ) -> RefreshState {
        if isLoading {
            return .running
        }
        if homeError != nil {
            return .failed
        }
        if refreshMs >= 0 {
            return .succeeded
        }
        return .running
    }

    private static func isHTTP2xx(_ status: Int) -> Bool {
        (200..<300).contains(status)
    }

    static func homeRefreshFailures(
        endpoints: [VeleDiagnostics.EndpointRecord],
        eligibleLibraryCount: Int
    ) -> [String] {
        var failures: [String] = []
        for name in ["views", "resume", "nextup"] {
            guard let last = endpoints.last(where: { $0.name == name }),
                  isHTTP2xx(last.status) else {
                failures.append(name)
                continue
            }
        }

        let latestRecords = endpoints.filter { $0.name == "latest" }
        let hasLatestFailureStatus = latestRecords.contains { record in
            !isHTTP2xx(record.status) && record.status != 404
        }
        let latestSuccessCount = latestRecords.reduce(0) { count, record in
            count + (isHTTP2xx(record.status) ? 1 : 0)
        }
        if hasLatestFailureStatus || latestSuccessCount < max(0, eligibleLibraryCount) {
            failures.append("latest")
        }

        return failures
    }

    @MainActor
    static func run(config: SelfTestConfig, state: AppState, launchedAt: Date) async {
        guard !started else { return }
        started = true

        let deadline = Date().addingTimeInterval(config.timeout)
        NSApp.activate(ignoringOtherApps: true)

        // Wait until home refresh has finished (or failed / timed out).
        var status = refreshState(
            refreshMs: state.refreshMs,
            isLoading: state.isLoading,
            homeError: state.homeError
        )
        while status == .running && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            status = refreshState(
                refreshMs: state.refreshMs,
                isLoading: state.isLoading,
                homeError: state.homeError
            )
        }

        if status == .running {
            SelfTestExitGate.shared.finish(
                code: 1,
                message: "selftest: timed out waiting for home refresh"
            )
        }

        let initialDiagnostics = VeleDiagnostics.shared.snapshot()
        let initialFailures = homeRefreshFailures(
            endpoints: initialDiagnostics.endpoints,
            eligibleLibraryCount: VeleHomeLoader.eligibleLibraries(state.libraries).count
        )
        if status == .failed || !initialFailures.isEmpty {
            let report = buildReport(
                state: state,
                binarySha256: config.binarySha256,
                launchedAt: launchedAt,
                window: activeWindow(),
                rows: [],
                diagnostics: initialDiagnostics,
                refreshState: status
            )
            try? writeReport(report, to: config.outputPath)
            SelfTestExitGate.shared.finish(code: 1, message: "selftest: home refresh failed")
        }

        // Wait briefly for the window to appear if home refresh finished very fast.
        let windowWaitDeadline = min(deadline, Date().addingTimeInterval(5.0))
        while activeWindow() == nil && Date() < windowWaitDeadline {
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let rowReports = await evaluateRows(rows: state.rows, client: state.client)

        if let window = activeWindow() {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 150_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        let window = activeWindow()
        let finalStatus = refreshState(
            refreshMs: state.refreshMs,
            isLoading: state.isLoading,
            homeError: state.homeError
        )
        let report = buildReport(
            state: state,
            binarySha256: config.binarySha256,
            launchedAt: launchedAt,
            window: window,
            rows: rowReports,
            diagnostics: VeleDiagnostics.shared.snapshot(),
            refreshState: finalStatus
        )

        var snapshotError: String?
        if let snapshotPath = config.snapshotPath, let window {
            do {
                try captureSnapshot(window: window, to: snapshotPath)
            } catch {
                snapshotError = "selftest: snapshot failed: \(error.localizedDescription)"
            }
        }

        do {
            try writeReport(report, to: config.outputPath)
        } catch {
            SelfTestExitGate.shared.finish(
                code: 1,
                message: "selftest: failed to write report: \(error.localizedDescription)"
            )
        }

        if finalStatus == .failed || !report.home.refreshFailures.isEmpty {
            SelfTestExitGate.shared.finish(code: 1, message: "selftest: home refresh failed")
        }

        if !report.window.visible {
            SelfTestExitGate.shared.finish(code: 2, message: "selftest: no visible window on screen")
        }

        if let snapshotError {
            SelfTestExitGate.shared.finish(code: 3, message: snapshotError)
        }

        SelfTestExitGate.shared.finish(code: 0)
    }

    @MainActor
    private static func activeWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, isOnScreen(key) {
            return key
        }
        if let main = NSApp.mainWindow, isOnScreen(main) {
            return main
        }
        return NSApp.windows.first { isOnScreen($0) }
    }

    @MainActor
    private static func isOnScreen(_ window: NSWindow) -> Bool {
        window.isVisible
            && !window.isMiniaturized
            && window.contentView != nil
            && VeleDiagnostics.intersectsScreen(window.frame, screens: NSScreen.screens.map(\.frame))
    }

    static func makeReport(
        bundleId: String,
        pid: Int32,
        launchedAt: Date,
        binarySha256: String,
        window: SelfTestReport.WindowInfo,
        firstPaintMs: Int,
        refreshMs: Int,
        libraries: [VeleItem],
        rows: [SelfTestReport.RowInfo],
        diagnostics: VeleDiagnostics.Snapshot,
        refreshState: RefreshState
    ) -> SelfTestReport {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        var refreshFailures = homeRefreshFailures(
            endpoints: diagnostics.endpoints,
            eligibleLibraryCount: VeleHomeLoader.eligibleLibraries(libraries).count
        )
        if refreshState == .failed && refreshFailures.isEmpty {
            refreshFailures = ["home"]
        }

        return SelfTestReport(
            version: 1,
            bundleId: bundleId,
            pid: pid,
            launchedAtISO: formatter.string(from: launchedAt),
            binarySha256: binarySha256,
            window: window,
            timing: SelfTestReport.TimingInfo(
                firstPaintMs: firstPaintMs,
                refreshMs: refreshMs,
                endpoints: diagnostics.endpoints
            ),
            home: SelfTestReport.HomeInfo(
                libraries: libraries.count,
                rows: rows,
                refreshFailures: refreshFailures
            ),
            images: diagnostics.images
        )
    }

    @MainActor
    private static func buildReport(
        state: AppState,
        binarySha256: String,
        launchedAt: Date,
        window: NSWindow?,
        rows: [SelfTestReport.RowInfo],
        diagnostics: VeleDiagnostics.Snapshot,
        refreshState: RefreshState
    ) -> SelfTestReport {
        let windowInfo: SelfTestReport.WindowInfo
        if let window, isOnScreen(window) {
            windowInfo = SelfTestReport.WindowInfo(
                visible: true,
                width: Int(window.frame.width.rounded()),
                height: Int(window.frame.height.rounded())
            )
        } else {
            windowInfo = SelfTestReport.WindowInfo(visible: false, width: 0, height: 0)
        }

        return makeReport(
            bundleId: Bundle.main.bundleIdentifier ?? "unknown",
            pid: ProcessInfo.processInfo.processIdentifier,
            launchedAt: launchedAt,
            binarySha256: binarySha256,
            window: windowInfo,
            firstPaintMs: state.firstPaintMs,
            refreshMs: state.refreshMs,
            libraries: state.libraries,
            rows: rows,
            diagnostics: diagnostics,
            refreshState: refreshState
        )
    }

    struct PosterCounts: Equatable, Sendable {
        let realPosters: Int
        let placeholders: Int
        let failedImages: Int
    }

    private enum PosterCheckOutcome: Sendable {
        case realPoster
        case placeholder
        case failedImage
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

    @MainActor
    private static func evaluateRows(
        rows: [VeleHomeRow],
        client: VeleClient?
    ) async -> [SelfTestReport.RowInfo] {
        var result: [SelfTestReport.RowInfo] = []
        var latestIndex = 0
        var otherIndex = 0

        for row in rows {
            let genericId: String
            if row.id == "resume" || row.id == "nextup" {
                genericId = row.id
            } else if row.id.hasPrefix("latest-") {
                genericId = "latest-\(latestIndex)"
                latestIndex += 1
            } else {
                genericId = "row-\(otherIndex)"
                otherIndex += 1
            }

            let sample = Array(row.items.prefix(20))
            let urls: [URL?] = sample.map { item in
                client.flatMap { VeleImageURLs.cardURL(for: item, client: $0) }
            }

            let counts = await countPosters(urls: urls, maxConcurrency: 8)
            result.append(
                SelfTestReport.RowInfo(
                    id: genericId,
                    items: row.items.count,
                    realPosters: counts.realPosters,
                    placeholders: counts.placeholders,
                    failedImages: counts.failedImages
                )
            )
        }

        return result
    }

    static func countPosters(
        urls: [URL?],
        imageCache: ImageCache = .shared,
        diagnostics: VeleDiagnostics = .shared,
        maxConcurrency: Int = 8
    ) async -> PosterCounts {
        var realPosters = 0
        var placeholders = 0
        var failedImages = 0
        let limit = max(1, maxConcurrency)

        await withTaskGroup(of: PosterCheckOutcome.self) { group in
            var iterator = urls.makeIterator()
            var active = 0

            func consume(_ outcome: PosterCheckOutcome) {
                switch outcome {
                case .realPoster:
                    realPosters += 1
                case .placeholder:
                    placeholders += 1
                case .failedImage:
                    failedImages += 1
                }
            }

            while let url = iterator.next() {
                if active >= limit {
                    if let outcome = await group.next() {
                        consume(outcome)
                    }
                    active -= 1
                }
                group.addTask {
                    guard let url else {
                        diagnostics.recordImage(outcome: .placeholder)
                        return .placeholder
                    }
                    if await imageCache.image(for: url, maxPixel: 360) != nil {
                        return .realPoster
                    }
                    return hasNonEmptyImageTag(url) ? .failedImage : .placeholder
                }
                active += 1
            }

            while active > 0 {
                if let outcome = await group.next() {
                    consume(outcome)
                }
                active -= 1
            }
        }

        return PosterCounts(
            realPosters: realPosters,
            placeholders: placeholders,
            failedImages: failedImages
        )
    }

    @MainActor
    private static func captureSnapshot(window: NSWindow, to path: String) throws {
        guard let contentView = window.contentView else {
            throw NSError(
                domain: "VeleSelfTest",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "window has no contentView"]
            )
        }
        contentView.layoutSubtreeIfNeeded()
        let bounds = contentView.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw NSError(
                domain: "VeleSelfTest",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "bitmapImageRepForCachingDisplay returned nil"]
            )
        }
        contentView.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "VeleSelfTest",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"]
            )
        }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: url, options: .atomic)
    }

    static func writeReport(_ report: SelfTestReport, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    fileprivate static func computeBinarySha256() -> String {
        let binaryURL = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        guard let handle = try? FileHandle(forReadingFrom: binaryURL) else {
            return ""
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return ""
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
