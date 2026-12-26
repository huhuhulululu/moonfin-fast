import AppKit
import AVFoundation
import Foundation
import VeleCore

/// Player backend for one playback window session. Tests supply a recording implementation.
public protocol PlaybackWindowPlayerPort: AnyObject {
    func seek(toAbsoluteSeconds seconds: Double)
    func setRate(_ rate: Double)
    func pause()
    func play()
}

/// Low-level player target used by `AVPlayerPlaybackWindowPort`.
/// `AVPlayer` conforms directly; tests can supply a recording target to verify
/// player-relative seek offsets without opening media or contacting a network.
protocol PlaybackWindowAVPlayerTarget: AnyObject {
    var playbackRate: Float { get set }
    var playbackDefaultRate: Float { get set }
    var playbackTimeControlStatus: AVPlayer.TimeControlStatus { get }
    func playbackSeek(toPlayerSeconds seconds: Double)
    func playbackPause()
    func playbackPlay()
}

extension AVPlayer: PlaybackWindowAVPlayerTarget {
    var playbackRate: Float {
        get { rate }
        set { rate = newValue }
    }

    var playbackDefaultRate: Float {
        get { defaultRate }
        set { defaultRate = newValue }
    }

    var playbackTimeControlStatus: AVPlayer.TimeControlStatus {
        timeControlStatus
    }

    func playbackSeek(toPlayerSeconds seconds: Double) {
        seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func playbackPause() {
        pause()
    }

    func playbackPlay() {
        play()
    }
}

/// Production player port backed by an `AVPlayer`.
///
/// Never starts a paused player when updating rate, keeps `defaultRate` in sync
/// so built-in play resumes at the selected rate, and subtracts `timeOffset`
/// (the LocalRemux resume offset) on seeks without ever seeking below zero.
public final class AVPlayerPlaybackWindowPort: PlaybackWindowPlayerPort {
    private let target: PlaybackWindowAVPlayerTarget
    public let timeOffset: Double

    public init(player: AVPlayer, timeOffset: Double = 0) {
        self.target = player
        self.timeOffset = (timeOffset.isFinite && timeOffset > 0) ? timeOffset : 0
    }

    init(target: PlaybackWindowAVPlayerTarget, timeOffset: Double = 0) {
        self.target = target
        self.timeOffset = (timeOffset.isFinite && timeOffset > 0) ? timeOffset : 0
    }

    public func seek(toAbsoluteSeconds seconds: Double) {
        guard seconds.isFinite else { return }
        let playerSeconds = max(0, seconds - timeOffset)
        target.playbackSeek(toPlayerSeconds: playerSeconds)
    }

    public func setRate(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }
        let floatRate = Float(rate)
        target.playbackDefaultRate = floatRate
        if !isPlayerPaused {
            target.playbackRate = floatRate
        }
    }

    public func pause() {
        target.playbackPause()
    }

    public func play() {
        target.playbackPlay()
    }

    private var isPlayerPaused: Bool {
        target.playbackTimeControlStatus == .paused && target.playbackRate == 0
    }
}

public struct PlaybackWindowTransportSnapshot: Equatable, Sendable {
    public let position: Double
    public let duration: Double
    public let rate: Double
    public let paused: Bool
    public let clockMode: PlaybackClockMode
    public let readoutText: String

    public init(
        position: Double,
        duration: Double,
        rate: Double,
        paused: Bool,
        clockMode: PlaybackClockMode,
        readoutText: String
    ) {
        self.position = position
        self.duration = duration
        self.rate = rate
        self.paused = paused
        self.clockMode = clockMode
        self.readoutText = readoutText
    }
}

/// Action entry for the playback window: one instance per playback, wiring seek, rate,
/// and clock rules to a single player port. All positions are positions in the film.
public final class PlaybackWindowTransport {
    public private(set) var duration: Double
    public var onSnapshotChange: ((PlaybackWindowTransportSnapshot) -> Void)?

