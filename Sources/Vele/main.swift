import Foundation
import SwiftUI
import VeleCore

private func seedSideBySideDefaults(defaults: UserDefaults = .standard) {
    let currentBundleId = Bundle.main.bundleIdentifier
    guard SideBySideDefaults.shouldSeed(defaults: defaults, bundleId: currentBundleId) else {
        return
    }

    let sourceSpecs: [(domain: String, sessionKey: String, deviceIdKey: String)] = [
        (SideBySideDefaults.mainBundleId, veleSessionKey, veleDeviceIdKey),
        (veleLegacyDefaultsDomain, veleLegacySessionKey, veleLegacyDeviceIdKey),
    ]

    var sources: [SideBySideDefaultsSource] = []
    for spec in sourceSpecs {
        if spec.domain == currentBundleId { continue }
        if spec.domain == veleLegacyDefaultsDomain && defaults.bool(forKey: veleMigrationDoneKey) {
            continue
        }
        let dict = defaults.persistentDomain(forName: spec.domain)
        let suite = dict == nil ? UserDefaults(suiteName: spec.domain) : nil
        let sessionData = (dict?[spec.sessionKey] as? Data)
            ?? suite?.data(forKey: spec.sessionKey)
        let deviceId = (dict?[spec.deviceIdKey] as? String)
            ?? suite?.string(forKey: spec.deviceIdKey)
        sources.append(
            SideBySideDefaultsSource(
                domain: spec.domain,
                sessionData: sessionData,
                deviceId: deviceId
            )
        )
    }

    SideBySideDefaults.seedIfNeeded(
        defaults: defaults,
        bundleId: currentBundleId,
        sources: sources
    )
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
