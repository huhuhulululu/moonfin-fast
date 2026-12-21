import Darwin
import Foundation
import XCTest
@testable import VelePlayer

final class LocalRemuxLifecycleTests: XCTestCase {
    private let placeholderSourceURL = URL(string: "https://example.invalid/stream.mkv")!

    private func makeTempBaseDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-remux-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func tcpSockets(in state: String) throws -> [Int32: String] {
        let pid = ProcessInfo.processInfo.processIdentifier
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:\(state)", "-Ffn"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        if proc.terminationStatus != 0 && !(proc.terminationStatus == 1 && outData.isEmpty) {
            XCTFail("lsof exited with status \(proc.terminationStatus)")
        }

        let output = String(data: outData, encoding: .utf8) ?? ""
        var sockets: [Int32: String] = [:]
        var descriptor: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.first == "f" {
                descriptor = Int32(line.dropFirst())
            } else if line.first == "n", let descriptor {
                sockets[descriptor] = String(line.dropFirst())
            }
        }
        return sockets
    }

    private func listeningTCPAddressesForCurrentProcess() throws -> [String] {
        Array(try tcpSockets(in: "LISTEN").values)
    }

    private func listeningAddresses(forPort port: UInt16) throws -> [String] {
        let suffix = ":\(port)"
        return try listeningTCPAddressesForCurrentProcess().filter { $0.hasSuffix(suffix) }
    }

    private func connectToIPv4Loopback(port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    private func assertConnectionRefused(port: UInt16, file: StaticString = #filePath, line: UInt = #line) throws {
        do {
            let fd = try connectToIPv4Loopback(port: port)
            Darwin.close(fd)
            XCTFail("Unexpected connection on port \(port) after teardown", file: file, line: line)
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ECONNREFUSED, file: file, line: line)
        }
    }

    private func registerProcessCleanup(_ pid: Int32) {
        addTeardownBlock {
            if pid > 0 && Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private func immediateRedirectResolver(
        _ url: URL,
        _ registerCancel: @escaping (@escaping () -> Void) -> Bool
    ) async throws -> URL {
        guard registerCancel({}) else { throw CancellationError() }
        return url
    }

    // MARK: - A1: Forced readiness timeout leaves no child process, no listening port, and no temp assets

    func testReadinessTimeoutTearsDownProcessListenerAndTempAssetsBeforeReturning() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0
        var launchedProcess: RemuxProcess?

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, outputDir, onExit in
                // Write partial non-ready assets so temp asset cleanup is actually verified.
                try Data("#EXTM3U\n".utf8).write(to: outputDir.appendingPathComponent("index.m3u8"))
                try Data([0x47, 0x00, 0x01]).write(to: outputDir.appendingPathComponent("partial.tmp"))
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock {
                    launchedPID = proc.processIdentifier
                    launchedProcess = proc
                }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.02,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )
        defer { remux.stop() }

        let playlistURL = try await remux.start(sourceURL: placeholderSourceURL)
        XCTAssertEqual(playlistURL.host, "127.0.0.1")

        let (dir, port, pid, proc) = stateLock.withLock { (createdDir, startedPort, launchedPID, launchedProcess) }
        let tempDir = try XCTUnwrap(dir)
        let boundPort = try XCTUnwrap(port)
        let runningProc = try XCTUnwrap(proc)

        XCTAssertTrue(isProcessAlive(pid), "Expected child process alive before timeout")
        XCTAssertTrue(runningProc.isRunning)
        XCTAssertEqual(try listeningAddresses(forPort: boundPort), ["127.0.0.1:\(boundPort)"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path))

        // Caller does NOT call remux.stop() yet (simulating UI staying open with error banner).
        let ready = await remux.waitReady(timeout: 0.15)
        XCTAssertFalse(ready)

        // Immediately after waitReady returns false, everything must already be torn down.
        XCTAssertFalse(runningProc.isRunning, "Child process still marked running after timeout")
        XCTAssertFalse(isProcessAlive(pid), "Child process PID \(pid) still alive after timeout")
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty, "Listener still bound on port \(boundPort)")
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path), "Temp dir leaked after timeout")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)
    }

    func testReadinessTimeoutKillsProcessIgnoringSIGTERM() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                // Ignore SIGTERM via POSIX SIG_IGN inheritance across exec.
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "trap '' TERM; exec /bin/sleep 60"],
                    onExit: onExit
                )
                stateLock.withLock { launchedPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.02,
            terminateGracePeriod: 0.15,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )
        defer { remux.stop() }

        _ = try await remux.start(sourceURL: placeholderSourceURL)
        // Give /bin/sh a brief moment to install SIG_IGN and exec sleep.
        try await Task.sleep(nanoseconds: 50_000_000)

        let ready = await remux.waitReady(timeout: 0.1)
        XCTAssertFalse(ready)

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        XCTAssertFalse(isProcessAlive(pid), "SIGTERM-ignoring child process \(pid) must be SIGKILLed")
        let boundPort = try XCTUnwrap(port)
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        let tempDir = try XCTUnwrap(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }

    func testEarlyProcessExitDuringWaitReadyTearsDownListenerAndTempAssets() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, outputDir, onExit in
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "printf '#EXTM3U\\n' > \"$1/index.m3u8\"; exit 1", "_", outputDir.path],
                    onExit: onExit
                )
                stateLock.withLock { launchedPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.05,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )
        defer { remux.stop() }

        _ = try await remux.start(sourceURL: placeholderSourceURL)
        let startedAt = ContinuousClock.now
        let ready = await remux.waitReady(timeout: 5.0)
        let elapsed = ContinuousClock.now - startedAt

        XCTAssertFalse(ready)
        XCTAssertLessThan(elapsed, .seconds(2), "waitReady should exit promptly after child process terminates")

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        XCTAssertFalse(isProcessAlive(pid))
        let boundPort = try XCTUnwrap(port)
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        let tempDir = try XCTUnwrap(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }

    func testServerStartFailureTearsDownProcessAndTempAssets() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var launchedPID: Int32 = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock { launchedPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            serverFactory: { dir in
                LocalFileServer(dir: dir, startupTimeout: 0.15, allowReadyTransition: false)
            },
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            }
        )
        defer { remux.stop() }

        do {
            _ = try await remux.start(sourceURL: placeholderSourceURL)
            XCTFail("Expected start() to throw RemuxError.serverStartFailed")
        } catch RemuxError.serverStartFailed {
            // Expected
        }

        let (dir, pid) = stateLock.withLock { (createdDir, launchedPID) }
        XCTAssertGreaterThan(pid, 0)
        XCTAssertFalse(isProcessAlive(pid), "Child process leaked when LocalFileServer.start failed")
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        let tempDir = try XCTUnwrap(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path), "Temp dir leaked when LocalFileServer.start failed")
    }

    // MARK: - A2: Cancel or stop racing startup leaves clean state; late readiness signal starts nothing

    func testStopDuringRedirectPreventsStartupAndLateCallbackStartsNothing() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let enteredRedirect = DispatchSemaphore(value: 0)
        let releaseRedirect = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var launchCount = 0
        var dirCreated = false
        var cancelInvoked = false

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: { url, registerCancel in
                guard registerCancel({
                    stateLock.withLock { cancelInvoked = true }
                }) else {
                    throw CancellationError()
                }
                enteredRedirect.signal()
                // Simulate a late callback returning the resolved URL even after stop() was called.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        _ = releaseRedirect.wait(timeout: .now() + 5)
                        continuation.resume()
                    }
                }
                return url
            },
            processLauncher: { _, _, _, onExit in
                stateLock.withLock { launchCount += 1 }
                return try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
            },
            onTempDirCreated: { _ in
                stateLock.withLock { dirCreated = true }
            }
        )

        let startTask = Task {
            try await remux.start(sourceURL: placeholderSourceURL)
        }

        XCTAssertEqual(enteredRedirect.wait(timeout: .now() + 2), .success)
        remux.stop()
        releaseRedirect.signal()

        do {
            _ = try await startTask.value
            XCTFail("Expected start() to fail after stop() raced redirect")
        } catch is CancellationError {
            // Expected
        }

        // Fire a late readiness signal after stop.
        remux.notifyReadinessSignal()
        let lateReady = await remux.waitReady(timeout: 0.1)
        XCTAssertFalse(lateReady)

        let snapshot = stateLock.withLock { (launchCount, dirCreated, cancelInvoked) }
        XCTAssertEqual(snapshot.0, 0, "Process must never be launched after stop()")
        XCTAssertFalse(snapshot.1, "Temp dir must never be created after stop()")
        XCTAssertTrue(snapshot.2, "stop() must invoke active redirect cancellation")
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)
    }

    func testStopRacingProcessLaunchTearsDownLaunchedProcessAndLeavesCleanState() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let enteredLaunch = DispatchSemaphore(value: 0)
        let releaseLaunch = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0
        var launchCount = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                enteredLaunch.signal()
                _ = releaseLaunch.wait(timeout: .now() + 5)
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock {
                    launchedPID = proc.processIdentifier
                    launchCount += 1
                }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )

        let startTask = Task {
            try await remux.start(sourceURL: placeholderSourceURL)
        }

        XCTAssertEqual(enteredLaunch.wait(timeout: .now() + 2), .success)
        remux.stop()
        releaseLaunch.signal()

        do {
            _ = try await startTask.value
            XCTFail("Expected start() to throw CancellationError when stop() raced launch")
        } catch is CancellationError {
            // Expected
        }

        let (dir, port, pid, launches) = stateLock.withLock { (createdDir, startedPort, launchedPID, launchCount) }
        XCTAssertEqual(launches, 1)
        XCTAssertGreaterThan(pid, 0)
        XCTAssertFalse(isProcessAlive(pid), "Process launched during stop race must be reaped before throwing")
        XCTAssertNil(port, "Server must not start after stop()")
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        if let dir {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)

        // Late readiness signal and late start must do nothing.
        remux.notifyReadinessSignal()
        let lateReadyAfterRace = await remux.waitReady(timeout: 0.05)
        XCTAssertFalse(lateReadyAfterRace)
        do {
            _ = try await remux.start(sourceURL: placeholderSourceURL)
            XCTFail("Late start() after stop() must not restart remux")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(stateLock.withLock { launchCount }, 1)
    }

    func testTaskCancellationDuringWaitReadyTearsDownAndLateReadinessStartsNothing() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0
        var launchCount = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, outputDir, onExit in
                try Data("#EXTM3U\n".utf8).write(to: outputDir.appendingPathComponent("index.m3u8"))
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock {
                    launchedPID = proc.processIdentifier
                    launchCount += 1
                }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.2,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )
        defer { remux.stop() }

        _ = try await remux.start(sourceURL: placeholderSourceURL)

        let waitTask = Task {
            await remux.waitReady(timeout: 10.0)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        let cancelStarted = ContinuousClock.now
        waitTask.cancel()
        let ready = await waitTask.value
        let cancelElapsed = ContinuousClock.now - cancelStarted

        XCTAssertFalse(ready)
        XCTAssertLessThan(cancelElapsed, .seconds(2), "waitReady must abort promptly on Task cancellation")

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        let tempDir = try XCTUnwrap(dir)
        let boundPort = try XCTUnwrap(port)

        XCTAssertFalse(isProcessAlive(pid), "Child process leaked after Task cancellation")
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))

        // Late readiness signal arriving after cancellation starts nothing.
        remux.notifyReadinessSignal()
        let lateReadyAfterCancel = await remux.waitReady(timeout: 0.05)
        XCTAssertFalse(lateReadyAfterCancel)
        XCTAssertEqual(stateLock.withLock { launchCount }, 1)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }

    func testStopDuringWaitReadyTearsDownAndLateReadinessStartsNothing() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0
        var launchCount = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, outputDir, onExit in
                try Data("#EXTM3U\n".utf8).write(to: outputDir.appendingPathComponent("index.m3u8"))
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock {
                    launchedPID = proc.processIdentifier
                    launchCount += 1
                }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.2,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )

        _ = try await remux.start(sourceURL: placeholderSourceURL)

        let waitTask = Task {
            await remux.waitReady(timeout: 10.0)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        let stopStarted = ContinuousClock.now
        remux.stop()
        let ready = await waitTask.value
        let stopElapsed = ContinuousClock.now - stopStarted

        XCTAssertFalse(ready)
        XCTAssertLessThan(stopElapsed, .seconds(2), "waitReady must wake promptly on stop()")

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        let tempDir = try XCTUnwrap(dir)
        let boundPort = try XCTUnwrap(port)

        XCTAssertFalse(isProcessAlive(pid))
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))

        // Late readiness signal starts nothing.
        remux.notifyReadinessSignal()
        let lateReadyAfterStop = await remux.waitReady(timeout: 0.05)
        XCTAssertFalse(lateReadyAfterStop)
        XCTAssertEqual(stateLock.withLock { launchCount }, 1)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
    }

    func testTaskCancellationDuringRedirectPreventsStartupAndLeavesCleanState() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let enteredRedirect = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var launchCount = 0
        var dirCreated = false
        var cancelInvoked = false

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: { url, registerCancel in
                try await withCheckedThrowingContinuation { continuation in
                    let resumeLock = NSLock()
                    var resumed = false
                    let finish: (Result<URL, Error>) -> Void = { result in
                        let first = resumeLock.withLock { () -> Bool in
                            if resumed { return false }
                            resumed = true
                            return true
                        }
                        if first { continuation.resume(with: result) }
                    }
                    let registered = registerCancel {
                        stateLock.withLock { cancelInvoked = true }
                        finish(.failure(CancellationError()))
                    }
                    if !registered {
                        finish(.failure(CancellationError()))
                        return
                    }
                    enteredRedirect.signal()
                }
            },
            processLauncher: { _, _, _, onExit in
                stateLock.withLock { launchCount += 1 }
                return try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
            },
            onTempDirCreated: { _ in
                stateLock.withLock { dirCreated = true }
            }
        )

        let startTask = Task {
            try await remux.start(sourceURL: placeholderSourceURL)
        }

        XCTAssertEqual(enteredRedirect.wait(timeout: .now() + 2), .success)
        startTask.cancel()

        do {
            _ = try await startTask.value
            XCTFail("Expected start() to throw CancellationError on Task cancellation")
        } catch is CancellationError {
            // Expected
        }

        remux.notifyReadinessSignal()
        let lateReady = await remux.waitReady(timeout: 0.05)
        XCTAssertFalse(lateReady)

        let snapshot = stateLock.withLock { (launchCount, dirCreated, cancelInvoked) }
        XCTAssertEqual(snapshot.0, 0)
        XCTAssertFalse(snapshot.1)
        XCTAssertTrue(snapshot.2)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)
    }

    func testStopRacingServerStartTearsDownServerProcessAndTempAssets() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let enteredServerFactory = DispatchSemaphore(value: 0)
        let releaseServerFactory = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0

        let remux = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock { launchedPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            serverFactory: { dir in
                enteredServerFactory.signal()
                _ = releaseServerFactory.wait(timeout: .now() + 5)
                return LocalFileServer(dir: dir)
            },
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )

        let startTask = Task {
            try await remux.start(sourceURL: placeholderSourceURL)
        }

        XCTAssertEqual(enteredServerFactory.wait(timeout: .now() + 2), .success)
        remux.stop()
        releaseServerFactory.signal()

        do {
            _ = try await startTask.value
            XCTFail("Expected start() to throw CancellationError when stop() raced server start")
        } catch is CancellationError {
            // Expected
        }

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        XCTAssertGreaterThan(pid, 0)
        XCTAssertFalse(isProcessAlive(pid))
        if let port {
            XCTAssertTrue(try listeningAddresses(forPort: port).isEmpty)
            try assertConnectionRefused(port: port)
        }
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        if let dir {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)
    }

    // MARK: - A3: stop() twice and stop() after failure are no-ops without errors

    func testStopTwiceAndStopAfterFailureAreIdempotentNoOps() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        // 1. Stop twice on an idle instance.
        let idle = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver
        )
        idle.stop()
        idle.stop()

        // 2. Stop twice after ffmpeg-missing failure.
        let missing = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in false },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver
        )
        do {
            _ = try await missing.start(sourceURL: placeholderSourceURL)
            XCTFail("Expected RemuxError.ffmpegMissing")
        } catch RemuxError.ffmpegMissing {
            // Expected
        }
        missing.stop()
        missing.stop()

        // 3. Stop twice after readiness timeout failure.
        let stateLock = NSLock()
        var timeoutPID: Int32 = 0
        let timedOut = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock { timeoutPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.02
        )
        _ = try await timedOut.start(sourceURL: placeholderSourceURL)
        let timedOutReady = await timedOut.waitReady(timeout: 0.1)
        XCTAssertFalse(timedOutReady)
        XCTAssertFalse(isProcessAlive(stateLock.withLock { timeoutPID }))
        timedOut.stop()
        timedOut.stop()

        // 4. Stop twice on a running instance.
        var activePID: Int32 = 0
        let active = LocalRemux(
            startSeconds: 0,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, _, _, onExit in
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock { activePID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            }
        )
        _ = try await active.start(sourceURL: placeholderSourceURL)
        active.stop()
        active.stop()
        XCTAssertFalse(isProcessAlive(stateLock.withLock { activePID }))

        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: baseDir.path).isEmpty)
    }

    // MARK: - A4: Normal successful playback path still serves over 127.0.0.1 and stops cleanly

    func testSuccessfulStartupServesSyntheticHLSOverLoopbackAndStopsCleanly() async throws {
        let baseDir = try makeTempBaseDir()
        let beforeSockets = Set(try listeningTCPAddressesForCurrentProcess())

        let expectedPlaylist = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        seg_00000.ts
        """
        let expectedSegment = Data((0..<128).map { UInt8($0) })

        let stateLock = NSLock()
        var createdDir: URL?
        var startedPort: UInt16?
        var launchedPID: Int32 = 0

        let remux = LocalRemux(
            startSeconds: 12.5,
            checkExecutable: { _ in true },
            baseDirectory: baseDir,
            redirectResolver: immediateRedirectResolver,
            processLauncher: { _, arguments, outputDir, onExit in
                XCTAssertTrue(arguments.contains("-ss"))
                XCTAssertTrue(arguments.contains("12.500"))
                try expectedSegment.write(to: outputDir.appendingPathComponent("seg_00000.ts"))
                try Data(expectedPlaylist.utf8).write(to: outputDir.appendingPathComponent("index.m3u8"))
                let proc = try SystemRemuxProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["60"],
                    onExit: onExit
                )
                stateLock.withLock { launchedPID = proc.processIdentifier }
                self.registerProcessCleanup(proc.processIdentifier)
                return proc
            },
            readinessPollInterval: 0.02,
            onTempDirCreated: { dir in
                stateLock.withLock { createdDir = dir }
            },
            onServerStarted: { port in
                stateLock.withLock { startedPort = port }
            }
        )
        defer { remux.stop() }

        let playlistURL = try await remux.start(sourceURL: placeholderSourceURL)
        let ready = await remux.waitReady(timeout: 2.0)
        XCTAssertTrue(ready)

        let (dir, port, pid) = stateLock.withLock { (createdDir, startedPort, launchedPID) }
        let tempDir = try XCTUnwrap(dir)
        let boundPort = try XCTUnwrap(port)

        XCTAssertEqual(playlistURL.scheme, "http")
        XCTAssertEqual(playlistURL.host, "127.0.0.1")
        XCTAssertEqual(playlistURL.port, Int(boundPort))
        XCTAssertEqual(playlistURL.path, "/index.m3u8")
        XCTAssertEqual(try listeningAddresses(forPort: boundPort), ["127.0.0.1:\(boundPort)"])

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        let (playlistData, playlistResp) = try await session.data(from: playlistURL)
        let playlistHTTP = try XCTUnwrap(playlistResp as? HTTPURLResponse)
        XCTAssertEqual(playlistHTTP.statusCode, 200)
        XCTAssertEqual(String(data: playlistData, encoding: .utf8), expectedPlaylist)

        let segmentURL = playlistURL.deletingLastPathComponent().appendingPathComponent("seg_00000.ts")
        var rangeReq = URLRequest(url: segmentURL)
        rangeReq.setValue("bytes=16-47", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await session.data(for: rangeReq)
        let partialHTTP = try XCTUnwrap(partialResp as? HTTPURLResponse)
        XCTAssertEqual(partialHTTP.statusCode, 206)
        XCTAssertEqual(partialData, expectedSegment.subdata(in: 16..<48))

        remux.stop()
        XCTAssertFalse(isProcessAlive(pid))
        XCTAssertTrue(try listeningAddresses(forPort: boundPort).isEmpty)
        try assertConnectionRefused(port: boundPort)
        XCTAssertEqual(Set(try listeningTCPAddressesForCurrentProcess()), beforeSockets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }
}
