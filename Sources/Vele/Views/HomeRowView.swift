import AppKit
import SwiftUI
import VeleCore

struct HomeRowView: View {
    let row: VeleHomeRow
    var focus: FocusState<HomeFocus?>.Binding?
    var focusedTarget: HomeSidebarModel.FocusTarget?
    var pendingFocus: HomeSidebarModel.FocusTarget?
    var onOpen: ((VeleItem) -> Void)?
    var onTab: ((HomeSidebarModel.FocusTarget, KeyPress) -> KeyPress.Result)?

    var body: some View {
        let emptyTarget = HomeSidebarModel.FocusTarget.section(row.id)
        let isEmptyRowFocused = row.items.isEmpty && focusedTarget == emptyTarget
        VStack(alignment: .leading, spacing: 10) {
            Text(row.title)
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 24)
            if !row.items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(row.items) { item in
                                cardView(for: item)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 4)
                    }
                    .onChange(of: focusedTarget) { _, newTarget in
                        if case .card(rowID: row.id, itemID: let itemID) = newTarget {
                            proxy.scrollTo(itemID)
                        }
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    Color(nsColor: .keyboardFocusIndicatorColor),
                    lineWidth: isEmptyRowFocused ? 3 : 0
                )
                .padding(.horizontal, 18)
        )
        .modifier(EmptyRowFocusModifier(
            isEnabled: row.items.isEmpty && focus != nil,
            target: emptyTarget,
            focus: focus,
            pendingFocus: pendingFocus,
            onTab: onTab
        ))
    }

    @ViewBuilder
    private func cardView(for item: VeleItem) -> some View {
        let target = HomeSidebarModel.FocusTarget.card(rowID: row.id, itemID: item.id)
        let isFocused = focusedTarget == target
        let card = MediaCard(item: item)
            .padding(3)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        Color(nsColor: .keyboardFocusIndicatorColor),
                        lineWidth: isFocused ? 3 : 0
                    )
            )
            .id(item.id)

        if let focus {
            card
                .focusable()
                .focusEffectDisabled()
                .focused(focus, equals: .content(target))
                .onAppear {
                    if pendingFocus == target {
                        focus.wrappedValue = .content(target)
                    }
                }
                .onKeyPress(keys: [.return, .space], phases: .down) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    onOpen?(item)
                    return .handled
                }
                .onKeyPress(.tab, phases: .down) { press in
                    onTab?(target, press) ?? .ignored
                }
        } else {
            card
        }
    }
}

private struct EmptyRowFocusModifier: ViewModifier {
    let isEnabled: Bool
    let target: HomeSidebarModel.FocusTarget
    let focus: FocusState<HomeFocus?>.Binding?
    let pendingFocus: HomeSidebarModel.FocusTarget?
    let onTab: ((HomeSidebarModel.FocusTarget, KeyPress) -> KeyPress.Result)?

    func body(content: Content) -> some View {
        if isEnabled, let focus {
            content
                .focusable()
                .focusEffectDisabled()
                .focused(focus, equals: .content(target))
                .onAppear {
                    if pendingFocus == target {
                        focus.wrappedValue = .content(target)
                    }
                }
                .onKeyPress(.tab, phases: .down) { press in
                    onTab?(target, press) ?? .ignored
                }
        } else {
            content
        }
    }
}
