import AppKit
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
        for _ in 0..<5 {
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
        XCTAssertEqual(selectable, [false, true, true, true, true, true, true, false, true])
    }

    func testKeyboardSelectionSkipsLibraryWithNoRow() async throws {
        let window = await host(RootView().environmentObject(signedInState()))
        defer { window.close() }
        let table = try sidebar(in: window)
        XCTAssertTrue(window.makeFirstResponder(table))
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125
        ))
        table.keyDown(with: down)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 2)
        table.selectRowIndexes([6], byExtendingSelection: false)
        await layout(window)
        table.keyDown(with: down)
        await layout(window)
        XCTAssertNotNil(try searchField(in: window).currentEditor())
        XCTAssertEqual(table.selectedRow, 6)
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

        func submitSearch(from selectedRow: Int) async throws {
            table.selectRowIndexes([8], byExtendingSelection: false)
            await layout(window)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(table.selectedRow, selectedRow)
            editor.insertText("x", replacementRange: editor.selectedRange())
            await layout(window)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await layout(window)
            XCTAssertEqual(field.stringValue, "x")
            XCTAssertEqual(table.selectedRow, 8)
        }

        try await submitSearch(from: 1)
        table.selectRowIndexes([5], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 5)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertNil(field.currentEditor())
        XCTAssertGreaterThan(try homeScroll(in: window).contentView.bounds.minY, top + 600)

        try await submitSearch(from: 5)
        table.selectRowIndexes([1], byExtendingSelection: false)
        await layout(window)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(try homeScroll(in: window).contentView.bounds.minY, top)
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
}
