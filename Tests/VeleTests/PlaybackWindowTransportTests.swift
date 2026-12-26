import XCTest
@testable import Vele
import VeleCore

final class PlaybackWindowTransportTests: XCTestCase {
    private let itemDuration: Double = 120

    private final class RecordingPlayerPort: PlaybackWindowPlayerPort {
        struct SeekCall: Equatable {
            let seconds: Double
        }

        private(set) var seekCalls: [SeekCall] = []
        private(set) var rateCalls: [Double] = []
        private(set) var pauseCount = 0
        private(set) var playCount = 0

        func seek(toAbsoluteSeconds seconds: Double) {
            seekCalls.append(SeekCall(seconds: seconds))
        }

        func setRate(_ rate: Double) {
            rateCalls.append(rate)
        }

        func pause() {
            pauseCount += 1
        }

        func play() {
            playCount += 1
        }

        func resetActionLog() {
            seekCalls = []
            rateCalls = []
            pauseCount = 0
            playCount = 0
        }
    }

    private func makeTransport(
        duration: Double? = nil,
        startPosition: Double,
        paused: Bool = false,
        rate: Double = 1.0,
        clockMode: PlaybackClockMode = .elapsed,
        seekBounds: (() -> ClosedRange<Double>?)? = nil
    ) -> (PlaybackWindowTransport, RecordingPlayerPort) {
        let port = RecordingPlayerPort()
        let transport = PlaybackWindowTransport(
            duration: duration ?? itemDuration,
            startPosition: startPosition,
            player: port,
            initialPaused: paused,
            initialRate: rate,
            initialClockMode: clockMode,
            seekBounds: seekBounds
        )
        return (transport, port)
    }

    // MARK: - Skip keys

