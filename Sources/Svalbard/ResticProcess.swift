import Darwin

/// A process, told apart from a later one that gets the same ID by when it
/// started.
struct ResticProcess: Codable, Equatable, Sendable {
    var id: pid_t
    /// Microseconds since 1970, as the kernel recorded it.
    var startTime: Int64

    /// The process with this ID and the path of its program, or `nil` when
    /// there is none or it has ended.
    static func running(_ id: pid_t) -> (process: ResticProcess, executable: String)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, id]
        // A process that no longer exists gives no data rather than an error:
        // https://developer.apple.com/library/archive/qa/qa2001/qa1123.html
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_stat != SZOMB else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(id, &path, UInt32(path.count)) > 0 else { return nil }
        let process = ResticProcess(id: id, startTime: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
        return (process, String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
}
