import AppKit
import Foundation
import XCTest
@testable import Vele
@testable import VeleCore

final class HomeWindowSearchFocusTests: XCTestCase {
    private final class SearchToolbarDelegate: NSObject, NSToolbarDelegate {
        static let searchItemIdentifier = NSToolbarItem.Identifier("synthetic.toolbar.search")
        let searchItem: NSSearchToolbarItem

        override init() {
            self.searchItem = NSSearchToolbarItem(itemIdentifier: Self.searchItemIdentifier)
            super.init()
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [Self.searchItemIdentifier]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [Self.searchItemIdentifier]
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            guard itemIdentifier == Self.searchItemIdentifier else { return nil }
            return searchItem
        }
    }

    @MainActor
    private final class WindowHarness {
        let window: NSWindow
        let toolbarDelegate: SearchToolbarDelegate
        let searchItem: NSSearchToolbarItem
        let trackingView: HomeHostWindowTrackingView
        let coordinator: HomeSearchCoordinator
        let handler: HomeKeyEventHandler

        init(
            appState: AppState,
            isKeyWindow: @escaping @MainActor (NSWindow) -> Bool
        ) {
            _ = NSApplication.shared
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false

            let toolbarDelegate = SearchToolbarDelegate()
            let toolbar = NSToolbar(identifier: NSToolbar.Identifier("synthetic.toolbar.\(UUID().uuidString)"))
            toolbar.delegate = toolbarDelegate
            window.toolbar = toolbar

            let coordinator = HomeSearchCoordinator(performSearch: { _ in [] })
            coordinator.bind(appState: appState)

            let handler = HomeKeyEventHandler(
                isKeyWindow: isKeyWindow,
                canHandleEscape: { [weak coordinator] in
                    coordinator?.searchState.canHandleEscape ?? false
                },
                isModalPresented: { false },
                onFocusSearch: { [weak coordinator] in
                    coordinator?.focusSearch()
                },
                onEscape: { [weak coordinator] in
                    coordinator?.escapeSearch()
                }
            )

            let trackingView = HomeHostWindowTrackingView()
            trackingView.onWindowChange = { [weak handler, weak coordinator] currentWindow in
                handler?.setHostWindow(currentWindow)
                coordinator?.setHostWindow(currentWindow)
            }
            window.contentView?.addSubview(trackingView)

            self.window = window
            self.toolbarDelegate = toolbarDelegate
            self.searchItem = toolbarDelegate.searchItem
            self.trackingView = trackingView
            self.coordinator = coordinator
            self.handler = handler
        }

        func detach() {
            trackingView.removeFromSuperview()
            window.toolbar = nil
        }
    }

    private struct FocusEvent {
        let windowID: ObjectIdentifier
        let searchItemID: ObjectIdentifier
        let firstResponderAccepted: Bool
    }

    private struct EndEvent {
        let windowID: ObjectIdentifier
        let searchItemID: ObjectIdentifier
    }

