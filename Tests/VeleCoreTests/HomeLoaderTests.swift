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

    /// Collect every snapshot the controller has emitted so far by flushing the collector stream.
    /// Uses a sentinel `logout(clearCache: false)` and waits for that generation to arrive.
    private func allSnapshotsDeliveredSoFar(
        controller: VeleHomeController,
        collector: SnapshotCollector
    ) async throws -> [VeleHomeSnapshot] {
        let endMark = controller.logout(clearCache: false)
        let endGeneration = endMark.generation
        _ = try await collector.waitForDeliveryCount(generation: endGeneration, targetCount: 1)
        return await collector.allSnapshots().filter { $0.generation != endGeneration }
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
        let allSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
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

        let finalSnapshot = controller.currentSnapshot()
        XCTAssertEqual(finalSnapshot.rows.map(\.id), ["resume", "nextup", "latest-lib-b"])
        XCTAssertEqual(finalSnapshot.rows.flatMap { $0.items.map(\.id) }, ["fresh-b-resume", "fresh-b-nextup", "fresh-b-latest"])

        // Check every snapshot since switching to session B contains zero stale A rows.
        let postSwitchSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
            .filter { $0.generation >= genB }
        XCTAssertFalse(postSwitchSnapshots.isEmpty)
        for snap in postSwitchSnapshots {
            XCTAssertEqual(snap.session, sessionB)
            let itemIds = snap.rows.flatMap { $0.items.map(\.id) }
            XCTAssertFalse(itemIds.contains(where: { $0.hasPrefix("stale-a-") }), "Leaked stale item: \(itemIds)")
            XCTAssertFalse(snap.rows.contains(where: { $0.id == "latest-lib-a" }))
        }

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

        let postLogout = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
            .filter { $0.generation >= loggedOut.generation }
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

    // MARK: - Default maxConcurrency (6): 9-library server order and slow Resume nonblocking

    func testDefaultConcurrency6_NineLibrariesServerOrderAndSlowResumeDoesNotBlockOtherRows() async throws {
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
        let allViews = Array(eligibleLibs.prefix(3)) + [musicLib] + Array(eligibleLibs.dropFirst(3))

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

        let concurrency = ConcurrencyTracker()
        let stub = StubHomeDataSource(
            views: { allViews },
            resume: { _ in
                await concurrency.enter()
                do {
                    let items = try await resumeGate.wait()
                    await concurrency.leave()
                    return items
                } catch {
                    await concurrency.leave()
                    throw error
                }
            },
            nextUp: { _ in
                await concurrency.enter()
                do {
                    let items = try await nextUpGate.wait()
                    await concurrency.leave()
                    return items
                } catch {
                    await concurrency.leave()
                    throw error
                }
            },
            latest: { parentId, _ in
                await concurrency.enter()
                do {
                    let items: [VeleItem]
                    if let gate = capturedLatestGates[parentId] {
                        items = try await gate.wait()
                    } else {
                        items = []
                    }
                    await concurrency.leave()
                    return items
                } catch {
                    await concurrency.leave()
                    throw error
                }
            }
        )

        // Production default maxConcurrency = 6 (do not pass 12).
        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        controller.activate(session: session, source: stub)

        // Initial 6 slots are occupied by resume, nextup, and lib-1..lib-4.
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        for idx in 1...4 {
            try await capturedLatestGates["lib-\(idx)"]!.waitUntilWaiting()
        }

        // Keep Resume stalled while releasing libraries out of order so slots 2..6
        // drain lib-1..lib-9 and nextup under concurrency 6.
        let wave1Pairs: [(release: Int, starts: Int)] = [
            (4, 5),
            (2, 6),
            (5, 7),
            (1, 8),
            (6, 9),
        ]
        for pair in wave1Pairs {
            let releaseId = "lib-\(pair.release)"
            let startId = "lib-\(pair.starts)"
            await capturedLatestGates[releaseId]!.release(.success([makeItem(id: "item-\(releaseId)")]))
            _ = try await collector.waitForFirst { snap in
                snap.rows.contains(where: { $0.id == "latest-\(releaseId)" })
            }
            try await capturedLatestGates[startId]!.waitUntilWaiting()
        }

        // Release the remaining 5 active non-Resume rows in scrambled order while Resume stays stalled.
        for idx in [9, 3, 8] {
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
        await capturedLatestGates["lib-7"]!.release(.success([makeItem(id: "item-lib-7")]))

        let expectedWithoutResume = ["nextup"] + (1...9).map { "latest-lib-\($0)" }
        let beforeResume = try await collector.waitForFirst { snap in
            snap.rows.map(\.id) == expectedWithoutResume
        }
        XCTAssertTrue(beforeResume.isLoading)
        let resumeStillWaiting = await resumeGate.isWaiting()
        XCTAssertTrue(resumeStillWaiting, "Slow Resume must not block NextUp and all 9 Latest rows under concurrency 6")

        // Now release Resume last; it must land first in canonical server order.
        await resumeGate.release(.success([makeItem(id: "item-resume")]))
        await controller.waitForCurrentRefresh()

        let expectedAll = ["resume"] + expectedWithoutResume
        let finalSnapshot = controller.currentSnapshot()
        XCTAssertFalse(finalSnapshot.isLoading)
        XCTAssertEqual(finalSnapshot.rows.map(\.id), expectedAll)

        // Every emitted snapshot must preserve canonical server order.
        let canonicalRank = Dictionary(uniqueKeysWithValues: expectedAll.enumerated().map { ($1, $0) })
        let allSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
        for snap in allSnapshots {
            let ranks = snap.rows.compactMap { canonicalRank[$0.id] }
            XCTAssertEqual(ranks.count, snap.rows.count, "Unexpected row id in \(snap.rows.map(\.id))")
            XCTAssertEqual(ranks, ranks.sorted(), "Out-of-order snapshot under concurrency 6: \(snap.rows.map(\.id))")
        }

        let peak = await concurrency.peak()
        XCTAssertEqual(peak, 6, "Expected production default maxConcurrency of 6 to be enforced and reached")
    }

    // MARK: - F1: Legacy cache cleanup on explicit logout without affecting other accounts or unrelated files

    func testF1_ExplicitLogoutRemovesLegacyAndHashedCachesAndLateResponseNeverRecreatesThem() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        let sessionA = makeSession(serverId: "srv-a", userId: "user-a", serverURL: "https://a.example.invalid")
        let sessionB = makeSession(serverId: "srv-b", userId: "user-b", serverURL: "https://b.example.invalid")

        let libA = makeLibrary(id: "lib-a", name: "Library A")
        let libB = makeLibrary(id: "lib-b", name: "Library B")

        let legacyRowsA = [VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "legacy-a")])]
        let legacyRowsB = [VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "legacy-b")])]
        let legacyFileA = root.appendingPathComponent("home_srv-a_user-a.json")
        let legacyFileB = root.appendingPathComponent("home_srv-b_user-b.json")
        let unrelatedFile = root.appendingPathComponent("unrelated.json")
        try JSONEncoder().encode(legacyRowsA).write(to: legacyFileA)
        try JSONEncoder().encode(legacyRowsB).write(to: legacyFileB)
        try Data("{}".utf8).write(to: unrelatedFile)

        // Seed hashed home + libraries caches for both A and B.
        cache.saveLibraries([libA], session: sessionA)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "hashed-a")])], session: sessionA)
        cache.saveLibraries([libB], session: sessionB)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "hashed-b")])], session: sessionB)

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
        let stubA = StubHomeDataSource(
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
        controller.activate(session: sessionA, source: stubA)
        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latestGate.waitUntilWaiting()

        // Explicit logout of account A must remove A's legacy home cache and hashed home + libraries caches.
        _ = controller.logout(clearCache: true)

        XCTAssertFalse(fm.fileExists(atPath: legacyFileA.path), "A's legacy home cache must be removed on explicit logout")
        XCTAssertNil(cache.loadHome(session: sessionA), "A's hashed home cache must be removed on explicit logout")
        XCTAssertNil(cache.loadLibraries(session: sessionA), "A's hashed libraries cache must be removed on explicit logout")

        // B's legacy + hashed caches and unrelated files must remain intact.
        XCTAssertTrue(fm.fileExists(atPath: legacyFileB.path), "B's legacy home cache must stay intact")
        XCTAssertEqual(cache.loadHome(session: sessionB)?.flatMap { $0.items.map(\.id) }, ["hashed-b"])
        XCTAssertEqual(cache.loadLibraries(session: sessionB)?.map(\.id), ["lib-b"])
        XCTAssertTrue(fm.fileExists(atPath: unrelatedFile.path), "Unrelated file must stay intact")

        // Late responses after logout must never recreate A's hashed or legacy caches.
        await viewsGate.release(.success([libA]))
        await resumeGate.release(.success([makeItem(id: "late-a-r")]))
        await nextUpGate.release(.success([makeItem(id: "late-a-n")]))
        await latestGate.release(.success([makeItem(id: "late-a-l")]))
        try await finishedStubs.wait()
        await Task.yield()

        XCTAssertFalse(fm.fileExists(atPath: legacyFileA.path), "Late response must not recreate A's legacy cache")
        XCTAssertNil(cache.loadHome(session: sessionA), "Late response must not recreate A's hashed home cache")
        XCTAssertNil(cache.loadLibraries(session: sessionA), "Late response must not recreate A's hashed libraries cache")
        XCTAssertTrue(fm.fileExists(atPath: legacyFileB.path))
        XCTAssertEqual(cache.loadHome(session: sessionB)?.flatMap { $0.items.map(\.id) }, ["hashed-b"])
        XCTAssertEqual(cache.loadLibraries(session: sessionB)?.map(\.id), ["lib-b"])
    }

    func testF1_AmbiguousOrMalformedKeysNeverDeleteUnrelatedFilesAndLegacyNeverLoadsIntoAnotherAccount() throws {
        let fm = FileManager.default
        let parentDir = fm.temporaryDirectory
            .appendingPathComponent("vele-f1-parent-\(UUID().uuidString)", isDirectory: true)
        let cacheRoot = parentDir.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parentDir) }

        let cache = VeleCache(root: cacheRoot)

        // Outside file that traversal or symlink must never delete.
        let outsideFile = parentDir.appendingPathComponent("outside.json")
        try Data("outside".utf8).write(to: outsideFile)

        // Ambiguous / malformed target files inside cacheRoot that must never be deleted.
        let ambiguousUnderscore = cacheRoot.appendingPathComponent("home_a_b_c.json")
        let emptyServerFile = cacheRoot.appendingPathComponent("home__user-a.json")
        let emptyUserFile = cacheRoot.appendingPathComponent("home_srv-a_.json")
        let dotFile = cacheRoot.appendingPathComponent("home_._user-a.json")
        let dotDotFile = cacheRoot.appendingPathComponent("home_.._user-a.json")
        let symlinkLegacy = cacheRoot.appendingPathComponent("home_srv-sym_user-sym.json")
        let dirLegacy = cacheRoot.appendingPathComponent("home_srv-dir_user-dir.json")

        for url in [ambiguousUnderscore, emptyServerFile, emptyUserFile, dotFile, dotDotFile] {
            try Data("[]".utf8).write(to: url)
        }
        try fm.createSymbolicLink(at: symlinkLegacy, withDestinationURL: outsideFile)
        try fm.createDirectory(at: dirLegacy, withIntermediateDirectories: true)

        // Account B's intact caches.
        let sessionB = makeSession(serverId: "srv-b", userId: "user-b", serverURL: "https://b.example.invalid")
        let legacyFileB = cacheRoot.appendingPathComponent("home_srv-b_user-b.json")
        try Data("[]".utf8).write(to: legacyFileB)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "b-item")])], session: sessionB)
        cache.saveLibraries([makeLibrary(id: "lib-b", name: "Library B")], session: sessionB)

        let badSessions: [VeleSession] = [
            makeSession(serverId: "a_b", userId: "c"),
            makeSession(serverId: "a", userId: "b_c"),
            makeSession(serverId: "", userId: "user-a"),
            makeSession(serverId: "srv-a", userId: ""),
            makeSession(serverId: "../outside", userId: "user-a"),
            makeSession(serverId: "srv-a", userId: "../outside"),
            makeSession(serverId: "srv/a", userId: "user-a"),
            makeSession(serverId: "srv-a", userId: "user\\a"),
            makeSession(serverId: ".", userId: "user-a"),
            makeSession(serverId: "..", userId: "user-a"),
            makeSession(serverId: "srv-sym", userId: "user-sym"),
            makeSession(serverId: "srv-dir", userId: "user-dir"),
        ]

        for bad in badSessions {
            cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "bad-item")])], session: bad)
            cache.saveLibraries([makeLibrary(id: "lib-bad", name: "Bad")], session: bad)

            cache.clear(session: bad)

            // The session's own hashed caches are safely removed.
            XCTAssertNil(cache.loadHome(session: bad))
            XCTAssertNil(cache.loadLibraries(session: bad))
        }

        // None of the ambiguous, malformed, outside, symlink, directory, or B files were deleted.
        XCTAssertTrue(fm.fileExists(atPath: outsideFile.path))
        XCTAssertTrue(fm.fileExists(atPath: ambiguousUnderscore.path))
        XCTAssertTrue(fm.fileExists(atPath: emptyServerFile.path))
        XCTAssertTrue(fm.fileExists(atPath: emptyUserFile.path))
        XCTAssertTrue(fm.fileExists(atPath: dotFile.path))
        XCTAssertTrue(fm.fileExists(atPath: dotDotFile.path))
        XCTAssertNotNil(try? fm.attributesOfItem(atPath: symlinkLegacy.path))
        XCTAssertTrue(fm.fileExists(atPath: dirLegacy.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyFileB.path))
        XCTAssertEqual(cache.loadHome(session: sessionB)?.flatMap { $0.items.map(\.id) }, ["b-item"])
        XCTAssertEqual(cache.loadLibraries(session: sessionB)?.map(\.id), ["lib-b"])

        // Legacy file for account A must never be read into another account (or any session via loadHome).
        let legacyOnlyA = cacheRoot.appendingPathComponent("home_srv-legacy_user-legacy.json")
        try JSONEncoder().encode([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "legacy-secret")])])
            .write(to: legacyOnlyA)
        let sessionOtherURL = makeSession(
            serverId: "srv-legacy",
            userId: "user-legacy",
            serverURL: "https://other.example.invalid"
        )
        XCTAssertNil(cache.loadHome(session: sessionOtherURL), "Legacy cache must never be read into another account")
        XCTAssertEqual(cache.loadHome(session: sessionB)?.flatMap { $0.items.map(\.id) }, ["b-item"])
    }

    // MARK: - R1: Exact on-disk filename match for legacy logout deletion

    func testR1_CaseVariantSessionNeverDeletesOtherAccountLegacyCache() throws {
        let fm = FileManager.default
        let cacheRoot = fm.temporaryDirectory
            .appendingPathComponent("vele-r1-live-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cacheRoot) }

        let cache = VeleCache(root: cacheRoot)

        let sessionLower = makeSession(serverId: "ab", userId: "cd", serverURL: "https://a.example.invalid")
        let sessionUpper = makeSession(serverId: "AB", userId: "CD", serverURL: "https://b.example.invalid")
        let sessionMixed = makeSession(serverId: "Ab", userId: "Cd", serverURL: "https://c.example.invalid")

        let legacyLower = cacheRoot.appendingPathComponent("home_ab_cd.json", isDirectory: false)
        try Data("[]".utf8).write(to: legacyLower)

        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "lower-item")])], session: sessionLower)
        cache.saveLibraries([makeLibrary(id: "lib-lower", name: "Lower")], session: sessionLower)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "upper-item")])], session: sessionUpper)
        cache.saveLibraries([makeLibrary(id: "lib-upper", name: "Upper")], session: sessionUpper)

        // Clearing a case-variant session (AB/CD or Ab/Cd) must remove only its own hashed caches
        // and must NEVER delete another account's home_ab_cd.json on case-insensitive volumes.
        cache.clear(session: sessionUpper)
        XCTAssertNil(cache.loadHome(session: sessionUpper))
        XCTAssertNil(cache.loadLibraries(session: sessionUpper))
        XCTAssertTrue(fm.fileExists(atPath: legacyLower.path), "Clearing AB/CD must not delete home_ab_cd.json")
        XCTAssertEqual(try legacyLower.resourceValues(forKeys: [.nameKey]).name, "home_ab_cd.json")
        XCTAssertEqual(cache.loadHome(session: sessionLower)?.flatMap { $0.items.map(\.id) }, ["lower-item"])
        XCTAssertEqual(cache.loadLibraries(session: sessionLower)?.map(\.id), ["lib-lower"])

        cache.clear(session: sessionMixed)
        XCTAssertTrue(fm.fileExists(atPath: legacyLower.path), "Clearing Ab/Cd must not delete home_ab_cd.json")

        // Clearing the exact matching session (ab/cd) removes its own legacy file.
        cache.clear(session: sessionLower)
        XCTAssertFalse(fm.fileExists(atPath: legacyLower.path), "Clearing exact session ab/cd must remove home_ab_cd.json")
        XCTAssertNil(cache.loadHome(session: sessionLower))
        XCTAssertNil(cache.loadLibraries(session: sessionLower))

        // Mixed-case legacy file on disk: only the byte-identical mixed-case session may remove it.
        let legacyMixed = cacheRoot.appendingPathComponent("home_Ab_Cd.json", isDirectory: false)
        try Data("[]".utf8).write(to: legacyMixed)

        cache.clear(session: sessionLower)
        XCTAssertTrue(fm.fileExists(atPath: legacyMixed.path), "Clearing ab/cd must not delete home_Ab_Cd.json")

        cache.clear(session: sessionUpper)
        XCTAssertTrue(fm.fileExists(atPath: legacyMixed.path), "Clearing AB/CD must not delete home_Ab_Cd.json")

        cache.clear(session: sessionMixed)
        XCTAssertFalse(fm.fileExists(atPath: legacyMixed.path), "Clearing exact session Ab/Cd must remove home_Ab_Cd.json")
    }

    func testR1_CaseVariantCollisionSimulatedCaseInsensitiveLookupNeverDeletesOtherAccount() throws {
        let fm = FileManager.default
        let cacheRoot = fm.temporaryDirectory
            .appendingPathComponent("vele-r1-sim-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cacheRoot) }

        final class PathRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func record(_ name: String) { lock.withLock { items.append(name) } }
            func snapshot() -> [String] { lock.withLock { items } }
        }
        let recorder = PathRecorder()

        @Sendable func resolveCaseInsensitive(_ url: URL) -> (actualURL: URL, onDiskName: String)? {
            let parent = url.deletingLastPathComponent()
            let target = url.lastPathComponent
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent.path),
                  let matched = entries.first(where: { $0.lowercased() == target.lowercased() }) else {
                return nil
            }
            return (parent.appendingPathComponent(matched, isDirectory: false), matched)
        }

        let simulatedOps = VeleCache.LegacyFileOps(
            isRegularFile: { url in
                guard let resolved = resolveCaseInsensitive(url),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.actualURL.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular else {
                    return false
                }
                return true
            },
            onDiskName: { url in
                resolveCaseInsensitive(url)?.onDiskName
            },
            removeItem: { url in
                if let resolved = resolveCaseInsensitive(url) {
                    recorder.record(resolved.actualURL.lastPathComponent)
                    try? FileManager.default.removeItem(at: resolved.actualURL)
                }
            }
        )

        let cache = VeleCache(root: cacheRoot, legacyFileOps: simulatedOps)

        let sessionLower = makeSession(serverId: "ab", userId: "cd", serverURL: "https://a.example.invalid")
        let sessionUpper = makeSession(serverId: "AB", userId: "CD", serverURL: "https://b.example.invalid")
        let sessionMixed = makeSession(serverId: "Ab", userId: "Cd", serverURL: "https://c.example.invalid")

        let legacyLower = cacheRoot.appendingPathComponent("home_ab_cd.json", isDirectory: false)
        try Data("[]".utf8).write(to: legacyLower)

        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "lower-item")])], session: sessionLower)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "upper-item")])], session: sessionUpper)

        // Under simulated case-insensitive lookup, clearing AB/CD or Ab/Cd must NOT delete home_ab_cd.json.
        cache.clear(session: sessionUpper)
        XCTAssertNil(cache.loadHome(session: sessionUpper))
        XCTAssertTrue(fm.fileExists(atPath: legacyLower.path), "Simulated case-insensitive clear(AB/CD) must not delete home_ab_cd.json")
        XCTAssertEqual(cache.loadHome(session: sessionLower)?.flatMap { $0.items.map(\.id) }, ["lower-item"])
        XCTAssertEqual(recorder.snapshot(), [])

        cache.clear(session: sessionMixed)
        XCTAssertTrue(fm.fileExists(atPath: legacyLower.path), "Simulated case-insensitive clear(Ab/Cd) must not delete home_ab_cd.json")
        XCTAssertEqual(recorder.snapshot(), [])

        // Exact-case clear(ab/cd) deletes home_ab_cd.json through the same path.
        cache.clear(session: sessionLower)
        XCTAssertFalse(fm.fileExists(atPath: legacyLower.path), "Exact clear(ab/cd) must remove home_ab_cd.json")
        XCTAssertEqual(recorder.snapshot(), ["home_ab_cd.json"])

        // Mixed-case file on disk: only exact Ab/Cd deletes it.
        let legacyMixed = cacheRoot.appendingPathComponent("home_Ab_Cd.json", isDirectory: false)
        try Data("[]".utf8).write(to: legacyMixed)

        cache.clear(session: sessionLower)
        cache.clear(session: sessionUpper)
        XCTAssertTrue(fm.fileExists(atPath: legacyMixed.path), "Case-variant clears must not delete home_Ab_Cd.json")
        XCTAssertEqual(recorder.snapshot(), ["home_ab_cd.json"])

        cache.clear(session: sessionMixed)
        XCTAssertFalse(fm.fileExists(atPath: legacyMixed.path), "Exact clear(Ab/Cd) must remove home_Ab_Cd.json")
        XCTAssertEqual(recorder.snapshot(), ["home_ab_cd.json", "home_Ab_Cd.json"])
    }

    // MARK: - F2: Separate ownership of home errors and unrelated errors

    func testF2_UnrelatedErrorSurvivesInFlightSnapshotsAndRefreshFinish() async throws {
        try await runF2_UnrelatedErrorSurvivesInFlightSnapshotsAndRefreshFinish(
            holdConsumerUntilRefreshCompletes: false
        )
    }

    func testF2_UnrelatedErrorSurvivesInFlightSnapshotsAndRefreshFinish_ConsumerHeldUntilRefreshCompletes() async throws {
        try await runF2_UnrelatedErrorSurvivesInFlightSnapshotsAndRefreshFinish(
            holdConsumerUntilRefreshCompletes: true
        )
    }

    func testF2_MissingTerminalSnapshotFailsBoundedDeliveryWait() async throws {
        let session = makeSession()
        let (stream, continuation) = AsyncStream<VeleHomeSnapshot>.makeStream()
        let collector = SnapshotCollector(stream: stream)
        defer {
            continuation.finish()
            collector.stop()
        }

        let inFlight = VeleHomeSnapshot(
            generation: 1,
            session: session,
            rows: [VeleHomeRow(id: "nextup", title: "接下来", items: [makeItem(id: "n1", type: "Episode")])],
            libraries: [],
            isLoading: true,
            fromCache: false,
            errorMessage: nil
        )
        continuation.yield(inFlight)
        _ = try await collector.waitForDeliveryCount(
            generation: 1,
            targetCount: 1,
            timeoutNanoseconds: 1_000_000_000
        )

        do {
            _ = try await collector.waitForDeliveryCount(
                generation: 1,
                targetCount: 2,
                timeoutNanoseconds: 50_000_000
            )
            XCTFail("Expected bounded delivery wait to fail explicitly when terminal snapshot is missing")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "HomeLoaderTests")
            XCTAssertEqual(error.code, 5)
        }
    }

    private func runF2_UnrelatedErrorSurvivesInFlightSnapshotsAndRefreshFinish(
        holdConsumerUntilRefreshCompletes: Bool
    ) async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1")

        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latestGate = AsyncGate<[VeleItem]>()
        let consumerHold = AsyncGate<Void>()
        let armHold = AtomicFlag()
        defer {
            Task {
                await consumerHold.releaseIfNeeded(.success(()))
                await viewsGate.releaseIfNeeded(.success([lib1]))
                await resumeGate.releaseIfNeeded(.success([]))
                await nextUpGate.releaseIfNeeded(.success([]))
                await latestGate.releaseIfNeeded(.success([]))
            }
        }

        let stub = StubHomeDataSource(
            views: { try await viewsGate.wait() },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { _, _ in try await latestGate.wait() }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots()) {
            if holdConsumerUntilRefreshCompletes && armHold.isSet {
                _ = try? await consumerHold.wait()
            }
        }
        defer { collector.stop() }

        var state = VeleHomeState()
        let initial = controller.activate(session: session, source: stub)
        state.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        XCTAssertTrue(state.isLoading)

        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()

        // Unrelated playback error occurs while home refresh is in flight.
        state.setOtherError("无法构造播放地址")
        XCTAssertEqual(state.otherError, "无法构造播放地址")
        XCTAssertNil(state.homeError)
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        await nextUpGate.release(.success([makeItem(id: "n1", type: "Episode")]))
        let snap1 = try await collector.waitForFirst { $0.rows.contains(where: { $0.id == "nextup" }) }
        state.applySnapshot(snap1, isCurrentGeneration: controller.isCurrentGeneration(snap1.generation))
        XCTAssertEqual(state.otherError, "无法构造播放地址", "In-flight snapshot must not overwrite unrelated error")
        XCTAssertEqual(state.errorText, "无法构造播放地址")
        XCTAssertNil(state.homeError)

        await viewsGate.release(.success([lib1]))
        try await latestGate.waitUntilWaiting()
        await latestGate.release(.success([makeItem(id: "l1")]))
        let snap2 = try await collector.waitForFirst { $0.rows.contains(where: { $0.id == "latest-lib-1" }) }
        state.applySnapshot(snap2, isCurrentGeneration: controller.isCurrentGeneration(snap2.generation))
        XCTAssertEqual(state.otherError, "无法构造播放地址")
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        let refreshGeneration = initial.generation
        let snapshotsBeforeFinalRow = await collector.allSnapshots()
            .filter { $0.generation == refreshGeneration }
            .count
        if holdConsumerUntilRefreshCompletes {
            armHold.set()
        }
        await resumeGate.release(.success([makeItem(id: "r1")]))
        await controller.waitForCurrentRefresh()

        if holdConsumerUntilRefreshCompletes {
            let preWaitCount = await collector.allSnapshots()
                .filter { $0.generation == refreshGeneration }
                .count
            XCTAssertEqual(
                preWaitCount,
                snapshotsBeforeFinalRow,
                "Consumer must remain held until after producer completes refresh"
            )
        }

        // Synchronize on delivery of the post-resume (terminal) snapshot for this refresh
        // without inspecting row, order, loading, or error fields in the wait predicate.
        let releaseHoldOnWait: (@Sendable () -> Void)?
        if holdConsumerUntilRefreshCompletes {
            releaseHoldOnWait = {
                Task {
                    await consumerHold.release(.success(()))
                }
            }
        } else {
            releaseHoldOnWait = nil
        }
        _ = try await collector.waitForDeliveryCount(
            generation: refreshGeneration,
            targetCount: snapshotsBeforeFinalRow + 1,
            onWaitStarted: releaseHoldOnWait
        )

        for snap in await collector.allSnapshots() {
            state.applySnapshot(snap, isCurrentGeneration: controller.isCurrentGeneration(snap.generation))
            XCTAssertEqual(state.otherError, "无法构造播放地址", "Every snapshot must preserve unrelated error")
            XCTAssertEqual(state.errorText, "无法构造播放地址")
            XCTAssertNil(state.homeError)
        }

        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])
    }

    func testF2_UnrelatedErrorSurvivesManualRefreshStartSnapshotsAndFinish() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1")

        let initialStub = StubHomeDataSource(
            views: { [lib1] },
            resume: { _ in [self.makeItem(id: "r1")] },
            nextUp: { _ in [self.makeItem(id: "n1", type: "Episode")] },
            latest: { _, _ in [self.makeItem(id: "l1")] }
        )

        let controller = VeleHomeController(cache: cache)
        var state = VeleHomeState()
        let initial = controller.activate(session: session, source: initialStub)
        state.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        await controller.waitForCurrentRefresh()
        let settled = controller.currentSnapshot()
        state.applySnapshot(settled, isCurrentGeneration: controller.isCurrentGeneration(settled.generation))
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])

        // Set unrelated error before manual refresh.
        state.setOtherError("无法构造播放地址")
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        let refreshViewsGate = AsyncGate<[VeleItem]>()
        let refreshResumeGate = AsyncGate<[VeleItem]>()
        let refreshNextUpGate = AsyncGate<[VeleItem]>()
        let refreshLatestGate = AsyncGate<[VeleItem]>()
        defer {
            Task {
                await refreshViewsGate.releaseIfNeeded(.success([lib1]))
                await refreshResumeGate.releaseIfNeeded(.success([]))
                await refreshNextUpGate.releaseIfNeeded(.success([]))
                await refreshLatestGate.releaseIfNeeded(.success([]))
            }
        }

        let refreshStub = StubHomeDataSource(
            views: { try await refreshViewsGate.wait() },
            resume: { _ in try await refreshResumeGate.wait() },
            nextUp: { _ in try await refreshNextUpGate.wait() },
            latest: { _, _ in try await refreshLatestGate.wait() }
        )

        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        // Manual refresh start must not clear unrelated error.
        let refreshStart = controller.refresh(session: session, source: refreshStub)
        state.applySnapshot(refreshStart, isCurrentGeneration: controller.isCurrentGeneration(refreshStart.generation))
        XCTAssertTrue(state.isLoading)
        XCTAssertEqual(state.otherError, "无法构造播放地址", "Manual refresh start must not clear unrelated error")
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        try await refreshViewsGate.waitUntilWaiting()
        await refreshViewsGate.release(.success([lib1]))
        await refreshResumeGate.release(.success([makeItem(id: "r2")]))
        await refreshNextUpGate.release(.success([makeItem(id: "n2", type: "Episode")]))
        await refreshLatestGate.release(.success([makeItem(id: "l2")]))
        await controller.waitForCurrentRefresh()

        let finalSnap = controller.currentSnapshot()
        let finishedGeneration = finalSnap.generation
        let manualRefreshSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
        for snap in manualRefreshSnapshots {
            state.applySnapshot(snap, isCurrentGeneration: snap.generation == finishedGeneration)
            XCTAssertEqual(state.otherError, "无法构造播放地址", "Manual refresh snapshots and finish must not clear unrelated error")
            XCTAssertEqual(state.errorText, "无法构造播放地址")
        }
        state.applySnapshot(finalSnap, isCurrentGeneration: true)
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.otherError, "无法构造播放地址")
        XCTAssertEqual(state.errorText, "无法构造播放地址")
        XCTAssertNil(state.homeError)
        XCTAssertEqual(state.rows.flatMap { $0.items.map(\.id) }, ["r2", "n2", "l2"])
    }

    func testF2_SuccessfulHomeSnapshotClearsOnlyHomeErrorAndRetryAndResetWork() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1")
        let networkFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic offline"]
        )

        let failingStub = StubHomeDataSource(
            views: { throw networkFailure },
            resume: { _ in throw networkFailure },
            nextUp: { _ in throw networkFailure },
            latest: { _, _ in throw networkFailure }
        )
        let succeedingStub = StubHomeDataSource(
            views: { [lib1] },
            resume: { _ in [self.makeItem(id: "r1")] },
            nextUp: { _ in [self.makeItem(id: "n1", type: "Episode")] },
            latest: { _, _ in [self.makeItem(id: "l1")] }
        )

        let controller = VeleHomeController(cache: cache)
        var state = VeleHomeState()

        // 1. Cold home failure sets homeError (and errorText).
        let failStart = controller.activate(session: session, source: failingStub)
        state.applySnapshot(failStart, isCurrentGeneration: controller.isCurrentGeneration(failStart.generation))
        await controller.waitForCurrentRefresh()
        let failEnd = controller.currentSnapshot()
        state.applySnapshot(failEnd, isCurrentGeneration: controller.isCurrentGeneration(failEnd.generation))

        XCTAssertFalse(state.isLoading)
        XCTAssertTrue(state.rows.isEmpty)
        XCTAssertNotNil(state.homeError)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(state.errorText, state.homeError)

        // 2. Legitimate home retry clears homeError at start and succeeds cleanly.
        let retryStart = controller.refresh(session: session, source: succeedingStub)
        state.applySnapshot(retryStart, isCurrentGeneration: controller.isCurrentGeneration(retryStart.generation))
        XCTAssertTrue(state.isLoading)
        XCTAssertNil(state.homeError, "Legitimate home retry must clear previous home error")
        XCTAssertNil(state.errorText)

        await controller.waitForCurrentRefresh()
        let retryEnd = controller.currentSnapshot()
        state.applySnapshot(retryEnd, isCurrentGeneration: controller.isCurrentGeneration(retryEnd.generation))
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.homeError)
        XCTAssertNil(state.errorText)
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])

        // 3. When both homeError and otherError exist, a successful home refresh clears ONLY homeError.
        let session2 = makeSession(serverId: "srv-2", userId: "user-2")
        state.resetForSessionChange()
        let fail2Start = controller.activate(session: session2, source: failingStub)
        state.applySnapshot(fail2Start, isCurrentGeneration: controller.isCurrentGeneration(fail2Start.generation))
        await controller.waitForCurrentRefresh()
        let fail2End = controller.currentSnapshot()
        state.applySnapshot(fail2End, isCurrentGeneration: controller.isCurrentGeneration(fail2End.generation))
        XCTAssertNotNil(state.homeError)

        state.setOtherError("无法构造播放地址")
        XCTAssertNotNil(state.homeError, "Setting an unrelated error must not erase homeError")
        XCTAssertEqual(state.otherError, "无法构造播放地址")
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        let retry2Start = controller.refresh(session: session2, source: succeedingStub)
        state.applySnapshot(retry2Start, isCurrentGeneration: controller.isCurrentGeneration(retry2Start.generation))
        XCTAssertNil(state.homeError, "Home retry clears homeError")
        XCTAssertEqual(state.otherError, "无法构造播放地址", "Home retry must preserve unrelated error")
        XCTAssertEqual(state.errorText, "无法构造播放地址")

        await controller.waitForCurrentRefresh()
        let retry2End = controller.currentSnapshot()
        state.applySnapshot(retry2End, isCurrentGeneration: controller.isCurrentGeneration(retry2End.generation))
        XCTAssertNil(state.homeError)
        XCTAssertEqual(state.otherError, "无法构造播放地址", "Successful home snapshot must clear only homeError")
        XCTAssertEqual(state.errorText, "无法构造播放地址")
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])

        // 4. Stale snapshot must not mutate either error or rows.
        let appliedStale = state.applySnapshot(fail2End, isCurrentGeneration: false)
        XCTAssertFalse(appliedStale)
        XCTAssertNil(state.homeError)
        XCTAssertEqual(state.otherError, "无法构造播放地址")

        // 5. Clearing otherError clears only otherError; session reset clears both errors.
        state.setOtherError(nil)
        XCTAssertNil(state.otherError)
        XCTAssertNil(state.errorText)

        state.setOtherError("无法构造播放地址")
        let staleHomeFail = VeleHomeSnapshot(
            generation: retry2End.generation,
            session: session2,
            rows: [],
            libraries: [],
            isLoading: false,
            fromCache: false,
            errorMessage: "连接失败：synthetic"
        )
        state.applySnapshot(staleHomeFail, isCurrentGeneration: true)
        XCTAssertEqual(state.homeError, "连接失败：synthetic")
        XCTAssertEqual(state.otherError, "无法构造播放地址")

        _ = controller.logout(clearCache: true)
        state.resetForSessionChange()
        XCTAssertNil(state.homeError)
        XCTAssertNil(state.otherError)
        XCTAssertNil(state.errorText)
        XCTAssertTrue(state.rows.isEmpty)
        XCTAssertFalse(state.isLoading)
    }

    // MARK: - E1-E6: Views Failure Error Preservation and Bounded waitUntilWaiting

    func testE1_PopulatedCacheViewsFailureAfterLastRowKeepsRowsAndSetsHomeError() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "movies")
        let lib2 = makeLibrary(id: "lib-2", name: "Library 2", collectionType: "tvshows")
        let cachedRows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r1")]),
            VeleHomeRow(id: "nextup", title: "接下来", items: [makeItem(id: "cached-n1", type: "Episode")]),
            VeleHomeRow(id: "latest-lib-1", title: "最新 · Library 1", items: [makeItem(id: "cached-l1")]),
            VeleHomeRow(id: "latest-lib-2", title: "最新 · Library 2", items: [makeItem(id: "cached-l2")]),
        ]
        cache.saveLibraries([lib1, lib2], session: session)
        cache.saveHome(cachedRows, session: session)

        let networkFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic views offline"]
        )
        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latest1Gate = AsyncGate<[VeleItem]>()
        let latest2Gate = AsyncGate<[VeleItem]>()
        defer {
            Task {
                await viewsGate.releaseIfNeeded(.failure(networkFailure))
                await resumeGate.releaseIfNeeded(.failure(networkFailure))
                await nextUpGate.releaseIfNeeded(.failure(networkFailure))
                await latest1Gate.releaseIfNeeded(.failure(networkFailure))
                await latest2Gate.releaseIfNeeded(.failure(networkFailure))
            }
        }

        let stub = StubHomeDataSource(
            views: { try await viewsGate.wait() },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { parentId, _ in
                switch parentId {
                case "lib-1": return try await latest1Gate.wait()
                case "lib-2": return try await latest2Gate.wait()
                default: return []
                }
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        var state = VeleHomeState()
        var stateWithOther = VeleHomeState()
        stateWithOther.setOtherError("无法构造播放地址")

        let initial = controller.activate(session: session, source: stub)
        state.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        stateWithOther.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        XCTAssertTrue(initial.fromCache)
        XCTAssertEqual(initial.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])

        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latest1Gate.waitUntilWaiting()
        try await latest2Gate.waitUntilWaiting()

        // Finish all row requests BEFORE views fails.
        await resumeGate.release(.failure(networkFailure))
        await nextUpGate.release(.failure(networkFailure))
        await latest1Gate.release(.failure(networkFailure))
        await latest2Gate.release(.failure(networkFailure))

        // Wait deterministically for initial cached snapshot + all 4 row-finished snapshots.
        _ = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 5)
        XCTAssertTrue(controller.currentSnapshot().isLoading)
        XCTAssertNil(controller.currentSnapshot().errorMessage)

        // Now deliver the views failure after the last row has finished.
        await viewsGate.release(.failure(networkFailure))
        await controller.waitForCurrentRefresh()

        let delivered = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 6)
        let terminal = try XCTUnwrap(delivered.last(where: { $0.generation == initial.generation }))
        let current = controller.currentSnapshot()
        let expectedError = "连接失败：\(networkFailure.localizedDescription)"

        XCTAssertFalse(terminal.isLoading)
        XCTAssertEqual(terminal.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(terminal.rows.flatMap { $0.items.map(\.id) }, ["cached-r1", "cached-n1", "cached-l1", "cached-l2"])
        XCTAssertEqual(terminal.errorMessage, expectedError)

        XCTAssertFalse(current.isLoading)
        XCTAssertEqual(current.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(current.errorMessage, expectedError)

        state.applySnapshot(terminal, isCurrentGeneration: controller.isCurrentGeneration(terminal.generation))
        stateWithOther.applySnapshot(terminal, isCurrentGeneration: controller.isCurrentGeneration(terminal.generation))
        XCTAssertEqual(state.homeError, expectedError)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(state.errorText, expectedError)
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(stateWithOther.homeError, expectedError)
        XCTAssertEqual(stateWithOther.otherError, "无法构造播放地址")
        XCTAssertEqual(stateWithOther.errorText, "无法构造播放地址")
    }

    func testE2_PopulatedCacheLastRowAfterViewsFailureKeepsRowsAndSetsHomeError() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "movies")
        let lib2 = makeLibrary(id: "lib-2", name: "Library 2", collectionType: "tvshows")
        let cachedRows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r1")]),
            VeleHomeRow(id: "nextup", title: "接下来", items: [makeItem(id: "cached-n1", type: "Episode")]),
            VeleHomeRow(id: "latest-lib-1", title: "最新 · Library 1", items: [makeItem(id: "cached-l1")]),
            VeleHomeRow(id: "latest-lib-2", title: "最新 · Library 2", items: [makeItem(id: "cached-l2")]),
        ]
        cache.saveLibraries([lib1, lib2], session: session)
        cache.saveHome(cachedRows, session: session)

        let networkFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic views offline first"]
        )
        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latest1Gate = AsyncGate<[VeleItem]>()
        let latest2Gate = AsyncGate<[VeleItem]>()
        let viewsExited = CountdownLatch(target: 1)
        defer {
            Task {
                await viewsGate.releaseIfNeeded(.failure(networkFailure))
                await resumeGate.releaseIfNeeded(.failure(networkFailure))
                await nextUpGate.releaseIfNeeded(.failure(networkFailure))
                await latest1Gate.releaseIfNeeded(.failure(networkFailure))
                await latest2Gate.releaseIfNeeded(.failure(networkFailure))
            }
        }

        let stub = StubHomeDataSource(
            views: {
                defer { Task { await viewsExited.countDown() } }
                return try await viewsGate.wait()
            },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { parentId, _ in
                switch parentId {
                case "lib-1": return try await latest1Gate.wait()
                case "lib-2": return try await latest2Gate.wait()
                default: return []
                }
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        var state = VeleHomeState()
        var stateWithOther = VeleHomeState()
        stateWithOther.setOtherError("无法构造播放地址")

        let initial = controller.activate(session: session, source: stub)
        state.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        stateWithOther.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))

        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latest1Gate.waitUntilWaiting()
        try await latest2Gate.waitUntilWaiting()

        // Fail views FIRST while all 4 row requests are still stalled.
        await viewsGate.release(.failure(networkFailure))
        try await viewsExited.wait()

        // Release 3 rows sequentially while keeping the last row (latest-lib-2) held.
        await resumeGate.release(.failure(networkFailure))
        _ = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 2)
        await nextUpGate.release(.failure(networkFailure))
        _ = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 3)
        await latest1Gate.release(.failure(networkFailure))
        _ = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 4)

        let lastRowStillWaiting = await latest2Gate.isWaiting()
        XCTAssertTrue(lastRowStillWaiting, "Last row must still be in flight after views failed")
        XCTAssertTrue(controller.currentSnapshot().isLoading)

        // Now complete the last row after the views failure.
        await latest2Gate.release(.failure(networkFailure))
        await controller.waitForCurrentRefresh()

        let delivered = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 5)
        let terminal = try XCTUnwrap(delivered.last(where: { $0.generation == initial.generation }))
        let current = controller.currentSnapshot()
        let expectedError = "连接失败：\(networkFailure.localizedDescription)"

        XCTAssertFalse(terminal.isLoading)
        XCTAssertEqual(terminal.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(terminal.rows.flatMap { $0.items.map(\.id) }, ["cached-r1", "cached-n1", "cached-l1", "cached-l2"])
        XCTAssertEqual(terminal.errorMessage, expectedError)

        XCTAssertFalse(current.isLoading)
        XCTAssertEqual(current.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(current.errorMessage, expectedError)

        state.applySnapshot(terminal, isCurrentGeneration: controller.isCurrentGeneration(terminal.generation))
        stateWithOther.applySnapshot(terminal, isCurrentGeneration: controller.isCurrentGeneration(terminal.generation))
        XCTAssertEqual(state.homeError, expectedError)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(state.errorText, expectedError)
        XCTAssertEqual(stateWithOther.homeError, expectedError)
        XCTAssertEqual(stateWithOther.otherError, "无法构造播放地址")
    }

    func testE3_RetryAfterCachedViewsFailureIssuesNewRequestsClearsHomeErrorAndShowsFreshRows() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "movies")
        let lib2 = makeLibrary(id: "lib-2", name: "Library 2", collectionType: "tvshows")
        let cachedRows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r1")]),
            VeleHomeRow(id: "latest-lib-1", title: "最新 · Library 1", items: [makeItem(id: "cached-l1")]),
            VeleHomeRow(id: "latest-lib-2", title: "最新 · Library 2", items: [makeItem(id: "cached-l2")]),
        ]
        cache.saveLibraries([lib1, lib2], session: session)
        cache.saveHome(cachedRows, session: session)

        let networkFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic offline before retry"]
        )
        let viewsGate = AsyncGate<[VeleItem]>()
        let resumeGate = AsyncGate<[VeleItem]>()
        let nextUpGate = AsyncGate<[VeleItem]>()
        let latest1Gate = AsyncGate<[VeleItem]>()
        let latest2Gate = AsyncGate<[VeleItem]>()
        defer {
            Task {
                await viewsGate.releaseIfNeeded(.failure(networkFailure))
                await resumeGate.releaseIfNeeded(.failure(networkFailure))
                await nextUpGate.releaseIfNeeded(.failure(networkFailure))
                await latest1Gate.releaseIfNeeded(.failure(networkFailure))
                await latest2Gate.releaseIfNeeded(.failure(networkFailure))
            }
        }

        let failingStub = StubHomeDataSource(
            views: { try await viewsGate.wait() },
            resume: { _ in try await resumeGate.wait() },
            nextUp: { _ in try await nextUpGate.wait() },
            latest: { parentId, _ in
                switch parentId {
                case "lib-1": return try await latest1Gate.wait()
                case "lib-2": return try await latest2Gate.wait()
                default: return []
                }
            }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        var state = VeleHomeState()
        var stateWithOther = VeleHomeState()
        stateWithOther.setOtherError("无法构造播放地址")

        let initial = controller.activate(session: session, source: failingStub)
        state.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))
        stateWithOther.applySnapshot(initial, isCurrentGeneration: controller.isCurrentGeneration(initial.generation))

        try await viewsGate.waitUntilWaiting()
        try await resumeGate.waitUntilWaiting()
        try await nextUpGate.waitUntilWaiting()
        try await latest1Gate.waitUntilWaiting()
        try await latest2Gate.waitUntilWaiting()

        // Reach E1 state: rows finish, then views fails.
        await resumeGate.release(.failure(networkFailure))
        await nextUpGate.release(.failure(networkFailure))
        await latest1Gate.release(.failure(networkFailure))
        await latest2Gate.release(.failure(networkFailure))
        _ = try await collector.waitForDeliveryCount(generation: initial.generation, targetCount: 5)

        await viewsGate.release(.failure(networkFailure))
        await controller.waitForCurrentRefresh()

        let failedSnap = controller.currentSnapshot()
        state.applySnapshot(failedSnap, isCurrentGeneration: controller.isCurrentGeneration(failedSnap.generation))
        stateWithOther.applySnapshot(failedSnap, isCurrentGeneration: controller.isCurrentGeneration(failedSnap.generation))

        let expectedError = "连接失败：\(networkFailure.localizedDescription)"
        XCTAssertFalse(state.isLoading)
        XCTAssertEqual(state.homeError, expectedError)
        XCTAssertEqual(state.errorText, expectedError)
        XCTAssertEqual(state.rows.map(\.id), ["resume", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(stateWithOther.homeError, expectedError)
        XCTAssertEqual(stateWithOther.otherError, "无法构造播放地址")

        // Now retry from the failed state and verify new requests are issued and succeed.
        let retryCounts = FetchCounter()
        let retryStub = StubHomeDataSource(
            views: {
                await retryCounts.increment("views")
                return [lib1, lib2]
            },
            resume: { _ in
                await retryCounts.increment("resume")
                return [self.makeItem(id: "fresh-r1")]
            },
            nextUp: { _ in
                await retryCounts.increment("nextup")
                return [self.makeItem(id: "fresh-n1", type: "Episode")]
            },
            latest: { parentId, _ in
                await retryCounts.increment("latest-\(parentId)")
                return [self.makeItem(id: "fresh-\(parentId)")]
            }
        )

        let retryStart = controller.refresh(session: session, source: retryStub)
        state.applySnapshot(retryStart, isCurrentGeneration: controller.isCurrentGeneration(retryStart.generation))
        stateWithOther.applySnapshot(retryStart, isCurrentGeneration: controller.isCurrentGeneration(retryStart.generation))
        XCTAssertTrue(state.isLoading)
        XCTAssertNil(state.homeError)
        XCTAssertNil(state.errorText)
        XCTAssertNil(stateWithOther.homeError)
        XCTAssertEqual(stateWithOther.otherError, "无法构造播放地址")

        await controller.waitForCurrentRefresh()
        let retryEnd = controller.currentSnapshot()
        state.applySnapshot(retryEnd, isCurrentGeneration: controller.isCurrentGeneration(retryEnd.generation))
        stateWithOther.applySnapshot(retryEnd, isCurrentGeneration: controller.isCurrentGeneration(retryEnd.generation))

        let viewsCount = await retryCounts.count(for: "views")
        let resumeCount = await retryCounts.count(for: "resume")
        let nextUpCount = await retryCounts.count(for: "nextup")
        let latest1Count = await retryCounts.count(for: "latest-lib-1")
        let latest2Count = await retryCounts.count(for: "latest-lib-2")
        XCTAssertEqual(viewsCount, 1)
        XCTAssertEqual(resumeCount, 1)
        XCTAssertEqual(nextUpCount, 1)
        XCTAssertEqual(latest1Count, 1)
        XCTAssertEqual(latest2Count, 1)

        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.homeError)
        XCTAssertNil(state.errorText)
        XCTAssertNil(stateWithOther.homeError)
        XCTAssertEqual(stateWithOther.otherError, "无法构造播放地址")
        XCTAssertEqual(state.rows.map(\.id), ["resume", "nextup", "latest-lib-1", "latest-lib-2"])
        XCTAssertEqual(state.rows.flatMap { $0.items.map(\.id) }, ["fresh-r1", "fresh-n1", "fresh-lib-1", "fresh-lib-2"])
    }

    func testE4_StaleGenerationOrOldSessionViewsFailureWritesNoError() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionA = makeSession(serverId: "srv-a", userId: "user-a", serverURL: "https://a.example.invalid")
        let sessionB = makeSession(serverId: "srv-b", userId: "user-b", serverURL: "https://b.example.invalid")
        let libA = makeLibrary(id: "lib-a", name: "Library A")
        let libB = makeLibrary(id: "lib-b", name: "Library B")

        cache.saveLibraries([libA], session: sessionA)
        cache.saveHome([VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-a")])], session: sessionA)

        let staleFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "stale views failure"]
        )

        // Part 1: Superseded generation within the same session.
        let gen1Views = AsyncGate<[VeleItem]>()
        let gen1Resume = AsyncGate<[VeleItem]>()
        let gen1NextUp = AsyncGate<[VeleItem]>()
        let gen1Latest = AsyncGate<[VeleItem]>()
        let gen1Done = CountdownLatch(target: 4)
        defer {
            Task {
                await gen1Views.releaseIfNeeded(.failure(staleFailure))
                await gen1Resume.releaseIfNeeded(.failure(staleFailure))
                await gen1NextUp.releaseIfNeeded(.failure(staleFailure))
                await gen1Latest.releaseIfNeeded(.failure(staleFailure))
            }
        }

        let gen1Stub = StubHomeDataSource(
            views: {
                defer { Task { await gen1Done.countDown() } }
                return try await gen1Views.wait()
            },
            resume: { _ in
                defer { Task { await gen1Done.countDown() } }
                return try await gen1Resume.wait()
            },
            nextUp: { _ in
                defer { Task { await gen1Done.countDown() } }
                return try await gen1NextUp.wait()
            },
            latest: { _, _ in
                defer { Task { await gen1Done.countDown() } }
                return try await gen1Latest.wait()
            }
        )

        let gen2Stub = StubHomeDataSource(
            views: { [libA] },
            resume: { _ in [self.makeItem(id: "gen2-r1")] },
            nextUp: { _ in [] },
            latest: { _, _ in [self.makeItem(id: "gen2-l1")] }
        )

        let controller = VeleHomeController(cache: cache)
        let collector = SnapshotCollector(stream: controller.snapshots())
        defer { collector.stop() }

        _ = controller.activate(session: sessionA, source: gen1Stub)
        try await gen1Views.waitUntilWaiting()
        try await gen1Resume.waitUntilWaiting()
        try await gen1NextUp.waitUntilWaiting()
        try await gen1Latest.waitUntilWaiting()

        // Supersede generation 1 with generation 2.
        let gen2Start = controller.refresh(session: sessionA, source: gen2Stub, force: true)
        let gen2 = gen2Start.generation
        await controller.waitForCurrentRefresh()

        // Now complete all superseded gen 1 requests with failures.
        await gen1Resume.release(.failure(staleFailure))
        await gen1NextUp.release(.failure(staleFailure))
        await gen1Latest.release(.failure(staleFailure))
        await gen1Views.release(.failure(staleFailure))
        try await gen1Done.wait()

        let afterGen2 = controller.currentSnapshot()
        XCTAssertNil(afterGen2.errorMessage)
        XCTAssertEqual(afterGen2.rows.flatMap { $0.items.map(\.id) }, ["gen2-r1", "gen2-l1"])

        let gen2Snapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
            .filter { $0.generation >= gen2 }
        XCTAssertFalse(gen2Snapshots.isEmpty)
        for snap in gen2Snapshots {
            XCTAssertNil(snap.errorMessage, "Superseded generation failure must not write error into current state")
        }

        // Part 2: Old session views failure after account switch.
        let oldSessionViews = AsyncGate<[VeleItem]>()
        let oldSessionResume = AsyncGate<[VeleItem]>()
        let oldSessionNextUp = AsyncGate<[VeleItem]>()
        let oldSessionLatest = AsyncGate<[VeleItem]>()
        let oldSessionDone = CountdownLatch(target: 4)
        defer {
            Task {
                await oldSessionViews.releaseIfNeeded(.failure(staleFailure))
                await oldSessionResume.releaseIfNeeded(.failure(staleFailure))
                await oldSessionNextUp.releaseIfNeeded(.failure(staleFailure))
                await oldSessionLatest.releaseIfNeeded(.failure(staleFailure))
            }
        }

        let oldSessionStub = StubHomeDataSource(
            views: {
                defer { Task { await oldSessionDone.countDown() } }
                return try await oldSessionViews.wait()
            },
            resume: { _ in
                defer { Task { await oldSessionDone.countDown() } }
                return try await oldSessionResume.wait()
            },
            nextUp: { _ in
                defer { Task { await oldSessionDone.countDown() } }
                return try await oldSessionNextUp.wait()
            },
            latest: { _, _ in
                defer { Task { await oldSessionDone.countDown() } }
                return try await oldSessionLatest.wait()
            }
        )
        let sessionBStub = StubHomeDataSource(
            views: { [libB] },
            resume: { _ in [self.makeItem(id: "b-r1")] },
            nextUp: { _ in [] },
            latest: { _, _ in [self.makeItem(id: "b-l1")] }
        )

        _ = controller.refresh(session: sessionA, source: oldSessionStub, force: true)
        try await oldSessionViews.waitUntilWaiting()
        try await oldSessionResume.waitUntilWaiting()
        try await oldSessionNextUp.waitUntilWaiting()
        try await oldSessionLatest.waitUntilWaiting()

        // Switch to session B while session A is in flight.
        let genBStart = controller.activate(session: sessionB, source: sessionBStub)
        let genB = genBStart.generation
        await controller.waitForCurrentRefresh()

        // Fail old session A requests after session B is active.
        await oldSessionResume.release(.failure(staleFailure))
        await oldSessionNextUp.release(.failure(staleFailure))
        await oldSessionLatest.release(.failure(staleFailure))
        await oldSessionViews.release(.failure(staleFailure))
        try await oldSessionDone.wait()

        let afterSwitch = controller.currentSnapshot()
        XCTAssertEqual(afterSwitch.session, sessionB)
        XCTAssertNil(afterSwitch.errorMessage)
        XCTAssertEqual(afterSwitch.rows.flatMap { $0.items.map(\.id) }, ["b-r1", "b-l1"])

        let genBSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
            .filter { $0.generation >= genB }
        XCTAssertFalse(genBSnapshots.isEmpty)
        for snap in genBSnapshots {
            XCTAssertEqual(snap.session, sessionB)
            XCTAssertNil(snap.errorMessage, "Old session views failure must not write error into active session")
        }

        // Part 3: Old session views failure after logout.
        let preLogoutViews = AsyncGate<[VeleItem]>()
        let preLogoutDone = CountdownLatch(target: 1)
        defer {
            Task { await preLogoutViews.releaseIfNeeded(.failure(staleFailure)) }
        }
        let preLogoutStub = StubHomeDataSource(
            views: {
                defer { Task { await preLogoutDone.countDown() } }
                return try await preLogoutViews.wait()
            },
            resume: { _ in [] },
            nextUp: { _ in [] },
            latest: { _, _ in [] }
        )
        _ = controller.refresh(session: sessionB, source: preLogoutStub, force: true)
        try await preLogoutViews.waitUntilWaiting()

        let loggedOut = controller.logout(clearCache: true)
        await preLogoutViews.release(.failure(staleFailure))
        try await preLogoutDone.wait()

        let afterLogout = controller.currentSnapshot()
        let postLogoutSnapshots = try await allSnapshotsDeliveredSoFar(controller: controller, collector: collector)
            .filter { $0.generation >= loggedOut.generation }
        XCTAssertFalse(postLogoutSnapshots.isEmpty)
        for snap in postLogoutSnapshots {
            XCTAssertNil(snap.session)
            XCTAssertNil(snap.errorMessage, "Post-logout views failure must not write error")
        }
        XCTAssertNil(afterLogout.errorMessage)
    }

    func testE5_ControlsColdViewsFailureAndNormalRefresh() async throws {
        let (cache, root) = makeTempCache()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = makeSession()
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1")
        let networkFailure = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic cold failure"]
        )

        // Control 1: No cache and views failure -> error as today.
        let failingStub = StubHomeDataSource(
            views: { throw networkFailure },
            resume: { _ in throw networkFailure },
            nextUp: { _ in throw networkFailure },
            latest: { _, _ in throw networkFailure }
        )

        let controller = VeleHomeController(cache: cache)
        _ = controller.activate(session: session, source: failingStub)
        await controller.waitForCurrentRefresh()
        let coldFail = controller.currentSnapshot()
        XCTAssertFalse(coldFail.isLoading)
        XCTAssertTrue(coldFail.rows.isEmpty)
        XCTAssertEqual(coldFail.errorMessage, "连接失败：\(networkFailure.localizedDescription)")

        // Control 2: Normal refresh -> no error and fresh rows shown.
        let succeedingStub = StubHomeDataSource(
            views: { [lib1] },
            resume: { _ in [self.makeItem(id: "r1")] },
            nextUp: { _ in [self.makeItem(id: "n1", type: "Episode")] },
            latest: { _, _ in [self.makeItem(id: "l1")] }
        )

        _ = controller.refresh(session: session, source: succeedingStub)
        await controller.waitForCurrentRefresh()
        let normalRefresh = controller.currentSnapshot()
        XCTAssertFalse(normalRefresh.isLoading)
        XCTAssertNil(normalRefresh.errorMessage)
        XCTAssertEqual(normalRefresh.rows.map(\.id), ["resume", "nextup", "latest-lib-1"])
        XCTAssertEqual(normalRefresh.rows.flatMap { $0.items.map(\.id) }, ["r1", "n1", "l1"])
    }

    func testE6_WaitUntilWaitingTimeoutSuccessAndCancellation() async throws {
        // 1. Request that never arrives: short timeout throws its timeout error within 5 seconds.
        do {
            let gate = AsyncGate<[VeleItem]>()
            let start = ProcessInfo.processInfo.systemUptime
            do {
                try await gate.waitUntilWaiting(timeoutNanoseconds: 50_000_000)
                XCTFail("Expected waitUntilWaiting to throw timeout error when no waiter arrives")
            } catch let error as NSError {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                XCTAssertEqual(error.domain, "HomeLoaderTests")
                XCTAssertEqual(error.code, 1)
                XCTAssertTrue(error.localizedDescription.contains("Timed out"))
                XCTAssertLessThan(elapsed, 5.0, "waitUntilWaiting timeout must complete well within 5 seconds")
            }
            let remainingObservers = await gate.pendingObserverCount()
            XCTAssertEqual(remainingObservers, 0, "Timed-out observer must be removed")
        }

        // 2. Waiter arriving in time still succeeds cleanly.
        do {
            let gate = AsyncGate<Int>()
            let waitStarted = CountdownLatch(target: 1)
            let waitTask = Task {
                try await gate.waitUntilWaiting(timeoutNanoseconds: 5_000_000_000) {
                    Task { await waitStarted.countDown() }
                }
            }
            try await waitStarted.wait()

            let waiterTask = Task { try await gate.wait() }
            try await waitTask.value

            let isWaiting = await gate.isWaiting()
            XCTAssertTrue(isWaiting)
            let remainingObservers = await gate.pendingObserverCount()
            XCTAssertEqual(remainingObservers, 0)

            await gate.release(.success(42))
            let value = try await waiterTask.value
            XCTAssertEqual(value, 42)
        }

        // 3. Cancelling the waiting task ends the wait promptly without hanging.
        do {
            let gate = AsyncGate<[VeleItem]>()
            let waitStarted = CountdownLatch(target: 1)
            let start = ProcessInfo.processInfo.systemUptime
            let waitTask = Task {
                try await gate.waitUntilWaiting(timeoutNanoseconds: 60_000_000_000) {
                    Task { await waitStarted.countDown() }
                }
            }
            try await waitStarted.wait()
            waitTask.cancel()

            do {
                try await waitTask.value
                XCTFail("Expected cancelled waitUntilWaiting task to throw CancellationError")
            } catch is CancellationError {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                XCTAssertLessThan(elapsed, 5.0, "Cancelling waitUntilWaiting must end promptly")
            }
            let remainingObservers = await gate.pendingObserverCount()
            XCTAssertEqual(remainingObservers, 0, "Cancelled observer must be removed")
        }
    }

    // MARK: - Refresh Failures Tracking

    func testRefreshFailuresWithCachedRowsCoversEachEndpointAndSuccess() async throws {
        let session = makeSession()
        let lib0 = makeLibrary(id: "lib-0", name: "Library 0", collectionType: "movies")
        let libMusic = makeLibrary(id: "lib-music", name: "Audio", collectionType: "music")
        let lib1 = makeLibrary(id: "lib-1", name: "Library 1", collectionType: "tvshows")
        let cachedLibraries = [lib0, libMusic, lib1]
        let cachedRows = [
            VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r")]),
            VeleHomeRow(id: "nextup", title: "接下来", items: [makeItem(id: "cached-n", type: "Episode")]),
            VeleHomeRow(id: "latest-lib-0", title: "最新 · Library 0", items: [makeItem(id: "cached-0")]),
            VeleHomeRow(id: "latest-lib-1", title: "最新 · Library 1", items: [makeItem(id: "cached-1")]),
        ]
        let expectedRowIds = ["resume", "nextup", "latest-lib-0", "latest-lib-1"]
        let syntheticError = NSError(
            domain: "HomeLoaderTests",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "synthetic failure"]
        )

        struct CaseSpec {
            let name: String
            let failViews: Bool
            let failResume: Bool
            let failNextUp: Bool
            let failLib0: Bool
            let failLib1: Bool
            let expectedFailures: [String]
            let expectsError: Bool
        }

        let cases: [CaseSpec] = [
            CaseSpec(name: "views_fails", failViews: true, failResume: false, failNextUp: false, failLib0: false, failLib1: false, expectedFailures: ["views"], expectsError: true),
            CaseSpec(name: "views_and_cached_lib1_fail", failViews: true, failResume: false, failNextUp: false, failLib0: false, failLib1: true, expectedFailures: ["views", "latest-1"], expectsError: true),
            CaseSpec(name: "resume_fails", failViews: false, failResume: true, failNextUp: false, failLib0: false, failLib1: false, expectedFailures: ["resume"], expectsError: false),
            CaseSpec(name: "nextup_fails", failViews: false, failResume: false, failNextUp: true, failLib0: false, failLib1: false, expectedFailures: ["nextup"], expectsError: false),
            CaseSpec(name: "lib0_fails", failViews: false, failResume: false, failNextUp: false, failLib0: true, failLib1: false, expectedFailures: ["latest-0"], expectsError: false),
            CaseSpec(name: "lib1_fails", failViews: false, failResume: false, failNextUp: false, failLib0: false, failLib1: true, expectedFailures: ["latest-1"], expectsError: false),
            CaseSpec(name: "all_fail_canonical_order", failViews: true, failResume: true, failNextUp: true, failLib0: true, failLib1: true, expectedFailures: ["views", "resume", "nextup", "latest-0", "latest-1"], expectsError: true),
            CaseSpec(name: "everything_succeeds", failViews: false, failResume: false, failNextUp: false, failLib0: false, failLib1: false, expectedFailures: [], expectsError: false),
        ]

        for spec in cases {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            cache.saveLibraries(cachedLibraries, session: session)
            cache.saveHome(cachedRows, session: session)

            let stub = StubHomeDataSource(
                views: {
                    if spec.failViews { throw syntheticError }
                    return cachedLibraries
                },
                resume: { _ in
                    if spec.failResume { throw syntheticError }
                    return [self.makeItem(id: "fresh-r")]
                },
                nextUp: { _ in
                    if spec.failNextUp { throw syntheticError }
                    return [self.makeItem(id: "fresh-n", type: "Episode")]
                },
                latest: { parentId, _ in
                    if parentId == "lib-0" && spec.failLib0 { throw syntheticError }
                    if parentId == "lib-1" && spec.failLib1 { throw syntheticError }
                    return [self.makeItem(id: "fresh-\(parentId)")]
                }
            )

            let controller = VeleHomeController(cache: cache)
            let initial = controller.activate(session: session, source: stub)
            XCTAssertEqual(initial.refreshFailures, [], "initial snapshot must start empty for \(spec.name)")

            await controller.waitForCurrentRefresh()
            let finalSnapshot = controller.currentSnapshot()
            XCTAssertFalse(finalSnapshot.isLoading, spec.name)
            XCTAssertEqual(finalSnapshot.refreshFailures, spec.expectedFailures, spec.name)
            XCTAssertEqual(finalSnapshot.rows.map(\.id), expectedRowIds, spec.name)
            if spec.expectsError {
                XCTAssertNotNil(finalSnapshot.errorMessage, spec.name)
            } else {
                XCTAssertNil(finalSnapshot.errorMessage, spec.name)
            }
            if spec.failResume {
                XCTAssertEqual(finalSnapshot.rows.first(where: { $0.id == "resume" })?.items.map(\.id), ["cached-r"], spec.name)
            }
            if spec.failNextUp {
                XCTAssertEqual(finalSnapshot.rows.first(where: { $0.id == "nextup" })?.items.map(\.id), ["cached-n"], spec.name)
            }
            if spec.failLib0 {
                XCTAssertEqual(finalSnapshot.rows.first(where: { $0.id == "latest-lib-0" })?.items.map(\.id), ["cached-0"], spec.name)
            }
            if spec.failLib1 {
                XCTAssertEqual(finalSnapshot.rows.first(where: { $0.id == "latest-lib-1" })?.items.map(\.id), ["cached-1"], spec.name)
            }

            // VeleHomeState passes refreshFailures through on applySnapshot and clears on reset.
            var homeState = VeleHomeState()
            XCTAssertTrue(homeState.applySnapshot(finalSnapshot))
            XCTAssertEqual(homeState.refreshFailures, spec.expectedFailures, spec.name)
            homeState.resetForSessionChange()
            XCTAssertEqual(homeState.refreshFailures, [], spec.name)
        }
    }

    func testRefreshFailuresRemovedLibrariesRecoveryAndLateFailureIsolation() async throws {
        let session = makeSession()
        let syntheticError = NSError(
            domain: "HomeLoaderTests",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "synthetic failure"]
        )

        // 1. Fault A: cached library answers 200 before views removes it, then the only current library fails.
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            let removedLib = makeLibrary(id: "lib-removed", name: "Removed", collectionType: "movies")
            let currentLib = makeLibrary(id: "lib-current", name: "Current", collectionType: "movies")
            cache.saveLibraries([removedLib, currentLib], session: session)
            cache.saveHome([
                VeleHomeRow(id: "resume", title: "继续观看", items: [makeItem(id: "cached-r")]),
                VeleHomeRow(id: "latest-lib-removed", title: "最新 · Removed", items: [makeItem(id: "cached-rem")]),
                VeleHomeRow(id: "latest-lib-current", title: "最新 · Current", items: [makeItem(id: "cached-cur")]),
            ], session: session)

            let viewsGate = AsyncGate<[VeleItem]>()
            let currentGate = AsyncGate<[VeleItem]>()
            let removedDone = CountdownLatch(target: 1)
            defer {
                Task {
                    await viewsGate.releaseIfNeeded(.success([currentLib]))
                    await currentGate.releaseIfNeeded(.failure(syntheticError))
                }
            }

            let stub = StubHomeDataSource(
                views: { try await viewsGate.wait() },
                resume: { _ in [self.makeItem(id: "fresh-r")] },
                nextUp: { _ in [self.makeItem(id: "fresh-n", type: "Episode")] },
                latest: { parentId, _ in
                    if parentId == "lib-removed" {
                        defer { Task { await removedDone.countDown() } }
                        return [self.makeItem(id: "fresh-removed")]
                    }
                    return try await currentGate.wait()
                }
            )

            let controller = VeleHomeController(cache: cache)
            let collector = SnapshotCollector(stream: controller.snapshots())
            defer { collector.stop() }

            controller.activate(session: session, source: stub)
            try await viewsGate.waitUntilWaiting()
            try await currentGate.waitUntilWaiting()
            try await removedDone.wait()
            _ = try await collector.waitForFirst { snap in
                snap.rows.first(where: { $0.id == "latest-lib-removed" })?.items.map(\.id) == ["fresh-removed"]
            }

            // Now views removes lib-removed and leaves only lib-current; lib-current fails.
            await viewsGate.release(.success([currentLib]))
            await currentGate.release(.failure(syntheticError))
            await controller.waitForCurrentRefresh()

            let finalSnap = controller.currentSnapshot()
            XCTAssertFalse(finalSnap.isLoading)
            XCTAssertNil(finalSnap.errorMessage)
            XCTAssertEqual(finalSnap.refreshFailures, ["latest-0"])
            XCTAssertEqual(finalSnap.rows.map(\.id), ["resume", "nextup", "latest-lib-current"])
            XCTAssertEqual(
                finalSnap.rows.first(where: { $0.id == "latest-lib-current" })?.items.map(\.id),
                ["cached-cur"]
            )
        }

        // 2. Fault B: cached library is removed while its call is still open (cancelled) -> empty failure list.
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            let removedLib = makeLibrary(id: "lib-removed", name: "Removed", collectionType: "movies")
            let currentLib = makeLibrary(id: "lib-current", name: "Current", collectionType: "movies")
            cache.saveLibraries([removedLib, currentLib], session: session)
            cache.saveHome([
                VeleHomeRow(id: "latest-lib-removed", title: "最新 · Removed", items: [makeItem(id: "cached-rem")]),
                VeleHomeRow(id: "latest-lib-current", title: "最新 · Current", items: [makeItem(id: "cached-cur")]),
            ], session: session)

            let viewsGate = AsyncGate<[VeleItem]>()
            let removedGate = AsyncGate<[VeleItem]>()
            let currentGate = AsyncGate<[VeleItem]>()
            defer {
                Task {
                    await viewsGate.releaseIfNeeded(.success([currentLib]))
                    await removedGate.releaseIfNeeded(.failure(CancellationError()))
                    await currentGate.releaseIfNeeded(.success([]))
                }
            }

            let stub = StubHomeDataSource(
                views: { try await viewsGate.wait() },
                resume: { _ in [self.makeItem(id: "fresh-r")] },
                nextUp: { _ in [self.makeItem(id: "fresh-n", type: "Episode")] },
                latest: { parentId, _ in
                    if parentId == "lib-removed" {
                        return try await removedGate.wait()
                    }
                    return try await currentGate.wait()
                }
            )

            let controller = VeleHomeController(cache: cache)
            controller.activate(session: session, source: stub)
            try await viewsGate.waitUntilWaiting()
            try await removedGate.waitUntilWaiting()
            try await currentGate.waitUntilWaiting()

            // Views removes lib-removed while its call is still open.
            await viewsGate.release(.success([currentLib]))
            await removedGate.release(.failure(CancellationError()))
            await currentGate.release(.success([makeItem(id: "fresh-cur")]))
            await controller.waitForCurrentRefresh()

            let finalSnap = controller.currentSnapshot()
            XCTAssertFalse(finalSnap.isLoading)
            XCTAssertEqual(finalSnap.refreshFailures, [])
            XCTAssertEqual(finalSnap.rows.map(\.id), ["resume", "nextup", "latest-lib-current"])
        }

        // 3. Failure in refresh 1 clears on refresh 2; late failure from refresh 1 does not enter refresh 2.
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            let lib0 = makeLibrary(id: "lib-0", name: "Library 0", collectionType: "movies")
            let controller = VeleHomeController(cache: cache)

            // Refresh 1 completes with a failure.
            let failingStub = StubHomeDataSource(
                views: { [lib0] },
                resume: { _ in throw syntheticError },
                nextUp: { _ in [] },
                latest: { _, _ in [self.makeItem(id: "l0")] }
            )
            _ = controller.activate(session: session, source: failingStub)
            await controller.waitForCurrentRefresh()
            XCTAssertEqual(controller.currentSnapshot().refreshFailures, ["resume"])

            // Refresh 2 succeeds and clears the failure immediately on start and on completion.
            let succeedingStub = StubHomeDataSource(
                views: { [lib0] },
                resume: { _ in [self.makeItem(id: "r2")] },
                nextUp: { _ in [] },
                latest: { _, _ in [self.makeItem(id: "l2")] }
            )
            let startSnap = controller.refresh(session: session, source: succeedingStub)
            XCTAssertTrue(startSnap.isLoading)
            XCTAssertEqual(startSnap.refreshFailures, [])
            await controller.waitForCurrentRefresh()
            XCTAssertEqual(controller.currentSnapshot().refreshFailures, [])

            // Refresh 3 has an in-flight call superseded by Refresh 4; late failure from 3 does not enter 4.
            let oldResumeGate = AsyncGate<[VeleItem]>()
            let oldFinished = CountdownLatch(target: 1)
            defer {
                Task { await oldResumeGate.releaseIfNeeded(.failure(syntheticError)) }
            }
            let stalledStub = StubHomeDataSource(
                views: { [lib0] },
                resume: { _ in
                    defer { Task { await oldFinished.countDown() } }
                    return try await oldResumeGate.wait()
                },
                nextUp: { _ in [] },
                latest: { _, _ in [self.makeItem(id: "l3")] }
            )
            _ = controller.refresh(session: session, source: stalledStub, force: true)
            try await oldResumeGate.waitUntilWaiting()

            let gen4Start = controller.refresh(session: session, source: succeedingStub, force: true)
            XCTAssertEqual(gen4Start.refreshFailures, [])
            await controller.waitForCurrentRefresh()
            XCTAssertEqual(controller.currentSnapshot().refreshFailures, [])

            await oldResumeGate.release(.failure(syntheticError))
            try await oldFinished.wait()
            XCTAssertEqual(controller.currentSnapshot().refreshFailures, [])

            // Logout resets refreshFailures to empty.
            _ = controller.refresh(session: session, source: failingStub, force: true)
            await controller.waitForCurrentRefresh()
            XCTAssertEqual(controller.currentSnapshot().refreshFailures, ["resume"])
            let loggedOut = controller.logout(clearCache: true)
            XCTAssertEqual(loggedOut.refreshFailures, [])
        }
    }

    func testRefreshFailuresWithLoopbackVeleClient() async throws {
        enum LatestMode: Sendable {
            case both404
            case primary404Legacy200
            case damaged200
        }

        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var mode: LatestMode = .both404

            func set(_ newMode: LatestMode) {
                lock.withLock { mode = newMode }
            }

            func get() -> LatestMode {
                lock.withLock { mode }
            }
        }

        let box = ModeBox()
        let server = try LoopbackHTTPServer { method, target in
            let parts = target.split(separator: "?", maxSplits: 1)
            let path = String(parts[0])
            let query = parts.count > 1 ? String(parts[1]) : ""

            switch (method, path) {
            case ("GET", "/Users/u1/Views"):
                return .json(200, ["Items": [
                    ["Id": "lib-cur", "Name": "Current", "Type": "CollectionFolder", "CollectionType": "movies"],
                ]])
            case ("GET", "/Users/u1/Items/Resume"):
                return .json(200, ["Items": [["Id": "r1", "Name": "Item r1", "Type": "Movie"]]])
            case ("GET", "/Shows/NextUp"):
                return .json(200, ["Items": []])
            case ("GET", "/Items/Latest"):
                if query.contains("ParentId=lib-removed") {
                    return .json(200, [["Id": "rem-1", "Name": "Item rem-1", "Type": "Movie"]])
                }
                switch box.get() {
                case .both404, .primary404Legacy200:
                    return .text(404, "not found")
                case .damaged200:
                    return .text(200, "{damaged")
                }
            case ("GET", "/Users/u1/Items/Latest"):
                switch box.get() {
                case .both404:
                    return .text(404, "not found")
                case .primary404Legacy200:
                    return .json(200, [["Id": "cur-1", "Name": "Item cur-1", "Type": "Movie"]])
                case .damaged200:
                    return .text(200, "{damaged")
                }
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }

        let session = makeSession(serverId: "srv-loop", userId: "u1", serverURL: server.baseURL.absoluteString)
        let removedLib = makeLibrary(id: "lib-removed", name: "Removed", collectionType: "movies")
        let currentLib = makeLibrary(id: "lib-cur", name: "Current", collectionType: "movies")

        // 1. Current library gets 404 on both addresses -> fails as ["latest-0"].
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }
            cache.saveLibraries([removedLib, currentLib], session: session)
            cache.saveHome([
                VeleHomeRow(id: "latest-lib-cur", title: "最新 · Current", items: [makeItem(id: "cached-cur")]),
            ], session: session)

            box.set(.both404)
            let diag = VeleDiagnostics()
            let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "dev-1", diagnostics: diag)
            let controller = VeleHomeController(cache: cache)
            _ = controller.activate(session: session, source: client)
            await controller.waitForCurrentRefresh()

            let snap = controller.currentSnapshot()
            XCTAssertEqual(snap.refreshFailures, ["latest-0"])
            XCTAssertEqual(
                snap.rows.first(where: { $0.id == "latest-lib-cur" })?.items.map(\.id),
                ["cached-cur"]
            )
        }

        // 2. 404 on /Items/Latest and 200 on legacy /Users/{id}/Items/Latest -> succeeds ([]).
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            box.set(.primary404Legacy200)
            let diag = VeleDiagnostics()
            let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "dev-1", diagnostics: diag)
            let controller = VeleHomeController(cache: cache)
            _ = controller.activate(session: session, source: client)
            await controller.waitForCurrentRefresh()

            let snap = controller.currentSnapshot()
            XCTAssertEqual(snap.refreshFailures, [])
            XCTAssertEqual(
                snap.rows.first(where: { $0.id == "latest-lib-cur" })?.items.map(\.id),
                ["cur-1"]
            )
        }

        // 3. 200 with a damaged JSON body -> fails as ["latest-0"] and records -1 in diagnostics.
        do {
            let (cache, root) = makeTempCache()
            defer { try? FileManager.default.removeItem(at: root) }

            box.set(.damaged200)
            let diag = VeleDiagnostics()
            let client = VeleClient(baseURL: server.baseURL, session: session, deviceId: "dev-1", diagnostics: diag)
            let controller = VeleHomeController(cache: cache)
            _ = controller.activate(session: session, source: client)
            await controller.waitForCurrentRefresh()

            let snap = controller.currentSnapshot()
            XCTAssertEqual(snap.refreshFailures, ["latest-0"])
            let latestRecords = diag.snapshot().endpoints.filter { $0.name == "latest" }
            XCTAssertEqual(latestRecords.map(\.status), [-1])
        }
    }
}

