import Darwin
import Foundation
import OptimizerCore

/// Private libsystem API (used by Activity Monitor, Chromium, etc.) resolved lazily; nil if the symbol is gone.
enum Responsibility {
    private typealias Fn = @convention(c) (pid_t) -> pid_t
    private static let fn: Fn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */,
                              "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: Fn.self)
    }()
    static var isAvailable: Bool { fn != nil }
    /// The pid responsible for `pid` (itself for most processes), or 0 when unknown.
    static func responsiblePID(for pid: pid_t) -> pid_t {
        guard let fn else { return 0 }
        let r = fn(pid)
        return r > 0 ? r : 0
    }
}

final class ProcessSampler {
    /// Per-process state kept between samples. A class so the dictionary holds references (no struct copies per sample).
    private final class State {
        var startSec: UInt64 = 0
        var startUsec: UInt64 = 0
        var comm0: UInt64 = 0
        var comm1: UInt64 = 0
        var identity = ProcessIdentity(pid: 0, startTime: 0)
        var name = ""
        var ppid: Int32 = 0
        var owned = false
        var lastCPUTicks: UInt64 = 0
        var hasCPU = false
        var responsible: Int32 = -1          // -1 = not looked up yet
        var pathFetched = false
        var path: String?
        var bundleCandidates: [String] = []
        var seenGen: UInt64 = 0
        var resolvedGen: UInt64 = 0
        var resolvedApp: Int32 = 0
        var cpuPercent: Double = 0
        var resident: UInt64 = 0
        var footprint: UInt64 = 0
    }

    private var states: [Int32: State] = [:]
    private var live: [State] = []
    private var pids: [Int32] = []
    private var gen: UInt64 = 0
    private var lastNanos: UInt64 = 0
    private let uid = getuid()
    private let timebase: mach_timebase_info_data_t
    private let maxPercent: Double
    private var pathBuffer = [CChar](repeating: 0, count: 4096)
    private var apps = AppDirectory.Snapshot(byPID: [:], byBundlePath: [:], frontPID: 0)

