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
    public static let maxEndpointRecords = 500

    private let lock = NSLock()
    private var endpoints: [EndpointRecord] = []
    private var endpointHead = 0
    private var images = ImageCounters()

    public init() {}

    public static func intersectsScreen(_ frame: CGRect, screens: [CGRect]) -> Bool {
        screens.contains { NSIntersectsRect(frame, $0) }
    }

    public static func endpointName(forPath path: String) -> String {
        let withoutFragment = path
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? path
        let withoutQuery = withoutFragment
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? withoutFragment
        let segments = withoutQuery.split(separator: "/").map { $0.lowercased() }

        switch segments.count {
        case 2:
            if segments[0] == "shows" && segments[1] == "nextup" { return "nextup" }
            if segments[0] == "items" && segments[1] == "latest" { return "latest" }
            if segments[0] == "users" && segments[1] == "authenticatebyname" { return "login" }
            if segments[0] == "sessions" && segments[1] == "playing" { return "playing_start" }
            return "other"
        case 3:
            if segments[0] == "system" && segments[1] == "info" && segments[2] == "public" { return "public_info" }
            if segments[0] == "users" && segments[2] == "views" { return "views" }
            if segments[0] == "users" && segments[2] == "items" { return "items" }
            if segments[0] == "shows" && segments[2] == "seasons" { return "seasons" }
            if segments[0] == "shows" && segments[2] == "episodes" { return "episodes" }
            if segments[0] == "items" && segments[2] == "playbackinfo" { return "playback_info" }
            if segments[0] == "sessions" && segments[1] == "playing" && segments[2] == "progress" { return "playing_progress" }
            if segments[0] == "sessions" && segments[1] == "playing" && segments[2] == "stopped" { return "playing_stopped" }
            return "other"
        case 4:
            if segments[0] == "users" && segments[2] == "items" {
                if segments[3] == "resume" { return "resume" }
                if segments[3] == "latest" { return "latest" }
                return "item"
            }
            return "other"
        default:
            return "other"
        }
    }

    public func recordEndpoint(name: String, ms: Int, status: Int) {
        let record = EndpointRecord(name: name, ms: max(0, ms), status: status)
        lock.withLock {
            if endpoints.count < Self.maxEndpointRecords {
                endpoints.append(record)
            } else {
                endpoints[endpointHead] = record
                endpointHead = (endpointHead + 1) % Self.maxEndpointRecords
            }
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
            let ordered: [EndpointRecord]
            if endpointHead == 0 {
                ordered = endpoints
            } else {
                ordered = Array(endpoints[endpointHead...]) + Array(endpoints[..<endpointHead])
            }
            return Snapshot(endpoints: ordered, images: images)
        }
    }

    public func reset() {
        lock.withLock {
            endpoints.removeAll()
            endpointHead = 0
            images = ImageCounters()
        }
    }
}

public typealias Diagnostics = VeleDiagnostics
