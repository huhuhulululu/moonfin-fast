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
