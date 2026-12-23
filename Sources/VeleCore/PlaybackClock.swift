import Foundation

public enum PlaybackClockMode: Equatable, Sendable {
    case elapsed
    case remaining
}

public struct PlaybackClockSample: Equatable, Sendable {
    public let position: Double
    public let duration: Double
    public let mode: PlaybackClockMode
    public let paused: Bool
    public let text: String

    public init(position: Double, duration: Double, mode: PlaybackClockMode, paused: Bool, text: String) {
        self.position = position
        self.duration = duration
        self.mode = mode
        self.paused = paused
        self.text = text
    }
}

public enum PlaybackClock {
    public static func displayText(position: Double, duration: Double, mode: PlaybackClockMode) -> String {
        guard duration.isFinite, duration > 0, position.isFinite else {
            return mode == .remaining ? "-00:00" : "00:00"
        }

        let clampedPosition = min(max(position, 0), duration)
        let roundedDuration = duration.rounded(.toNearestOrAwayFromZero)
        let elapsed = min(clampedPosition.rounded(.toNearestOrAwayFromZero), roundedDuration)
        switch mode {
        case .elapsed: return formatInterval(from: 0, to: elapsed)
        case .remaining: return "-" + formatInterval(from: elapsed, to: roundedDuration)
        }
    }

    private static func formatInterval(from start: Double, to end: Double) -> String {
        if let endSeconds = UInt64(exactly: end), let startSeconds = UInt64(exactly: start) {
            let total = endSeconds - startSeconds
            return String(format: "%02llu:%02llu", total / 60, total % 60)
        }

        // Beyond UInt64, subtract and divide the decimal digits to preserve individual seconds.
        var digits = String(format: "%.0f", end).compactMap(\.wholeNumberValue)
        var startDigits = String(format: "%.0f", start).compactMap(\.wholeNumberValue)
        var borrow = 0
        for index in digits.indices.reversed() {
            let difference = digits[index] - (startDigits.popLast() ?? 0) - borrow
            borrow = difference < 0 ? 1 : 0
            digits[index] = difference + 10 * borrow
        }

        var minutes = ""
        var seconds = 0
        for digit in digits {
            let partial = seconds * 10 + digit
            if partial >= 60 || !minutes.isEmpty {
                minutes += String(partial / 60)
            }
            seconds = partial % 60
        }
        let padding = String(repeating: "0", count: max(0, 2 - minutes.count))
        return padding + minutes + String(format: ":%02d", Int32(seconds))
    }

    public static func toggled(_ mode: PlaybackClockMode) -> PlaybackClockMode {
        mode == .elapsed ? .remaining : .elapsed
    }

    public static func afterSeek(sample: PlaybackClockSample, to position: Double) -> PlaybackClockSample {
        guard position.isFinite else { return sample }
        return PlaybackClockSample(
            position: position,
            duration: sample.duration,
            mode: sample.mode,
            paused: sample.paused,
            text: displayText(position: position, duration: sample.duration, mode: sample.mode)
        )
    }

    public static func afterReportedPosition(sample: PlaybackClockSample, position: Double) -> PlaybackClockSample {
        guard !sample.paused else { return sample }
        return afterSeek(sample: sample, to: position)
    }

    public static func afterPauseTick(sample: PlaybackClockSample, wallAdvance _: Double) -> PlaybackClockSample {
        sample
    }
}
