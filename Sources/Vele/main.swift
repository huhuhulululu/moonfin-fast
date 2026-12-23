import Foundation
import SwiftUI
import VeleCore

private func seedSideBySideDefaults(defaults: UserDefaults = .standard) {
    let currentBundleId = Bundle.main.bundleIdentifier
    var hasSession = !(defaults.data(forKey: veleSessionKey)?.isEmpty ?? true)
    var hasDeviceId = !(defaults.string(forKey: veleDeviceIdKey) ?? "").isEmpty
    guard !hasSession || !hasDeviceId else { return }

    let sources: [(domain: String, sessionKey: String, deviceIdKey: String)] = [
        ("org.vele.app", veleSessionKey, veleDeviceIdKey),
        (veleLegacyDefaultsDomain, veleLegacySessionKey, veleLegacyDeviceIdKey),
    ]

    for source in sources {
        if source.domain == currentBundleId { continue }
        if source.domain == veleLegacyDefaultsDomain && defaults.bool(forKey: veleMigrationDoneKey) {
            continue
        }
        let dict = defaults.persistentDomain(forName: source.domain)
        let suite = dict == nil ? UserDefaults(suiteName: source.domain) : nil
        if !hasSession {
            let sessionData = (dict?[source.sessionKey] as? Data)
                ?? suite?.data(forKey: source.sessionKey)
            if let sessionData, !sessionData.isEmpty {
                defaults.set(sessionData, forKey: veleSessionKey)
                hasSession = true
            }
        }
        if !hasDeviceId {
            let deviceId = (dict?[source.deviceIdKey] as? String)
                ?? suite?.string(forKey: source.deviceIdKey)
            if let deviceId, !deviceId.isEmpty {
                defaults.set(deviceId, forKey: veleDeviceIdKey)
                hasDeviceId = true
            }
        }
        if hasSession && hasDeviceId { break }
    }
}

private let launchTimestamp = Date()
private let selfTestConfig = SelfTestConfig.parseOrExit(arguments: CommandLine.arguments)
seedSideBySideDefaults()
if let config = selfTestConfig {
    SelfTestRunner.armWatchdog(config: config)
}

struct VeleApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .task {
                    if let config = selfTestConfig {
                        await SelfTestRunner.run(
                            config: config,
                            state: state,
                            launchedAt: launchTimestamp
                        )
                    }
                }
        }
        .defaultSize(width: 1320, height: 840)
    }
}

VeleApp.main()
