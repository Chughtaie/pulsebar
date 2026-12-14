import XCTest
import OptimizerCore
@testable import SystemMetrics

enum NSWorkspaceProbe {
    static var hasApps: Bool { !AppDirectory.shared.snapshot().byPID.isEmpty }
}

final class SystemSamplerTests: XCTestCase {
    private var children: [Process] = []

    override func tearDown() {
        // Only ever kills processes this test spawned.
        for c in children where c.isRunning {
            kill(c.processIdentifier, SIGKILL)
            c.waitUntilExit()
        }
        children.removeAll()
        super.tearDown()
    }

    private func spawn(_ path: String, _ args: [String] = []) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        children.append(p)
        return p
    }

    private func sysctlInt(_ name: String) -> Int {
        var v: Int32 = 0; var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : -1
    }

    private func ownFootprint() -> UInt64 {
        var ru = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &ru) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return ru.ri_phys_footprint
    }

    // MARK: Memory

    func testMemoryInvariants() {
        let m = SystemSampler().sample().memory
        var memsize: UInt64 = 0; var size = MemoryLayout<UInt64>.size
        XCTAssertEqual(sysctlbyname("hw.memsize", &memsize, &size, nil, 0), 0)
        XCTAssertEqual(m.total, memsize)
        XCTAssertEqual(m.used, m.appMemory + m.wired + m.compressed)
        XCTAssertGreaterThan(m.wired, 0)
        XCTAssertGreaterThan(m.appMemory, 0)
        let sum = m.used + m.cachedFiles + m.free
        // exact unless the kernel's counts momentarily exceed physical memory (then free clamps at 0)
        let diff = sum > m.total ? sum - m.total : m.total - sum
        XCTAssertLessThan(Double(diff), Double(m.total) * 0.05, "used+cached+free=\(sum) total=\(m.total)")
        XCTAssertLessThanOrEqual(m.swapUsed, m.swapTotal)
        XCTAssertGreaterThanOrEqual(m.usedFraction, 0); XCTAssertLessThanOrEqual(m.usedFraction, 1.05)
    }

    func testSwapMatchesSysctl() {
        let m = SystemSampler().sample().memory
        var sw = xsw_usage(); var size = MemoryLayout<xsw_usage>.size
        XCTAssertEqual(sysctlbyname("vm.swapusage", &sw, &size, nil, 0), 0)
        XCTAssertEqual(m.swapTotal, sw.xsu_total)   // total only changes when a swapfile is added/removed
        let tolerance: Double = 256 * 1024 * 1024
        XCTAssertEqual(Double(m.swapUsed), Double(sw.xsu_used), accuracy: tolerance)
    }

    func testPressureMatchesSysctl() {
        let level = Int32(sysctlInt("kern.memorystatus_vm_pressure_level"))
        let m = SystemSampler().sample().memory
        // may legitimately change between the two reads; only check it is a valid mapping when stable
        let again = Int32(sysctlInt("kern.memorystatus_vm_pressure_level"))
        if level == again { XCTAssertEqual(m.pressure, MetricsMath.pressure(fromKernelLevel: level)) }
    }

    func testFirstSampleRatesAreZero() {
        let s = SystemSampler().sample()
        XCTAssertEqual(s.memory.swapInRate, 0); XCTAssertEqual(s.memory.swapOutRate, 0)
        XCTAssertEqual(s.disk.readBytesPerSec, 0); XCTAssertEqual(s.disk.writeBytesPerSec, 0)
        XCTAssertEqual(s.cpu.totalUsage, 0)
        XCTAssertTrue(s.cpu.perCore.allSatisfy { $0.usage == 0 })
        XCTAssertTrue(s.processes.allSatisfy { $0.cpuPercent == 0 })
    }

    // MARK: CPU

    func testCPUInvariants() {
        let sampler = SystemSampler()
        _ = sampler.sample()
        usleep(300_000)
        let c = sampler.sample().cpu
        let ncpu = sysctlInt("hw.ncpu")
        XCTAssertEqual(c.perCore.count, ncpu)
        XCTAssertEqual(c.perCore.map(\.id), Array(0..<ncpu))
        for core in c.perCore { XCTAssertGreaterThanOrEqual(core.usage, 0); XCTAssertLessThanOrEqual(core.usage, 1) }
        XCTAssertGreaterThanOrEqual(c.totalUsage, 0); XCTAssertLessThanOrEqual(c.totalUsage, 1)
        XCTAssertGreaterThan(c.totalUsage, 0, "a machine running a test suite is not 0% busy")
        XCTAssertEqual(c.userUsage + c.systemUsage, c.totalUsage, accuracy: 1e-6)
        XCTAssertEqual(c.loadAverage.count, 3)
        XCTAssertTrue(c.loadAverage.allSatisfy { $0 >= 0 })
        let mean = c.perCore.map(\.usage).reduce(0, +) / Double(ncpu)
        XCTAssertEqual(mean, c.totalUsage, accuracy: 0.05)
    }

    func testCoreKindsMatchSysctl() {
        let c = SystemSampler().sample().cpu
        let levels = sysctlInt("hw.nperflevels")
        if levels >= 2 {
            let p = sysctlInt("hw.perflevel0.logicalcpu"), e = sysctlInt("hw.perflevel1.logicalcpu")
            XCTAssertEqual(c.perCore.filter { $0.kind == .performance }.count, p)
            XCTAssertEqual(c.perCore.filter { $0.kind == .efficiency }.count, e)
            XCTAssertEqual(c.perCore.filter { $0.kind == .unknown }.count, 0)
            // IORegistry map and the sysctl-count fallback must agree on index order (E first on Apple Silicon).
            XCTAssertEqual(c.perCore.map(\.kind),
                           MetricsMath.coreKindsFallback(coreCount: c.perCore.count, performance: p, efficiency: e))
        } else {
            XCTAssertTrue(c.perCore.allSatisfy { $0.kind == .unknown })
        }
    }

    // MARK: Disk

    func testDiskInvariants() {
        let sampler = SystemSampler()
        _ = sampler.sample()
        usleep(200_000)
        let d = sampler.sample().disk
        XCTAssertGreaterThan(d.available, 0)
        XCTAssertGreaterThan(d.total, d.available)
        XCTAssertGreaterThanOrEqual(d.readBytesPerSec, 0)
        XCTAssertGreaterThanOrEqual(d.writeBytesPerSec, 0)
        XCTAssertLessThan(d.readBytesPerSec, 20e9); XCTAssertLessThan(d.writeBytesPerSec, 20e9)
        var fs = statfs()
        XCTAssertEqual(statfs("/", &fs), 0)
        XCTAssertEqual(d.total, UInt64(fs.f_blocks) * UInt64(fs.f_bsize))
    }

    func testDiskWriteRateSeesOurWrites() throws {
        let sampler = SystemSampler()
        _ = sampler.sample()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsebar-io-\(getpid()).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        arc4random_buf(&chunk, chunk.count)
        for _ in 0..<64 { _ = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
        let d = sampler.sample().disk
        print("METRIC disk write rate after 64 MB fsync: \(Fmt.bytes(UInt64(d.writeBytesPerSec)))/s read: \(Fmt.bytes(UInt64(d.readBytesPerSec)))/s")
        XCTAssertGreaterThan(d.writeBytesPerSec, 0)
    }

    // MARK: Processes

    func testOwnProcessPresent() throws {
        let snap = SystemSampler().sample()
        XCTAssertGreaterThan(snap.processes.count, 20)
        let me = try XCTUnwrap(snap.processes.first { $0.pid == getpid() })
        XCTAssertTrue(me.isOwnedByCurrentUser)
        XCTAssertEqual(me.ppid, getppid())
        XCTAssertGreaterThan(me.footprintBytes, 2 * 1024 * 1024)
        XCTAssertLessThan(me.footprintBytes, 2 * 1024 * 1024 * 1024)
        XCTAssertGreaterThan(me.residentBytes, 1024 * 1024)
        XCTAssertFalse(me.name.isEmpty)
        XCTAssertEqual(me.name, "xctest")
        XCTAssertLessThan(abs(me.identity.startTime - Date().timeIntervalSince1970), 3600)
        // unique identities, sane values everywhere
        XCTAssertEqual(Set(snap.processes.map(\.identity)).count, snap.processes.count)
        for p in snap.processes {
            XCTAssertGreaterThan(p.pid, 0)
            XCTAssertFalse(p.name.isEmpty, "pid \(p.pid) has no name")
            XCTAssertGreaterThan(p.identity.startTime, 0)
            if p.appPID == 0 { XCTAssertNil(p.appName); XCTAssertNil(p.bundleID) }
        }
        XCTAssertNotNil(snap.processes.first { $0.pid == 1 && $0.name == "launchd" && !$0.isOwnedByCurrentUser })
    }

    func testSpawnedChildParentAndStableIdentity() throws {
        let sampler = SystemSampler()
        let child = try spawn("/bin/sleep", ["30"])
        usleep(100_000)
        let a = sampler.sample()
        usleep(200_000)
        let b = sampler.sample()
        let ca = try XCTUnwrap(a.processes.first { $0.pid == child.processIdentifier })
        let cb = try XCTUnwrap(b.processes.first { $0.pid == child.processIdentifier })
        XCTAssertEqual(ca.ppid, getpid())
        XCTAssertEqual(ca.name, "sleep")
        XCTAssertTrue(ca.isOwnedByCurrentUser)
        XCTAssertEqual(ca.identity, cb.identity)
        XCTAssertEqual(ca.identity.startTime, cb.identity.startTime)
        XCTAssertLessThan(abs(ca.identity.startTime - Date().timeIntervalSince1970), 30)
        // a child inherits the test process's attribution
        let me = try XCTUnwrap(a.processes.first { $0.pid == getpid() })
        XCTAssertEqual(ca.appPID, me.appPID)
        // every process identity is stable across samples
        let first = Dictionary(uniqueKeysWithValues: a.processes.map { ($0.pid, $0.identity) })
        var compared = 0
        for p in b.processes {
            guard let old = first[p.pid] else { continue }
            if old == p.identity { compared += 1 }
        }
        XCTAssertGreaterThan(Double(compared), Double(a.processes.count) * 0.9)

        // after the child dies it disappears
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let c = sampler.sample()
        XCTAssertNil(c.processes.first { $0.identity == ca.identity })
    }

    func testBusyChildShowsAboutOneCore() throws {
        let sampler = SystemSampler()
        let child = try spawn("/usr/bin/yes")
        usleep(300_000)
        _ = sampler.sample()
        // The machine may be busy (parallel builds); take the best of a few 1 s windows.
        var best = 0.0
        var readings: [Double] = []
        for _ in 0..<4 {
            usleep(1_000_000)
            let s = sampler.sample()
            let p = try XCTUnwrap(s.processes.first { $0.pid == child.processIdentifier })
            readings.append(p.cpuPercent)
            best = max(best, p.cpuPercent)
            if p.cpuPercent >= 60 { break }
        }
        print("METRIC busy child cpuPercent readings: \(readings.map { String(format: "%.1f", $0) })")
        XCTAssertGreaterThanOrEqual(best, 60)
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 110)
    }

    func testAppAttributionIsConsistent() {
        let snap = SystemSampler().sample()
        let byPID = Dictionary(uniqueKeysWithValues: snap.processes.map { ($0.pid, $0) })
        var attributed = 0
        for p in snap.processes where p.appPID != 0 {
            attributed += 1
            // the owning app is itself a live process that names itself as its app
            if let app = byPID[p.appPID] {
                XCTAssertEqual(app.appPID, app.pid)
                XCTAssertEqual(app.appName, p.appName)
                XCTAssertEqual(app.bundleID, p.bundleID)
                XCTAssertEqual(app.isFrontmost, p.isFrontmost)
            }
        }
        XCTAssertLessThanOrEqual(Set(snap.processes.filter(\.isFrontmost).map(\.appPID)).count, 1)
        let launchdHelpers = snap.processes.filter { $0.appPID != 0 && $0.appPID != $0.pid && $0.ppid == 1 }
        print("METRIC launchd-parented helpers attributed (responsible pid / bundle path): \(launchdHelpers.count): "
              + launchdHelpers.prefix(12).map { "\($0.name)->\($0.appName ?? "?")" }.joined(separator: ", "))
        print("METRIC attribution: \(attributed)/\(snap.processes.count) processes attributed to "
              + "\(Set(snap.processes.map(\.appPID)).subtracting([0]).count) apps; responsibility API available: \(Responsibility.isAvailable)")
    }

    func testSampleFromBackgroundQueueWhileMainBlocked() {
        // sample() must never need the main thread. Block main here and sample on a queue across several
        // app-cache staleness windows, so both the async main hop and the sync fallback paths run.
        let oldStale = AppDirectory.staleNanos, oldHop = AppDirectory.hopTimeoutNanos
        AppDirectory.staleNanos = 50_000_000
        AppDirectory.hopTimeoutNanos = 150_000_000
        defer { AppDirectory.staleNanos = oldStale; AppDirectory.hopTimeoutNanos = oldHop }
        let sampler = SystemSampler()
        let q = DispatchQueue(label: "test.sampler")
        let done = DispatchSemaphore(value: 0)
        var counts: [Int] = []
        var attributed: [Int] = []
        q.async {
            for _ in 0..<6 {
                let s = sampler.sample()
                counts.append(s.processes.count)
                attributed.append(s.processes.filter { $0.appPID != 0 }.count)
                usleep(100_000)
            }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)   // main thread is blocked right here
        XCTAssertEqual(counts.count, 6)
        XCTAssertTrue(counts.allSatisfy { $0 > 20 })
        // In a GUI login session there is always at least Finder/Dock; skip the check on headless CI.
        if !NSWorkspaceProbe.hasApps { return }
        XCTAssertTrue(attributed.allSatisfy { $0 > 0 }, "\(attributed)")
    }

    func testMemoryMatchesVMStat() throws {
        // vm_stat is spawned by the test (never by the sampler). Memory moves between reads, so each
        // vm_stat figure must fall within the range spanned by a sample before and a sample after it (+ slack).
        let sampler = SystemSampler()
        let before = sampler.sample().memory
        let out = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/vm_stat")
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let after = sampler.sample().memory
        var pages: [String: UInt64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":")
            guard parts.count == 2 else { continue }
            let digits = parts[1].filter(\.isNumber)
            if let v = UInt64(digits) { pages[String(parts[0]).replacingOccurrences(of: "\"", with: "")] = v }
        }
        let page = UInt64(vm_kernel_page_size)
        func check(_ label: String, _ expectedPages: UInt64?, _ a: UInt64, _ b: UInt64) throws {
            let expected = Double(try XCTUnwrap(expectedPages, label)) * Double(page)
            let slack = Double(before.total) * 0.02
            let lo = Double(min(a, b)) - slack, hi = Double(max(a, b)) + slack
            print(String(format: "METRIC vm_stat %@: vm_stat %.0fM, sampler %.0fM .. %.0fM", label, expected / 1_048_576,
                         Double(min(a, b)) / 1_048_576, Double(max(a, b)) / 1_048_576))
            XCTAssertTrue(expected >= lo && expected <= hi, "\(label): vm_stat \(expected) not in \(lo)...\(hi)")
        }
        let purgeable = pages["Pages purgeable"] ?? 0
        try check("wired", pages["Pages wired down"], before.wired, after.wired)
        try check("compressed", pages["Pages occupied by compressor"], before.compressed, after.compressed)
        try check("app (anonymous - purgeable)", pages["Anonymous pages"].map { $0 > purgeable ? $0 - purgeable : 0 }, before.appMemory, after.appMemory)
        try check("cached (file-backed + purgeable)", pages["File-backed pages"].map { $0 + purgeable }, before.cachedFiles, after.cachedFiles)
    }

    // MARK: Cost

    func testSampleTiming() {
        let sampler = SystemSampler()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let first = sampler.sample()
        let firstMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        var times: [Double] = []
        for _ in 0..<30 {
            let t = DispatchTime.now().uptimeNanoseconds
            _ = sampler.sample()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        times.sort()
        let median = times[times.count / 2]
        print(String(format: "METRIC sample() timing: %d processes, first %.2f ms, steady median %.2f ms, min %.2f ms, p90 %.2f ms, max %.2f ms",
                     first.processes.count, firstMs, median, times[0], times[Int(Double(times.count) * 0.9)], times[times.count - 1]))
        XCTAssertLessThan(median, 100)
    }

    func testRepeatedSamplingDoesNotGrowMemory() {
        let sampler = SystemSampler()
        for _ in 0..<30 { _ = sampler.sample() }          // warm caches / buffers
        let before = ownFootprint()
        for _ in 0..<200 { _ = sampler.sample() }
        let after = ownFootprint()
        let growth = Int64(after) - Int64(before)
        print(String(format: "METRIC footprint growth over 200 samples: %.2f MB (before %.1f MB)", Double(growth) / 1_048_576, Double(before) / 1_048_576))
        XCTAssertLessThan(growth, 4 * 1024 * 1024)
    }

    // MARK: Cross-check dump (compared by hand against vm_stat / top / df / sysctl)

    func testPrintCrossCheckReport() {
        let sampler = SystemSampler()
        _ = sampler.sample()
        sleep(1)
        let s = sampler.sample()
        let m = s.memory, d = s.disk, c = s.cpu
        func mb(_ b: UInt64) -> String { String(format: "%.0fM", Double(b) / 1_048_576) }
        print("XCHECK mem total=\(mb(m.total)) used=\(mb(m.used)) app=\(mb(m.appMemory)) wired=\(mb(m.wired)) compressed=\(mb(m.compressed)) cached=\(mb(m.cachedFiles)) free=\(mb(m.free)) pressure=\(m.pressure)")
        print("XCHECK swap total=\(mb(m.swapTotal)) used=\(mb(m.swapUsed)) outRate=\(Int(m.swapOutRate)) inRate=\(Int(m.swapInRate))")
        print("XCHECK disk total=\(d.total) available=\(d.available) (\(Fmt.bytes(d.available))) read/s=\(Int(d.readBytesPerSec)) write/s=\(Int(d.writeBytesPerSec))")
        print(String(format: "XCHECK cpu total=%.1f%% user=%.1f%% sys=%.1f%% load=%@ thermal=\(c.thermal)", c.totalUsage * 100, c.userUsage * 100, c.systemUsage * 100, c.loadAverage.map { String(format: "%.2f", $0) }.joined(separator: ",")))
        print("XCHECK cores " + c.perCore.map { "\($0.id)\($0.kind == .performance ? "P" : $0.kind == .efficiency ? "E" : "?")=\(Int($0.usage * 100))" }.joined(separator: " "))
        print("XCHECK procs count=\(s.processes.count) owned=\(s.processes.filter(\.isOwnedByCurrentUser).count) withRusage=\(s.processes.filter { $0.footprintBytes > 0 }.count)")
        for p in s.processes.sorted(by: { $0.footprintBytes > $1.footprintBytes }).prefix(8) {
            print("XCHECK topmem pid=\(p.pid) \(p.name) footprint=\(mb(p.footprintBytes)) rss=\(mb(p.residentBytes)) app=\(p.appName ?? "-")")
        }
        for p in s.processes.sorted(by: { $0.cpuPercent > $1.cpuPercent }).prefix(6) {
            print(String(format: "XCHECK topcpu pid=%d %@ cpu=%.1f app=%@ front=%@", p.pid, p.name, p.cpuPercent, p.appName ?? "-", p.isFrontmost ? "y" : "n"))
        }
        // Optional: PULSE_XCHECK_PID=<pid> prints that process over three 2 s windows (compare with `top -pid` / `ps`).
        if let pidStr = ProcessInfo.processInfo.environment["PULSE_XCHECK_PID"], let pid = Int32(pidStr) {
            for _ in 0..<3 {
                usleep(2_000_000)
                let t = sampler.sample()
                if let p = t.processes.first(where: { $0.pid == pid }) {
                    print(String(format: "XCHECK pid=%d %@ cpu=%.1f footprint=%@ rss=%@ at %@", pid, p.name, p.cpuPercent,
                                 mb(p.footprintBytes), mb(p.residentBytes), "\(Date())"))
                }
            }
        }
        let apps = Dictionary(grouping: s.processes.filter { $0.appPID != 0 }, by: \.appPID)
        for (pid, procs) in apps.sorted(by: { $0.value.count > $1.value.count }).prefix(12) {
            print("XCHECK app pid=\(pid) \(procs[0].appName ?? "?") [\(procs[0].bundleID ?? "?")] procs=\(procs.count) footprint=\(mb(procs.reduce(0) { $0 + $1.footprintBytes })) front=\(procs[0].isFrontmost)")
        }
    }
}
