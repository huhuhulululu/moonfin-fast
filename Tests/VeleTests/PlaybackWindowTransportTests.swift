import XCTest
@testable import Vele
import VeleCore

final class PlaybackWindowTransportTests: XCTestCase {
    private let itemDuration: Double = 120

    private final class RecordingPlayerPort: PlaybackWindowPlayerPort {
        struct SeekCall: Equatable {
            let seconds: Double
        }

        var autoCompleteSeek = true

        private(set) var seekCalls: [SeekCall] = []
        private(set) var rateCalls: [Double] = []
        private(set) var pauseCount = 0
        private(set) var playCount = 0
        private var pendingSeekCompletions: [(Bool) -> Void] = []

        var pendingSeekCount: Int { pendingSeekCompletions.count }

        func seek(toAbsoluteSeconds seconds: Double, completion: @escaping (Bool) -> Void) {
            seekCalls.append(SeekCall(seconds: seconds))
            if autoCompleteSeek {
                completion(true)
            } else {
                pendingSeekCompletions.append(completion)
            }
        }

        func completePendingSeek(at index: Int = 0, finished: Bool) {
            precondition(pendingSeekCompletions.indices.contains(index))
            let completion = pendingSeekCompletions[index]
            completion(finished)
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
            pendingSeekCompletions = []
        }
    }

    private final class StatefulRecordingPlayerPort: PlaybackWindowPlayerPort {
        var autoCompleteSeek = true

        private(set) var seekCalls: [Double] = []
        private(set) var rateCalls: [Double] = []
        private(set) var pauseCount = 0
        private(set) var playCount = 0
        private var pendingSeekCompletions: [(Bool) -> Void] = []

        var hasRange = false
        var waitingForData = false
        private(set) var paused = true
        private(set) var currentRate: Double = 0
        private(set) var defaultRate: Double = 1.0

        var playerState: PlaybackWindowPlayerState? {
            if paused {
                return .paused
            }
            if waitingForData {
                return .waitingForData
            }
            return .playing(rate: currentRate)
        }

        func seek(toAbsoluteSeconds seconds: Double, completion: @escaping (Bool) -> Void) {
            seekCalls.append(seconds)
            if autoCompleteSeek {
                completion(true)
            } else {
                pendingSeekCompletions.append(completion)
            }
        }

        func completePendingSeek(at index: Int = 0, finished: Bool) {
            precondition(pendingSeekCompletions.indices.contains(index))
            pendingSeekCompletions[index](finished)
        }

        func setRate(_ rate: Double) {
            rateCalls.append(rate)
            defaultRate = rate
            guard !paused else { return }
            if waitingForData {
                currentRate = 0
            } else if !hasRange {
                currentRate = 1.0
            } else {
                currentRate = rate
            }
        }

        func pause() {
            pauseCount += 1
            paused = true
            currentRate = 0
        }

        func play() {
            playCount += 1
            paused = false
            if waitingForData {
                currentRate = 0
            } else {
                currentRate = hasRange ? defaultRate : 1.0
            }
        }

        func simulateBuiltInPause() {
            paused = true
            currentRate = 0
        }

        func simulateBuiltInPlay(resumedRate: Double? = nil) {
            paused = false
            if waitingForData {
                currentRate = 0
            } else {
                let candidate = resumedRate ?? defaultRate
                currentRate = hasRange ? candidate : 1.0
            }
        }

        func finishWaitingForData(playingRate: Double = 1.0) {
            waitingForData = false
            if !paused {
                currentRate = playingRate
            }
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

    // MARK: - Deferred rate delivery (Point 7)

    func testEarlyRateIsRetriedOnceSeekableRangeAppearsAndThenStops() {
        var now: TimeInterval = 10
        let port = StatefulRecordingPlayerPort()
        port.hasRange = false

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: port,
            initialPaused: false,
            initialRate: 1.0,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )
        XCTAssertFalse(transport.needsRateSync)

        // Select 1.5 before a seekable range exists: player keeps rate 1.
        transport.selectRate(1.5)
        XCTAssertEqual(port.currentRate, 1.0)
        XCTAssertTrue(transport.needsRateSync)

        port.resetActionLog()
        // Range becomes available shortly after; rate is re-sent immediately and then no more.
        now = 10.2
        port.hasRange = true
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertFalse(transport.needsRateSync)

        now = 12.0
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertEqual(port.rateCalls, [1.5])
    }