// MARK: - Deterministic Async Test Helpers

private actor AsyncGate<Value: Sendable> {
    private var result: Result<Value, Error>?
    private var waiters: [CheckedContinuation<Value, Error>] = []
    private var waitingObservers: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var hasWaiter = false

    func wait() async throws -> Value {
        if let result {
            return try result.get()
        }
        hasWaiter = true
        let observers = waitingObservers
        waitingObservers.removeAll()
        for obs in observers.values { obs.resume() }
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

    func pendingObserverCount() -> Int {
        waitingObservers.count
    }

    func waitUntilWaiting(
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        onWaitStarted: (@Sendable () -> Void)? = nil
    ) async throws {
        if hasWaiter { return }
        try Task.checkCancellation()
        let observerId = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.awaitWaiter(id: observerId, onWaitStarted: onWaitStarted)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                let error = NSError(domain: "HomeLoaderTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for stub request to start"
                ])
                await self.failWaitingObserver(id: observerId, error: error)
                throw error
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func awaitWaiter(
        id: UUID,
        onWaitStarted: (@Sendable () -> Void)?
    ) async throws {
        try await withTaskCancellationHandler {
            try await self.registerWaitingObserver(id: id, onWaitStarted: onWaitStarted)
        } onCancel: {
            Task {
                await self.failWaitingObserver(id: id, error: CancellationError())
            }
        }
    }

    private func registerWaitingObserver(
        id: UUID,
        onWaitStarted: (@Sendable () -> Void)?
    ) async throws {
        if hasWaiter { return }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if hasWaiter {
                cont.resume()
            } else if Task.isCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                waitingObservers[id] = cont
                onWaitStarted?()
            }
        }
    }

    private func failWaitingObserver(id: UUID, error: Error) {
        if let cont = waitingObservers.removeValue(forKey: id) {
            cont.resume(throwing: error)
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

private actor ConcurrencyTracker {
    private var current = 0
    private var maxSeen = 0

    func enter() {
        current += 1
        if current > maxSeen {
            maxSeen = current
        }
    }

    func leave() {
        current = max(0, current - 1)
    }

    func peak() -> Int { maxSeen }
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

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool {
        lock.withLock { flag }
    }

    func set() {
        lock.withLock { flag = true }
    }
}

private actor SnapshotBuffer {
    private struct CountWaiter {
        let id: UUID
        let generation: UInt64
        let targetCount: Int
        let continuation: CheckedContinuation<[VeleHomeSnapshot], Error>
    }

    private var snapshots: [VeleHomeSnapshot] = []
    private var waiters: [(UUID, @Sendable (VeleHomeSnapshot) -> Bool, CheckedContinuation<VeleHomeSnapshot, Error>)] = []
    private var countWaiters: [CountWaiter] = []

    private func deliveryCount(for generation: UInt64) -> Int {
        snapshots.reduce(into: 0) { count, s in
            if s.generation == generation { count += 1 }
        }
    }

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

        var remainingCount: [CountWaiter] = []
        for entry in countWaiters {
            if deliveryCount(for: entry.generation) >= entry.targetCount {
                entry.continuation.resume(returning: snapshots)
            } else {
                remainingCount.append(entry)
            }
        }
        countWaiters = remainingCount
    }

    func all() -> [VeleHomeSnapshot] { snapshots }

    func waitForDeliveryCount(
        generation: UInt64,
        targetCount: Int,
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        onWaitStarted: (@Sendable () -> Void)? = nil
    ) async throws -> [VeleHomeSnapshot] {
        if deliveryCount(for: generation) >= targetCount {
            return snapshots
        }
        let waiterId = UUID()
        return try await withThrowingTaskGroup(of: [VeleHomeSnapshot].self) { group in
            group.addTask {
                try await self.registerCountWaiter(
                    id: waiterId,
                    generation: generation,
                    targetCount: targetCount,
                    onWaitStarted: onWaitStarted
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                let error = await self.failCountWaiterOnTimeout(
                    id: waiterId,
                    generation: generation,
                    targetCount: targetCount
                )
                throw error
            }
            guard let first = try await group.next() else {
                throw NSError(domain: "HomeLoaderTests", code: 6)
            }
            group.cancelAll()
            return first
        }
    }

    private func registerCountWaiter(
        id: UUID,
        generation: UInt64,
        targetCount: Int,
        onWaitStarted: (@Sendable () -> Void)?
    ) async throws -> [VeleHomeSnapshot] {
        try await withTaskCancellationHandler {
            try await self.registerCountWaiterInner(
                id: id,
                generation: generation,
                targetCount: targetCount,
                onWaitStarted: onWaitStarted
            )
        } onCancel: {
            Task {
                await self.failCountWaiter(id: id, error: CancellationError())
            }
        }
    }

    private func registerCountWaiterInner(
        id: UUID,
        generation: UInt64,
        targetCount: Int,
        onWaitStarted: (@Sendable () -> Void)?
    ) async throws -> [VeleHomeSnapshot] {
        try Task.checkCancellation()
        if deliveryCount(for: generation) >= targetCount {
            return snapshots
        }
        return try await withCheckedThrowingContinuation { cont in
            if Task.isCancelled {
                cont.resume(throwing: CancellationError())
                return
            }
            if deliveryCount(for: generation) >= targetCount {
                cont.resume(returning: snapshots)
            } else {
                countWaiters.append(CountWaiter(
                    id: id,
                    generation: generation,
                    targetCount: targetCount,
                    continuation: cont
                ))
                onWaitStarted?()
            }
        }
    }

    private func failCountWaiterOnTimeout(
        id: UUID,
        generation: UInt64,
        targetCount: Int
    ) -> NSError {
        let received = deliveryCount(for: generation)
        let error = NSError(domain: "HomeLoaderTests", code: 5, userInfo: [
            NSLocalizedDescriptionKey: "Timed out waiting for \(targetCount) VeleHomeSnapshot deliveries for generation \(generation) (received \(received))"
        ])
        failCountWaiter(id: id, error: error)
        return error
    }

    private func failCountWaiter(id: UUID, error: Error) {
        if let idx = countWaiters.firstIndex(where: { $0.id == id }) {
            let entry = countWaiters.remove(at: idx)
            entry.continuation.resume(throwing: error)
        }
    }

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

    init(
        stream: AsyncStream<VeleHomeSnapshot>,
        beforeAppend: (@Sendable () async -> Void)? = nil
    ) {
        let buffer = self.buffer
        self.task = Task {
            for await snap in stream {
                if let beforeAppend {
                    await beforeAppend()
                }
                await buffer.append(snap)
            }
        }
    }

    func waitForFirst(
        matching predicate: @escaping @Sendable (VeleHomeSnapshot) -> Bool
    ) async throws -> VeleHomeSnapshot {
        try await buffer.waitForFirst(matching: predicate)
    }

    func waitForDeliveryCount(
        generation: UInt64,
        targetCount: Int,
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        onWaitStarted: (@Sendable () -> Void)? = nil
    ) async throws -> [VeleHomeSnapshot] {
        try await buffer.waitForDeliveryCount(
            generation: generation,
            targetCount: targetCount,
            timeoutNanoseconds: timeoutNanoseconds,
            onWaitStarted: onWaitStarted
        )
    }

    func allSnapshots() async -> [VeleHomeSnapshot] {
        await buffer.all()
    }

    func stop() {
        task.cancel()
    }
}
