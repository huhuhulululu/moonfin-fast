import AppKit
import Darwin
import ObjectiveC
import SwiftUI
import XCTest
@testable import Vele
import VeleCore

@MainActor
final class HomeSidebarTests: XCTestCase {
    private func signedInState() -> AppState {
        // Shadow persisted preferences only during initialization.
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        var overrides = previous
        overrides[veleMigrationDoneKey] = true
        overrides[veleSessionKey] = Data()
        defaults.setVolatileDomain(overrides, forName: domain)
        defer { defaults.setVolatileDomain(previous, forName: domain) }

        let state = AppState()
        state.session = VeleSession(
            serverURL: "", serverName: "测试", serverId: "1", userId: "", userName: "", token: ""
        )
        state.libraries = (1...6).map { VeleItem(id: String($0), name: "库 \($0)", type: "") }
        state.rows = state.libraries.dropLast().map { library in
            VeleHomeRow(id: "latest-" + library.id, title: library.name, items: [library])
        }
        return state
    }

    private func host<Content: View>(_ content: Content, appearance: NSAppearance.Name? = nil) async -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentViewController = NSHostingController(rootView: content)
        window.setContentSize(NSSize(width: 720, height: 520))
        await layout(window)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        return window
    }

    private func layout(_ window: NSWindow) async {
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            await Task.yield()
        }
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(type, in: child)
        }
    }

    private func sidebar(in window: NSWindow) throws -> NSOutlineView {
        let view = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(descendants(NSOutlineView.self, in: view).first)
    }

    private func homeScroll(in window: NSWindow) throws -> NSScrollView {
        let view = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(descendants(NSScrollView.self, in: view).first {
            $0.documentView?.bounds.height ?? 0 > $0.bounds.height
        })
    }

    private func searchField(in window: NSWindow) throws -> NSSearchField {
        let toolbar = try XCTUnwrap(window.toolbar)
        let item = try XCTUnwrap(toolbar.items.compactMap { $0 as? NSSearchToolbarItem }.first)
        return item.searchField
    }

    private func keyEvent(
        in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        keyCode: UInt16
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testSignedInWindowHostsNativeSplitViewAndToolbarAtMinimumSize() async throws {
        let state = signedInState()
        let window = await host(RootView().environmentObject(state))
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let split = try XCTUnwrap(descendants(NSSplitView.self, in: content).first)
        XCTAssertEqual(window.contentMinSize.width, 720)
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 720, height: 520))
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        XCTAssertTrue(split.isVertical)
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        let detail = try XCTUnwrap(split.arrangedSubviews.last)
        XCTAssertGreaterThan(sidebar.frame.width, 100)
        XCTAssertGreaterThan(detail.frame.width, 400)
        let field = try searchField(in: window)
        XCTAssertTrue(field.window === window)
        let outline = try XCTUnwrap(descendants(NSOutlineView.self, in: sidebar).first)
        XCTAssertEqual(outline.numberOfRows, 9)
        let selectable = try (0..<outline.numberOfRows).map { row in
            let item = try XCTUnwrap(outline.item(atRow: row))
            return try XCTUnwrap(outline.delegate?.outlineView?(outline, shouldSelectItem: item))
        }
        XCTAssertEqual(selectable, [false, true, true, true, true, true, true, true, true])
    }

    func testKeyboardSelectionSkipsLibraryWithNoRow() async throws {
        let window = await host(RootView().environmentObject(signedInState()))
        defer { window.close() }
        let table = try sidebar(in: window)
        let field = try searchField(in: window)
        XCTAssertTrue(window.makeFirstResponder(table))
        let down = try keyEvent(
            in: window,
            modifiers: [.function, .numericPad],
            characters: "\u{F701}",
            keyCode: 125
        )
        let up = try keyEvent(
            in: window,
            modifiers: [.function, .numericPad],
            characters: "\u{F700}",
            keyCode: 126
        )
        // Arrow down passes through all libraries one by one, including row 7 (库 6 without a row),
        // keeping the sidebar as first responder throughout.
        for expectedRow in 2...7 {
            table.keyDown(with: down)
            await layout(window)
            XCTAssertEqual(table.selectedRow, expectedRow)
            XCTAssertTrue(window.firstResponder === table)
        }
        // One more arrow down reaches Search and only marks it; focus stays in sidebar.
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        // Arrow up goes back to the last library.
        table.keyDown(with: up)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 7)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testPlaceholderSectionAppearsInLibraryOrderAndGoesWhenUnmarkedOrRowArrives() async throws {
        let state = signedInState()
        state.libraries = [
            VeleItem(id: "1", name: "库 1", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "库 2", type: "CollectionFolder", collectionType: "music"),
            VeleItem(id: "3", name: "库 3", type: "CollectionFolder", collectionType: "tvshows"),
            VeleItem(id: "4", name: "库 4", type: "CollectionFolder", collectionType: "movies"),
        ]
        state.rows = [
            VeleHomeRow(id: "latest-1", title: "最新 · 库 1", items: [VeleItem(id: "m1", name: "片一", type: "Movie")]),
            VeleHomeRow(id: "latest-3", title: "最新 · 库 3", items: [VeleItem(id: "s1", name: "剧一", type: "Series")]),
            VeleHomeRow(id: "latest-4", title: "最新 · 库 4", items: [VeleItem(id: "m4", name: "片四", type: "Movie")]),
        ]
        let coordinator = HomeSearchCoordinator()
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let scroll = try homeScroll(in: window)
        let baselineHeight = try XCTUnwrap(scroll.documentView?.bounds.height)
        XCTAssertNil(coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: state.isLoading))

        XCTAssertTrue(window.makeFirstResponder(table))
        let down = try keyEvent(
            in: window,
            modifiers: [.function, .numericPad],
            characters: "\u{F701}",
            keyCode: 125
        )
        // Row 2 = 库 1 (has row)
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 2)
        XCTAssertTrue(window.firstResponder === table)
        let row1Y = scroll.contentView.bounds.minY

        // Row 3 = 库 2 (no row): placeholder section appears in library order between 库 1 and 库 3.
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 3)
        XCTAssertTrue(window.firstResponder === table)
        let placeholderHeight = try XCTUnwrap(scroll.documentView?.bounds.height)
        XCTAssertGreaterThan(placeholderHeight, baselineHeight + 20)
        let placeholderY = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(placeholderY, row1Y + 200)
        XCTAssertEqual(
            coordinator.sidebar.homeSections(rows: state.rows, isLoading: state.isLoading).map(\.id),
            ["latest-1", "latest-2", "latest-3", "latest-4"]
        )
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false)?.accessibilityLabel,
            "库 2，\(HomeSidebarModel.emptySectionMessage)"
        )

        // While loading, placeholder text switches to the loading message.
        state.isLoading = true
        await layout(window)
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: state.isLoading)?.accessibilityLabel,
            "库 2，\(HomeSidebarModel.loadingSectionMessage)"
        )
        state.isLoading = false
        await layout(window)

        // Row 4 = 库 3 (has row): placeholder disappears, Row 3 returns to Row 2's former position,
        // and document height returns to baseline.
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 4)
        XCTAssertTrue(window.firstResponder === table)
        let row3Y = scroll.contentView.bounds.minY
        XCTAssertEqual(row3Y, placeholderY, accuracy: 1.0)
        XCTAssertNil(coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false))
        let afterLeaveHeight = try XCTUnwrap(scroll.documentView?.bounds.height)
        XCTAssertEqual(afterLeaveHeight, baselineHeight, accuracy: 1.0)

        // Row 5 = 库 4 (has row): sits strictly below Row 3 / placeholder position.
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 5)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, placeholderY + 200)

        // Marking 库 2 again restores placeholder; when latest-2 arrives, the row replaces it.
        table.selectRowIndexes([3], byExtendingSelection: false)
        await layout(window)
        XCTAssertNotNil(coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false))
        state.rows.insert(
            VeleHomeRow(id: "latest-2", title: "最新 · 库 2", items: [VeleItem(id: "m2", name: "乐一", type: "Movie")]),
            at: 1
        )
        await layout(window)
        XCTAssertNil(coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false))
        let withFourRowsHeight = try XCTUnwrap(scroll.documentView?.bounds.height)
        XCTAssertGreaterThan(withFourRowsHeight, placeholderHeight + 200)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testReturnAndSpaceMoveFocusOutOfSidebarAndUpgradeOnRowArrival() async throws {
        let state = signedInState()
        state.libraries = [
            VeleItem(id: "1", name: "库 1", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "库 2", type: "CollectionFolder", collectionType: "music"),
        ]
        let card1 = VeleItem(id: "c1", name: "片一", type: "Movie")
        state.rows = [
            VeleHomeRow(id: "latest-1", title: "最新 · 库 1", items: [card1]),
        ]
        let coordinator = HomeSearchCoordinator()
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)
        let spaceKey = try keyEvent(in: window, characters: " ", keyCode: 49)

        // Library with a row: Return moves focus out of sidebar to first card.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([2], byExtendingSelection: false)
        await layout(window)
        XCTAssertTrue(window.firstResponder === table)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1"))

        // Home: Space moves focus out of sidebar to first card of first row.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([1], byExtendingSelection: false)
        await layout(window)
        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1"))

        // Library without a row (while other rows exist): Return moves focus to its placeholder section.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([3], byExtendingSelection: false)
        await layout(window)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .section("latest-2"))

        // When the row arrives while focus is on the section, focus moves to its first card,
        // and pressing Return opens that newly focused card.
        let card2 = VeleItem(id: "c2", name: "片二", type: "Movie")
        state.rows.append(VeleHomeRow(id: "latest-2", title: "最新 · 库 2", items: [card2]))
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-2", itemID: "c2"))
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(state.detail, card2)
        state.detail = nil
        await layout(window)

        // Home page without any rows: Return moves focus out of sidebar to the full page.
        state.rows = []
        await layout(window)
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([3], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(
            coordinator.sidebar.fullPageAccessibilityLabel(isLoading: false, failureMessage: nil),
            "库 2，暂无内容，当前媒体库暂无可展示的影片。"
        )
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testContentTabShiftTabReturnAndSpaceWorkWithKeyboardAlone() async throws {
        let state = signedInState()
        state.libraries = [
            VeleItem(id: "1", name: "库 1", type: "CollectionFolder", collectionType: "movies"),
            VeleItem(id: "2", name: "库 2", type: "CollectionFolder", collectionType: "tvshows"),
        ]
        let c1a = VeleItem(id: "c1a", name: "甲一", type: "Movie")
        let c1b = VeleItem(id: "c1b", name: "甲二", type: "Movie")
        let c2a = VeleItem(id: "c2a", name: "乙一", type: "Series")
        state.rows = [
            VeleHomeRow(id: "latest-1", title: "最新 · 库 1", items: [c1a, c1b]),
            VeleHomeRow(id: "latest-2", title: "最新 · 库 2", items: [c2a]),
        ]
        let coordinator = HomeSearchCoordinator()
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)
        let spaceKey = try keyEvent(in: window, characters: " ", keyCode: 49)
        let tabKey = try keyEvent(in: window, characters: "\t", keyCode: 48)
        let shiftTabKey = try keyEvent(
            in: window,
            modifiers: [.shift],
            characters: "\u{19}",
            charactersIgnoringModifiers: "\t",
            keyCode: 48
        )

        XCTAssertTrue(window.makeFirstResponder(table))
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1a"))

        // Tab moves to next card in the same row, then across to the next row.
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1b"))

        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-2", itemID: "c2a"))
        // Return opens the focused card in the second row.
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(state.detail, c2a)
        state.detail = nil
        await layout(window)

        // Shift-Tab moves back to previous card in row 1; Return opens it.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1b"))

        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(state.detail, c1b)
        state.detail = nil
        await layout(window)

        // Shift-Tab moves back to the first card; Space opens it.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1a"))

        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertEqual(state.detail, c1a)
        state.detail = nil
        await layout(window)

        // Shift-Tab from the first card leads back out of the content to the sidebar.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertNil(coordinator.contentFocusTarget)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testFocusedCardRendersVisibleFocusRing() async throws {
        let state = signedInState()
        let item = VeleItem(id: "c1", name: "甲一", type: "Movie")
        let row = VeleHomeRow(id: "latest-1", title: "最新 · 库 1", items: [item])

        func renderRow(focusedTarget: HomeSidebarModel.FocusTarget?) async throws -> Data {
            let window = await host(
                HomeRowView(row: row, focusedTarget: focusedTarget)
                    .frame(width: 400, height: 380)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environmentObject(state),
                appearance: .aqua
            )
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            let scroll = try XCTUnwrap(descendants(NSScrollView.self, in: content).first)
            let targetView = scroll.documentView ?? content
            let bitmap = try XCTUnwrap(targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds))
            targetView.cacheDisplay(in: targetView.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.tiffRepresentation)
        }

        let unfocused = try await renderRow(focusedTarget: nil)
        let focused = try await renderRow(focusedTarget: .card(rowID: "latest-1", itemID: "c1"))
        XCTAssertNotEqual(focused, unfocused)
    }

    func testSidebarCommandFFocusesSearchAndCommandRRefreshesOnceUnlessLoading() async throws {
        let state = signedInState()
        var refreshCount = 0
        let coordinator = HomeSearchCoordinator(performRefresh: {
            refreshCount += 1
        })
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let field = try searchField(in: window)
        let cmdF = try keyEvent(in: window, modifiers: [.command], characters: "f", keyCode: 3)
        let cmdR = try keyEvent(in: window, modifiers: [.command], characters: "r", keyCode: 15)

        // Command-F with sidebar as first responder puts focus into the search field.
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertTrue(window.performKeyEquivalent(with: cmdF))
        await layout(window)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)

        // Command-R with sidebar as first responder refreshes once.
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertTrue(window.performKeyEquivalent(with: cmdR))
        await layout(window)
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(coordinator.searchState.refreshRevision, 1)

        // While the home page loads, Command-R starts no second refresh.
        state.isLoading = true
        await layout(window)
        XCTAssertTrue(window.makeFirstResponder(table))
        _ = window.performKeyEquivalent(with: cmdR)
        await layout(window)
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(coordinator.searchState.refreshRevision, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testTwoWindowsChooseDifferentRowsAndScrollIndependently() async throws {
        let state = signedInState()
        let first = await host(RootView().environmentObject(state))
        let second = await host(RootView().environmentObject(state))
        defer {
            first.close()
            second.close()
        }

        let firstTable = try sidebar(in: first)
        let firstScroll = try homeScroll(in: first)
        let secondTable = try sidebar(in: second)
        let secondScroll = try homeScroll(in: second)
        let top = secondScroll.contentView.bounds.minY
        XCTAssertEqual(firstTable.selectedRow, 1)
        XCTAssertEqual(secondTable.selectedRow, 1)
        firstTable.selectRowIndexes([5], byExtendingSelection: false)
        await layout(first)
        await layout(second)
        let firstPosition = firstScroll.contentView.bounds.minY
        XCTAssertGreaterThan(firstPosition, top + 600)
        XCTAssertEqual(firstTable.selectedRow, 5)
        XCTAssertEqual(secondTable.selectedRow, 1)
        XCTAssertEqual(secondScroll.contentView.bounds.minY, top)

        secondTable.selectRowIndexes([3], byExtendingSelection: false)
        await layout(second)
        await layout(first)
        let secondPosition = secondScroll.contentView.bounds.minY
        XCTAssertGreaterThan(secondPosition, top + 200)
        XCTAssertLessThan(secondPosition, firstPosition)
        XCTAssertEqual(secondTable.selectedRow, 3)
        XCTAssertEqual(firstTable.selectedRow, 5)
        XCTAssertEqual(firstScroll.contentView.bounds.minY, firstPosition)

        firstTable.selectRowIndexes([1], byExtendingSelection: false)
        await layout(first)
        await layout(second)
        XCTAssertEqual(firstScroll.contentView.bounds.minY, top)
        XCTAssertEqual(secondScroll.contentView.bounds.minY, secondPosition)
        XCTAssertEqual(secondTable.selectedRow, 3)
    }

    func testSessionAndLibraryChangesResetTheHostedSelection() async throws {
        let state = signedInState()
        let window = await host(RootView().environmentObject(state))
        defer { window.close() }
        let table = try sidebar(in: window)
        let top = try homeScroll(in: window).contentView.bounds.minY
        table.selectRowIndexes([3], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 3)
        state.libraries.remove(at: 1)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(table.numberOfRows, 8)
        table.selectRowIndexes([4], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 4)
        XCTAssertGreaterThan(try homeScroll(in: window).contentView.bounds.minY, top)
        state.session?.serverId = "2"
        await layout(window)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(try homeScroll(in: window).contentView.bounds.minY, top)
    }

    func testSearchCanReturnToLibraryOrHomeFromTheToolbar() async throws {
        let state = signedInState()
        let window = await host(RootView().environmentObject(state))
        defer { window.close() }
        let table = try sidebar(in: window)
        let top = try homeScroll(in: window).contentView.bounds.minY
        let field = try searchField(in: window)
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)

        func submitSearch() async throws {
            XCTAssertTrue(window.makeFirstResponder(table))
            table.selectRowIndexes([8], byExtendingSelection: false)
            await layout(window)
            XCTAssertEqual(table.selectedRow, 8)
            XCTAssertTrue(window.firstResponder === table)
            XCTAssertNil(field.currentEditor())
            window.sendEvent(returnKey)
            await layout(window)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(table.selectedRow, 8)
            editor.insertText("x", replacementRange: editor.selectedRange())
            await layout(window)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await layout(window)
            XCTAssertEqual(field.stringValue, "x")
            XCTAssertEqual(table.selectedRow, 8)
        }

        try await submitSearch()
        table.selectRowIndexes([5], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 5)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertNil(field.currentEditor())
        XCTAssertGreaterThan(try homeScroll(in: window).contentView.bounds.minY, top + 600)

        try await submitSearch()
        table.selectRowIndexes([1], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(try homeScroll(in: window).contentView.bounds.minY, top)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testReturnAndSpaceFromMarkedSearchFocusSearchFieldIncludingWhileShowingResults() async throws {
        let state = signedInState()
        let coordinator = HomeSearchCoordinator(performSearch: { _ in
            [VeleItem(id: "r1", name: "结果一", type: "Movie")]
        })
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let field = try searchField(in: window)
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)
        let spaceKey = try keyEvent(in: window, characters: " ", keyCode: 49)

        // Return on marked Search moves focus into the search field.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([8], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        window.sendEvent(returnKey)
        await layout(window)
        let returnEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === returnEditor)
        XCTAssertEqual(table.selectedRow, 8)

        // Reset, then Space on marked Search moves focus into the search field.
        coordinator.clearSearch()
        await layout(window)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertNil(field.currentEditor())

        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([8], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        window.sendEvent(spaceKey)
        await layout(window)
        let spaceEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === spaceEditor)
        XCTAssertEqual(table.selectedRow, 8)

        // Submit a query so search results are shown, then move focus back to sidebar.
        spaceEditor.insertText("x", replacementRange: spaceEditor.selectedRange())
        await layout(window)
        spaceEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await layout(window)
        XCTAssertTrue(coordinator.searchState.isShowingSearch)
        XCTAssertEqual(table.selectedRow, 8)

        // Return while search results are shown re-focuses the search field without clearing results.
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        window.sendEvent(returnKey)
        await layout(window)
        let resultsReturnEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === resultsReturnEditor)
        XCTAssertTrue(coordinator.searchState.isShowingSearch)
        XCTAssertEqual(field.stringValue, "x")

        // Space while search results are shown also re-focuses the search field without clearing results.
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        window.sendEvent(spaceKey)
        await layout(window)
        let resultsSpaceEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === resultsSpaceEditor)
        XCTAssertTrue(coordinator.searchState.isShowingSearch)
        XCTAssertEqual(field.stringValue, "x")
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testMarkedSearchKeepsPlaceholderAndEndsOnEscapeClearOrSessionChange() async throws {
        let state = signedInState()
        let coordinator = HomeSearchCoordinator()
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let scroll = try homeScroll(in: window)
        let field = try searchField(in: window)
        let down = try keyEvent(
            in: window,
            modifiers: [.function, .numericPad],
            characters: "\u{F701}",
            keyCode: 125
        )
        let escapeKey = try keyEvent(in: window, characters: "\u{1B}", keyCode: 53)
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)

        // Select row 7 (库 6 without a row) so its placeholder section is shown.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([7], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 7)
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false)?.id,
            "latest-6"
        )
        let placeholderHeight = try XCTUnwrap(scroll.documentView?.bounds.height)
        let placeholderY = scroll.contentView.bounds.minY

        // Arrow down marks Search while keeping 库 6's placeholder section and scroll position intact.
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(field.currentEditor())
        XCTAssertTrue(coordinator.sidebar.isSearchMarked)
        XCTAssertTrue(coordinator.canHandleEscape)
        XCTAssertEqual(coordinator.sidebar.homeSelection, .library("6"))
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false)?.id,
            "latest-6"
        )
        XCTAssertEqual(
            try XCTUnwrap(scroll.documentView?.bounds.height),
            placeholderHeight,
            accuracy: 1.0
        )
        XCTAssertEqual(scroll.contentView.bounds.minY, placeholderY, accuracy: 1.0)

        // Escape on marked Search ends the mark and returns to 库 6, keeping its placeholder.
        window.sendEvent(escapeKey)
        await layout(window)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 7)
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false)?.id,
            "latest-6"
        )

        // Opening the search field from marked Search and leaving with escapeSearch also returns to 库 6.
        table.keyDown(with: down)
        await layout(window)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertNotNil(field.currentEditor())
        XCTAssertEqual(table.selectedRow, 8)
        coordinator.escapeSearch()
        await layout(window)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(table.selectedRow, 7)

        // Clearing search after marking Search also returns to 库 6 and keeps its placeholder.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.keyDown(with: down)
        await layout(window)
        XCTAssertTrue(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 8)
        coordinator.clearSearch()
        await layout(window)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 7)
        XCTAssertEqual(
            coordinator.sidebar.activePlaceholder(rows: state.rows, isLoading: false)?.id,
            "latest-6"
        )

        // Session change ends the mark and resets selection to Home.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.keyDown(with: down)
        await layout(window)
        XCTAssertTrue(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 8)
        state.session?.serverId = "2"
        await layout(window)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testSearchButtonPressOpensSearchFieldAndCommandFDoesNotMarkSearch() async throws {
        let state = signedInState()
        let coordinator = HomeSearchCoordinator()
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let field = try searchField(in: window)
        let cmdF = try keyEvent(in: window, modifiers: [.command], characters: "f", keyCode: 3)

        // Choose Library 3 (row 4).
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([4], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 4)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)

        // Command-F focuses the search field and does not mark Search.
        XCTAssertTrue(window.performKeyEquivalent(with: cmdF))
        await layout(window)
        let cmdFEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === cmdFEditor)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 4)

        coordinator.escapeSearch()
        await layout(window)
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(table.selectedRow, 4)

        // Pressing the Search row (mouse click / accessibility press call path) opens the search field.
        XCTAssertEqual(coordinator.pressSidebar(.search), .focusSearch)
        await layout(window)
        let pressEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === pressEditor)
        XCTAssertTrue(coordinator.sidebar.isSearchMarked)
        XCTAssertEqual(table.selectedRow, 8)
        XCTAssertEqual(coordinator.sidebar.homeSelection, .library("3"))

        // Pressing another sidebar row ends Search mark and does not move focus into content.
        XCTAssertEqual(coordinator.pressSidebar(.library("2")), .scrollToRow("latest-2"))
        await layout(window)
        XCTAssertFalse(coordinator.sidebar.isSearchMarked)
        XCTAssertNil(field.currentEditor())
        XCTAssertNil(coordinator.contentFocusTarget)
        XCTAssertEqual(table.selectedRow, 3)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    func testLoginBackgroundFollowsWindowAppearance() async throws {
        let state = signedInState()
        state.session = nil
        func brightness(_ appearance: NSAppearance.Name) async throws -> CGFloat {
            let window = await host(LoginView().environmentObject(state), appearance: appearance)
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let color = try XCTUnwrap(bitmap.colorAt(x: 20, y: 20)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(color.alphaComponent, 0.9)
            return color.brightnessComponent
        }
        let light = try await brightness(.aqua)
        let dark = try await brightness(.darkAqua)
        XCTAssertGreaterThan(light - dark, 0.4)
    }

    private func withFullKeyboardAccess(
        _ enabled: Bool,
        body: () async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let selector = #selector(getter: NSApplication.isFullKeyboardAccessEnabled)
        let method = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, selector))
        let original = method_getImplementation(method)
        let block: @convention(block) (AnyObject) -> Bool = { _ in enabled }
        let replacement = imp_implementationWithBlock(block)
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        XCTAssertEqual(NSApplication.shared.isFullKeyboardAccessEnabled, enabled)
        try await body()
    }

    private func refreshAndDrain(_ state: AppState) async {
        await state.refresh()
        for _ in 0..<200 where state.isLoading {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        await Task.yield()
    }

    private func makeLoadedState(
        server: LocalHomeMockServer
    ) async throws -> AppState {
        let state = signedInState()
        let session = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "测试",
            serverId: "mock-\(UUID().uuidString)",
            userId: "u1",
            userName: "",
            token: "t1"
        )
        state.session = session
        state.client = VeleClient(baseURL: server.baseURL, session: session)
        await refreshAndDrain(state)
        return state
    }

    func testBannerNavigationActionsScrollingAndRemovalWithFullKeyboardAccessOffAndOn() async throws {
        for fullKeyboardAccess in [false, true] {
            try await withFullKeyboardAccess(fullKeyboardAccess) {
                try await verifyBannerRowsWindowFlow(fullKeyboardAccess: fullKeyboardAccess)
            }
        }
    }

    func testBannerAndFullPageBehaviorWithFullKeyboardAccessOffAndOn() async throws {
        for fullKeyboardAccess in [false, true] {
            try await withFullKeyboardAccess(fullKeyboardAccess) {
                try await verifyFullPageWindowFlow(fullKeyboardAccess: fullKeyboardAccess)
            }
        }
    }

    func testFocusedBannerButtonRendersVisibleFocusRing() async throws {
        let state = signedInState()
        let savedLibraries = state.libraries
        let savedRows = state.rows
        state.setOtherError("横幅提示")
        state.libraries = savedLibraries
        state.rows = savedRows
        let coordinator = HomeSearchCoordinator()
        let window = await host(
            HomeView(coordinator: coordinator).environmentObject(state),
            appearance: .aqua
        )
        defer { window.close() }

        let scroll = try homeScroll(in: window)
        let targetView = try XCTUnwrap(scroll.documentView)
        func snapshot() throws -> Data {
            let rect = NSRect(x: 0, y: 0, width: targetView.bounds.width, height: min(140, targetView.bounds.height))
            let bitmap = try XCTUnwrap(targetView.bitmapImageRepForCachingDisplay(in: rect))
            targetView.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.tiffRepresentation)
        }

        let unfocused = try snapshot()
        let table = try sidebar(in: window)
        let tabKey = try keyEvent(in: window, characters: "\t", keyCode: 48)
        XCTAssertTrue(window.makeFirstResponder(table))
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))
        let focused = try snapshot()
        XCTAssertNotEqual(focused, unfocused)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    private func verifyBannerRowsWindowFlow(fullKeyboardAccess: Bool) async throws {
        let server = try LocalHomeMockServer(
            libraries: [
                ("1", "库 1", "movies"),
                ("2", "库 2", "tvshows"),
                ("3", "库 3", "movies"),
                ("4", "库 4", "tvshows"),
                ("5", "库 5", "movies"),
            ],
            itemsByLibrary: [
                "1": [("c1a", "片一", "Movie")],
                "2": [("c2a", "剧一", "Series")],
                "3": [("c3a", "片三", "Movie")],
                "4": [("c4a", "剧四", "Series")],
                "5": [("c5a", "片五", "Movie")],
            ]
        )
        defer { server.close() }

        let state = try await makeLoadedState(server: server)
        defer { state.logout() }
        XCTAssertEqual(state.rows.count, 5)
        XCTAssertNil(state.homeError)

        // Fail a refresh while keeping cached/loaded rows so the home error banner appears above rows.
        server.shouldFail = true
        await refreshAndDrain(state)
        XCTAssertNotNil(state.homeError)
        XCTAssertEqual(state.rows.count, 5)

        // Add otherError so two banners appear in order: other ("关闭"), home ("重试").
        state.setOtherError("其他提示")
        XCTAssertEqual(state.otherError, "其他提示")
        XCTAssertEqual(state.rows.count, 5)

        var refreshCount = 0
        let coordinator = HomeSearchCoordinator(
            performSearch: { _ in [VeleItem(id: "s1", name: "搜索项", type: "Movie")] },
            performRefresh: { refreshCount += 1 }
        )
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let scroll = try homeScroll(in: window)
        let top = scroll.contentView.bounds.minY
        let tabKey = try keyEvent(in: window, characters: "\t", keyCode: 48)
        let shiftTabKey = try keyEvent(
            in: window,
            modifiers: [.shift],
            characters: "\u{19}",
            charactersIgnoringModifiers: "\t",
            keyCode: 48
        )
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)
        let spaceKey = try keyEvent(in: window, characters: " ", keyCode: 49)
        let cmdReturnKey = try keyEvent(in: window, modifiers: [.command], characters: "\r", keyCode: 36)

        // Scroll far down by selecting Library 5 in the sidebar.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([6], byExtendingSelection: false)
        await layout(window)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, top + 400)

        // Point 2 & 4: Tab in sidebar moves to first banner ("other") and scrolls it into view.
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .banner("other"),
            "fullKeyboardAccess=\(fullKeyboardAccess)"
        )
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(scroll.contentView.bounds.minY, top, accuracy: 2.0)

        // Point 1 & 2: Tab moves directly to second banner ("home") — only one stop per banner.
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .banner("home"),
            "fullKeyboardAccess=\(fullKeyboardAccess)"
        )

        // Point 3: Return and Space (without modifiers) on "重试" refresh once each; modifier ignored.
        window.sendEvent(cmdReturnKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 0)

        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 1, "Return on retry banner should refresh once (fka=\(fullKeyboardAccess))")

        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 2, "Space on retry banner should refresh once (fka=\(fullKeyboardAccess))")

        // Point 2: Tab on last banner moves to first card.
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .card(rowID: "latest-1", itemID: "c1a"),
            "fullKeyboardAccess=\(fullKeyboardAccess)"
        )

        // Point 2: Shift-Tab on first card moves back to last banner ("home"), then "other", then sidebar.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("home"))

        // Point 2 (leading section): when first row is empty, Tab from last banner goes to section
        // and Shift-Tab from that section goes back to last banner.
        let originalFirstRow = state.rows[0]
        state.rows[0] = VeleHomeRow(id: originalFirstRow.id, title: originalFirstRow.title, items: [])
        await layout(window)
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .section("latest-1"),
            "Tab from last banner should reach leading section (fka=\(fullKeyboardAccess))"
        )
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .banner("home"),
            "Shift-Tab from leading section should return to last banner (fka=\(fullKeyboardAccess))"
        )
        state.rows[0] = originalFirstRow
        await layout(window)

        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))

        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertNil(coordinator.contentFocusTarget)
        XCTAssertTrue(window.firstResponder === table)

        // Point 5: When another place holds focus (sidebar or card), banners coming/going do not move it.
        state.setOtherError(nil)
        await layout(window)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(coordinator.contentFocusTarget)
        state.setOtherError("再次提示")
        await layout(window)
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertNil(coordinator.contentFocusTarget)

        // Focus a card via Return on Library 1, then toggle otherError: focus stays on the card.
        table.selectRowIndexes([2], byExtendingSelection: false)
        await layout(window)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1a"))
        state.setOtherError(nil)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1a"))
        state.setOtherError("第三次提示")
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .card(rowID: "latest-1", itemID: "c1a"))

        // Point 3 & 5: Focus "other" banner while "home" banner also exists; Space dismisses "other"
        // and moves focus to the remaining banner ("home"), which still responds to Return.
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))

        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .banner("home"),
            "Dismissing first banner should move focus to remaining banner (fka=\(fullKeyboardAccess))"
        )
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 3)

        // Clear homeError by succeeding a refresh, add only otherError, select Library 2,
        // Tab to "other" banner, and press Return to dismiss: focus goes to Library 2's first card.
        server.shouldFail = false
        await refreshAndDrain(state)
        await layout(window)
        XCTAssertNil(state.homeError)

        state.setOtherError("最后提示")
        await layout(window)
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([3], byExtendingSelection: false)
        await layout(window)
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))

        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .card(rowID: "latest-2", itemID: "c2a"),
            "Dismissing last banner should move focus to sidebar Return target (fka=\(fullKeyboardAccess))"
        )
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(state.detail?.id, "c2a")
        state.detail = nil
        await layout(window)

        // Point 2: Without a banner, Tab in sidebar does not target a banner.
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertNil(coordinator.contentFocusTarget?.bannerID)

        // Point 2: While search is shown (even if otherError is set), Tab in sidebar does not target a banner.
        state.setOtherError("搜索时存在错误")
        await layout(window)
        coordinator.queryBinding.wrappedValue = "abc"
        let token = try XCTUnwrap(coordinator.submitSearch())
        await coordinator.waitForSearchCompletion(of: token)
        await layout(window)
        XCTAssertTrue(coordinator.searchState.isShowingSearch)
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertNil(coordinator.contentFocusTarget?.bannerID)

        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    private func verifyFullPageWindowFlow(fullKeyboardAccess: Bool) async throws {
        let server = try LocalHomeMockServer(libraries: [], itemsByLibrary: [:])
        server.shouldFail = true
        defer { server.close() }

        let state = signedInState()
        defer { state.logout() }
        state.libraries = [
            VeleItem(id: "1", name: "库 1", type: "CollectionFolder", collectionType: "movies"),
        ]
        state.rows = []
        state.setOtherError("整页横幅")
        state.libraries = [
            VeleItem(id: "1", name: "库 1", type: "CollectionFolder", collectionType: "movies"),
        ]

        var refreshCount = 0
        let coordinator = HomeSearchCoordinator(performRefresh: {
            refreshCount += 1
        })
        let window = await host(HomeView(coordinator: coordinator).environmentObject(state))
        defer { window.close() }

        let table = try sidebar(in: window)
        let tabKey = try keyEvent(in: window, characters: "\t", keyCode: 48)
        let shiftTabKey = try keyEvent(
            in: window,
            modifiers: [.shift],
            characters: "\u{19}",
            charactersIgnoringModifiers: "\t",
            keyCode: 48
        )
        let returnKey = try keyEvent(in: window, characters: "\r", keyCode: 36)
        let spaceKey = try keyEvent(in: window, characters: " ", keyCode: 49)

        // Point 7: Return in sidebar goes to .fullPage even when a banner is shown above it.
        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertFalse(window.firstResponder === table)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .fullPage,
            "Return in sidebar with banner above full page must focus fullPage (fka=\(fullKeyboardAccess))"
        )

        // Point 6 (empty state): Return and Space on focused full page invoke 刷新 once each.
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 1)
        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 2)

        // Point 2: Shift-Tab from fullPage goes to banner, Shift-Tab from banner goes to sidebar.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))

        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertNil(coordinator.contentFocusTarget)
        XCTAssertTrue(window.firstResponder === table)

        // Point 2: Tab from sidebar goes to banner, Tab from banner goes to fullPage.
        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))

        window.sendEvent(tabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)

        // Point 5: Banner disappearing while fullPage holds focus does not move focus off fullPage.
        state.setOtherError(nil)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)

        // Banner appearing while fullPage holds focus does not move focus off fullPage.
        state.setOtherError("新横幅")
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)

        // Point 5: Dismissing the focused banner above fullPage moves focus to fullPage.
        window.sendEvent(shiftTabKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .banner("other"))
        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertNil(state.otherError)
        XCTAssertEqual(
            coordinator.contentFocusTarget,
            .fullPage,
            "Dismissing banner above full page should move focus to fullPage (fka=\(fullKeyboardAccess))"
        )

        // Point 6 (failed load state): Return and Space on full page invoke 重试 once each.
        let failSession = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "测试",
            serverId: "fail-\(UUID().uuidString)",
            userId: "u1",
            userName: "",
            token: "t1"
        )
        state.session = failSession
        state.client = VeleClient(baseURL: server.baseURL, session: failSession)
        await refreshAndDrain(state)
        await layout(window)
        XCTAssertNotNil(state.homeError)
        XCTAssertTrue(state.rows.isEmpty)

        XCTAssertTrue(window.makeFirstResponder(table))
        await layout(window)
        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)

        window.sendEvent(returnKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 3, "Return on failed full page should retry once (fka=\(fullKeyboardAccess))")
        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 4, "Space on failed full page should retry once (fka=\(fullKeyboardAccess))")

        // Point 6 (loading state): Return and Space on full page do nothing while loading.
        state.isLoading = true
        await layout(window)
        XCTAssertEqual(coordinator.contentFocusTarget, .fullPage)
        window.sendEvent(returnKey)
        await layout(window)
        window.sendEvent(spaceKey)
        await layout(window)
        XCTAssertEqual(refreshCount, 4, "Loading full page must ignore Return/Space (fka=\(fullKeyboardAccess))")

        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }
}

