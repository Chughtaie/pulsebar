import XCTest
import OptimizerCore
@testable import OptimizerEngine

let GB: UInt64 = 1 << 30
let MB: UInt64 = 1 << 20

func ident(_ pid: Int32) -> ProcessIdentity { ProcessIdentity(pid: pid, startTime: 1_000_000 + Double(pid)) }

func proc(_ pid: Int32, _ name: String, app: Int32 = 0, cpu: Double = 0, front: Bool = false, owned: Bool = true,
          bundle: String? = nil, appName: String? = nil, ppid: Int32 = 1,
          resident: UInt64 = 0, footprint: UInt64 = 0) -> ProcessSample {
    ProcessSample(identity: ident(pid), ppid: ppid, name: name, appPID: app, appName: appName, bundleID: bundle,
                  isOwnedByCurrentUser: owned, isFrontmost: front, cpuPercent: cpu,
                  residentBytes: resident, footprintBytes: footprint)
}

let t0 = Date(timeIntervalSince1970: 2_000_000)

func snap(_ t: TimeInterval = 0, _ processes: [ProcessSample], pressure: PressureLevel = .normal,
          swapUsed: UInt64 = 0, swapOut: Double = 0, cpu: Double = 0.1, thermal: ThermalLevel = .nominal,
          diskAvailable: UInt64 = 200 * GB) -> SystemSnapshot {
    SystemSnapshot(
        timestamp: t0.addingTimeInterval(t),
        cpu: CPUSnapshot(totalUsage: cpu, thermal: thermal),
        memory: MemorySnapshot(total: 8 * GB, used: 6 * GB, pressure: pressure, swapTotal: max(swapUsed, 1) + GB,
                               swapUsed: swapUsed, swapOutRate: swapOut),
        disk: DiskSnapshot(total: 500 * GB, available: diskAvailable),
        processes: processes)
}

final class PolicyTests: XCTestCase {
    let policy = OptimizationPolicy(selfPID: 999)
    var settings = OptimizerSettings()          // balanced, 80 %, 30 s
    var state = PolicyState()

    @discardableResult
    func run(_ s: SystemSnapshot, policy p: OptimizationPolicy? = nil) -> PolicyDecision {
        (p ?? policy).decide(snapshot: s, settings: settings, state: &state)
    }

    /// Feeds the same process list at t = 0 and t = 31 and returns the second decision.
    func sustainedDecision(_ processes: [ProcessSample], pressure: PressureLevel = .normal) -> PolicyDecision {
        run(snap(0, processes, pressure: pressure))
        return run(snap(31, processes, pressure: pressure))
    }

    let front = proc(10, "Safari", app: 10, front: true, bundle: "com.apple.Safari", appName: "Safari")
    func hog(_ cpu: Double = 150) -> ProcessSample {
        proc(50, "Renderer", app: 40, cpu: cpu, bundle: "com.example.editor", appName: "Editor")
    }

    // MARK: Sustain + hysteresis

    func testThrottleOnlyAfterSustainedHog() {
        XCTAssertEqual(run(snap(0, [front, hog()])).actions, [])
        XCTAssertEqual(state.hogSince[ident(50)], t0)
        XCTAssertEqual(run(snap(29, [front, hog()])).actions, [])
        XCTAssertEqual(run(snap(30, [front, hog()])).actions, [.throttle(ident(50))])
        // The policy itself never records the throttle.
        XCTAssertTrue(state.throttled.isEmpty)
    }

    func testBelowThresholdNeverStartsClock() {
        XCTAssertEqual(sustainedDecision([front, hog(79)]).actions, [])
        XCTAssertNil(state.hogSince[ident(50)])
    }

    func testBriefDipWithinHysteresisBandKeepsClock() {
        run(snap(0, [front, hog(90)]))
        run(snap(10, [front, hog(61)]))          // >= 75 % of 80 = 60: still counted
        XCTAssertEqual(state.hogSince[ident(50)], t0)
        XCTAssertEqual(run(snap(30, [front, hog(90)])).actions, [.throttle(ident(50))])
    }

