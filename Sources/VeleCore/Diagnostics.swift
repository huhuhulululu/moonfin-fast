import Foundation

public final class VeleDiagnostics: @unchecked Sendable {
    public enum ImageOutcome: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case memory
        case disk
        case network
        case failed
        case placeholder
    }

    public struct EndpointRecord: Codable, Equatable, Sendable {
        public let name: String
        public let ms: Int
        public let status: Int

        public init(name: String, ms: Int, status: Int) {
            self.name = name
            self.ms = ms
            self.status = status
        }
    }

    public struct ImageCounters: Codable, Equatable, Sendable {
        public var memory: Int
        public var disk: Int
        public var network: Int
        public var failed: Int
        public var placeholder: Int

        public init(
            memory: Int = 0,
            disk: Int = 0,
            network: Int = 0,
            failed: Int = 0,
            placeholder: Int = 0
        ) {
            self.memory = memory
            self.disk = disk
            self.network = network
            self.failed = failed
            self.placeholder = placeholder
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let endpoints: [EndpointRecord]
        public let images: ImageCounters

        public init(endpoints: [EndpointRecord], images: ImageCounters) {
            self.endpoints = endpoints
            self.images = images
        }
    }

    public static let shared = VeleDiagnostics()

    private let lock = NSLock()
    private var endpoints: [EndpointRecord] = []
    private var images = ImageCounters()

    public init() {}

    public static func intersectsScreen(_ frame: CGRect, screens: [CGRect]) -> Bool {
        screens.contains { NSIntersectsRect(frame, $0) }
    }

    public func recordEndpoint(name: String, ms: Int, status: Int) {
        let record = EndpointRecord(name: name, ms: max(0, ms), status: status)
        lock.withLock {
            endpoints.append(record)
        }
    }

    public func recordImage(outcome: ImageOutcome) {
        lock.withLock {
            switch outcome {
            case .memory:
                images.memory += 1
            case .disk:
                images.disk += 1
            case .network:
                images.network += 1
            case .failed:
                images.failed += 1
            case .placeholder:
                images.placeholder += 1
            }
        }
    }

    public func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(endpoints: endpoints, images: images)
        }
    }

    public func reset() {
        lock.withLock {
            endpoints.removeAll()
            images = ImageCounters()
        }
    }
}

public typealias Diagnostics = VeleDiagnostics
