import Foundation

public enum PlaybackRate {
    private static let supportedRates: [Double] = [1.0, 1.5, 2.0]
    private static let tolerance: Double = 1e-9

    public static func positionAfterRateChange(
        position: Double,
        requestedRate: Double
    ) -> Double? {
        guard position.isFinite, requestedRate.isFinite else {
            return nil
        }
        guard isSupportedRate(requestedRate) else {
            return nil
        }
        return position
    }

    private static func isSupportedRate(_ requestedRate: Double) -> Bool {
        supportedRates.contains { supportedRate in
            requestedRate >= supportedRate - tolerance && requestedRate <= supportedRate + tolerance
        }
    }
}
