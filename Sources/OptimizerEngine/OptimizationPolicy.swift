import Foundation
import OptimizerCore

/// Pure decision logic: snapshot + settings + state in, actions + recommendations + score out.
/// No system calls and no `Date()` — time comes from `snapshot.timestamp`.
///
/// ## Automatic throttle rules
/// A process is a *hog* once `cpuPercent >= threshold`; the clock in `state.hogSince` starts then.
/// **Hysteresis:** the clock keeps running while the process stays at or above
/// `threshold * exitFraction` (75 %), so a brief dip does not reset it; it is cleared only below that.
/// The clock never runs while the process is frontmost or protected, so "sustained" always means
/// "sustained in the background".
///
/// | mode            | threshold            | sustain              | who                                   |
/// |-----------------|----------------------|----------------------|---------------------------------------|
/// | balanced        | cpuHogPercent        | cpuHogSustainSeconds | background GUI apps only              |
/// | aggressive      | 0.75 x cpuHogPercent | 0.5 x sustain        | GUI apps + CLI tools / daemons        |
/// | aggressiveOverride (Optimize Now) | max(20, 0.5 x) | 0        | as the current mode (monitorOnly acts like balanced) |
///
/// "Background GUI app" excludes terminal emulators and IDEs (see `developerHostBundlePrefixes`):
/// their CPU is almost always a build or script the user started on purpose, so in balanced mode
/// they are treated like `appPID == 0` processes (recommendation only).
///
/// ## Health score
/// `score = 100 - sum(penalties)`, clamped to 0...100. Penalties (max 100 in total):
/// - memory pressure: normal 0, warning 25, critical 40
/// - swap used relative to physical RAM: `30 * min(1, swapUsed / (1.5 * RAM))`
/// - swap-out rate: `10 * min(1, rate / 20 MB/s)`
/// - CPU load: `8 * clamp((totalUsage - 0.5) / 0.5)`
/// - thermal: nominal 0, fair 1, serious 4, critical 6
/// - disk: `6 * clamp((0.20 - availableFraction) / 0.15)` (0 above 20 % free, full below 5 %)
public struct OptimizationPolicy: PolicyDeciding {
    /// Used by "Optimize Now": no sustain time and lower thresholds, acts even in monitorOnly /
    /// with autoThrottleCPU off (the click is the user's consent). Never enables freezing.
    public var aggressiveOverride = false
    public let selfPID: Int32

    public init(selfPID: Int32 = getpid()) { self.selfPID = selfPID }

    // MARK: Tunables

    static let exitFraction = 0.75
    static let aggressiveThresholdFactor = 0.75
    static let aggressiveSustainFactor = 0.5
    static let overrideThresholdFactor = 0.5
    static let overrideMinimumThreshold = 20.0
    static let swapHeavyAppBytes: UInt64 = 512 * 1024 * 1024
    static let swapThrashWarnRate = 5.0 * 1024 * 1024       // bytes / s
    static let swapThrashCriticalRate = 30.0 * 1024 * 1024
    static let maxRecommendations = 6

