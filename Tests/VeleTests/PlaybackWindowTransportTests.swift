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
        startPosition: Double,
        paused: Bool = false,
        rate: Double = 1.0,
        clockMode: PlaybackClockMode = .elapsed
    ) -> (PlaybackWindowTransport, RecordingPlayerPort) {
        let port = RecordingPlayerPort()
        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: startPosition,
            player: port,
            initialPaused: paused,
            initialRate: rate,
            initialClockMode: clockMode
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

    // MARK: - Rate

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

    func testRateWhilePausedDoesNotPlayOrSeekUntilResume() {
        let (transport, port) = makeTransport(startPosition: 40, paused: true)
        port.resetActionLog()

        transport.selectRate(1.5)
        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertTrue(transport.snapshot.paused)

        transport.resume()
        XCTAssertEqual(port.playCount, 1)
        XCTAssertEqual(port.rateCalls, [1.5, 1.5])
        XCTAssertFalse(transport.snapshot.paused)
        XCTAssertEqual(transport.snapshot.rate, 1.5)
    }

    // MARK: - Readout and pause interaction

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

    func testPausedClockIgnoresTestClockAdvance() {
        let (transport, port) = makeTransport(startPosition: 40, paused: true)
        port.resetActionLog()

        transport.advanceTestClock(wallSeconds: 30)
        XCTAssertEqual(transport.snapshot.readoutText, "00:40")
        XCTAssertEqual(transport.snapshot.position, 40)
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

    func testLateReportAfterCloseDoesNotAffectOtherInstance() {
        let (a, _) = makeTransport(startPosition: 10, paused: false)
        let (b, _) = makeTransport(startPosition: 20, paused: false)
        let bBefore = b.snapshot

        a.close()
        a.reportPosition(99)

        XCTAssertEqual(b.snapshot, bBefore)
    }
}