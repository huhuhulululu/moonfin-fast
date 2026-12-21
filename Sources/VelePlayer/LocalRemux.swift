#if canImport(Darwin)
import Darwin
#endif
import Foundation

internal protocol RemuxProcess: AnyObject {
    var processIdentifier: Int32 { get }
    var isRunning: Bool { get }
    func terminateAndWait(gracePeriod: TimeInterval)
}

internal typealias RemuxRedirectResolver = (
    _ url: URL,
    _ registerCancel: @escaping (@escaping () -> Void) -> Bool
) async throws -> URL

internal typealias RemuxProcessLauncher = (
    _ executableURL: URL,
    _ arguments: [String],
    _ outputDir: URL,
    _ onExit: @escaping () -> Void
) throws -> RemuxProcess

internal final class SystemRemuxProcess: RemuxProcess, @unchecked Sendable {
    private let process: Process
    private let exited: DispatchGroup
    private let terminateLock = NSLock()
    private var reaped = false

    init(
        executableURL: URL,
        arguments: [String],
        onExit: @escaping () -> Void
    ) throws {
        let p = Process()
        p.executableURL = executableURL
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice

        let exited = DispatchGroup()
        exited.enter()
        p.terminationHandler = { _ in
            exited.leave()
            onExit()
        }

        do {
            try p.run()
        } catch {
            p.terminationHandler = nil
            exited.leave()
            throw error
        }

        self.process = p
        self.exited = exited
    }

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminateAndWait(gracePeriod: TimeInterval) {
        terminateLock.lock()
        defer { terminateLock.unlock() }
        if reaped { return }

        if process.isRunning {
            process.terminate()
        }

        let waitResult = exited.wait(timeout: .now() + max(0, gracePeriod))
        if waitResult == .timedOut {
            let pid = process.processIdentifier
            if pid > 0 && process.isRunning {
                #if canImport(Darwin)
                _ = Darwin.kill(pid, SIGKILL)
                #endif
            }
            process.waitUntilExit()
            _ = exited.wait(timeout: .now() + 2)
        } else {
            process.waitUntilExit()
        }

        reaped = true
    }
}

public final class LocalRemux: @unchecked Sendable {
    private enum Phase {
        case idle
        case starting
        case running
        case ready
        case terminated
    }

    private struct Waiter {
        let resume: () -> Void
        let timer: DispatchWorkItem
    }

    private struct DetachedResources: @unchecked Sendable {
        let process: RemuxProcess?
        let server: LocalFileServer?
        let dir: URL?
        let redirectCancel: (() -> Void)?
        let waiterResumes: [() -> Void]

        var hasOSResources: Bool {
            process != nil || server != nil || dir != nil
        }
    }

    private static let timerQueue = DispatchQueue(
        label: "org.vele.app.localremux.timer",
        qos: .utility
    )
    private static let teardownQueue = DispatchQueue(
        label: "org.vele.app.localremux.teardown",
        qos: .utility,
        attributes: .concurrent
    )

    private let startSeconds: Double
    private let ffmpegPath: String
    private let checkExecutable: (String) -> Bool
    private let baseDirectory: URL?
    private let redirectResolver: RemuxRedirectResolver
    private let processLauncher: RemuxProcessLauncher
    private let serverFactory: (URL) -> LocalFileServer
    private let readinessPollInterval: TimeInterval
    private let terminateGracePeriod: TimeInterval
    private let clock: () -> TimeInterval
    private let onTempDirCreated: ((URL) -> Void)?
    private let onServerStarted: ((UInt16) -> Void)?

    private let stateLock = NSLock()
    private let teardownGroup = DispatchGroup()

    private var phase: Phase = .idle
    private var dir: URL?
    private var process: RemuxProcess?
    private var server: LocalFileServer?
    private var activeRedirectCancel: (() -> Void)?
    private var wakeToken: UInt64 = 0
    private var waiters: [UUID: Waiter] = [:]

    public convenience init(startSeconds: Double) {
        self.init(
            startSeconds: startSeconds,
            ffmpegPath: "/opt/homebrew/bin/ffmpeg"
        )
    }