    /// Never touched automatically and never the target of a recommendation action.
    /// Matched case-insensitively against process name and owning app name.
    static let protectedProcessNames: Set<String> = [
        "kernel_task", "launchd", "windowserver", "loginwindow", "finder", "dock", "systemuiserver",
        "controlcenter", "control center", "notificationcenter", "notification center", "spotlight",
        "coreaudiod", "audiomxd", "bluetoothd", "airplayuiagent", "universalcontrol", "textinputmenuagent",
        "screencaptureui", "screencapture", "replayd", "screen sharing", "screensharingd",
        "avconferenced", "callservicesd", "facetime", "zoom.us", "cpthost", "obs", "quicktime player",
        "microsoft teams", "webex", "loom", "pulsebar",
    ]
    /// Lower-cased bundle id prefixes: system UI, audio/video calls, screen recording.
    static let protectedBundlePrefixes: [String] = [
        "com.apple.finder", "com.apple.dock", "com.apple.systemuiserver", "com.apple.controlcenter",
        "com.apple.loginwindow", "com.apple.notificationcenterui", "com.apple.spotlight",
        "com.apple.facetime", "com.apple.screensharing", "com.apple.screencaptureui",
        "com.apple.quicktimeplayerx", "us.zoom.", "com.microsoft.teams", "com.cisco.webex",
        "com.webex.", "com.skype.", "com.obsproject.", "com.loom.", "com.google.meet",
    ]
    /// Terminal emulators / IDEs / coding agents. The sampler attributes everything spawned inside
    /// them (compilers, `swift build`, node, scripts) to the host app's appPID, so in balanced mode
    /// nothing owned by these apps is auto-throttled — the user gets a manual-throttle recommendation
    /// instead. Lower-cased bundle id prefixes; the single source of truth is `isDeveloperHost(bundleID:)`.
    static let developerHostBundlePrefixes: [String] = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.apple.dt.xcode", "com.microsoft.vscode", "com.vscodium", "com.todesktop.",
        "dev.zed.", "com.jetbrains.", "com.google.android.studio", "com.sublimetext.", "com.panic.nova",
    ]
    /// Lower-cased substrings anywhere in the bundle id.
    static let developerHostBundleSubstrings: [String] = ["claude"]

    /// System UI agents and background services that happen to be registered as apps (Siri, Spotlight,
    /// Control Center, …). Quitting them frees little and they relaunch by themselves, so they are never
    /// the target of a "Quit & Reopen" recommendation. Regular Apple apps (Safari, Mail, Xcode) stay eligible.
    static let systemAgentBundlePrefixes: [String] = [
        "com.apple.siri", "com.apple.assistant", "com.apple.spotlight", "com.apple.controlcenter",
        "com.apple.notificationcenter", "com.apple.usernotificationcenter", "com.apple.windowmanager",
        "com.apple.wallpaper", "com.apple.textinput", "com.apple.inputmethod.", "com.apple.accessibility.",
        "com.apple.coreservices.", "com.apple.security.", "com.apple.universalcontrol", "com.apple.viewbridge",
        "com.apple.powerchime", "com.apple.wifi.", "com.apple.bluetooth", "com.apple.quicklook.",
        "com.apple.passkit", "com.apple.localauthentication", "com.apple.dock", "com.apple.systemuiserver",
        "com.apple.loginwindow", "com.apple.finder",
    ]
    /// A com.apple.* bundle id whose last component ends like this is an agent, not an app.
    static let systemAgentBundleSuffixes: [String] = [
        "agent", "service", "helper", "daemon", "extension", "menuextra", "server",
    ]
    static let systemAgentNames: Set<String> = [
        "siri", "spotlight", "control center", "controlcenter", "notification center", "notificationcenter",
        "wallpaper", "windowmanager", "dock", "finder",
    ]

    public static func isSystemAgent(bundleID: String?, appName: String?) -> Bool {
        if let n = appName?.lowercased(), systemAgentNames.contains(n) { return true }
        guard let b = bundleID?.lowercased(), b.hasPrefix("com.apple.") else { return false }
        if systemAgentBundlePrefixes.contains(where: { b.hasPrefix($0) }) { return true }
        guard let last = b.split(separator: ".").last else { return false }
        return systemAgentBundleSuffixes.contains { last.hasSuffix($0) }
    }

    /// Names that mark the iOS / watchOS / tvOS simulator runtime. Every ppid-descendant of a
    /// `launchd_sim` belongs to a booted simulator device.
    static let simulatorRootName = "launchd_sim"
    static let simulatorServiceNames: Set<String> = ["simrenderserver", "com.apple.coresimulator.coresimulatorservice"]
    static let simulatorsWarnBytes: UInt64 = 1 << 30

    /// Smallest app (aggregate, in bytes) worth a "Quit & Reopen" suggestion: max(500 MB, 5 % of RAM).
    static func minimumQuitCandidateBytes(totalMemory: UInt64) -> UInt64 {
        max(swapHeavyAppBytes, totalMemory / 20)
    }

    public static func isDeveloperHost(bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased(), !b.isEmpty else { return false }
        return developerHostBundlePrefixes.contains { b.hasPrefix($0) }
            || developerHostBundleSubstrings.contains { b.contains($0) }
    }

    // MARK: Thresholds

    struct Thresholds: Equatable {
        var enter: Double
        var exit: Double
        var sustain: TimeInterval
    }

    func thresholds(for settings: OptimizerSettings) -> Thresholds {
        var enter = max(1, settings.cpuHogPercent)
        var sustain = max(0, settings.cpuHogSustainSeconds)
        if aggressiveOverride {
            enter = max(min(enter, Self.overrideMinimumThreshold), enter * Self.overrideThresholdFactor)
            sustain = 0
        } else if settings.mode == .aggressive {
            enter *= Self.aggressiveThresholdFactor
            sustain *= Self.aggressiveSustainFactor
        }
        return Thresholds(enter: enter, exit: enter * Self.exitFraction, sustain: sustain)
    }

    // MARK: Decide

    public func decide(snapshot: SystemSnapshot, settings: OptimizerSettings, state: inout PolicyState) -> PolicyDecision {
        let ctx = Context(snapshot: snapshot, settings: settings, selfPID: selfPID)
        let now = snapshot.timestamp
        let t = thresholds(for: settings)
        let actionsAllowed = aggressiveOverride || settings.mode != .monitorOnly
        let throttleAllowed = aggressiveOverride || (settings.mode != .monitorOnly && settings.autoThrottleCPU)
        let includeCLI = settings.mode == .aggressive

        // Prune bookkeeping for processes that are gone. An empty process list means the sampler
        // failed, not that everything died — keep state in that case. (throttled / frozen are pruned
        // by the engine, which double-checks liveness with the kernel before forgetting a frozen pid.)
        if !snapshot.processes.isEmpty {
            state.hogSince = state.hogSince.filter { ctx.byIdentity[$0.key] != nil }
            state.userOverrides = state.userOverrides.filter { ctx.byIdentity[$0] != nil }
        }

        // 1. Hog clock.
        var sustained: [ProcessSample] = []
        for p in snapshot.processes {
            let id = p.identity
            if ctx.isProtected(p) || ctx.isFront(p) {
                state.hogSince[id] = nil
                continue
            }
            if p.cpuPercent >= t.enter {
                if state.hogSince[id] == nil { state.hogSince[id] = now }
            } else if p.cpuPercent < t.exit {
                state.hogSince[id] = nil
            }
            if let since = state.hogSince[id], now.timeIntervalSince(since) >= t.sustain {
                sustained.append(p)
            }
        }
        sustained.sort { ($0.cpuPercent, $1.pid) > ($1.cpuPercent, $0.pid) }

        var actions: [OptimizationAction] = []

        // 2. Unthrottle what came to the front (or became protected by the user).
        if actionsAllowed {
            for id in state.throttled.sorted(by: Self.identityOrder) {
                guard let p = ctx.byIdentity[id] else { continue }
                if ctx.isFront(p) || ctx.isUserProtected(p) { actions.append(.unthrottle(id)) }
            }
        }

        // 3. Throttle sustained background hogs.
        var throttledNow: Set<ProcessIdentity> = []
        if throttleAllowed {
            for p in sustained {
                let id = p.identity
                guard !state.throttled.contains(id), !state.userOverrides.contains(id), !state.frozen.contains(id) else { continue }
                // Simulator processes are development work in progress: recommendation only, in every mode.
                guard !ctx.isSimulator(p) else { continue }
                guard ctx.isBackgroundGUIApp(p) || includeCLI else { continue }
                actions.append(.throttle(id))
                throttledNow.insert(id)
            }
        }

        // 4. Thaw / freeze (never driven by aggressiveOverride).
        if settings.mode != .monitorOnly {
            let freezable = Set(settings.freezableBundleIDs.map { $0.lowercased() })
            let pressure = snapshot.memory.pressure
            func listed(_ p: ProcessSample) -> Bool {
                guard let b = p.bundleID?.lowercased() else { return false }
                return freezable.contains(b)
            }
            for id in state.frozen.sorted(by: Self.identityOrder) {
                guard let p = ctx.byIdentity[id] else { continue }
                if settings.mode != .aggressive || pressure == .normal || ctx.isFront(p) || !listed(p) || ctx.isProtected(p) {
                    actions.append(.thaw(id))
                }
            }
            if settings.mode == .aggressive, pressure >= .warning, !freezable.isEmpty {
                // App process first, then its helpers.
                let candidates = snapshot.processes
                    .filter { $0.appPID != 0 && listed($0) }
                    .sorted { a, b in
                        if a.appPID != b.appPID { return a.appPID < b.appPID }
                        let (am, bm) = (a.pid == a.appPID, b.pid == b.appPID)
                        return am != bm ? am : a.pid < b.pid
                    }
                for p in candidates {
                    let id = p.identity
                    guard !state.frozen.contains(id), !state.userOverrides.contains(id) else { continue }
                    guard !ctx.isFront(p), !ctx.isProtected(p), !ctx.isSimulator(p) else { continue }
                    actions.append(.freeze(id))
                }
            }
        }

        var decision = PolicyDecision()
        decision.actions = actions
        decision.recommendations = recommendations(ctx: ctx, state: state, sustained: sustained, throttledNow: throttledNow)
        decision.healthScore = Self.healthScore(for: snapshot)
        return decision
    }

    static func identityOrder(_ a: ProcessIdentity, _ b: ProcessIdentity) -> Bool {
        a.pid != b.pid ? a.pid < b.pid : a.startTime < b.startTime
    }

    // MARK: Health score

    public static func healthScore(for snapshot: SystemSnapshot) -> Int {
        func clamp(_ v: Double) -> Double { v.isNaN ? 0 : min(1, max(0, v)) }
        let m = snapshot.memory
        var penalty = 0.0
        switch m.pressure {
        case .normal: break
        case .warning: penalty += 25
        case .critical: penalty += 40
        }
        if m.total > 0 { penalty += 30 * clamp(Double(m.swapUsed) / (1.5 * Double(m.total))) }
        penalty += 10 * clamp(m.swapOutRate / (20 * 1024 * 1024))
        penalty += 8 * clamp((snapshot.cpu.totalUsage - 0.5) / 0.5)
        switch snapshot.cpu.thermal {
        case .nominal: break
        case .fair: penalty += 1
        case .serious: penalty += 4
        case .critical: penalty += 6
        }
        if snapshot.disk.total > 0 {
            let available = Double(snapshot.disk.available) / Double(snapshot.disk.total)
            penalty += 6 * clamp((0.20 - available) / 0.15)
        }
        return Int(min(100, max(0, (100 - penalty).rounded())))
    }

    // MARK: Recommendations

    private struct AppAggregate {
        var appPID: Int32
        var main: ProcessSample?
        var footprint: UInt64 = 0
        var nonResident: UInt64 = 0
        var blocked = false          // frontmost, protected, other user, or us
        var name: String { main?.appName ?? main?.name ?? "pid \(appPID)" }
    }

    private func recommendations(ctx: Context, state: PolicyState, sustained: [ProcessSample],
                                 throttledNow: Set<ProcessIdentity>) -> [Recommendation] {
        let snapshot = ctx.snapshot
        let settings = ctx.settings
        let mem = snapshot.memory
        var out: [(rank: Int, rec: Recommendation)] = []

        // Per-app totals (app + helpers).
        var apps: [Int32: AppAggregate] = [:]
        for p in snapshot.processes where p.appPID != 0 && !ctx.isSimulator(p) {
            var a = apps[p.appPID] ?? AppAggregate(appPID: p.appPID)
            a.footprint += p.footprintBytes
            a.nonResident += p.nonResidentBytes
            if p.pid == p.appPID { a.main = p }
            if ctx.isProtected(p) || ctx.isFront(p) { a.blocked = true }
            if Self.isSystemAgent(bundleID: p.bundleID, appName: p.appName) { a.blocked = true }
            apps[p.appPID] = a
        }
        let actionable = apps.values.filter { !$0.blocked && $0.main != nil }
        let minQuitBytes = Self.minimumQuitCandidateBytes(totalMemory: mem.total)

        // Memory pressure.
        var pressureTarget: Int32?
        if mem.pressure >= .warning {
            let critical = mem.pressure == .critical
            let top = actionable.max { ($0.footprint, $1.appPID) < ($1.footprint, $0.appPID) }
            var rec = Recommendation(
                id: "memory-pressure", severity: critical ? .critical : .warning,
                title: critical ? "Memory pressure is critical" : "Memory pressure is elevated",
                detail: "macOS is compressing and swapping heavily (\(Fmt.bytes(mem.swapUsed)) of swap in use).")
            if let top, let main = top.main, top.footprint >= minQuitBytes {
                pressureTarget = top.appPID
                rec.detail += " \(top.name) is the largest background app at \(Fmt.bytes(top.footprint)); quitting and reopening it returns its memory and swap."
                rec.actionTitle = "Quit & Reopen \(top.name)"
                rec.action = .quitApp(main.identity, relaunch: true)
            } else {
                rec.detail += " Closing apps or browser tabs you are not using is the only thing that really helps."
            }
            out.append((0, rec))
        }

        // Swap-heavy background apps. Swap is only handed back when its owner exits.
        let swapHeavy = mem.total > 0 && mem.swapUsed >= max(1 << 30, mem.total / 4)
        var swapAppCount = 0
        if mem.pressure >= .warning || swapHeavy {
            let severity: Severity = (mem.pressure >= .warning || mem.swapUsed >= mem.total) ? .warning : .info
            let heavy = actionable
                .filter { $0.nonResident >= minQuitBytes && $0.appPID != pressureTarget }
                .sorted { ($0.nonResident, $1.appPID) > ($1.nonResident, $0.appPID) }
                .prefix(3)
            for app in heavy {
                guard let main = app.main else { continue }
                swapAppCount += 1
                out.append((2, Recommendation(
                    id: "swap-heavy-\(app.appPID)", severity: severity,
                    title: "\(app.name) has \(Fmt.bytes(app.nonResident)) compressed or swapped out",
                    detail: "It uses \(Fmt.bytes(app.footprint)) in total, most of it not in RAM. macOS only releases swap when the app quits; reopening it starts fresh.",
                    actionTitle: "Quit & Reopen \(app.name)",
                    action: .quitApp(main.identity, relaunch: true))))
            }
        }
        if swapHeavy && swapAppCount == 0 && pressureTarget == nil {
            let ratio = Double(mem.swapUsed) / Double(mem.total)
            out.append((3, Recommendation(
                id: "swap-high", severity: ratio >= 1 ? .warning : .info,
                title: "\(Fmt.bytes(mem.swapUsed)) of swap in use",
                detail: String(format: "That is %.1fx your physical memory. Swap is only released when the apps that own it quit — restarting long-running apps (or the Mac) clears it.", ratio))))
        }

        // Booted simulators: usually the largest memory holders on a developer's Mac, and invisible above
        // because their processes belong to no GUI app. Advice only — there is nothing safe to do for the user.
        var simFootprint: UInt64 = 0, simNonResident: UInt64 = 0, simCount = 0
        for p in snapshot.processes where p.isOwnedByCurrentUser && ctx.isSimulator(p) {
            simFootprint += p.footprintBytes
            simNonResident += p.nonResidentBytes
            simCount += 1
        }
        if simFootprint >= Self.simulatorsWarnBytes {
            var detail = "\(simCount) simulator processes account for \(Fmt.bytes(simFootprint)) (measured before compression)"
            if simNonResident >= Self.swapHeavyAppBytes { detail += ", \(Fmt.bytes(simNonResident)) of it compressed or swapped out" }
            detail += ". Shut down the simulators you are not using: Simulator > Device > Shutdown, or run `xcrun simctl shutdown all`."
            out.append((2, Recommendation(
                id: "simulators", severity: .warning,
                title: "iOS Simulators are holding \(Fmt.bytes(simFootprint))", detail: detail)))
        }

        // Active swapping right now.
        if mem.swapOutRate >= Self.swapThrashWarnRate {
            let critical = mem.swapOutRate >= Self.swapThrashCriticalRate
            out.append((1, Recommendation(
                id: "swap-thrash", severity: critical ? .critical : .warning,
                title: "Actively swapping to disk",
                detail: "Writing \(Fmt.bytes(UInt64(mem.swapOutRate)))/s to swap. The Mac will feel slow until memory demand drops — close something large.")))
        }

        // Runaway CPU that the policy did not (or may not) throttle by itself.
        let hogs = sustained.filter {
            !throttledNow.contains($0.identity) && !state.throttled.contains($0.identity)
                && !state.userOverrides.contains($0.identity) && !state.frozen.contains($0.identity)
        }
        for p in hogs.prefix(2) {
            let label = (p.appName != nil && p.appName != p.name) ? "\(p.name) (\(p.appName!))" : p.name
            out.append((4, Recommendation(
                id: "cpu-hog-\(p.pid)", severity: .warning,
                title: "\(label) is using \(Int(p.cpuPercent.rounded()))% CPU",
                detail: "It has been busy in the background for a while. Throttling moves it to the efficiency cores; it keeps running, just slower, and can be restored at any time.",
                actionTitle: "Throttle", action: .throttle(p.identity))))
        }

        // Thermal.
        if snapshot.cpu.thermal >= .serious {
            let critical = snapshot.cpu.thermal == .critical
            var detail = "macOS is slowing the CPU down to cool off."
            if let top = snapshot.processes.max(by: { $0.cpuPercent < $1.cpuPercent }), top.cpuPercent >= 50 {
                detail += " Busiest process: \(top.name) at \(Int(top.cpuPercent.rounded()))% CPU."
            }
            out.append((5, Recommendation(
                id: "thermal", severity: critical ? .critical : .warning,
                title: critical ? "The Mac is overheating" : "The Mac is running hot", detail: detail)))
        }

        // Low disk.
        if snapshot.disk.total > 0 {
            let fraction = Double(snapshot.disk.available) / Double(snapshot.disk.total)
            if fraction < settings.lowDiskFraction {
                out.append((6, Recommendation(
                    id: "low-disk", severity: fraction < settings.lowDiskFraction / 2 ? .critical : .warning,
                    title: "Only \(Fmt.bytes(snapshot.disk.available)) of disk space left",
                    detail: "\(Fmt.percent(fraction)) free. Swap needs free disk space too — review the storage cleaner for caches that can be removed safely.")))
            }
        }

        // Within one severity and rank the order of insertion is kept (e.g. swap-heavy apps: most
        // swapped first) — sorting by id here used to put "swap-heavy-200" before "swap-heavy-300"
        // whatever their sizes.
        return out.enumerated()
            .sorted { a, b in
                if a.element.rec.severity != b.element.rec.severity { return a.element.rec.severity > b.element.rec.severity }
                if a.element.rank != b.element.rank { return a.element.rank < b.element.rank }
                return a.offset < b.offset
            }
            .prefix(Self.maxRecommendations)
            .map(\.element.rec)
    }
}

