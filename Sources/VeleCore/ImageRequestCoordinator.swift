import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ImageRequestKey: Hashable, Sendable {
    internal struct NegativeCacheKey: Hashable, Sendable {
        let canonicalURLString: String
        let version: String?
        let sessionScope: String?
    }

    public let url: URL
    public let maxPixel: Int
    public let version: String?
    public let sessionScope: String?
    public let canonicalURLString: String
    public let storageKey: String
    internal let negativeCacheKey: NegativeCacheKey

    public init(
        url: URL,
        maxPixel: Int,
        version: String? = nil,
        sessionScope: String? = nil
    ) {
        self.url = url
        self.maxPixel = maxPixel
        self.version = version
        self.sessionScope = sessionScope
        let canonical = Self.canonicalizeURL(url)
        let negativeCanonical = Self.canonicalizeURL(url, strippingSizeQueryItems: true)
        self.canonicalURLString = canonical
        self.storageKey = Self.makeStorageKey(
            canonicalURL: canonical,
            maxPixel: maxPixel,
            version: version,
            sessionScope: sessionScope
        )
        self.negativeCacheKey = NegativeCacheKey(
            canonicalURLString: negativeCanonical,
            version: version,
            sessionScope: sessionScope
        )
    }

    public static func == (lhs: ImageRequestKey, rhs: ImageRequestKey) -> Bool {
        lhs.canonicalURLString == rhs.canonicalURLString
            && lhs.maxPixel == rhs.maxPixel
            && lhs.version == rhs.version
            && lhs.sessionScope == rhs.sessionScope
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(canonicalURLString)
        hasher.combine(maxPixel)
        hasher.combine(version)
        hasher.combine(sessionScope)
    }

    private static func canonicalizeURL(
        _ url: URL,
        strippingSizeQueryItems: Bool = false
    ) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        if let scheme = components.scheme {
            components.scheme = scheme.lowercased()
        }
        if let host = components.host {
            components.host = host.lowercased()
        }
        if var items = components.queryItems {
            if strippingSizeQueryItems {
                items.removeAll { $0.name == "maxWidth" || $0.name == "maxHeight" }
                if items.isEmpty {
                    components.queryItems = nil
                } else {
                    if items.count > 1 {
                        items.sort { lhs, rhs in
                            if lhs.name != rhs.name {
                                return lhs.name < rhs.name
                            }
                            return (lhs.value ?? "") < (rhs.value ?? "")
                        }
                    }
                    components.queryItems = items
                }
            } else if items.count > 1 {
                components.queryItems = items.sorted { lhs, rhs in
                    if lhs.name != rhs.name {
                        return lhs.name < rhs.name
                    }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            }
        }
        return components.url?.absoluteString ?? url.absoluteString
    }

    private static func makeStorageKey(
        canonicalURL: String,
        maxPixel: Int,
        version: String?,
        sessionScope: String?
    ) -> String {
        if version == nil && sessionScope == nil {
            return "\(canonicalURL)|\(maxPixel)"
        }
        let versionPart = version.map { "\($0.utf8.count):\($0)" } ?? "nil"
        let sessionPart = sessionScope.map { "\($0.utf8.count):\($0)" } ?? "nil"
        return "\(canonicalURL)|\(maxPixel)|v:\(versionPart)|s:\(sessionPart)"
    }
}

public final class ImageRequestCoordinator<Value: Sendable>: @unchecked Sendable {
    public typealias Clock = @Sendable () -> TimeInterval
    public typealias Loader = @Sendable (ImageRequestKey) async throws -> Value

    private final class WaiterState {
        enum Phase {
            case pending
            case registered(loadID: UInt64, continuation: CheckedContinuation<Value, Error>)
            case cancelledBeforeRegister
            case finished
        }

        var phase: Phase = .pending
    }

    private final class InFlightEntry {
        let id: UInt64
        var waiters: [UInt64: WaiterState] = [:]
        var task: Task<Void, Never>?

        init(id: UInt64) {
            self.id = id
        }
    }

    private struct NegativeEntry {
        let error: Error
        let recordedAt: TimeInterval
        let expiresAt: TimeInterval
        let sequence: UInt64
    }

    private let lock = NSLock()
    private let negativeTTL: TimeInterval
    private let maxNegativeEntries: Int
    private let clock: Clock
    private let loader: Loader
    private let onWaitersChanged: (@Sendable (ImageRequestKey, Int) -> Void)?

    private var inFlight: [ImageRequestKey: InFlightEntry] = [:]
    private var negativeEntries: [ImageRequestKey.NegativeCacheKey: NegativeEntry] = [:]
    private var nextID: UInt64 = 1
    private var nextSequence: UInt64 = 1

    public convenience init(
        negativeTTL: TimeInterval = 15,
        maxNegativeEntries: Int = 256,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        loader: @escaping Loader
    ) {
        self.init(
            negativeTTL: negativeTTL,
            maxNegativeEntries: maxNegativeEntries,
            clock: clock,
            onWaitersChanged: nil,
            loader: loader
        )
    }

    /// - Parameter onWaitersChanged: Invoked while `lock` is held whenever a key's active waiter count changes
    ///   (after a waiter registers, cancels, or its shared load finishes). The count is the post-change value for that key.
    ///   Implementations must not call back into this coordinator or block; doing so can deadlock or stall peers.
    internal init(
        negativeTTL: TimeInterval = 15,
        maxNegativeEntries: Int = 256,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        onWaitersChanged: (@Sendable (ImageRequestKey, Int) -> Void)?,
        loader: @escaping Loader
    ) {
        self.negativeTTL = max(0, negativeTTL)
        self.maxNegativeEntries = max(0, maxNegativeEntries)
        self.clock = clock
        self.onWaitersChanged = onWaitersChanged
        self.loader = loader
    }