    internal init(
        startSeconds: Double,
        ffmpegPath: String = "/opt/homebrew/bin/ffmpeg",
        checkExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        baseDirectory: URL? = nil,
        redirectResolver: @escaping RemuxRedirectResolver = LocalRemux.defaultResolveRedirect,
        processLauncher: @escaping RemuxProcessLauncher = LocalRemux.defaultProcessLauncher,
        serverFactory: @escaping (URL) -> LocalFileServer = { LocalFileServer(dir: $0) },
        readinessPollInterval: TimeInterval = 0.2,
        terminateGracePeriod: TimeInterval = 0.5,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onTempDirCreated: ((URL) -> Void)? = nil,
        onServerStarted: ((UInt16) -> Void)? = nil
    ) {
        self.startSeconds = startSeconds
        self.ffmpegPath = ffmpegPath
        self.checkExecutable = checkExecutable
        self.baseDirectory = baseDirectory
        self.redirectResolver = redirectResolver
        self.processLauncher = processLauncher
        self.serverFactory = serverFactory
        self.readinessPollInterval = readinessPollInterval
        self.terminateGracePeriod = terminateGracePeriod
        self.clock = clock
        self.onTempDirCreated = onTempDirCreated
        self.onServerStarted = onServerStarted
    }

    deinit {
        stop()
    }

    private static func defaultProcessLauncher(
        executableURL: URL,
        arguments: [String],
        outputDir: URL,
        onExit: @escaping () -> Void
    ) throws -> RemuxProcess {
        try SystemRemuxProcess(
            executableURL: executableURL,
            arguments: arguments,
            onExit: onExit
        )
    }

    // 直连流可能 302 到 CDN 域名；ffmpeg 自己跟 302 后 Range 会错乱
    // （读到 ~100KB 就 "File ended prematurely"），先由 URLSession 跟到最终地址再交给 ffmpeg。
    private static func defaultResolveRedirect(
        _ url: URL,
        registerCancel: @escaping (@escaping () -> Void) -> Bool
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            var cancelled = false

            var req = URLRequest(url: url)
            req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            req.timeoutInterval = 10
            let session = URLSession(configuration: .ephemeral)

            let finish: (Result<URL, Error>) -> Void = { result in
                let shouldResume = lock.withLock { () -> Bool in
                    if resumed { return false }
                    resumed = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            let task = session.dataTask(with: req) { _, resp, error in
                session.finishTasksAndInvalidate()
                let wasCancelled = lock.withLock { cancelled }
                if wasCancelled || (error as? URLError)?.code == .cancelled {
                    finish(.failure(CancellationError()))
                    return
                }
                if let resolved = resp?.url {
                    finish(.success(resolved))
                } else {
                    finish(.success(url))
                }
            }

            let cancel: () -> Void = {
                lock.withLock { cancelled = true }
                task.cancel()
                session.invalidateAndCancel()
                finish(.failure(CancellationError()))
            }

            if !registerCancel(cancel) || Task.isCancelled {
                cancel()
                return
            }

            let shouldResumeTask = lock.withLock { !cancelled }
            if shouldResumeTask {
                task.resume()
            }
        }
    }

    private var isTerminated: Bool {
        stateLock.withLock { phase == .terminated }
    }

    private func registerRedirectCancel(_ cancel: @escaping () -> Void) -> Bool {
        stateLock.withLock {
            guard phase == .starting, !Task.isCancelled else {
                return false
            }
            activeRedirectCancel = cancel
            return true
        }
    }

    private func clearRedirectCancel() {
        stateLock.withLock {
            activeRedirectCancel = nil
        }
    }

    private func cancelInFlightStartup() {
        let (redirectCancel, resumes): ((() -> Void)?, [() -> Void]) = stateLock.withLock {
            phase = .terminated
            wakeToken &+= 1
            let cancel = activeRedirectCancel
            activeRedirectCancel = nil
            let current = Array(waiters.values)
            waiters.removeAll()
            for w in current {
                w.timer.cancel()
            }
            return (cancel, current.map(\.resume))
        }
        redirectCancel?()
        for resume in resumes {
            resume()
        }
    }

    private func wakeWaiters() {
        let resumes: [() -> Void] = stateLock.withLock {
            wakeToken &+= 1
            let current = Array(waiters.values)
            waiters.removeAll()
            for w in current {
                w.timer.cancel()
            }
            return current.map(\.resume)
        }
        for resume in resumes {
            resume()
        }
    }

    internal func notifyReadinessSignal() {
        let shouldWake = stateLock.withLock { phase == .running }
        if shouldWake {
            wakeWaiters()
        }
    }

    private func transitionToTerminatedAndDetach(
        extraProcess: RemuxProcess? = nil,
        extraServer: LocalFileServer? = nil,
        extraDir: URL? = nil
    ) -> (resources: DetachedResources, enteredGroup: Bool) {
        stateLock.withLock {
            phase = .terminated
            wakeToken &+= 1

            let detachedProcess = process ?? extraProcess
            let detachedServer = server ?? extraServer
            let detachedDir = dir ?? extraDir
            let redirectCancel = activeRedirectCancel
            let currentWaiters = Array(waiters.values)

            process = nil
            server = nil
            dir = nil
            activeRedirectCancel = nil
            waiters.removeAll()
            for w in currentWaiters {
                w.timer.cancel()
            }

            let resources = DetachedResources(
                process: detachedProcess,
                server: detachedServer,
                dir: detachedDir,
                redirectCancel: redirectCancel,
                waiterResumes: currentWaiters.map(\.resume)
            )
            let entered = resources.hasOSResources
            if entered {
                teardownGroup.enter()
            }
            return (resources, entered)
        }
    }

    private func teardownAsync(
        extraProcess: RemuxProcess? = nil,
        extraServer: LocalFileServer? = nil,
        extraDir: URL? = nil
    ) async {
        let (resources, enteredGroup) = transitionToTerminatedAndDetach(
            extraProcess: extraProcess,
            extraServer: extraServer,
            extraDir: extraDir
        )
        resources.redirectCancel?()
        for resume in resources.waiterResumes {
            resume()
        }

        let group = teardownGroup
        let grace = terminateGracePeriod
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if enteredGroup {
                Self.teardownQueue.async {
                    resources.process?.terminateAndWait(gracePeriod: grace)
                    resources.server?.stop()
                    if let d = resources.dir {
                        try? FileManager.default.removeItem(at: d)
                    }
                    group.leave()
                    group.notify(queue: Self.teardownQueue) {
                        continuation.resume()
                    }
                }
            } else {
                group.notify(queue: Self.teardownQueue) {
                    continuation.resume()
                }
            }
        }
    }

