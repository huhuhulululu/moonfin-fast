import Foundation
import XCTest
@testable import VeleCore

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
}
