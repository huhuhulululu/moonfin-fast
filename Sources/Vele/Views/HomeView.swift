import AppKit
import SwiftUI
import VeleCore

struct HomeView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var searchCoordinator = HomeSearchCoordinator()

    var body: some View {
        HomeNavigation(state: state, coordinator: searchCoordinator) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .sheet(item: $state.detail) { item in
            DetailView(item: item)
                .environmentObject(self.state)
        }
        .task {
            searchCoordinator.bind(appState: state)
            if self.state.rows.isEmpty && !self.state.isLoading {
                await self.state.refresh()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        let searchState = searchCoordinator.searchState
        if searchState.isShowingSearch {
            searchContent(searchState)
        } else {
            homeContent
        }
    }

    @ViewBuilder
    private func searchContent(_ searchState: HomeSearchState) -> some View {
        if searchCoordinator.isSearching {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在搜索“\(searchState.activeQuery)”…")
                    .foregroundStyle(.secondary)
                Button("清除搜索") {
                    searchCoordinator.clearSearch()
                }
                .accessibilityLabel("清除搜索")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
        } else if let errorMessage = searchState.searchError {
            ContentUnavailableView {
                Label("搜索失败", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("重试") {
                    searchCoordinator.retry(hasHomeError: false)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("重试")
                Button("清除搜索") {
                    searchCoordinator.clearSearch()
                }
                .accessibilityLabel("清除搜索")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if searchCoordinator.searchResults.isEmpty && searchState.hasCompletedSearch {
            ContentUnavailableView {
                Label("未找到相关内容", systemImage: "magnifyingglass")
            } description: {
                Text("没有与“\(searchState.activeQuery)”匹配的电影或剧集。")
            } actions: {
                Button("清除搜索") {
                    searchCoordinator.clearSearch()
                }
                .accessibilityLabel("清除搜索")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    SearchGridView(
                        title: "搜索：\(searchState.activeQuery)",
                        items: searchCoordinator.searchResults
                    )
                }
                .padding(.vertical, 20)
            }
        }
    }

    @ViewBuilder
    private var homeContent: some View {
        if state.rows.isEmpty {
            if state.isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在并行加载首页…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在并行加载首页")
            } else if let err = state.errorText {
                ContentUnavailableView {
                    Label("加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(err)
                } actions: {
                    Button("重试") {
                        searchCoordinator.retry(hasHomeError: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("重试")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("暂无内容", systemImage: "film.stack")
                } description: {
                    Text("当前媒体库暂无可展示的影片。")
                } actions: {
                    Button("刷新") {
                        searchCoordinator.refreshHome()
                    }
                    .accessibilityLabel("刷新")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if let err = state.errorText {
                        homeErrorBanner(message: err)
                    }
                    ForEach(state.rows) { row in
                        HomeRowView(row: row)
                    }
                }
                .padding(.vertical, 20)
            }
        }
    }

    private func homeErrorBanner(message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("重试") {
                searchCoordinator.retry(hasHomeError: true)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("重试")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .padding(.horizontal, 24)
    }
}
