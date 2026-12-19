// Throwaway prototype for #5: one program that plays each role a background
// backup could run in, and logs what that role can do. Not app code.
//
// Usage: Probe ROLE LOGFILE
import AppKit
import Security
import ServiceManagement
import UserNotifications

let role = CommandLine.arguments.dropFirst().first ?? "app"
let logPath = CommandLine.arguments.dropFirst(2).first ?? "/dev/stdout"
let name = Bundle.main.bundleIdentifier!  // run it from the app that run.py builds
nonisolated(unsafe) let keychainItem: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: name, kSecAttrAccount: "test"]
let agents = ["app", "tool"].map { SMAppService.agent(plistName: "\(name).\($0).plist") }

func log(_ text: String) {
    let line = Data("[\(role) \(getpid())] \(text)\n".utf8)
    let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    close(fd)
}

func errnoText() -> String { String(cString: strerror(errno)) }

/// The process whose privacy grants macOS applies to this one. Private call,
/// used only to observe.
func responsibleProcess() -> String {
    typealias Call = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
    else { return "unknown" }
    let pid = unsafeBitCast(symbol, to: Call.self)(getpid())
    var path = [CChar](repeating: 0, count: 4096)
    proc_pidpath(pid, &path, 4096)
    let program = URL(fileURLWithPath: String(cString: path)).lastPathComponent
    return pid == getpid() ? "itself" : "\(program)\(pid == getppid() ? ", its parent" : "")"
}

/// Opens the privacy database and reads nothing. That this needs Full Disk
/// Access is unverified: it was only ever refused here.
func fullDiskAccess() -> String {
    let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
    defer { if fd >= 0 { close(fd) } }
    return fd >= 0 ? "yes" : "no (\(errnoText()))"
}

func keychain() -> String {
    SecKeychainSetUserInteractionAllowed(false)  // an error instead of a prompt
    var result: CFTypeRef?
    let status = SecItemCopyMatching(keychainItem.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
    guard status == errSecSuccess else { return "\(status) \(SecCopyErrorMessageString(status, nil) as String? ?? "")" }
    return (result as? Data) == Data("disposable".utf8) ? "read" : "wrong value"
}

/// Asks for quiet delivery, which shows no prompt, and posts.
func notify() async -> String {
    let center = UNUserNotificationCenter.current()
    do {
        let granted = try await center.requestAuthorization(options: [.alert, .provisional])
        let content = UNMutableNotificationContent()
        content.title = "Svalbard test from \(role)"
        try await center.add(UNNotificationRequest(identifier: role, content: content, trigger: nil))
        try await Task.sleep(for: .seconds(1))
        let delivered = await center.deliveredNotifications().contains { $0.request.identifier == role }
        center.removeDeliveredNotifications(withIdentifiers: [role])
        return "allowed \(granted), delivered \(delivered)"
    } catch { return "failed: \(error.localizedDescription)" }
}

func report() async {
    log("bundle \(name) version \(Bundle.main.infoDictionary!["CFBundleVersion"]!); parent \(getppid() == 1 ? "launchd" : "another process"); responsible \(responsibleProcess())")
    log("Full Disk Access: \(fullDiskAccess()); Keychain: \(keychain())")
    log("notification: \(await notify())")
}

/// Registers the app's agent again, as it must after an update.
func reregister() async {
    let agent = SMAppService.agent(plistName: "\(name).app.plist")
    log("unregistering the app's agent")
    do { try await agent.unregister() } catch { log("unregister failed: \(error.localizedDescription)") }
    log("still alive after unregistering")
    do { try agent.register() } catch { log("register failed: \(error.localizedDescription)") }
    log("registered again: \(describe(agent.status))")
}

/// "child" stands in for restic and logs the signal that ends it; "reregister"
/// registers the app's agent again from a second process.
func startChild(_ role: String = "child") {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0] : Bundle.main.executablePath!)
    child.arguments = [role, logPath]
    do { try child.run() } catch { log("child did not start: \(error)") }
}

nonisolated(unsafe) var signals: [DispatchSourceSignal] = []
func onSignals(_ action: @escaping @Sendable (Int32) -> Void) {
    for number in [SIGINT, SIGTERM, SIGHUP] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { action(number) }
        source.resume()
        signals.append(source)
    }
}

func asked(_ step: String) -> Bool { unlink("\(logPath).\(step)") == 0 }

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        let twins = NSRunningApplication.runningApplications(withBundleIdentifier: name)
            .filter { $0.processIdentifier != getpid() }
        Task {
            // Only launchd passes arguments. Its instance replaces one the user
            // opened, so the one that runs is the one launchd watches.
            if CommandLine.arguments.count > 1, !twins.isEmpty {
                let asked = twins.map { $0.terminate() }
                log("another instance is running, asked it to quit: \(asked)")
                func gone() -> Bool { twins.allSatisfy { kill($0.processIdentifier, 0) != 0 } }
                for _ in 0..<50 where !gone() { try? await Task.sleep(for: .milliseconds(100)) }
                log("the other instance is gone: \(gone())")
            }
            startChild()
            await report()
            log("ready")
            while true {  // run.py asks for each step with a file
                if asked("quit") { log("quitting as a user would"); NSApp.terminate(nil) }
                if asked("reregister-itself") { await reregister() }
                if asked("reregister-child") { startChild("reregister") }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        log("opened again: macOS passed the open to this instance")
        return false
    }
}

func describe(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: "not registered"
    case .enabled: "enabled"
    case .requiresApproval: "requires approval"
    case .notFound: "not found"
    @unknown default: "unknown"
    }
}

switch role {
case "register", "unregister":
    var failed = false
    for agent in agents {
        if role == "unregister", [.notRegistered, .notFound].contains(agent.status) {
            print("  nothing to unregister: \(describe(agent.status))")
            continue
        }
        do {
            if role == "register" { try agent.register() } else { try await agent.unregister() }
            print("  \(role) ok, now \(describe(agent.status))")
        } catch { failed = true; print("  \(role) failed: \(error.localizedDescription), now \(describe(agent.status))") }
    }
    exit(failed ? 1 : 0)
case "reregister":
    await reregister()
    log("notification: \(await notify())")
case "keychain-add":
    print("  add: \(SecItemAdd(keychainItem.merging([kSecValueData: Data("disposable".utf8)]) { $1 } as CFDictionary, nil)); read back: \(keychain())")
case "keychain-delete":
    let status = SecItemDelete(keychainItem as CFDictionary)
    print("  delete: \(status)")
    exit(status == errSecSuccess || status == errSecItemNotFound ? 0 : 1)
case "child":
    log("child started; \(getpgrp() == getpid() ? "own" : "shared") process group; responsible \(responsibleProcess()); Full Disk Access: \(fullDiskAccess())")
    onSignals { log("child got signal \($0)"); exit(130) }
    for _ in 0..<600 { try? await Task.sleep(for: .milliseconds(500)); if getppid() == 1 { log("child outlived its parent"); break } }
    for _ in 0..<60 { try? await Task.sleep(for: .milliseconds(500)) }
case "tool":
    log("started by its schedule")
    await report()
    startChild()
    onSignals { log("got signal \($0)"); exit(0) }
    try? await Task.sleep(for: .seconds(2))
    log("exiting with its child still running")
default:
    let delegate = Delegate()
    NSApplication.shared.delegate = delegate
    NSApp.setActivationPolicy(.accessory)
    NSApp.run()
}