    public func start(sourceURL: URL) async throws -> URL {
        let startDecision: Int = stateLock.withLock {
            if phase == .idle {
                if Task.isCancelled {
                    phase = .terminated
                    return 1
                }
                phase = .starting
                return 0
            }
            return phase == .terminated ? 1 : 2
        }
        if startDecision == 1 {
            await teardownAsync()
            throw CancellationError()
        }
        if startDecision == 2 {
            throw CancellationError()
        }

        guard checkExecutable(ffmpegPath) else {
            await teardownAsync()
            throw RemuxError.ffmpegMissing
        }

        let finalURL: URL
        do {
            finalURL = try await withTaskCancellationHandler {
                try await redirectResolver(sourceURL) { cancel in
                    self.registerRedirectCancel(cancel)
                }
            } onCancel: { [weak self] in
                self?.cancelInFlightStartup()
            }
        } catch {
            clearRedirectCancel()
            await teardownAsync()
            if error is CancellationError || Task.isCancelled || isTerminated {
                throw CancellationError()
            }
            throw error
        }
        clearRedirectCancel()

        if Task.isCancelled || isTerminated {
            await teardownAsync()
            throw CancellationError()
        }

        let fm = FileManager.default
        let base: URL
        if let baseDirectory {
            base = baseDirectory
        } else {
            base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("org.vele.app/remux", isDirectory: true)
        }

        let d: URL
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let sessionDir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            d = sessionDir
        } catch {
            await teardownAsync()
            throw error
        }
        onTempDirCreated?(d)

        let storedDir: Bool = stateLock.withLock {
            guard phase == .starting, !Task.isCancelled else { return false }
            dir = d
            return true
        }
        guard storedDir else {
            await teardownAsync(extraDir: d)
            throw CancellationError()
        }

        var args = ["-hide_banner", "-loglevel", "error", "-nostdin"]
        if startSeconds > 1 { args += ["-ss", String(format: "%.3f", startSeconds)] }
        args += ["-i", finalURL.absoluteString,
                 "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-c", "copy", "-tag:v", "hvc1",
                 "-f", "hls", "-hls_time", "6", "-hls_list_size", "0", "-hls_playlist_type", "event",
                 "-hls_segment_filename", d.appendingPathComponent("seg_%05d.ts").path,
                 d.appendingPathComponent("index.m3u8").path]

        let launchedProcess: RemuxProcess
        do {
            launchedProcess = try processLauncher(
                URL(fileURLWithPath: ffmpegPath),
                args,
                d
            ) { [weak self] in
                self?.wakeWaiters()
            }
        } catch {
            await teardownAsync(extraDir: d)
            throw error
        }

