import SwiftUI
import VeleCore

struct HomeView: View {
    @EnvironmentObject var state: AppState
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.2)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if !state.searchResults.isEmpty {
                        SearchGridView(title: "搜索：\(query)", items: state.searchResults)
                    }
                    if state.rows.isEmpty {
                        VStack(spacing: 12) {
                            if state.isLoading {
                                ProgressView()
                                Text("正在并行加载首页…").foregroundStyle(.secondary)
                            } else if let err = state.errorText {
                                Text(err).foregroundStyle(.red)
                                Button("重试") { Task { await self.state.refresh() } }
                            } else {
                                Text("暂无内容").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 120)
                    }
                    ForEach(state.rows) { row in
                        HomeRowView(row: row)
                    }
                }
                .padding(.vertical, 20)
            }
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.08))
        .preferredColorScheme(.dark)
        .sheet(item: $state.detail) { item in
            DetailView(item: item)
                .environmentObject(self.state)
        }
        .task {
            if self.state.rows.isEmpty && !self.state.isLoading {
                await self.state.refresh()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Vele")
                .font(.system(size: 17, weight: .heavy, design: .rounded))
            if let s = state.session {
                Text(s.serverName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if state.firstPaintMs >= 0 {
                Text("首屏 \(state.firstPaintMs) ms")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.green)
            }
            if state.refreshMs >= 0 {
                Text("刷新 \(state.refreshMs) ms")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            TextField("搜索电影 / 剧集", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onSubmit {
                    Task { await self.state.search(self.query) }
                }
            if state.searching {
                ProgressView().controlSize(.small)
            }
            Button("刷新") {
                Task { await self.state.refresh() }
            }
            Button("退出") {
                self.state.logout()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }
}
