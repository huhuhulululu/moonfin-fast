import Foundation
import XCTest
@testable import VeleCore

final class ServerScopeTests: XCTestCase {

  private func makeSuite() -> (UserDefaults, String) {
    let name = "vele.server-scope.tests.\(UUID().uuidString)"
    guard let suite = UserDefaults(suiteName: name) else {
      XCTFail("failed to create UserDefaults suite")
      return (.standard, name)
    }
    suite.removePersistentDomain(forName: name)
    return (suite, name)
  }

  private func makeTempCache() -> (VeleCache, URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("vele-server-scope-\(UUID().uuidString)", isDirectory: true)
    return (VeleCache(root: root), root)
  }

  private func makeSession(
    serverId: String,
    userId: String,
    serverURL: String,
    token: String = "tok-placeholder"
  ) -> VeleSession {
    VeleSession(
      serverURL: serverURL,
      serverName: "Placeholder \(serverId)",
      serverId: serverId,
      userId: userId,
      userName: "User \(userId)",
      token: token
    )
  }

  private func resumeRow(itemId: String, positionTicks: Int64) -> VeleHomeRow {
    VeleHomeRow(
      id: "resume",
      title: "继续观看",
      items: [
        VeleItem(
          id: itemId,
          name: "Item \(itemId)",
          type: "Movie",
          positionTicks: positionTicks
        )
      ]
    )
  }

