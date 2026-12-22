import Foundation

public enum HomeKeyAction: Equatable, Sendable {
    case passThrough
    case focusSearch
    case escape
}

public struct HomeKeyModifiers: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = HomeKeyModifiers(rawValue: 1 << 0)
    public static let option = HomeKeyModifiers(rawValue: 1 << 1)
    public static let control = HomeKeyModifiers(rawValue: 1 << 2)
    public static let shift = HomeKeyModifiers(rawValue: 1 << 3)
}

public enum HomeKeyEventOwnership {
    public static let escapeKeyCode: UInt16 = 53

    public static func decide(
        eventBelongsToKeyHostWindow: Bool,
        isModalPresented: @autoclosure () -> Bool,
        isSheetWindow: Bool,
        modifiers: HomeKeyModifiers,
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        canHandleEscape: @autoclosure () -> Bool
    ) -> HomeKeyAction {
        guard eventBelongsToKeyHostWindow else {
            return .passThrough
        }
        guard !isModalPresented() else { return .passThrough }
        if isSheetWindow {
            return .passThrough
        }

        if modifiers == .command,
           charactersIgnoringModifiers?.lowercased() == "f" {
            return .focusSearch
        }

        if keyCode == escapeKeyCode,
           modifiers.isEmpty,
           canHandleEscape() {
            return .escape
        }

        return .passThrough
    }
}

#if canImport(AppKit)
import AppKit

public extension HomeKeyModifiers {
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
public final class HomeKeyEventHandler {
    public private(set) weak var hostWindow: NSWindow?
    public var isKeyWindow: @MainActor (NSWindow) -> Bool
    public var canHandleEscape: () -> Bool
    public var isModalPresented: () -> Bool
    public var onFocusSearch: () -> Void
    public var onEscape: () -> Void

    public init(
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

    public func setHostWindow(_ window: NSWindow?) {
        if hostWindow !== window {
            hostWindow = window
        }
    }

    public func handle(_ event: NSEvent) -> NSEvent? {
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
public final class HomeHostWindowTrackingView: NSView {
    public var onWindowChange: ((NSWindow?) -> Void)?

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportCurrentWindow()
    }

    public func reportCurrentWindow() {
        onWindowChange?(window)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
#endif
