import Foundation
import XCTest
import VeleCore

final class PlaybackRateTests: XCTestCase {
    func testSupportedExactRatesPreservePositionWithoutRounding() {
        let positions: [Double] = [0, 10, 59.5, 120]
        let rates: [Double] = [1, 1.5, 2]

        for position in positions {
            for rate in rates {
                let result = PlaybackRate.positionAfterRateChange(
                    position: position,
                    requestedRate: rate
                )
                XCTAssertEqual(
                    result?.bitPattern,
                    position.bitPattern,
                    "Expected exact position \(position) at rate \(rate)"
                )
            }
        }
    }

    func testSupportedRatesPreserveArbitraryFractionalPosition() {
        let position = 42.123456789
        for rate in [1.0, 1.5, 2.0] {
            let result = PlaybackRate.positionAfterRateChange(
                position: position,
                requestedRate: rate
            )
            XCTAssertEqual(result?.bitPattern, position.bitPattern)
        }
    }

    func testRatesWithinToleranceAreAccepted() {
        let position = 10.0
        let acceptedRates: [Double] = [
            1.0 + 1e-9,
            1.5 - 1e-9,
            1.0 - 1e-9,
            1.5 + 1e-9,
            2.0 - 1e-9,
            2.0 + 1e-9,
        ]

        for rate in acceptedRates {
            let result = PlaybackRate.positionAfterRateChange(
                position: position,
                requestedRate: rate
            )
            XCTAssertEqual(
                result?.bitPattern,
                position.bitPattern,
                "Expected rate \(rate) to be accepted"
            )
        }
    }

    func testUnsupportedAndOutOfToleranceRatesAreRejected() {
        let position = 10.0
        let rejectedRates: [Double] = [
            0,
            0.5,
            1.25,
            1.0 + 1e-8,
            1.0 - 1e-8,
            1.5 + 1e-8,
            1.5 - 1e-8,
            2.0 + 1e-8,
            2.0 - 1e-8,
            (1.0 + 1e-9).nextUp,
            (1.0 - 1e-9).nextDown,
            (1.5 + 1e-9).nextUp,
            (1.5 - 1e-9).nextDown,
            (2.0 + 1e-9).nextUp,
            (2.0 - 1e-9).nextDown,
            3,
            -1,
            -1.5,
            -2,
            .nan,
            .infinity,
            -.infinity,
        ]

        for rate in rejectedRates {
            XCTAssertNil(
                PlaybackRate.positionAfterRateChange(
                    position: position,
                    requestedRate: rate
                ),
                "Expected rate \(rate) to be rejected"
            )
        }
    }

    func testZeroRateRejectedEvenAtZeroPosition() {
        XCTAssertNil(
            PlaybackRate.positionAfterRateChange(position: 0, requestedRate: 0)
        )
    }

    func testNonFinitePositionIsRejected() {
        let nonFinitePositions: [Double] = [.nan, .infinity, -.infinity]
        let validRates: [Double] = [1, 1.5, 2]

        for position in nonFinitePositions {
            for rate in validRates {
                XCTAssertNil(
                    PlaybackRate.positionAfterRateChange(
                        position: position,
                        requestedRate: rate
                    ),
                    "Expected non-finite position \(position) at rate \(rate) to be rejected"
                )
            }
        }
    }
}