    private var savedMigrationDone: Any?
    private var savedSessionData: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedMigrationDone = defaults.object(forKey: veleMigrationDoneKey)
        savedSessionData = defaults.object(forKey: veleSessionKey)
        defaults.set(true, forKey: veleMigrationDoneKey)
        defaults.removeObject(forKey: veleSessionKey)
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            HomeWindowSearchFocus.resetHooksForTesting()
        }
        let defaults = UserDefaults.standard
        if let savedMigrationDone {
            defaults.set(savedMigrationDone, forKey: veleMigrationDoneKey)
        } else {
            defaults.removeObject(forKey: veleMigrationDoneKey)
        }
        if let savedSessionData {
            defaults.set(savedSessionData, forKey: veleSessionKey)
        } else {
            defaults.removeObject(forKey: veleSessionKey)
        }
        super.tearDown()
    }

    private func syntheticSession(
        serverURL: String = "https://example.invalid/server-a",
        serverName: String = "Server A",
        serverId: String = "server-a",
        userId: String = "user-a",
        userName: String = "User A",
        token: String = "token-a"
    ) -> VeleSession {
        VeleSession(
            serverURL: serverURL,
            serverName: serverName,
            serverId: serverId,
            userId: userId,
            userName: userName,
            token: token
        )
    }

    @MainActor
    private func makeAppState(session: VeleSession) -> AppState {
        let appState = AppState()
        appState.session = session
        return appState
    }

    @MainActor
    private func makeKeyEvent(
        window: NSWindow,
        modifiers: NSEvent.ModifierFlags,
        characters: String,
        keyCode: UInt16
    ) throws -> NSEvent {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
        XCTAssertTrue(event.window === window, "Synthetic key event must resolve to its target NSWindow")
        return event
    }

    @MainActor
    private func makeCmdFEvent(window: NSWindow) throws -> NSEvent {
        try makeKeyEvent(window: window, modifiers: .command, characters: "f", keyCode: 3)
    }

    @MainActor
    private func makeEscapeEvent(window: NSWindow) throws -> NSEvent {
        try makeKeyEvent(
            window: window,
            modifiers: [],
            characters: "\u{1B}",
            keyCode: HomeKeyEventOwnership.escapeKeyCode
        )
    }

    @MainActor
    private func dispatchThroughHandlers(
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
    private func verifySearchToolbarInstalled(in harness: WindowHarness) {
        let items = harness.window.toolbar?.items ?? []
        XCTAssertTrue(
            items.contains(where: { $0 === harness.searchItem }),
            "Window toolbar must hold a real NSSearchToolbarItem"
        )
        XCTAssertTrue(harness.handler.hostWindow === harness.window)
        XCTAssertTrue(harness.coordinator.hostWindow === harness.window)
        XCTAssertFalse(harness.window.isVisible, "Test window must never be ordered front")
        XCTAssertFalse(harness.window.isKeyWindow, "Test window must never be made key")
    }

    @MainActor
    private func isSearchFieldFirstResponder(in window: NSWindow, searchItem: NSSearchToolbarItem) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder === searchItem.searchField {
            return true
        }
        if let textView = responder as? NSTextView,
           textView.delegate as AnyObject? === searchItem.searchField {
            return true
        }
        return false
    }

    @MainActor
    private func assertF1CmdFTargetPreservedWhenActiveWindowSwitches(targetIsWindowA: Bool) throws {
        let appState = makeAppState(session: syntheticSession())
        weak var activeWindow: NSWindow?

        let harnessA = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        let harnessB = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        defer {
            harnessA.detach()
            harnessB.detach()
        }
        verifySearchToolbarInstalled(in: harnessA)
        verifySearchToolbarInstalled(in: harnessB)

        let targetHarness = targetIsWindowA ? harnessA : harnessB
        let otherHarness = targetIsWindowA ? harnessB : harnessA
        activeWindow = targetHarness.window

        var focusEvents: [FocusEvent] = []
        var deferredWork: [@MainActor () -> Void] = []

        HomeWindowSearchFocus.scheduleDeferred = { work in
            deferredWork.append(work)
        }
        HomeWindowSearchFocus.performFocus = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformFocus(in: window, searchItem: searchItem)
            focusEvents.append(
                FocusEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem),
                    firstResponderAccepted: self.isSearchFieldFirstResponder(in: window, searchItem: searchItem)
                )
            )
        }

        let cmdF = try makeCmdFEvent(window: targetHarness.window)
        let remaining = dispatchThroughHandlers(cmdF, handlers: [harnessA.handler, harnessB.handler])
        XCTAssertNil(remaining, "Cmd-F for target window must be consumed")

        XCTAssertTrue(targetHarness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(targetHarness.coordinator.searchState.focusRevision, 1)
        XCTAssertFalse(otherHarness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(otherHarness.coordinator.searchState.focusRevision, 0)

        // Immediate step acted on the target window only.
        XCTAssertEqual(focusEvents.count, 1)
        XCTAssertEqual(focusEvents[0].windowID, ObjectIdentifier(targetHarness.window))
        XCTAssertEqual(focusEvents[0].searchItemID, ObjectIdentifier(targetHarness.searchItem))
        XCTAssertEqual(deferredWork.count, 1, "Deferred focus step must be scheduled")

        // The other window becomes active before the deferred step runs.
        activeWindow = otherHarness.window

        let pending = deferredWork
        deferredWork.removeAll()
        for work in pending {
            work()
        }

        // Both immediate and deferred steps must act on the target window; the other window is never touched.
        XCTAssertEqual(focusEvents.count, 2)
        XCTAssertEqual(
            focusEvents.map(\.windowID),
            [ObjectIdentifier(targetHarness.window), ObjectIdentifier(targetHarness.window)],
            "Both immediate and deferred focus steps must target the requesting host window"
        )
        XCTAssertEqual(
            focusEvents.map(\.searchItemID),
            [ObjectIdentifier(targetHarness.searchItem), ObjectIdentifier(targetHarness.searchItem)],
            "Both focus steps must target the requesting window's NSSearchToolbarItem"
        )
        XCTAssertFalse(
            focusEvents.contains(where: { $0.windowID == ObjectIdentifier(otherHarness.window) }),
            "Other window's search field must never be touched"
        )
        XCTAssertFalse(
            isSearchFieldFirstResponder(in: otherHarness.window, searchItem: otherHarness.searchItem),
            "Other window must never acquire search field first responder"
        )
    }

    // MARK: - F1: Active window switch before deferred focus step

    @MainActor
    func testF1CmdFInWindowAStaysOnWindowAWhenWindowBBecomesActiveBeforeDeferredStep() throws {
        try assertF1CmdFTargetPreservedWhenActiveWindowSwitches(targetIsWindowA: true)
    }

    @MainActor
    func testF1SwappedCmdFInWindowBStaysOnWindowBWhenWindowABecomesActiveBeforeDeferredStep() throws {
        try assertF1CmdFTargetPreservedWhenActiveWindowSwitches(targetIsWindowA: false)
    }

    // MARK: - F2: Clear, Escape, and session change end only the owning window's search interaction

    @MainActor
    func testF2ClearEscapeAndSessionChangeInCoordinatorAEndOnlyWindowA() throws {
        let sessionA = syntheticSession(
            serverURL: "https://example.invalid/server-a",
            serverId: "server-a",
            userId: "user-a",
            token: "token-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://example.invalid/server-b",
            serverId: "server-b",
            userId: "user-b",
            token: "token-b"
        )
        let appStateA = makeAppState(session: sessionA)
        let appStateB = makeAppState(session: sessionA)
        weak var activeWindow: NSWindow?

        let harnessA = WindowHarness(appState: appStateA, isKeyWindow: { $0 === activeWindow })
        let harnessB = WindowHarness(appState: appStateB, isKeyWindow: { $0 === activeWindow })
        defer {
            harnessA.detach()
            harnessB.detach()
        }
        verifySearchToolbarInstalled(in: harnessA)
        verifySearchToolbarInstalled(in: harnessB)

        var endEvents: [EndEvent] = []
        HomeWindowSearchFocus.scheduleDeferred = { _ in }
        HomeWindowSearchFocus.performEndSearchInteraction = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformEndSearchInteraction(in: window, searchItem: searchItem)
            endEvents.append(
                EndEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem)
                )
            )
        }

        // 1. Clear in A while B is active -> ends only A.
        activeWindow = harnessB.window
        harnessB.coordinator.focusSearch()
        let windowBHadFirstResponder = isSearchFieldFirstResponder(
            in: harnessB.window,
            searchItem: harnessB.searchItem
        )
        harnessA.coordinator.focusSearch()
        harnessA.coordinator.queryBinding.wrappedValue = "alpha"
        harnessA.coordinator.clearSearch()

        XCTAssertEqual(endEvents.count, 1)
        XCTAssertEqual(endEvents[0].windowID, ObjectIdentifier(harnessA.window), "Clear in A must end A's search interaction")
        XCTAssertEqual(endEvents[0].searchItemID, ObjectIdentifier(harnessA.searchItem))
        XCTAssertFalse(isSearchFieldFirstResponder(in: harnessA.window, searchItem: harnessA.searchItem))
        if windowBHadFirstResponder {
            XCTAssertTrue(
                isSearchFieldFirstResponder(in: harnessB.window, searchItem: harnessB.searchItem),
                "Clear in A must leave B's search field first responder untouched"
            )
        }

        // 2. Escape handled through A's handler (A active) -> ends only A.
        endEvents.removeAll()
        activeWindow = harnessA.window
        harnessA.coordinator.focusSearch()
        harnessA.coordinator.queryBinding.wrappedValue = "alpha-esc"
        let escapeA = try makeEscapeEvent(window: harnessA.window)
        XCTAssertNil(dispatchThroughHandlers(escapeA, handlers: [harnessA.handler, harnessB.handler]))
        XCTAssertEqual(endEvents.count, 1)
        XCTAssertEqual(endEvents[0].windowID, ObjectIdentifier(harnessA.window))
        XCTAssertEqual(endEvents[0].searchItemID, ObjectIdentifier(harnessA.searchItem))

        // 3. Escape invoked on A's coordinator while B is active -> still ends only A.
        endEvents.removeAll()
        activeWindow = harnessB.window
        harnessA.coordinator.focusSearch()
        harnessA.coordinator.escapeSearch()
        XCTAssertEqual(endEvents.count, 1)
        XCTAssertEqual(endEvents[0].windowID, ObjectIdentifier(harnessA.window), "Escape in A must end A's search interaction even if B is active")
        XCTAssertEqual(endEvents[0].searchItemID, ObjectIdentifier(harnessA.searchItem))

        // 4. Session change in A's coordinator while B is active -> ends only A.
        endEvents.removeAll()
        activeWindow = harnessB.window
        harnessA.coordinator.focusSearch()
        harnessA.coordinator.handleSessionChange(to: HomeSearchSessionKey(session: sessionB))
        XCTAssertEqual(endEvents.count, 1)
        XCTAssertEqual(endEvents[0].windowID, ObjectIdentifier(harnessA.window), "Session change in A must end A's search interaction")
        XCTAssertEqual(endEvents[0].searchItemID, ObjectIdentifier(harnessA.searchItem))
    }

    @MainActor
    func testF2SharedAppStateSessionChangeEndsEachWindowsOwnSearchInteraction() {
        let sessionA = syntheticSession(
            serverURL: "https://example.invalid/server-a",
            serverId: "server-a",
            userId: "user-a",
            token: "token-a"
        )
        let sessionB = syntheticSession(
            serverURL: "https://example.invalid/server-b",
            serverId: "server-b",
            userId: "user-b",
            token: "token-b"
        )
        let sharedAppState = makeAppState(session: sessionA)
        weak var activeWindow: NSWindow?

        let harnessA = WindowHarness(appState: sharedAppState, isKeyWindow: { $0 === activeWindow })
        let harnessB = WindowHarness(appState: sharedAppState, isKeyWindow: { $0 === activeWindow })
        defer {
            harnessA.detach()
            harnessB.detach()
        }
        verifySearchToolbarInstalled(in: harnessA)
        verifySearchToolbarInstalled(in: harnessB)

        var endEvents: [EndEvent] = []
        HomeWindowSearchFocus.scheduleDeferred = { _ in }
        HomeWindowSearchFocus.performEndSearchInteraction = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformEndSearchInteraction(in: window, searchItem: searchItem)
            endEvents.append(
                EndEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem)
                )
            )
        }

        // Account switch while B is active: both A and B end their own search interaction once.
        activeWindow = harnessB.window
        harnessA.coordinator.focusSearch()
        harnessB.coordinator.focusSearch()
        sharedAppState.session = sessionB

        XCTAssertEqual(endEvents.count, 2, "Shared AppState session switch must end each window once")
        XCTAssertEqual(
            endEvents.filter { $0.windowID == ObjectIdentifier(harnessA.window) && $0.searchItemID == ObjectIdentifier(harnessA.searchItem) }.count,
            1,
            "Window A's search interaction must be ended once on account switch"
        )
        XCTAssertEqual(
            endEvents.filter { $0.windowID == ObjectIdentifier(harnessB.window) && $0.searchItemID == ObjectIdentifier(harnessB.searchItem) }.count,
            1,
            "Window B's search interaction must be ended once on account switch"
        )

        // Logout while A is active: both A and B end their own search interaction once.
        endEvents.removeAll()
        activeWindow = harnessA.window
        harnessA.coordinator.focusSearch()
        harnessB.coordinator.focusSearch()
        sharedAppState.logout()

        XCTAssertEqual(endEvents.count, 2, "Shared AppState logout must end each window once")
        XCTAssertEqual(
            endEvents.filter { $0.windowID == ObjectIdentifier(harnessA.window) && $0.searchItemID == ObjectIdentifier(harnessA.searchItem) }.count,
            1,
            "Window A's search interaction must be ended once on logout"
        )
        XCTAssertEqual(
            endEvents.filter { $0.windowID == ObjectIdentifier(harnessB.window) && $0.searchItemID == ObjectIdentifier(harnessB.searchItem) }.count,
            1,
            "Window B's search interaction must be ended once on logout"
        )
    }

    // MARK: - F3: Released window or unknown host window focuses nothing, never falls back, no crash

    @MainActor
    func testF3ReleasedWindowBeforeDeferredStepFocusesNothingAndDoesNotCrash() throws {
        let appState = makeAppState(session: syntheticSession())
        weak var activeWindow: NSWindow?

        let harnessB = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        defer {
            harnessB.detach()
        }
        verifySearchToolbarInstalled(in: harnessB)

        var focusEvents: [FocusEvent] = []
        var deferredWork: [@MainActor () -> Void] = []

        HomeWindowSearchFocus.scheduleDeferred = { work in
            deferredWork.append(work)
        }
        HomeWindowSearchFocus.performFocus = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformFocus(in: window, searchItem: searchItem)
            focusEvents.append(
                FocusEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem),
                    firstResponderAccepted: self.isSearchFieldFirstResponder(in: window, searchItem: searchItem)
                )
            )
        }

        weak var weakWindowA: NSWindow?
        var windowAID: ObjectIdentifier?

        try autoreleasepool {
            let harnessA = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
            verifySearchToolbarInstalled(in: harnessA)
            weakWindowA = harnessA.window
            windowAID = ObjectIdentifier(harnessA.window)
            activeWindow = harnessA.window

            let cmdF = try makeCmdFEvent(window: harnessA.window)
            XCTAssertNil(dispatchThroughHandlers(cmdF, handlers: [harnessA.handler, harnessB.handler]))
            XCTAssertEqual(focusEvents.count, 1)
            XCTAssertEqual(focusEvents[0].windowID, windowAID)
            XCTAssertEqual(deferredWork.count, 1)

            harnessA.detach()
            activeWindow = nil
        }

        XCTAssertNil(weakWindowA, "Window A must be deallocated before the deferred step runs")

        // Make B the active window so any fallback would wrongly hit B.
        activeWindow = harnessB.window
        focusEvents.removeAll()

        let pending = deferredWork
        deferredWork.removeAll()
        for work in pending {
            work()
        }

        XCTAssertTrue(focusEvents.isEmpty, "Released window must not focus any window in the deferred step")
    }

    @MainActor
    func testF3UnknownHostWindowFocusesAndEndsNothingEvenWhenAnotherWindowIsActive() {
        let sessionA = syntheticSession(serverId: "server-a", userId: "user-a")
        let sessionB = syntheticSession(serverId: "server-b", userId: "user-b")
        let appState = makeAppState(session: sessionA)
        weak var activeWindow: NSWindow?

        let harnessB = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        defer {
            harnessB.detach()
        }
        verifySearchToolbarInstalled(in: harnessB)
        activeWindow = harnessB.window

        let detachedCoordinator = HomeSearchCoordinator(performSearch: { _ in [] })
        detachedCoordinator.bind(appState: appState)
        XCTAssertNil(detachedCoordinator.hostWindow)

        var focusEvents: [FocusEvent] = []
        var endEvents: [EndEvent] = []
        var deferredWork: [@MainActor () -> Void] = []

        HomeWindowSearchFocus.scheduleDeferred = { work in
            deferredWork.append(work)
        }
        HomeWindowSearchFocus.performFocus = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformFocus(in: window, searchItem: searchItem)
            focusEvents.append(
                FocusEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem),
                    firstResponderAccepted: self.isSearchFieldFirstResponder(in: window, searchItem: searchItem)
                )
            )
        }
        HomeWindowSearchFocus.performEndSearchInteraction = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformEndSearchInteraction(in: window, searchItem: searchItem)
            endEvents.append(
                EndEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem)
                )
            )
        }

        detachedCoordinator.focusSearch()
        for work in deferredWork {
            work()
        }
        deferredWork.removeAll()

        detachedCoordinator.clearSearch()
        detachedCoordinator.escapeSearch()
        detachedCoordinator.handleSessionChange(to: HomeSearchSessionKey(session: sessionB))

        // Also verify a previously attached coordinator whose tracking view leaves its window becomes unknown-host.
        let transientHarness = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        verifySearchToolbarInstalled(in: transientHarness)
        transientHarness.trackingView.removeFromSuperview()
        XCTAssertNil(transientHarness.coordinator.hostWindow)
        XCTAssertNil(transientHarness.handler.hostWindow)
        transientHarness.coordinator.focusSearch()
        for work in deferredWork {
            work()
        }
        deferredWork.removeAll()
        transientHarness.coordinator.clearSearch()
        transientHarness.coordinator.escapeSearch()
        transientHarness.window.toolbar = nil

        XCTAssertTrue(focusEvents.isEmpty, "Coordinator without a host window must never focus another window")
        XCTAssertTrue(endEvents.isEmpty, "Coordinator without a host window must never end another window's search")
    }

    // MARK: - F4 (Control): Single window focus, repeat focus, clear, and Escape

    @MainActor
    func testF4ControlSingleWindowFocusRepeatFocusClearAndEscape() async throws {
        let appState = makeAppState(session: syntheticSession())
        weak var activeWindow: NSWindow?

        let harness = WindowHarness(appState: appState, isKeyWindow: { $0 === activeWindow })
        defer {
            harness.detach()
        }
        verifySearchToolbarInstalled(in: harness)
        activeWindow = harness.window

        var focusEvents: [FocusEvent] = []
        var endEvents: [EndEvent] = []
        var expectedFocusCount = 0
        var focusWaiter: CheckedContinuation<Void, Never>?

        // Uses production defaultScheduleDeferred (real Task { @MainActor in ... }) with continuation sync (no sleep).
        HomeWindowSearchFocus.performFocus = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformFocus(in: window, searchItem: searchItem)
            focusEvents.append(
                FocusEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem),
                    firstResponderAccepted: self.isSearchFieldFirstResponder(in: window, searchItem: searchItem)
                )
            )
            if focusEvents.count >= expectedFocusCount, let waiter = focusWaiter {
                focusWaiter = nil
                waiter.resume()
            }
        }
        HomeWindowSearchFocus.performEndSearchInteraction = { window, searchItem in
            HomeWindowSearchFocus.defaultPerformEndSearchInteraction(in: window, searchItem: searchItem)
            endEvents.append(
                EndEvent(
                    windowID: ObjectIdentifier(window),
                    searchItemID: ObjectIdentifier(searchItem)
                )
            )
        }

        func waitForFocusCount(_ count: Int) async {
            if focusEvents.count >= count { return }
            expectedFocusCount = count
            await withCheckedContinuation { continuation in
                focusWaiter = continuation
            }
        }

        // Initial Cmd-F: immediate + deferred focus on the single window.
        let cmdF1 = try makeCmdFEvent(window: harness.window)
        XCTAssertNil(harness.handler.handle(cmdF1))
        XCTAssertTrue(harness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(harness.coordinator.searchState.focusRevision, 1)
        await waitForFocusCount(2)
        XCTAssertEqual(focusEvents.count, 2)
        XCTAssertEqual(
            focusEvents.map(\.windowID),
            [ObjectIdentifier(harness.window), ObjectIdentifier(harness.window)]
        )

        // Repeat Cmd-F: increments focusRevision and focuses again (immediate + deferred).
        let cmdF2 = try makeCmdFEvent(window: harness.window)
        XCTAssertNil(harness.handler.handle(cmdF2))
        XCTAssertTrue(harness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(harness.coordinator.searchState.focusRevision, 2)
        await waitForFocusCount(4)
        XCTAssertEqual(focusEvents.count, 4)
        XCTAssertTrue(focusEvents.allSatisfy { $0.windowID == ObjectIdentifier(harness.window) })
        XCTAssertTrue(focusEvents.allSatisfy { $0.searchItemID == ObjectIdentifier(harness.searchItem) })

        // Clear resets search state and ends toolbar search interaction on the window.
        harness.coordinator.queryBinding.wrappedValue = "control-query"
        harness.coordinator.clearSearch()
        XCTAssertFalse(harness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(harness.coordinator.searchState.query, "")
        XCTAssertEqual(endEvents.count, 1)
        XCTAssertEqual(endEvents[0].windowID, ObjectIdentifier(harness.window))
        XCTAssertEqual(endEvents[0].searchItemID, ObjectIdentifier(harness.searchItem))
        XCTAssertFalse(isSearchFieldFirstResponder(in: harness.window, searchItem: harness.searchItem))

        // Focus again, then Escape through handler ends search interaction and resets state.
        let cmdF3 = try makeCmdFEvent(window: harness.window)
        XCTAssertNil(harness.handler.handle(cmdF3))
        await waitForFocusCount(6)
        harness.coordinator.queryBinding.wrappedValue = "escape-query"

        let escape1 = try makeEscapeEvent(window: harness.window)
        XCTAssertNil(harness.handler.handle(escape1))
        XCTAssertFalse(harness.coordinator.searchState.isSearchFocused)
        XCTAssertEqual(harness.coordinator.searchState.query, "")
        XCTAssertEqual(endEvents.count, 2)
        XCTAssertEqual(endEvents[1].windowID, ObjectIdentifier(harness.window))
        XCTAssertEqual(endEvents[1].searchItemID, ObjectIdentifier(harness.searchItem))
        XCTAssertFalse(isSearchFieldFirstResponder(in: harness.window, searchItem: harness.searchItem))

        // Escape when search is inactive passes through and does not end interaction again.
        let escape2 = try makeEscapeEvent(window: harness.window)
        XCTAssertTrue(harness.handler.handle(escape2) === escape2)
        XCTAssertEqual(endEvents.count, 2)
    }
}