    func testRealDropResetsClock() {
        run(snap(0, [front, hog(90)]))
        run(snap(10, [front, hog(50)]))          // below the exit threshold
        XCTAssertNil(state.hogSince[ident(50)])
        run(snap(20, [front, hog(90)]))
        XCTAssertEqual(run(snap(40, [front, hog(90)])).actions, [])
        XCTAssertEqual(run(snap(50, [front, hog(90)])).actions, [.throttle(ident(50))])
    }

    func testHysteresisBandAloneDoesNotStartClock() {
        XCTAssertEqual(sustainedDecision([front, hog(70)]).actions, [])
    }

    // MARK: Exemptions

    func testFrontmostAppIsNeverThrottled() {
        let busyFront = proc(10, "Safari", app: 10, cpu: 300, front: true, bundle: "com.apple.Safari", appName: "Safari")
        XCTAssertEqual(sustainedDecision([busyFront]).actions, [])
        XCTAssertTrue(state.hogSince.isEmpty)
    }

    func testHelperOfFrontmostAppIsExempt() {
        // The helper is not flagged frontmost itself, only its app is.
        let helper = proc(11, "Safari Web Content", app: 10, cpu: 300, bundle: "com.apple.Safari", appName: "Safari")
        XCTAssertEqual(sustainedDecision([front, helper]).actions, [])
    }

    func testHelperExemptEvenIfAppSampleLacksFrontFlagButHelperHasIt() {
        let app = proc(10, "App", app: 10, cpu: 200, bundle: "com.example.a", appName: "App")
        let helper = proc(11, "App Helper", app: 10, cpu: 200, front: true, bundle: "com.example.a", appName: "App")
        XCTAssertEqual(sustainedDecision([app, helper]).actions, [])
    }

    func testClockStartsOnlyOnceAppLeavesTheFront() {
        let busyFront = proc(40, "Editor", app: 40, cpu: 200, front: true, bundle: "com.example.editor", appName: "Editor")
        run(snap(0, [busyFront]))
        run(snap(100, [busyFront]))
        let back = proc(40, "Editor", app: 40, cpu: 200, bundle: "com.example.editor", appName: "Editor")
        XCTAssertEqual(run(snap(101, [front, back])).actions, [])
        XCTAssertEqual(run(snap(131, [front, back])).actions, [.throttle(ident(40))])
    }

    func testProtectedNamesMatchNameAppNameAndBundleCaseInsensitively() {
        for protected in ["renderer", "EDITOR", "com.Example.Editor"] {
            state = PolicyState()
            settings.protectedNames = [protected]
            XCTAssertEqual(sustainedDecision([front, hog()]).actions, [], protected)
        }
        state = PolicyState()
        settings.protectedNames = ["something else"]
        XCTAssertEqual(sustainedDecision([front, hog()]).actions, [.throttle(ident(50))])
    }

    func testBuiltInProtectedProcesses() {
        let list = [
            proc(60, "Finder", app: 60, cpu: 300, bundle: "com.apple.finder", appName: "Finder"),
            proc(61, "WindowServer", cpu: 300),
            proc(62, "Dock", app: 62, cpu: 300, bundle: "com.apple.dock", appName: "Dock"),
            proc(63, "coreaudiod", cpu: 300),
            proc(64, "zoom.us", app: 64, cpu: 300, bundle: "us.zoom.xos", appName: "zoom.us"),
            proc(65, "CptHost", app: 64, cpu: 300, bundle: "us.zoom.xos", appName: "zoom.us"),
            proc(66, "ControlCenter", app: 66, cpu: 300, bundle: "com.apple.controlcenter"),
            proc(67, "loginwindow", cpu: 300), proc(68, "SystemUIServer", cpu: 300),
            proc(69, "OBS", app: 69, cpu: 300, bundle: "com.obsproject.obs-studio", appName: "OBS"),
        ]
        settings.mode = .aggressive
        let d = sustainedDecision([front] + list)
        XCTAssertEqual(d.actions, [])
        XCTAssertTrue(d.recommendations.allSatisfy { $0.action == nil })
    }