        let storedProcess: Bool = stateLock.withLock {
            guard phase == .starting, !Task.isCancelled else { return false }
            process = launchedProcess
            return true
        }
        guard storedProcess else {
            await teardownAsync(extraProcess: launchedProcess, extraDir: d)
            throw CancellationError()
        }

        let srv = serverFactory(d)
        do {
            try srv.start()
        } catch {
            await teardownAsync(extraDir: d)
            throw error
        }

        let port = srv.port
        onServerStarted?(port)

        let storedServer: Bool = stateLock.withLock {
            guard phase == .starting, !Task.isCancelled else { return false }
            server = srv
            return true
        }
        guard storedServer else {
            await teardownAsync(extraServer: srv, extraDir: d)
            throw CancellationError()
        }

        guard let url = URL(string: "http://127.0.0.1:\(port)/index.m3u8") else {
            await teardownAsync(extraDir: d)
            throw RemuxError.badURL
        }

        let becameRunning: Bool = stateLock.withLock {
            guard phase == .starting, !Task.isCancelled else { return false }
            phase = .running
            return true
        }
        guard becameRunning else {
            await teardownAsync(extraDir: d)
            throw CancellationError()
        }

        return url
    }

    private func isPlaylistReady(at playlist: URL) -> Bool {
        if let text = try? String(contentsOf: playlist, encoding: .utf8), text.contains(".ts") {
            return true
        }
        return false
    }

    private func waitForWakeOrTimeout(since observedToken: UInt64, duration: TimeInterval) async {
        let waiterID = UUID()
        let timerItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let resume: (() -> Void)? = self.stateLock.withLock {
                self.waiters.removeValue(forKey: waiterID)?.resume
            }
            resume?()
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = stateLock.withLock {
                    if wakeToken != observedToken || phase == .terminated || Task.isCancelled {
                        return true
                    }
                    waiters[waiterID] = Waiter(
                        resume: { continuation.resume() },
                        timer: timerItem
                    )
                    Self.timerQueue.asyncAfter(deadline: .now() + max(0, duration), execute: timerItem)
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: { [weak self] in
            self?.wakeWaiters()
        }
    }

    public func waitReady(timeout: TimeInterval = 30) async -> Bool {
        let initial: (phase: Phase, dir: URL?) = stateLock.withLock { (phase, dir) }
        switch initial.phase {
        case .ready:
            return true
        case .idle:
            return false
        case .terminated:
            await teardownAsync()
            return false
        case .starting, .running:
            break
        }
        guard let d = initial.dir else {
            await teardownAsync()
            return false
        }

        let playlist = d.appendingPathComponent("index.m3u8")
        let deadline = clock() + max(0, timeout)

        while true {
            let (tokenBeforeCheck, currentPhase, currentProcess) = stateLock.withLock {
                (wakeToken, phase, process)
            }

            if currentPhase == .ready {
                return true
            }
            if currentPhase == .terminated || Task.isCancelled {
                await teardownAsync()
                return false
            }

            if isPlaylistReady(at: playlist) {
                let markedReady = stateLock.withLock { () -> Bool in
                    guard phase == .running || phase == .ready, !Task.isCancelled else {
                        return false
                    }
                    phase = .ready
                    return true
                }
                if markedReady {
                    return true
                }
                await teardownAsync()
                return false
            }

            if let p = currentProcess, !p.isRunning {
                if isPlaylistReady(at: playlist) {
                    let markedReady = stateLock.withLock { () -> Bool in
                        guard phase == .running || phase == .ready, !Task.isCancelled else {
                            return false
                        }
                        phase = .ready
                        return true
                    }
                    if markedReady {
                        return true
                    }
                }
                await teardownAsync()
                return false
            }

            let remaining = deadline - clock()
            if remaining <= 0 {
                await teardownAsync()
                return false
            }

            let sleepDuration = min(remaining, max(0.005, readinessPollInterval))
            await waitForWakeOrTimeout(since: tokenBeforeCheck, duration: sleepDuration)
        }
    }

    public func stop() {
        let (resources, enteredGroup) = transitionToTerminatedAndDetach()
        resources.redirectCancel?()
        for resume in resources.waiterResumes {
            resume()
        }
        if enteredGroup {
            defer { teardownGroup.leave() }
            resources.process?.terminateAndWait(gracePeriod: terminateGracePeriod)
            resources.server?.stop()
            if let d = resources.dir {
                try? FileManager.default.removeItem(at: d)
            }
        }
        teardownGroup.wait()
    }
}
