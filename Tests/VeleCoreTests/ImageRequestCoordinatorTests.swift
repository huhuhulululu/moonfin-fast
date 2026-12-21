import Foundation
import XCTest
@testable import VeleCore

final class ImageRequestCoordinatorTests: XCTestCase {
    private enum StubError: Error, Equatable {
        case transient(Int)
        case forcedAfterCancel
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval

        init(_ initial: TimeInterval = 1_000) {
            self.current = initial
        }

        func now() -> TimeInterval {
            lock.withLock { current }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current += seconds }
        }
    }

    private final class AsyncGate<Output: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Output, Error>?
        private var waiters: [CheckedContinuation<Output, Error>] = []

        func wait() async throws -> Output {
            try await withCheckedThrowingContinuation { continuation in
                let resolved: Result<Output, Error>? = lock.withLock {
                    if let result {
                        return result
                    }
                    waiters.append(continuation)
                    return nil
                }
                if let resolved {
                    continuation.resume(with: resolved)
                }
            }
        }

        func open(with value: Output) {
            resolve(.success(value))
        }

        func fail(with error: Error) {
            resolve(.failure(error))
        }

        private func resolve(_ newResult: Result<Output, Error>) {
            let pending: [CheckedContinuation<Output, Error>] = lock.withLock {
                guard result == nil else { return [] }
                result = newResult
                let list = waiters
                waiters.removeAll()
                return list
            }
            for continuation in pending {
                continuation.resume(with: newResult)
            }
        }
    }

    private final class CancellableGate<Output: Sendable>: @unchecked Sendable {
        private final class Waiter {
            var continuation: CheckedContinuation<Output, Error>?
            var cancelled = false
        }

        private let lock = NSLock()
        private var result: Result<Output, Error>?
        private var waiters: [UInt64: Waiter] = [:]
        private var nextID: UInt64 = 1
        private var onCancelCallbacks: [@Sendable () -> Void] = []
        private var cancelObserved = false

        var wasCancelled: Bool {
            lock.withLock { cancelObserved }
        }

        func wait(onCancelled: (@Sendable () -> Void)? = nil) async throws -> Output {
            let (id, alreadyCancelled): (UInt64, Bool) = lock.withLock {
                let current = nextID
                nextID += 1
                waiters[current] = Waiter()
                if let onCancelled {
                    if cancelObserved {
                        return (current, true)
                    }
                    onCancelCallbacks.append(onCancelled)
                }
                return (current, false)
            }
            if alreadyCancelled {
                onCancelled?()
            }

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let immediate: Result<Output, Error>? = lock.withLock {
                        if let result {
                            waiters.removeValue(forKey: id)
                            return result
                        }
                        guard let waiter = waiters[id] else {
                            return .failure(CancellationError())
                        }
                        if waiter.cancelled {
                            waiters.removeValue(forKey: id)
                            return .failure(CancellationError())
                        }
                        waiter.continuation = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            } onCancel: {
                let (continuation, callbacks): (CheckedContinuation<Output, Error>?, [@Sendable () -> Void]) = lock.withLock {
                    cancelObserved = true
                    let cbs = onCancelCallbacks
                    onCancelCallbacks.removeAll()
                    guard let waiter = waiters[id] else {
                        return (nil, cbs)
                    }
                    if let cont = waiter.continuation {
                        waiters.removeValue(forKey: id)
                        return (cont, cbs)
                    }
                    waiter.cancelled = true
                    return (nil, cbs)
                }
                for cb in callbacks { cb() }
                continuation?.resume(throwing: CancellationError())
            }
        }

        func open(with value: Output) {
            resolve(.success(value))
        }

        private func resolve(_ newResult: Result<Output, Error>) {
            let pending: [CheckedContinuation<Output, Error>] = lock.withLock {
                guard result == nil else { return [] }
                result = newResult
                let list = waiters.values.compactMap(\.continuation)
                waiters.removeAll()
                return list
            }
            for continuation in pending {
                continuation.resume(with: newResult)
            }
        }
    }

    private final class WaiterObserver: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [ImageRequestKey: Int] = [:]
        private var waiters: [(key: ImageRequestKey, target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func record(key: ImageRequestKey, count: Int) {
            let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
                counts[key] = count
                var matched: [CheckedContinuation<Void, Never>] = []
                waiters.removeAll { entry in
                    if entry.key == key && count == entry.target {
                        matched.append(entry.continuation)
                        return true
                    }
                    return false
                }
                return matched
            }
            for continuation in ready {
                continuation.resume()
            }
        }

        func wait(for key: ImageRequestKey, count target: Int) async {
            await withCheckedContinuation { continuation in
                let alreadyMet: Bool = lock.withLock {
                    if (counts[key] ?? 0) == target {
                        return true
                    }
                    waiters.append((key, target, continuation))
                    return false
                }
                if alreadyMet {
                    continuation.resume()
                }
            }
        }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Int = 0

        var value: Int {
            lock.withLock { storage }
        }

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                storage += 1
                return storage
            }
        }
    }

    private func makeURL(_ pathAndQuery: String) -> URL {
        URL(string: "https://example.invalid\(pathAndQuery)")!
    }

    // MARK: - A1: Concurrent identical requests coalesce

    func testA1_ConcurrentIdenticalRequestsCoalesceToSingleLoaderCall() async throws {
        let clock = TestClock()
        let observer = WaiterObserver()
        let gate = AsyncGate<String>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 15,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                calls.increment()
                return try await gate.wait()
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-1/Images/Primary?api_key=sess-1&tag=tag-1"),
            maxPixel: 320
        )
        let reorderedKey = ImageRequestKey(
            url: makeURL("/Items/item-1/Images/Primary?tag=tag-1&api_key=sess-1"),
            maxPixel: 320
        )
        XCTAssertEqual(key, reorderedKey)

        let consumerCount = 8
        let tasks = (0..<consumerCount).map { idx in
            let reqKey = (idx % 2 == 0) ? key : reorderedKey
            return Task {
                try await coordinator.load(for: reqKey)
            }
        }

        await observer.wait(for: key, count: consumerCount)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(coordinator.inFlightCount, 1)
        XCTAssertEqual(coordinator.waiterCount(for: key), consumerCount)

        gate.open(with: "img-payload-1")

        var results: [String] = []
        for task in tasks {
            results.append(try await task.value)
        }

        XCTAssertEqual(results, Array(repeating: "img-payload-1", count: consumerCount))
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(coordinator.inFlightCount, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    // MARK: - A2: Per-consumer cancellation & no poison on cancellation

    func testA2_SingleConsumerCancellationDoesNotCancelSharedLoad() async throws {
        let clock = TestClock()
        let observer = WaiterObserver()
        let gate = CancellableGate<String>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 15,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                calls.increment()
                return try await gate.wait()
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-2/Images/Primary?api_key=sess-1&tag=tag-a"),
            maxPixel: 360
        )

        let t1 = Task { try await coordinator.load(for: key) }
        let t2 = Task { try await coordinator.load(for: key) }
        let t3 = Task { try await coordinator.load(for: key) }

        await observer.wait(for: key, count: 3)
        XCTAssertEqual(calls.value, 1)

        t1.cancel()
        do {
            _ = try await t1.value
            XCTFail("Expected t1 to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        await observer.wait(for: key, count: 2)
        XCTAssertFalse(gate.wasCancelled)
        XCTAssertEqual(coordinator.inFlightCount, 1)
        XCTAssertEqual(coordinator.waiterCount(for: key), 2)

        gate.open(with: "shared-success")

        let r2 = try await t2.value
        let r3 = try await t3.value
        XCTAssertEqual(r2, "shared-success")
        XCTAssertEqual(r3, "shared-success")
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(coordinator.inFlightCount, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    func testA2_AllConsumersCancelCancelsLoadAndDoesNotCacheFailure() async throws {
        let clock = TestClock()
        let observer = WaiterObserver()
        let firstGate = CancellableGate<String>()
        let loaderCancelled = AsyncGate<Void>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 30,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                let call = calls.increment()
                if call == 1 {
                    return try await firstGate.wait {
                        loaderCancelled.open(with: ())
                    }
                }
                return "fresh-after-cancel"
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-3/Images/Primary?api_key=sess-1&tag=tag-b"),
            maxPixel: 360
        )

        let t1 = Task { try await coordinator.load(for: key) }
        let t2 = Task { try await coordinator.load(for: key) }
        await observer.wait(for: key, count: 2)

        t1.cancel()
        do {
            _ = try await t1.value
            XCTFail("Expected t1 cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(firstGate.wasCancelled)

        t2.cancel()
        do {
            _ = try await t2.value
            XCTFail("Expected t2 cancellation")
        } catch is CancellationError {}

        try await loaderCancelled.wait()
        XCTAssertTrue(firstGate.wasCancelled)
        XCTAssertEqual(coordinator.inFlightCount, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)

        // Immediate retry without advancing clock must invoke loader and succeed.
        let recovered = try await coordinator.load(for: key)
        XCTAssertEqual(recovered, "fresh-after-cancel")
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    func testA2_CancelledLoadThrowingNonCancellationErrorStillDoesNotPoison() async throws {
        let clock = TestClock()
        let observer = WaiterObserver()
        let loaderStarted = AsyncGate<Void>()
        let releaseUnwind = AsyncGate<Void>()
        let loaderFinished = AsyncGate<Void>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 30,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                let call = calls.increment()
                if call == 1 {
                    loaderStarted.open(with: ())
                    try? await releaseUnwind.wait()
                    defer { loaderFinished.open(with: ()) }
                    throw StubError.forcedAfterCancel
                }
                return "no-poison"
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-3b/Images/Primary?api_key=sess-1&tag=tag-c"),
            maxPixel: 320
        )

        let task = Task { try await coordinator.load(for: key) }
        try await loaderStarted.wait()
        await observer.wait(for: key, count: 1)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        // Release the cancelled underlying task to unwind and throw a non-cancellation error.
        releaseUnwind.open(with: ())
        try await loaderFinished.wait()

        // Must not have poisoned the negative cache.
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
        let result = try await coordinator.load(for: key)
        XCTAssertEqual(result, "no-poison")
        XCTAssertEqual(calls.value, 2)
    }

    func testA2_PreCancelledConsumerDoesNotInvokeLoader() async throws {
        let clock = TestClock()
        let calls = AtomicCounter()
        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 15,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            loader: { _ in
                calls.increment()
                return "unused"
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-pre/Images/Primary?api_key=sess-1&tag=t1"),
            maxPixel: 320
        )

        let gate = AsyncGate<Void>()
        let task = Task {
            try? await gate.wait()
            return try await coordinator.load(for: key)
        }
        task.cancel()
        gate.open(with: ())

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(coordinator.inFlightCount, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    func testA2_NewConsumerAfterAllCancelIsNotCorruptedByUnwindingPreviousLoad() async throws {
        let clock = TestClock()
        let observer = WaiterObserver()
        let firstStarted = AsyncGate<Void>()
        let releaseFirst = AsyncGate<Void>()
        let firstFinished = AsyncGate<Void>()
        let secondGate = AsyncGate<String>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 30,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                let call = calls.increment()
                if call == 1 {
                    firstStarted.open(with: ())
                    try? await releaseFirst.wait()
                    defer { firstFinished.open(with: ()) }
                    throw StubError.forcedAfterCancel
                }
                return try await secondGate.wait()
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-unwind/Images/Primary?api_key=sess-1&tag=v1"),
            maxPixel: 320
        )

        let t1 = Task { try await coordinator.load(for: key) }
        try await firstStarted.wait()
        await observer.wait(for: key, count: 1)

        t1.cancel()
        do {
            _ = try await t1.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        // Start a brand-new load for the same key BEFORE the cancelled first load unwinds.
        let t2 = Task { try await coordinator.load(for: key) }
        await observer.wait(for: key, count: 1)
        XCTAssertEqual(calls.value, 2)

        // Let the cancelled first load finish unwinding and throw; it must not disturb t2 or poison cache.
        releaseFirst.open(with: ())
        try await firstFinished.wait()
        XCTAssertEqual(coordinator.inFlightCount, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)

        secondGate.open(with: "second-ok")
        let result = try await t2.value
        XCTAssertEqual(result, "second-ok")
        XCTAssertEqual(coordinator.inFlightCount, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    func testA2_LoaderThrowingURLErrorCancelledDoesNotPoisonNegativeCache() async throws {
        let clock = TestClock()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 30,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            loader: { _ in
                let call = calls.increment()
                if call == 1 {
                    throw URLError(.cancelled)
                }
                return "ok-after-url-cancel"
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-url-cancel/Images/Primary?api_key=sess-1&tag=v1"),
            maxPixel: 320
        )

        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected URLError.cancelled")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        XCTAssertEqual(coordinator.negativeEntryCount, 0)

        let recovered = try await coordinator.load(for: key)
        XCTAssertEqual(recovered, "ok-after-url-cancel")
        XCTAssertEqual(calls.value, 2)
    }

    // MARK: - A3: Transient failure negative TTL & bounded entries

    func testA3_TransientFailureCachedWithinTTLAndRetriesAfterExpiry() async throws {
        let clock = TestClock(1_000)
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 10,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            loader: { _ in
                let call = calls.increment()
                if call == 1 {
                    throw StubError.transient(1)
                }
                return "retry-ok"
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-4/Images/Primary?api_key=sess-1&tag=tag-d"),
            maxPixel: 320
        )

        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected initial failure")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(1))
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)

        // Immediate repeat and near-expiry repeat hit negative cache without loader call.
        for delta in [0.0, 5.0, 4.9] {
            clock.advance(by: delta)
            do {
                _ = try await coordinator.load(for: key)
                XCTFail("Expected cached failure at t=\(clock.now())")
            } catch let error as StubError {
                XCTAssertEqual(error, .transient(1))
            }
            XCTAssertEqual(calls.value, 1)
        }

        // Advance to exact expiry (1000 + 10 = 1010): retries with one loader call.
        clock.advance(by: 0.1)
        let value = try await coordinator.load(for: key)
        XCTAssertEqual(value, "retry-ok")
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }

    func testA3_NegativeCacheRemainsBoundedAndEvictsOldest() async throws {
        let clock = TestClock(2_000)
        let callsByKey = LockedKeyCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 20,
            maxNegativeEntries: 3,
            clock: { clock.now() },
            loader: { key in
                let count = callsByKey.increment(key)
                throw StubError.transient(count)
            }
        )

        let keys = (1...5).map { idx in
            ImageRequestKey(
                url: makeURL("/Items/bound-\(idx)/Images/Primary?api_key=sess-1&tag=t1"),
                maxPixel: 320
            )
        }

        for (index, key) in keys.enumerated() {
            clock.advance(by: 1)
            do {
                _ = try await coordinator.load(for: key)
                XCTFail("Expected failure for key \(index + 1)")
            } catch is StubError {}
            XCTAssertLessThanOrEqual(coordinator.negativeEntryCount, 3)
        }
        XCTAssertEqual(coordinator.negativeEntryCount, 3)

        // Keys 3, 4, 5 are still cached; repeating them makes zero new loader calls.
        for idx in [2, 3, 4] {
            do {
                _ = try await coordinator.load(for: keys[idx])
                XCTFail("Expected cached failure for key \(idx + 1)")
            } catch is StubError {}
            XCTAssertEqual(callsByKey.count(for: keys[idx]), 1)
        }

        // Key 1 was evicted by the bound, so requesting it triggers a new loader call.
        do {
            _ = try await coordinator.load(for: keys[0])
            XCTFail("Expected fresh failure for evicted key 1")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(2))
        }
        XCTAssertEqual(callsByKey.count(for: keys[0]), 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 3)

        // Zero capacity disables negative caching while keeping bounds respected.
        let uncachedCalls = AtomicCounter()
        let zeroBound = ImageRequestCoordinator<String>(
            negativeTTL: 20,
            maxNegativeEntries: 0,
            clock: { clock.now() },
            loader: { _ in
                throw StubError.transient(uncachedCalls.increment())
            }
        )
        for expected in 1...2 {
            do {
                _ = try await zeroBound.load(for: keys[0])
                XCTFail("Expected failure")
            } catch let error as StubError {
                XCTAssertEqual(error, .transient(expected))
            }
            XCTAssertEqual(zeroBound.negativeEntryCount, 0)
        }
    }

    func testA3_ConcurrentConsumersShareSingleFailureAndSubsequentRepeatHitsNegativeCache() async throws {
        let clock = TestClock(2_500)
        let observer = WaiterObserver()
        let gate = AsyncGate<String>()
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 10,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { _ in
                calls.increment()
                return try await gate.wait()
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-fail-shared/Images/Primary?api_key=sess-1&tag=v1"),
            maxPixel: 320
        )

        let tasks = (0..<4).map { _ in
            Task { try await coordinator.load(for: key) }
        }
        await observer.wait(for: key, count: 4)
        XCTAssertEqual(calls.value, 1)

        gate.fail(with: StubError.transient(42))

        for task in tasks {
            do {
                _ = try await task.value
                XCTFail("Expected shared failure")
            } catch let error as StubError {
                XCTAssertEqual(error, .transient(42))
            }
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)

        // Immediate repeat returns cached failure without invoking loader.
        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected cached failure")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(42))
        }
        XCTAssertEqual(calls.value, 1)
    }

    // MARK: - A4: Version/tag and session isolation

    func testA4_DifferentVersionTagOrSessionAreIsolatedInFlightAndNegativeCache() async throws {
        let clock = TestClock(3_000)
        let observer = WaiterObserver()
        let callsByKey = LockedKeyCounter()
        let gateA = AsyncGate<String>()
        let gateB = AsyncGate<String>()
        let gateC = AsyncGate<String>()
        let gateD = AsyncGate<String>()

        let keyBase = ImageRequestKey(
            url: makeURL("/Items/m1/Images/Primary?api_key=sess-a&tag=v1"),
            maxPixel: 320
        )
        let keyDiffTag = ImageRequestKey(
            url: makeURL("/Items/m1/Images/Primary?api_key=sess-a&tag=v2"),
            maxPixel: 320
        )
        let keyDiffSessionURL = ImageRequestKey(
            url: makeURL("/Items/m1/Images/Primary?api_key=sess-b&tag=v1"),
            maxPixel: 320
        )
        let keyDiffExplicitScope = ImageRequestKey(
            url: makeURL("/Items/m1/Images/Primary?api_key=sess-a&tag=v1"),
            maxPixel: 320,
            version: "rev-2",
            sessionScope: "acct-2"
        )

        // Storage keys (used for positive memory/disk cache) must all be distinct.
        let storageKeys = Set([
            keyBase.storageKey,
            keyDiffTag.storageKey,
            keyDiffSessionURL.storageKey,
            keyDiffExplicitScope.storageKey
        ])
        XCTAssertEqual(storageKeys.count, 4)

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 20,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            onWaitersChanged: { key, count in
                observer.record(key: key, count: count)
            },
            loader: { key in
                callsByKey.increment(key)
                switch key {
                case keyBase: return try await gateA.wait()
                case keyDiffTag: return try await gateB.wait()
                case keyDiffSessionURL: return try await gateC.wait()
                case keyDiffExplicitScope: return try await gateD.wait()
                default:
                    XCTFail("Unexpected key \(key)")
                    return ""
                }
            }
        )

        // Concurrent in-flight isolation: none of these coalesce with each other.
        let tA = Task { try await coordinator.load(for: keyBase) }
        let tB = Task { try await coordinator.load(for: keyDiffTag) }
        let tC = Task { try await coordinator.load(for: keyDiffSessionURL) }
        let tD = Task { try await coordinator.load(for: keyDiffExplicitScope) }

        await observer.wait(for: keyBase, count: 1)
        await observer.wait(for: keyDiffTag, count: 1)
        await observer.wait(for: keyDiffSessionURL, count: 1)
        await observer.wait(for: keyDiffExplicitScope, count: 1)
        XCTAssertEqual(coordinator.inFlightCount, 4)

        // Fail keyBase while succeeding all other variants.
        gateA.fail(with: StubError.transient(99))
        gateB.open(with: "val-diff-tag")
        gateC.open(with: "val-diff-session-url")
        gateD.open(with: "val-diff-explicit-scope")

        do {
            _ = try await tA.value
            XCTFail("Expected keyBase failure")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(99))
        }
        let valB = try await tB.value
        let valC = try await tC.value
        let valD = try await tD.value
        XCTAssertEqual(valB, "val-diff-tag")
        XCTAssertEqual(valC, "val-diff-session-url")
        XCTAssertEqual(valD, "val-diff-explicit-scope")

        // Negative cache isolation: keyBase is negatively cached, others are NOT blocked.
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        do {
            _ = try await coordinator.load(for: keyBase)
            XCTFail("Expected cached failure for keyBase")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(99))
        }
        XCTAssertEqual(callsByKey.count(for: keyBase), 1)

        let valB2 = try await coordinator.load(for: keyDiffTag)
        let valC2 = try await coordinator.load(for: keyDiffSessionURL)
        let valD2 = try await coordinator.load(for: keyDiffExplicitScope)
        XCTAssertEqual(valB2, "val-diff-tag")
        XCTAssertEqual(valC2, "val-diff-session-url")
        XCTAssertEqual(valD2, "val-diff-explicit-scope")
        XCTAssertEqual(callsByKey.count(for: keyDiffTag), 2)
        XCTAssertEqual(callsByKey.count(for: keyDiffSessionURL), 2)
        XCTAssertEqual(callsByKey.count(for: keyDiffExplicitScope), 2)
    }

    // MARK: - A5: Success after failure replaces negative entry

    func testA5_SuccessAfterFailureReplacesNegativeEntry() async throws {
        let clock = TestClock(4_000)
        let calls = AtomicCounter()

        let coordinator = ImageRequestCoordinator<String>(
            negativeTTL: 10,
            maxNegativeEntries: 16,
            clock: { clock.now() },
            loader: { _ in
                let call = calls.increment()
                switch call {
                case 1: throw StubError.transient(1)
                case 2: throw StubError.transient(2)
                default: return "healthy-\(call)"
                }
            }
        )

        let key = ImageRequestKey(
            url: makeURL("/Items/item-5/Images/Primary?api_key=sess-1&tag=v1"),
            maxPixel: 320
        )

        // First failure recorded at t = 4000 (expires 4010).
        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected failure 1")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(1))
        }
        XCTAssertEqual(coordinator.negativeEntryCount, 1)

        // Second failure after TTL at t = 4010 refreshes negative entry (expires 4020).
        clock.advance(by: 10)
        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected failure 2")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(2))
        }
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)

        // Within refreshed TTL at t = 4015, returns failure 2 without loader call.
        clock.advance(by: 5)
        do {
            _ = try await coordinator.load(for: key)
            XCTFail("Expected cached failure 2")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient(2))
        }
        XCTAssertEqual(calls.value, 2)

        // After TTL at t = 4020, loader succeeds and clears the negative entry.
        clock.advance(by: 5)
        let firstSuccess = try await coordinator.load(for: key)
        XCTAssertEqual(firstSuccess, "healthy-3")
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)

        // Immediate next load at same timestamp does not see any stale negative entry.
        let secondSuccess = try await coordinator.load(for: key)
        XCTAssertEqual(secondSuccess, "healthy-4")
        XCTAssertEqual(calls.value, 4)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)
    }
}

private final class LockedKeyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [ImageRequestKey: Int] = [:]

    @discardableResult
    func increment(_ key: ImageRequestKey) -> Int {
        lock.withLock {
            let next = (counts[key] ?? 0) + 1
            counts[key] = next
            return next
        }
    }

    func count(for key: ImageRequestKey) -> Int {
        lock.withLock { counts[key] ?? 0 }
    }
}
