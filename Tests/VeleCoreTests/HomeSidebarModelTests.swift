import XCTest
@testable import VeleCore

final class HomeSidebarModelTests: XCTestCase {
    private let session = VeleSession(
        serverURL: "", serverName: "测试", serverId: "1", userId: "", userName: "", token: ""
    )
    private let libraries = [
        VeleItem(id: "b", name: "乙", type: ""),
        VeleItem(id: "a", name: "甲", type: ""),
        VeleItem(id: "c", name: "丙", type: ""),
    ]
    private let rows = [
        VeleHomeRow(id: "latest-c", title: "", items: []),
        VeleHomeRow(id: "latest-b", title: "", items: []),
        VeleHomeRow(id: "a", title: "", items: []),
    ]

    private func makeModel() -> HomeSidebarModel {
        var model = HomeSidebarModel()
        model.update(session: session, libraries: libraries, rows: rows)
        return model
    }

    func testServerHeadingAndEntriesFollowLibraryOrderIndependentlyOfRows() {
        let model = makeModel()
        XCTAssertEqual(model.serverName, session.serverName)
        XCTAssertEqual(model.entries.map(\.id), [.home, .library("b"), .library("a"), .library("c"), .search])
        XCTAssertEqual(model.entries.map(\.title), ["首页", "乙", "甲", "丙", "搜索"])
        XCTAssertEqual(model.entries.map(\.isEnabled), [true, true, false, true, true])
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testLibraryBecomesSelectableOnlyWhenItsLatestRowArrives() {
        var model = makeModel()
        XCTAssertEqual(model.choose(.library("b")), .scrollToRow("latest-b"))
        XCTAssertNil(model.choose(.library("a")))
        XCTAssertNil(model.choose(.library("missing")))
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("b"))

        let latest = VeleHomeRow(id: "latest-a", title: "", items: [])
        model.update(session: session, libraries: libraries, rows: rows + [latest])
        XCTAssertTrue(model.entries.allSatisfy(\.isEnabled))
        XCTAssertEqual(model.choose(.library("a")), .scrollToRow("latest-a"))
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("a"))
        model.update(session: session, libraries: libraries, rows: rows)
        XCTAssertNil(model.choose(.library("a")))
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testRepeatedChoicesScrollAgainAndSearchOnlyOverridesTheVisibleMark() {
        var model = makeModel()
        XCTAssertEqual(model.choose(.home), .scrollToTop)
        XCTAssertEqual(model.choose(.library("c")), .scrollToRow("latest-c"))
        XCTAssertEqual(model.choose(.library("c")), .scrollToRow("latest-c"))
        XCTAssertEqual(model.choose(.search), .focusSearch)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("c"))
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("c"))
        XCTAssertEqual(model.choose(.home), .scrollToTop)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
    }

    func testRemovalDuringSearchForgetsLibraryEvenIfItsCachedRowRemains() {
        var model = makeModel()
        XCTAssertNotNil(model.choose(.library("b")))
        model.update(session: session, libraries: libraries.reversed(), rows: rows)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("b"))
        model.update(session: session, libraries: [], rows: rows)
        XCTAssertEqual(model.entries.map(\.id), [.home, .search])
        XCTAssertNil(model.choose(.library("b")))
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
        model.update(session: session, libraries: libraries, rows: rows)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testSessionChangeResetsEvenWhenLibraryIDsMatch() {
        var model = makeModel()
        XCTAssertNotNil(model.choose(.library("b")))
        var updated = session
        updated.serverName = "更新"
        model.update(session: updated, libraries: libraries, rows: rows)
        XCTAssertEqual(model.serverName, updated.serverName)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("b"))
        updated.serverId = "2"
        model.update(session: updated, libraries: libraries, rows: rows)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
        XCTAssertNotNil(model.choose(.library("b")))
        model.update(session: nil, libraries: [], rows: [])
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testDuplicateIDsHaveOneStableEntryAndEmptyNamesHaveLabels() {
        var model = HomeSidebarModel()
        let unnamed = VeleItem(id: "home", name: "", type: "")
        model.update(session: session, libraries: [unnamed, unnamed], rows: [])
        XCTAssertEqual(model.entries.map(\.id), [.home, .library("home"), .search])
        XCTAssertTrue(model.entries.allSatisfy { !$0.title.isEmpty })
    }
}
