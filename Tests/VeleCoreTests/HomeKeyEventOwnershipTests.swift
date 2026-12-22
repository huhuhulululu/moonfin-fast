import Foundation
import XCTest
@testable import VeleCore

#if canImport(AppKit)
import AppKit
#endif

final class HomeKeyEventOwnershipTests: XCTestCase {
    // MARK: - Cross-platform ownership decision tests

    func testPureDecisionRequiresKeyHostWindowOwnership() {
        XCTAssertEqual(
            HomeKeyEventOwnership.decide(
                eventBelongsToKeyHostWindow: false,
                isModalPresented: false,
                isSheetWindow: false,
                modifiers: .command,
                charactersIgnoringModifiers: "f",
                keyCode: 3,
                canHandleEscape: false
            ),
            .passThrough
        )

        XCTAssertEqual(
            HomeKeyEventOwnership.decide(
                eventBelongsToKeyHostWindow: false,
                isModalPresented: false,
                isSheetWindow: false,
                modifiers: [],
                charactersIgnoringModifiers: "\u{1B}",
                keyCode: HomeKeyEventOwnership.escapeKeyCode,
                canHandleEscape: true
            ),
            .passThrough
        )

        XCTAssertEqual(
            HomeKeyEventOwnership.decide(
                eventBelongsToKeyHostWindow: true,
                isModalPresented: false,
                isSheetWindow: false,
                modifiers: .command,
                charactersIgnoringModifiers: "f",
                keyCode: 3,
                canHandleEscape: false
            ),
            .focusSearch
        )

        XCTAssertEqual(
            HomeKeyEventOwnership.decide(
                eventBelongsToKeyHostWindow: true,
                isModalPresented: false,
                isSheetWindow: false,
                modifiers: [],
                charactersIgnoringModifiers: "\u{1B}",
                keyCode: HomeKeyEventOwnership.escapeKeyCode,
                canHandleEscape: true
            ),
            .escape
        )
    }

    #if canImport(AppKit)
    private final class SheetTestWindow: NSWindow {
        weak var fakeSheetParent: NSWindow?

        override var sheetParent: NSWindow? {
            fakeSheetParent
        }
    }

    @MainActor
    private func makeIsolatedWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func makeIsolatedSheetWindow(parent: NSWindow) -> SheetTestWindow {
        _ = NSApplication.shared
        let window = SheetTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.fakeSheetParent = parent
        return window
    }

    @MainActor
    private func makeKeyEvent(
        window: NSWindow?,
        modifiers: NSEvent.ModifierFlags,
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        keyCode: UInt16
    ) throws -> NSEvent {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
        if let window {
            XCTAssertTrue(
                event.window === window,
                "Synthetic key event must resolve to its target isolated NSWindow"
            )
        } else {
            XCTAssertNil(event.window, "Synthetic key event without a window must have nil event.window")
        }
        return event
    }

    @MainActor
    private func makeCmdFEvent(window: NSWindow?, extraModifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try makeKeyEvent(
            window: window,
            modifiers: extraModifiers.union(.command),
            characters: "f",
            charactersIgnoringModifiers: "f",
            keyCode: 3
        )
    }

    @MainActor
    private func makeEscapeEvent(window: NSWindow?, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try makeKeyEvent(
            window: window,
            modifiers: modifiers,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            keyCode: HomeKeyEventOwnership.escapeKeyCode
        )
    }

    @MainActor
    private func dispatchThroughLocalMonitors(
        _ event: NSEvent,
        handlers: [HomeKeyEventHandler]
    ) -> NSEvent? {
        var current: NSEvent? = event
        for handler in handlers {
            guard let activeEvent = current else { break }
            current = handler.handle(activeEvent)
        }
        return current
    }

    @MainActor
    private func makeActiveSearchState(query: String) -> HomeSearchState {
        var state = HomeSearchState()
        state.focusSearch()
        _ = state.updateQuery(query)
        _ = state.submitSearch()
        XCTAssertTrue(state.isShowingSearch)
        XCTAssertTrue(state.canHandleEscape)
        return state
    }

