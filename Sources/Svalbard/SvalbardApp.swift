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
    /// Closing the main window leaves the app running in the menu bar.
    /// Without this it quit, menu bar extra included (seen on macOS 27.3;
    /// unverified as a guarantee).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
