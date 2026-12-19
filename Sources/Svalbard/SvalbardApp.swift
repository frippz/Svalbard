import SwiftUI

@main
struct SvalbardApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    /// Debug builds can fill in the menu bar extra, to look at and test it.
    private let status: MenuBarStatus = {
        #if DEBUG
        if CommandLine.arguments.contains("--sample-menu-bar-status") { return .sample }
        #endif
        return MenuBarStatus()
    }()

    var body: some Scene {
        // One window: a backup app has one state to show, so a second window
        // would only repeat the first.
        Window("Svalbard", id: Self.mainWindowID) {
            MainWindow()
        }
        .defaultSize(width: 1000, height: 620)
        .commands {
            // Instead of Quit, so Cmd-Q never stops backups. Only the menu bar
            // menu and requests from outside the app, such as logout, quit.
            CommandGroup(replacing: .appTermination) {
                Button("Close Windows") { NSApp.closeAppWindows() }
                    .keyboardShortcut("q")
            }
        }

        Settings {
            SettingsWindow()
        }

        // Always inserted: without its menu bar extra, the app would keep
        // running with no window and no sign of it.
        MenuBarExtra(isInserted: .constant(true)) {
            MenuBarMenu(status: status)
        } label: {
            MenuBarGlyph(status: status)
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification, object: nil)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // The closing window still counts as open until it has closed.
        Task { @MainActor in NSApp.leaveDockIfNoWindowIsOpen() }
    }

    /// Called when the running app is opened again, such as from Finder.
    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows: Bool
    ) -> Bool {
        sender.setActivationPolicy(.regular)
        return true
    }

    /// Closing the main window leaves the app running in the menu bar.
    /// Without this it quit, menu bar extra included (seen on macOS 27.3;
    /// unverified as a guarantee).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

extension NSApplication {
    /// The main and Settings windows, also when minimised. The menu bar extra
    /// has a window of its own, without a title bar.
    private var appWindows: [NSWindow] {
        windows.filter {
            $0.styleMask.contains(.titled) && !$0.isSheet && ($0.isVisible || $0.isMiniaturized)
        }
    }

    fileprivate func closeAppWindows() {
        appWindows.forEach { $0.close() }
    }

    /// Without a window, Svalbard shows only in the menu bar. Whatever opens
    /// a window then has to make the app regular again.
    fileprivate func leaveDockIfNoWindowIsOpen() {
        if appWindows.isEmpty { setActivationPolicy(.accessory) }
    }
}
