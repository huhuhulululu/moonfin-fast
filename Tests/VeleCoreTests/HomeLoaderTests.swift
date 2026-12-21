import Foundation
import XCTest
@testable import VeleCore

final class HomeLoaderTests: XCTestCase {

    // MARK: - Test Fixtures & Controlled Stubs

    private func makeSession(
        serverId: String = "srv-a",
        userId: String = "user-a",
        serverURL: String = "https://example.invalid"
    ) -> VeleSession {
        VeleSession(
            serverURL: serverURL,
            serverName: "Server \(serverId)",
            serverId: serverId,
            userId: userId,
            userName: "Account \(userId)",
            token: "tok-\(serverId)-\(userId)"
        )
    }

    private func makeLibrary(id: String, name: String, collectionType: String = "movies") -> VeleItem {
        VeleItem(id: id, name: name, type: "CollectionFolder", collectionType: collectionType)
    }

    private func makeItem(id: String, name: String? = nil, type: String = "Movie") -> VeleItem {
        VeleItem(id: id, name: name ?? "Item \(id)", type: type)
    }

    private func makeTempCache() -> (VeleCache, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vele-home-loader-tests-\(UUID().uuidString)", isDirectory: true)
        return (VeleCache(root: root), root)
    }

    // MARK: - A1: Cached rows delivered immediately before any stubbed response completes

