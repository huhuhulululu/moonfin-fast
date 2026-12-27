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
        XCTAssertEqual(model.entries.map(\.isEnabled), [true, true, true, true, true])
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testLibraryBecomesSelectableOnlyWhenItsLatestRowArrives() {
        var model = makeModel()
        XCTAssertEqual(model.choose(.library("b")), .scrollToRow("latest-b"))
        XCTAssertEqual(model.choose(.library("a")), .scrollToRow("latest-a"))
        XCTAssertNil(model.choose(.library("missing")))
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("a"))

        let latest = VeleHomeRow(id: "latest-a", title: "", items: [])
        model.update(session: session, libraries: libraries, rows: rows + [latest])
        XCTAssertTrue(model.entries.allSatisfy(\.isEnabled))
        XCTAssertEqual(model.choose(.library("a")), .scrollToRow("latest-a"))
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("a"))
        model.update(session: session, libraries: libraries, rows: rows)
        XCTAssertEqual(model.choose(.library("a")), .scrollToRow("latest-a"))
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("a"))
    }

    func testRepeatedChoicesScrollAgainAndSearchOnlyOverridesTheVisibleMark() {
        var model = makeModel()
        XCTAssertEqual(model.choose(.home), .scrollToTop)
        XCTAssertEqual(model.choose(.library("c")), .scrollToRow("latest-c"))
        XCTAssertEqual(model.choose(.library("c")), .scrollToRow("latest-c"))
        XCTAssertEqual(model.choose(.search), .markSearch)
        XCTAssertTrue(model.isSearchMarked)
        XCTAssertEqual(model.homeSelection, .library("c"))
        XCTAssertEqual(model.selection(isShowingSearch: false), .search)
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
        model.clearSearchMark()
        XCTAssertFalse(model.isSearchMarked)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("c"))
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
        XCTAssertEqual(model.choose(.search), .markSearch)
        XCTAssertEqual(model.selection(isShowingSearch: false), .search)
        XCTAssertEqual(model.choose(.home), .scrollToTop)
        XCTAssertFalse(model.isSearchMarked)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
        XCTAssertEqual(model.selection(isShowingSearch: true), .search)
        XCTAssertEqual(model.choose(.library("c")), .scrollToRow("latest-c"))
        XCTAssertEqual(model.choose(.search), .markSearch)
        var otherSession = session
        otherSession.serverId = "2"
        model.update(session: otherSession, libraries: libraries, rows: rows)
        XCTAssertFalse(model.isSearchMarked)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testMarkedSearchKeepsPriorLibraryPlaceholderAndActivatesToFocusSearch() {
        var model = makeModel()
        XCTAssertEqual(model.choose(.library("a")), .scrollToRow("latest-a"))
        XCTAssertEqual(model.activePlaceholder(rows: rows, isLoading: false)?.id, "latest-a")

        XCTAssertEqual(model.choose(.search), .markSearch)
        XCTAssertTrue(model.isSearchMarked)
        XCTAssertEqual(model.homeSelection, .library("a"))
        XCTAssertEqual(model.selection(isShowingSearch: false), .search)
        XCTAssertEqual(model.activePlaceholder(rows: rows, isLoading: false)?.id, "latest-a")
        XCTAssertEqual(
            model.homeSections(rows: rows, isLoading: false).map(\.id),
            ["latest-a", "latest-c", "latest-b", "a"]
        )

        XCTAssertEqual(model.activate(.search), .focusSearch)
        XCTAssertTrue(model.isSearchMarked)
        XCTAssertEqual(model.homeSelection, .library("a"))
        XCTAssertEqual(model.activePlaceholder(rows: rows, isLoading: false)?.id, "latest-a")

        model.clearSearchMark()
        XCTAssertFalse(model.isSearchMarked)
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("a"))
        XCTAssertEqual(model.activePlaceholder(rows: rows, isLoading: false)?.id, "latest-a")

        XCTAssertEqual(model.choose(.search), .markSearch)
        model.update(session: nil, libraries: [], rows: [])
        XCTAssertFalse(model.isSearchMarked)
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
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

    func testEveryLibraryKindCanBeChosenAndMarkStaysWhenItsRowDisappears() {
        let libs = [
            VeleItem(id: "movies", name: "电影", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "empty-row", name: "剧集", type: "CollectionFolder", collectionType: "tvshows"),
            VeleItem(id: "no-row", name: "纪录片", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "music", name: "音乐", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "photos", name: "照片", type: "CollectionFolder", collectionType: "homevideos"),
        ]
        let movieItem = VeleItem(id: "m1", name: "影片一", type: "Movie")
        let initialRows = [
            VeleHomeRow(id: "latest-movies", title: "最新 · 电影", items: [movieItem]),
            VeleHomeRow(id: "latest-empty-row", title: "最新 · 剧集", items: []),
        ]

        var model = HomeSidebarModel()
        model.update(session: session, libraries: libs, rows: initialRows)
        XCTAssertTrue(model.entries.allSatisfy(\.isEnabled))

        for lib in libs {
            XCTAssertEqual(
                model.choose(.library(lib.id)),
                .scrollToRow(VeleHomeLoader.latestRowId(for: lib.id))
            )
            XCTAssertEqual(model.selection(isShowingSearch: false), .library(lib.id))
        }

        // Row goes away while library remains: mark stays on that library.
        XCTAssertEqual(model.choose(.library("movies")), .scrollToRow("latest-movies"))
        model.update(session: session, libraries: libs, rows: [])
        XCTAssertEqual(model.selection(isShowingSearch: false), .library("movies"))

        // Library disappears: mark resets to Home.
        model.update(session: session, libraries: Array(libs.dropFirst()), rows: [])
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)

        // Session changes: mark resets to Home.
        XCTAssertEqual(model.choose(.library("music")), .scrollToRow("latest-music"))
        var otherSession = session
        otherSession.serverId = "2"
        model.update(session: otherSession, libraries: Array(libs.dropFirst()), rows: [])
        XCTAssertEqual(model.selection(isShowingSearch: false), .home)
    }

    func testPlaceholderSectionOrderTextAndLifecycle() {
        let libs = [
            VeleItem(id: "1", name: "电影", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "音乐", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "3", name: "剧集", type: "CollectionFolder", collectionType: "tvshows"),
            VeleItem(id: "4", name: "照片", type: "CollectionFolder", collectionType: "homevideos"),
        ]
        let item1 = VeleItem(id: "i1", name: "片一", type: "Movie")
        let item3 = VeleItem(id: "i3", name: "剧一", type: "Series")
        let resume = VeleHomeRow(id: VeleHomeLoader.resumeRowId, title: VeleHomeLoader.resumeTitle, items: [item1])
        let row1 = VeleHomeRow(id: "latest-1", title: "最新 · 电影", items: [item1])
        let row3 = VeleHomeRow(id: "latest-3", title: "最新 · 剧集", items: [item3])
        let activeRows = [resume, row1, row3]

        var model = HomeSidebarModel()
        model.update(session: session, libraries: libs, rows: activeRows)

        // Home marked: no placeholder.
        XCTAssertNil(model.activePlaceholder(rows: activeRows, isLoading: false))
        XCTAssertEqual(model.homeSections(rows: activeRows, isLoading: false).map(\.id), ["resume", "latest-1", "latest-3"])

        // Middle library without a row: sits between latest-1 and latest-3.
        _ = model.choose(.library("2"))
        let loadingPlaceholder = model.activePlaceholder(rows: activeRows, isLoading: true)
        XCTAssertEqual(loadingPlaceholder?.id, "latest-2")
        XCTAssertEqual(loadingPlaceholder?.title, "音乐")
        XCTAssertEqual(loadingPlaceholder?.message, HomeSidebarModel.loadingSectionMessage)
        XCTAssertEqual(loadingPlaceholder?.accessibilityLabel, "音乐，\(HomeSidebarModel.loadingSectionMessage)")
        XCTAssertEqual(
            model.homeSections(rows: activeRows, isLoading: true).map(\.id),
            ["resume", "latest-1", "latest-2", "latest-3"]
        )

        let emptyPlaceholder = model.activePlaceholder(rows: activeRows, isLoading: false)
        XCTAssertEqual(emptyPlaceholder?.message, HomeSidebarModel.emptySectionMessage)
        XCTAssertEqual(emptyPlaceholder?.accessibilityLabel, "音乐，\(HomeSidebarModel.emptySectionMessage)")

        // Trailing library without a row: sits at the end.
        _ = model.choose(.library("4"))
        XCTAssertEqual(
            model.homeSections(rows: activeRows, isLoading: false).map(\.id),
            ["resume", "latest-1", "latest-3", "latest-4"]
        )

        // Leading library without a row: sits right after resume/nextup, before later library rows.
        let withoutFirst = [resume, row3]
        _ = model.choose(.library("1"))
        XCTAssertEqual(
            model.homeSections(rows: withoutFirst, isLoading: false).map(\.id),
            ["resume", "latest-1", "latest-3"]
        )

        // When the row arrives, placeholder disappears and row takes its place.
        XCTAssertNil(model.activePlaceholder(rows: activeRows, isLoading: false))
        XCTAssertEqual(
            model.homeSections(rows: activeRows, isLoading: false).map(\.id),
            ["resume", "latest-1", "latest-3"]
        )

        // When rows are completely empty, no section is inserted; full page label includes library name.
        _ = model.choose(.library("2"))
        XCTAssertNil(model.activePlaceholder(rows: [], isLoading: false))
        XCTAssertTrue(model.homeSections(rows: [], isLoading: false).isEmpty)
        XCTAssertEqual(
            model.fullPageAccessibilityLabel(isLoading: true, failureMessage: nil),
            "音乐，正在并行加载首页…"
        )
        XCTAssertEqual(
            model.fullPageAccessibilityLabel(isLoading: false, failureMessage: "连接失败"),
            "音乐，加载失败，连接失败"
        )
        XCTAssertEqual(
            model.fullPageAccessibilityLabel(isLoading: false, failureMessage: nil),
            "音乐，暂无内容，当前媒体库暂无可展示的影片。"
        )
        _ = model.choose(.home)
        XCTAssertEqual(
            model.fullPageAccessibilityLabel(isLoading: true, failureMessage: nil),
            "正在并行加载首页…"
        )
    }

    func testFocusTargetsUpgradeOnRowArrivalAndTabNavigationOrder() {
        let libs = [
            VeleItem(id: "1", name: "电影", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "音乐", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "3", name: "剧集", type: "CollectionFolder", collectionType: "tvshows"),
            VeleItem(id: "4", name: "空行", type: "CollectionFolder", collectionType: "movies"),
        ]
        let c1a = VeleItem(id: "c1a", name: "甲一", type: "Movie")
        let c1b = VeleItem(id: "c1b", name: "甲二", type: "Movie")
        let c3a = VeleItem(id: "c3a", name: "丙一", type: "Series")
        let row1 = VeleHomeRow(id: "latest-1", title: "最新 · 电影", items: [c1a, c1b])
        let row3 = VeleHomeRow(id: "latest-3", title: "最新 · 剧集", items: [c3a])
        let row4Empty = VeleHomeRow(id: "latest-4", title: "最新 · 空行", items: [])
        let currentRows = [row1, row3, row4Empty]

        var model = HomeSidebarModel()
        model.update(session: session, libraries: libs, rows: currentRows)

        XCTAssertEqual(model.contentFocusTarget(for: .home, rows: currentRows), .card(rowID: "latest-1", itemID: "c1a"))
        XCTAssertEqual(model.contentFocusTarget(for: .library("3"), rows: currentRows), .card(rowID: "latest-3", itemID: "c3a"))
        XCTAssertEqual(model.contentFocusTarget(for: .library("2"), rows: currentRows), .section("latest-2"))
        XCTAssertEqual(model.contentFocusTarget(for: .library("4"), rows: currentRows), .section("latest-4"))
        XCTAssertEqual(model.contentFocusTarget(for: .library("2"), rows: []), .fullPage)
        XCTAssertEqual(model.contentFocusTarget(for: .home, rows: []), .fullPage)
        XCTAssertNil(model.contentFocusTarget(for: .search, rows: currentRows))

        // Focus on placeholder section upgrades to first card when its row arrives.
        let c2a = VeleItem(id: "c2a", name: "乙一", type: "Movie")
        let row2Arrived = VeleHomeRow(id: "latest-2", title: "最新 · 音乐", items: [c2a])
        XCTAssertNil(model.upgradedFocusTarget(from: nil, rows: [row1, row2Arrived, row3]))
        XCTAssertNil(model.upgradedFocusTarget(from: .section("latest-2"), rows: currentRows))
        XCTAssertEqual(
            model.upgradedFocusTarget(from: .section("latest-2"), rows: [row1, row2Arrived, row3]),
            .card(rowID: "latest-2", itemID: "c2a")
        )

        // Tab and Shift-Tab across rows and cards, stopping before first card and after last card.
        let twoRows = [row1, row3]
        XCTAssertEqual(
            model.nextFocusTarget(from: .card(rowID: "latest-1", itemID: "c1a"), forward: true, rows: twoRows, isLoading: false),
            .card(rowID: "latest-1", itemID: "c1b")
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .card(rowID: "latest-1", itemID: "c1b"), forward: true, rows: twoRows, isLoading: false),
            .card(rowID: "latest-3", itemID: "c3a")
        )
        XCTAssertNil(
            model.nextFocusTarget(from: .card(rowID: "latest-3", itemID: "c3a"), forward: true, rows: twoRows, isLoading: false)
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .card(rowID: "latest-3", itemID: "c3a"), forward: false, rows: twoRows, isLoading: false),
            .card(rowID: "latest-1", itemID: "c1b")
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .card(rowID: "latest-1", itemID: "c1b"), forward: false, rows: twoRows, isLoading: false),
            .card(rowID: "latest-1", itemID: "c1a")
        )
        XCTAssertNil(
            model.nextFocusTarget(from: .card(rowID: "latest-1", itemID: "c1a"), forward: false, rows: twoRows, isLoading: false)
        )
        XCTAssertNil(
            model.nextFocusTarget(from: .fullPage, forward: false, rows: [], isLoading: false)
        )
    }

    func testBannerFocusOrderAndSidebarTabWithNoneOneAndTwoBanners() {
        let libs = [
            VeleItem(id: "1", name: "电影", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "音乐", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "3", name: "剧集", type: "CollectionFolder", collectionType: "tvshows"),
        ]
        let c1a = VeleItem(id: "c1a", name: "甲一", type: "Movie")
        let c1b = VeleItem(id: "c1b", name: "甲二", type: "Movie")
        let c3a = VeleItem(id: "c3a", name: "丙一", type: "Series")
        let row1 = VeleHomeRow(id: "latest-1", title: "最新 · 电影", items: [c1a, c1b])
        let row3 = VeleHomeRow(id: "latest-3", title: "最新 · 剧集", items: [c3a])
        let emptyRow = VeleHomeRow(id: "latest-1", title: "最新 · 电影", items: [])
        let twoRows = [row1, row3]

        var model = HomeSidebarModel()
        model.update(session: session, libraries: libs, rows: twoRows)

        // None, one, and two banners with rows.
        XCTAssertEqual(
            model.focusOrder(rows: twoRows, isLoading: false, bannerIDs: []),
            [
                .card(rowID: "latest-1", itemID: "c1a"),
                .card(rowID: "latest-1", itemID: "c1b"),
                .card(rowID: "latest-3", itemID: "c3a"),
            ]
        )
        XCTAssertEqual(
            model.focusOrder(rows: twoRows, isLoading: false, bannerIDs: ["other"]),
            [
                .banner("other"),
                .card(rowID: "latest-1", itemID: "c1a"),
                .card(rowID: "latest-1", itemID: "c1b"),
                .card(rowID: "latest-3", itemID: "c3a"),
            ]
        )
        XCTAssertEqual(
            model.focusOrder(rows: twoRows, isLoading: false, bannerIDs: ["other", "home"]),
            [
                .banner("other"),
                .banner("home"),
                .card(rowID: "latest-1", itemID: "c1a"),
                .card(rowID: "latest-1", itemID: "c1b"),
                .card(rowID: "latest-3", itemID: "c3a"),
            ]
        )
        // Duplicate banner IDs still produce only one stop per banner.
        XCTAssertEqual(
            model.focusOrder(rows: [emptyRow], isLoading: false, bannerIDs: ["other", "other", "home"]),
            [.banner("other"), .banner("home"), .section("latest-1")]
        )

        // None, one, and two banners without rows (full page).
        XCTAssertEqual(model.focusOrder(rows: [], isLoading: false, bannerIDs: []), [.fullPage])
        XCTAssertEqual(
            model.focusOrder(rows: [], isLoading: false, bannerIDs: ["other"]),
            [.banner("other"), .fullPage]
        )
        XCTAssertEqual(
            model.focusOrder(rows: [], isLoading: false, bannerIDs: ["other", "home"]),
            [.banner("other"), .banner("home"), .fullPage]
        )

        // Sidebar Tab target: first banner on home page, nil without banners or while search is shown.
        XCTAssertNil(model.sidebarTabFocusTarget(isShowingSearch: false, bannerIDs: []))
        XCTAssertEqual(
            model.sidebarTabFocusTarget(isShowingSearch: false, bannerIDs: ["other"]),
            .banner("other")
        )
        XCTAssertEqual(
            model.sidebarTabFocusTarget(isShowingSearch: false, bannerIDs: ["other", "home"]),
            .banner("other")
        )
        XCTAssertNil(model.sidebarTabFocusTarget(isShowingSearch: true, bannerIDs: ["other", "home"]))

        // Tab and Shift-Tab transitions across two banners and cards.
        let both = ["other", "home"]
        XCTAssertNil(
            model.nextFocusTarget(from: .banner("other"), forward: false, rows: twoRows, isLoading: false, bannerIDs: both)
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("other"), forward: true, rows: twoRows, isLoading: false, bannerIDs: both),
            .banner("home")
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("home"), forward: false, rows: twoRows, isLoading: false, bannerIDs: both),
            .banner("other")
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("home"), forward: true, rows: twoRows, isLoading: false, bannerIDs: both),
            .card(rowID: "latest-1", itemID: "c1a")
        )
        XCTAssertEqual(
            model.nextFocusTarget(
                from: .card(rowID: "latest-1", itemID: "c1a"),
                forward: false,
                rows: twoRows,
                isLoading: false,
                bannerIDs: both
            ),
            .banner("home")
        )

        // Tab and Shift-Tab between banners and a leading section (placeholder or empty row).
        _ = model.choose(.library("1"))
        XCTAssertEqual(
            model.focusOrder(rows: [row3], isLoading: false, bannerIDs: ["other"]),
            [.banner("other"), .section("latest-1"), .card(rowID: "latest-3", itemID: "c3a")]
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("other"), forward: true, rows: [row3], isLoading: false, bannerIDs: ["other"]),
            .section("latest-1")
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .section("latest-1"), forward: false, rows: [row3], isLoading: false, bannerIDs: ["other"]),
            .banner("other")
        )

        // Tab and Shift-Tab between banners and full page.
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("other"), forward: true, rows: [], isLoading: false, bannerIDs: ["other"]),
            .fullPage
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .fullPage, forward: false, rows: [], isLoading: false, bannerIDs: ["other"]),
            .banner("other")
        )
        XCTAssertNil(
            model.nextFocusTarget(from: .fullPage, forward: true, rows: [], isLoading: false, bannerIDs: ["other"])
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .banner("home"), forward: true, rows: [], isLoading: false, bannerIDs: both),
            .fullPage
        )
        XCTAssertEqual(
            model.nextFocusTarget(from: .fullPage, forward: false, rows: [], isLoading: false, bannerIDs: both),
            .banner("home")
        )
        XCTAssertNil(
            model.nextFocusTarget(from: .fullPage, forward: false, rows: [], isLoading: false, bannerIDs: [])
        )
    }

    func testBannerRemovalMovesFocusToRemainingBannerOrSidebarReturnTarget() {
        let libs = [
            VeleItem(id: "1", name: "电影", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "音乐", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "3", name: "剧集", type: "CollectionFolder", collectionType: "tvshows"),
        ]
        let c1 = VeleItem(id: "c1", name: "甲一", type: "Movie")
        let c3 = VeleItem(id: "c3", name: "丙一", type: "Series")
        let row1 = VeleHomeRow(id: "latest-1", title: "最新 · 电影", items: [c1])
        let row3 = VeleHomeRow(id: "latest-3", title: "最新 · 剧集", items: [c3])
        let currentRows = [row1, row3]

        var model = HomeSidebarModel()
        model.update(session: session, libraries: libs, rows: currentRows)

        // Focused banner still present: do not move.
        XCTAssertNil(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: currentRows, bannerIDs: ["other", "home"])
        )
        // Focused banner removed while another remains: move to first remaining banner.
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: currentRows, bannerIDs: ["home"]),
            .banner("home")
        )
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("home"), rows: currentRows, bannerIDs: ["other"]),
            .banner("other")
        )
        // Last banner removed: move to what Return in sidebar chooses.
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: currentRows, bannerIDs: []),
            .card(rowID: "latest-1", itemID: "c1")
        )
        _ = model.choose(.library("3"))
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: currentRows, bannerIDs: []),
            .card(rowID: "latest-3", itemID: "c3")
        )
        _ = model.choose(.library("2"))
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: currentRows, bannerIDs: []),
            .section("latest-2")
        )
        XCTAssertEqual(
            model.bannerRemovalFocusTarget(from: .banner("other"), rows: [], bannerIDs: []),
            .fullPage
        )

        // Non-banner targets are never moved by banners coming or going.
        XCTAssertNil(model.bannerRemovalFocusTarget(from: nil, rows: currentRows, bannerIDs: []))
        XCTAssertNil(
            model.bannerRemovalFocusTarget(from: .card(rowID: "latest-1", itemID: "c1"), rows: currentRows, bannerIDs: ["other"])
        )
        XCTAssertNil(
            model.bannerRemovalFocusTarget(from: .section("latest-2"), rows: currentRows, bannerIDs: [])
        )
        XCTAssertNil(model.bannerRemovalFocusTarget(from: .fullPage, rows: [], bannerIDs: ["other"]))
    }
}
