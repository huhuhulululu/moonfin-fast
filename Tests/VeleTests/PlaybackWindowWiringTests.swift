import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Vele
import VeleCore
import VelePlayer

final class PlaybackWindowWiringTests: XCTestCase {
    private final class RecordingPlayerTarget: PlaybackWindowAVPlayerTarget {
        var playbackRate: Float = 0 {
            didSet { rateWrites.append(Double(playbackRate)) }
        }
        var playbackDefaultRate: Float = 1 {
            didSet { defaultRateWrites.append(Double(playbackDefaultRate)) }
        }
        var playbackTimeControlStatus: AVPlayer.TimeControlStatus = .paused

        private(set) var seekPlayerSeconds: [Double] = []
        private(set) var rateWrites: [Double] = []
        private(set) var defaultRateWrites: [Double] = []
        private(set) var pauseCount = 0
        private(set) var playCount = 0

        func playbackSeek(toPlayerSeconds seconds: Double) {
            seekPlayerSeconds.append(seconds)
        }

        func playbackPause() {
            pauseCount += 1
            playbackTimeControlStatus = .paused
            playbackRate = 0
        }

        func playbackPlay() {
            playCount += 1
            playbackTimeControlStatus = .playing
            playbackRate = playbackDefaultRate
        }

        func simulateBuiltInPause() {
            playbackTimeControlStatus = .paused
            playbackRate = 0
        }

        func simulateBuiltInPlay() {
            playbackTimeControlStatus = .playing
            playbackRate = playbackDefaultRate
        }

        func resetLog() {
            seekPlayerSeconds = []
            rateWrites = []
            defaultRateWrites = []
            pauseCount = 0
            playCount = 0
        }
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