private final class LocalHomeMockServer: @unchecked Sendable {
    let baseURL: URL
    private let listenFD: Int32
    private let lock = NSLock()
    private var closed = false
    private var _shouldFail = false
    private let librariesJSON: Data
    private let itemsByLibraryJSON: [String: Data]
    private let emptyItemsJSON = Data(#"{"Items":[]}"#.utf8)

    var shouldFail: Bool {
        get { lock.withLock { _shouldFail } }
        set { lock.withLock { _shouldFail = newValue } }
    }

    init(
        libraries: [(id: String, name: String, collectionType: String)],
        itemsByLibrary: [String: [(id: String, name: String, type: String)]]
    ) throws {
        let libObjs: [[String: Any]] = libraries.map {
            ["Id": $0.id, "Name": $0.name, "Type": "CollectionFolder", "CollectionType": $0.collectionType]
        }
        self.librariesJSON = try JSONSerialization.data(withJSONObject: ["Items": libObjs])

        var byLib: [String: Data] = [:]
        for (libID, items) in itemsByLibrary {
            let itemObjs: [[String: Any]] = items.map {
                ["Id": $0.id, "Name": $0.name, "Type": $0.type]
            }
            byLib[libID] = try JSONSerialization.data(withJSONObject: itemObjs)
        }
        self.itemsByLibraryJSON = byLib

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &boundLen)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        self.listenFD = fd
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        if shouldClose {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    deinit {
        close()
    }

    private func acceptLoop() {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if lock.withLock({ closed }) { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var buf = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.read(clientFD, &buf, buf.count)
        guard n > 0 else { return }
        let requestText = String(decoding: buf.prefix(n), as: UTF8.self)
        let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let target = parts.count >= 2 ? String(parts[1]) : "/"

        let (status, body): (String, Data)
        if shouldFail {
            status = "500 Internal Server Error"
            body = Data("mock failure".utf8)
        } else if target.contains("/Views") {
            status = "200 OK"
            body = librariesJSON
        } else if target.contains("/Items/Latest"),
                  let comp = URLComponents(string: "http://127.0.0.1\(target)"),
                  let parentId = comp.queryItems?.first(where: { $0.name == "ParentId" })?.value,
                  let data = itemsByLibraryJSON[parentId] {
            status = "200 OK"
            body = data
        } else {
            status = "200 OK"
            body = emptyItemsJSON
        }

        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        response.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            var sent = 0
            while sent < response.count {
                let written = Darwin.write(clientFD, ptr.advanced(by: sent), response.count - sent)
                if written <= 0 { break }
                sent += written
            }
        }
    }
}
