// Disposable test app for #44: launchd starts it, and it logs what it and a
// restic it starts may read. Not app code; run.py builds and drives it.
//
// Usage: Probe agent WORK | register | unregister
import AppKit
import ServiceManagement

#if SECOND_BUILD
let build = "second build"
#else
let build = "first build"
#endif

let role = CommandLine.arguments.dropFirst().first ?? "opened by hand"
// An instance not started by launchd has no WORK, so it logs nowhere.
let work = CommandLine.arguments.dropFirst(2).first ?? ""
let name = Bundle.main.bundleIdentifier!
let agent = SMAppService.agent(plistName: "\(name).plist")
let patience = 90.0  // seconds before an unanswered read counts as stuck

func log(_ text: String) {
    let time = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
    let line = Data("\(time) [\(getpid()), \(build)] \(text)\n".utf8)
    let fd = open(work.isEmpty ? "/dev/null" : "\(work)/log", O_WRONLY | O_APPEND | O_CREAT, 0o600)
    _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    close(fd)
}

/// Private calls, used only to observe: which process macOS holds responsible
/// for this one's file access, and what macOS says about the grant without
/// trying a read.
func privateSymbol<T>(_ symbol: String, in library: String? = nil, as _: T.Type) -> T? {
    let handle = library.map { dlopen($0, RTLD_LAZY) } ?? UnsafeMutableRawPointer(bitPattern: -2)
    return dlsym(handle, symbol).map { unsafeBitCast($0, to: T.self) }
}

func responsible(for pid: pid_t) -> String {
    typealias Call = @convention(c) (pid_t) -> pid_t
    guard let call = privateSymbol("responsibility_get_pid_responsible_for_pid", as: Call.self) else { return "unknown" }
    let owner = call(pid)
    return owner == getpid() ? "this app" : "process \(owner)"
}

func preflight() -> String {
    typealias Call = @convention(c) (CFString, CFDictionary?) -> Int32
    let library = "/System/Library/PrivateFrameworks/TCC.framework/TCC"
    guard let call = privateSymbol("TCCAccessPreflight", in: library, as: Call.self) else { return "unavailable" }
    let answer = call("kTCCServiceSystemPolicyAllFiles" as CFString, nil)
    return [0: "granted", 1: "denied", 2: "unknown"][answer] ?? "\(answer)"
}

