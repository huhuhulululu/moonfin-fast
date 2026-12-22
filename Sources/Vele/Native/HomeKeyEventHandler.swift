import AppKit
import VeleCore

extension HomeKeyModifiers {
    init(appKitFlags: NSEvent.ModifierFlags) {
        var result: HomeKeyModifiers = []
        if appKitFlags.contains(.command) { result.insert(.command) }
        if appKitFlags.contains(.option) { result.insert(.option) }
        if appKitFlags.contains(.control) { result.insert(.control) }
        if appKitFlags.contains(.shift) { result.insert(.shift) }
        self = result
    }
}

@MainActor
final class HomeKeyEventHandler {
    private(set) weak var hostWindow: NSWindow?
    var isKeyWindow: @MainActor (NSWindow) -> Bool
    var canHandleEscape: () -> Bool
    var isModalPresented: () -> Bool
    var onFocusSearch: () -> Void
    var onEscape: () -> Void

    init(
        hostWindow: NSWindow? = nil,
        isKeyWindow: @escaping @MainActor (NSWindow) -> Bool = { $0.isKeyWindow },
        canHandleEscape: @escaping () -> Bool = { false },
        isModalPresented: @escaping () -> Bool = { false },
        onFocusSearch: @escaping () -> Void = {},
        onEscape: @escaping () -> Void = {}
    ) {
        self.hostWindow = hostWindow
        self.isKeyWindow = isKeyWindow
        self.canHandleEscape = canHandleEscape
        self.isModalPresented = isModalPresented
        self.onFocusSearch = onFocusSearch
        self.onEscape = onEscape
    }

    func setHostWindow(_ window: NSWindow?) {
        if hostWindow !== window {
            hostWindow = window
        }
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        let eventWindow = event.window
        let belongsToKeyHostWindow: Bool
        if let hostWindow,
           let eventWindow,
           eventWindow === hostWindow,
           isKeyWindow(hostWindow) {
            belongsToKeyHostWindow = true
        } else {
            belongsToKeyHostWindow = false
        }

        let action = HomeKeyEventOwnership.decide(
            eventBelongsToKeyHostWindow: belongsToKeyHostWindow,
            isModalPresented: isModalPresented(),
            isSheetWindow: eventWindow?.sheetParent != nil,
            modifiers: HomeKeyModifiers(appKitFlags: event.modifierFlags),
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            canHandleEscape: canHandleEscape()
        )

        switch action {
        case .passThrough:
            return event
        case .focusSearch:
            onFocusSearch()
            return nil
        case .escape:
            onEscape()
            return nil
        }
    }
}

@MainActor
final class HomeHostWindowTrackingView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportCurrentWindow()
    }

    func reportCurrentWindow() {
        onWindowChange?(window)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
