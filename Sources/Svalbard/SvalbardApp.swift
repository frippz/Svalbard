import SwiftUI
import Synchronization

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

    @ObservationIgnored private(set) lazy var operations = OperationRunner(
        store: .app,
        repositories: { try await BackupSets.app.repository(at: $0) },
        onProblems: { [weak self] problems in Task { @MainActor in self?.operationProblems = problems } },
        // At once, not on the main actor: the scheduler must record the end
        // before the operation stops being pending.
        onEnded: { [endedBackups] in endedBackups.scheduler?.ended($0) },
        onChange: { [weak self] in Task { @MainActor in self?.refreshMenu() } })

    /// Made with the runner, which reports to it each backup that ends.
    @ObservationIgnored private(set) lazy var scheduler = BackupScheduler(
        operations: operations,
        sets: .app, plans: .app, destinations: .app, lastBackups: .app,
        onProblems: { [weak self] problems in Task { @MainActor in self?.scheduleProblems = problems } })

    @ObservationIgnored private var operationProblems: [MenuBarStatus.Problem] = [] { didSet { showProblems() } }
    @ObservationIgnored private var scheduleProblems: [MenuBarStatus.Problem] = [] {
        didSet {
            showProblems()
            // A due backup that could not be added changes no operation, and
            // the menu would keep a next backup that has passed.
            refreshMenu()
        }
    }

    private func showProblems() {
        status.problems = operationProblems + scheduleProblems
    }

    @ObservationIgnored private var menuRefresh: Task<Void, Never>?

    /// Reads the backup sets for the menu bar extra: when an operation starts
    /// or ends, when a backup could not be added, when the window changed something, and every second while a
    /// backup runs. Not otherwise, since the app is always running.
    func refreshMenu() {
        // Set only where operations run.
        guard let scheduler = endedBackups.scheduler else { return }
        menuRefresh?.cancel()
        menuRefresh = Task {
            while true {
                let menu = await scheduler.menu()
                guard !Task.isCancelled else { return }
                var new = status
                new.backups = menu.backups
                new.hasUnreadableBackupSets = menu.hasUnreadable
                if new != status { status = new }
                guard status.isBackingUp else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Where the runner reports a backup's end: the scheduler, which is made
    /// after the runner since it needs it.
    @ObservationIgnored private let endedBackups = EndedBackups()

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
        // The unit tests' host is this app, on the developer's own data: it
        // must never run their backups.
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        guard !showsSample, !terminating, !isTestHost else { return }
        let scheduler = scheduler
        endedBackups.scheduler = scheduler
        Task {
            await operations.start()
            await scheduler.start()
        }
    }

    /// The one instance, which SwiftUI makes before any view; views cannot
    /// reach it otherwise.
    private(set) static weak var shared: AppDelegate?
    @ObservationIgnored private var terminating = false

    override init() {
        super.init()
        #if DEBUG
        if showsSample { status = .sample }
        #endif
        Self.shared = self
    }

    /// A retry or a backup that fell due during sleep starts now.
    @objc private func didWake(_ notification: Notification) {
        let scheduler = scheduler
        Task {
            await operations.startDue()
            await scheduler.evaluate()
        }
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

/// Set once, before the operations start, and read from the runner.
private final class EndedBackups: Sendable {
    private let value = Mutex<BackupScheduler?>(nil)
    var scheduler: BackupScheduler? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}
