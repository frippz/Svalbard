import SwiftUI

@main
struct SvalbardApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        // One window: a backup app has one state to show, so a second window
        // would only repeat the first.
        Window("Svalbard", id: Self.mainWindowID) {
            MainWindow().onAppear(perform: NSApp.enterDock)
        }
        .defaultSize(width: 1000, height: 620)
        // MenuBarGlyph opens it instead, unless launchd started the app.
        // Never restored: launchd's instance otherwise reopened the window
        // that the instance it replaced, or a crash, had left open. Disabling
        // it only in launchd's instance was not enough (seen on macOS 27.3;
        // unverified as a guarantee).
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            // Instead of Quit, so Cmd-Q never stops backups. Only the menu bar
            // menu and requests from outside the app, such as logout, quit.
            CommandGroup(replacing: .appTermination) {
                Button("Close Windows") { NSApp.closeAppWindows() }
                    .keyboardShortcut("q")
            }
        }

        Settings {
            SettingsWindow().onAppear(perform: NSApp.enterDock)
        }

        // Always inserted: without its menu bar extra, the app would keep
        // running with no window and no sign of it.
        MenuBarExtra(isInserted: .constant(true)) {
            MenuBarMenu(status: delegate.status)
        } label: {
            MenuBarGlyph(status: delegate.status)
        }
    }
}

@MainActor @Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var status = MenuBarStatus()

    /// Debug builds can fill in the menu bar extra, to look at and test it.
    @ObservationIgnored private let showsSample: Bool = {
        #if DEBUG
        CommandLine.arguments.contains("--sample-menu-bar-status")
        #else
        false
        #endif
    }()

    /// Nothing creates an operation yet: backup sets come with #51 and #54.
    @ObservationIgnored private lazy var operations = OperationRunner(
        store: .app,
        repositories: { _ in throw NoBackupSets() },
        onProblems: { [weak self] problems in Task { @MainActor in self?.status.problems = problems } })
    private struct NoBackupSets: Error {}

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before the app shows in the Dock; a window brings it there.
        if Launch.isByLaunchd { NSApp.setActivationPolicy(.accessory) }
    }

    /// Set by MenuBarGlyph, since only a view can open a window.
    @MainActor static var openMainWindow: () -> Void = {}

    /// The user opens Svalbard while it runs without a window, as after a
    /// login. Left to SwiftUI, no window came, since the main window's launch
    /// is suppressed
    /// (https://developer.apple.com/documentation/swiftui/scene/defaultlaunchbehavior(_:)).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard sender.appWindows.isEmpty else { return true }
        sender.comeToFront()
        Self.openMainWindow()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// Called by MenuBarGlyph once `Launch.start()` has let this instance
    /// stay, so two instances never run operations at once. Not in an
    /// instance that is ending, which could otherwise stop the restic of the
    /// instance that replaces it.
    func startOperations() {
        guard !showsSample, !terminating else { return }
        Task { await operations.start() }
    }

    /// The one instance, which SwiftUI makes before any view; views cannot
    /// reach it otherwise.
    @ObservationIgnored private(set) static weak var shared: AppDelegate?
    @ObservationIgnored private var terminating = false

    override init() {
        super.init()
        #if DEBUG
        if showsSample { status = .sample }
        #endif
        Self.shared = self
    }

    /// A retry that fell due during sleep starts now.
    @objc private func didWake(_ notification: Notification) {
        Task { await operations.startDue() }
    }

    /// Stops restic before the app ends, leaving each operation to go on at
    /// the next launch: docs/backup-runner.md#sleep-wake-and-quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminating = true
        Task {
            await operations.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // Later, since this is posted before the window closes
        // (https://developer.apple.com/documentation/appkit/nswindow/willclosenotification).
        Task { @MainActor in NSApp.leaveDockIfNoWindowIsOpen() }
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
    /// has a window of its own, without a title bar (seen on macOS 27.3;
    /// unverified as a guarantee).
    fileprivate var appWindows: [NSWindow] {
        windows.filter {
            $0.styleMask.contains(.titled) && !$0.isSheet && ($0.isVisible || $0.isMiniaturized)
        }
    }

    fileprivate func closeAppWindows() {
        appWindows.forEach { $0.close() }
    }

    /// For opening a window from the menu bar extra, when the app is usually in
    /// the background and may have no Dock icon.
    func comeToFront() {
        enterDock()
        activate()
    }

    /// Every window calls this when it opens, whatever opened it.
    fileprivate func enterDock() {
        setActivationPolicy(.regular)
    }

    /// Without a window, Svalbard shows only in the menu bar: an accessory app
    /// has no Dock icon
    /// (https://developer.apple.com/documentation/appkit/nsapplication/activationpolicy-swift.enum/accessory).
    fileprivate func leaveDockIfNoWindowIsOpen() {
        if appWindows.isEmpty { setActivationPolicy(.accessory) }
    }
}
