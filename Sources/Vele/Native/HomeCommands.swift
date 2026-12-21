import AppKit
import SwiftUI

@MainActor
enum HomeWindowSearchFocus {
    static func focusToolbarSearchField() {
        applyFocus()
        Task { @MainActor in
            applyFocus()
        }
    }

    static func endToolbarSearchInteraction() {
        guard let window = activeWindow(),
              let searchItem = toolbarSearchItem(in: window) else {
            return
        }
        searchItem.endSearchInteraction()
        if let responder = window.firstResponder {
            if responder === searchItem.searchField {
                window.makeFirstResponder(nil)
            } else if let textView = responder as? NSTextView,
                      textView.delegate as AnyObject? === searchItem.searchField {
                window.makeFirstResponder(nil)
            }
        }
    }

    private static func applyFocus() {
        guard let window = activeWindow(),
              let searchItem = toolbarSearchItem(in: window) else {
            return
        }
        searchItem.beginSearchInteraction()
        window.makeFirstResponder(searchItem.searchField)
    }

    private static func activeWindow() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow
    }

    private static func toolbarSearchItem(in window: NSWindow) -> NSSearchToolbarItem? {
        window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first
    }
}

@MainActor
final class HomeKeyMonitor: ObservableObject {
    var canHandleEscape: () -> Bool = { false }
    var isModalPresented: () -> Bool = { false }
    var onFocusSearch: () -> Void = {}
    var onEscape: () -> Void = {}

    private nonisolated(unsafe) var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard !isModalPresented() else { return event }
        if let window = event.window, window.sheetParent != nil {
            return event
        }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Cmd-F focuses toolbar search.
        if flags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFocusSearch()
            return nil
        }

        // Escape clears search and restores home when search is active or focused.
        if event.keyCode == 53,
           flags.isEmpty,
           canHandleEscape() {
            onEscape()
            return nil
        }

        return event
    }
}

struct HomeCommandsModifier: ViewModifier {
    let canHandleEscape: Bool
    let isModalPresented: Bool
    let onFocusSearch: () -> Void
    let onEscape: () -> Void

    @StateObject private var keyMonitor = HomeKeyMonitor()

    func body(content: Content) -> some View {
        content
            .background {
                Button("聚焦搜索") {
                    onFocusSearch()
                }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .onAppear {
                syncCallbacks()
                keyMonitor.start()
            }
            .onChange(of: canHandleEscape) { _, _ in
                syncCallbacks()
            }
            .onChange(of: isModalPresented) { _, _ in
                syncCallbacks()
            }
            .onDisappear {
                keyMonitor.stop()
            }
    }

    private func syncCallbacks() {
        keyMonitor.canHandleEscape = { canHandleEscape }
        keyMonitor.isModalPresented = { isModalPresented }
        keyMonitor.onFocusSearch = onFocusSearch
        keyMonitor.onEscape = onEscape
    }
}
