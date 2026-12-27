import Darwin
import Foundation
import IOKit

/// Minimal read-only state reader strictly for the sandboxed `AwakeControl.appex`
/// Control Center widget extension. Reads `~/.cache/awake/caffeinate.pid` (via the
/// read-only home-relative sandbox exception) and kernel `IOPMrootDomain.SleepDisabled`.
enum AwakeState {
    private static var home: URL {
        if let dir = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir))
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private static var pidFile: URL {
        home.appendingPathComponent(".cache/awake/caffeinate.pid")
    }

    /// True only while the recorded caffeinate process is alive AND kernel
    /// `SleepDisabled` is set.
    static var isOn: Bool {
        guard isSleepDisabled, let pid = readPID(pidFile) else { return false }
        return isCaffeinate(pid)
    }

    private static var isSleepDisabled: Bool {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPMrootDomain")
        )
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        let prop = IORegistryEntryCreateCFProperty(
            service,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
        return (prop as? Bool) == true
    }

    private static func readPID(_ file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1
        else { return nil }
        return pid
    }

    private static func isCaffeinate(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else {
            return kill(pid, 0) == 0 || errno == EPERM
        }
        guard size > 0, info.kp_proc.p_stat != SZOMB else { return false }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return name == "caffeinate"
    }
}
