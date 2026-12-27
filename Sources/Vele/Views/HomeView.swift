import AppKit
import SwiftUI
import VeleCore

struct HomeView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var searchCoordinator: HomeSearchCoordinator
    @State private var homePosition = ScrollPosition(idType: String.self)
    @FocusState private var focus: HomeFocus?

    init() {
        _searchCoordinator = StateObject(wrappedValue: HomeSearchCoordinator())
    }

    init(coordinator: @autoclosure @MainActor @escaping () -> HomeSearchCoordinator) {
        _searchCoordinator = StateObject(wrappedValue: coordinator())
    }

    var body: some View {
        HomeNavigation(
            state: state,
            coordinator: searchCoordinator,
            homePosition: $homePosition,
            focus: $focus
        ) {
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
            fullPageContent(presentation)
        } else {
            let sections = searchCoordinator.sidebar.homeSections(
                rows: state.rows,
                isLoading: state.isLoading
            )
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if !presentation.banners.isEmpty {
                        errorBanners(presentation.banners)
                    }
                    ForEach(sections) { section in
                        switch section {
                        case .row(let row):
                            HomeRowView(
                                row: row,
                                focus: $focus,
                                focusedTarget: focusedContentTarget,
                                pendingFocus: searchCoordinator.pendingContentFocus,
                                onOpen: { state.open($0) },
                                onTab: { target, press in
                                    handleContentTab(from: target, press: press)
                                }
                            )
                            .id(row.id)
                        case .placeholder(let placeholder):
                            libraryPlaceholderSection(placeholder)
                                .id(placeholder.id)
                        }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.vertical, 20, for: .scrollContent)
            .scrollPosition($homePosition, anchor: .top)
        }
    }

    @ViewBuilder
    private func fullPageContent(_ presentation: HomeErrorPresentation) -> some View {
        let label = fullPageAccessibilityLabel(presentation)
        let isFocused = focusedContentTarget == .fullPage
        VStack(spacing: 0) {
            if !presentation.banners.isEmpty {
                errorBanners(presentation.banners)
                    .padding(.top, 20)
            }
            fullPageBody(presentation, label: label)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            Color(nsColor: .keyboardFocusIndicatorColor),
                            lineWidth: isFocused ? 3 : 0
                        )
                        .padding(12)
                )
                .focusable()
                .focusEffectDisabled()
                .focused($focus, equals: .content(.fullPage))
                .onAppear {
                    if searchCoordinator.pendingContentFocus == .fullPage {
                        focus = .content(.fullPage)
                    }
                }
                .onKeyPress(keys: [.return, .space], phases: .down) { press in
                    handleFullPageActivate(presentation, press: press)
                }
                .onKeyPress(.tab, phases: .down) { press in
                    handleContentTab(from: .fullPage, press: press)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func fullPageBody(
        _ presentation: HomeErrorPresentation,
        label: String
    ) -> some View {
        if state.isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在并行加载首页…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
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

    private func handleFullPageActivate(
        _ presentation: HomeErrorPresentation,
        press: KeyPress
    ) -> KeyPress.Result {
        guard press.modifiers.isEmpty else { return .ignored }
        if state.isLoading {
            return .handled
        }
        if let failure = presentation.fullPageHomeFailure {
            performErrorAction(failure.action)
            return .handled
        }
        searchCoordinator.refreshHome()
        return .handled
    }

    private var focusedContentTarget: HomeSidebarModel.FocusTarget? {
        if case .content(let target) = focus { return target }
        return searchCoordinator.contentFocusTarget
    }

    private func fullPageAccessibilityLabel(_ presentation: HomeErrorPresentation) -> String {
        searchCoordinator.sidebar.fullPageAccessibilityLabel(
            isLoading: state.isLoading,
            failureMessage: presentation.fullPageHomeFailure?.message
        )
    }

    private func libraryPlaceholderSection(
        _ placeholder: HomeSidebarModel.LibraryPlaceholder
    ) -> some View {
        let target = HomeSidebarModel.FocusTarget.section(placeholder.id)
        let isFocused = focusedContentTarget == target
        return VStack(alignment: .leading, spacing: 8) {
            Text(placeholder.title)
                .font(.system(size: 20, weight: .bold))
            Text(placeholder.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    Color(nsColor: .keyboardFocusIndicatorColor),
                    lineWidth: isFocused ? 3 : 0
                )
                .padding(.horizontal, 18)
        )
        .contentShape(Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .content(target))
        .onAppear {
            if searchCoordinator.pendingContentFocus == target {
                focus = .content(target)
            }
        }
        .onKeyPress(.tab, phases: .down) { press in
            handleContentTab(from: target, press: press)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(placeholder.accessibilityLabel)
    }

    private func handleContentTab(
        from target: HomeSidebarModel.FocusTarget,
        press: KeyPress
    ) -> KeyPress.Result {
        guard press.modifiers.subtracting(.shift).isEmpty else { return .ignored }
        let forward = !press.modifiers.contains(.shift)
        if let next = searchCoordinator.moveContentFocus(
            from: target,
            forward: forward,
            rows: state.rows,
            isLoading: state.isLoading,
            bannerIDs: errorPresentation.banners.map(\.id)
        ) {
            if next.bannerID != nil {
                homePosition.scrollTo(edge: .top)
            } else if let nextRowID = next.rowID, nextRowID != target.rowID {
                homePosition.scrollTo(id: nextRowID)
            }
            focus = .content(next)
            return .handled
        }
        if !forward {
            focus = .sidebar
            return .handled
        }
        return .ignored
    }

    private func errorBanners(_ items: [HomeErrorItem]) -> some View {
        VStack(spacing: 10) {
            ForEach(items) { item in
                errorBanner(for: item)
            }
        }
    }

    private func errorBanner(for item: HomeErrorItem) -> some View {
        let target = HomeSidebarModel.FocusTarget.banner(item.id)
        let isFocused = focusedContentTarget == target
        return HStack(spacing: 12) {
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
            Text(item.actionTitle)
                .font(.body)
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .controlColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .padding(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(
                            Color(nsColor: .keyboardFocusIndicatorColor),
                            lineWidth: isFocused ? 3 : 0
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .onTapGesture {
                    performErrorAction(item.action)
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focus, equals: .content(target))
                .onAppear {
                    if searchCoordinator.pendingContentFocus == target {
                        focus = .content(target)
                    }
                }
                .onKeyPress(keys: [.return, .space], phases: .down) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    performErrorAction(item.action)
                    return .handled
                }
                .onKeyPress(.tab, phases: .down) { press in
                    handleContentTab(from: target, press: press)
                }
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(item.actionTitle)
                .accessibilityAction {
                    performErrorAction(item.action)
                }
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
