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

    let reopenedCache = VeleCache(root: root)
    let catalog2 = VeleServerCatalog(defaults: suite, cache: reopenedCache)
    XCTAssertEqual(catalog2.activeScope, VeleServerScope(session: session))
    let restored = try XCTUnwrap(catalog2.activeSession)
    XCTAssertEqual(reopenedCache.loadHome(session: restored)?.first?.items.first?.positionTicks, ticks)
    XCTAssertEqual(reopenedCache.loadLibraries(session: restored)?.map(\.id), ["lib-hit"])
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

  // MARK: - Equivalent spellings of one origin

  /// Two spellings of one loopback origin, passed through `veleNormalizeBase` as at login.
  private func makeEquivalentSessions(userId: String = "user-eq") throws -> (VeleSession, VeleSession) {
    let explicitPort = veleNormalizeBase(try XCTUnwrap(URL(string: "HTTP://127.0.0.1:80/")))
    let noPort = veleNormalizeBase(try XCTUnwrap(URL(string: "http://127.0.0.1")))
    XCTAssertNotEqual(explicitPort, noPort)
    let first = makeSession(serverId: "srv-eq", userId: userId, serverURL: explicitPort, token: "tok-1")
    let second = makeSession(serverId: "srv-eq", userId: userId, serverURL: noPort, token: "tok-2")
    XCTAssertEqual(VeleServerScope(session: first), VeleServerScope(session: second))
    return (first, second)
  }

  func testEquivalentOriginReusesCacheAndLogoutLeavesNoFiles() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }
    let (first, second) = try makeEquivalentSessions()

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.activate(session: first)
    let firstActive = try XCTUnwrap(catalog.activeSession)
    cache.saveHome([resumeRow(itemId: "item-eq", positionTicks: 77)], session: firstActive)
    cache.saveLibraries([VeleItem(id: "lib-eq", name: "Lib", type: "CollectionFolder")], session: firstActive)

    catalog.activate(session: second)
    XCTAssertEqual(catalog.configuredScopes.count, 1)
    let secondActive = try XCTUnwrap(catalog.activeSession)
    XCTAssertEqual(secondActive.token, "tok-2")
    XCTAssertEqual(cache.loadHome(session: secondActive)?.first?.items.first?.positionTicks, 77)
    XCTAssertEqual(cache.loadLibraries(session: secondActive)?.map(\.id), ["lib-eq"])

    let reopened = VeleServerCatalog(defaults: suite, cache: VeleCache(root: root))
    XCTAssertEqual(reopened.activeSession, secondActive)

    reopened.logout()
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
  }

  func testLogoutAfterReopenClearsFilesWrittenUnderEitherSpelling() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }
    let (first, second) = try makeEquivalentSessions()
    let (otherFirst, otherSecond) = try makeEquivalentSessions(userId: "user-eq-other")

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    for session in [first, second, otherFirst, otherSecond] {
      catalog.configure(session)
      cache.saveHome([resumeRow(itemId: "item-raw", positionTicks: 5)], session: session)
      cache.saveLibraries([VeleItem(id: "lib-raw", name: "Lib", type: "CollectionFolder")], session: session)
    }

    let reopened = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertTrue(reopened.activate(VeleServerScope(session: first)))
    reopened.logout()
    for session in [first, second] {
      XCTAssertNil(cache.loadHome(session: session))
      XCTAssertNil(cache.loadLibraries(session: session))
    }
    for session in [otherFirst, otherSecond] {
      XCTAssertNotNil(cache.loadHome(session: session))
      XCTAssertNotNil(cache.loadLibraries(session: session))
    }

    XCTAssertTrue(reopened.activate(VeleServerScope(session: otherFirst)))
    reopened.logout()
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
  }

  // MARK: - Stored credentials

  func testLogoutDropsStoredTokenAndRequiresNewLogin() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let session = makeSession(
      serverId: "srv-cred", userId: "user-cred", serverURL: "http://127.0.0.1:9601", token: "tok-secret")
    let other = makeSession(
      serverId: "srv-cred-other", userId: "user-cred", serverURL: "http://127.0.0.1:9602", token: "tok-other")
    let scope = VeleServerScope(session: session)

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.configure(other)
    catalog.activate(session: session)
    catalog.logout()

    let stored = try XCTUnwrap(suite.data(forKey: veleServerCatalogSessionsKey))
    XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("tok-secret"))

    let reopened = VeleServerCatalog(defaults: suite, cache: cache)
    for current in [catalog, reopened] {
      XCTAssertEqual(current.session(for: scope)?.token, "")
      XCTAssertFalse(current.activate(scope))
      XCTAssertNil(current.activeScope)
      XCTAssertNil(current.activeSession)
      XCTAssertEqual(current.session(for: VeleServerScope(session: other))?.token, "tok-other")
    }

    reopened.activate(session: session)
    XCTAssertEqual(reopened.activeSession, session)
  }

  func testConfigureActiveScopeUpdatesActiveSession() {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    var session = makeSession(
      serverId: "srv-re", userId: "user-re", serverURL: "http://127.0.0.1:9701", token: "tok-1")
    let other = makeSession(serverId: "srv-re-other", userId: "user-re", serverURL: "http://127.0.0.1:9702")

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.activate(session: session)
    session.token = "tok-2"
    catalog.configure(session)
    XCTAssertEqual(catalog.activeSession?.token, "tok-2")
    XCTAssertEqual(VeleServerCatalog(defaults: suite, cache: cache).activeSession, catalog.activeSession)

    catalog.configure(other)
    XCTAssertEqual(catalog.activeScope, VeleServerScope(session: session))
  }

  // MARK: - Catalogs sharing a suite

  private func makeCatalogs() throws -> (VeleServerCatalog, VeleServerCatalog, UserDefaults) {
    let (suite, name) = makeSuite()
    let (cache, root) = makeTempCache()
    addTeardownBlock {
      UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    let secondHandle = try XCTUnwrap(UserDefaults(suiteName: name))
    return (VeleServerCatalog(defaults: suite, cache: cache),
            VeleServerCatalog(defaults: secondHandle, cache: cache), suite)
  }

  private func sample(_ index: Int) -> VeleSession {
    makeSession(serverId: "srv-placeholder", userId: "user-placeholder",
                serverURL: "http://127.0.0.1:\(9800 + index)", token: "tok-placeholder-\(index)")
  }

  private func storedSessions(in suite: UserDefaults) -> [VeleSession] {
    suite.dictionaryRepresentation().compactMap { key, value in
      guard key.hasPrefix(veleServerCatalogSessionsKey), let data = value as? Data else { return nil }
      return try? JSONDecoder().decode(VeleSession.self, from: data)
    }
  }

  func testIndependentWritesAreVisibleToBothCatalogsAndAfterReopen() throws {
    let (first, second, suite) = try makeCatalogs()
    let a = sample(1), b = sample(2)
    first.configure(b)
    second.configure(a)

    let stored = storedSessions(in: suite)
    XCTAssertEqual(stored.sorted { $0.serverURL < $1.serverURL }, [a, b])
    for catalog in [first, second, VeleServerCatalog(defaults: suite, cache: first.cache)] {
      XCTAssertEqual(catalog.configuredScopes, [a, b].map(VeleServerScope.init(session:)))
      XCTAssertEqual(catalog.session(for: VeleServerScope(session: a)), a)
      XCTAssertEqual(catalog.session(for: VeleServerScope(session: b)), b)
      XCTAssertNil(catalog.activeScope)
    }
  }

  func testConcurrentConfigurationKeepsEverySession() throws {
    let (first, second, suite) = try makeCatalogs()
    let writers = [first, second]
    let sessions = (0..<32).map(sample)
    DispatchQueue.concurrentPerform(iterations: sessions.count) { index in
      writers[index % writers.count].configure(sessions[index])
    }
    let scopes = sessions.map(VeleServerScope.init(session:))
    for catalog in writers + [VeleServerCatalog(defaults: suite, cache: first.cache)] {
      XCTAssertEqual(catalog.configuredScopes, scopes)
      XCTAssertEqual(scopes.compactMap { catalog.session(for: $0) }, sessions)
    }
  }

  func testLatestActivationAndTokenChangesAreVisibleAcrossCatalogs() throws {
    let (first, second, _) = try makeCatalogs()
    var a = sample(1)
    var b = sample(2)
    first.activate(session: a)
    second.configure(b)
    XCTAssertEqual(second.activeSession, a)
    XCTAssertTrue(second.activate(VeleServerScope(session: b)))
    XCTAssertEqual(first.activeScope, VeleServerScope(session: b))
    a.token = ""
    first.configure(a)
    XCTAssertEqual(second.activeSession, b)
    b.token = "tok-updated"
    first.configure(b)
    XCTAssertEqual(second.activeSession, b)
    b.token = ""
    second.configure(b)
    XCTAssertNil(first.activeScope)
    XCTAssertNil(first.activeSession)
    first.configure(sample(2))
    XCTAssertNil(second.activeScope)
  }

  func testOlderCatalogCannotRestoreLoggedOutSession() throws {
    let (first, _, suite) = try makeCatalogs()
    let a = sample(1), b = sample(2)
    let scope = VeleServerScope(session: a)
    first.activate(session: a)
    let older = VeleServerCatalog(defaults: suite, cache: first.cache)
    XCTAssertEqual(older.activeSession, a)
    first.logout()
    older.configure(b)
    XCTAssertFalse(older.activate(scope))
    let loggedOut = storedSessions(in: suite).first { VeleServerScope(session: $0) == scope }
    XCTAssertEqual(loggedOut?.token, "")
    for catalog in [first, older, VeleServerCatalog(defaults: suite, cache: first.cache)] {
      XCTAssertEqual(catalog.session(for: scope)?.token, "")
      XCTAssertNil(catalog.activeScope)
      XCTAssertNil(catalog.activeSession)
    }
    older.activate(session: b)
    XCTAssertFalse(first.activate(scope))
    XCTAssertEqual(first.activeSession, b)
    first.logout()
    XCTAssertEqual(older.session(for: VeleServerScope(session: b))?.token, "")
    older.activate(session: a)
    XCTAssertEqual(first.activeSession, a)
  }

  func testLogoutKeepsOtherOriginsWithIdenticalIdsIncludingPortOnlyDifference() throws {
    let (first, second, suite) = try makeCatalogs()
    let a = sample(1), otherPort = sample(2)
    var otherPath = a
    otherPath.serverURL += "/other"
    let cache = first.cache
    for session in [a, otherPort, otherPath] {
      second.configure(session)
      cache.saveHome([resumeRow(itemId: "item", positionTicks: 7)], session: session)
      cache.saveLibraries([VeleItem(id: "lib", name: "Lib", type: "CollectionFolder")], session: session)
    }
    XCTAssertTrue(first.activate(VeleServerScope(session: a)))
    second.logout()
    let reopened = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertEqual(reopened.session(for: VeleServerScope(session: a))?.token, "")
    XCTAssertNil(cache.loadHome(session: a))
    XCTAssertNil(cache.loadLibraries(session: a))
    for session in [otherPort, otherPath] {
      XCTAssertEqual(reopened.session(for: VeleServerScope(session: session)), session)
      XCTAssertEqual(cache.loadHome(session: session)?.first?.items.first?.positionTicks, 7)
      XCTAssertEqual(cache.loadLibraries(session: session)?.map(\.id), ["lib"])
    }
  }

  func testLogoutClearsSpellingsAddedByDifferentCatalogs() throws {
    let (first, second, suite) = try makeCatalogs()
    let (pinned, alias) = try makeEquivalentSessions()
    var another = alias
    another.serverURL += "/"
    // Equal Swift strings with distinct UTF-8 bytes produce different cache files.
    var composed = alias, decomposed = alias
    composed.serverURL += "#\u{e9}"
    decomposed.serverURL += "#e\u{301}"
    first.activate(session: pinned)
    second.configure(alias)
    first.configure(another)
    second.configure(composed)
    first.configure(decomposed)
    XCTAssertEqual(second.activeSession?.serverURL, pinned.serverURL)
    let cache = first.cache
    let spellings = [pinned, alias, another, composed, decomposed]
    for session in spellings {
      cache.saveHome([resumeRow(itemId: "item", positionTicks: 1)], session: session)
      XCTAssertNotNil(cache.loadHome(session: session))
    }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.root.path).count, spellings.count)
    VeleServerCatalog(defaults: suite, cache: cache).logout()
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.root.path), [])
  }

  // MARK: - Legacy session import

  func testLegacyImportIsOncePerSuiteAndCannotUndoLogout() throws {
    let (first, second, suite) = try makeCatalogs()
    let a = sample(1), b = sample(2)
    let data = try JSONEncoder().encode(a)
    first.importLegacySession(data)
    XCTAssertEqual(second.activeSession, a)
    second.importLegacySession(try JSONEncoder().encode(b))
    XCTAssertEqual(first.configuredScopes, [VeleServerScope(session: a)])
    XCTAssertEqual(first.activeSession, a)

    second.logout()
    let reopened = VeleServerCatalog(defaults: suite, cache: first.cache)
    reopened.importLegacySession(try JSONEncoder().encode(b))
    reopened.importLegacySession(data)
    XCTAssertEqual(reopened.configuredScopes, [VeleServerScope(session: a)])
    XCTAssertNil(reopened.activeScope)
    XCTAssertEqual(reopened.session(for: VeleServerScope(session: a))?.token, "")

    let (independent, _, _) = try makeCatalogs()
    independent.importLegacySession(data)
    XCTAssertEqual(independent.activeSession, a)
    XCTAssertNil(first.activeSession)
  }

  func testMissingDamagedAndTokenlessLegacyDataAllowLaterImport() throws {
    let (first, second, _) = try makeCatalogs()
    var tokenless = sample(1)
    tokenless.token = ""
    first.importLegacySession(nil)
    first.importLegacySession(Data([0xff]))
    first.importLegacySession(try JSONEncoder().encode(tokenless))
    XCTAssertTrue(second.configuredScopes.isEmpty)
    XCTAssertNil(second.activeScope)
    second.importLegacySession(try JSONEncoder().encode(sample(2)))
    XCTAssertEqual(first.activeSession, sample(2))
  }

  func testLegacyImportPreservesStoredSessionAndCurrentActivation() throws {
    let (first, second, _) = try makeCatalogs()
    let (stored, legacy) = try makeEquivalentSessions()
    first.configure(stored)
    second.importLegacySession(try JSONEncoder().encode(legacy))
    XCTAssertEqual(first.activeSession, stored)
    XCTAssertEqual(second.session(for: VeleServerScope(session: legacy)), stored)
    first.importLegacySession(try JSONEncoder().encode(sample(1)))
    XCTAssertEqual(first.configuredScopes.count, 1)

    let (other, importer, _) = try makeCatalogs()
    other.activate(session: sample(1))
    importer.importLegacySession(try JSONEncoder().encode(legacy))
    XCTAssertEqual(other.activeSession, sample(1))
    XCTAssertEqual(other.session(for: VeleServerScope(session: legacy)), legacy)
  }

  func testFirstLegacyImportRespectsEarlierLogoutAndCountsAsConsumed() throws {
    let (first, second, _) = try makeCatalogs()
    let a = sample(1)
    first.activate(session: a)
    first.logout()
    second.importLegacySession(try JSONEncoder().encode(a))
    first.importLegacySession(try JSONEncoder().encode(sample(2)))
    XCTAssertEqual(first.configuredScopes, [VeleServerScope(session: a)])
    XCTAssertEqual(first.session(for: VeleServerScope(session: a))?.token, "")
    XCTAssertNil(second.activeSession)
  }

  func testConcurrentLegacyImportsOnlyAcceptOneSession() throws {
    let (first, second, _) = try makeCatalogs()
    let writers = [first, second]
    let inputs = try (0..<16).map { try JSONEncoder().encode(sample($0)) }
    DispatchQueue.concurrentPerform(iterations: inputs.count) { index in
      writers[index % writers.count].importLegacySession(inputs[index])
    }
    let imported = try XCTUnwrap(first.activeSession)
    XCTAssertEqual(second.configuredScopes, [VeleServerScope(session: imported)])
    XCTAssertEqual(second.activeSession, imported)
  }

  // MARK: - Server address hygiene (credentials and query stripped)

  private let syntheticSecret = "synth-pass-value"
  private let syntheticQueryKey = "synth-access-key"

  private func suiteRepresentation(_ suite: UserDefaults) -> String {
    suite.dictionaryRepresentation()
      .compactMap { key, value -> String? in
        if let data = value as? Data, let text = String(data: data, encoding: .utf8) {
          return "\(key)=\(text)"
        }
        if let text = value as? String { return "\(key)=\(text)" }
        return nil
      }
      .joined(separator: "\n")
  }

  private func assertSuiteExcludesSecrets(_ suite: UserDefaults, file: StaticString = #file, line: UInt = #line) {
    let blob = suiteRepresentation(suite)
    XCTAssertFalse(blob.contains(syntheticSecret), file: file, line: line)
    XCTAssertFalse(blob.contains(syntheticQueryKey), file: file, line: line)
  }

  private func credentialURL(
    hostPort: String,
    user: String? = nil,
    password: String? = nil,
    queryValue: String? = nil
  ) -> (dirty: String, clean: String) {
    var dirty = "http://"
    if let user {
      dirty += user
      if let password {
        dirty += ":\(password)"
      }
      dirty += "@"
    }
    dirty += hostPort
    let cleanBase = "http://\(hostPort)"
    if let queryValue {
      dirty += "?\(syntheticQueryKey)=\(queryValue)"
    }
    return (dirty, cleanBase)
  }

  private func assertReturnedSessionIsClean(
    _ catalog: VeleServerCatalog,
    scope: VeleServerScope,
    expectedCleanURL: String,
    file: StaticString = #file,
    line: UInt = #line
  ) {
    let returned = catalog.session(for: scope)
    XCTAssertEqual(returned?.serverURL, expectedCleanURL, file: file, line: line)
    if let active = catalog.activeSession, catalog.activeScope == scope {
      XCTAssertEqual(active.serverURL, expectedCleanURL, file: file, line: line)
    }
  }

  func testConfigureStripsCredentialsAndQueryFromStoredSuite() throws {
    let cases: [(String, String)] = [
      credentialURL(hostPort: "127.0.0.1:7701/", user: "u", password: syntheticSecret),
      credentialURL(hostPort: "127.0.0.1:7702/", user: "only-user"),
      credentialURL(hostPort: "127.0.0.1:7703/", queryValue: syntheticQueryKey),
      credentialURL(hostPort: "127.0.0.1:7704/", user: "u", password: syntheticSecret, queryValue: syntheticQueryKey),
    ]

    for (index, pair) in cases.enumerated() {
      let (suite, suiteName) = makeSuite()
      defer { suite.removePersistentDomain(forName: suiteName) }
      let (cache, root) = makeTempCache()
      defer { try? FileManager.default.removeItem(at: root) }

      let session = makeSession(
        serverId: "srv-strip-\(index)",
        userId: "user-strip",
        serverURL: pair.0,
        token: "tok-strip"
      )
      let catalog = VeleServerCatalog(defaults: suite, cache: cache)
      catalog.configure(session)

      assertSuiteExcludesSecrets(suite)
      let scope = VeleServerScope(session: session)
      assertReturnedSessionIsClean(catalog, scope: scope, expectedCleanURL: pair.1)
    }
  }

  func testActivateAndImportStripCredentialsFromSuite() throws {
    let (dirty, clean) = credentialURL(
      hostPort: "127.0.0.1:7710/",
      user: "u",
      password: syntheticSecret,
      queryValue: syntheticQueryKey
    )

    let (suiteActivate, nameActivate) = makeSuite()
    defer { suiteActivate.removePersistentDomain(forName: nameActivate) }
    let (cacheA, rootA) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: rootA) }
    let activateSession = makeSession(serverId: "srv-act-strip", userId: "user-act", serverURL: dirty)
    let catalogActivate = VeleServerCatalog(defaults: suiteActivate, cache: cacheA)
    catalogActivate.activate(session: activateSession)
    assertSuiteExcludesSecrets(suiteActivate)
    assertReturnedSessionIsClean(
      catalogActivate,
      scope: VeleServerScope(session: activateSession),
      expectedCleanURL: clean
    )

    let (suiteImport, nameImport) = makeSuite()
    defer { suiteImport.removePersistentDomain(forName: nameImport) }
    let (cacheB, rootB) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: rootB) }
    let importSession = makeSession(serverId: "srv-imp-strip", userId: "user-imp", serverURL: dirty)
    let catalogImport = VeleServerCatalog(defaults: suiteImport, cache: cacheB)
    catalogImport.importLegacySession(try JSONEncoder().encode(importSession))
    assertSuiteExcludesSecrets(suiteImport)
    assertReturnedSessionIsClean(
      catalogImport,
      scope: VeleServerScope(session: importSession),
      expectedCleanURL: clean
    )
  }

  func testLogoutThenCleanLoginDropsOldCredentialSpelling() throws {
    let (dirty, clean) = credentialURL(
      hostPort: "127.0.0.1:7720/",
      user: "u",
      password: syntheticSecret
    )
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    let scope = VeleServerScope(
      session: makeSession(serverId: "srv-relogin", userId: "user-relogin", serverURL: dirty)
    )
    catalog.activate(
      session: makeSession(serverId: "srv-relogin", userId: "user-relogin", serverURL: dirty, token: "tok-a")
    )
    catalog.logout()
    assertSuiteExcludesSecrets(suite)

    catalog.activate(
      session: makeSession(serverId: "srv-relogin", userId: "user-relogin", serverURL: clean, token: "tok-b")
    )
    assertSuiteExcludesSecrets(suite)
    assertReturnedSessionIsClean(catalog, scope: scope, expectedCleanURL: clean)
    XCTAssertEqual(catalog.activeSession?.token, "tok-b")
  }

  func testCleanLoginThenCredentialLoginKeepsCleanAddress() throws {
    let (dirty, clean) = credentialURL(
      hostPort: "127.0.0.1:7721/",
      user: "u",
      password: syntheticSecret
    )
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, _) = makeTempCache()

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    let scope = VeleServerScope(
      session: makeSession(serverId: "srv-order", userId: "user-order", serverURL: clean)
    )
    catalog.configure(
      makeSession(serverId: "srv-order", userId: "user-order", serverURL: clean, token: "tok-clean")
    )
    catalog.configure(
      makeSession(serverId: "srv-order", userId: "user-order", serverURL: dirty, token: "tok-dirty")
    )
    assertSuiteExcludesSecrets(suite)
    assertReturnedSessionIsClean(catalog, scope: scope, expectedCleanURL: clean)
    XCTAssertEqual(catalog.session(for: scope)?.token, "tok-dirty")
  }

  func testSuiteEntryWithEmbeddedPasswordIsReturnedAndWrittenClean() throws {
    let (dirty, clean) = credentialURL(
      hostPort: "127.0.0.1:7730/",
      user: "u",
      password: syntheticSecret
    )
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let session = makeSession(serverId: "srv-dirty-on-disk", userId: "user-dirty", serverURL: dirty, token: "tok-x")
    let scope = VeleServerScope(session: session)
    suite.set(try JSONEncoder().encode(session), forKey: catalogSessionKey(for: scope))

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    assertReturnedSessionIsClean(catalog, scope: scope, expectedCleanURL: clean)
    XCTAssertTrue(suiteRepresentation(suite).contains(syntheticSecret))

    catalog.configure(
      makeSession(serverId: "srv-dirty-on-disk", userId: "user-dirty", serverURL: clean, token: "tok-y")
    )
    assertSuiteExcludesSecrets(suite)
    XCTAssertEqual(catalog.session(for: scope)?.token, "tok-y")

    let reopened = VeleServerCatalog(defaults: suite, cache: cache)
    reopened.activate(scope)
    reopened.logout()
    assertSuiteExcludesSecrets(suite)
    XCTAssertEqual(reopened.session(for: scope)?.serverURL, clean)
    XCTAssertEqual(reopened.session(for: scope)?.token, "")
  }

  func testConfigureClearsCacheFilesForCredentialSpellingOnly() throws {
    let (dirty, clean) = credentialURL(
      hostPort: "127.0.0.1:7740/",
      user: "u",
      password: syntheticSecret
    )
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let dirtySession = makeSession(serverId: "srv-cache-strip", userId: "user-cache", serverURL: dirty)
    let cleanSession = makeSession(serverId: "srv-cache-strip", userId: "user-cache", serverURL: clean)
    cache.saveHome([resumeRow(itemId: "item-c", positionTicks: 3)], session: dirtySession)
    cache.saveHome([resumeRow(itemId: "item-c", positionTicks: 4)], session: cleanSession)
    XCTAssertNotNil(homeCacheFileName(for: dirtySession, cacheRoot: root))
    XCTAssertNotNil(homeCacheFileName(for: cleanSession, cacheRoot: root))

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    catalog.configure(makeSession(serverId: "srv-cache-strip", userId: "user-cache", serverURL: dirty, token: "t"))
    XCTAssertNil(homeCacheFileName(for: dirtySession, cacheRoot: root))
    XCTAssertNotNil(homeCacheFileName(for: cleanSession, cacheRoot: root))
  }

  // MARK: - configuredScopes from session entries

  private func catalogSessionKey(for scope: VeleServerScope) -> String {
    func keyComponent(_ value: String) -> String {
      Data(value.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()
    }
    let suffix = [scope.normalizedOrigin, scope.serverId, scope.userId]
      .map(keyComponent)
      .joined(separator: ".")
    return "\(veleServerCatalogSessionsKey).\(suffix)"
  }

  private func injectSession(_ session: VeleSession, into suite: UserDefaults) throws {
    let scope = VeleServerScope(session: session)
    suite.set(try JSONEncoder().encode(session), forKey: catalogSessionKey(for: scope))
  }

  func testConfiguredScopesIgnoresDamagedIndexAndRepairsOnWrite() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionA = makeSession(serverId: "srv-idx-a", userId: "user-idx-a", serverURL: "http://127.0.0.1:7801/")
    let sessionB = makeSession(serverId: "srv-idx-b", userId: "user-idx-b", serverURL: "http://127.0.0.1:7802/")
    try injectSession(sessionA, into: suite)
    try injectSession(sessionB, into: suite)

    let expected = Set([VeleServerScope(session: sessionA), VeleServerScope(session: sessionB)])

    suite.set(Data([0xff]), forKey: veleServerCatalogSessionsKey)
    let readOnly = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertEqual(Set(readOnly.configuredScopes), expected)

    suite.removeObject(forKey: veleServerCatalogSessionsKey)
    XCTAssertEqual(Set(VeleServerCatalog(defaults: suite, cache: cache).configuredScopes), expected)

    suite.set(try JSONEncoder().encode([VeleServerScope(session: sessionA)]), forKey: veleServerCatalogSessionsKey)
    XCTAssertEqual(Set(VeleServerCatalog(defaults: suite, cache: cache).configuredScopes), expected)

    let phantom = VeleServerScope(normalizedOrigin: "http://127.0.0.1:7999", serverId: "missing", userId: "ghost")
    var corruptedIndex = [VeleServerScope(session: sessionA), VeleServerScope(session: sessionB), phantom]
    corruptedIndex.sort {
      ($0.normalizedOrigin, $0.serverId, $0.userId) < ($1.normalizedOrigin, $1.serverId, $1.userId)
    }
    suite.set(try JSONEncoder().encode(corruptedIndex), forKey: veleServerCatalogSessionsKey)
    XCTAssertEqual(Set(VeleServerCatalog(defaults: suite, cache: cache).configuredScopes), expected)

    let writer = VeleServerCatalog(defaults: suite, cache: cache)
    writer.configure(makeSession(serverId: "srv-idx-a", userId: "user-idx-a", serverURL: sessionA.serverURL, token: "tok"))
    let repaired = try JSONDecoder().decode(
      [VeleServerScope].self,
      from: try XCTUnwrap(suite.data(forKey: veleServerCatalogSessionsKey))
    )
    XCTAssertEqual(Set(repaired), expected)

    let reopened = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertEqual(Set(reopened.configuredScopes), expected)
  }

  func testDamagedSessionEntryIsOmittedFromConfiguredScopes() throws {
    let (suite, suiteName) = makeSuite()
    defer { suite.removePersistentDomain(forName: suiteName) }
    let (cache, root) = makeTempCache()
    defer { try? FileManager.default.removeItem(at: root) }

    let good = makeSession(serverId: "srv-good", userId: "user-good", serverURL: "http://127.0.0.1:7810/")
    try injectSession(good, into: suite)
    let badScope = VeleServerScope(
      normalizedOrigin: "http://127.0.0.1:7811",
      serverId: "srv-bad",
      userId: "user-bad"
    )
    suite.set(Data([0x00]), forKey: catalogSessionKey(for: badScope))

    let catalog = VeleServerCatalog(defaults: suite, cache: cache)
    XCTAssertEqual(catalog.configuredScopes, [VeleServerScope(session: good)])
  }

  // MARK: - Exact address spellings and recovery from stored entries

  private func withSensitiveAddress(_ session: VeleSession) -> VeleSession {
    var result = session
    result.serverURL = session.serverURL.replacingOccurrences(
      of: "//", with: "//placeholder:\(syntheticSecret)@"
    ) + "?\(syntheticQueryKey)"
    return result
  }

  private func injectAlias(_ session: VeleSession, into suite: UserDefaults) throws -> String {
    let origin = VeleServerScope(session: session).normalizedOrigin
    let suffix = Data(origin.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()
    let key = "\(veleServerCatalogEquivalentURLsKey).\(suffix)"
    suite.set(try JSONEncoder().encode([session.serverURL]), forKey: key)
    return key
  }

  private func seedCache(_ sessions: [VeleSession], in cache: VeleCache) {
    for session in sessions {
      cache.saveHome([], session: session)
      cache.saveLibraries([], session: session)
      XCTAssertNotNil(cache.loadHome(session: session))
      XCTAssertNotNil(cache.loadLibraries(session: session))
    }
  }

  func testPinnedAddressPreservesOriginalBytesWithAndWithoutSensitiveParts() throws {
    var standard = sample(1)
    standard.serverURL += "/%2f/path@part/"
    var malformed = sample(2)
    malformed.serverURL += ":invalid/path/"
    XCTAssertNil(URLComponents(string: malformed.serverURL))
    var relative = sample(3)
    relative.serverURL = String(relative.serverURL.dropFirst("http:".count))
    let fragment = "#e\u{301}?part@fragment/"

    for base in [standard, malformed, relative] {
      for input in [base, withSensitiveAddress(base)] {
        let (catalog, reopened, suite) = try makeCatalogs()
        var session = input
        session.serverURL += fragment
        var clean = base
        clean.serverURL += fragment
        seedCache([clean], in: catalog.cache)
        catalog.activate(session: session)

        let stored = try XCTUnwrap(storedSessions(in: suite).first)
        let active = try XCTUnwrap(reopened.activeSession)
        XCTAssertEqual(VeleServerScope(session: session), VeleServerScope(session: clean))
        XCTAssertEqual(Data(stored.serverURL.utf8), Data(clean.serverURL.utf8))
        XCTAssertEqual(Data(active.serverURL.utf8), Data(clean.serverURL.utf8))
        XCTAssertNotNil(catalog.cache.loadHome(session: active))
        assertSuiteExcludesSecrets(suite)
      }
    }
  }

  func testConfigureClearsStoredSensitiveCacheBeforeReplacingPinAndAliases() throws {
    let (catalog, reopened, suite) = try makeCatalogs()
    let pin = sample(1)
    var alias = pin
    alias.serverURL += "/"
    let dirtyPin = withSensitiveAddress(pin)
    let dirtyAlias = withSensitiveAddress(alias)
    try injectSession(dirtyPin, into: suite)
    let key = try injectAlias(dirtyAlias, into: suite)
    seedCache([pin, alias, dirtyPin, dirtyAlias], in: catalog.cache)

    catalog.configure(pin)

    assertSuiteExcludesSecrets(suite)
    XCTAssertEqual(reopened.session(for: VeleServerScope(session: pin)), pin)
    let data = try XCTUnwrap(suite.data(forKey: key))
    XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), [alias.serverURL])
    for session in [dirtyPin, dirtyAlias] {
      XCTAssertNil(catalog.cache.loadHome(session: session))
      XCTAssertNil(catalog.cache.loadLibraries(session: session))
    }
    for session in [pin, alias] {
      XCTAssertNotNil(catalog.cache.loadHome(session: session))
      XCTAssertNotNil(catalog.cache.loadLibraries(session: session))
    }
  }

  func testLogoutCleansStillSensitivePinAndSharedAliasesWithMissingIndex() throws {
    let (catalog, reopened, suite) = try makeCatalogs()
    let pin = sample(1)
    var other = pin
    other.userId += "-other"
    var alias = pin, otherAlias = other
    alias.serverURL += "/"
    otherAlias.serverURL += "/"
    let dirtyPin = withSensitiveAddress(pin)
    let dirtyAlias = withSensitiveAddress(alias)
    let otherDirtyAlias = withSensitiveAddress(otherAlias)
    catalog.activate(session: pin)
    catalog.configure(other)
    try injectSession(dirtyPin, into: suite)
    let key = try injectAlias(dirtyAlias, into: suite)
    suite.removeObject(forKey: veleServerCatalogSessionsKey)
    let removed = [pin, dirtyPin, alias, dirtyAlias, otherDirtyAlias]
    seedCache(removed + [other, otherAlias], in: catalog.cache)

    reopened.logout()

    assertSuiteExcludesSecrets(suite)
    var loggedOut = pin
    loggedOut.token = ""
    XCTAssertTrue(storedSessions(in: suite).contains(loggedOut))
    let data = try XCTUnwrap(suite.data(forKey: key))
    XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), [alias.serverURL])
    for session in removed {
      XCTAssertNil(catalog.cache.loadHome(session: session))
      XCTAssertNil(catalog.cache.loadLibraries(session: session))
    }
    for session in [other, otherAlias] {
      XCTAssertNotNil(catalog.cache.loadHome(session: session))
      XCTAssertNotNil(catalog.cache.loadLibraries(session: session))
    }
    XCTAssertTrue(catalog.activate(VeleServerScope(session: other)))
    catalog.logout()
    XCTAssertEqual(suite.data(forKey: key), data)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: catalog.cache.root.path), [])
  }

  func testActivationAndImportStripIndividualAddressPartsAndPreserveCleanCache() throws {
    let pin = sample(1)
    let authority = String(pin.serverURL.dropFirst("http://".count))
    let cases = [
      credentialURL(hostPort: authority, user: syntheticSecret),
      credentialURL(hostPort: authority, user: "placeholder", password: syntheticSecret),
      credentialURL(hostPort: authority, queryValue: syntheticQueryKey)
    ]
    for pair in cases {
      var session = pin
      session.serverURL = pair.dirty
      for importing in [false, true] {
        let (catalog, reopened, suite) = try makeCatalogs()
        seedCache([session, pin], in: catalog.cache)
        if importing {
          catalog.importLegacySession(try JSONEncoder().encode(session))
        } else {
          catalog.activate(session: session)
        }
        assertSuiteExcludesSecrets(suite)
        XCTAssertEqual(reopened.activeSession, pin)
        XCTAssertNil(catalog.cache.loadHome(session: session))
        XCTAssertNotNil(catalog.cache.loadHome(session: pin))
      }
    }
  }

  func testIncomingAliasesKeepDistinctFragmentBytesAfterCleaning() throws {
    let (catalog, reopened, suite) = try makeCatalogs()
    let pin = sample(1)
    catalog.activate(session: pin)
    for fragment in ["#\u{e9}", "#e\u{301}"] {
      var clean = pin, dirty = withSensitiveAddress(pin)
      clean.serverURL += fragment
      dirty.serverURL += fragment
      seedCache([clean, dirty], in: catalog.cache)
      catalog.configure(dirty)
      assertSuiteExcludesSecrets(suite)
      XCTAssertNil(catalog.cache.loadHome(session: dirty))
      XCTAssertNotNil(catalog.cache.loadHome(session: clean))
    }
    XCTAssertEqual(reopened.activeSession, pin)
    reopened.logout()
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: catalog.cache.root.path), [])
  }

  func testScopeActivationAndLegacyImportCleanExistingSessionWithoutReplacingIt() throws {
    let pin = sample(1)
    let dirtyPin = withSensitiveAddress(pin)
    var alias = pin
    alias.serverURL += "/"
    alias.token += "-legacy"
    let dirtyAlias = withSensitiveAddress(alias)
    let scope = VeleServerScope(session: pin)
    for importing in [false, true] {
      let (catalog, reopened, suite) = try makeCatalogs()
      try injectSession(dirtyPin, into: suite)
      _ = try injectAlias(dirtyAlias, into: suite)
      seedCache([pin, dirtyPin, dirtyAlias], in: catalog.cache)
      if importing {
        catalog.importLegacySession(try JSONEncoder().encode(dirtyAlias))
      } else {
        XCTAssertTrue(catalog.activate(scope))
      }
      assertSuiteExcludesSecrets(suite)
      XCTAssertEqual(storedSessions(in: suite), [pin])
      XCTAssertEqual(reopened.activeSession, pin)
      XCTAssertNil(catalog.cache.loadHome(session: dirtyPin))
      XCTAssertNil(catalog.cache.loadHome(session: dirtyAlias))
      XCTAssertNotNil(catalog.cache.loadHome(session: pin))
    }
  }

  func testSessionUnderWrongKeyIsNotListedReturnedOrActivated() throws {
    let (catalog, reopened, suite) = try makeCatalogs()
    let valid = sample(1), misplaced = sample(2)
    let scope = VeleServerScope(session: valid)
    let wrongScope = VeleServerScope(session: sample(3))
    catalog.activate(session: valid)
    suite.set(try JSONEncoder().encode(misplaced), forKey: catalogSessionKey(for: wrongScope))
    XCTAssertEqual(reopened.configuredScopes, [scope])
    XCTAssertNil(reopened.session(for: wrongScope))
    XCTAssertNil(reopened.session(for: VeleServerScope(session: misplaced)))
    XCTAssertFalse(reopened.activate(wrongScope))
    XCTAssertEqual(catalog.activeSession, valid)
    reopened.configure(sample(3))
    XCTAssertEqual(catalog.configuredScopes, [scope, wrongScope])
    XCTAssertEqual(catalog.session(for: wrongScope), sample(3))
  }

  func testIndexIsUntouchedOnReadAndRepairedByEachWrite() throws {
    let a = sample(1), b = sample(2)
    let scopes = [a, b].map(VeleServerScope.init(session:))
    let encoder = JSONEncoder()
    let indexes: [Data?] = [
      nil, Data([0xff]), try encoder.encode([scopes[0]]),
      try encoder.encode(scopes + [VeleServerScope(session: sample(3))]),
      try encoder.encode(scopes + [scopes[0]])
    ]
    let writes: [(VeleServerCatalog) -> Void] = [
      { $0.configure(a) }, { $0.activate(session: b) },
      { XCTAssertTrue($0.activate(scopes[1])) }, { $0.logout() }
    ]
    for write in writes {
      let (catalog, reader, suite) = try makeCatalogs()
      catalog.configure(b)
      for index in indexes {
        catalog.activate(session: a)
        suite.set(index, forKey: veleServerCatalogSessionsKey)
        XCTAssertEqual(reader.configuredScopes, scopes)
        XCTAssertEqual(suite.data(forKey: veleServerCatalogSessionsKey), index)
        write(catalog)
        let data = try XCTUnwrap(suite.data(forKey: veleServerCatalogSessionsKey))
        XCTAssertEqual(try JSONDecoder().decode([VeleServerScope].self, from: data), scopes)
        XCTAssertEqual(reader.configuredScopes, scopes)
        XCTAssertEqual(VeleServerCatalog(defaults: suite, cache: catalog.cache).configuredScopes, scopes)
      }
    }
  }
}
