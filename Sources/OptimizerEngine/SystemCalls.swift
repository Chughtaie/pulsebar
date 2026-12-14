import AppKit
import Darwin
import Foundation
import OptimizerCore

/// What the kernel says about a pid right now.
struct ProcessFacts: Equatable {
    var startTime: TimeInterval      // seconds since 1970 (pbi_start_tvsec + usec / 1e6)
    var uid: uid_t
    var isZombie: Bool
    var isStopped: Bool
}

/// Everything `SystemActionExecutor` does to the outside world, so validation is testable with a fake.
/// errno-returning calls return 0 on success.
protocol SystemCalls: AnyObject {
    var currentPID: Int32 { get }
    var currentUID: uid_t { get }
    /// nil when the process does not exist (or cannot be inspected).
    func processFacts(pid: Int32) -> ProcessFacts?
    func setDarwinBackground(pid: Int32, enabled: Bool) -> Int32
    func sendSignal(pid: Int32, signal: Int32) -> Int32
    /// nil if `pid` is not a running application.
    func appInfo(pid: Int32) -> AppInfo?
    /// Asks a GUI app to quit gracefully (never force). False if it could not be asked.
    func requestAppQuit(pid: Int32) -> Bool
    /// Reopens an app bundle without activating it. Returns an error description on failure.
    func openApp(at url: URL) async -> String?
    func runPurge() -> (success: Bool, message: String)
}

struct AppInfo: Equatable {
    var name: String
    var bundleURL: URL?
}

final class DarwinSystemCalls: SystemCalls, @unchecked Sendable {
    static let shared = DarwinSystemCalls()

    var currentPID: Int32 { getpid() }
    var currentUID: uid_t { getuid() }

    func processFacts(pid: Int32) -> ProcessFacts? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessFacts(
            startTime: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000,
            uid: info.pbi_uid,
            isZombie: info.pbi_status == UInt32(SZOMB),
            isStopped: info.pbi_status == UInt32(SSTOP))
    }

    /// Verified on macOS 27 (Darwin 27.2, arm64): setpriority(PRIO_DARWIN_PROCESS, otherPid, PRIO_DARWIN_BG)
    /// succeeds for same-uid processes and drops the scheduler priority (ps `pri` 31 -> 4);
    /// value 0 restores it. Same effect as `/usr/sbin/taskpolicy -b -p` / `-B -p`.
    func setDarwinBackground(pid: Int32, enabled: Bool) -> Int32 {
        errno = 0
        let rc = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), enabled ? PRIO_DARWIN_BG : 0)
        return rc == 0 ? 0 : (errno == 0 ? EINVAL : errno)
    }

    func sendSignal(pid: Int32, signal: Int32) -> Int32 {
        guard pid > 1 else { return EPERM }   // never a process group, never launchd
        errno = 0
        return kill(pid, signal) == 0 ? 0 : (errno == 0 ? EINVAL : errno)
    }

    func appInfo(pid: Int32) -> AppInfo? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return AppInfo(name: app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)", bundleURL: app.bundleURL)
    }

    func requestAppQuit(pid: Int32) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.terminate() ?? false   // graceful only, never forceTerminate
    }

    func openApp(at url: URL) async -> String? {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                c.resume(returning: error?.localizedDescription)
            }
        }
    }

    func runPurge() -> (success: Bool, message: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"/usr/sbin/purge\" with administrator privileges"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "Could not start osascript: \(error.localizedDescription)") }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0 { return (true, "Purged the file cache") }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.contains("-128") || text.localizedCaseInsensitiveContains("cancel") { return (false, "Cancelled") }
        return (false, text.isEmpty ? "purge failed (exit \(p.terminationStatus))" : text)
    }
}