    func testUserOverrideIsRespected() {
        state.userOverrides = [ident(50)]
        let d = sustainedDecision([front, hog()])
        XCTAssertEqual(d.actions, [])
        XCTAssertFalse(d.recommendations.contains { $0.id == "cpu-hog-50" })
    }

    func testOtherUsersSelfAndPidOneAreNeverTouched() {
        settings.mode = .aggressive
        let list = [
            proc(70, "theirs", app: 70, cpu: 400, owned: false, bundle: "com.example.theirs"),
            proc(999, "PulseBar", app: 999, cpu: 400, bundle: "app.pulsebar"),
            proc(998, "PulseBar Helper", app: 999, cpu: 400, bundle: "app.pulsebar"),
            proc(1, "launchd", cpu: 400), proc(0, "kernel_task", cpu: 400),
        ]
        let d = sustainedDecision([front] + list)
        XCTAssertEqual(d.actions, [])
        XCTAssertTrue(d.recommendations.allSatisfy { $0.action == nil })
    }

    // MARK: Modes

    func testMonitorOnlyNeverActsButStillRecommends() {
        settings.mode = .monitorOnly
        state.throttled = [ident(10)]            // even a pending unthrottle is not emitted
        state.frozen = [ident(10)]
        let d = sustainedDecision([front, hog()], pressure: .critical)
        XCTAssertEqual(d.actions, [])
        XCTAssertTrue(d.recommendations.contains { $0.id == "cpu-hog-50" && $0.action == .throttle(ident(50)) })
        XCTAssertTrue(d.recommendations.contains { $0.id == "memory-pressure" })
    }

    func testAutoThrottleSwitchOff() {
        settings.autoThrottleCPU = false
        let d = sustainedDecision([front, hog()])
        XCTAssertEqual(d.actions, [])
        XCTAssertTrue(d.recommendations.contains { $0.id == "cpu-hog-50" })
    }

    func testCLIProcessIsRecommendedInBalancedAndThrottledInAggressive() {
        let build = proc(80, "swift-frontend", app: 0, cpu: 380)
        let d = sustainedDecision([front, build])
        XCTAssertEqual(d.actions, [])
        XCTAssertEqual(d.recommendations.first { $0.id == "cpu-hog-80" }?.action, .throttle(ident(80)))

        state = PolicyState()
        settings.mode = .aggressive
        let a = sustainedDecision([front, build])
        XCTAssertEqual(a.actions, [.throttle(ident(80))])
        XCTAssertFalse(a.recommendations.contains { $0.id == "cpu-hog-80" })
    }

    func testAggressiveUsesLowerThresholdAndShorterSustain() {
        settings.mode = .aggressive               // 60 %, 15 s
        run(snap(0, [front, hog(65)]))
        XCTAssertEqual(run(snap(14, [front, hog(65)])).actions, [])
        XCTAssertEqual(run(snap(15, [front, hog(65)])).actions, [.throttle(ident(50))])
    }

    func testTerminalHostedWorkIsNotAutoThrottledInBalanced() {
        let term = proc(90, "Terminal", app: 90, bundle: "com.apple.Terminal", appName: "Terminal")
        let build = proc(91, "clang", app: 90, cpu: 300, bundle: "com.apple.Terminal", appName: "Terminal", ppid: 90)
        XCTAssertEqual(sustainedDecision([front, term, build]).actions, [])
        state = PolicyState()
        settings.mode = .aggressive
        XCTAssertEqual(sustainedDecision([front, term, build]).actions, [.throttle(ident(91))])
    }

