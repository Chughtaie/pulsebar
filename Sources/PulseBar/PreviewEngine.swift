#if PULSE_PREVIEW
import Foundation
import OptimizerCore

/// Mock engine for UI development. Touches nothing on the real system: every action is simulated.
final class PreviewEngine: OptimizerEngineProtocol, @unchecked Sendable {
    var settings = OptimizerSettings() {
        didSet { if settings.sampleInterval != oldValue.sampleInterval, timer != nil { schedule() } }
    }
    var onStateChange: ((EngineState) -> Void)?
    private(set) var state = EngineState()

    private struct Fake {
        var sample: ProcessSample
        var baseCPU: Double
        var jitter: Double
    }
    private struct RNG {
        var s: UInt64
        mutating func next() -> Double {
            s &+= 0x9E3779B97F4A7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
        mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
    }

    private var rng = RNG(s: 42)
    private var fakes: [Fake] = []
    private var timer: DispatchSourceTimer?
    private var tick = 0
    private var cpuLevel = 0.27
    private var swapUsed: Double = 13.2
    private var dismissed: Set<String> = []
    private var cleaned: Set<String> = []
    private let t0 = Date().timeIntervalSince1970 - 86_400

    init() {
        buildProcesses()
        var h = MetricHistory()
        var c = 0.22
        for i in 0..<120 {
            c = min(0.95, max(0.04, c + rng.range(-0.07, 0.07)))
            h.cpu.append(c)
            h.memory.append(0.66 + 0.06 * sin(Double(i) / 14) + rng.range(-0.01, 0.01))
            h.swap.append(0.70 + 0.12 * Double(i) / 120 + rng.range(-0.005, 0.005))
        }
        state.history = h
        if let node = fakes.first(where: { $0.sample.name == "node" }) { state.throttled.insert(node.sample.identity) }
        let now = Date()
        state.activity = [
            ActivityEntry(date: now.addingTimeInterval(-95), title: "Throttled node",
                          detail: "Used 142% CPU for 30 s in the background — moved to efficiency cores.", automatic: true, success: true),
            ActivityEntry(date: now.addingTimeInterval(-760), title: "Restored Spotify Helper",
                          detail: "CPU use dropped below the threshold.", automatic: true, success: true),
            ActivityEntry(date: now.addingTimeInterval(-2400), title: "Quit & relaunched Slack",
                          detail: "Released 2.1 GB of swapped memory.", automatic: false, success: true),
            ActivityEntry(date: now.addingTimeInterval(-5200), title: "Could not throttle WindowServer",
                          detail: "Not permitted: the process belongs to another user.", automatic: false, success: false),
        ]
        advance()
    }

    // MARK: Protocol

    func start() {
        schedule()
        onStateChange?(state)
    }

    func stop() {
        timer?.cancel(); timer = nil
        state.throttled.removeAll(); state.frozen.removeAll()
    }

    @discardableResult func perform(_ action: OptimizationAction) async -> ActionResult {
        try? await Task.sleep(nanoseconds: 150_000_000)
        return await MainActor.run { self.apply(action, automatic: false) }
    }

    @discardableResult func optimizeNow() async -> [ActionResult] {
        try? await Task.sleep(nanoseconds: 400_000_000)
        return await MainActor.run {
            let hogs = self.fakes
                .filter { $0.sample.isOwnedByCurrentUser && !$0.sample.isFrontmost && $0.sample.cpuPercent > 25
                    && !self.state.throttled.contains($0.sample.identity) }
                .sorted { $0.sample.cpuPercent > $1.sample.cpuPercent }
                .prefix(3)
            return hogs.map { self.apply(.throttle($0.sample.identity), automatic: false) }
        }
    }

    func restoreAll() async {
        await MainActor.run {
            let n = self.state.throttled.count + self.state.frozen.count
            self.state.throttled.removeAll(); self.state.frozen.removeAll()
            self.log("Restored everything", "\(n) process\(n == 1 ? "" : "es") back to normal priority.", automatic: false, success: true)
            self.onStateChange?(self.state)
        }
    }

