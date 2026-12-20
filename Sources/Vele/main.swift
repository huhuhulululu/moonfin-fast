import SwiftUI

struct VeleApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
        }
        .defaultSize(width: 1320, height: 840)
    }
}

VeleApp.main()
