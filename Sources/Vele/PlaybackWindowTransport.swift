import Foundation
import VeleCore

/// Player backend for one playback window session. Tests supply a recording implementation.
public protocol PlaybackWindowPlayerPort: AnyObject {
    func seek(toAbsoluteSeconds seconds: Double)
    func setRate(_ rate: Double)
    func pause()
    func play()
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
/// and clock rules to a single player port.
public final class PlaybackWindowTransport {
    public let duration: Double

    private let player: PlaybackWindowPlayerPort
    private var clockSample: PlaybackClockSample
    private var rate: Double
    private var closed = false

    public init(
        duration: Double,
        startPosition: Double,
        player: PlaybackWindowPlayerPort,
        initialPaused: Bool = false,
        initialRate: Double = 1.0,
        initialClockMode: PlaybackClockMode = .elapsed
    ) {
        self.duration = duration
        self.player = player
        self.rate = initialRate
        let position = startPosition.isFinite ? startPosition : 0
        self.clockSample = PlaybackClockSample(
            position: position,
            duration: duration,
            mode: initialClockMode,
            paused: initialPaused,
            text: PlaybackClock.displayText(
                position: position,
                duration: duration,
                mode: initialClockMode
            )
        )
        if !initialPaused {
            player.play()
            player.setRate(initialRate)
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

    public func skipKey(_ key: PlaybackSkipKey, belongsToPlayerWindow: Bool) {
        guard !closed, belongsToPlayerWindow else { return }

        let direction = PlaybackSeek.direction(for: key)
        let target = PlaybackSeek.positionAfterStep(
            position: clockSample.position,
            duration: duration,
            direction: direction
        )
        player.seek(toAbsoluteSeconds: target)
        clockSample = PlaybackClock.afterSeek(sample: clockSample, to: target)
    }

    public func selectRate(_ requestedRate: Double) {
        guard !closed else { return }
        guard PlaybackRate.positionAfterRateChange(
            position: clockSample.position,
            requestedRate: requestedRate
        ) != nil else {
            return
        }

        rate = requestedRate
        player.setRate(requestedRate)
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
    }

    public func pause() {
        guard !closed, !clockSample.paused else { return }
        player.pause()
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: clockSample.mode,
            paused: true,
            text: clockSample.text
        )
    }

    public func resume() {
        guard !closed, clockSample.paused else { return }
        player.play()
        player.setRate(rate)
        clockSample = PlaybackClockSample(
            position: clockSample.position,
            duration: clockSample.duration,
            mode: clockSample.mode,
            paused: false,
            text: clockSample.text
        )
    }

    public func reportPosition(_ seconds: Double) {
        guard !closed else { return }
        clockSample = PlaybackClock.afterReportedPosition(sample: clockSample, position: seconds)
    }

    public func advanceTestClock(wallSeconds: Double) {
        guard !closed else { return }
        clockSample = PlaybackClock.afterPauseTick(sample: clockSample, wallAdvance: wallSeconds)
    }
}