    func scanStorage() async -> [CleanableItem] {
        try? await Task.sleep(nanoseconds: 700_000_000)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lib = home.appendingPathComponent("Library")
        let day = 86_400.0
        let now = Date()
        func item(_ c: CleanCategory, _ n: String, _ path: String, _ gb: Double, _ age: Double, _ inUse: Bool = false) -> CleanableItem {
            CleanableItem(category: c, displayName: n, url: lib.appendingPathComponent(path),
                          sizeBytes: UInt64(gb * 1_073_741_824), lastModified: now.addingTimeInterval(-age * day), inUse: inUse)
        }
        let all = [
            item(.appCaches, "Google Chrome", "Caches/Google/Chrome", 2.84, 0.1, true),
            item(.appCaches, "Spotify", "Caches/com.spotify.client", 1.92, 0.5, true),
            item(.appCaches, "Slack", "Caches/com.tinyspeck.slackmacgap", 0.61, 2, true),
            item(.appCaches, "Figma", "Caches/com.figma.Desktop", 0.48, 34),
            item(.appCaches, "Zoom", "Caches/us.zoom.xos", 0.21, 61),
            item(.logs, "Diagnostic Reports", "Logs/DiagnosticReports", 0.08, 3),
            item(.logs, "CoreSimulator logs", "Logs/CoreSimulator", 0.34, 12),
            item(.xcodeDerivedData, "PulseBar-bqhkzgwxyz", "Developer/Xcode/DerivedData/PulseBar-bqhkzgwxyz", 1.37, 1, true),
            item(.xcodeDerivedData, "Weather-fhsqlmnopq", "Developer/Xcode/DerivedData/Weather-fhsqlmnopq", 3.92, 48),
            item(.xcodeDerivedData, "ModuleCache.noindex", "Developer/Xcode/DerivedData/ModuleCache.noindex", 2.15, 6),
            item(.xcodeDeviceSupport, "iOS 18.2 (22C152)", "Developer/Xcode/iOS DeviceSupport/18.2", 4.71, 190),
            item(.simulatorCaches, "Simulator dyld caches", "Developer/CoreSimulator/Caches", 6.30, 20),
            item(.developerToolCaches, "Homebrew downloads", "Caches/Homebrew", 1.12, 15),
            item(.developerToolCaches, "npm cache", "Caches/npm", 0.93, 9),
            item(.trash, "Trash", "../.Trash", 0.77, 4),
        ]
        return await MainActor.run { all.filter { !self.cleaned.contains($0.id) } }
    }

    func clean(_ items: [CleanableItem]) async -> CleanResult {
        try? await Task.sleep(nanoseconds: 900_000_000)
        return await MainActor.run {
            var r = CleanResult()
            for it in items {
                if it.displayName == "Spotify" {
                    r.failures.append("Spotify: cache is in use — quit Spotify and try again.")
                } else {
                    r.freedBytes += it.sizeBytes; r.removedCount += 1; self.cleaned.insert(it.id)
                }
            }
            self.log("Cleaned \(r.removedCount) items", "Freed \(Fmt.bytes(r.freedBytes)).", automatic: false, success: r.failures.isEmpty)
            self.onStateChange?(self.state)
            return r
        }
    }

    // MARK: Simulation

    private func schedule() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        let iv = max(1, settings.sampleInterval)
        t.schedule(deadline: .now() + iv, repeating: iv, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.advance()
            self.onStateChange?(self.state)
        }
        t.resume()
        timer = t
    }

    private func name(_ id: ProcessIdentity) -> String {
        guard let f = fakes.first(where: { $0.sample.identity == id }) else { return "process \(id.pid)" }
        return f.sample.pid == f.sample.appPID ? (f.sample.appName ?? f.sample.name) : f.sample.name
    }

    private func log(_ title: String, _ detail: String, automatic: Bool, success: Bool) {
        state.activity.insert(ActivityEntry(title: title, detail: detail, automatic: automatic, success: success), at: 0)
        if state.activity.count > 200 { state.activity.removeLast() }
    }