    func testA1_CachedRowsDeliveredBeforeAnyStubbedResponseCompletes() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "movies")
        let cachedRows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r1")]),
            VeleHomeRow(id: "latest-lib-1", title: "最新 · Library 1", items: [makeItem(id: "cached-l1")]),
        ]
        cache.saveLibraries([lib1], session: session)
        cache.saveHome(cachedRows, session: session)

        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latest1Gate = AsyncGate<[VeleItem]>()
        defer {
            Task {
                await viewsGate.releaseIfNeeded(.success([lib1]))
                await resumeGate.releaseIfNeeded(.success([]))
                await nextUpGate.releaseIfNeeded(.success([]))
                await latest1Gate.releaseIfNeeded(.success([]))
            }
        }

        let stub = StubHomeDataSource(
            views: { try await viewsGate.wait() },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { parentId, _ in
                if parentId == "lib-1" { return try await latest1Gate.wait() }
                return []
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        let initial = controller.activate(session: session, source: stub)

        // Cached rows must be delivered immediately before any stubbed response completes.
        XCTAssertTrue(initial.fromCache)
        XCTAssertTrue(initial.isLoading)
        XCTAssertEqual(initial.rows.map(\.id), ["resume", "latest-lib-1"])
        XCTAssertEqual(initial.rows.first?.items.map(\.id), ["cached-r1"])

        let firstStreamed = try await collector.waitForFirst { $0.fromCache }
        XCTAssertEqual(firstStreamed.rows.map(\.id), ["resume", "latest-lib-1"])
        XCTAssertEqual(firstStreamed.rows[1].items.map(\.id), ["cached-l1"])

        // Resume, NextUp, and cached Latest must start without waiting for Views to complete.
        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latest1Gate.waitUntilWaiting()

        // Now complete all stubbed responses with fresh items.
        await resumeGate.release(.success([makeItem(id: "fresh-r1")]))
        await nextUpGate.release(.success([makeItem(id: "fresh-n1")]))
        await latest1Gate.release(.success([makeItem(id: "fresh-l1")]))
        await viewsGate.release(.success([lib1]))

        await controller.waitForCurrentRefresh()
        let finalSnapshot = controller.currentSnapshot()
        XCTAssertFalse(finalSnapshot.isLoading)
        XCTAssertEqual(finalSnapshot.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])
        XCTAssertEqual(finalSnapshot.rows[0].items.map(\.id), ["fresh-r1"])
        XCTAssertEqual(finalSnapshot.rows[1].items.map(\.id), ["fresh-n1"])
        XCTAssertEqual(finalSnapshot.rows[2].items.map(\.id), ["fresh-l1"])
    }

    // MARK: - A2: Resume stalled does not hold back NextUp and Latest rows

    func testA2_ResumeStalledDeliversNextUpAndLatestBeforeResumeCompletes() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "movies")
        let lib2 = makeLibrary(id: "lib-2", name: "Library 2", collectionType: "tvshows")

        let resumeGate = AsyncGate<[VeleItem]>()
        defer {
            Task { await resumeGate.releaseIfNeeded(.success([])) }
        }

        let stub = StubHomeDataSource(
            views: { [lib1, lib2] },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in [self.makeItem(id: "n1", type: "Episode")] },
            latest: { parentId, _ in [self.makeItem(id: "item-\(parentId)")] }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        controller.activate(session: session, source: stub)

        // NextUp and both Latest rows must arrive while Resume is still stalled.
        let beforeResume = try await collector.waitForFirst { snap in
            snap.rows.map(\.id) == ["nextup", "latest-lib-1", "latest-lib-2"]
        }
        XCTAssertTrue(beforeResume.isLoading)
        let resumeStillWaiting = await resumeGate.isWaiting()
        XCTAssertTrue(resumeStillWaiting, "Resume should still be stalled when NextUp and Latest are delivered")

        // Now release Resume; it must appear first in deterministic order.
        await resumeGate.release(.success([makeItem(id: "r1")]))
        await controller.waitForCurrentRefresh()

        let finalSnapshot = controller.currentSnapshot()
        XCTAssertFalse(finalSnapshot.isLoading)
        XCTAssertEqual(finalSnapshot.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
    }

    // MARK: - A3: 9 libraries produce 9 Latest rows in server order regardless of completion order

    func testA3_NineLibrariesProduceNineLatestRowsInServerOrderRegardlessOfCompletionOrder() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let eligibleLibs: [VeleItem] = (1...9).map { idx in
            makeLibrary(
                id: "lib-\(idx)",
                name: "Library \(idx)",
                collectionType: idx % 2 == 1 ? "movies" : "tvshows"
            )
        }
        let musicLib = makeLibrary(id: "lib-music", name: "Audio", collectionType: "music")
        let allViews = Array(eligibleLibs.prefix(4)) + [musicLib] + Array(eligibleLibs.dropFirst(4))

        // Also verify VeleHomeLoader.rowSpecs no longer caps at 4 libraries.
        let client = VeleClient(baseURL: URL(string: "https://example.invalid")!, session: session)
        let specs = VeleHomeLoader.rowSpecs(client: client, libraries: allViews)
        let expectedIds = ["resume", "nextup"] + (1...9).map { "latest-lib-\($0)" }
        XCTAssertEqual(specs.map(\.id), expectedIds)

        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        var latestGates: [String: AsyncGate<[VeleItem]>] = [:]
        for lib in eligibleLibs {
            latestGates[lib.id] = AsyncGate<[VeleItem]>()
        }
        let capturedLatestGates = latestGates
        defer {
            Task {
                await resumeGate.releaseIfNeeded(.success([]))
                await nextUpGate.releaseIfNeeded(.success([]))
                for gate in capturedLatestGates.values {
                    await gate.releaseIfNeeded(.success([]))
                }
            }
        }

        let stub = StubHomeDataSource(
            views: { allViews },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { parentId, _ in
                guard let gate = capturedLatestGates[parentId] else { return [] }
                return try await gate.wait()
            }
        )

        // Allow all 11 row requests concurrently so we can release them in completely scrambled order.
        let controller = VeleHomeController(cache: cache, maxConcurrency: 12)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        controller.activate(session: session, source: stub)

        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        for lib in eligibleLibs {
            try await capturedLatestGates[lib.id]!.waitUntilWaiting()
        }

        // Release in scrambled/reverse order: latest 9,5,2,8,1,7,3,6,4, then nextup, then resume last.
        let releaseOrder = [9, 5, 2, 8, 1, 7, 3, 6, 4]
        for idx in releaseOrder {
            let libId = "lib-\(idx)"
            await capturedLatestGates[libId]!.release(.success([makeItem(id: "item-\(libId)")]))
            _ = try await collector.waitForFirst { snap in
                snap.rows.contains(where: { $0.id == "latest-\(libId)" })
            }
        }
        await nextUpGate.release(.success([makeItem(id: "item-nextup", type: "Episode")]))
        _ = try await collector.waitForFirst { snap in
            snap.rows.contains(where: { $0.id == "nextup" })
        }
        await resumeGate.release(.success([makeItem(id: "item-resume")]))

        await controller.waitForCurrentRefresh()
        let finalSnapshot = controller.currentSnapshot()
        XCTAssertFalse(finalSnapshot.isLoading)
        XCTAssertEqual(finalSnapshot.rows.map(\.id), expectedIds)

        // Verify EVERY emitted snapshot maintained canonical server order.
        let canonicalRank = Dictionary(uniqueKeysWithValues: expectedIds.enumerated().map { ($1, $0) })
        let allSnapshots = await collector.allSnapshots()
        for snap in allSnapshots {
            let ranks = snap.rows.compactMap { canonicalRank[$0.id] }
            XCTAssertEqual(ranks.count, snap.rows.count, "Unexpected row id in \(snap.rows.map(\.id))")
            XCTAssertEqual(ranks, ranks.sorted(), "Out-of-order snapshot: \(snap.rows.map(\.id))")
        }
    }

    // MARK: - A4: Session switch or logout leaks no stale rows or cache writes

    func testA4_AccountSwitchWhileInFlightLeaksNoStaleRowsOrCache() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionA = makeSession(serverId: "srv-a", userId: "user-a", serverURL: "https://example.invalid")
        let sessionB = makeSession(serverId: "srv-b", userId: "user-b", serverURL: "https://example.invalid")

        let libA = makeLibrary(id: "lib-a", name: "Library A")
        let libB = makeLibrary(id: "lib-b", name: "Library B")

        cache.saveLibraries([libB], session: sessionB)
        cache.saveHome(
            [VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-b-resume")])],
            session: sessionB
        )

        let viewsGateA = AsyncGate<[VeleItem]>()
        let resumeGateA = AsyncGate<[VeleItem]>()
        let nextUpGateA = AsyncGate<[VeleItem]>()
        let latestGateA = AsyncGate<[VeleItem]>()

        let viewsGateB = AsyncGate<[VeleItem]>()
        let resumeGateB = AsyncGate<[VeleItem]>()
        let nextUpGateB = AsyncGate<[VeleItem]>()
        let latestGateB = AsyncGate<[VeleItem]>()

        defer {
            Task {
                await viewsGateA.releaseIfNeeded(.success([]))
                await resumeGateA.releaseIfNeeded(.success([]))
                await nextUpGateA.releaseIfNeeded(.success([]))
                await latestGateA.releaseIfNeeded(.success([]))
                await viewsGateB.releaseIfNeeded(.success([]))
                await resumeGateB.releaseIfNeeded(.success([]))
                await nextUpGateB.releaseIfNeeded(.success([]))
                await latestGateB.releaseIfNeeded(.success([]))
            }
        }

        let stubA = StubHomeDataSource(
            views: { try await viewsGateA.wait() },
            resume: { _ in try await resumeGateA.wait() },
            nextUp: { _ in try await nextUpGateA.wait() },
            latest: { _, _ in try await latestGateA.wait() }
        )
        let stubB = StubHomeDataSource(
            views: { try await viewsGateB.wait() },
            resume: { _ in try await resumeGateB.wait() },
            nextUp: { _ in try await nextUpGateB.wait() },
            latest: { _, _ in try await latestGateB.wait() }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        // Start session A and wait until its requests are in flight.
        controller.activate(session: sessionA, source: stubA)
        try await viewsGateA.waitUntilWaiting()
        try await resumeGateA.waitUntilWaiting()
        try await nextUpGateA.waitUntilWaiting()

        // Switch to session B while session A requests are still in flight.
        let switchSnapshot = controller.activate(session: sessionB, source: stubB)
        let genB = switchSnapshot.generation
        XCTAssertEqual(switchSnapshot.session, sessionB)
        XCTAssertTrue(switchSnapshot.fromCache)
        XCTAssertEqual(switchSnapshot.rows.flatMap { $0.items.map(\.id) }, ["cached-b-resume"])

        // Release ALL session A stubs with stale session A data.
        await viewsGateA.release(.success([libA]))
        await resumeGateA.release(.success([makeItem(id: "stale-a-resume")]))
        await nextUpGateA.release(.success([makeItem(id: "stale-a-nextup")]))
        await latestGateA.release(.success([makeItem(id: "stale-a-latest")]))

        // Release session B stubs with session B data.
        try await viewsGateB.waitUntilWaiting()
        await viewsGateB.release(.success([libB]))
        await resumeGateB.release(.success([makeItem(id: "fresh-b-resume")]))
        await nextUpGateB.release(.success([makeItem(id: "fresh-b-nextup")]))
        try await latestGateB.waitUntilWaiting()
        await latestGateB.release(.success([makeItem(id: "fresh-b-latest")]))

        await controller.waitForCurrentRefresh()

        // Check every snapshot since switching to session B contains zero stale A rows.
        let postSwitchSnapshots = await collector.allSnapshots().filter { $0.generation >= genB }
        XCTAssertFalse(postSwitchSnapshots.isEmpty)
        for snap in postSwitchSnapshots {
            XCTAssertEqual(snap.session, sessionB)
            let itemIds = snap.rows.flatMap { $0.items.map(\.id) }
            XCTAssertFalse(itemIds.contains(where: { $0.hasPrefix("stale-a-") }), "Leaked stale item: \(itemIds)")
            XCTAssertFalse(snap.rows.contains(where: { $0.id == "latest-lib-a" }))
        }

        let finalSnapshot = controller.currentSnapshot()
        XCTAssertEqual(finalSnapshot.rows.map(\.id), ["resume", "nextup", "latest-lib-b"])
        XCTAssertEqual(finalSnapshot.rows.flatMap { $0.items.map(\.id) }, ["fresh-b-resume", "fresh-b-nextup", "fresh-b-latest"])

        // Check session B cache has only session B data, and session A cache was not written after switch.
        let cachedB = cache.loadHome(session: sessionB)
        XCTAssertEqual(cachedB?.map(\.id), ["resume", "nextup", "latest-lib-b"])
        XCTAssertEqual(cachedB?.flatMap { $0.items.map(\.id) }, ["fresh-b-resume", "fresh-b-nextup", "fresh-b-latest"])
        XCTAssertEqual(cache.loadLibraries(session: sessionB)?.map(\.id), ["lib-b"])
        XCTAssertNil(cache.loadHome(session: sessionA))
        XCTAssertNil(cache.loadLibraries(session: sessionA))
    }

    func testA4_LogoutWhileInFlightLeaksNoStaleRowsOrCache() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionA = makeSession(serverId: "srv-a", userId: "user-a")
        let libA = makeLibrary(id: "lib-a", name: "Library A")
        cache.saveLibraries([libA], session: sessionA)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-a")])], session: sessionA)

        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latestGate = AsyncGate<[VeleItem]>()
        defer {
            Task {
                await viewsGate.releaseIfNeeded(.success([]))
                await resumeGate.releaseIfNeeded(.success([]))
                await nextUpGate.releaseIfNeeded(.success([]))
                await latestGate.releaseIfNeeded(.success([]))
            }
        }

        let finishedStubs = CountdownLatch(target: 4)
        let stub = StubHomeDataSource(
            views: {
                defer { Task { await finishedStubs.countDown() } }
                return try await viewsGate.wait()
            },
            resume: { _ in
                defer { Task { await finishedStubs.countDown() } }
                return try await resumeGate.wait()
            },
            nextUp: { _ in
                defer { Task { await finishedStubs.countDown() } }
                return try await nextUpGate.wait()
            },
            latest: { _, _ in
                defer { Task { await finishedStubs.countDown() } }
                return try await latestGate.wait()
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        controller.activate(session: sessionA, source: stub)
        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latestGate.waitUntilWaiting()

        // Log out while all requests are in flight.
        let loggedOut = controller.logout(clearCache: true)
        XCTAssertNil(loggedOut.session)
        XCTAssertTrue(loggedOut.rows.isEmpty)
        XCTAssertFalse(loggedOut.isLoading)

        // Complete the old session's in-flight requests.
        await viewsGate.release(.success([libA]))
        await resumeGate.release(.success([makeItem(id: "late-a-resume")]))
        await nextUpGate.release(.success([makeItem(id: "late-a-nextup")]))
        await latestGate.release(.success([makeItem(id: "late-a-latest")]))

        // Deterministically wait for all 4 old stub calls to return after release.
        try await finishedStubs.wait()
        await Task.yield()

        let postLogout = await collector.allSnapshots().filter { $0.generation >= loggedOut.generation }
        XCTAssertFalse(postLogout.isEmpty)
        for snap in postLogout {
            XCTAssertNil(snap.session)
            XCTAssertTrue(snap.rows.isEmpty)
            XCTAssertTrue(snap.libraries.isEmpty)
        }
        XCTAssertNil(cache.loadHome(session: sessionA))
        XCTAssertNil(cache.loadLibraries(session: sessionA))
    }

    // MARK: - A5: Changed library list reconciles added, removed, and reordered rows

    func testA5_ChangedLibraryListReconcilesAddedRemovedAndReorderedRows() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let libA = makeLibrary(id: "lib-a", name: "Library A", collectionType: "movies")
        let libB = makeLibrary(id: "lib-b", name: "Library B", collectionType: "tvshows")
        let libC = makeLibrary(id: "lib-c", name: "Library C", collectionType: "movies")

        // Cached state has [lib-a, lib-b, lib-c].
        cache.saveLibraries([libA, libB, libC], session: session)
        cache.saveHome([
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r")]),
            VeleHomeRow(id: "nextup", title: "接下来", items: [makeItem(id: "cached-n")]),
            VeleHomeRow(id: "latest-lib-a", title: "最新 · Library A", items: [makeItem(id: "cached-a")]),
            VeleHomeRow(id: "latest-lib-b", title: "最新 · Library B", items: [makeItem(id: "cached-b")]),
            VeleHomeRow(id: "latest-lib-c", title: "最新 · Library C", items: [makeItem(id: "cached-c")]),
        ], session: session)

        // Fresh Views removes lib-b, reorders lib-c before lib-a (renamed), and adds lib-d.
        let libARenamed = makeLibrary(id: "lib-a", name: "Library A Renamed", collectionType: "movies")
        let libD = makeLibrary(id: "lib-d", name: "Library D", collectionType: "tvshows")
        let freshLibraries = [libC, libARenamed, libD]

        let viewsGate = AsyncGate<[VeleItem]>()
        let latestAGate = AsyncGate<[VeleItem]>()
        let latestBGate = AsyncGate<[VeleItem]>()
        let latestCGate = AsyncGate<[VeleItem]>()
        let latestDGate = AsyncGate<[VeleItem]>()
        let fetchCounts = FetchCounter()

        defer {
            Task {
                await viewsGate.releaseIfNeeded(.success(freshLibraries))
                await latestAGate.releaseIfNeeded(.success([]))
                await latestBGate.releaseIfNeeded(.success([]))
                await latestCGate.releaseIfNeeded(.success([]))
                await latestDGate.releaseIfNeeded(.success([]))
            }
        }

        let stub = StubHomeDataSource(
            views: { try await viewsGate.wait() },
            resume: { _ in [self.makeItem(id: "fresh-r")] },
            nextUp: { _ in [self.makeItem(id: "fresh-n")] },
            latest: { parentId, _ in
                await fetchCounts.increment(parentId)
                switch parentId {
                case "lib-a": return try await latestAGate.wait()
                case "lib-b": return try await latestBGate.wait()
                case "lib-c": return try await latestCGate.wait()
                case "lib-d": return try await latestDGate.wait()
                default: return []
                }
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        let initial = controller.activate(session: session, source: stub)
        XCTAssertEqual(
            initial.rows.map(\.id),
            ["resume", "nextup", "latest-lib-a", "latest-lib-b", "latest-lib-c"]
        )

        // Cached libraries start fetching before Views completes.
        try await viewsGate.waitUntilWaiting()
        try await latestAGate.waitUntilWaiting()
        try await latestBGate.waitUntilWaiting()
        try await latestCGate.waitUntilWaiting()

        // Complete lib-a before Views returns.
        await latestAGate.release(.success([makeItem(id: "fresh-a")]))
        _ = try await collector.waitForFirst { snap in
            snap.rows.first(where: { $0.id == "latest-lib-a" })?.items.map(\.id) == ["fresh-a"]
        }

        // Now Views returns the changed library list: [lib-c, lib-a (renamed), lib-d].
        await viewsGate.release(.success(freshLibraries))

        // Reconciliation must immediately drop lib-b, reorder lib-c before lib-a, and update lib-a's title.
        let reconciled = try await collector.waitForFirst { snap in
            snap.rows.map(\.id) == ["resume", "nextup", "latest-lib-c", "latest-lib-a"]
        }
        let rowA = reconciled.rows.first(where: { $0.id == "latest-lib-a" })
        XCTAssertEqual(rowA?.title, "最新 · Library A Renamed")
        XCTAssertEqual(rowA?.items.map(\.id), ["fresh-a"])

        // Added library lib-d must now be fetched.
        try await latestDGate.waitUntilWaiting()

        // Even if removed lib-b resolves late, it must not reappear.
        await latestBGate.release(.success([makeItem(id: "late-removed-b")]))
        await latestCGate.release(.success([makeItem(id: "fresh-c")]))
        await latestDGate.release(.success([makeItem(id: "fresh-d")]))

        await controller.waitForCurrentRefresh()

        let finalSnapshot = controller.currentSnapshot()
        XCTAssertFalse(finalSnapshot.isLoading)
        XCTAssertEqual(
            finalSnapshot.rows.map(\.id),
            ["resume", "nextup", "latest-lib-c", "latest-lib-a", "latest-lib-d"]
        )
        XCTAssertEqual(
            finalSnapshot.rows.flatMap { $0.items.map(\.id) },
            ["fresh-r", "fresh-n", "fresh-c", "fresh-a", "fresh-d"]
        )

        // Existing library lib-a was fetched once (not duplicated on reconcile).
        let countA = await fetchCounts.count(for: "lib-a")
        XCTAssertEqual(countA, 1)

        // Cache matches the reconciled server order and rows.
        XCTAssertEqual(cache.loadLibraries(session: session)?.map(\.id), ["lib-c", "lib-a", "lib-d"])
        XCTAssertEqual(
            cache.loadHome(session: session)?.map(\.id),
            ["resume", "nextup", "latest-lib-c", "latest-lib-a", "latest-lib-d"]
        )
    }
}

// MARK: - Deterministic Async Test Helpers

private actor AsyncGate<Value: Sendable> {
    private var result: Result<Value, Error>?
    private var waiters: [CheckedContinuation<Value, Error>] = []
    private var waitingObservers: [CheckedContinuation<Void, Never>] = []
    private var hasWaiter = false

    func wait() async throws -> Value {
        if let result {
            return try result.get()
        }
        hasWaiter = true
        let observers = waitingObservers
        waitingObservers.removeAll()
        for obs in observers { obs.resume() }
        return try await withCheckedThrowingContinuation { cont in
            if let result {
                cont.resume(with: result)
            } else {
                waiters.append(cont)
            }
        }
    }

    func isWaiting() -> Bool {
        !waiters.isEmpty
    }

    func waitUntilWaiting(timeoutNanoseconds: UInt64 = 5_000_000_000) async throws {
        if hasWaiter { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitWaiter()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw NSError(domain: "HomeLoaderTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for stub request to start"
                ])
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func awaitWaiter() async {
        if hasWaiter { return }
        await withCheckedContinuation { cont in
            if hasWaiter {
                cont.resume()
            } else {
                waitingObservers.append(cont)
            }
        }
    }

    func release(_ value: Result<Value, Error>) {
        guard result == nil else { return }
        result = value
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(with: value)
        }
    }

    func releaseIfNeeded(_ value: Result<Value, Error>) {
        release(value)
    }
}

private struct StubHomeDataSource: VeleHomeDataSource {
    let viewsHandler: @Sendable () async throws -> [VeleItem]
    let resumeHandler: @Sendable (Int) async throws -> [VeleItem]
    let nextUpHandler: @Sendable (Int) async throws -> [VeleItem]
    let latestHandler: @Sendable (String, Int) async throws -> [VeleItem]

    init(
        views: @escaping @Sendable () async throws -> [VeleItem],
        resume: @escaping @Sendable (Int) async throws -> [VeleItem],
        nextUp: @escaping @Sendable (Int) async throws -> [VeleItem],
        latest: @escaping @Sendable (String, Int) async throws -> [VeleItem]
    ) {
        self.viewsHandler = views
        self.resumeHandler = resume
        self.nextUpHandler = nextUp
        self.latestHandler = latest
    }

    func views() async throws -> [VeleItem] { try await viewsHandler() }
    func resume(limit: Int) async throws -> [VeleItem] { try await resumeHandler(limit) }
    func nextUp(limit: Int) async throws -> [VeleItem] { try await nextUpHandler(limit) }
    func latest(parentId: String, limit: Int) async throws -> [VeleItem] { try await latestHandler(parentId, limit) }
}

private actor FetchCounter {
    private var counts: [String: Int] = [:]
    func increment(_ key: String) { counts[key, default: 0] += 1 }
    func count(for key: String) -> Int { counts[key, default: 0] }
}

private actor CountdownLatch {
    private var remaining: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) {
        self.remaining = target
    }

    func countDown() {
        guard remaining > 0 else { return }
        remaining -= 1
        if remaining == 0 {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    func wait(timeoutNanoseconds: UInt64 = 5_000_000_000) async throws {
        if remaining == 0 { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await self.awaitZero() }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw NSError(domain: "HomeLoaderTests", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for CountdownLatch"
                ])
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func awaitZero() async {
        if remaining == 0 { return }
        await withCheckedContinuation { cont in
            if remaining == 0 {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }
}

private actor SnapshotBuffer {
    private var snapshots: [VeleHomeSnapshot] = []
    private var waiters: [(UUID, @Sendable (VeleHomeSnapshot) -> Bool, CheckedContinuation<VeleHomeSnapshot, Error>)] = []

    func append(_ snap: VeleHomeSnapshot) {
        snapshots.append(snap)
        var remaining: [(UUID, @Sendable (VeleHomeSnapshot) -> Bool, CheckedContinuation<VeleHomeSnapshot, Error>)] = []
        for entry in waiters {
            if entry.1(snap) {
                entry.2.resume(returning: snap)
            } else {
                remaining.append(entry)
            }
        }
        waiters = remaining
    }

    func all() -> [VeleHomeSnapshot] { snapshots }

    func waitForFirst(
        matching predicate: @escaping @Sendable (VeleHomeSnapshot) -> Bool,
        timeoutNanoseconds: UInt64 = 5_000_000_000
    ) async throws -> VeleHomeSnapshot {
        if let existing = snapshots.first(where: predicate) {
            return existing
        }
        let waiterId = UUID()
        return try await withThrowingTaskGroup(of: VeleHomeSnapshot.self) { group in
            group.addTask {
                try await self.registerWaiter(id: waiterId, predicate: predicate)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                await self.failWaiter(id: waiterId)
                throw NSError(domain: "HomeLoaderTests", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for matching VeleHomeSnapshot"
                ])
            }
            guard let first = try await group.next() else {
                throw NSError(domain: "HomeLoaderTests", code: 3)
            }
            group.cancelAll()
            return first
        }
    }

    private func registerWaiter(
        id: UUID,
        predicate: @escaping @Sendable (VeleHomeSnapshot) -> Bool
    ) async throws -> VeleHomeSnapshot {
        if let existing = snapshots.first(where: predicate) {
            return existing
        }
        return try await withCheckedThrowingContinuation { cont in
            if let existing = snapshots.first(where: predicate) {
                cont.resume(returning: existing)
            } else {
                waiters.append((id, predicate, cont))
            }
        }
    }

    private func failWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.0 == id }) {
            let entry = waiters.remove(at: idx)
            entry.2.resume(throwing: CancellationError())
        }
    }
}

private final class SnapshotCollector: @unchecked Sendable {
    private let buffer = SnapshotBuffer()
    private let task: Task<Void, Never>

    init(stream: AsyncStream<VeleHomeSnapshot>) {
        let buffer = self.buffer
        self.task = Task {
            for await snap in stream {
                await buffer.append(snap)
            }
        }
    }

    func waitForFirst(
        matching predicate: @escaping @Sendable (VeleHomeSnapshot) -> Bool
    ) async throws -> VeleHomeSnapshot {
        try await buffer.waitForFirst(matching: predicate)
    }

    func allSnapshots() async -> [VeleHomeSnapshot] {
        await buffer.all()
    }

    func stop() {
        task.cancel()
    }
}
