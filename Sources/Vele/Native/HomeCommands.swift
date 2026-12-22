import AppKit
import SwiftUI
import VeleCore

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
        NSApp?.keyWindow ?? NSApp?.mainWindow
    }

    private static func toolbarSearchItem(in window: NSWindow) -> NSSearchToolbarItem? {
        window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first
    }
}

@MainActor
final class HomeKeyMonitor: ObservableObject {
    var canHandleEscape: () -> Bool {
        get { eventHandler.canHandleEscape }
        set { eventHandler.canHandleEscape = newValue }
    }
    var isModalPresented: () -> Bool {
        get { eventHandler.isModalPresented }
        set { eventHandler.isModalPresented = newValue }
    }
    var onFocusSearch: () -> Void {
        get { eventHandler.onFocusSearch }
        set { eventHandler.onFocusSearch = newValue }
    }
    var onEscape: () -> Void {
        get { eventHandler.onEscape }
        set { eventHandler.onEscape = newValue }
    }

    private let eventHandler = HomeKeyEventHandler()
    private nonisolated(unsafe) var monitor: Any?

    func setHostWindow(_ window: NSWindow?) {
        eventHandler.setHostWindow(window)
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.eventHandler.handle(event)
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
}

private struct HomeHostWindowObserver: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> HomeHostWindowTrackingView {
        let view = HomeHostWindowTrackingView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: HomeHostWindowTrackingView, context: Context) {
        nsView.onWindowChange = onWindowChange
        nsView.reportCurrentWindow()
    }

    static func dismantleNSView(_ nsView: HomeHostWindowTrackingView, coordinator: ()) {
        nsView.onWindowChange?(nil)
        nsView.onWindowChange = nil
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
                HomeHostWindowObserver { window in
                    keyMonitor.setHostWindow(window)
                }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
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