  private func homeCacheFileName(for session: VeleSession, cacheRoot: URL) -> String? {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot.path)) ?? []
    let key = veleHash("\(session.serverURL)\u{1F}\(session.serverId)\u{1F}\(session.userId)")
    let expected = "home_\(key).json"
    return entries.contains(expected) ? expected : nil
  }

  // MARK: - Scope identity

  func testScopeDiffersWhenOriginOrServerIdChangesForSameUserId() {
    let sharedUser = "user-shared"
    let sessionA = makeSession(
      serverId: "srv-alpha",
      userId: sharedUser,
      serverURL: "http://127.0.0.1:8001/"
    )
    let sessionB = makeSession(
      serverId: "srv-beta",
      userId: sharedUser,
      serverURL: "http://127.0.0.1:8002/"
    )
    let scopeA = VeleServerScope(session: sessionA)
    let scopeB = VeleServerScope(session: sessionB)
    XCTAssertNotEqual(scopeA, scopeB)
    XCTAssertEqual(scopeA.userId, scopeB.userId)

    let sessionSameOriginDifferentId = makeSession(
      serverId: "srv-gamma",
      userId: sharedUser,
      serverURL: "http://127.0.0.1:8001"
    )
    XCTAssertNotEqual(scopeA, VeleServerScope(session: sessionSameOriginDifferentId))
  }

  // MARK: - Isolated home cache per scope (same userId, different servers)

  func testSameItemIdDifferentTicksPerScopeSameUserId() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let userId = "user-shared"
    let itemId = "item-shared"
    let sessionA = makeSession(serverId: "srv-a", userId: userId, serverURL: "http://127.0.0.1:9001/")
    let sessionB = makeSession(serverId: "srv-b", userId: userId, serverURL: "http://127.0.0.1:9002/")

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.configure(sessionA)
    catalog.configure(sessionB)

    let ticksA: Int64 = 1_111_111_111
    let ticksB: Int64 = 2_222_222_222
    cache.saveHome([resumeRow(itemId: itemId, positionTicks: ticksA)], session: sessionA)
    cache.saveLibraries(
      [VeleItem(id: "lib-a", name: "Lib A", type: "CollectionFolder")],
      session: sessionA
    )
    cache.saveHome([resumeRow(itemId: itemId, positionTicks: ticksB)], session: sessionB)
    cache.saveLibraries(
      [VeleItem(id: "lib-b", name: "Lib B", type: "CollectionFolder")],
      session: sessionB
    )

    let loadedA = cache.loadHome(session: sessionA)?.first?.items.first
    let loadedB = cache.loadHome(session: sessionB)?.first?.items.first
    XCTAssertEqual(loadedA?.id, itemId)
    XCTAssertEqual(loadedB?.id, itemId)
    XCTAssertEqual(loadedA?.positionTicks, ticksA)
    XCTAssertEqual(loadedB?.positionTicks, ticksB)
    XCTAssertNotEqual(loadedA?.positionTicks, loadedB?.positionTicks)

    _ = catalog.activate(VeleServerScope(session: sessionA))
    let activeTicksA = cache.loadHome(session: try XCTUnwrap(catalog.activeSession))?.first?.items.first?.positionTicks
    XCTAssertEqual(activeTicksA, ticksA)

    _ = catalog.activate(VeleServerScope(session: sessionB))
    let activeTicksB = cache.loadHome(session: try XCTUnwrap(catalog.activeSession))?.first?.items.first?.positionTicks
    XCTAssertEqual(activeTicksB, ticksB)
  }

  // MARK: - Different userIds

  func testSameItemIdDifferentTicksPerScopeDifferentUserIds() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let itemId = "item-cross-user"
    let sessionA = makeSession(serverId: "srv-x", userId: "user-a", serverURL: "http://127.0.0.1:9101/")
    let sessionB = makeSession(serverId: "srv-x", userId: "user-b", serverURL: "http://127.0.0.1:9101/")

    XCTAssertNotEqual(VeleServerScope(session: sessionA), VeleServerScope(session: sessionB))

    cache.saveHome([resumeRow(itemId: itemId, positionTicks: 100)], session: sessionA)
    cache.saveHome([resumeRow(itemId: itemId, positionTicks: 200)], session: sessionB)

    XCTAssertEqual(cache.loadHome(session: sessionA)?.first?.items.first?.positionTicks, 100)
    XCTAssertEqual(cache.loadHome(session: sessionB)?.first?.items.first?.positionTicks, 200)
  }

  // MARK: - Persistence across new catalog instances

  func testRestoreConfiguredListAndActiveScopeFromSuite() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionA = makeSession(serverId: "srv-persist-a", userId: "user-1", serverURL: "http://127.0.0.1:9201/")
    let sessionB = makeSession(serverId: "srv-persist-b", userId: "user-2", serverURL: "http://127.0.0.1:9202/")

    let catalog1 = VeleServerCatalog(defaults: suite, cache: cache)
    catalog1.configure(sessionA)
    catalog1.configure(sessionB)
    XCTAssertTrue(catalog1.activate(VeleServerScope(session: sessionB)))

    let catalog2 = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertEqual(Set(catalog2.configuredScopes), Set([VeleServerScope(session: sessionA), VeleServerScope(session: sessionB)]))
    XCTAssertEqual(catalog2.activeScope, VeleServerScope(session: sessionB))
    XCTAssertEqual(catalog2.activeSession?.userId, "user-2")
    XCTAssertEqual(catalog2.session(for: VeleServerScope(session: sessionA))?.serverId, "srv-persist-a")
  }

  func testNewCacheAndCatalogHitSameScopeData() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let session = makeSession(serverId: "srv-hit", userId: "user-hit", serverURL: "http://127.0.0.1:9301/")
    let ticks: Int64 = 9_876_543_210

    let catalog1 = VeleServerCatalog(defaults: suite, cache: cache)
    catalog1.activate(session: session)
    cache.saveHome([resumeRow(itemId: "item-hit", positionTicks: ticks)], session: session)
    cache.saveLibraries([VeleItem(id: "lib-hit", name: "Lib", type: "CollectionFolder")], session: session)

    let catalog2 = VeleServerCatalog(defaults: suite, cache: VeleCache(root: root))
    XCTAssertEqual(catalog2.activeScope, VeleServerScope(session: session))
    let loadedTicks = cache.loadHome(session: try XCTUnwrap(catalog2.activeSession))?.first?.items.first?.positionTicks
    XCTAssertEqual(loadedTicks, ticks)
    XCTAssertEqual(cache.loadLibraries(session: session)?.map(\.id), ["lib-hit"])
  }

  // MARK: - Scope switch must not delete cache files

  func testSwitchingActiveScopeDoesNotRemoveCacheFiles() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionA = makeSession(serverId: "srv-sw-a", userId: "user-sw", serverURL: "http://127.0.0.1:9401/")
    let sessionB = makeSession(serverId: "srv-sw-b", userId: "user-sw", serverURL: "http://127.0.0.1:9402/")

    cache.saveHome([resumeRow(itemId: "item-a", positionTicks: 11)], session: sessionA)
    cache.saveHome([resumeRow(itemId: "item-b", positionTicks: 22)], session: sessionB)

    let fileA = try XCTUnwrap(homeCacheFileName(for: sessionA, cacheRoot: root))
    let fileB = try XCTUnwrap(homeCacheFileName(for: sessionB, cacheRoot: root))

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.configure(sessionA)
    catalog.configure(sessionB)

    XCTAssertTrue(catalog.activate(VeleServerScope(session: sessionA)))
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(fileA).path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(fileB).path))

    XCTAssertTrue(catalog.activate(VeleServerScope(session: sessionB)))
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(fileA).path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(fileB).path))

    XCTAssertEqual(cache.loadHome(session: sessionA)?.first?.items.first?.positionTicks, 11)
    XCTAssertEqual(cache.loadHome(session: sessionB)?.first?.items.first?.positionTicks, 22)
  }

  // MARK: - Logout

  func testLogoutClearsActiveSessionAndOnlyActiveScopeCache() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionA = makeSession(serverId: "srv-lo-a", userId: "user-lo", serverURL: "http://127.0.0.1:9501/")
    let sessionB = makeSession(serverId: "srv-lo-b", userId: "user-lo", serverURL: "http://127.0.0.1:9502/")

    cache.saveHome([resumeRow(itemId: "item-lo-a", positionTicks: 1)], session: sessionA)
    cache.saveLibraries([VeleItem(id: "lib-lo-a", name: "A", type: "CollectionFolder")], session: sessionA)
    cache.saveHome([resumeRow(itemId: "item-lo-b", positionTicks: 2)], session: sessionB)
    cache.saveLibraries([VeleItem(id: "lib-lo-b", name: "B", type: "CollectionFolder")], session: sessionB)

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.configure(sessionA)
    catalog.configure(sessionB)
    XCTAssertTrue(catalog.activate(VeleServerScope(session: sessionA)))

    catalog.logout()

    XCTAssertNil(catalog.activeScope)
    XCTAssertNil(catalog.activeSession)
    XCTAssertNil(cache.loadHome(session: sessionA))
    XCTAssertNil(cache.loadLibraries(session: sessionA))
    XCTAssertEqual(cache.loadHome(session: sessionB)?.first?.items.first?.id, "item-lo-b")
    XCTAssertEqual(cache.loadLibraries(session: sessionB)?.map(\.id), ["lib-lo-b"])

    // Configured list remains after logout.
    XCTAssertEqual(Set(catalog.configuredScopes), Set([VeleServerScope(session: sessionA), VeleServerScope(session: sessionB)]))
  }

  func testLogoutWithNoActiveScopeIsNoOp() {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, _) = makeTempCache()

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.logout()
    XCTAssertNil(catalog.activeScope)
    XCTAssertNil(catalog.activeSession)
  }
}