/// The files to read, one path a line. Their content is never logged.
func targets() -> [String] {
    ((try? String(contentsOfFile: "\(work)/targets", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

func tryApp() {
    log("app: responsible: \(responsible(for: getpid())); preflight: \(preflight())")
    for path in targets() {
        let shown = (path as NSString).lastPathComponent
        let start = Date()
        let done = DispatchSemaphore(value: 0)
        // A thread of its own: a read that waits for an answer cannot be cancelled.
        Thread.detachNewThread {
            let allowed = access(path, R_OK) == 0 ? "yes" : String(cString: strerror(errno))
            let fd = open(path, O_RDONLY)
            var result = fd >= 0 ? "opened" : "refused: \(String(cString: strerror(errno)))"
            if fd >= 0 {
                var byte: UInt8 = 0
                result = read(fd, &byte, 1) == 1 ? "read" : "opened, not read: \(String(cString: strerror(errno)))"
                close(fd)
            }
            log("app: \(shown): \(result); access(): \(allowed); after \(String(format: "%.1f", -start.timeIntervalSinceNow)) s")
            done.signal()
        }
        if done.wait(timeout: .now() + patience) == .timedOut { log("app: \(shown): no answer after \(Int(patience)) s, still waiting") }
    }
    log("app: done; preflight: \(preflight())")
}

func tryRestic() {
    let restic = Process()
    restic.executableURL = Bundle.main.bundleURL.appending(path: "Contents/MacOS/restic")
    // A dry run reads each file in full but stores nothing, so no private file
    // is copied, not even into the throwaway repository.
    restic.arguments = ["backup", "--dry-run", "--json", "--verbose=2"] + targets()
    restic.environment = ["HOME": work, "PATH": "/usr/bin:/bin", "RESTIC_REPOSITORY": "\(work)/repo",
                          "RESTIC_PASSWORD": "disposable", "RESTIC_CACHE_DIR": "\(work)/cache"]
    let output = "\(work)/restic-\(Int(Date().timeIntervalSince1970)).out"
    FileManager.default.createFile(atPath: output, contents: nil)
    let handle = FileHandle(forWritingAtPath: output)!
    restic.standardOutput = handle
    restic.standardError = handle
    let start = Date()
    let done = DispatchSemaphore(value: 0)
    restic.terminationHandler = { _ in done.signal() }
    do { try restic.run() } catch { log("restic: did not start: \(error)"); return log("restic: done") }
    log("restic: started as \(restic.processIdentifier); responsible: \(responsible(for: restic.processIdentifier))")
    if done.wait(timeout: .now() + patience) == .timedOut {
        log("restic: no answer after \(Int(patience)) s, sending SIGINT as a cancel would")
        restic.interrupt()
        if done.wait(timeout: .now() + 10) == .timedOut {
            log("restic: still running 10 s after SIGINT, sending SIGKILL")
            kill(restic.processIdentifier, SIGKILL)
            if done.wait(timeout: .now() + 10) == .timedOut { log("restic: still there 10 s after SIGKILL"); return log("restic: done") }
        }
    }
    log("restic: \(restic.terminationReason == .exit ? "exit" : "signal") \(restic.terminationStatus) after \(String(format: "%.1f", -start.timeIntervalSinceNow)) s")
    for line in ((try? String(contentsOfFile: output, encoding: .utf8)) ?? "").split(separator: "\n")
    where !line.contains("\"message_type\":\"status\"") { log("restic:   \(line)") }
    log("restic: done")
}

func quitReason() -> String {
    guard let event = NSAppleEventManager.shared().currentAppleEvent else { return "no Apple event" }
    guard let reason = event.attributeDescriptor(forKeyword: kAEQuitReason) ?? event.paramDescriptor(forKeyword: kAEQuitReason)
    else { return "an Apple event without a reason" }
    let code = reason.typeCodeValue != 0 ? reason.typeCodeValue : reason.enumCodeValue
    return "reason '\(String(decoding: withUnsafeBytes(of: code.bigEndian, Array.init), as: UTF8.self))'"
}

nonisolated(unsafe) var signals: [DispatchSourceSignal] = []

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        log("started as \(role); parent: \(getppid() == 1 ? "launchd" : "process \(getppid())"); preflight: \(preflight())")
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil) { _ in
            log("macOS announced a logout, restart or shutdown")
        }
        for number in [SIGTERM, SIGHUP, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { log("got signal \(number)"); signal(number, SIG_DFL); kill(getpid(), number) }
            source.resume()
            signals.append(source)
        }
        guard !work.isEmpty else { return }
        Thread.detachNewThread {  // run.py asks for each step with a file
            while true {
                if unlink("\(work)/try-app") == 0 { tryApp() }
                if unlink("\(work)/try-restic") == 0 { tryRestic() }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        log("asked to quit: \(quitReason())")
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) { log("quitting") }
}

switch role {
case "register", "unregister":
    if role == "unregister", [.notRegistered, .notFound].contains(agent.status) {
        print("nothing to unregister, status \(agent.status.rawValue)")
        exit(0)
    }
    do {
        if role == "register" { try agent.register() } else { try await agent.unregister() }
        print("\(role) ok, status \(agent.status.rawValue)")
    } catch {
        print("\(role) failed: \(error.localizedDescription), status \(agent.status.rawValue)")
        exit(1)
    }
default:
    let delegate = Delegate()
    NSApplication.shared.delegate = delegate
    NSApp.setActivationPolicy(.accessory)
    NSApp.run()
}
