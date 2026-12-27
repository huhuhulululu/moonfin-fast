import AppKit
import SwiftUI
import VeleCore

struct HomeSidebar: View {
    let model: HomeSidebarModel
    let isShowingSearch: Bool
    var focus: FocusState<HomeFocus?>.Binding
    let choose: (HomeSidebarModel.Destination) -> Void
    let activate: (HomeSidebarModel.Destination) -> Void
    let press: (HomeSidebarModel.Destination) -> Void
    let escape: () -> Void
    let tabToContent: () -> Bool

    private var selection: Binding<HomeSidebarModel.Destination?> {
        Binding(
            get: { model.selection(isShowingSearch: isShowingSearch) },
            set: { destination in
                guard let destination else { return }
                if destination == .search && NSApp?.currentEvent?.type == .leftMouseDown {
                    press(destination)
                } else {
                    choose(destination)
                }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            Section {
                ForEach(model.entries) { entry in
                    // 再次点击选中行时 List 不会回写 selection，按钮仍可触发滚动或聚焦搜索。
                    Button {
                        press(entry.id)
                    } label: {
                        Label(entry.title, systemImage: icon(for: entry.id))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.title)
                    .tag(entry.id)
                }
            } header: {
                Text(model.serverName)
                    .lineLimit(1)
                    .accessibilityLabel(model.serverName)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .listStyle(.sidebar)
        .focused(focus, equals: .sidebar)
        .onKeyPress(keys: [.return, .space], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            activate(model.selection(isShowingSearch: isShowingSearch))
            return .handled
        }
        .onKeyPress(.escape, phases: .down) { press in
            guard press.modifiers.isEmpty, model.isSearchMarked || isShowingSearch else {
                return .ignored
            }
            escape()
            return .handled
        }
        .onKeyPress(.tab, phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return tabToContent() ? .handled : .ignored
        }
        .navigationSplitViewColumnWidth(min: 150, ideal: 190, max: 260)
    }

    private func icon(for destination: HomeSidebarModel.Destination) -> String {
        switch destination {
        case .home: "house"
        case .library: "rectangle.stack"
        case .search: "magnifyingglass"
        }
    }
}