    func testDeveloperHostList() {
        let hosts = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
                     "com.github.wez.wezterm", "com.mitchellh.ghostty", "org.alacritty", "com.microsoft.VSCode",
                     "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode",
                     "com.jetbrains.intellij", "dev.zed.Zed", "com.sublimetext.4", "com.anthropic.claudefordesktop",
                     "com.example.Claude-Code"]
        for h in hosts { XCTAssertTrue(OptimizationPolicy.isDeveloperHost(bundleID: h), h) }
        for n in ["com.google.Chrome", "com.apple.Safari", "com.tinyspeck.slackmacgap", "", nil] as [String?] {
            XCTAssertFalse(OptimizationPolicy.isDeveloperHost(bundleID: n), n ?? "nil")
        }
    }

    func testEveryDeveloperHostGetsRecommendationNotThrottleInBalanced() {
        for bundle in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode",
                       "com.anthropic.claudefordesktop", "com.googlecode.iterm2"] {
            state = PolicyState()
            settings.mode = .balanced
            let host = proc(90, "Host", app: 90, bundle: bundle, appName: "Host")
            let build = proc(91, "swift-build", app: 90, cpu: 350, bundle: bundle, appName: "Host", ppid: 90)
            let d = sustainedDecision([front, host, build])
            XCTAssertEqual(d.actions, [], bundle)
            XCTAssertEqual(d.recommendations.first { $0.id == "cpu-hog-91" }?.action, .throttle(ident(91)), bundle)
        }
    }

    func testOtherUserProcessesAreNeverRankedEvenWithNumbers() {
        // The sampler reports them with zeros; even if it did not, they must not be ranked or targeted.
        settings.mode = .monitorOnly
        let foreign = proc(70, "rootd", app: 0, cpu: 900, owned: false, resident: 0, footprint: 6 * GB)
        let d = sustainedDecision([front, foreign], pressure: .critical)
        XCTAssertNil(state.hogSince[ident(70)])
        XCTAssertFalse(d.recommendations.contains { $0.id.hasPrefix("cpu-hog") || $0.id.hasPrefix("swap-heavy") })
        XCTAssertNil(d.recommendations.first { $0.id == "memory-pressure" }?.action)
    }

    func testFirstSampleWithZeroCPUDoesNotStartClock() {
        run(snap(0, [front, hog(0)]))
        XCTAssertNil(state.hogSince[ident(50)])
        run(snap(2, [front, hog(200)]))
        XCTAssertEqual(run(snap(31, [front, hog(200)])).actions, [])       // only 29 s since it was first seen busy
        XCTAssertEqual(run(snap(32, [front, hog(200)])).actions, [.throttle(ident(50))])
    }

    func testDescendantOfFrontmostAppIsExemptEvenInAggressive() {
        settings.mode = .aggressive
        let term = proc(90, "Terminal", app: 90, front: true, bundle: "com.apple.Terminal", appName: "Terminal")
        let shell = proc(91, "zsh", app: 0, ppid: 90)
        let build = proc(92, "cc", app: 0, cpu: 300, ppid: 91)
        XCTAssertEqual(sustainedDecision([term, shell, build]).actions, [])
    }

    // MARK: Unthrottle

    func testUnthrottleWhenAppBecomesFrontmostAndNoDuplicateThrottle() {
        state.throttled = [ident(50)]
        // Still a background hog: already throttled, so nothing new.
        XCTAssertEqual(sustainedDecision([front, hog()]).actions, [])
        // Its app comes to the front (helper itself carries no flag).
        let app = proc(40, "Editor", app: 40, front: true, bundle: "com.example.editor", appName: "Editor")
        XCTAssertEqual(run(snap(40, [app, hog()])).actions, [.unthrottle(ident(50))])
    }

    func testUnthrottleWhenUserProtectsIt() {
        state.throttled = [ident(50)]
        settings.protectedNames = ["Editor"]
        XCTAssertEqual(run(snap(0, [front, hog()])).actions, [.unthrottle(ident(50))])
    }

    func testThrottledButVanishedProcessProducesNoAction() {
        state.throttled = [ident(50)]
        XCTAssertEqual(run(snap(0, [front])).actions, [])
    }

    // MARK: Pruning

    func testPrunesHogClockAndOverridesOfDeadProcesses() {
        run(snap(0, [front, hog()]))
        state.userOverrides = [ident(77), ident(10)]
        run(snap(2, [front]))
        XCTAssertTrue(state.hogSince.isEmpty)
        XCTAssertEqual(state.userOverrides, [ident(10)])
    }

    func testEmptySnapshotDoesNotWipeState() {
        run(snap(0, [front, hog()]))
        state.userOverrides = [ident(50)]
        run(snap(2, []))
        XCTAssertEqual(state.hogSince[ident(50)], t0)
        XCTAssertEqual(state.userOverrides, [ident(50)])
    }

    // MARK: Optimize Now

    func testAggressiveOverrideActsImmediatelyWithLowerThreshold() {
        var p = policy
        p.aggressiveOverride = true
        XCTAssertEqual(run(snap(0, [front, hog(45)]), policy: p).actions, [.throttle(ident(50))])   // 40 %
        state = PolicyState()
        XCTAssertEqual(run(snap(0, [front, hog(35)]), policy: p).actions, [])
    }

    func testAggressiveOverrideWorksInMonitorOnlyButKeepsSafetyRules() {
        var p = policy
        p.aggressiveOverride = true
        settings.mode = .monitorOnly
        settings.autoThrottleCPU = false
        settings.freezableBundleIDs = ["com.example.editor"]
        let cli = proc(80, "make", app: 0, cpu: 300)
        let busyFront = proc(10, "Safari", app: 10, cpu: 300, front: true, bundle: "com.apple.Safari")
        let finder = proc(60, "Finder", app: 60, cpu: 300, bundle: "com.apple.finder")
        let d = run(snap(0, [busyFront, hog(), cli, finder], pressure: .critical), policy: p)
        XCTAssertEqual(d.actions, [.throttle(ident(50))])       // no CLI, no front, no Finder, no freeze
    }

    // MARK: Freeze / thaw

    var slack: [ProcessSample] {
        [proc(21, "Slack Helper", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack"),
         proc(20, "Slack", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")]
    }

    func testFreezeOnlyInAggressiveUnderPressureForListedBackgroundApps() {
        settings.freezableBundleIDs = ["com.tinyspeck.SlackMacGap"]
        let other = proc(30, "Notes", app: 30, bundle: "com.apple.Notes", appName: "Notes")

        settings.mode = .balanced
        XCTAssertEqual(run(snap(0, [front, other] + slack, pressure: .critical)).actions, [])
        settings.mode = .aggressive
        XCTAssertEqual(run(snap(0, [front, other] + slack, pressure: .normal)).actions, [])
        // App first, then helper; nothing else.
        XCTAssertEqual(run(snap(0, [front, other] + slack, pressure: .warning)).actions, [.freeze(ident(20)), .freeze(ident(21))])
        XCTAssertEqual(run(snap(0, [front, other] + slack, pressure: .critical)).actions, [.freeze(ident(20)), .freeze(ident(21))])
    }

    func testFreezeSkipsFrontmostOverriddenAlreadyFrozenAndProtected() {
        settings.mode = .aggressive
        settings.freezableBundleIDs = ["com.tinyspeck.slackmacgap", "com.apple.Safari", "us.zoom.xos"]
        let zoom = proc(64, "zoom.us", app: 64, bundle: "us.zoom.xos", appName: "zoom.us")
        // Safari is frontmost, zoom is built-in protected.
        state.frozen = [ident(20)]
        state.userOverrides = [ident(21)]
        XCTAssertEqual(run(snap(0, [front, zoom] + slack, pressure: .warning)).actions, [])
        // Front flag only on the app: the helper is still exempt.
        state = PolicyState()
        let frontSlack = [proc(20, "Slack", app: 20, front: true, bundle: "com.tinyspeck.slackmacgap", appName: "Slack"), slack[0]]
        XCTAssertEqual(run(snap(0, frontSlack, pressure: .critical)).actions, [])
        settings.protectedNames = ["Slack"]
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .critical)).actions, [])
    }

    func testThawRules() {
        settings.mode = .aggressive
        settings.freezableBundleIDs = ["com.tinyspeck.slackmacgap"]
        let both: [OptimizationAction] = [.thaw(ident(20)), .thaw(ident(21))]
        func fresh() { state = PolicyState(); state.frozen = [ident(20), ident(21)] }

        fresh()   // still background + pressure: stays frozen
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .warning)).actions, [])
        fresh()   // pressure back to normal
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .normal)).actions, both)
        fresh()   // app activated (flag on the app only)
        let frontSlack = [proc(20, "Slack", app: 20, front: true, bundle: "com.tinyspeck.slackmacgap", appName: "Slack"), slack[0]]
        XCTAssertEqual(run(snap(0, frontSlack, pressure: .critical)).actions, both)
        fresh()   // bundle id removed from the list
        settings.freezableBundleIDs = []
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .critical)).actions, both)
        fresh()   // mode no longer aggressive
        settings.freezableBundleIDs = ["com.tinyspeck.slackmacgap"]
        settings.mode = .balanced
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .critical)).actions, both)
        fresh()   // user protected it
        settings.mode = .aggressive
        settings.protectedNames = ["slack"]
        XCTAssertEqual(run(snap(0, [front] + slack, pressure: .critical)).actions, both)
    }

    func testFrozenProcessIsNotThrottledOrRefrozen() {
        settings.mode = .aggressive
        settings.freezableBundleIDs = ["com.example.editor"]
        state.frozen = [ident(50)]
        let d = sustainedDecision([front, hog()], pressure: .warning)
        XCTAssertEqual(d.actions, [])
    }

    // MARK: Recommendations

    /// The user's machine: 8 GB RAM, 14 GB of swap, pressure "normal".
    func userMachine(pressure: PressureLevel = .normal) -> SystemSnapshot {
        snap(0, [
            front,
            proc(11, "Safari Web Content", app: 10, bundle: "com.apple.Safari", appName: "Safari", resident: 200 * MB, footprint: 5 * GB),
            proc(100, "Google Chrome", app: 100, bundle: "com.google.Chrome", appName: "Google Chrome", resident: 300 * MB, footprint: 1 * GB),
            proc(101, "Google Chrome Helper", app: 100, bundle: "com.google.Chrome", appName: "Google Chrome", resident: 200 * MB, footprint: 3 * GB),
            proc(200, "Slack", app: 200, bundle: "com.tinyspeck.slackmacgap", appName: "Slack", resident: 100 * MB, footprint: 1200 * MB),
            proc(300, "Notes", app: 300, bundle: "com.apple.Notes", appName: "Notes", resident: 80 * MB, footprint: 200 * MB),
            proc(400, "Finder", app: 400, bundle: "com.apple.finder", appName: "Finder", resident: 50 * MB, footprint: 2 * GB),
            proc(500, "TheirApp", app: 500, owned: false, bundle: "com.example.theirs", appName: "TheirApp", resident: 0, footprint: 4 * GB),
            proc(600, "postgres", app: 0, resident: 10 * MB, footprint: 3 * GB),
        ], pressure: pressure, swapUsed: 14 * GB)
    }

    func testSwapHeavyRecommendationsOnUsersMachine() {
        let d = run(userMachine())
        XCTAssertEqual(d.actions, [])
        XCTAssertEqual(d.recommendations.map(\.id), ["swap-heavy-100", "swap-heavy-200"])   // most swapped first
        let chrome = d.recommendations[0]
        XCTAssertEqual(chrome.action, .quitApp(ident(100), relaunch: true))               // the app, not the helper
        XCTAssertEqual(chrome.severity, .warning)                                          // swap > RAM
        XCTAssertNotNil(chrome.actionTitle)
        XCTAssertTrue(chrome.title.contains("Google Chrome"))
        // Stable across samples.
        XCTAssertEqual(run(userMachine()).recommendations, d.recommendations)
    }

    func testNoSwapRecommendationsWhenSwapIsLightAndPressureNormal() {
        var s = userMachine()
        s.memory.swapUsed = 500 * MB
        XCTAssertEqual(run(s).recommendations, [])
    }

    func testGenericSwapRecommendationWhenNoAppStandsOut() {
        let d = run(snap(0, [front], swapUsed: 14 * GB))
        XCTAssertEqual(d.recommendations.map(\.id), ["swap-high"])
        XCTAssertNil(d.recommendations[0].action)
        XCTAssertEqual(d.recommendations[0].severity, .warning)
        XCTAssertEqual(run(snap(0, [front], swapUsed: 3 * GB)).recommendations.first?.severity, .info)
    }

    func testPressureRecommendationTargetsTopBackgroundAppAndSortsFirst() {
        var s = userMachine(pressure: .critical)
        s.memory.swapOutRate = Double(8 * MB)
        s.cpu.thermal = .serious
        s.disk.available = 20 * GB                      // 4 % < 10 %
        let d = run(s)
        XCTAssertEqual(d.recommendations.map(\.id),
                       ["memory-pressure", "low-disk", "swap-thrash", "swap-heavy-200", "thermal"])
        XCTAssertEqual(d.recommendations[0].severity, .critical)
        XCTAssertEqual(d.recommendations[0].action, .quitApp(ident(100), relaunch: true))   // Chrome: 4 GB total
        XCTAssertEqual(d.recommendations[1].severity, .critical)                             // < half the threshold
        let severities = d.recommendations.map(\.severity)
        XCTAssertEqual(severities, severities.sorted(by: >))
    }

    func testRecommendationActionsNeverTargetProtectedFrontmostOrForeignProcesses() {
        settings.mode = .monitorOnly
        var processes = userMachine(pressure: .critical).processes
        processes.append(proc(700, "theirs-cpu", app: 0, cpu: 500, owned: false))
        processes.append(proc(701, "WindowServer", app: 0, cpu: 500))
        processes.append(proc(702, "ffmpeg", app: 0, cpu: 500))
        run(snap(0, processes, pressure: .critical, swapUsed: 14 * GB))
        let d = run(snap(60, processes, pressure: .critical, swapUsed: 14 * GB))
        let forbidden: Set<Int32> = [10, 11, 400, 500, 600, 700, 701, 999, 1]
        XCTAssertFalse(d.recommendations.isEmpty)
        for r in d.recommendations {
            switch r.action {
            case .quitApp(let id, let relaunch):
                XCTAssertFalse(forbidden.contains(id.pid), r.id)
                XCTAssertTrue(relaunch)
            case .throttle(let id):
                XCTAssertEqual(id.pid, 702)
            case .none:
                break
            default:
                XCTFail("unexpected action in \(r.id): \(String(describing: r.action))")
            }
        }
        XCTAssertTrue(d.recommendations.contains { $0.id == "cpu-hog-702" })
    }

    func testUserProtectedAppIsNotRecommendedForQuit() {
        settings.protectedNames = ["com.google.chrome"]
        XCTAssertEqual(run(userMachine()).recommendations.map(\.id), ["swap-heavy-200"])
    }

    func testRecommendationsAreCappedAndUnique() {
        settings.mode = .monitorOnly
        var processes = userMachine().processes
        for i in 0..<6 {
            let pid = Int32(1000 + i * 10)
            processes.append(proc(pid, "App\(i)", app: pid, cpu: 200, bundle: "com.example.app\(i)", appName: "App\(i)",
                                  resident: 10 * MB, footprint: 2 * GB))
        }
        func s(_ t: TimeInterval) -> SystemSnapshot {
            var x = snap(t, processes, pressure: .critical, swapUsed: 14 * GB, swapOut: Double(50 * MB), thermal: .critical,
                         diskAvailable: 5 * GB)
            x.cpu.totalUsage = 1
            return x
        }
        run(s(0))
        let d = run(s(60))
        XCTAssertEqual(d.recommendations.count, 6)
        XCTAssertEqual(Set(d.recommendations.map(\.id)).count, 6)
        XCTAssertEqual(d.recommendations.map(\.severity), d.recommendations.map(\.severity).sorted(by: >))
        XCTAssertEqual(d.healthScore, 0)
    }

    func testLowDiskAndThermalThresholds() {
        XCTAssertEqual(run(snap(0, [front], diskAvailable: 51 * GB)).recommendations, [])
        let low = run(snap(0, [front], diskAvailable: 40 * GB)).recommendations
        XCTAssertEqual(low.map(\.id), ["low-disk"])
        XCTAssertEqual(low[0].severity, .warning)
        XCTAssertEqual(run(snap(0, [front], thermal: .fair)).recommendations, [])
        XCTAssertEqual(run(snap(0, [front], thermal: .serious)).recommendations.map(\.severity), [.warning])
        XCTAssertEqual(run(snap(0, [front], thermal: .critical)).recommendations.map(\.severity), [.critical])
        XCTAssertEqual(run(snap(0, [front], swapOut: Double(4 * MB))).recommendations, [])
        XCTAssertEqual(run(snap(0, [front], swapOut: Double(40 * MB))).recommendations.map(\.id), ["swap-thrash"])
    }

    // MARK: Health score

    func testHealthScoreBounds() {
        XCTAssertEqual(OptimizationPolicy.healthScore(for: snap(0, [])), 100)
        XCTAssertEqual(OptimizationPolicy.healthScore(for: SystemSnapshot()), 100)      // all zeros: no crash, no penalty
        let worst = snap(0, [], pressure: .critical, swapUsed: 40 * GB, swapOut: 1e9, cpu: 1, thermal: .critical, diskAvailable: 0)
        XCTAssertEqual(OptimizationPolicy.healthScore(for: worst), 0)
    }

    func testHealthScoreForUsersMachineIsDegradedButNotZero() {
        let score = run(userMachine()).healthScore
        XCTAssertEqual(score, 70)
        XCTAssertEqual(OptimizationPolicy.healthScore(for: userMachine(pressure: .warning)), 45)
    }

    func testHealthScoreIsMonotonic() {
        func score(_ edit: (inout SystemSnapshot) -> Void) -> Int {
            var s = snap(0, [], swapUsed: 2 * GB, cpu: 0.6, diskAvailable: 60 * GB)
            edit(&s)
            return OptimizationPolicy.healthScore(for: s)
        }
        func assertNonIncreasing(_ values: [Int], strictlyOverall: Bool = true, _ what: String) {
            for (a, b) in zip(values, values.dropFirst()) { XCTAssertGreaterThanOrEqual(a, b, what) }
            if strictlyOverall { XCTAssertGreaterThan(values.first!, values.last!, what) }
        }
        assertNonIncreasing([PressureLevel.normal, .warning, .critical].map { p in score { $0.memory.pressure = p } }, "pressure")
        assertNonIncreasing([0, 1, 2, 4, 8, 12, 16, 32].map { g in score { $0.memory.swapUsed = UInt64(g) * GB } }, "swap")
        assertNonIncreasing([0, 1, 5, 10, 20, 100].map { r in score { $0.memory.swapOutRate = Double(r) * 1e6 } }, "swap out")
        assertNonIncreasing([0, 0.3, 0.6, 0.8, 1].map { c in score { $0.cpu.totalUsage = c } }, "cpu")
        assertNonIncreasing([ThermalLevel.nominal, .fair, .serious, .critical].map { t in score { $0.cpu.thermal = t } }, "thermal")
        assertNonIncreasing([400, 100, 60, 40, 20, 0].map { g in score { $0.disk.available = UInt64(g) * GB } }, "disk")
    }
}
