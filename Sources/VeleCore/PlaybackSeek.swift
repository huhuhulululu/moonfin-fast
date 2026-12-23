import Foundation

public enum PlaybackSkipKey: Equatable, Sendable {
    case leftArrow
    case rightArrow
}

public enum PlaybackSkipDirection: Equatable, Sendable {
    case backward
    case forward
}

/// The keyboard skip rule for the player: one arrow key press moves the
/// playback position by a fixed 10 seconds and never leaves the playable range.
public enum PlaybackSeek {
    private static let stepSeconds: Double = 10

    public static func direction(for key: PlaybackSkipKey) -> PlaybackSkipDirection {
        switch key {
        case .leftArrow:
            return .backward
        case .rightArrow:
            return .forward
        }
    }

    /// Returns the position to seek to after one skip step.
    ///
    /// A duration that is not finite or not above zero has no playable range,
    /// so the result is 0. A position that is not finite counts as 0. Any other
    /// position is clamped into `0...duration` before the step and the result
    /// is clamped into the same range after it.
    public static func positionAfterStep(
        position: Double,
        duration: Double,
        direction: PlaybackSkipDirection
    ) -> Double {
        guard duration.isFinite, duration > 0 else {
            return 0
        }

        let start = position.isFinite ? clamp(position, upTo: duration) : 0
        let stepped: Double
        switch direction {
        case .backward:
            stepped = start - stepSeconds
        case .forward:
            stepped = start + stepSeconds
        }
        return clamp(stepped, upTo: duration)
    }

    private static func clamp(_ value: Double, upTo duration: Double) -> Double {
        min(max(value, 0), duration)
    }
}