    private let player: PlaybackWindowPlayerPort
    private let seekBounds: (() -> ClosedRange<Double>?)?
    private var clockSample: PlaybackClockSample
    private var rate: Double
    private var rateNeedsSyncOnResume: Bool
    private var closed = false

    public var isClosed: Bool { closed }

    public init(
        duration: Double,
        startPosition: Double,
        player: PlaybackWindowPlayerPort,
        initialPaused: Bool = false,
        initialRate: Double = 1.0,
        initialClockMode: PlaybackClockMode = .elapsed,
        seekBounds: (() -> ClosedRange<Double>?)? = nil
    ) {
        self.duration = duration
        self.player = player
        self.seekBounds = seekBounds

        let validatedRate: Double
        if PlaybackRate.positionAfterRateChange(position: 0, requestedRate: initialRate) != nil {
            validatedRate = initialRate
        } else {
            validatedRate = 1.0
        }
        self.rate = validatedRate

        self.clockSample = PlaybackClockSample(
            position: startPosition,
            duration: duration,
            mode: initialClockMode,
            paused: initialPaused,
            text: PlaybackClock.displayText(
                position: startPosition,
                duration: duration,
                mode: initialClockMode
            )
        )

        if !initialPaused {
            self.rateNeedsSyncOnResume = false
            player.play()
            player.setRate(validatedRate)
        } else {
            self.rateNeedsSyncOnResume = validatedRate != 1.0
        }
    }

    public var snapshot: PlaybackWindowTransportSnapshot {
        PlaybackWindowTransportSnapshot(
            position: clockSample.position,
            duration: clockSample.duration,
            rate: rate,
            paused: clockSample.paused,
            clockMode: clockSample.mode,
            readoutText: clockSample.text
        )
    }

    public func close() {
        closed = true
    }

    @discardableResult
    public func skipKey(_ key: PlaybackSkipKey, belongsToPlayerWindow: Bool) -> Bool {
        guard !closed, belongsToPlayerWindow else { return false }
        guard duration.isFinite, duration > 0 else { return false }

        let direction = PlaybackSeek.direction(for: key)
        var target = PlaybackSeek.positionAfterStep(
            position: clockSample.position,
            duration: duration,
            direction: direction
        )

        if let seekBounds {
            guard let bounds = seekBounds(),
                  bounds.lowerBound.isFinite,
                  bounds.upperBound.isFinite,
                  bounds.lowerBound <= bounds.upperBound else {
                return false
            }
            let lower = max(0, bounds.lowerBound)
            let upper = min(duration, bounds.upperBound)
            guard lower <= upper else { return false }
            target = min(max(target, lower), upper)
        }

        player.seek(toAbsoluteSeconds: target)
        clockSample = PlaybackClock.afterSeek(sample: clockSample, to: target)
        notifyChange()
        return true
    }

    public func selectRate(_ requestedRate: Double) {
        guard !closed else { return }
        let validationPosition = clockSample.position.isFinite ? clockSample.position : 0
        guard PlaybackRate.positionAfterRateChange(
            position: validationPosition,
            requestedRate: requestedRate
        ) != nil else {
            return
        }

        rate = requestedRate
        if clockSample.paused {
            rateNeedsSyncOnResume = true
        } else {
            rateNeedsSyncOnResume = false
            player.setRate(requestedRate)
        }
        notifyChange()
    }