    private func apply(_ action: OptimizationAction, automatic: Bool) -> ActionResult {
        var ok = true
        var msg = ""
        switch action {
        case .throttle(let id):
            if fakes.first(where: { $0.sample.identity == id })?.sample.isOwnedByCurrentUser == false {
                ok = false; msg = "Could not throttle \(name(id)): not permitted."
            } else { state.throttled.insert(id); msg = "Throttled \(name(id))" }
        case .unthrottle(let id): state.throttled.remove(id); msg = "Restored \(name(id))"
        case .freeze(let id): state.frozen.insert(id); msg = "Froze \(name(id))"
        case .thaw(let id): state.frozen.remove(id); msg = "Thawed \(name(id))"
        case .quitApp(let id, let relaunch):
            msg = relaunch ? "Quit & relaunched \(name(id))" : "Quit \(name(id))"
            let app = id.pid
            if relaunch {
                for i in fakes.indices where fakes[i].sample.appPID == app {
                    fakes[i].sample.footprintBytes = fakes[i].sample.footprintBytes / 3
                    fakes[i].sample.residentBytes = fakes[i].sample.footprintBytes
                }
                swapUsed = max(2, swapUsed - 4.5)
            } else {
                fakes.removeAll { $0.sample.appPID == app }
            }
        case .terminate(let id, let force):
            msg = (force ? "Force quit " : "Terminated ") + name(id)
            let pid = id.pid
            fakes.removeAll { $0.sample.identity == id || $0.sample.appPID == pid }
        case .purgeFileCache:
            msg = "Freed the file cache"
        }
        for r in state.recommendations where r.action == action { dismissed.insert(r.id) }
        state.recommendations.removeAll { dismissed.contains($0.id) }
        log(msg, ok ? "Simulated by the preview engine." : "Simulated failure.", automatic: automatic, success: ok)
        state.snapshot.processes = fakes.map(\.sample)
        onStateChange?(state)
        return ActionResult(action: action, success: ok, message: msg)
    }

    private func buildProcesses() {
        var pid: Int32 = 400
        let gb = 1_073_741_824.0
        func add(_ name: String, app: Int32 = 0, appName: String? = nil, bundle: String? = nil, owned: Bool = true,
                 front: Bool = false, cpu: Double, jitter: Double, mem: Double, residentFrac: Double) -> Int32 {
            pid += Int32(rng.range(3, 60))
            let id = ProcessIdentity(pid: pid, startTime: t0 + Double(pid))
            let s = ProcessSample(identity: id, ppid: app <= 0 ? 1 : app, name: name, appPID: app == -1 ? pid : app,
                                  appName: appName, bundleID: bundle, isOwnedByCurrentUser: owned, isFrontmost: front,
                                  cpuPercent: cpu, residentBytes: UInt64(mem * residentFrac * gb), footprintBytes: UInt64(mem * gb))
            fakes.append(Fake(sample: s, baseCPU: cpu, jitter: jitter))
            return pid
        }
        func app(_ name: String, _ bundle: String, front: Bool = false, cpu: Double, mem: Double, rf: Double,
                 helpers: [(String, Double, Double, Double)]) {
            let p = add(name, app: -1, appName: name, bundle: bundle, front: front, cpu: cpu, jitter: cpu * 0.5, mem: mem, residentFrac: rf)
            for h in helpers {
                _ = add(h.0, app: p, appName: name, bundle: bundle, front: front, cpu: h.1, jitter: h.1 * 0.7, mem: h.2, residentFrac: h.3)
            }
        }
        app("Google Chrome", "com.google.Chrome", cpu: 6, mem: 0.9, rf: 0.6, helpers: [
            ("Google Chrome Helper (Renderer)", 38, 1.8, 0.35), ("Google Chrome Helper (Renderer)", 4, 1.4, 0.2),
            ("Google Chrome Helper (Renderer)", 2, 1.1, 0.15), ("Google Chrome Helper (Renderer)", 1, 0.9, 0.1),
            ("Google Chrome Helper (GPU)", 9, 0.7, 0.8), ("Google Chrome Helper", 0.5, 0.2, 0.5)])
        app("Xcode", "com.apple.dt.Xcode", front: true, cpu: 22, mem: 3.4, rf: 0.8, helpers: [
            ("SourceKitService", 31, 2.2, 0.7), ("XCBBuildService", 3, 0.6, 0.6)])
        app("Safari", "com.apple.Safari", cpu: 3, mem: 0.6, rf: 0.6, helpers: [
            ("Safari Web Content", 11, 1.3, 0.4), ("Safari Web Content", 2, 0.8, 0.3), ("Safari Networking", 1, 0.1, 0.8)])
        app("Slack", "com.tinyspeck.slackmacgap", cpu: 1.5, mem: 0.5, rf: 0.4, helpers: [
            ("Slack Helper (Renderer)", 3, 1.6, 0.25), ("Slack Helper (GPU)", 1, 0.3, 0.6)])
        app("Docker Desktop", "com.docker.docker", cpu: 2, mem: 0.4, rf: 0.5, helpers: [
            ("com.docker.virtualization", 64, 4.1, 0.75)])
        app("Spotify", "com.spotify.client", cpu: 4, mem: 0.5, rf: 0.6, helpers: [("Spotify Helper", 2, 0.4, 0.4)])
        app("Mail", "com.apple.mail", cpu: 0.4, mem: 0.7, rf: 0.2, helpers: [])
        app("Terminal", "com.apple.Terminal", cpu: 1, mem: 0.2, rf: 0.7, helpers: [])
        app("Finder", "com.apple.finder", cpu: 0.3, mem: 0.3, rf: 0.5, helpers: [])
        _ = add("node", cpu: 142, jitter: 30, mem: 1.2, residentFrac: 0.7)
        _ = add("swift-frontend", cpu: 96, jitter: 40, mem: 1.9, residentFrac: 0.95)
        _ = add("WindowServer", owned: false, cpu: 14, jitter: 6, mem: 1.3, residentFrac: 0.9)
        _ = add("kernel_task", owned: false, cpu: 9, jitter: 5, mem: 0.5, residentFrac: 1.0)
        _ = add("mds_stores", owned: false, cpu: 18, jitter: 15, mem: 0.6, residentFrac: 0.5)
        _ = add("bird", cpu: 0.6, jitter: 0.5, mem: 0.1, residentFrac: 0.6)
    }