    init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        if tb.denom == 0 { tb = mach_timebase_info_data_t(numer: 1, denom: 1) }
        timebase = tb
        maxPercent = Double(max(1, ProcessInfo.processInfo.processorCount)) * 100
    }

    func sample() -> [ProcessSample] {
        gen &+= 1
        apps = AppDirectory.shared.snapshot()

        // pid list (buffer reused; grown with headroom when the process count rises)
        var count = 0
        while true {
            let needed = Int(proc_listallpids(nil, 0))
            if needed <= 0 { return [] }
            if pids.count < needed + 32 { pids = [Int32](repeating: 0, count: needed + 128) }
            let got = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            if got <= 0 { return [] }
            count = Int(got)
            if count < pids.count { break }
            pids = [Int32](repeating: 0, count: pids.count * 2)
        }

        let now = uptimeNanos()
        let intervalNanos = lastNanos == 0 ? 0 : now &- lastNanos
        lastNanos = now

        live.removeAll(keepingCapacity: true)
        var bsd = proc_bsdinfo()
        var ru = rusage_info_v4()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)

        var kp = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, 0]

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }

            // Basic facts: libproc for our own processes; for other users' processes (EPERM) the
            // kern.proc sysctl still gives ppid / uid / start time / comm, so they are listed with zero usage.
            let inspectable = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize
            let startSec: UInt64, startUsec: UInt64, comm0: UInt64, comm1: UInt64, ppid: Int32, puid: uid_t
            if inspectable {
                startSec = bsd.pbi_start_tvsec; startUsec = bsd.pbi_start_tvusec
                (comm0, comm1) = withUnsafeBytes(of: &bsd.pbi_comm) {
                    ($0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                }
                ppid = Int32(bitPattern: bsd.pbi_ppid); puid = bsd.pbi_uid
            } else {
                mib[3] = pid
                var size = MemoryLayout<kinfo_proc>.size
                guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
                      kp.kp_proc.p_pid == pid else { continue }
                startSec = UInt64(max(0, kp.kp_proc.p_un.__p_starttime.tv_sec))
                startUsec = UInt64(max(0, kp.kp_proc.p_un.__p_starttime.tv_usec))
                (comm0, comm1) = withUnsafeBytes(of: &kp.kp_proc.p_comm) {
                    ($0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                }
                ppid = kp.kp_eproc.e_ppid; puid = kp.kp_eproc.e_ucred.cr_uid
            }

            let state: State
            var needsName = false
            if let s = states[pid], s.startSec == startSec, s.startUsec == startUsec {
                state = s
                if s.comm0 != comm0 || s.comm1 != comm1 {
                    // exec() in place: same process, new image.
                    s.comm0 = comm0; s.comm1 = comm1
                    s.responsible = -1; s.pathFetched = false; s.path = nil; s.bundleCandidates = []
                    needsName = true
                }
            } else {
                // New process, or pid reuse (different start time): start from scratch.
                state = State()
                state.startSec = startSec; state.startUsec = startUsec
                state.comm0 = comm0; state.comm1 = comm1
                state.identity = ProcessIdentity(pid: pid, startTime: TimeInterval(startSec) + TimeInterval(startUsec) / 1_000_000)
                states[pid] = state
                needsName = true
            }
            if needsName {
                if inspectable {
                    var raw = withUnsafeBytes(of: &bsd.pbi_name) { Self.string(fromCBytes: $0) }
                    var limit = Int(2 * MAXCOMLEN)
                    if raw.isEmpty { raw = withUnsafeBytes(of: &bsd.pbi_comm) { Self.string(fromCBytes: $0) }; limit = Int(MAXCOMLEN) }
                    state.name = name(pid: pid, raw: raw, limit: limit, state: state)
                } else {
                    let raw = withUnsafeBytes(of: &kp.kp_proc.p_comm) { Self.string(fromCBytes: $0) }
                    state.name = name(pid: pid, raw: raw, limit: Int(MAXCOMLEN), state: state)
                }
            }
            state.seenGen = gen
            state.ppid = ppid
            state.owned = puid == uid

            let rc: Int32 = !inspectable ? -1 : withUnsafeMutablePointer(to: &ru) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if rc == 0 {
                let ticks = ru.ri_user_time &+ ru.ri_system_time
                if state.hasCPU {
                    let deltaNanos = MetricsMath.machToNanos(MetricsMath.counterDelta(ticks, state.lastCPUTicks),
                                                             numer: timebase.numer, denom: timebase.denom)
                    state.cpuPercent = MetricsMath.cpuPercent(deltaNanos: deltaNanos, intervalNanos: intervalNanos,
                                                              maxPercent: maxPercent)
                } else {
                    state.cpuPercent = 0
                }
                state.lastCPUTicks = ticks
                state.hasCPU = true
                state.resident = ru.ri_resident_size
                state.footprint = ru.ri_phys_footprint
            } else {
                // Not inspectable (other user's process, zombie): basic info only.
                state.cpuPercent = 0; state.resident = 0; state.footprint = 0
                state.hasCPU = false
            }
            live.append(state)
        }

        if states.count != live.count {
            let g = gen
            states = states.filter { $0.value.seenGen == g }
        }

        let front = apps.frontPID
        var out: [ProcessSample] = []
        out.reserveCapacity(live.count)
        for s in live {
            let appPID = resolveApp(s)
            let info = appPID != 0 ? apps.byPID[appPID] : nil
            out.append(ProcessSample(identity: s.identity, ppid: s.ppid, name: s.name, appPID: appPID,
                                     appName: info?.name, bundleID: info?.bundleID,
                                     isOwnedByCurrentUser: s.owned,
                                     isFrontmost: front != 0 && (appPID == front || s.identity.pid == front),
                                     cpuPercent: s.cpuPercent, residentBytes: s.resident, footprintBytes: s.footprint))
        }
        return out
    }

    // MARK: Names / paths

    /// `raw` comes from a fixed-size kernel buffer of `limit` bytes; when it filled the buffer (or is empty)
    /// it is probably truncated, so use the executable's real file name instead.
    private func name(pid: Int32, raw: String, limit: Int, state: State) -> String {
        var name = raw
        if name.utf8.count >= limit - 1 || name.isEmpty {
            fetchPath(pid: pid, state: state)
            if let p = state.path, let slash = p.lastIndex(of: "/") {
                let last = String(p[p.index(after: slash)...])
                if !last.isEmpty { name = last }
            }
        }
        return name.isEmpty ? "pid \(pid)" : name
    }

    private static func string(fromCBytes raw: UnsafeRawBufferPointer) -> String {
        var end = 0
        while end < raw.count, raw[end] != 0 { end += 1 }
        return String(decoding: UnsafeRawBufferPointer(rebasing: raw[0..<end]), as: UTF8.self)
    }

    private func fetchPath(pid: Int32, state: State) {
        guard !state.pathFetched else { return }
        state.pathFetched = true
        let n = pathBuffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard n > 0 else { return }
        let path = pathBuffer.withUnsafeBytes { String(decoding: UnsafeRawBufferPointer(rebasing: $0[0..<Int(n)]), as: UTF8.self) }
        state.path = path
        state.bundleCandidates = MetricsMath.bundleCandidates(forPath: path)
    }

    // MARK: App attribution

    /// Owning GUI app pid, or 0. Order: is an app itself -> parent chain -> responsible pid -> enclosing .app bundle.
    /// Memoised per sample; the in-progress marker (resolvedApp = 0) also breaks any pid cycles.
    private func resolveApp(_ s: State) -> Int32 {
        if s.resolvedGen == gen { return s.resolvedApp }
        s.resolvedGen = gen
        s.resolvedApp = 0
        let pid = s.identity.pid
        if apps.byPID[pid] != nil {
            s.resolvedApp = pid
            return pid
        }
        var result: Int32 = 0
        if s.ppid > 1 { result = resolve(pid: s.ppid) }
        if result == 0 {
            if s.responsible == -1 { s.responsible = Responsibility.responsiblePID(for: pid) }
            if s.responsible > 1, s.responsible != pid { result = resolve(pid: s.responsible) }
        }
        if result == 0 {
            fetchPath(pid: pid, state: s)
            for candidate in s.bundleCandidates {
                if let appPID = apps.byBundlePath[candidate] { result = appPID; break }
            }
        }
        s.resolvedApp = result
        return result
    }

    private func resolve(pid: Int32) -> Int32 {
        if apps.byPID[pid] != nil { return pid }
        guard let s = states[pid], s.seenGen == gen else { return 0 }
        return resolveApp(s)
    }
}