    @MainActor
    private func assertK1CmdF(
        keyIsWindowA: Bool,
        handlerAFirst: Bool
    ) throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()
        let keyWindow = keyIsWindowA ? windowA : windowB

        var focusCountA = 0
        var focusCountB = 0

        let handlerA = HomeKeyEventHandler(
            hostWindow: windowA,
            isKeyWindow: { $0 === keyWindow },
            onFocusSearch: { focusCountA += 1 }
        )
        let handlerB = HomeKeyEventHandler(
            hostWindow: windowB,
            isKeyWindow: { $0 === keyWindow },
            onFocusSearch: { focusCountB += 1 }
        )

        let event = try makeCmdFEvent(window: keyWindow)
        let handlers = handlerAFirst ? [handlerA, handlerB] : [handlerB, handlerA]
        let remaining = dispatchThroughLocalMonitors(event, handlers: handlers)

        XCTAssertNil(remaining, "Cmd-F for the key window should be consumed by its own handler")
        XCTAssertEqual(focusCountA, keyIsWindowA ? 1 : 0)
        XCTAssertEqual(focusCountB, keyIsWindowA ? 0 : 1)
    }

    @MainActor
    private func assertK2Escape(
        keyIsWindowA: Bool,
        handlerAFirst: Bool
    ) throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()
        let keyWindow = keyIsWindowA ? windowA : windowB

        var stateA = makeActiveSearchState(query: "synthetic-alpha")
        var stateB = makeActiveSearchState(query: "synthetic-beta")
        let initialStateA = stateA
        let initialStateB = stateB

        var escapeCountA = 0
        var escapeCountB = 0

        let handlerA = HomeKeyEventHandler(
            hostWindow: windowA,
            isKeyWindow: { $0 === keyWindow },
            canHandleEscape: { stateA.canHandleEscape },
            onEscape: {
                escapeCountA += 1
                _ = stateA.escape()
            }
        )
        let handlerB = HomeKeyEventHandler(
            hostWindow: windowB,
            isKeyWindow: { $0 === keyWindow },
            canHandleEscape: { stateB.canHandleEscape },
            onEscape: {
                escapeCountB += 1
                _ = stateB.escape()
            }
        )

        let event = try makeEscapeEvent(window: keyWindow)
        let handlers = handlerAFirst ? [handlerA, handlerB] : [handlerB, handlerA]
        let remaining = dispatchThroughLocalMonitors(event, handlers: handlers)

        XCTAssertNil(remaining, "Escape for the key window should be consumed by its own handler")
        XCTAssertEqual(escapeCountA, keyIsWindowA ? 1 : 0)
        XCTAssertEqual(escapeCountB, keyIsWindowA ? 0 : 1)

        if keyIsWindowA {
            XCTAssertFalse(stateA.isShowingSearch)
            XCTAssertEqual(stateA.query, "")
            XCTAssertEqual(stateB, initialStateB, "Window B search state must remain unchanged")
        } else {
            XCTAssertFalse(stateB.isShowingSearch)
            XCTAssertEqual(stateB.query, "")
            XCTAssertEqual(stateA, initialStateA, "Window A search state must remain unchanged")
        }
    }

    // MARK: - K1: Two-window Cmd-F ownership

    @MainActor
    func testK1CmdFKeyWindowA_HandlerOrderAB() throws {
        try assertK1CmdF(keyIsWindowA: true, handlerAFirst: true)
    }

    @MainActor
    func testK1CmdFKeyWindowA_HandlerOrderBA() throws {
        try assertK1CmdF(keyIsWindowA: true, handlerAFirst: false)
    }

    @MainActor
    func testK1CmdFKeyWindowB_HandlerOrderAB() throws {
        try assertK1CmdF(keyIsWindowA: false, handlerAFirst: true)
    }

    @MainActor
    func testK1CmdFKeyWindowB_HandlerOrderBA() throws {
        try assertK1CmdF(keyIsWindowA: false, handlerAFirst: false)
    }

    // MARK: - K2: Two-window Escape ownership

    @MainActor
    func testK2EscapeKeyWindowA_HandlerOrderAB() throws {
        try assertK2Escape(keyIsWindowA: true, handlerAFirst: true)
    }

    @MainActor
    func testK2EscapeKeyWindowA_HandlerOrderBA() throws {
        try assertK2Escape(keyIsWindowA: true, handlerAFirst: false)
    }

    @MainActor
    func testK2EscapeKeyWindowB_HandlerOrderAB() throws {
        try assertK2Escape(keyIsWindowA: false, handlerAFirst: true)
    }

    @MainActor
    func testK2EscapeKeyWindowB_HandlerOrderBA() throws {
        try assertK2Escape(keyIsWindowA: false, handlerAFirst: false)
    }

    // MARK: - K3: Non-owned, windowless, non-key, and unknown-host events pass through

    @MainActor
    func testK3EventWithoutWindowPassesThroughBoth() throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()

        var focusA = 0
        var escapeA = 0
        var focusB = 0
        var escapeB = 0

        let handlerA = HomeKeyEventHandler(
            hostWindow: windowA,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focusA += 1 },
            onEscape: { escapeA += 1 }
        )
        let handlerB = HomeKeyEventHandler(
            hostWindow: windowB,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focusB += 1 },
            onEscape: { escapeB += 1 }
        )

        let cmdF = try makeCmdFEvent(window: nil)
        let escape = try makeEscapeEvent(window: nil)

        XCTAssertTrue(dispatchThroughLocalMonitors(cmdF, handlers: [handlerA, handlerB]) === cmdF)
        XCTAssertTrue(dispatchThroughLocalMonitors(escape, handlers: [handlerA, handlerB]) === escape)
        XCTAssertEqual(focusA, 0)
        XCTAssertEqual(escapeA, 0)
        XCTAssertEqual(focusB, 0)
        XCTAssertEqual(escapeB, 0)
    }

    @MainActor
    func testK3EventForNonKeyWindowPassesThroughBoth() throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()

        var focusA = 0
        var escapeA = 0
        var focusB = 0
        var escapeB = 0

        let handlerA = HomeKeyEventHandler(
            hostWindow: windowA,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focusA += 1 },
            onEscape: { escapeA += 1 }
        )
        let handlerB = HomeKeyEventHandler(
            hostWindow: windowB,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focusB += 1 },
            onEscape: { escapeB += 1 }
        )

        let cmdFForNonKeyB = try makeCmdFEvent(window: windowB)
        let escapeForNonKeyB = try makeEscapeEvent(window: windowB)

        XCTAssertTrue(dispatchThroughLocalMonitors(cmdFForNonKeyB, handlers: [handlerA, handlerB]) === cmdFForNonKeyB)
        XCTAssertTrue(dispatchThroughLocalMonitors(cmdFForNonKeyB, handlers: [handlerB, handlerA]) === cmdFForNonKeyB)
        XCTAssertTrue(dispatchThroughLocalMonitors(escapeForNonKeyB, handlers: [handlerA, handlerB]) === escapeForNonKeyB)
        XCTAssertTrue(dispatchThroughLocalMonitors(escapeForNonKeyB, handlers: [handlerB, handlerA]) === escapeForNonKeyB)
        XCTAssertEqual(focusA, 0)
        XCTAssertEqual(escapeA, 0)
        XCTAssertEqual(focusB, 0)
        XCTAssertEqual(escapeB, 0)
    }

    @MainActor
    func testK3HandlerWithUnknownHostPassesThrough() throws {
        let windowA = makeIsolatedWindow()

        var focus1 = 0
        var escape1 = 0
        var focus2 = 0
        var escape2 = 0

        let unknownHostHandler1 = HomeKeyEventHandler(
            hostWindow: nil,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focus1 += 1 },
            onEscape: { escape1 += 1 }
        )
        let unknownHostHandler2 = HomeKeyEventHandler(
            hostWindow: nil,
            isKeyWindow: { $0 === windowA },
            canHandleEscape: { true },
            onFocusSearch: { focus2 += 1 },
            onEscape: { escape2 += 1 }
        )

        let cmdF = try makeCmdFEvent(window: windowA)
        let escape = try makeEscapeEvent(window: windowA)

        XCTAssertTrue(
            dispatchThroughLocalMonitors(cmdF, handlers: [unknownHostHandler1, unknownHostHandler2]) === cmdF
        )
        XCTAssertTrue(
            dispatchThroughLocalMonitors(escape, handlers: [unknownHostHandler1, unknownHostHandler2]) === escape
        )
        XCTAssertEqual(focus1, 0)
        XCTAssertEqual(escape1, 0)
        XCTAssertEqual(focus2, 0)
        XCTAssertEqual(escape2, 0)
    }

    // MARK: - K4 (Control): Single key window & existing rules

    @MainActor
    func testK4SingleKeyWindowCmdFAndEscapeControl() throws {
        let window = makeIsolatedWindow()
        var canEscape = true
        var focusCount = 0
        var escapeCount = 0

        let handler = HomeKeyEventHandler(
            hostWindow: window,
            isKeyWindow: { $0 === window },
            canHandleEscape: { canEscape },
            isModalPresented: { false },
            onFocusSearch: { focusCount += 1 },
            onEscape: { escapeCount += 1 }
        )

        let cmdF = try makeCmdFEvent(window: window)
        XCTAssertNil(handler.handle(cmdF))
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(escapeCount, 0)

        let escapeWhenActive = try makeEscapeEvent(window: window)
        XCTAssertNil(handler.handle(escapeWhenActive))
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(escapeCount, 1)

        canEscape = false
        let escapeWhenInactive = try makeEscapeEvent(window: window)
        XCTAssertTrue(handler.handle(escapeWhenInactive) === escapeWhenInactive)
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(escapeCount, 1)
    }

    @MainActor
    func testK4OtherKeysAndExtraModifiersPassThroughControl() throws {
        let window = makeIsolatedWindow()
        var focusCount = 0
        var escapeCount = 0

        let handler = HomeKeyEventHandler(
            hostWindow: window,
            isKeyWindow: { $0 === window },
            canHandleEscape: { true },
            isModalPresented: { false },
            onFocusSearch: { focusCount += 1 },
            onEscape: { escapeCount += 1 }
        )

        let plainF = try makeKeyEvent(window: window, modifiers: [], characters: "f", keyCode: 3)
        let cmdShiftF = try makeCmdFEvent(window: window, extraModifiers: .shift)
        let cmdK = try makeKeyEvent(window: window, modifiers: .command, characters: "k", keyCode: 40)
        let optionEscape = try makeEscapeEvent(window: window, modifiers: .option)

        XCTAssertTrue(handler.handle(plainF) === plainF)
        XCTAssertTrue(handler.handle(cmdShiftF) === cmdShiftF)
        XCTAssertTrue(handler.handle(cmdK) === cmdK)
        XCTAssertTrue(handler.handle(optionEscape) === optionEscape)
        XCTAssertEqual(focusCount, 0)
        XCTAssertEqual(escapeCount, 0)
    }

    @MainActor
    func testK4ModalAndSheetRulesPassThroughControl() throws {
        let parentWindow = makeIsolatedWindow()
        var modalPresented = true
        var focusCount = 0
        var escapeCount = 0

        let modalHandler = HomeKeyEventHandler(
            hostWindow: parentWindow,
            isKeyWindow: { $0 === parentWindow },
            canHandleEscape: { true },
            isModalPresented: { modalPresented },
            onFocusSearch: { focusCount += 1 },
            onEscape: { escapeCount += 1 }
        )

        let modalCmdF = try makeCmdFEvent(window: parentWindow)
        let modalEscape = try makeEscapeEvent(window: parentWindow)
        XCTAssertTrue(modalHandler.handle(modalCmdF) === modalCmdF)
        XCTAssertTrue(modalHandler.handle(modalEscape) === modalEscape)
        XCTAssertEqual(focusCount, 0)
        XCTAssertEqual(escapeCount, 0)

        modalPresented = false
        let sheetWindow = makeIsolatedSheetWindow(parent: parentWindow)
        let sheetHandler = HomeKeyEventHandler(
            hostWindow: sheetWindow,
            isKeyWindow: { $0 === sheetWindow },
            canHandleEscape: { true },
            isModalPresented: { false },
            onFocusSearch: { focusCount += 1 },
            onEscape: { escapeCount += 1 }
        )

        let sheetCmdF = try makeCmdFEvent(window: sheetWindow)
        let sheetEscape = try makeEscapeEvent(window: sheetWindow)
        XCTAssertTrue(sheetHandler.handle(sheetCmdF) === sheetCmdF)
        XCTAssertTrue(sheetHandler.handle(sheetEscape) === sheetEscape)
        XCTAssertEqual(focusCount, 0)
        XCTAssertEqual(escapeCount, 0)
    }

    // MARK: - View-learned weak host window & reparenting

    @MainActor
    func testHostWindowTrackingViewFollowsWindowMovesAndWeaklyHoldsWindow() throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()
        var keyWindow: NSWindow? = windowA
        var focusCount = 0

        let handler = HomeKeyEventHandler(
            isKeyWindow: { window in
                guard let keyWindow else { return false }
                return window === keyWindow
            },
            onFocusSearch: { focusCount += 1 }
        )
        let trackingView = HomeHostWindowTrackingView()
        trackingView.onWindowChange = { [weak handler] window in
            handler?.setHostWindow(window)
        }

        XCTAssertNil(handler.hostWindow)
        let cmdFForA = try makeCmdFEvent(window: windowA)
        XCTAssertTrue(handler.handle(cmdFForA) === cmdFForA, "Detached view must not consume events")
        XCTAssertEqual(focusCount, 0)

        // Attach to window A
        windowA.contentView?.addSubview(trackingView)
        XCTAssertTrue(handler.hostWindow === windowA)
        XCTAssertNil(handler.handle(cmdFForA))
        XCTAssertEqual(focusCount, 1)

        // Move the view to window B
        windowB.contentView?.addSubview(trackingView)
        XCTAssertTrue(handler.hostWindow === windowB)

        // Window A is still key: handler now belongs to B, so it must pass A's event through
        XCTAssertTrue(handler.handle(cmdFForA) === cmdFForA)
        XCTAssertEqual(focusCount, 1)

        // Window B becomes key: handler now consumes B's Cmd-F
        keyWindow = windowB
        let cmdFForB = try makeCmdFEvent(window: windowB)
        XCTAssertNil(handler.handle(cmdFForB))
        XCTAssertEqual(focusCount, 2)

        // Remove from window B: host window returns to nil
        trackingView.removeFromSuperview()
        XCTAssertNil(handler.hostWindow)
        XCTAssertTrue(handler.handle(cmdFForB) === cmdFForB)
        XCTAssertEqual(focusCount, 2)

        // Weak ownership: handler does not retain its host window
        weak var weakTempWindow: NSWindow?
        autoreleasepool {
            let tempWindow = makeIsolatedWindow()
            weakTempWindow = tempWindow
            handler.setHostWindow(tempWindow)
            XCTAssertTrue(handler.hostWindow === tempWindow)
        }
        XCTAssertNil(weakTempWindow)
        XCTAssertNil(handler.hostWindow)
    }
    #endif
}
