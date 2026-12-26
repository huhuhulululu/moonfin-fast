import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Vele
import VeleCore
import VelePlayer

final class PlaybackWindowWiringTests: XCTestCase {
    private final class RecordingPlayerTarget: PlaybackWindowAVPlayerTarget {
        /// When set, simulates an EVENT stream whose player keeps rate 1 while this returns `false`.
        var canAcceptNonOneRate: (() -> Bool)?
        /// When true, play transitions enter `.waitingToPlayAtSpecifiedRate` with rate 0.
        var startsWaitingForData = false
        /// When true (default), seeks complete immediately so present tests accept later reports at once.
        var autoCompleteSeek = true
        /// Completion flag used when `autoCompleteSeek` is `true`.
        var autoCompleteSeekFinished = true

        private var storedPlaybackRate: Float = 0
        var playbackRate: Float {
            get { storedPlaybackRate }
            set {
                rateWrites.append(Double(newValue))
                if playbackTimeControlStatus == .waitingToPlayAtSpecifiedRate {
                    storedPlaybackRate = 0
                } else if newValue > 0, let canAcceptNonOneRate, !canAcceptNonOneRate() {
                    storedPlaybackRate = 1
                } else {
                    storedPlaybackRate = newValue
                }
            }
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
        private var pendingSeekCompletions: [(Bool) -> Void] = []

        var pendingSeekCount: Int { pendingSeekCompletions.count }

        func playbackSeek(toPlayerSeconds seconds: Double, completion: @escaping (Bool) -> Void) {
            seekPlayerSeconds.append(seconds)
            if autoCompleteSeek {
                completion(autoCompleteSeekFinished)
            } else {
                pendingSeekCompletions.append(completion)
            }
        }

        func completePendingSeek(at index: Int = 0, finished: Bool) {
            precondition(pendingSeekCompletions.indices.contains(index))
            pendingSeekCompletions[index](finished)
        }

        func playbackPause() {
            pauseCount += 1
            playbackTimeControlStatus = .paused
            storedPlaybackRate = 0
        }

        func playbackPlay() {
            playCount += 1
            if startsWaitingForData {
                playbackTimeControlStatus = .waitingToPlayAtSpecifiedRate
                storedPlaybackRate = 0
            } else {
                playbackTimeControlStatus = .playing
                if let canAcceptNonOneRate, !canAcceptNonOneRate() {
                    storedPlaybackRate = 1
                } else {
                    storedPlaybackRate = playbackDefaultRate
                }
            }
        }

        func simulateBuiltInPause() {
            playbackTimeControlStatus = .paused
            storedPlaybackRate = 0
        }

        func simulateBuiltInPlay(resumedRate: Float? = nil) {
            if startsWaitingForData {
                playbackTimeControlStatus = .waitingToPlayAtSpecifiedRate
                storedPlaybackRate = 0
            } else {
                playbackTimeControlStatus = .playing
                let candidate = resumedRate ?? playbackDefaultRate
                if let canAcceptNonOneRate, !canAcceptNonOneRate() {
                    storedPlaybackRate = 1
                } else {
                    storedPlaybackRate = candidate
                }
            }
        }

        func simulateFinishedWaitingForData(playingRate: Float = 1) {
            startsWaitingForData = false
            playbackTimeControlStatus = .playing
            if let canAcceptNonOneRate, !canAcceptNonOneRate() {
                storedPlaybackRate = 1
            } else {
                storedPlaybackRate = playingRate
            }
        }

        func resetLog() {
            seekPlayerSeconds = []
            rateWrites = []
            defaultRateWrites = []
            pauseCount = 0
            playCount = 0
            pendingSeekCompletions = []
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

    // MARK: - Unknown length (length comes only from item runtime, never player item duration)

    private final class FiniteDurationPlayerItem: AVPlayerItem {
        private let fixedDuration: CMTime
        private let fixedSeekableRanges: [NSValue]

        init(durationSeconds: Double, seekableEndSeconds: Double? = nil) {
            self.fixedDuration = CMTime(seconds: durationSeconds, preferredTimescale: 600)
            if let seekableEndSeconds {
                let range = CMTimeRange(
                    start: .zero,
                    duration: CMTime(seconds: seekableEndSeconds, preferredTimescale: 600)
                )
                self.fixedSeekableRanges = [NSValue(timeRange: range)]
            } else {
                self.fixedSeekableRanges = []
            }
            super.init(asset: AVMutableComposition(), automaticallyLoadedAssetKeys: nil)
        }

        override var duration: CMTime { fixedDuration }
        override var seekableTimeRanges: [NSValue] { fixedSeekableRanges }
    }

    @MainActor
    func testUnknownLengthBlocksArrowKeysEvenWhenPlayerItemHasFiniteDuration() throws {
        // Direct playback without item runtime: recording port proves no seek is sent.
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
        XCTAssertTrue(controller.snapshot.duration.isNaN)
        XCTAssertEqual(
            controller.snapshot.readoutText,
            PlaybackClock.displayText(position: 40, duration: .nan, mode: .elapsed)
        )
        XCTAssertEqual(controller.snapshot.readoutText, "00:00")
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.position, 40)

        controller.toggleReadout()
        XCTAssertEqual(
            controller.snapshot.readoutText,
            PlaybackClock.displayText(position: 40, duration: .nan, mode: .remaining)
        )
        XCTAssertEqual(controller.snapshot.readoutText, "-00:00")

        // Real PlayerView + AVPlayer whose currentItem has a finite duration (120s):
        // without item runtime, player item duration is ignored and arrow keys do nothing.
        let viewWindow = makeIsolatedWindow()
        let barePlayer = AVPlayer()
        let finiteItem = FiniteDurationPlayerItem(durationSeconds: 120, seekableEndSeconds: 120)
        barePlayer.replaceCurrentItem(with: finiteItem)
        let viewController = PlaybackWindowController(
            player: barePlayer,
            isKeyWindow: { $0 === viewWindow }
        )
        mountPlayerView(
            in: viewWindow,
            controller: viewController,
            resumeSeconds: 40,
            runtimeSeconds: nil,
            localRemux: false
        )
        defer { closePlayerView(in: viewWindow, controller: viewController) }

        XCTAssertEqual(finiteItem.duration.seconds, 120, accuracy: 0.1)
        XCTAssertTrue(viewController.snapshot.duration.isNaN)
        XCTAssertEqual(viewController.snapshot.readoutText, "00:00")

        let viewLeft = try makeArrowKeyEvent(
            window: viewWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        let viewRight = try makeArrowKeyEvent(
            window: viewWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(viewController.handleKeyEvent(viewLeft))
        XCTAssertNil(viewController.handleKeyEvent(viewRight))
        XCTAssertEqual(viewController.snapshot.position, 40)
        XCTAssertTrue(viewController.snapshot.duration.isNaN)
        XCTAssertEqual(viewController.snapshot.readoutText, "00:00")
        viewController.toggleReadout()
        XCTAssertEqual(viewController.snapshot.readoutText, "-00:00")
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
            controller.stopPositionSeconds(currentPlayerTime: 60, originalPositionTicks: nil),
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

        // Failed start: the player never reports a position past the first second and its seeks
        // end unfinished, so the old progress stays, also when an arrow key moved the readout of
        // the dead player.
        target.autoCompleteSeekFinished = false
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
        target.autoCompleteSeekFinished = true
        controller.handlePlayerTimeReport(40)
        target.resetLog()
        for _ in 0..<4 {
            XCTAssertNil(controller.handleKeyEvent(leftEvent))
        }
        XCTAssertEqual(target.seekPlayerSeconds, [30, 20, 10, 0])
        XCTAssertEqual(controller.snapshot.position, 0)

        // The user stopped at 0: that is reported, not the old resume position of 40,
        // whether the player shows 0 or no time at all.
        for playerTime in [0, Double.nan] {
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
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: skipTarget), skipTarget)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: skipTarget, originalPositionTicks: nil), skipTarget)
        controller.handlePlayerTimeReport(skipTarget)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: skipTarget, originalPositionTicks: nil),
            skipTarget
        )
    }

    @MainActor
    func testLocalRemuxWithoutRuntimeBlocksArrowKeysEvenWithFinitePlayerItemDuration() throws {
        let resumeTicks: Int64 = 600 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: nil,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            initialClockMode: .remaining,
            seekableRangeEnd: { 30 }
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

        // A stream that never played stops at its resume position.
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            600
        )

        // Without an item runtime, even with 30 written seconds, arrow keys do nothing,
        // position does not jump to 0, and readout shows no length.
        controller.handlePlayerTimeReport(20)
        XCTAssertEqual(controller.snapshot.position, 620)
        XCTAssertTrue(controller.snapshot.duration.isNaN)
        XCTAssertEqual(controller.snapshot.readoutText, "-00:00")
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertNil(controller.handleKeyEvent(rightEvent))
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(controller.snapshot.position, 620)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 25), 625)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 25, originalPositionTicks: resumeTicks),
            625
        )
        controller.toggleReadout()
        XCTAssertEqual(controller.snapshot.readoutText, "00:00")

        // Real PlayerView + LocalRemux AVPlayer with a 30s finite player item duration and 30s written range:
        // player item duration is never used as film length (not 630), no skip happens, readout shows no length.
        let viewWindow = makeIsolatedWindow()
        let barePlayer = AVPlayer()
        let finiteWrittenItem = FiniteDurationPlayerItem(durationSeconds: 30, seekableEndSeconds: 30)
        barePlayer.replaceCurrentItem(with: finiteWrittenItem)
        let viewController = PlaybackWindowController(
            player: barePlayer,
            isKeyWindow: { $0 === viewWindow }
        )
        mountPlayerView(
            in: viewWindow,
            controller: viewController,
            resumeSeconds: 600,
            runtimeSeconds: nil,
            localRemux: true
        )

        XCTAssertEqual(finiteWrittenItem.duration.seconds, 30, accuracy: 0.1)
        XCTAssertEqual(PlaybackWindowController.seekableEndSeconds(for: barePlayer.currentItem), 30)
        XCTAssertTrue(viewController.snapshot.duration.isNaN)
        XCTAssertEqual(viewController.snapshot.readoutText, "00:00")

        viewController.handlePlayerTimeControlStatusChanged(isPaused: false)
        viewController.handlePlayerTimeReport(20)
        XCTAssertEqual(viewController.snapshot.position, 620)
        XCTAssertTrue(viewController.snapshot.duration.isNaN)
        XCTAssertEqual(viewController.snapshot.readoutText, "00:00")

        let viewLeft = try makeArrowKeyEvent(
            window: viewWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        let viewRight = try makeArrowKeyEvent(
            window: viewWindow,
            keyCode: PlaybackWindowKeyEventHandler.rightArrowKeyCode
        )
        XCTAssertNil(viewController.handleKeyEvent(viewLeft))
        XCTAssertNil(viewController.handleKeyEvent(viewRight))
        XCTAssertEqual(viewController.snapshot.position, 620)
        XCTAssertTrue(viewController.snapshot.duration.isNaN)
        viewController.toggleReadout()
        XCTAssertEqual(viewController.snapshot.readoutText, "-00:00")

        closePlayerView(in: viewWindow, controller: viewController)
        XCTAssertEqual(viewController.lastStopReportPositionSeconds, 620)
    }

    // MARK: - PlayerView closes with the stop position of the transport

    @MainActor
    private func mountPlayerView(
        in window: NSWindow,
        controller: PlaybackWindowController,
        resumeSeconds: Int64,
        runtimeSeconds: Int64?,
        localRemux: Bool
    ) {
        let item = VeleItem(
            id: "synthetic-stop-item",
            name: "Synthetic Film",
            type: "Movie",
            runtimeTicks: runtimeSeconds.map { $0 * 10_000_000 },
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

    // MARK: - Point 7: Selected rate always reaches the player

    @MainActor
    func testEarlySelectedRateReachesPlayerOnceSeekableRangeAppearsWithoutUserAction() {
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(rateSyncPollInterval: 0.05)

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.0,
            seekableRangeEnd: { writtenSeconds }
        )
        defer { controller.closeSession() }

        XCTAssertEqual(target.playbackRate, 1.0)
        target.resetLog()

        // Selecting 1.5 before a seekable range exists updates defaultRate, while the player keeps rate 1.
        controller.selectRate(1.5)
        XCTAssertEqual(controller.snapshot.rate, 1.5)
        XCTAssertEqual(target.playbackDefaultRate, 1.5)
        XCTAssertEqual(target.playbackRate, 1.0)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        target.resetLog()

        // Once the item gets a seekable range, the rate reaches the player within 1 second
        // without any user action, and then nothing more is sent.
        writtenSeconds = 12
        spinMainRunLoop { abs(target.playbackRate - 1.5) <= 1e-4 }
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertEqual(target.rateWrites, [1.5])
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Further observer callbacks and elapsed time send nothing more once the rate is taken.
        controller.handlePlayerSeekableRangeChanged()
        controller.handlePlayerTimeReport(10)
        controller.handlePlayerRateChanged()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(target.rateWrites, [1.5])
    }

    @MainActor
    func testEarlySelectedRatePausedBeforeRangeSendsNothingUntilResume() {
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(rateSyncPollInterval: 0.05)

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.0,
            seekableRangeEnd: { writtenSeconds }
        )
        defer { controller.closeSession() }

        controller.selectRate(1.5)
        XCTAssertEqual(target.playbackRate, 1.0)

        // Pause before the seekable range arrives.
        target.simulateBuiltInPause()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)
        target.resetLog()

        // Seekable range arrives while paused: nothing is sent and the player stays paused.
        writtenSeconds = 18
        controller.handlePlayerSeekableRangeChanged()
        controller.handlePlayerTimeReport(5)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertTrue(target.rateWrites.isEmpty)
        XCTAssertTrue(target.defaultRateWrites.isEmpty)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
        XCTAssertEqual(target.playCount, 0)
        XCTAssertEqual(target.playbackRate, 0)
        XCTAssertEqual(target.playbackTimeControlStatus, .paused)

        // Resuming via built-in controls delivers 1.5 if the player came back at rate 1.
        target.simulateBuiltInPlay(resumedRate: 1.0)
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        XCTAssertEqual(target.playCount, 0)
        XCTAssertEqual(target.rateWrites, [1.5])
        XCTAssertEqual(target.playbackRate, 1.5)

        // Once taken, nothing further is sent.
        controller.handlePlayerTimeReport(6)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        XCTAssertEqual(target.rateWrites, [1.5])
    }

    @MainActor
    func testEarlySelectedRateReplacedByTwoSendsTwoOnlyOnceRangeAppears() {
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(rateSyncPollInterval: 0.05)

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.0,
            seekableRangeEnd: { writtenSeconds }
        )
        defer { controller.closeSession() }

        controller.selectRate(1.5)
        controller.selectRate(2.0)
        XCTAssertEqual(controller.snapshot.rate, 2.0)
        XCTAssertEqual(target.playbackRate, 1.0)
        target.resetLog()

        writtenSeconds = 12
        controller.handlePlayerSeekableRangeChanged()
        XCTAssertEqual(target.rateWrites, [2.0])
        XCTAssertEqual(target.playbackRate, 2.0)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Subsequent observer callbacks and ticks send nothing more.
        controller.handlePlayerTimeReport(8)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(target.rateWrites, [2.0])
    }

    @MainActor
    func testEarlySelectedRateAfterClosingSendsNothing() {
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(rateSyncPollInterval: 0.05)

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.0,
            seekableRangeEnd: { writtenSeconds }
        )

        controller.selectRate(1.5)
        XCTAssertEqual(target.playbackRate, 1.0)

        controller.closeSession()
        target.resetLog()

        writtenSeconds = 24
        controller.handlePlayerSeekableRangeChanged()
        controller.handlePlayerTimeReport(10)
        controller.handlePlayerRateChanged()
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

        XCTAssertTrue(target.rateWrites.isEmpty)
        XCTAssertTrue(target.defaultRateWrites.isEmpty)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)
    }

    @MainActor
    func testInitialRateOnePointFiveReachesPlayerOnceSeekableRangeAppearsAndStops() {
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(rateSyncPollInterval: 0.05)

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.5,
            seekableRangeEnd: { writtenSeconds }
        )
        defer { controller.closeSession() }

        XCTAssertEqual(controller.snapshot.rate, 1.5)
        XCTAssertEqual(target.playbackDefaultRate, 1.5)
        XCTAssertEqual(target.playbackRate, 1.0)
        target.resetLog()

        writtenSeconds = 12
        spinMainRunLoop { abs(target.playbackRate - 1.5) <= 1e-4 }
        XCTAssertEqual(target.rateWrites, [1.5])
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Nothing further is sent once taken.
        controller.handlePlayerTimeReport(15)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(target.rateWrites, [1.5])
    }

    @MainActor
    func testWaitingForDataPlayerIsNotPausedAndRetriesAtMostOncePerSecond() {
        var now: TimeInterval = 100
        var writtenSeconds: Double? = nil
        let target = RecordingPlayerTarget()
        target.startsWaitingForData = true
        target.canAcceptNonOneRate = { writtenSeconds != nil }
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 600)
        let controller = PlaybackWindowController(
            monotonicClock: { now },
            rateSyncPollInterval: 10 // drive deterministically via observer callbacks in this test
        )

        controller.configureSession(
            duration: 7200,
            startPosition: 600,
            offset: 600,
            isLocalRemux: true,
            port: port,
            initialPaused: false,
            initialRate: 1.5,
            seekableRangeEnd: { writtenSeconds }
        )
        defer { controller.closeSession() }

        XCTAssertEqual(target.playbackTimeControlStatus, .waitingToPlayAtSpecifiedRate)
        XCTAssertEqual(target.playbackRate, 0)
        XCTAssertEqual(target.rateWrites, [1.5])
        target.resetLog()

        // While waiting for data, callbacks within 1 second do not re-send the rate.
        now = 100.3
        controller.handlePlayerRateChanged()
        now = 100.6
        writtenSeconds = 12
        controller.handlePlayerSeekableRangeChanged()
        now = 100.99
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        XCTAssertTrue(target.rateWrites.isEmpty)

        // At 1 second after the previous attempt, waiting-for-data player gets the rate again.
        now = 101.0
        controller.handlePlayerRateChanged()
        XCTAssertEqual(target.rateWrites, [1.5])

        // Still within 1 second of 101.0: no extra write.
        now = 101.5
        controller.handlePlayerRateChanged()
        XCTAssertEqual(target.rateWrites, [1.5])

        // Once buffering finishes and playback starts at rate 1.0, 1.5 is applied immediately and taken.
        now = 101.6
        target.simulateFinishedWaitingForData(playingRate: 1.0)
        controller.handlePlayerTimeControlStatusChanged(isPaused: false)
        XCTAssertEqual(target.rateWrites, [1.5, 1.5])
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertTrue(target.seekPlayerSeconds.isEmpty)

        // Already playing at 1.5: nothing more is sent.
        now = 105.0
        controller.handlePlayerTimeReport(20)
        controller.handlePlayerRateChanged()
        XCTAssertEqual(target.rateWrites, [1.5, 1.5])
    }

    // MARK: - Point 8: Position holds target after skip until seek finishes or report arrives within 1s

    @MainActor
    func testSkipWaitIgnoresOldPositionReportUntilSeekCompletes() throws {
        let resumeTicks: Int64 = 60 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")

        // Stale reports of the old position (60) or another position (65) change nothing during the wait.
        controller.handlePlayerTimeReport(60)
        controller.handlePlayerTimeReport(65)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
        XCTAssertEqual(controller.lastPlayerPosition, 60)
        XCTAssertEqual(controller.highestPlayerPosition, 60)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 60), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 60, originalPositionTicks: resumeTicks),
            50
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            50
        )

        // Once the seek completes, reports of 50 and 51 count as before.
        target.completePendingSeek(finished: true)
        controller.handlePlayerTimeReport(50)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
        XCTAssertEqual(controller.lastPlayerPosition, 50)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 50), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 50, originalPositionTicks: resumeTicks),
            50
        )

        controller.handlePlayerTimeReport(51)
        XCTAssertEqual(controller.snapshot.position, 51)
        XCTAssertEqual(controller.snapshot.readoutText, "00:51")
        XCTAssertEqual(controller.lastPlayerPosition, 51)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 51), 51)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 51, originalPositionTicks: resumeTicks),
            51
        )
    }

    @MainActor
    func testSkipWaitWhilePausedIgnoresOldPositionReportUntilSeekCompletes() throws {
        let resumeTicks: Int64 = 60 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.simulateBuiltInPause()
        controller.handlePlayerTimeControlStatusChanged(isPaused: true)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertTrue(controller.snapshot.paused)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")

        // Stale reports of 60 or 70 while paused during the wait change nothing.
        controller.handlePlayerTimeReport(60)
        controller.handlePlayerTimeReport(70)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
        XCTAssertEqual(controller.lastPlayerPosition, 60)
        XCTAssertEqual(controller.highestPlayerPosition, 60)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 60), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 60, originalPositionTicks: resumeTicks),
            50
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            50
        )

        // Once the seek completes, reports of 50 and 51 count for progress/stop while readout stays paused.
        target.completePendingSeek(finished: true)
        controller.handlePlayerTimeReport(50)
        XCTAssertEqual(controller.lastPlayerPosition, 50)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 50), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 50, originalPositionTicks: resumeTicks),
            50
        )

        controller.handlePlayerTimeReport(51)
        XCTAssertEqual(controller.lastPlayerPosition, 51)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 51), 51)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 51, originalPositionTicks: resumeTicks),
            51
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            51
        )
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
    }

    @MainActor
    func testSkipWaitEndsOnTimeReportWithinOneSecondInsteadOfSeekCompletion() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(controller.snapshot.position, 50)

        // Reports more than 1s away do not end the wait.
        controller.handlePlayerTimeReport(60)
        controller.handlePlayerTimeReport(51.1)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.lastPlayerPosition, 60)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 60), 50)

        // A report of 50 (within 1s of target) ends the wait without waiting for seek completion.
        controller.handlePlayerTimeReport(50)
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.lastPlayerPosition, 50)

        controller.handlePlayerTimeReport(51)
        XCTAssertEqual(controller.snapshot.position, 51)
        XCTAssertEqual(controller.snapshot.readoutText, "00:51")
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 51), 51)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 51, originalPositionTicks: nil), 51)

        // Late completion of the already-satisfied seek changes nothing.
        target.completePendingSeek(finished: true)
        XCTAssertEqual(controller.snapshot.position, 51)
    }

    @MainActor
    func testTwoSkipsDuringWaitStartFromFirstTargetAndIgnoreLateFirstSeekCompletion() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50, 40])
        XCTAssertEqual(controller.snapshot.position, 40)
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")

        // The first seek finishes late (unfinished or finished): changes nothing, wait for 40 continues.
        target.completePendingSeek(at: 0, finished: false)
        controller.handlePlayerTimeReport(50)
        controller.handlePlayerTimeReport(60)
        XCTAssertEqual(controller.snapshot.position, 40)
        XCTAssertEqual(controller.snapshot.readoutText, "00:40")
        XCTAssertEqual(controller.lastPlayerPosition, 60)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 50), 40)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 50, originalPositionTicks: nil), 40)

        // The second seek ends: reports of 40 and 41 now count.
        target.completePendingSeek(at: 1, finished: true)
        controller.handlePlayerTimeReport(40)
        XCTAssertEqual(controller.snapshot.position, 40)
        XCTAssertEqual(controller.lastPlayerPosition, 40)

        controller.handlePlayerTimeReport(41)
        XCTAssertEqual(controller.snapshot.position, 41)
        XCTAssertEqual(controller.snapshot.readoutText, "00:41")
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 41), 41)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 41, originalPositionTicks: nil), 41)
    }

    @MainActor
    func testUnfinishedSeekEndsWaitSoBuiltInSliderDragIsNotLost() throws {
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        controller.handlePlayerTimeReport(60)
        XCTAssertEqual(controller.snapshot.position, 50)

        // Built-in scrubber drag interrupts the seek: seek ends unfinished, wait ends.
        target.completePendingSeek(finished: false)

        // Next report gives the real position from the slider drag (85).
        controller.handlePlayerTimeReport(85)
        XCTAssertEqual(controller.snapshot.position, 85)
        XCTAssertEqual(controller.snapshot.readoutText, "01:25")
        XCTAssertEqual(controller.lastPlayerPosition, 85)
        XCTAssertEqual(controller.highestPlayerPosition, 85)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 85), 85)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 85, originalPositionTicks: nil), 85)
    }

    @MainActor
    func testClosingDuringSkipWaitReportsTargetAndIgnoresLateSeekCompletion() throws {
        let resumeTicks: Int64 = 60 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        controller.handlePlayerTimeReport(60)
        XCTAssertEqual(controller.snapshot.position, 50)

        // Closing during the wait reports the target (50), not the stale player position (60).
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 60, originalPositionTicks: resumeTicks),
            50
        )
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            50
        )

        let snapshotBeforeClose = controller.snapshot
        controller.closeSession()

        // Late seek end and late position report after close change nothing.
        target.completePendingSeek(finished: true)
        controller.handlePlayerTimeReport(60)
        XCTAssertTrue(controller.isClosed)
        XCTAssertEqual(controller.snapshot, snapshotBeforeClose)
        XCTAssertEqual(controller.lastPlayerPosition, 60)
    }

    @MainActor
    func testRateSyncContinuesDuringSkipWait() throws {
        var canAcceptRate = false
        let playerWindow = makeIsolatedWindow()
        let target = RecordingPlayerTarget()
        target.canAcceptNonOneRate = { canAcceptRate }
        target.autoCompleteSeek = false
        let port = AVPlayerPlaybackWindowPort(target: target, timeOffset: 0)
        let controller = PlaybackWindowController(
            isKeyWindow: { $0 === playerWindow },
            rateSyncPollInterval: 0.05
        )
        controller.setHostWindow(playerWindow)
        controller.configureSession(
            duration: 120,
            startPosition: 60,
            port: port,
            initialPaused: false,
            initialRate: 1.0,
            seekableRangeEnd: { canAcceptRate ? 120 : nil }
        )
        defer { controller.closeSession() }

        controller.handlePlayerTimeReport(60)
        controller.selectRate(1.5)
        XCTAssertEqual(target.playbackRate, 1.0)
        target.resetLog()

        // Start a skip wait via the key event handler.
        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(target.seekPlayerSeconds, [50])

        // Stale report during wait keeps position at 50 while rate sync remains active.
        controller.handlePlayerTimeReport(60)
        XCTAssertEqual(controller.snapshot.position, 50)

        // Once the player can take the rate, Point 7 delivers 1.5 during the skip wait without disturbing position 50.
        canAcceptRate = true
        controller.handlePlayerTimeReport(60)
        XCTAssertEqual(target.playbackRate, 1.5)
        XCTAssertEqual(target.rateWrites, [1.5])
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 60), 50)
        XCTAssertEqual(controller.stopPositionSeconds(currentPlayerTime: 60, originalPositionTicks: nil), 50)
    }

    // MARK: - Point 9: Pending skip before any report, and real player time right after seek end

    @MainActor
    func testPendingSkipBeforeAnyTimeReportReportsTargetForProgressAndStopOnImmediateClose() throws {
        let resumeTicks: Int64 = 60 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        target.resetLog()
        target.autoCompleteSeek = false

        // No time report at all; left key skips from 60 to 50 and holds the seek pending.
        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")

        // Closed at once with player time 0 and old progress 60: both progress and stop are 50.
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 0), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 0, originalPositionTicks: resumeTicks),
            50
        )

        let snapshotBeforeClose = controller.snapshot
        controller.closeSession()
        target.completePendingSeek(finished: true)
        controller.handlePlayerTimeReport(60)
        XCTAssertTrue(controller.isClosed)
        XCTAssertEqual(controller.snapshot, snapshotBeforeClose)
    }

    @MainActor
    func testUnfinishedSkipUsesRealPlayerTimeWithoutFurtherTimeReport() throws {
        let resumeTicks: Int64 = 60 * 10_000_000
        let playerWindow = makeIsolatedWindow()
        let (controller, target) = makeWiredController(
            hostWindow: playerWindow,
            duration: 120,
            startPosition: 60
        )
        controller.handlePlayerTimeReport(60)
        target.resetLog()
        target.autoCompleteSeek = false

        let leftEvent = try makeArrowKeyEvent(
            window: playerWindow,
            keyCode: PlaybackWindowKeyEventHandler.leftArrowKeyCode
        )
        XCTAssertNil(controller.handleKeyEvent(leftEvent))
        XCTAssertEqual(target.seekPlayerSeconds, [50])
        XCTAssertEqual(controller.snapshot.position, 50)
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")

        // Seek ends unfinished while the player is already at 85; closed without a further report.
        target.completePendingSeek(finished: false)

        // Readout still follows with the next report, while progress and stop use the real time 85.
        XCTAssertEqual(controller.snapshot.readoutText, "00:50")
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 85), 85)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: 85, originalPositionTicks: resumeTicks),
            85
        )
        // When the player gives no usable time (0 or NaN) and has not reported since, target 50 stays the fallback.
        XCTAssertEqual(controller.progressReportPositionSeconds(currentPlayerTime: 0), 50)
        XCTAssertEqual(
            controller.stopPositionSeconds(currentPlayerTime: .nan, originalPositionTicks: resumeTicks),
            50
        )

        controller.closeSession()
        XCTAssertTrue(controller.isClosed)
    }
}