    public var inFlightCount: Int {
        lock.withLock { inFlight.count }
    }

    public var negativeEntryCount: Int {
        lock.withLock { negativeEntries.count }
    }

    public func waiterCount(for key: ImageRequestKey) -> Int {
        lock.withLock { inFlight[key]?.waiters.count ?? 0 }
    }

    public func load(for key: ImageRequestKey) async throws -> Value {
        try Task.checkCancellation()
        let waiterID = allocateID()
        let waiter = WaiterState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.registerWaiter(
                    id: waiterID,
                    waiter: waiter,
                    for: key,
                    continuation: continuation
                )
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID, waiter: waiter, for: key)
        }
    }

    private func allocateID() -> UInt64 {
        lock.withLock {
            let id = nextID
            nextID += 1
            return id
        }
    }

    private func notifyWaitersChangedLocked(for key: ImageRequestKey, count: Int) {
        onWaitersChanged?(key, count)
    }

    private func registerWaiter(
        id waiterID: UInt64,
        waiter: WaiterState,
        for key: ImageRequestKey,
        continuation: CheckedContinuation<Value, Error>
    ) {
        var immediateError: Error?

        lock.withLock {
            switch waiter.phase {
            case .cancelledBeforeRegister:
                waiter.phase = .finished
                immediateError = CancellationError()
                return
            case .finished, .registered:
                return
            case .pending:
                break
            }

            let now = clock()
            let negativeKey = key.negativeCacheKey
            if let neg = negativeEntries[negativeKey] {
                if now >= neg.recordedAt && now < neg.expiresAt {
                    waiter.phase = .finished
                    immediateError = neg.error
                    return
                }
                negativeEntries.removeValue(forKey: negativeKey)
            }

            if let existing = inFlight[key] {
                waiter.phase = .registered(loadID: existing.id, continuation: continuation)
                existing.waiters[waiterID] = waiter
                notifyWaitersChangedLocked(for: key, count: existing.waiters.count)
                return
            }

            let loadID = nextID
            nextID += 1
            let entry = InFlightEntry(id: loadID)
            waiter.phase = .registered(loadID: loadID, continuation: continuation)
            entry.waiters[waiterID] = waiter
            inFlight[key] = entry
            notifyWaitersChangedLocked(for: key, count: 1)

            let loader = self.loader
            entry.task = Task { [weak self] in
                do {
                    let value = try await loader(key)
                    self?.completeLoad(loadID: loadID, for: key, result: .success(value))
                } catch {
                    self?.completeLoad(loadID: loadID, for: key, result: .failure(error))
                }
            }
        }

        if let immediateError {
            continuation.resume(throwing: immediateError)
        }
    }

    private func cancelWaiter(id waiterID: UInt64, waiter: WaiterState, for key: ImageRequestKey) {
        var continuationToCancel: CheckedContinuation<Value, Error>?
        var taskToCancel: Task<Void, Never>?

        lock.withLock {
            switch waiter.phase {
            case .pending:
                waiter.phase = .cancelledBeforeRegister
                return
            case .cancelledBeforeRegister, .finished:
                return
            case .registered(let loadID, let continuation):
                waiter.phase = .finished
                continuationToCancel = continuation
                if let entry = inFlight[key], entry.id == loadID {
                    entry.waiters.removeValue(forKey: waiterID)
                    if entry.waiters.isEmpty {
                        inFlight.removeValue(forKey: key)
                        taskToCancel = entry.task
                    }
                    notifyWaitersChangedLocked(for: key, count: entry.waiters.count)
                }
            }
        }

        continuationToCancel?.resume(throwing: CancellationError())
        taskToCancel?.cancel()
    }

    private func completeLoad(loadID: UInt64, for key: ImageRequestKey, result: Result<Value, Error>) {
        var continuations: [CheckedContinuation<Value, Error>] = []

        lock.withLock {
            guard let entry = inFlight[key], entry.id == loadID else {
                return
            }
            inFlight.removeValue(forKey: key)
            notifyWaitersChangedLocked(for: key, count: 0)

            for waiter in entry.waiters.values {
                if case .registered(_, let continuation) = waiter.phase {
                    waiter.phase = .finished
                    continuations.append(continuation)
                }
            }
            entry.waiters.removeAll()

            switch result {
            case .success:
                negativeEntries.removeValue(forKey: key.negativeCacheKey)
            case .failure(let error):
                if !Self.isCancellationError(error) && !Task.isCancelled {
                    recordNegativeEntryLocked(for: key.negativeCacheKey, error: error, now: clock())
                }
            }
        }

        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    private func recordNegativeEntryLocked(
        for negativeKey: ImageRequestKey.NegativeCacheKey,
        error: Error,
        now: TimeInterval
    ) {
        guard negativeTTL > 0, maxNegativeEntries > 0 else { return }

        negativeEntries = negativeEntries.filter { _, entry in
            now >= entry.recordedAt && now < entry.expiresAt
        }

        let seq = nextSequence
        nextSequence += 1
        let entry = NegativeEntry(
            error: error,
            recordedAt: now,
            expiresAt: now + negativeTTL,
            sequence: seq
        )

        if negativeEntries[negativeKey] == nil, negativeEntries.count >= maxNegativeEntries {
            if let oldestKey = negativeEntries.min(by: { lhs, rhs in
                if lhs.value.expiresAt != rhs.value.expiresAt {
                    return lhs.value.expiresAt < rhs.value.expiresAt
                }
                return lhs.value.sequence < rhs.value.sequence
            })?.key {
                negativeEntries.removeValue(forKey: oldestKey)
            }
        }

        negativeEntries[negativeKey] = entry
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
