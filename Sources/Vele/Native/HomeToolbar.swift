import SwiftUI

struct HomeToolbar: ToolbarContent {
    let firstPaintMs: Int
    let refreshMs: Int
    let isHomeLoading: Bool
    let isSearching: Bool
    let isShowingSearch: Bool
    let onClearSearch: () -> Void
    let onRefresh: () -> Void
    let onLogout: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .status) {
            statusItem
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if isShowingSearch {
                Button {
                    onClearSearch()
                } label: {
                    Label("清除搜索", systemImage: "xmark.circle")
                }
                .help("清除搜索并返回首页 (Esc)")
                .accessibilityLabel("清除搜索")
                .accessibilityHint("清除当前搜索结果并返回首页")
            }

            Button {
                onRefresh()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isHomeLoading)
            .help("刷新首页 (⌘R)")
            .accessibilityLabel("刷新")
            .accessibilityHint("重新加载首页媒体内容")

            Button {
                onLogout()
            } label: {
                Label("退出", systemImage: "rectangle.portrait.and.arrow.right")
            }
            .help("退出登录")
            .accessibilityLabel("退出")
            .accessibilityHint("退出当前账号并返回登录界面")
        }
    }

    @ViewBuilder
    private var statusItem: some View {
        if isHomeLoading || isSearching {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(isSearching ? "正在搜索…" : "正在刷新…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isSearching ? "正在搜索" : "正在加载首页")
        } else if let metricsText = timingSummary {
            Text(metricsText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel(metricsText)
        }
    }

    private var timingSummary: String? {
        var parts: [String] = []
        if firstPaintMs >= 0 {
            parts.append("首屏 \(firstPaintMs) ms")
        }
        if refreshMs >= 0 {
            parts.append("刷新 \(refreshMs) ms")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
