import Foundation
import XCTest
// Plain import on purpose: the player window lives in another module, so these
// tests must reach the rule through its public API only.
import VeleCore

final class PlaybackSeekTests: XCTestCase {
    private let duration: Double = 120

    private func step(
        _ position: Double,
        _ direction: PlaybackSkipDirection,
        duration: Double? = nil
    ) -> Double {
        PlaybackSeek.positionAfterStep(
            position: position,
            duration: duration ?? self.duration,
            direction: direction
        )
    }

    // MARK: - Key mapping

    func testLeftArrowMapsToBackward() {
        XCTAssertEqual(PlaybackSeek.direction(for: .leftArrow), .backward)
    }

    func testRightArrowMapsToForward() {
        XCTAssertEqual(PlaybackSeek.direction(for: .rightArrow), .forward)
    }

    // MARK: - Backward

    func testBackwardAtStartStaysAtZero() {
        XCTAssertEqual(step(0, .backward), 0)
    }

    func testBackwardWithinOneStepOfStartClampsToZero() {
        XCTAssertEqual(step(9.9, .backward), 0)
        XCTAssertEqual(step(10, .backward), 0)
    }

    func testBackwardJustPastOneStepKeepsTheRemainder() {
        XCTAssertEqual(step(10.1, .backward), 0.1, accuracy: 1e-9)
    }

    func testBackwardFromMiddleSubtractsTenSeconds() {
        XCTAssertEqual(step(50, .backward), 40)
    }

    func testBackwardFromEndSubtractsTenSeconds() {
        XCTAssertEqual(step(120, .backward), 110)
    }

    // MARK: - Forward

    func testForwardFromStartAddsTenSeconds() {
        XCTAssertEqual(step(0, .forward), 10)
    }

    func testForwardFromMiddleAddsTenSeconds() {
        XCTAssertEqual(step(50, .forward), 60)
    }

    func testForwardWithinOneStepOfEndClampsToDuration() {
        XCTAssertEqual(step(110, .forward), 120)
        XCTAssertEqual(step(110.1, .forward), 120)
    }

    func testForwardAtEndStaysAtDuration() {
        XCTAssertEqual(step(120, .forward), 120)
    }

    // MARK: - Position outside the playable range

    func testNegativePositionIsClampedToZeroBeforeStepping() {
        XCTAssertEqual(step(-4, .forward), 10)
        XCTAssertEqual(step(-4, .backward), 0)
    }

    func testPositionPastDurationIsClampedToDurationBeforeStepping() {
        XCTAssertEqual(step(130, .backward), 110)
        XCTAssertEqual(step(130, .forward), 120)
    }

    func testNonFinitePositionIsTreatedAsZero() {
        for position in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(step(position, .forward), 10, "position \(position)")
            XCTAssertEqual(step(position, .backward), 0, "position \(position)")
        }
    }

    // MARK: - Unusable duration

    func testZeroDurationReturnsZero() {
        for position in [0, 50, -4, Double.nan, .infinity] {
            XCTAssertEqual(step(position, .forward, duration: 0), 0, "position \(position)")
            XCTAssertEqual(step(position, .backward, duration: 0), 0, "position \(position)")
        }
    }

    func testNegativeDurationReturnsZero() {
        for duration in [-0.001, -1, -120] {
            XCTAssertEqual(step(50, .forward, duration: duration), 0, "duration \(duration)")
            XCTAssertEqual(step(50, .backward, duration: duration), 0, "duration \(duration)")
        }
    }

    func testNonFiniteDurationReturnsZero() {
        for duration in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(step(50, .forward, duration: duration), 0, "duration \(duration)")
            XCTAssertEqual(step(50, .backward, duration: duration), 0, "duration \(duration)")
        }
    }

    // MARK: - Bounds

    func testDurationShorterThanOneStepClampsToItsEnds() {
        XCTAssertEqual(step(2, .forward, duration: 5), 5)
        XCTAssertEqual(step(2, .backward, duration: 5), 0)
    }

    func testResultNeverLeavesTheRangeForFinitePositiveDuration() {
        let durations: [Double] = [
            .leastNonzeroMagnitude, 0.5, 5, 10, 10.1, 120, 7_200.25, .greatestFiniteMagnitude,
        ]
        for duration in durations {
            let positions: [Double] = [
                -.infinity, -.greatestFiniteMagnitude, -4, -0.0, 0, .leastNonzeroMagnitude,
                duration / 3, duration / 2, duration - 10, duration - 9.9, duration,
                duration + 0.1, duration + 10, .greatestFiniteMagnitude, .infinity, .nan,
            ]
            for position in positions {
                for direction in [PlaybackSkipDirection.backward, .forward] {
                    let result = step(position, direction, duration: duration)
                    let context = "duration \(duration), position \(position), \(direction)"
                    XCTAssertTrue(result.isFinite, context)
                    XCTAssertGreaterThanOrEqual(result, 0, context)
                    XCTAssertLessThanOrEqual(result, duration, context)
                }
            }
        }
    }
}
