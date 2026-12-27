import Foundation

public let veleSideBySideSeededKey = "vele.sideBySideSeeded"
public let veleMainBundleId = "org.vele.app"

public struct SideBySideDefaultsSource: Equatable, Sendable {
    public let domain: String?
    public let sessionData: Data?
    public let deviceId: String?

    public init(
        domain: String? = nil,
        sessionData: Data? = nil,
        deviceId: String? = nil
    ) {
        self.domain = domain
        self.sessionData = sessionData
        self.deviceId = deviceId
    }
}

public enum SideBySideDefaults {
    public static let seededKey = veleSideBySideSeededKey
    public static let mainBundleId = veleMainBundleId

    public static func shouldSeed(
        defaults: UserDefaults,
        bundleId: String?
    ) -> Bool {
        if bundleId == mainBundleId {
            return false
        }
        return !defaults.bool(forKey: seededKey)
    }

    public static func seedIfNeeded(
        defaults: UserDefaults,
        bundleId: String?,
        sources: [SideBySideDefaultsSource]
    ) {
        guard shouldSeed(defaults: defaults, bundleId: bundleId) else {
            return
        }
        defer {
            defaults.set(true, forKey: seededKey)
        }

        var hasSession = !(defaults.data(forKey: veleSessionKey)?.isEmpty ?? true)
        var hasDeviceId = !(defaults.string(forKey: veleDeviceIdKey) ?? "").isEmpty
        guard !hasSession || !hasDeviceId else {
            return
        }

        for source in sources {
            if let domain = source.domain, let bundleId, domain == bundleId {
                continue
            }
            if !hasSession, let sessionData = source.sessionData, !sessionData.isEmpty {
                defaults.set(sessionData, forKey: veleSessionKey)
                hasSession = true
            }
            if !hasDeviceId, let deviceId = source.deviceId, !deviceId.isEmpty {
                defaults.set(deviceId, forKey: veleDeviceIdKey)
                hasDeviceId = true
            }
            if hasSession && hasDeviceId {
                break
            }
        }
    }
}
