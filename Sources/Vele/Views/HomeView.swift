import AppKit
import SwiftUI
import VeleCore

struct HomeView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var searchCoordinator = HomeSearchCoordinator()
    @State private var homePosition = ScrollPosition(idType: String.self)

    var body: some View {
        HomeNavigation(state: state, coordinator: searchCoordinator, homePosition: $homePosition) {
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

    private var errorPresentation: HomeErrorPresentation {
        HomeErrorPresentation(
            homeState: VeleHomeState(
                rows: state.rows,
                isLoading: state.isLoading,
                homeError: state.homeError,
                otherError: state.otherError
            ),
            searchState: searchCoordinator.searchState
        )
    }

    private func performErrorAction(_ action: HomeErrorAction) {
        action.perform(
            retry: { hasHomeError in
                searchCoordinator.retry(hasHomeError: hasHomeError)
            },
            dismissOtherError: {
                state.setOtherError(nil)
            }
        )
    }

    @ViewBuilder
    private var content: some View {
        let searchState = searchCoordinator.searchState
        let presentation = errorPresentation
        if searchState.isShowingSearch {
            searchContent(searchState, presentation: presentation)
        } else {
            homeContent(presentation)
        }
    }

    @ViewBuilder
    private func searchContent(
        _ searchState: HomeSearchState,
        presentation: HomeErrorPresentation
    ) -> some View {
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
        } else if let failure = presentation.searchFailure {
            ContentUnavailableView {
                Label("搜索失败", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure.message)
            } actions: {
                Button(failure.actionTitle) {
                    performErrorAction(failure.action)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(failure.actionTitle)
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
    private func homeContent(_ presentation: HomeErrorPresentation) -> some View {
        if state.rows.isEmpty {
            VStack(spacing: 0) {
                if !presentation.banners.isEmpty {
                    errorBanners(presentation.banners)
                        .padding(.top, 20)
                }
                if state.isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在并行加载首页…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("正在并行加载首页")
                } else if let failure = presentation.fullPageHomeFailure {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure.message)
                    } actions: {
                        Button(failure.actionTitle) {
                            performErrorAction(failure.action)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel(failure.actionTitle)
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
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if !presentation.banners.isEmpty {
                        errorBanners(presentation.banners)
                    }
                    ForEach(state.rows) { row in
                        HomeRowView(row: row)
                            .id(row.id)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.vertical, 20, for: .scrollContent)
            .scrollPosition($homePosition, anchor: .top)
        }
    }

    private func errorBanners(_ items: [HomeErrorItem]) -> some View {
        VStack(spacing: 10) {
            ForEach(items) { item in
                errorBanner(for: item)
            }
        }
    }

    private func errorBanner(for item: HomeErrorItem) -> some View {
        HStack(spacing: 12) {
            Image(
                systemName: item.kind == .other
                    ? "exclamationmark.circle.fill"
                    : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(item.kind == .other ? .orange : .red)
            .accessibilityHidden(true)
            Text(item.message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(item.actionTitle) {
                performErrorAction(item.action)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(item.actionTitle)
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
