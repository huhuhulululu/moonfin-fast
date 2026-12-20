import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Group {
            if state.session == nil {
                LoginView()
            } else {
                HomeView()
            }
        }
        .frame(minWidth: 1040, minHeight: 680)
        .preferredColorScheme(.dark)
    }
}