    public func toggleReadout() {
        guard !closed else { return }

        let mode = PlaybackClock.toggled(clockSample.mode)
        let text = PlaybackClock.displayText(
            position: clockSample.position,
            duration: duration,
            mode: mode
        )
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: mode,
            paused: clockSample.paused,
            text: text
        )
        notifyChange()
    }

    public func pause() {
        guard !closed, !clockSample.paused else { return }
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: clockSample.mode,
            paused: true,
            text: clockSample.text
        )
        player.pause()
        notifyChange()
    }

    public func resume() {
        guard !closed, clockSample.paused else { return }
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: clockSample.mode,
            paused: false,
            text: clockSample.text
        )
        rateNeedsSyncOnResume = false
        player.play()
        player.setRate(rate)
        notifyChange()
    }

    /// Synchronizes paused/playing state observed from the player's built-in controls
    /// without echoing a second pause or play command back to the player.
    /// Returns `true` if a rate chosen while paused was sent to the player on resume.
    @discardableResult
    public func observePlaybackPaused(_ isPaused: Bool) -> Bool {
        guard !closed, clockSample.paused != isPaused else { return false }
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: clockSample.mode,
            paused: isPaused,
            text: clockSample.text
        )
        var syncedDeferredRate = false
        if !isPaused, rateNeedsSyncOnResume {
            rateNeedsSyncOnResume = false
            player.setRate(rate)
            syncedDeferredRate = true
        }
        notifyChange()
        return syncedDeferredRate
    }

    public func reportPosition(_ seconds: Double) {
        guard !closed else { return }
        let updated = PlaybackClock.afterReportedPosition(sample: clockSample, position: seconds)
        clockSample = updated
        notifyChange()
    }

    public func updateDuration(_ newDuration: Double) {
        guard !closed, newDuration.isFinite, newDuration > 0 else { return }
        guard duration != newDuration else { return }
        duration = newDuration
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: newDuration,
            mode: clockSample.mode,
            paused: clockSample.paused,
            text: PlaybackClock.displayText(
                position: clockSample.position,
                duration: newDuration,
                mode: clockSample.mode
            )
        )
        notifyChange()
    }

    private func notifyChange() {
        onSnapshotChange?(snapshot)
    }
}

enum PlaybackWindowRateOption: Double, CaseIterable, Identifiable {
    case one = 1.0
    case onePointFive = 1.5
    case two = 2.0

    var id: Double { rawValue }
    var rate: Double { rawValue }

    var label: String {
        switch self {
        case .one: return "1×"
        case .onePointFive: return "1.5×"
        case .two: return "2×"
        }
    }
}

/// Handles unmodified Left/Right arrow key events exclusively for the key player window.
@MainActor
final class PlaybackWindowKeyEventHandler {
    static let leftArrowKeyCode: UInt16 = 123
    static let rightArrowKeyCode: UInt16 = 124

    private(set) weak var hostWindow: NSWindow?
    var isKeyWindow: @MainActor (NSWindow) -> Bool
    var isActive: () -> Bool
    var onSkipKey: (PlaybackSkipKey, Bool) -> Void

    init(
        hostWindow: NSWindow? = nil,
        isKeyWindow: @escaping @MainActor (NSWindow) -> Bool = { $0.isKeyWindow },
        isActive: @escaping () -> Bool = { true },
        onSkipKey: @escaping (PlaybackSkipKey, Bool) -> Void = { _, _ in }
    ) {
        self.hostWindow = hostWindow
        self.isKeyWindow = isKeyWindow
        self.isActive = isActive
        self.onSkipKey = onSkipKey
    }

    func setHostWindow(_ window: NSWindow?) {
        if hostWindow !== window {
            hostWindow = window
        }
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard isActive() else { return event }
        guard event.type == .keyDown else { return event }
        guard let skipKey = Self.skipKey(for: event) else { return event }

        let belongsToKeyPlayerWindow: Bool
        if let hostWindow,
           let eventWindow = event.window,
           eventWindow === hostWindow,
           isKeyWindow(hostWindow) {
            belongsToKeyPlayerWindow = true
        } else {
            belongsToKeyPlayerWindow = false
        }

        guard belongsToKeyPlayerWindow else {
            onSkipKey(skipKey, false)
            return event
        }

        if !event.isARepeat {
            onSkipKey(skipKey, true)
        }
        return nil
    }

    private static func skipKey(for event: NSEvent) -> PlaybackSkipKey? {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard event.modifierFlags.intersection(disallowedModifiers).isEmpty else {
            return nil
        }
        switch event.keyCode {
        case leftArrowKeyCode:
            return .leftArrow
        case rightArrowKeyCode:
            return .rightArrow
        default:
            return nil
        }
    }
}