    func testSkipLeftFromMiddleSeeksOnceToFifty() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()

        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 50)])
        XCTAssertEqual(transport.snapshot.position, 50)
    }

    func testSkipRightFromMiddleSeeksOnceToSeventy() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()

        transport.skipKey(.rightArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 70)])
        XCTAssertEqual(transport.snapshot.position, 70)
    }

    func testSkipNearStartClampsToZero() {
        let (transport, port) = makeTransport(startPosition: 3)
        port.resetActionLog()

        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 0)])
        XCTAssertEqual(transport.snapshot.position, 0)
    }

    func testSkipNearEndClampsToDuration() {
        let (transport, port) = makeTransport(startPosition: 117)
        port.resetActionLog()

        transport.skipKey(.rightArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 120)])
        XCTAssertEqual(transport.snapshot.position, 120)
    }

    func testSkipOutsidePlayerWindowRecordsNoSeek() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()

        transport.skipKey(.leftArrow, belongsToPlayerWindow: false)
        transport.skipKey(.rightArrow, belongsToPlayerWindow: false)
        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(transport.snapshot.position, 60)
    }

    func testUnknownDurationIgnoresArrowKeysAndDoesNotJumpToZero() {
        for unknownDuration in [Double.nan, 0, -5] {
            let (transport, port) = makeTransport(duration: unknownDuration, startPosition: 40)
            port.resetActionLog()

            transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
            transport.skipKey(.rightArrow, belongsToPlayerWindow: true)

            XCTAssertTrue(port.seekCalls.isEmpty, "duration \(unknownDuration)")
            XCTAssertEqual(transport.snapshot.position, 40, "duration \(unknownDuration)")
        }

        let (transport, port) = makeTransport(duration: .nan, startPosition: 40)
        port.resetActionLog()
        transport.updateDuration(120)
        transport.skipKey(.rightArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 50)])
        XCTAssertEqual(transport.snapshot.readoutText, "00:50")
    }

    // MARK: - Rate & Initial validation

    func testInitialRatesGoThroughPlaybackRateAndRefusedRatesBecomeOne() {
        let (accepted, acceptedPort) = makeTransport(startPosition: 40, paused: false, rate: 1.5)
        XCTAssertEqual(accepted.snapshot.rate, 1.5)
        XCTAssertEqual(acceptedPort.playCount, 1)
        XCTAssertEqual(acceptedPort.rateCalls, [1.5])

        let (tooHigh, tooHighPort) = makeTransport(startPosition: 40, paused: false, rate: 3)
        XCTAssertEqual(tooHigh.snapshot.rate, 1.0)
        XCTAssertEqual(tooHighPort.playCount, 1)
        XCTAssertEqual(tooHighPort.rateCalls, [1.0])

        let (nanRate, nanPort) = makeTransport(startPosition: 40, paused: false, rate: .nan)
        XCTAssertEqual(nanRate.snapshot.rate, 1.0)
        XCTAssertEqual(nanPort.playCount, 1)
        XCTAssertEqual(nanPort.rateCalls, [1.0])
    }

    func testRateChangesWhilePlayingDeliverRatesWithoutSeek() {
        let (transport, port) = makeTransport(startPosition: 40, paused: false)
        port.resetActionLog()

        transport.selectRate(1)
        transport.selectRate(1.5)
        transport.selectRate(2)

        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(port.rateCalls, [1, 1.5, 2])
        XCTAssertEqual(transport.snapshot.rate, 2)
        XCTAssertEqual(transport.snapshot.position, 40)
    }

    func testRateWhilePausedSendsNothingToPlayerUntilResume() {
        let (transport, port) = makeTransport(startPosition: 40, paused: true)
        port.resetActionLog()

        transport.selectRate(1.5)
        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertTrue(port.rateCalls.isEmpty)
        XCTAssertTrue(transport.snapshot.paused)
        XCTAssertEqual(transport.snapshot.rate, 1.5)

        transport.resume()
        XCTAssertEqual(port.playCount, 1)
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertFalse(transport.snapshot.paused)
        XCTAssertEqual(transport.snapshot.rate, 1.5)
    }

    func testObservedBuiltInPauseAndResumeSendNoDuplicateCommands() {
        let (transport, port) = makeTransport(startPosition: 40, paused: false)
        transport.selectRate(1.5)
        port.resetActionLog()

        transport.observePlaybackPaused(true)
        XCTAssertTrue(transport.snapshot.paused)
        XCTAssertEqual(port.pauseCount, 0)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertTrue(port.rateCalls.isEmpty)

        transport.observePlaybackPaused(false)
        XCTAssertFalse(transport.snapshot.paused)
        XCTAssertEqual(port.pauseCount, 0)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertTrue(port.rateCalls.isEmpty)

        // When rate changes while paused via built-in controls, built-in resume applies the rate
        // without issuing a duplicate play command.
        transport.observePlaybackPaused(true)
        transport.selectRate(2.0)
        XCTAssertTrue(port.rateCalls.isEmpty)

        transport.observePlaybackPaused(false)
        XCTAssertFalse(transport.snapshot.paused)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertEqual(port.rateCalls, [2.0])
    }

    // MARK: - Readout, non-finite start positions, and pause interaction

    func testNonFiniteStartPositionsMatchPlaybackClockInBothModes() {
        for start in [Double.nan, .infinity, -.infinity] {
            let (elapsed, _) = makeTransport(startPosition: start, paused: true, clockMode: .elapsed)
            XCTAssertEqual(
                elapsed.snapshot.readoutText,
                PlaybackClock.displayText(position: start, duration: itemDuration, mode: .elapsed)
            )
            XCTAssertEqual(elapsed.snapshot.readoutText, "00:00")

            let (remaining, _) = makeTransport(startPosition: start, paused: true, clockMode: .remaining)
            XCTAssertEqual(
                remaining.snapshot.readoutText,
                PlaybackClock.displayText(position: start, duration: itemDuration, mode: .remaining)
            )
            XCTAssertEqual(remaining.snapshot.readoutText, "-00:00")
        }
    }

    func testReadoutToggleAtFortySecondsWithoutSeekOrPositionChange() {
        let (transport, port) = makeTransport(startPosition: 40, paused: false)
        port.resetActionLog()

        XCTAssertEqual(transport.snapshot.readoutText, "00:40")
        XCTAssertEqual(transport.snapshot.clockMode, .elapsed)

        transport.toggleReadout()
        XCTAssertEqual(transport.snapshot.readoutText, "-01:20")
        XCTAssertEqual(transport.snapshot.clockMode, .remaining)
        XCTAssertEqual(transport.snapshot.position, 40)
        XCTAssertTrue(port.seekCalls.isEmpty)

        transport.toggleReadout()
        XCTAssertEqual(transport.snapshot.readoutText, "00:40")
        XCTAssertEqual(transport.snapshot.clockMode, .elapsed)
    }

    func testPositionReportMovesReadoutWhilePlayingAndIsIgnoredWhilePaused() {
        let (transport, _) = makeTransport(startPosition: 40, paused: false)

        transport.reportPosition(65)
        XCTAssertEqual(transport.snapshot.position, 65)
        XCTAssertEqual(transport.snapshot.readoutText, "01:05")

        transport.pause()
        transport.reportPosition(95)
        XCTAssertEqual(transport.snapshot.position, 65)
        XCTAssertEqual(transport.snapshot.readoutText, "01:05")
    }

    func testSkipWhilePausedSeeksStaysPausedAndUpdatesReadout() {
        let (transport, port) = makeTransport(startPosition: 40, paused: true)
        port.resetActionLog()

        transport.skipKey(.rightArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(port.seekCalls, [RecordingPlayerPort.SeekCall(seconds: 50)])
        XCTAssertEqual(port.playCount, 0)
        XCTAssertTrue(transport.snapshot.paused)
        XCTAssertEqual(transport.snapshot.position, 50)
        XCTAssertEqual(transport.snapshot.readoutText, "00:50")

        transport.toggleReadout()
        XCTAssertEqual(transport.snapshot.readoutText, "-01:10")
    }

    // MARK: - Isolation

    func testTwoInstancesDoNotCrossAffect() {
        let (a, portA) = makeTransport(startPosition: 30, paused: false)
        let (b, portB) = makeTransport(startPosition: 80, paused: true, clockMode: .remaining)
        let bBefore = b.snapshot
        portA.resetActionLog()
        portB.resetActionLog()

        a.skipKey(.rightArrow, belongsToPlayerWindow: true)
        a.selectRate(2)
        a.pause()
        a.toggleReadout()

        XCTAssertEqual(b.snapshot, bBefore)
        XCTAssertTrue(portB.seekCalls.isEmpty)
        XCTAssertTrue(portB.rateCalls.isEmpty)
        XCTAssertEqual(portB.pauseCount, 0)
        XCTAssertEqual(portB.playCount, 0)
    }

    func testLateReportAfterCloseChangesNothing() {
        let (a, _) = makeTransport(startPosition: 10, paused: false)
        let (b, _) = makeTransport(startPosition: 20, paused: false)
        let aBefore = a.snapshot
        let bBefore = b.snapshot

        a.close()
        a.reportPosition(99)

        XCTAssertEqual(a.snapshot, aBefore)
        XCTAssertEqual(b.snapshot, bBefore)
    }
}