// MARK: - Per-snapshot lookups

struct Context {
    let snapshot: SystemSnapshot
    let settings: OptimizerSettings
    let selfPID: Int32
    let byIdentity: [ProcessIdentity: ProcessSample]
    private let byPID: [Int32: ProcessSample]
    /// pids of frontmost processes and of the apps owning them.
    private let frontPIDs: Set<Int32>
    private let userProtected: Set<String>
    /// pids of simulator runtime processes (launchd_sim and everything below it, plus the shared services).
    private let simulatorPIDs: Set<Int32>

    init(snapshot: SystemSnapshot, settings: OptimizerSettings, selfPID: Int32) {
        self.snapshot = snapshot
        self.settings = settings
        self.selfPID = selfPID
        var byIdentity: [ProcessIdentity: ProcessSample] = [:]
        var byPID: [Int32: ProcessSample] = [:]
        var front: Set<Int32> = []
        for p in snapshot.processes {
            byIdentity[p.identity] = p
            byPID[p.pid] = p
            if p.isFrontmost {
                front.insert(p.pid)
                if p.appPID != 0 { front.insert(p.appPID) }
            }
        }
        self.byIdentity = byIdentity
        self.byPID = byPID
        self.frontPIDs = front
        var sims: Set<Int32> = []
        var roots: [Int32] = []
        for p in snapshot.processes {
            let n = p.name.lowercased()
            if n == OptimizationPolicy.simulatorRootName { roots.append(p.pid); sims.insert(p.pid) }
            else if OptimizationPolicy.simulatorServiceNames.contains(n) { sims.insert(p.pid) }
        }
        if !roots.isEmpty {
            var children: [Int32: [Int32]] = [:]
            for p in snapshot.processes where p.ppid > 1 && p.ppid != p.pid { children[p.ppid, default: []].append(p.pid) }
            var stack = roots
            while let pid = stack.popLast() {
                for c in children[pid] ?? [] where sims.insert(c).inserted { stack.append(c) }
            }
        }
        self.simulatorPIDs = sims
        self.userProtected = Set(settings.protectedNames.map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    /// Frontmost itself, attributed to the frontmost app, or a descendant of it (e.g. a build
    /// running inside the terminal window the user is looking at).
    func isFront(_ p: ProcessSample) -> Bool {
        if p.isFrontmost || frontPIDs.contains(p.pid) { return true }
        if p.appPID != 0 && frontPIDs.contains(p.appPID) { return true }
        if frontPIDs.isEmpty { return false }
        var parent = p.ppid
        var hops = 0
        while parent > 1 && hops < 32 {
            if frontPIDs.contains(parent) { return true }
            guard let next = byPID[parent], next.ppid != parent else { break }
            parent = next.ppid
            hops += 1
        }
        return false
    }

    func isUserProtected(_ p: ProcessSample) -> Bool {
        guard !userProtected.isEmpty else { return false }
        if userProtected.contains(p.name.lowercased()) { return true }
        if let n = p.appName?.lowercased(), userProtected.contains(n) { return true }
        if let b = p.bundleID?.lowercased(), userProtected.contains(b) { return true }
        return false
    }

    /// Anything the policy must never act on or recommend acting on.
    func isProtected(_ p: ProcessSample) -> Bool {
        if !p.isOwnedByCurrentUser || p.pid <= 1 { return true }
        if p.pid == selfPID || (p.appPID != 0 && p.appPID == selfPID) { return true }
        if isUserProtected(p) { return true }
        if OptimizationPolicy.protectedProcessNames.contains(p.name.lowercased()) { return true }
        if let n = p.appName?.lowercased(), OptimizationPolicy.protectedProcessNames.contains(n) { return true }
        if let b = p.bundleID?.lowercased(), OptimizationPolicy.protectedBundlePrefixes.contains(where: { b.hasPrefix($0) }) { return true }
        return false
    }

    func isSimulator(_ p: ProcessSample) -> Bool { simulatorPIDs.contains(p.pid) }

    func isDeveloperHost(_ p: ProcessSample) -> Bool {
        OptimizationPolicy.isDeveloperHost(bundleID: p.bundleID)
    }

    func isBackgroundGUIApp(_ p: ProcessSample) -> Bool {
        p.appPID != 0 && !isDeveloperHost(p) && !isSimulator(p) && !isFront(p)
    }
}
