import Foundation

public struct VeleRowResult: Sendable {
    public let id: String
    public let title: String
    public let items: [VeleItem]

    public init(id: String, title: String, items: [VeleItem]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

public struct VeleRowSpec {
    public let id: String
    public let title: String
    public let load: () async -> [VeleItem]

    public init(id: String, title: String, load: @escaping () async -> [VeleItem]) {
        self.id = id
        self.title = title
        self.load = load
    }
}

public protocol VeleHomeDataSource: Sendable {
    func views() async throws -> [VeleItem]
    func resume(limit: Int) async throws -> [VeleItem]
    func nextUp(limit: Int) async throws -> [VeleItem]
    func latest(parentId: String, limit: Int) async throws -> [VeleItem]
}

extension VeleClient: @unchecked Sendable, VeleHomeDataSource {}

public struct VeleHomeSnapshot: Sendable {
    public let generation: UInt64
    public let session: VeleSession?
    public let rows: [VeleHomeRow]
    public let libraries: [VeleItem]
    public let isLoading: Bool
    public let fromCache: Bool
    public let errorMessage: String?
    public let refreshFailures: [String]

    public init(
        generation: UInt64,
        session: VeleSession?,
        rows: [VeleHomeRow],
        libraries: [VeleItem],
        isLoading: Bool,
        fromCache: Bool,
        errorMessage: String? = nil,
        refreshFailures: [String] = []
    ) {
        self.generation = generation
        self.session = session
        self.rows = rows
        self.libraries = libraries
        self.isLoading = isLoading
        self.fromCache = fromCache
        self.errorMessage = errorMessage
        self.refreshFailures = refreshFailures
    }
}

public struct VeleHomeState: Sendable {
    public private(set) var rows: [VeleHomeRow] = []
    public private(set) var libraries: [VeleItem] = []
    public private(set) var isLoading: Bool = false
    public private(set) var homeError: String?
    public private(set) var otherError: String?
    public private(set) var refreshFailures: [String] = []

    public var errorText: String? {
        otherError ?? homeError
    }

    public init(
        rows: [VeleHomeRow] = [],
        libraries: [VeleItem] = [],
        isLoading: Bool = false,
        homeError: String? = nil,
        otherError: String? = nil,
        refreshFailures: [String] = []
    ) {
        self.rows = rows
        self.libraries = libraries
        self.isLoading = isLoading
        self.homeError = homeError
        self.otherError = otherError
        self.refreshFailures = refreshFailures
    }

    @discardableResult
    public mutating func applySnapshot(
        _ snapshot: VeleHomeSnapshot,
        isCurrentGeneration: Bool = true
    ) -> Bool {
        guard isCurrentGeneration else { return false }
        rows = snapshot.rows
        libraries = snapshot.libraries
        isLoading = snapshot.isLoading
        homeError = snapshot.errorMessage
        refreshFailures = snapshot.refreshFailures
        return true
    }

    public mutating func setOtherError(_ message: String?) {
        otherError = message
    }

    public mutating func resetForSessionChange() {
        rows = []
        libraries = []
        isLoading = false
        homeError = nil
        otherError = nil
        refreshFailures = []
    }
}

public enum VeleHomeLoader {
    public static let resumeRowId = "resume"
    public static let nextUpRowId = "nextup"
    public static let latestRowPrefix = "latest-"
    public static let resumeTitle = "继续观看"
    public static let nextUpTitle = "接下来"

    public static func latestRowId(for libraryId: String) -> String {
        "\(latestRowPrefix)\(libraryId)"
    }

    public static func latestRowTitle(for libraryName: String) -> String {
        "最新 · \(libraryName)"
    }

    public static func eligibleLibraries(_ libraries: [VeleItem]) -> [VeleItem] {
        var seen = Set<String>()
        return libraries.filter { lib in
            let ct = (lib.collectionType ?? "").lowercased()
            guard ct == "movies" || ct == "tvshows" else { return false }
            return seen.insert(lib.id).inserted
        }
    }

    public static func orderedRows(
        _ rows: [VeleHomeRow],
        libraries: [VeleItem],
        preserveUnknownLatest: Bool = false
    ) -> [VeleHomeRow] {
        var byId: [String: VeleHomeRow] = [:]
        byId.reserveCapacity(rows.count)
        for row in rows {
            byId[row.id] = row
        }

        var ordered: [VeleHomeRow] = []
        ordered.reserveCapacity(rows.count)
        var emitted = Set<String>()

        if let resume = byId[resumeRowId] {
            ordered.append(resume)
            emitted.insert(resumeRowId)
        }
        if let nextUp = byId[nextUpRowId] {
            ordered.append(nextUp)
            emitted.insert(nextUpRowId)
        }

        for lib in eligibleLibraries(libraries) {
            let rowId = latestRowId(for: lib.id)
            if let existing = byId[rowId] {
                ordered.append(VeleHomeRow(
                    id: rowId,
                    title: latestRowTitle(for: lib.name),
                    items: existing.items
                ))
                emitted.insert(rowId)
            }
        }

        if preserveUnknownLatest {
            for row in rows where !emitted.contains(row.id) {
                ordered.append(row)
                emitted.insert(row.id)
            }
        }

        return ordered
    }

    public static func rowSpecs(client: VeleClient, libraries: [VeleItem]) -> [VeleRowSpec] {
        var specs: [VeleRowSpec] = []
        specs.append(VeleRowSpec(id: resumeRowId, title: resumeTitle) {
            (try? await client.resume(limit: 20)) ?? []
        })
        specs.append(VeleRowSpec(id: nextUpRowId, title: nextUpTitle) {
            (try? await client.nextUp(limit: 20)) ?? []
        })
        for lib in eligibleLibraries(libraries) {
            specs.append(VeleRowSpec(id: latestRowId(for: lib.id), title: latestRowTitle(for: lib.name)) {
                (try? await client.latest(parentId: lib.id, limit: 20)) ?? []
            })
        }
        return specs
    }

    public static func loadRows(
        specs: [VeleRowSpec],
        maxConcurrency: Int = 6,
        onRow: @escaping (VeleRowResult) async -> Void
    ) async {
        let limit = max(1, maxConcurrency)
        await withTaskGroup(of: VeleRowResult?.self) { group in
            var it = specs.makeIterator()
            var active = 0
            while let spec = it.next() {
                if active >= limit {
                    if let outer = await group.next(), let r = outer {
                        await onRow(r)
                    }
                    active -= 1
                }
                group.addTask {
                    let items = await spec.load()
                    if items.isEmpty { return nil }
                    return VeleRowResult(id: spec.id, title: spec.title, items: items)
                }
                active += 1
            }
            while active > 0 {
                if let outer = await group.next(), let r = outer {
                    await onRow(r)
                }
                active -= 1
            }
        }
    }
}

public final class VeleHomeController: @unchecked Sendable {
    private enum PendingRowJob {
        case resume
        case nextUp
        case latest(libraryId: String)

        var key: String {
            switch self {
            case .resume: return VeleHomeLoader.resumeRowId
            case .nextUp: return VeleHomeLoader.nextUpRowId
            case .latest(let id): return VeleHomeLoader.latestRowId(for: id)
            }
        }
    }

    private enum RefreshEvent: Sendable {
        case viewsFinished(Result<[VeleItem], Error>)
        case rowFinished(key: String, result: Result<[VeleItem], Error>)
    }

    private let cache: VeleCache
    private let maxConcurrency: Int
    private let lock = NSLock()

    private var generation: UInt64 = 0
    private var session: VeleSession?
    private var rows: [VeleHomeRow] = []
    private var libraries: [VeleItem] = []
    private var isLoading = false
    private var fromCache = false
    private var errorMessage: String?
    private var refreshFailures: [String] = []

    private var refreshTask: Task<Void, Never>?
    private var activeChildTasks: [String: Task<Void, Never>] = [:]
    private var snapshotContinuations: [UUID: AsyncStream<VeleHomeSnapshot>.Continuation] = [:]

    public init(cache: VeleCache = .shared, maxConcurrency: Int = 6) {
        self.cache = cache
        self.maxConcurrency = max(1, maxConcurrency)
    }

    deinit {
        let (tasks, continuations): ([Task<Void, Never>], [AsyncStream<VeleHomeSnapshot>.Continuation]) = lock.withLock {
            var all: [Task<Void, Never>] = Array(activeChildTasks.values)
            if let refreshTask { all.append(refreshTask) }
            activeChildTasks.removeAll()
            refreshTask = nil
            let conts = Array(snapshotContinuations.values)
            snapshotContinuations.removeAll()
            return (all, conts)
        }
        for task in tasks { task.cancel() }
        for cont in continuations { cont.finish() }
    }

    public func currentSnapshot() -> VeleHomeSnapshot {
        lock.withLock { makeSnapshotLocked() }
    }

    public func isCurrentGeneration(_ generation: UInt64) -> Bool {
        lock.withLock { self.generation == generation }
    }

    public func snapshots() -> AsyncStream<VeleHomeSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock {
                snapshotContinuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock {
                    _ = self.snapshotContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    @discardableResult
    public func activate(session: VeleSession, source: any VeleHomeDataSource) -> VeleHomeSnapshot {
        let (snapshot, tasksToCancel): (VeleHomeSnapshot, [Task<Void, Never>]) = lock.withLock {
            let cachedLibraries = cache.loadLibraries(session: session) ?? []
            let rawCachedRows = cache.loadHome(session: session) ?? []
            let initialRows = VeleHomeLoader.orderedRows(
                rawCachedRows,
                libraries: cachedLibraries,
                preserveUnknownLatest: cachedLibraries.isEmpty
            )
            return startRefreshLocked(
                session: session,
                source: source,
                initialLibraries: cachedLibraries,
                initialRows: initialRows,
                fromCache: !initialRows.isEmpty
            )
        }
        for task in tasksToCancel { task.cancel() }
        return snapshot
    }

    @discardableResult
    public func refresh(
        session: VeleSession,
        source: any VeleHomeDataSource,
        force: Bool = false
    ) -> VeleHomeSnapshot {
        let (snapshot, tasksToCancel): (VeleHomeSnapshot, [Task<Void, Never>]) = lock.withLock {
            if self.session == session {
                if self.isLoading && !force {
                    return (makeSnapshotLocked(), [])
                }
                let seedLibraries = self.libraries.isEmpty ? (cache.loadLibraries(session: session) ?? []) : self.libraries
                let rawSeedRows = self.rows.isEmpty ? (cache.loadHome(session: session) ?? []) : self.rows
                let seedRows = VeleHomeLoader.orderedRows(
                    rawSeedRows,
                    libraries: seedLibraries,
                    preserveUnknownLatest: seedLibraries.isEmpty
                )
                return startRefreshLocked(
                    session: session,
                    source: source,
                    initialLibraries: seedLibraries,
                    initialRows: seedRows,
                    fromCache: false
                )
            } else {
                let cachedLibraries = cache.loadLibraries(session: session) ?? []
                let rawCachedRows = cache.loadHome(session: session) ?? []
                let initialRows = VeleHomeLoader.orderedRows(
                    rawCachedRows,
                    libraries: cachedLibraries,
                    preserveUnknownLatest: cachedLibraries.isEmpty
                )
                return startRefreshLocked(
                    session: session,
                    source: source,
                    initialLibraries: cachedLibraries,
                    initialRows: initialRows,
                    fromCache: !initialRows.isEmpty
                )
            }
        }
        for task in tasksToCancel { task.cancel() }
        return snapshot
    }

    @discardableResult
    public func logout(clearCache: Bool = true) -> VeleHomeSnapshot {
        let (snapshot, tasksToCancel): (VeleHomeSnapshot, [Task<Void, Never>]) = lock.withLock {
            generation &+= 1
            let oldSession = session
            var toCancel = Array(activeChildTasks.values)
            if let refreshTask { toCancel.append(refreshTask) }
            refreshTask = nil
            activeChildTasks.removeAll()

            session = nil
            rows = []
            libraries = []
            isLoading = false
            fromCache = false
            errorMessage = nil
            refreshFailures = []

            if clearCache, let oldSession {
                cache.clear(session: oldSession)
            }

            let snap = makeSnapshotLocked()
            yieldSnapshotLocked(snap)
            return (snap, toCancel)
        }
        for task in tasksToCancel { task.cancel() }
        return snapshot
    }

    public func waitForCurrentRefresh() async {
        let task: Task<Void, Never>? = lock.withLock { refreshTask }
        await task?.value
    }

    // MARK: - Internal Refresh Execution

    private func makeSnapshotLocked() -> VeleHomeSnapshot {
        VeleHomeSnapshot(
            generation: generation,
            session: session,
            rows: rows,
            libraries: libraries,
            isLoading: isLoading,
            fromCache: fromCache,
            errorMessage: errorMessage,
            refreshFailures: refreshFailures
        )
    }

    private func yieldSnapshotLocked(_ snapshot: VeleHomeSnapshot) {
        for cont in snapshotContinuations.values {
            cont.yield(snapshot)
        }
    }

    private func startRefreshLocked(
        session: VeleSession,
        source: any VeleHomeDataSource,
        initialLibraries: [VeleItem],
        initialRows: [VeleHomeRow],
        fromCache: Bool
    ) -> (VeleHomeSnapshot, [Task<Void, Never>]) {
        generation &+= 1
        let gen = generation

        var toCancel = Array(activeChildTasks.values)
        if let old = refreshTask { toCancel.append(old) }
        activeChildTasks.removeAll()

        self.session = session
        self.libraries = initialLibraries
        self.rows = initialRows
        self.isLoading = true
        self.fromCache = fromCache
        self.errorMessage = nil
        self.refreshFailures = []

        let initialSnapshot = makeSnapshotLocked()
        yieldSnapshotLocked(initialSnapshot)

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runRefresh(
                generation: gen,
                session: session,
                source: source,
                initialLibraries: initialLibraries,
                initialRows: initialRows
            )
        }
        self.refreshTask = task
        return (initialSnapshot, toCancel)
    }

    private func registerChildTask(_ task: Task<Void, Never>, key: String, generation gen: UInt64) {
        let shouldCancel: Bool = lock.withLock {
            guard self.generation == gen else { return true }
            activeChildTasks[key] = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func removeChildTask(key: String, generation gen: UInt64, cancel: Bool = false) {
        let task: Task<Void, Never>? = lock.withLock {
            guard self.generation == gen else { return nil }
            return activeChildTasks.removeValue(forKey: key)
        }
        if cancel {
            task?.cancel()
        }
    }

    private func cleanupGeneration(_ gen: UInt64) {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            guard self.generation == gen else { return [] }
            let remaining = Array(activeChildTasks.values)
            activeChildTasks.removeAll()
            return remaining
        }
        for task in tasksToCancel { task.cancel() }
    }

    private func runRefresh(
        generation gen: UInt64,
        session: VeleSession,
        source: any VeleHomeDataSource,
        initialLibraries: [VeleItem],
        initialRows: [VeleHomeRow]
    ) async {
        guard isCurrentGeneration(gen), !Task.isCancelled else { return }

        let (eventStream, eventContinuation) = AsyncStream<RefreshEvent>.makeStream()
        defer {
            eventContinuation.finish()
            cleanupGeneration(gen)
        }

        var rowsById: [String: VeleHomeRow] = [:]
        for row in initialRows {
            rowsById[row.id] = row
        }
        let initialRowOrder = initialRows.map(\.id)
        var activeLibraries = initialLibraries
        var hasFreshViews = false
        var viewsDone = false
        var viewsOutcome: Bool?
        var viewsError: Error?
        var didReceiveFreshData = false
        var rowOutcomes: [String: Bool] = [:]

        var pendingQueue: [PendingRowJob] = [.resume, .nextUp]
        for lib in VeleHomeLoader.eligibleLibraries(initialLibraries) {
            pendingQueue.append(.latest(libraryId: lib.id))
        }
        var startedRowKeys = Set<String>()
        var inFlightRowKeys = Set<String>()
        var allowedLatestIds: Set<String>? = initialLibraries.isEmpty
            ? nil
            : Set(VeleHomeLoader.eligibleLibraries(initialLibraries).map(\.id))

        let viewsTask = Task {
            do {
                let fresh = try await source.views()
                eventContinuation.yield(.viewsFinished(.success(fresh)))
            } catch {
                eventContinuation.yield(.viewsFinished(.failure(error)))
            }
        }
        registerChildTask(viewsTask, key: "__views__", generation: gen)

        func pumpQueue() {
            while inFlightRowKeys.count < maxConcurrency && !pendingQueue.isEmpty {
                let job = pendingQueue.removeFirst()
                if case .latest(let libId) = job, hasFreshViews, allowedLatestIds?.contains(libId) == false {
                    continue
                }
                guard startedRowKeys.insert(job.key).inserted else { continue }
                inFlightRowKeys.insert(job.key)
                let key = job.key
                let child = Task {
                    do {
                        let items: [VeleItem]
                        switch job {
                        case .resume:
                            items = try await source.resume(limit: 20)
                        case .nextUp:
                            items = try await source.nextUp(limit: 20)
                        case .latest(let libId):
                            items = try await source.latest(parentId: libId, limit: 20)
                        }
                        eventContinuation.yield(.rowFinished(key: key, result: .success(items)))
                    } catch {
                        eventContinuation.yield(.rowFinished(key: key, result: .failure(error)))
                    }
                }
                registerChildTask(child, key: key, generation: gen)
            }
        }

        func buildOrderedRows() -> [VeleHomeRow] {
            var orderedInput: [VeleHomeRow] = []
            orderedInput.reserveCapacity(rowsById.count)
            var added = Set<String>()
            for id in initialRowOrder {
                if let row = rowsById[id] {
                    orderedInput.append(row)
                    added.insert(id)
                }
            }
            for (id, row) in rowsById where !added.contains(id) {
                orderedInput.append(row)
            }
            return VeleHomeLoader.orderedRows(
                orderedInput,
                libraries: activeLibraries,
                preserveUnknownLatest: !hasFreshViews && activeLibraries.isEmpty
            )
        }

        func resolveTitle(for key: String) -> String {
            if key == VeleHomeLoader.resumeRowId { return VeleHomeLoader.resumeTitle }
            if key == VeleHomeLoader.nextUpRowId { return VeleHomeLoader.nextUpTitle }
            if key.hasPrefix(VeleHomeLoader.latestRowPrefix) {
                let libId = String(key.dropFirst(VeleHomeLoader.latestRowPrefix.count))
                if let lib = activeLibraries.first(where: { $0.id == libId }) {
                    return VeleHomeLoader.latestRowTitle(for: lib.name)
                }
            }
            return rowsById[key]?.title ?? key
        }

        func computeRefreshFailures() -> [String] {
            var failures: [String] = []
            if viewsOutcome != true {
                failures.append("views")
            }
            if rowOutcomes[VeleHomeLoader.resumeRowId] != true {
                failures.append(VeleHomeLoader.resumeRowId)
            }
            if rowOutcomes[VeleHomeLoader.nextUpRowId] != true {
                failures.append(VeleHomeLoader.nextUpRowId)
            }
            for (index, lib) in VeleHomeLoader.eligibleLibraries(activeLibraries).enumerated() {
                let key = VeleHomeLoader.latestRowId(for: lib.id)
                if rowOutcomes[key] != true {
                    failures.append("\(VeleHomeLoader.latestRowPrefix)\(index)")
                }
            }
            return failures
        }

        @discardableResult
        func commitState(
            orderedRows: [VeleHomeRow],
            saveLibraries: Bool,
            saveHome: Bool,
            finished: Bool,
            errorMsg: String?
        ) -> Bool {
            let finalFailures = finished ? computeRefreshFailures() : []
            return lock.withLock {
                guard self.generation == gen, self.session == session else { return false }
                self.libraries = activeLibraries
                self.rows = orderedRows
                self.isLoading = !finished
                self.fromCache = false
                self.errorMessage = errorMsg
                self.refreshFailures = finalFailures
                if saveLibraries {
                    cache.saveLibraries(activeLibraries, session: session)
                }
                if saveHome {
                    cache.saveHome(orderedRows, session: session)
                }
                yieldSnapshotLocked(makeSnapshotLocked())
                return true
            }
        }

        pumpQueue()

        await withTaskCancellationHandler {
            for await event in eventStream {
                guard isCurrentGeneration(gen), !Task.isCancelled else { break }

                switch event {
                case .viewsFinished(let result):
                    viewsDone = true
                    removeChildTask(key: "__views__", generation: gen)

                    switch result {
                    case .success(let freshLibraries):
                        viewsOutcome = true
                        didReceiveFreshData = true
                        hasFreshViews = true
                        activeLibraries = freshLibraries

                        let eligible = VeleHomeLoader.eligibleLibraries(freshLibraries)
                        let allowedIds = Set(eligible.map(\.id))
                        allowedLatestIds = allowedIds

                        // Drop removed libraries from current rows and update renamed titles.
                        for key in Array(rowsById.keys) where key.hasPrefix(VeleHomeLoader.latestRowPrefix) {
                            let libId = String(key.dropFirst(VeleHomeLoader.latestRowPrefix.count))
                            if !allowedIds.contains(libId) {
                                rowsById.removeValue(forKey: key)
                            }
                        }
                        for lib in eligible {
                            let key = VeleHomeLoader.latestRowId(for: lib.id)
                            if let existing = rowsById[key] {
                                rowsById[key] = VeleHomeRow(
                                    id: key,
                                    title: VeleHomeLoader.latestRowTitle(for: lib.name),
                                    items: existing.items
                                )
                            }
                        }

                        // Remove queued/in-flight fetches for libraries that no longer exist.
                        pendingQueue.removeAll { job in
                            if case .latest(let libId) = job {
                                return !allowedIds.contains(libId)
                            }
                            return false
                        }
                        for key in Array(inFlightRowKeys) where key.hasPrefix(VeleHomeLoader.latestRowPrefix) {
                            let libId = String(key.dropFirst(VeleHomeLoader.latestRowPrefix.count))
                            if !allowedIds.contains(libId) {
                                inFlightRowKeys.remove(key)
                                removeChildTask(key: key, generation: gen, cancel: true)
                            }
                        }

                        // Schedule newly added libraries in server order.
                        for lib in eligible {
                            let key = VeleHomeLoader.latestRowId(for: lib.id)
                            if !startedRowKeys.contains(key),
                               !pendingQueue.contains(where: { $0.key == key }) {
                                pendingQueue.append(.latest(libraryId: lib.id))
                            }
                        }

                        pumpQueue()

                        let ordered = buildOrderedRows()
                        let finished = viewsDone && inFlightRowKeys.isEmpty && pendingQueue.isEmpty
                        if !commitState(
                            orderedRows: ordered,
                            saveLibraries: true,
                            saveHome: !ordered.isEmpty || finished || !initialRows.isEmpty,
                            finished: finished,
                            errorMsg: nil
                        ) {
                            return
                        }

                    case .failure(let error):
                        viewsOutcome = false
                        viewsError = error
                        let ordered = buildOrderedRows()
                        let finished = viewsDone && inFlightRowKeys.isEmpty && pendingQueue.isEmpty
                        if finished {
                            let errText = "连接失败：\(error.localizedDescription)"
                            if !commitState(
                                orderedRows: ordered,
                                saveLibraries: false,
                                saveHome: didReceiveFreshData,
                                finished: true,
                                errorMsg: errText
                            ) {
                                return
                            }
                        }
                    }

                case .rowFinished(let key, let result):
                    removeChildTask(key: key, generation: gen)

                    // Ignore late results for libraries removed during reconciliation.
                    guard inFlightRowKeys.remove(key) != nil else { continue }
                    pumpQueue()

                    var allowed = true
                    if key.hasPrefix(VeleHomeLoader.latestRowPrefix), hasFreshViews {
                        let libId = String(key.dropFirst(VeleHomeLoader.latestRowPrefix.count))
                        allowed = allowedLatestIds?.contains(libId) ?? false
                    }

                    if allowed {
                        switch result {
                        case .success(let items):
                            rowOutcomes[key] = true
                            didReceiveFreshData = true
                            if items.isEmpty {
                                rowsById.removeValue(forKey: key)
                            } else {
                                rowsById[key] = VeleHomeRow(
                                    id: key,
                                    title: resolveTitle(for: key),
                                    items: items
                                )
                            }
                        case .failure:
                            rowOutcomes[key] = false
                            break
                        }
                    }

                    let ordered = buildOrderedRows()
                    let finished = viewsDone && inFlightRowKeys.isEmpty && pendingQueue.isEmpty
                    let errText: String? = finished
                        ? viewsError.map { "连接失败：\($0.localizedDescription)" }
                        : nil
                    if !commitState(
                        orderedRows: ordered,
                        saveLibraries: false,
                        saveHome: didReceiveFreshData,
                        finished: finished,
                        errorMsg: errText
                    ) {
                        return
                    }
                }

                if viewsDone && inFlightRowKeys.isEmpty && pendingQueue.isEmpty {
                    break
                }
            }
        } onCancel: {
            eventContinuation.finish()
        }
    }
}
