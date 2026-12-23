import Foundation
import XCTest
@testable import VeleCore

final class DiagnosticsTests: XCTestCase {
    func testWindowMustOverlapAScreenWithPositiveArea() {
        let screens = [CGRect(x: -200, y: 0, width: 100, height: 100),
                       CGRect(x: 0, y: 0, width: 100, height: 100)]
        func visible(_ x: CGFloat) -> Bool {
            VeleDiagnostics.intersectsScreen(CGRect(x: x, y: 10, width: 30, height: 30), screens: screens)
        }
        XCTAssertFalse(visible(1100))
        XCTAssertFalse(visible(100))
        XCTAssertFalse(visible(-80))
        XCTAssertTrue(visible(-110))
        XCTAssertTrue(visible(99))
    }

    func testInitialSnapshotIsEmpty() {
        let diag = VeleDiagnostics()
        let snap = diag.snapshot()
        XCTAssertTrue(snap.endpoints.isEmpty)
        XCTAssertEqual(snap.images, VeleDiagnostics.ImageCounters())
    }

    func testRecordEndpointImageOutcomesAndReset() {
        let diag = VeleDiagnostics()
        diag.recordEndpoint(name: "views", ms: 42, status: 200)
        diag.recordEndpoint(name: "resume", ms: -5, status: 500)

        for outcome in VeleDiagnostics.ImageOutcome.allCases {
            diag.recordImage(outcome: outcome)
        }
        diag.recordImage(outcome: .memory)
        diag.recordImage(outcome: .network)

        let snap = diag.snapshot()
        XCTAssertEqual(snap.endpoints, [
            VeleDiagnostics.EndpointRecord(name: "views", ms: 42, status: 200),
            VeleDiagnostics.EndpointRecord(name: "resume", ms: 0, status: 500),
        ])
        XCTAssertEqual(
            snap.images,
            VeleDiagnostics.ImageCounters(memory: 2, disk: 1, network: 2, failed: 1, placeholder: 1)
        )

        diag.reset()
        let cleared = diag.snapshot()
        XCTAssertTrue(cleared.endpoints.isEmpty)
        XCTAssertEqual(cleared.images, VeleDiagnostics.ImageCounters())
    }

    func testConcurrentRecordingIsThreadSafe() async {
        let diag = VeleDiagnostics()
        let workers = 16
        let iterationsPerWorker = 50
        let outcomes = VeleDiagnostics.ImageOutcome.allCases

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    for i in 0..<iterationsPerWorker {
                        diag.recordEndpoint(name: "ep-\(worker % 4)", ms: i, status: 200)
                        let outcome = outcomes[i % outcomes.count]
                        diag.recordImage(outcome: outcome)
                        if i % 10 == 0 {
                            _ = diag.snapshot()
                        }
                    }
                }
            }
        }

        let snap = diag.snapshot()
        let expectedTotal = workers * iterationsPerWorker
        XCTAssertEqual(snap.endpoints.count, expectedTotal)

        let expectedPerOutcome = expectedTotal / outcomes.count
        XCTAssertEqual(snap.images.memory, expectedPerOutcome)
        XCTAssertEqual(snap.images.disk, expectedPerOutcome)
        XCTAssertEqual(snap.images.network, expectedPerOutcome)
        XCTAssertEqual(snap.images.failed, expectedPerOutcome)
        XCTAssertEqual(snap.images.placeholder, expectedPerOutcome)
    }

    func testSnapshotEncodingAndDecodingSchema() throws {
        let diag = Diagnostics()
        diag.recordEndpoint(name: "views", ms: 18, status: 200)
        diag.recordEndpoint(name: "latest", ms: 95, status: 200)
        diag.recordImage(outcome: .memory)
        diag.recordImage(outcome: .disk)
        diag.recordImage(outcome: .disk)
        diag.recordImage(outcome: .network)
        diag.recordImage(outcome: .failed)
        diag.recordImage(outcome: .placeholder)

        let original = diag.snapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(original)

        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let endpoints = try XCTUnwrap(raw["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.count, 2)
        XCTAssertEqual(endpoints[0]["name"] as? String, "views")
        XCTAssertEqual(endpoints[0]["ms"] as? Int, 18)
        XCTAssertEqual(endpoints[0]["status"] as? Int, 200)

        let images = try XCTUnwrap(raw["images"] as? [String: Int])
        XCTAssertEqual(images["memory"], 1)
        XCTAssertEqual(images["disk"], 2)
        XCTAssertEqual(images["network"], 1)
        XCTAssertEqual(images["failed"], 1)
        XCTAssertEqual(images["placeholder"], 1)

        let decoded = try JSONDecoder().decode(VeleDiagnostics.Snapshot.self, from: data)
        XCTAssertEqual(decoded, original)
    }
}
