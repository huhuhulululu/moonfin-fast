import XCTest
import VeleCore

final class PlaybackClockTests: XCTestCase {
    func testDisplayClampsAndRoundsAtHalfSeconds() {
        let cases: [(Double, String, String)] = [
            (-1, "00:00", "-02:00"),
            (0, "00:00", "-02:00"),
            (0.49, "00:00", "-02:00"),
            (0.5, "00:01", "-01:59"),
            (65, "01:05", "-00:55"),
            (119.49, "01:59", "-00:01"),
            (119.5, "02:00", "-00:00"),
            (120, "02:00", "-00:00"),
            (130, "02:00", "-00:00")
        ]

        for (position, elapsed, remaining) in cases {
            XCTAssertEqual(PlaybackClock.displayText(position: position, duration: 120, mode: .elapsed),
                           elapsed, "position \(position)")
            XCTAssertEqual(PlaybackClock.displayText(position: position, duration: 120, mode: .remaining),
                           remaining, "position \(position)")
        }
    }

    func testRemainingSubtractsIndependentlyRoundedSeconds() {
        XCTAssertEqual(PlaybackClock.displayText(position: 0.49, duration: 120.5, mode: .remaining), "-02:01")
        XCTAssertEqual(PlaybackClock.displayText(position: 0.5, duration: 120.49, mode: .remaining), "-01:59")
    }

    func testInvalidInputsShowZeroInBothModes() {
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(PlaybackClock.displayText(position: value, duration: 120, mode: .elapsed), "00:00")
            XCTAssertEqual(PlaybackClock.displayText(position: value, duration: 120, mode: .remaining), "-00:00")
        }
        for duration in [Double.nan, .infinity, -.infinity, -1, 0] {
            XCTAssertEqual(PlaybackClock.displayText(position: 65, duration: duration, mode: .elapsed), "00:00")
            XCTAssertEqual(PlaybackClock.displayText(position: 65, duration: duration, mode: .remaining), "-00:00")
        }
    }

    func testMinutesCanExceedAnHourAndTwoDigits() {
        XCTAssertEqual(PlaybackClock.displayText(position: 3600, duration: 9605, mode: .elapsed), "60:00")
        XCTAssertEqual(PlaybackClock.displayText(position: 3600, duration: 9605, mode: .remaining), "-100:05")
    }

    func testLargeFiniteTimesPreserveWholeMinutesAndSeconds() {
        let duration = 1e20
        XCTAssertEqual(PlaybackClock.displayText(position: duration, duration: duration, mode: .elapsed),
                       "1666666666666666666:40")
        XCTAssertEqual(PlaybackClock.displayText(position: 65, duration: duration, mode: .remaining),
                       "-1666666666666666665:35")
        XCTAssertEqual(PlaybackClock.displayText(position: duration, duration: duration, mode: .remaining),
                       "-00:00")
    }

    func testRepeatedDisplayIsDeterministic() {
        let first = PlaybackClock.displayText(position: 65, duration: 120, mode: .elapsed)
        XCTAssertEqual(PlaybackClock.displayText(position: 65, duration: 120, mode: .elapsed), first)
    }

    func testToggleInBothDirections() {
        XCTAssertEqual(PlaybackClock.toggled(.elapsed), .remaining)
        XCTAssertEqual(PlaybackClock.toggled(.remaining), .elapsed)
    }

    func testPausedSeekUpdatesPositionAndTextInBothModes() {
        let elapsed = sample(10, .elapsed, paused: true, text: "00:10")
        let remaining = sample(10, .remaining, paused: true, text: "-01:50")

        XCTAssertEqual(PlaybackClock.afterSeek(sample: elapsed, to: 40),
                       sample(40, .elapsed, paused: true, text: "00:40"))
        XCTAssertEqual(PlaybackClock.afterSeek(sample: remaining, to: 40),
                       sample(40, .remaining, paused: true, text: "-01:20"))
    }

    func testSeekAndReportKeepRawPositionWhileClampingText() {
        let playing = sample(65, .elapsed, paused: false, text: "01:05")
        XCTAssertEqual(PlaybackClock.afterSeek(sample: playing, to: 130.5),
                       sample(130.5, .elapsed, paused: false, text: "02:00"))
        XCTAssertEqual(PlaybackClock.afterReportedPosition(sample: playing, position: -1),
                       sample(-1, .elapsed, paused: false, text: "00:00"))
    }

    func testPausedClockIgnoresReportsAfterSeeking() {
        let paused = sample(10, .elapsed, paused: true, text: "00:10")
        let sought = PlaybackClock.afterSeek(sample: paused, to: 40)
        XCTAssertEqual(PlaybackClock.afterReportedPosition(sample: sought, position: 65), sought)
        XCTAssertEqual(PlaybackClock.afterReportedPosition(sample: sought, position: 10), sought)
    }

    func testPlayingClockFollowsReportsInEitherDirection() {
        let playing = sample(10, .remaining, paused: false, text: "-01:50")
        let advanced = PlaybackClock.afterReportedPosition(sample: playing, position: 65.25)
        XCTAssertEqual(advanced, sample(65.25, .remaining, paused: false, text: "-00:55"))
        XCTAssertEqual(PlaybackClock.afterReportedPosition(sample: advanced, position: 10), playing)
    }

    func testNonFiniteSeeksAndReportsPreserveOriginalSample() {
        let playing = sample(65, .elapsed, paused: false, text: "--:--")
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(PlaybackClock.afterSeek(sample: playing, to: value), playing)
            XCTAssertEqual(PlaybackClock.afterReportedPosition(sample: playing, position: value), playing)
        }
    }

    func testWallTimeNeverAdvancesOrRefreshesTheClock() {
        let paused = sample(65, .elapsed, paused: true, text: "01:05")
        let playing = sample(10, .remaining, paused: false, text: "--:--")
        XCTAssertEqual(PlaybackClock.afterPauseTick(sample: paused, wallAdvance: 5), paused)
        XCTAssertEqual(PlaybackClock.afterPauseTick(sample: playing, wallAdvance: 5), playing)
    }

    private func sample(
        _ position: Double, _ mode: PlaybackClockMode, paused: Bool, text: String
    ) -> PlaybackClockSample {
        PlaybackClockSample(position: position, duration: 120, mode: mode, paused: paused, text: text)
    }
}
