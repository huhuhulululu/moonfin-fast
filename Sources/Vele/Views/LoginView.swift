import SwiftUI

struct LoginView: View {
    @EnvironmentObject var state: AppState
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Vele")
                .font(.system(size: 38, weight: .heavy, design: .rounded))
            Text("原生 macOS 客户端 · SwiftUI + URLSession(HTTP/2) + AVPlayer")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                TextField("服务器地址", text: $server)
                    .textFieldStyle(.roundedBorder)
                TextField("用户名", text: $username)
                    .textFieldStyle(.roundedBorder)
                SecureField("密码", text: $password)
                    .textFieldStyle(.roundedBorder)
            }
            .frame(width: 380)
            Button {
                Task { await self.connect() }
            } label: {
                Text(busy ? "连接中…" : "连接")
                    .frame(width: 380)
            }
            .controlSize(.large)
            .disabled(busy || server.isEmpty || username.isEmpty)
            if let error = self.error {
                Text(error)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .font(.system(size: 12))
                    .frame(width: 380)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func connect() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await state.login(server: server, username: username, password: password)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