    func testEarlyRateReplacedByNewerSelectionOnlySendsLatestRate() {
        var now: TimeInterval = 10
        let port = StatefulRecordingPlayerPort()
        port.hasRange = false

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: port,
            initialPaused: false,
            initialRate: 1.0,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )

        transport.selectRate(1.5)
        now = 10.1
        transport.selectRate(2.0)
        XCTAssertEqual(port.currentRate, 1.0)
        XCTAssertTrue(transport.needsRateSync)

        port.resetActionLog()
        now = 10.3
        port.hasRange = true
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertEqual(port.rateCalls, [2.0])
        XCTAssertTrue(port.seekCalls.isEmpty)
        XCTAssertEqual(port.currentRate, 2.0)
        XCTAssertFalse(transport.needsRateSync)
    }

    func testEarlyRatePausedOrClosedBeforeRangeSendsNothingUntilResume() {
        var now: TimeInterval = 10
        let port = StatefulRecordingPlayerPort()
        port.hasRange = false

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: port,
            initialPaused: false,
            initialRate: 1.0,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )

        transport.selectRate(1.5)
        XCTAssertEqual(port.currentRate, 1.0)
        XCTAssertTrue(transport.needsRateSync)

        // Pause before the range arrives.
        port.simulateBuiltInPause()
        transport.observePlaybackPaused(true)
        XCTAssertFalse(transport.needsRateSync)
        port.resetActionLog()

        // Range arrives while paused: nothing is sent and player stays paused.
        now = 12.0
        port.hasRange = true
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertTrue(port.rateCalls.isEmpty)
        XCTAssertEqual(port.playCount, 0)
        XCTAssertTrue(port.paused)

        // Resume at rate 1: transport re-applies 1.5 and player takes it.
        now = 13.0
        port.simulateBuiltInPlay(resumedRate: 1.0)
        transport.observePlaybackPaused(false)
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertFalse(transport.needsRateSync)

