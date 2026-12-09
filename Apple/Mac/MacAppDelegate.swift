import AppKit
import SwiftUI

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    static let appName = "capy-companion"
    static let showMenuBarIconKey = "showMenuBarIcon"

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowBecameMain(_:)),
                           name: NSWindow.didBecomeMainNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateDockVisibility()
        MacDictionarySync.shared.start()
        ScreenWordSuggestions.shared.start()
        RimeAutoSwitch.shared.start()
        CapyModelsService.shared.start()
        _ = AppUpdater.shared
    }

    func applicationWillTerminate(_ notification: Notification) {
        ScreenWordSuggestions.shared.disarm()
        RimeAutoSwitch.shared.disarm()
        CapyModelsService.shared.disarm()
    }

    private func isAppWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && window.styleMask.contains(.titled) && !(window is NSPanel)
    }

    @objc private func windowBecameMain(_ note: Notification) {
        guard let window = note.object as? NSWindow, isAppWindow(window) else { return }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }

    @objc private func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, isAppWindow(window) else { return }
        updateDockVisibility(excluding: window)
    }

    func updateDockVisibility(excluding closing: NSWindow? = nil) {
        let hasWindow = NSApp.windows.contains {
            $0 !== closing && isAppWindow($0) && ($0.isVisible || $0.isMiniaturized || $0.isMainWindow)
        }
        let menuOnly = UserDefaults.standard.bool(forKey: Self.showMenuBarIconKey) && !hasWindow
        let policy: NSApplication.ActivationPolicy = menuOnly ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }
}

struct CheckForUpdatesButton: View {
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        if updater.isEnabled {
            Button(L10n.checkForUpdates) { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}

struct CapyCompanionMenu: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage(InterfaceLanguage.preferenceKey) private var language = InterfaceLanguage.system

    var body: some View {
        Button(L10n.openCapyCompanion) {
            openWindow(id: "main")
            NSApp.activate()
        }
        CheckForUpdatesButton()
        Divider()
        Button(L10n.quitCapyCompanion) { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