    private func advance() {
        tick += 1
        let gb = 1_073_741_824.0
        // Processes
        for i in fakes.indices {
            let f = fakes[i]
            var c = max(0, f.baseCPU + rng.range(-f.jitter, f.jitter))
            if state.throttled.contains(f.sample.identity) { c *= 0.35 }
            if state.frozen.contains(f.sample.identity) { c = 0 }
            fakes[i].sample.cpuPercent = c
        }
        // CPU
        cpuLevel = min(0.92, max(0.06, cpuLevel + rng.range(-0.06, 0.06)))
        var cores: [CoreUsage] = []
        for i in 0..<10 {
            let eff = i < 4
            let u = min(1, max(0.02, cpuLevel * (eff ? 1.5 : 0.85) + rng.range(-0.2, 0.2)))
            cores.append(CoreUsage(id: i, usage: u, kind: eff ? .efficiency : .performance))
        }
        let total = cores.map(\.usage).reduce(0, +) / 10
        let cpu = CPUSnapshot(totalUsage: total, userUsage: total * 0.72, systemUsage: total * 0.28, perCore: cores,
                              loadAverage: [3.4 + cpuLevel * 4, 3.1 + cpuLevel * 2, 2.8 + cpuLevel],
                              thermal: cpuLevel > 0.75 ? .serious : cpuLevel > 0.5 ? .fair : .nominal)
        // Memory
        let phase = (tick / 60) % 3
        let pressure: PressureLevel = phase == 0 ? .warning : phase == 1 ? .normal : .critical
        let totalMem = 32.0
        let appMem = 13.8 + 1.6 * sin(Double(tick) / 9) + rng.range(-0.1, 0.1)
        let wired = 4.3, compressed = 5.6 + 0.4 * sin(Double(tick) / 5)
        let cached = 4.4
        let free = max(0.2, totalMem - appMem - wired - compressed - cached)
        swapUsed = min(15.6, max(1, swapUsed + rng.range(-0.05, 0.08)))
        let out = rng.next() < 0.5 ? rng.range(0, 9_000_000) : 0
        let mem = MemorySnapshot(total: UInt64(totalMem * gb), used: UInt64((appMem + wired + compressed) * gb),
                                 appMemory: UInt64(appMem * gb), wired: UInt64(wired * gb), compressed: UInt64(compressed * gb),
                                 cachedFiles: UInt64(cached * gb), free: UInt64(free * gb), pressure: pressure,
                                 swapTotal: UInt64(16 * gb), swapUsed: UInt64(swapUsed * gb),
                                 swapOutRate: out, swapInRate: rng.next() < 0.3 ? rng.range(0, 3_000_000) : 0)
        let disk = DiskSnapshot(total: 994_662_584_320, available: 141_800_000_000,
                                readBytesPerSec: rng.range(0, 40_000_000), writeBytesPerSec: rng.range(0, 18_000_000))
        state.snapshot = SystemSnapshot(timestamp: Date(), cpu: cpu, memory: mem, disk: disk, processes: fakes.map(\.sample))
        func push(_ a: inout [Double], _ v: Double) { a.append(v); if a.count > 120 { a.removeFirst(a.count - 120) } }
        push(&state.history.cpu, total)
        push(&state.history.memory, mem.usedFraction)
        push(&state.history.swap, mem.swapFraction)
        // Recommendations
        var recs: [Recommendation] = []
        if pressure == .critical {
            recs.append(Recommendation(id: "pressure-critical", severity: .critical, title: "Memory pressure is critical",
                                       detail: "macOS is compressing and swapping heavily. Quitting the heaviest app below gives the fastest relief."))
        }
        if let chrome = fakes.first(where: { $0.sample.name == "Google Chrome" }) {
            let swapped = fakes.filter { $0.sample.appPID == chrome.sample.pid }.map { $0.sample.nonResidentBytes }.reduce(0, +)
            if swapped > UInt64(2 * gb) {
                recs.append(Recommendation(id: "swap-heavy-\(chrome.sample.pid)", severity: .warning,
                                           title: "Google Chrome holds \(Fmt.bytes(swapped)) outside RAM",
                                           detail: "Most of it is swapped to disk. Relaunching Chrome returns that swap; your tabs are restored.",
                                           actionTitle: "Quit & Relaunch", action: .quitApp(chrome.sample.identity, relaunch: true)))
            }
        }
        if let hog = fakes.first(where: { $0.sample.name == "swift-frontend" }), !state.throttled.contains(hog.sample.identity) {
            recs.append(Recommendation(id: "cpu-hog-\(hog.sample.pid)", severity: .warning,
                                       title: "swift-frontend is using \(UIFmt.cpu(hog.sample.cpuPercent)) CPU",
                                       detail: "It has been busy in the background for over a minute. Throttling moves it to the efficiency cores.",
                                       actionTitle: "Throttle", action: .throttle(hog.sample.identity)))
        }
        recs.append(Recommendation(id: "file-cache", severity: .info, title: "4.4 GB of file cache can be released",
                                   detail: "Rarely needed — macOS gives this memory back on its own when apps ask for it.",
                                   actionTitle: "Free Cache…", action: .purgeFileCache))
        state.recommendations = recs.filter { !dismissed.contains($0.id) }.sorted { $0.severity > $1.severity }
        var score = 100 - Int(total * 25) - Int(mem.swapFraction * 30) - pressure.rawValue * 15 - Int(disk.usedFraction * 10)
        score = max(3, min(100, score))
        state.healthScore = score
        // An occasional automatic action so notifications / activity can be exercised.
        if tick % 45 == 0, settings.mode != .monitorOnly,
           let h = fakes.first(where: { $0.sample.name == "com.docker.virtualization" }), !state.throttled.contains(h.sample.identity) {
            state.throttled.insert(h.sample.identity)
            log("Throttled com.docker.virtualization", "Sustained background CPU use — moved to efficiency cores.", automatic: true, success: true)
        }
    }
}
#endif
