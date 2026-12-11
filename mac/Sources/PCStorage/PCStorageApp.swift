import AppKit
import SwiftUI

@main
struct PCStorageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            Image(systemName: model.statusSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Writing to a pipe of a tool that already exited must not kill the app.
        signal(SIGPIPE, SIG_IGN)
        Task { @MainActor in
            let model = AppModel.shared
            model.start()
            if !model.config.isConfigured {
                Windows.showSettings(model: model)
            }
        }
    }
}

/// Opens the app's regular windows (the app itself lives in the menu bar).
@MainActor
enum Windows {
    private static var open: [String: NSWindow] = [:]

    static func showSettings(model: AppModel) {
        show(id: "settings", title: "PC Storage Settings", size: NSSize(width: 620, height: 760)) {
            SettingsView(model: model)
        }
    }

    static func showOffload(model: AppModel) {
        show(id: "offload", title: "Offload Folders to the PC", size: NSSize(width: 600, height: 620)) {
            OffloadView(model: model)
        }
    }

    static func showSidebarHelp() {
        show(id: "sidebar", title: "Show PC Drives in Finder", size: NSSize(width: 520, height: 520)) {
            SidebarHelpView()
        }
    }

    private static func show<Content: View>(id: String, title: String, size: NSSize, @ViewBuilder content: () -> Content) {
        if let window = open[id] {
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: content()))
        // While a window is open, show the app in the Dock and the app switcher so the
        // window is easy to find; go back to menu-bar-only once the last one closes.
        NSApp.setActivationPolicy(.regular)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            Task { @MainActor in
                if !open.values.contains(where: { $0 !== window && $0.isVisible }) {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.center()
        open[id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