        // Closing cancels any pending rate delivery.
        let closingPort = StatefulRecordingPlayerPort()
        closingPort.hasRange = false
        let closingTransport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: closingPort,
            initialPaused: false,
            initialRate: 1.5,
            hasSeekableRange: { closingPort.hasRange },
            monotonicClock: { now }
        )
        XCTAssertEqual(closingPort.currentRate, 1.0)
        XCTAssertTrue(closingTransport.needsRateSync)
        closingTransport.close()
        closingPort.resetActionLog()

        now = 20.0
        closingPort.hasRange = true
        XCTAssertFalse(closingTransport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertFalse(closingTransport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertTrue(closingPort.rateCalls.isEmpty)
    }

    func testInitialRateAndWaitingForDataThrottleAtMostOncePerSecond() {
        var now: TimeInterval = 5.0
        let port = StatefulRecordingPlayerPort()
        port.hasRange = false
        port.waitingForData = true

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: port,
            initialPaused: false,
            initialRate: 1.5,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertTrue(transport.needsRateSync)

        port.resetActionLog()
        // While waiting for data, retries happen at most once per second, even if seekable range changes.
        now = 5.2
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        now = 5.5
        port.hasRange = true
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        now = 5.99
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertTrue(port.rateCalls.isEmpty)

        now = 6.0
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertEqual(port.rateCalls, [1.5])

        now = 6.5
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertEqual(port.rateCalls, [1.5])

        now = 7.0
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertEqual(port.rateCalls, [1.5, 1.5])

        // Once buffering finishes and playback starts at rate 1.0, rate 1.5 is applied immediately.
        now = 7.2
        port.finishWaitingForData(playingRate: 1.0)
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .playerStateChanged))
        XCTAssertEqual(port.rateCalls, [1.5, 1.5, 1.5])
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertFalse(transport.needsRateSync)
        XCTAssertTrue(port.seekCalls.isEmpty)

        // Already playing at 1.5: nothing more is sent.
        now = 9.0
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .periodicCheck))
        XCTAssertEqual(port.rateCalls, [1.5, 1.5, 1.5])
    }

    func testAsynchronousRateRevertAfterSelectionIsThrottledAndReappliedOnceRangeAppears() {
        var now: TimeInterval = 20.0
        let port = StatefulRecordingPlayerPort()
        port.hasRange = true

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 40,
            player: port,
            initialPaused: false,
            initialRate: 1.0,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )

        // Player momentarily accepts 1.5, then asynchronously drops back to 1.0 with no range.
        transport.selectRate(1.5)
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertFalse(transport.needsRateSync)
        port.resetActionLog()

        now = 20.02
        port.hasRange = false
        port.simulateBuiltInPlay(resumedRate: 1.0)
        XCTAssertEqual(port.currentRate, 1.0)
        XCTAssertFalse(transport.syncPlayerRateIfNeeded(trigger: .playerStateChanged))
        XCTAssertTrue(port.rateCalls.isEmpty)
        XCTAssertTrue(transport.needsRateSync)

        // Once the range becomes available, 1.5 is re-applied and then stops.
        now = 20.3
        port.hasRange = true
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertFalse(transport.needsRateSync)
    }

    // MARK: - Skip wait (Point 8)

    func testSkipWaitIgnoresStaleReportsUntilSeekEndsOrWithinOneSecond() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()
        port.autoCompleteSeek = false

        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.pendingSkipTarget, 50)
        XCTAssertEqual(transport.snapshot.position, 50)
        XCTAssertEqual(transport.snapshot.readoutText, "00:50")

        // Stale reports more than 1s from target are ignored.
        XCTAssertFalse(transport.reportPosition(60))
        XCTAssertFalse(transport.reportPosition(51.1))
        XCTAssertFalse(transport.reportPosition(48.9))
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.snapshot.position, 50)
        XCTAssertEqual(transport.snapshot.readoutText, "00:50")

        // Once the seek completes, subsequent reports count.
        port.completePendingSeek(finished: true)
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertTrue(transport.reportPosition(50))
        XCTAssertTrue(transport.reportPosition(51))
        XCTAssertEqual(transport.snapshot.position, 51)
        XCTAssertEqual(transport.snapshot.readoutText, "00:51")

        // A report within 1s of target also ends the wait without waiting for completion.
        port.resetActionLog()
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(transport.pendingSkipTarget, 41)
        XCTAssertFalse(transport.reportPosition(51))
        XCTAssertTrue(transport.reportPosition(42))
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertEqual(transport.snapshot.position, 42)
        XCTAssertTrue(transport.reportPosition(43))
        XCTAssertEqual(transport.snapshot.position, 43)

        // Late completion of that already-finished skip changes nothing.
        port.completePendingSeek(finished: true)
        XCTAssertEqual(transport.snapshot.position, 43)
    }

    func testSecondSkipDuringWaitStartsFromFirstTargetAndIgnoresOlderSeekCompletion() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()
        port.autoCompleteSeek = false

        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)

        XCTAssertEqual(port.seekCalls, [
            RecordingPlayerPort.SeekCall(seconds: 50),
            RecordingPlayerPort.SeekCall(seconds: 40),
        ])
        XCTAssertEqual(transport.pendingSkipTarget, 40)
        XCTAssertEqual(transport.snapshot.position, 40)

        // Older seek ends late: wait for 40 continues.
        port.completePendingSeek(at: 0, finished: false)
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.pendingSkipTarget, 40)
        XCTAssertFalse(transport.reportPosition(50))
        XCTAssertFalse(transport.reportPosition(60))
        XCTAssertEqual(transport.snapshot.position, 40)

        // Latest seek ends: wait ends and reports count.
        port.completePendingSeek(at: 1, finished: true)
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertTrue(transport.reportPosition(40))
        XCTAssertTrue(transport.reportPosition(41))
        XCTAssertEqual(transport.snapshot.position, 41)
    }

    func testUnfinishedSeekAndCloseDuringWait() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()
        port.autoCompleteSeek = false

        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertFalse(transport.reportPosition(60))

        // Seek ends unfinished (e.g. interrupted by slider drag): next report gives real position.
        port.completePendingSeek(finished: false)
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertTrue(transport.reportPosition(85))
        XCTAssertEqual(transport.snapshot.position, 85)
        XCTAssertEqual(transport.snapshot.readoutText, "01:25")

        // Closing during a wait keeps target and ignores late seek end.
        port.resetActionLog()
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertEqual(transport.snapshot.position, 75)
        let beforeClose = transport.snapshot
        transport.close()
        port.completePendingSeek(finished: true)
        XCTAssertFalse(transport.reportPosition(85))
        XCTAssertEqual(transport.snapshot, beforeClose)
    }

    func testRateSyncContinuesDuringSkipWait() {
        var now: TimeInterval = 10
        let port = StatefulRecordingPlayerPort()
        port.hasRange = false
        port.autoCompleteSeek = false

        let transport = PlaybackWindowTransport(
            duration: itemDuration,
            startPosition: 60,
            player: port,
            initialPaused: false,
            initialRate: 1.0,
            hasSeekableRange: { port.hasRange },
            monotonicClock: { now }
        )

        transport.selectRate(1.5)
        XCTAssertEqual(port.currentRate, 1.0)
        XCTAssertTrue(transport.needsRateSync)

        port.resetActionLog()
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.snapshot.position, 50)
        XCTAssertFalse(transport.reportPosition(60))

        now = 10.3
        port.hasRange = true
        XCTAssertTrue(transport.syncPlayerRateIfNeeded(trigger: .seekableRangeChanged))
        XCTAssertEqual(port.rateCalls, [1.5])
        XCTAssertEqual(port.currentRate, 1.5)
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.snapshot.position, 50)
    }

    func testHasReachedSkipTargetTracksFinishedSeekAndArrivalWithinOneSecondOnly() {
        let (transport, port) = makeTransport(startPosition: 60)
        port.resetActionLog()
        port.autoCompleteSeek = false
        XCTAssertFalse(transport.hasReachedSkipTarget)

        // Two overlapping skips: older seek finishing does not mark target as reached.
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertFalse(transport.hasReachedSkipTarget)

        port.completePendingSeek(at: 0, finished: true)
        XCTAssertTrue(transport.isAwaitingSkip)
        XCTAssertEqual(transport.pendingSkipTarget, 40)
        XCTAssertFalse(transport.hasReachedSkipTarget)

        // Latest seek ending unfinished ends wait without marking target as reached.
        port.completePendingSeek(at: 1, finished: false)
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertFalse(transport.hasReachedSkipTarget)

        // A seek ending finished marks target as reached.
        port.resetActionLog()
        transport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertFalse(transport.hasReachedSkipTarget)
        port.completePendingSeek(finished: true)
        XCTAssertFalse(transport.isAwaitingSkip)
        XCTAssertTrue(transport.hasReachedSkipTarget)

        // A report within 1s of target also marks target as reached.
        let (reportTransport, reportPort) = makeTransport(startPosition: 60)
        reportPort.resetActionLog()
        reportPort.autoCompleteSeek = false
        reportTransport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        XCTAssertFalse(reportTransport.hasReachedSkipTarget)
        XCTAssertFalse(reportTransport.reportPosition(60))
        XCTAssertFalse(reportTransport.hasReachedSkipTarget)
        XCTAssertTrue(reportTransport.reportPosition(50.5))
        XCTAssertFalse(reportTransport.isAwaitingSkip)
        XCTAssertTrue(reportTransport.hasReachedSkipTarget)

        // Closing while pending ignores a late finished completion.
        let (closedTransport, closedPort) = makeTransport(startPosition: 60)
        closedPort.resetActionLog()
        closedPort.autoCompleteSeek = false
        closedTransport.skipKey(.leftArrow, belongsToPlayerWindow: true)
        closedTransport.close()
        closedPort.completePendingSeek(finished: true)
        XCTAssertFalse(closedTransport.hasReachedSkipTarget)
    }
}