    @MainActor
    private func makeIsolatedWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func makeArrowKeyEvent(
        window: NSWindow?,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [.numericPad, .function],
        isARepeat: Bool = false
    ) throws -> NSEvent {
        let character = keyCode == PlaybackWindowKeyEventHandler.leftArrowKeyCode
            ? String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            : String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: character,
                isARepeat: isARepeat,
                keyCode: keyCode
            )
        )
        if let window {
            XCTAssertTrue(event.window === window)
        }
        return event
    }

    @MainActor
    private func makeWiredController(
        hostWindow: NSWindow? = nil,
        keyWindow: (() -> NSWindow?)? = nil,
        duration: Double? = 120,
        startPosition: Double = 60,
        offset: Double = 0,
        isLocalRemux: Bool = false,
        initialPaused: Bool = false,
        initialRate: Double = 1.0,
        initialClockMode: PlaybackClockMode = .elapsed,
        seekableRangeEnd: (() -> Double?)? = nil
    ) -> (PlaybackWindowController, RecordingPlayerTarget) {
        let target = RecordingPlayerTarget()
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: offset)
        let controller = PlaybackWindowController(
            isKeyWindow: { window in
                if let keyWindow {
                    return window === keyWindow()
                }
                return hostWindow != nil && window === hostWindow
            }
        )
        controller.setHostWindow(hostWindow)
        controller.configureSession(
            duration: duration,
            startPosition: startPosition,
            offset: offset,
            isLocalRemux: isLocalRemux,
            port: port,
            initialPaused: initialPaused,
            initialRate: initialRate,
            initialClockMode: initialClockMode,
            seekableRangeEnd: seekableRangeEnd
        )
        return (controller, target)
    }

    // MARK: - Arrow key events and window ownership

    @MainActor
    func testArrowKeyEventsSeekAndOtherWindowEventPassesThrough() throws {
        let playerWindow = makeIsolatedWindow()
        let otherWindow = makeIsolatedWindow()
        var activeKeyWindow: NSWindow? = playerWindow

        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            keyWindow: { activeKeyWindow },
            duration: 120,
            startPosition: 60
        )
        target.resetLog()

        let leftFrom60 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftFrom60))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.position, 50)

        controller.handlePlayerTimeReport(60)
        target.resetLog()
        let rightFrom60 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightFrom60))
        XCTAssertEqual(target.seekPlayerSeconds, [70])
        XCTAssertEqual(controller.snapshot.position, 70)

        // Repeat event does not trigger a second skip.
        target.resetLog()
        let repeatRight = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode,
            isARepeat: true
        )
        XCTAssertNil(controller.handleKeyEvent(repeatRight))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Near start clamps to 0.
        controller.handlePlayerTimeReport(3)
        target.resetLog()
        let leftFrom3 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftFrom3))
        XCTAssertEqual(target.seekPlayerSeconds, [0])
        XCTAssertEqual(controller.snapshot.position, 0)

        // Near end clamps to 120.
        controller.handlePlayerTimeReport(117)
        target.resetLog()
        let rightFrom117 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightFrom117))
        XCTAssertEqual(target.seekPlayerSeconds, [120])
        XCTAssertEqual(controller.snapshot.position, 120)

        // Arrow event with modifier passes through without seeking.
        target.resetLog()
        let cmdLeft = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode,
            modifiers: [.command, .numericPad, .function]
        )
        XCTAssertTrue(controller.handleKeyEvent(cmdLeft) === cmdLeft)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Arrow event belonging to another window produces no seek and is passed on.
        activeKeyWindow = otherWindow
        let otherWindowRight = try makeArrowKeyEvent(
            window: otherWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertTrue(controller.handleKeyEvent(otherWindowRight) === otherWindowRight)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.position, 120)
    }

    // MARK: - Rate selection and built-in pause/resume

    @MainActor
    func testRatesReachPlayerWhilePlayingAndWaitUntilResumeWhenPaused() {
        let (controller, target) = makeWiredController(duration: 120, startPosition: 40)
        target.resetLog()

        controller.selectRate(1)
        controller.selectRate(1.5)
        controller.selectRate(2)

        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(target.rateWrites, [1, 1.5, 2])
        XCTAssertEqual(target.defaultRateWrites, [1, 1.5, 2])
        XCTAssertEqual(controller.snapshot.rate, 2)
        XCTAssertEqual(controller.snapshot.position, 40)

        // Pause via built-in controls: reaches transport with no second pause command.
        target.simulateBuiltInPause()
        target.resetLog()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)
        XCTAssertTrue(controller.snapshot.paused)
        XCTAssertEqual(target.pauseCount, 0)

        // Selecting a rate while paused sends nothing to the player.
        controller.selectRate(1.5)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(target.playCount, 0)
        XCTAssertTrue(target.rateWrites.isEmpty)
        XCTAssertTrue(target.defaultRateWrites.isEmpty)
        XCTAssertEqual(controller.snapshot.rate, 1.5)

        // Resuming via built-in play button resumes at the selected 1.5x rate without a second play().
        target.simulateBuiltInPlay()
        target.resetLog()
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        XCTAssertFalse(controller.snapshot.paused)
        XCTAssertEqual(target.playCount, 0)
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertEqual(target.playbackDefaultRate, 1.5)

        // Subsequent built-in pause and resume without changing rate sends no commands and keeps 1.5x.
        target.simulateBuiltInPause()
        target.resetLog()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)
        XCTAssertEqual(target.pauseCount, 0)

        target.simulateBuiltInPlay()
        target.resetLog()
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        XCTAssertEqual(target.playCount, 0)
        XCTAssertTrue(target.rateWrites.isEmpty)
        XCTAssertEqual(target.playbackRate, 1.5)
    }

    // MARK: - Readout toggle, position reports, and skip while paused

    @MainActor
    func testReadoutTogglePositionReportsAndSkipWhilePaused() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 40
        )
        target.resetLog()

        XCTAssertEqual(controller.snapshot.readoutText, "00:40")
        controller.toggleReadout()
        XCTAssertEqual(controller.snapshot.readoutText, "-01:20")
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        controller.toggleReadout()
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")

        // While playing, position report moves readout.
        controller.handlePlayerTimeReport(55)
        XCTAssertEqual(controller.snapshot.readoutText, "00:55")

        // Return to 40 and pause via built-in controls.
        controller.handlePlayerTimeReport(40)
        target.simulateBuiltInPause()
        target.resetLog()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)

        // While paused, later position reports are ignored.
        controller.handlePlayerTimeReport(99)
        XCTAssertEqual(controller.snapshot.position, 40)
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")

        // Right arrow while paused shows 00:50 at once and stays paused.
        let rightEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(target.playCount, 0)
        XCTAssertTrue(target.rateWrites.isEmpty)
        XCTAssertEqual(target.playbackRate, 0)
        XCTAssertEqual(target.playbackTimeControlStatus, .paused)
        XCTAssertTrue(controller.snapshot.paused)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
    }

    // MARK: - Initial rates and non-finite start positions

    @MainActor
    func testInitialRatesAndNonFiniteStartPositions() {
        let (accepted, acceptedTarget) = makeWiredController(startPosition: 40, initialRate: 1.5)
        XCTAssertEqual(accepted.snapshot.rate, 1.5)
        XCTAssertEqual(acceptedTarget.playbackRate, 1.5)

        let (rejectedHigh, highTarget) = makeWiredController(startPosition: 40, initialRate: 3)
        XCTAssertEqual(rejectedHigh.snapshot.rate, 1.0)
        XCTAssertEqual(highTarget.playbackRate, 1.0)
        XCTAssertFalse(highTarget.rateWrites.contains(3))

        let (rejectedNaN, nanTarget) = makeWiredController(startPosition: 40, initialRate: .nan)
        XCTAssertEqual(rejectedNaN.snapshot.rate, 1.0)
        XCTAssertEqual(nanTarget.playbackRate, 1.0)
        XCTAssertFalse(nanTarget.rateWrites.contains(where: { $0.isNaN }))

        for start in [Double.nan, .infinity, -.infinity] {
            let (elapsed, _) = makeWiredController(
                duration: 120,
                startPosition: start,
                initialPaused: true,
                initialClockMode: .elapsed
            )
            XCTAssertEqual(elapsed.snapshot.readoutText, "00:00")

            let (remaining, _) = makeWiredController(
                duration: 120,
                startPosition: start,
                initialPaused: true,
                initialClockMode: .remaining
            )
            XCTAssertEqual(remaining.snapshot.readoutText, "-00:00")
        }
    }

    // MARK: - Production port on bare AVPlayer

    @MainActor
    func testProductionPortOnBareAVPlayerKeepsRateZeroWhilePaused() {
        let barePlayer = AVPlayer()
        XCTAssertEqual(barePlayer.rate, 0)

        let port = AVPlayerPlaybackWindowPort(player: barePlayer)
        port.setRate(1.5)
        XCTAssertEqual(barePlayer.rate, 0, "Production port must never start a paused AVPlayer")
        XCTAssertEqual(barePlayer.defaultRate, 1.5)

        let controller = PlaybackWindowController(player: barePlayer)
        controller.configureSession(
            duration: 120,
            startPosition: 40,
            port: port,
            initialPaused: true
        )
        controller.selectRate(2.0)
        XCTAssertEqual(barePlayer.rate, 0)
        XCTAssertEqual(controller.snapshot.rate, 2.0)
    }

    // MARK: - LocalRemux offset, seekable range bounds, growth, rate, and missing range

    @MainActor
    func testLocalRemuxOffsetBoundsGrowthRateAndMissingSeekableRange() throws {
        let playerWindow = makeIsolatedWindow()
        var writtenSeconds: Double? = 300

        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            seekableRangeEnd: { writtenSeconds }
        )
        target.resetLog()

        // Player time 40 reads 10:40 (film position 640).
        controller.handlePlayerTimeReport(40)
        XCTAssertEqual(controller.snapshot.position, 640)
        XCTAssertEqual(controller.snapshot.readoutText, "10:40")

        // Right from 640 seeks the player to 50.
        let rightFrom640 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightFrom640))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.position, 650)

        // Left from 605 seeks the player to 0 and reads 10:00.
        controller.handlePlayerTimeReport(5)
        target.resetLog()
        let leftFrom605 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftFrom605))
        XCTAssertEqual(target.seekPlayerSeconds, [0])
        XCTAssertEqual(controller.snapshot.position, 600)
        XCTAssertEqual(controller.snapshot.readoutText, "10:00")

        // Right from 895 seeks the player to 300 and reads 15:00.
        controller.handlePlayerTimeReport(295)
        target.resetLog()
        let rightFrom895 = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightFrom895))
        XCTAssertEqual(target.seekPlayerSeconds, [300])
        XCTAssertEqual(controller.snapshot.position, 900)
        XCTAssertEqual(controller.snapshot.readoutText, "15:00")

        // Growing the written range to 400 makes the next right possible (seeks player to 310).
        writtenSeconds = 400
        target.resetLog()
        let rightAfterGrowth = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightAfterGrowth))
        XCTAssertEqual(target.seekPlayerSeconds, [310])
        XCTAssertEqual(controller.snapshot.position, 910)
        XCTAssertEqual(controller.snapshot.readoutText, "15:10")

        // Rate 1.5 reaches the player.
        target.resetLog()
        controller.selectRate(1.5)
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertEqual(target.playbackDefaultRate, 1.5)

        // Without a seekable range, arrow keys do nothing.
        writtenSeconds = nil
        target.resetLog()
        let leftNoRange = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        let rightNoRange = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftNoRange))
        XCTAssertNil(controller.handleKeyEvent(rightNoRange))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.position, 910)
    }

    // MARK: - Unknown length & fallback from player item duration

    @MainActor
    func testUnknownLengthBlocksArrowKeysUntilPlayerItemDurationBecomesFinite() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: nil,
            startPosition: 40
        )
        target.resetLog()

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        let rightEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.position, 40)

        // Non-finite duration updates stay ignored.
        controller.handlePlayerItemDurationChanged(.nan)
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Once player item duration becomes finite, arrow keys work.
        controller.handlePlayerItemDurationChanged(120)
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
    }

    // MARK: - Two playbacks isolation and closed late reports

    @MainActor
    func testTwoPlaybacksAreIsolatedAndClosedPlaybackIgnoresLateReports() throws {
        let windowA = makeIsolatedWindow()
        let windowB = makeIsolatedWindow()
        var activeKeyWindow: NSWindow? = windowA

        let (controllerA, targetA) = makeWiredController(
            hostWindow: windowA,
            keyWindow: { activeKeyWindow },
            duration: 120,
            startPosition: 30
        )
        let (controllerB, targetB) = makeWiredController(
            hostWindow: windowB,
            keyWindow: { activeKeyWindow },
            duration: 240,
            startPosition: 80,
            initialPaused: true,
            initialClockMode: .remaining
        )
        let bBefore = controllerB.snapshot
        targetA.resetLog()
        targetB.resetLog()

        let rightA = try makeArrowKeyEvent(
            window: windowA,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controllerA.handleKeyEvent(rightA))
        controllerA.selectRate(2)
        controllerA.toggleReadout()

        XCTAssertEqual(controllerB.snapshot, bBefore)
        XCTAssertTrue(targetB.seekPlayerSeconds.isEmpty)
        XCTAssertTrue(targetB.rateWrites.isEmpty)
        XCTAssertEqual(targetB.playCount, 0)
        XCTAssertEqual(targetB.pauseCount, 0)

        // Close A: late reports and key events on A change nothing and do not affect B.
        let aBeforeClose = controllerA.snapshot
        controllerA.closeSession()
        controllerA.handlePlayerTimeReport(99)
        controllerA.handlePlayerTimeControlStatusChanged(isPaused: true)
        controllerA.selectRate(1.5)
        controllerA.toggleReadout()
        XCTAssertTrue(controllerA.handleKeyEvent(rightA) === rightA)

        XCTAssertEqual(controllerA.snapshot, aBeforeClose)
        XCTAssertEqual(controllerB.snapshot, bBefore)
        activeKeyWindow = windowB
        let rightB = try makeArrowKeyEvent(
            window: windowB,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controllerB.handleKeyEvent(rightB))
        XCTAssertEqual(targetB.seekPlayerSeconds, [90])
    }

    // MARK: - Stop position after backward skip & failed-start preservation

    @MainActor
    func testStopPositionReflectsBackwardSkipAndPreservesFailedStartProgress() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, _) = makeWiredController(
            hostWindow: playerWindow,
            duration: 300,
            startPosition: 0
        )

        controller.handlePlayerTimeReport(100)
        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        for _ in 0..<4 {
            XCTAssertNil(controller.handleKeyEvent(leftEvent))
        }
        XCTAssertEqual(controller.snapshot.position, 60)

        // Stop reports 60 (where the user stopped), not 100 (the highest position seen).
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 100, originalPositionTicks: nil),
            60
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: nil),
            60
        )

        // Failed start keeps original resume progress.
        let failedController = PlaybackWindowController()
        let originalTicks: Int64 = 600 * 10_000_000
        XCTAssertEqual(
            failedController.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: originalTicks),
            600
        )
    }

    @MainActor
    func testStopAfterSkipBackToStartReportsStartAndFailedStartKeepsOldProgress() throws {
        let resumeTicks: Int64 = 40 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 40
        )
        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )

        // Failed start: the player never reports a position past the first second, so the old
        // progress stays, also when an arrow key moved the readout of the dead player.
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            40
        )
        controller.handlePlayerTimeReport(0)
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(controller.snapshot.position, 0)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            40
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: .nan, originalPositionTicks: resumeTicks),
            40
        )
        // Without old progress a failed start reports the start, not the skip target.
        let rightEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertEqual(controller.snapshot.position, 10)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: nil), 0)

        // Successful start: the time observer reports the resume position of 40 seconds.
        controller.handlePlayerTimeReport(40)
        target.resetLog()
        for _ in 0..<4 {
            XCTAssertNil(controller.handleKeyEvent(leftEvent))
        }
        XCTAssertEqual(target.seekPlayerSeconds, [30, 20, 10, 0])
        XCTAssertEqual(controller.snapshot.position, 0)

        // The user stopped at 0: that is reported, not the old resume position of 40,
        // whether the player still shows the time before the skip, 0, or no time at all.
        for playerTime in [40, 0, Double.nan] {
            XCTAssertEqual(
                controller.stopPositionSeconds(currentPlayerTime: playerTime, originalPositionTicks: resumeTicks),
                0,
                "player time \(playerTime)"
            )
        }

        // The same once the player has reported the new position, and while it plays on from there.
        controller.handlePlayerTimeReport(0)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            0
        )
        controller.handlePlayerTimeReport(0.5)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0.5, originalPositionTicks: resumeTicks),
            0.5
        )
    }

    @MainActor
    func testStopAndProgressPositionsFollowThePlayerWhilePaused() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 300,
            startPosition: 0
        )

        // Playing: progress and stop report the current player time.
        controller.handlePlayerTimeReport(100)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 103), 103)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 103, originalPositionTicks: nil), 103)

        target.simulateBuiltInPause()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)

        // The built-in scrubber moves the paused player forward: the readout stays, by the
        // clock rule, but progress and stop follow the player.
        controller.handlePlayerTimeReport(200)
        XCTAssertEqual(controller.snapshot.position, 100)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 200), 200)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 200, originalPositionTicks: nil), 200)
        // A current time that already fell back to 0 on closing uses the last reported position.
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 0), 200)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: nil), 200)

        // Scrubbed backwards while paused: where the user stopped, not the highest position seen.
        controller.handlePlayerTimeReport(50)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 50, originalPositionTicks: nil), 50)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: nil), 50)

        // A skip while paused is where the user is, before and after the player reports it.
        target.resetLog()
        let rightEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        let skipTarget = controller.snapshot.position
        XCTAssertEqual(target.seekPlayerSeconds, [skipTarget])
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 50), skipTarget)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 50, originalPositionTicks: nil), skipTarget)
        controller.handlePlayerTimeReport(skipTarget)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: skipTarget, originalPositionTicks: nil),
            skipTarget
        )
    }

    @MainActor
    func testLocalRemuxStopPositionAndLengthFromPlayerItemAreFilmPositions() throws {
        let resumeTicks: Int64 = 600 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: nil,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            initialClockMode: .remaining,
            seekableRangeEnd: { 300 }
        )
        target.resetLog()
        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )

        // A stream that never played stops at its resume position.
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            600
        )

        // No runtime and no player item length yet: no skip.
        controller.handlePlayerTimeReport(40)
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.readoutText, "-00:00")

        // The player item of the stream starts at the resume position, so a length of 3000
        // seconds in the player is a film of 3600 seconds.
        controller.handlePlayerItemDurationChanged(0)
        controller.handlePlayerItemDurationChanged(.infinity)
        XCTAssertEqual(controller.snapshot.readoutText, "-00:00")
        controller.handlePlayerItemDurationChanged(3000)
        XCTAssertEqual(controller.snapshot.duration, 3600)
        XCTAssertEqual(controller.snapshot.readoutText, "-49:20")

        // Left from 640 seeks the player to 30; the stop position is the film position 630.
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [30])
        XCTAssertEqual(controller.snapshot.position, 630)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 40, originalPositionTicks: resumeTicks),
            630
        )
        controller.handlePlayerTimeReport(30)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 31), 631)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 31, originalPositionTicks: resumeTicks),
            631
        )
    }

    // MARK: - PlayerView closes with the stop position of the transport

    @MainActor
    private func mountPlayerView(
        in window: NSWindow,
        controller: PlaybackWindowController,
        resumeSeconds: Int64,
        runtimeSeconds: Int64,
        localRemux: Bool
    ) {
        let item = VeleItem(
            id: "synthetic-stop-item",
            name: "Synthetic Film",
            type: "Movie",
            runtimeTicks: runtimeSeconds * 10_000_000,
            positionTicks: resumeSeconds * 10_000_000
        )
        let request = PlaybackRequest(
            item: item,
            url: URL(fileURLWithPath: "/dev/null"),
            mediaSourceId: "synthetic-source",
            playSessionId: "synthetic-session",
            localRemux: localRemux
        )
        let view = PlayerView(
            request: request,
            controller: controller,
            loadMediaItem: false
        ).environmentObject(AppState())

        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { controller.transport != nil && controller.keyEventHandler.hostWindow === window }
    }

    @MainActor
    private func closePlayerView(in window: NSWindow, controller: PlaybackWindowController) {
        window.contentView = nil
        spinMainRunLoop { controller.isClosed }
    }

    /// Runs the main run loop until the view has reacted, for at most two seconds.
    @MainActor
    private func spinMainRunLoop(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    @MainActor
    func testClosingPlayerViewReportsWhereTheUserStoppedAfterSkippingBackToStart() throws {
        let window = makeIsolatedWindow()
        let controller = PlaybackWindowController(player: AVPlayer(), isKeyWindow: { $0 === window })
        mountPlayerView(in: window, controller: controller, resumeSeconds: 40, runtimeSeconds: 120, localRemux: false)
        XCTAssertNil(controller.lastStopReportPositionSeconds)

        // Playback started: the time observer reports the resume position.
        controller.handlePlayerTimeReport(40)
        let leftEvent = try makeArrowKeyEvent(
            window: window,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        for _ in 0..<4 {
            XCTAssertNil(controller.handleKeyEvent(leftEvent))
        }
        XCTAssertEqual(controller.snapshot.readoutText, "00:00")

        closePlayerView(in: window, controller: controller)
        XCTAssertTrue(controller.isClosed)
        XCTAssertEqual(controller.lastStopReportPositionSeconds, 0)
    }

    @MainActor
    func testClosingPlayerViewAfterFailedStartKeepsOldProgress() throws {
        let window = makeIsolatedWindow()
        let controller = PlaybackWindowController(player: AVPlayer(), isKeyWindow: { $0 === window })
        mountPlayerView(in: window, controller: controller, resumeSeconds: 40, runtimeSeconds: 120, localRemux: false)

        // The player never reports a position; arrow keys move only the readout.
        let leftEvent = try makeArrowKeyEvent(
            window: window,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        for _ in 0..<4 {
            XCTAssertNil(controller.handleKeyEvent(leftEvent))
        }
        XCTAssertEqual(controller.snapshot.readoutText, "00:00")

        closePlayerView(in: window, controller: controller)
        XCTAssertEqual(controller.lastStopReportPositionSeconds, 40)

        // A second close reports nothing new.
        controller.handlePlayerTimeReport(99)
        controller.stop()
        XCTAssertEqual(controller.lastStopReportPositionSeconds, 40)
    }

    @MainActor
    func testPlayerViewLocalRemuxPlaybackUsesTransportWithFilmPositions() throws {
        let window = makeIsolatedWindow()
        let barePlayer = AVPlayer()
        let controller = PlaybackWindowController(player: barePlayer, isKeyWindow: { $0 === window })
        mountPlayerView(in: window, controller: controller, resumeSeconds: 600, runtimeSeconds: 7200, localRemux: true)

        XCTAssertNotNil(controller.transport)
        let port = try XCTUnwrap(controller.port as? AVPlayerPlaybackWindowPort)
        XCTAssertEqual(port.timeOffset, 600)
        XCTAssertTrue(controller.isKeyMonitorInstalled)
        XCTAssertTrue(controller.hasActivePlayerObservers)
        XCTAssertEqual(controller.snapshot.readoutText, "10:00")

        // The bare player has no item, so state the playing status its observer would report.
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)

        // Player time 40 is film position 640.
        controller.handlePlayerTimeReport(40)
        XCTAssertEqual(controller.snapshot.position, 640)
        XCTAssertEqual(controller.snapshot.readoutText, "10:40")
        controller.toggleReadout()
        XCTAssertEqual(controller.snapshot.readoutText, "-109:20")

        // The bare player has no seekable range: arrow keys are taken but do nothing.
        for keyCode in [PlaybackWindowKeyEventHandler.leftArrowKeyCode, PlaybackWindowKeyEventHandler.rightArrowKeyCode] {
            let event = try makeArrowKeyEvent(window: window, keyCode: keyCode)
            XCTAssertNil(controller.handleKeyEvent(event))
        }
        XCTAssertEqual(controller.snapshot.position, 640)

        controller.selectRate(1.5)
        XCTAssertEqual(controller.snapshot.rate, 1.5)
        XCTAssertEqual(barePlayer.defaultRate, 1.5)

        closePlayerView(in: window, controller: controller)
        XCTAssertTrue(controller.transport?.isClosed == true)
        XCTAssertFalse(controller.isKeyMonitorInstalled)
        XCTAssertFalse(controller.hasActivePlayerObservers)
        XCTAssertEqual(controller.lastStopReportPositionSeconds, 640)
    }

    // MARK: - PlayerView real wiring check

    @MainActor
    func testPlayerViewWiresPlaybackWindowTransportAndProductionPort() throws {
        let appState = AppState()
        let window = makeIsolatedWindow()
        let barePlayer = AVPlayer()
        let controller = PlaybackWindowController(
            player: barePlayer,
            isKeyWindow: { $0 === window }
        )

        let item = VeleItem(
            id: "synthetic-wiring-item",
            name: "Synthetic Film",
            type: "Movie",
            runtimeTicks: 120 * 10_000_000,
            positionTicks: 40 * 10_000_000
        )
        let request = PlaybackRequest(
            item: item,
            url: URL(fileURLWithPath: "/dev/null"),
            mediaSourceId: "synthetic-source",
            playSessionId: "synthetic-session",
            localRemux: false
        )

        let view = PlayerView(
            request: request,
            controller: controller,
            loadMediaItem: false
        ).environmentObject(appState)

        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Verify PlayerView itself wired the transport, production port, key monitor, and observers.
        XCTAssertNotNil(
            controller.transport,
            "PlayerView must create and wire a PlaybackWindowTransport when it appears"
        )
        XCTAssertTrue(
            controller.port is AVPlayerPlaybackWindowPort,
            "PlayerView must wire AVPlayerPlaybackWindowPort as its production port"
        )
        XCTAssertTrue(controller.keyEventHandler.hostWindow === window)
        XCTAssertTrue(controller.isKeyMonitorInstalled)
        XCTAssertTrue(controller.hasActivePlayerObservers)
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")

        let rightEvent = try makeArrowKeyEvent(
            window: window,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")

        controller.selectRate(1.5)
        XCTAssertEqual(controller.snapshot.rate, 1.5)
        XCTAssertEqual(barePlayer.defaultRate, 1.5)

        controller.toggleReadout()
        XCTAssertEqual(controller.snapshot.readoutText, "-01:10")

        // Closing the view cleans up transport, key monitor, and player observers via onDisappear.
        window.contentView = nil
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(controller.isClosed)
        XCTAssertTrue(controller.transport?.isClosed == true)
        XCTAssertFalse(controller.isKeyMonitorInstalled)
        XCTAssertFalse(controller.hasActivePlayerObservers)
    }
}
