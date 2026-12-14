import XCTest
import Darwin
import OptimizerCore
@testable import OptimizerEngine

final class FakeMetrics: MetricsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _next: () -> SystemSnapshot
    private var _count = 0
    init(_ next: @escaping () -> SystemSnapshot = { SystemSnapshot() }) { _next = next }
    var next: () -> SystemSnapshot {
        get { lock.lock(); defer { lock.unlock() }; return _next }
        set { lock.lock(); _next = newValue; lock.unlock() }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func sample() -> SystemSnapshot {
        lock.lock(); _count += 1; let f = _next; lock.unlock()
        return f()
    }
}

final class FakeExecutor: ActionExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _actions: [OptimizationAction] = []
    private var _failing: Set<Int32> = []
    var actions: [OptimizationAction] { lock.lock(); defer { lock.unlock() }; return _actions }
    var failingPIDs: Set<Int32> {
        get { lock.lock(); defer { lock.unlock() }; return _failing }
        set { lock.lock(); _failing = newValue; lock.unlock() }
    }
    func reset() { lock.lock(); _actions = []; lock.unlock() }
    func execute(_ action: OptimizationAction) async -> ActionResult {
        lock.lock(); defer { lock.unlock() }
        _actions.append(action)
        var pid: Int32 = -1
        switch action {
        case .throttle(let i), .unthrottle(let i), .freeze(let i), .thaw(let i), .quitApp(let i, _), .terminate(let i, _): pid = i.pid
        case .purgeFileCache: break
        }
        let ok = !_failing.contains(pid)
        return ActionResult(action: action, success: ok, message: ok ? "done" : "nope")
    }
}

final class FakeCleaner: StorageCleaning, @unchecked Sendable {
    private let lock = NSLock()
    var items: [CleanableItem] = []
    private var _cleaned: [[CleanableItem]] = []
    private var _scans = 0
    var cleaned: [[CleanableItem]] { lock.lock(); defer { lock.unlock() }; return _cleaned }
    var scans: Int { lock.lock(); defer { lock.unlock() }; return _scans }
    func scan() async -> [CleanableItem] { lock.lock(); _scans += 1; lock.unlock(); return items }
    func clean(_ items: [CleanableItem]) async -> CleanResult {
        lock.lock(); _cleaned.append(items); lock.unlock()
        return CleanResult(freedBytes: items.reduce(0) { $0 + $1.sizeBytes }, removedCount: items.count)
    }
}

final class MemoryStore: SettingsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: OptimizerSettings
    private var _saves = 0
    init(_ initial: OptimizerSettings = OptimizerSettings()) { value = initial }
    var saves: Int { lock.lock(); defer { lock.unlock() }; return _saves }
    func load() -> OptimizerSettings { lock.lock(); defer { lock.unlock() }; return value }
    func save(_ settings: OptimizerSettings) { lock.lock(); value = settings; _saves += 1; lock.unlock() }
}

final class EngineTests: XCTestCase {
    var dir: URL!
    var metrics: FakeMetrics!
    var executor: FakeExecutor!
    var cleaner: FakeCleaner!
    var store: MemoryStore!
    var journal: InterventionJournal!
    var alive: Set<ProcessIdentity> = []
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var engines: [OptimizerEngine] = []

    override func setUp() {
        dir = makeTempDir("PulseBarEngine")
        metrics = FakeMetrics()
        executor = FakeExecutor()
        cleaner = FakeCleaner()
        var s = OptimizerSettings()
        s.sampleInterval = 0.05
        s.cpuHogSustainSeconds = 0
        store = MemoryStore(s)
        journal = InterventionJournal(fileURL: dir.appendingPathComponent("interventions.json"))
        alive = []
    }

    override func tearDown() {
        engines.forEach { $0.stop() }
        engines = []
        try? FileManager.default.removeItem(at: dir)
    }

    func makeEngine(executor custom: ActionExecuting? = nil, minInterval: TimeInterval = 0.02) -> OptimizerEngine {
        var env = OptimizerEngine.Environment()
        env.isAlive = { [unowned self] in self.alive.contains($0) }
        env.now = { [unowned self] in self.clock }
        env.minInterval = minInterval
        let e = OptimizerEngine(metrics: metrics, policy: OptimizationPolicy(selfPID: 999), executor: custom ?? executor,
                                cleaner: cleaner, store: store, journal: journal, environment: env)
        engines.append(e)
        return e
    }

    let front = proc(10, "Safari", app: 10, front: true, bundle: "com.apple.Safari", appName: "Safari")
    let hog = proc(50, "Editor", app: 50, cpu: 300, bundle: "com.example.editor", appName: "Editor")

    /// Starts the engine and waits until `condition` holds for a state delivered on the main queue.
    @discardableResult
    func waitForState(_ engine: OptimizerEngine, timeout: TimeInterval = 5, _ condition: @escaping (EngineState) -> Bool) -> EngineState? {
        var matched: EngineState?
        let ok = waitUntil(timeout) {
            let s = engine.state
            if condition(s) { matched = s; return true }
            return false
        }
        XCTAssertTrue(ok, "state condition not reached")
        return matched
    }

    // MARK: Ticking + delivery

    func testTickDeliversStateOnMainQueue() {
        metrics.next = { snap(0, [self.front], swapUsed: 14 * GB, cpu: 0.4) }
        let engine = makeEngine()
        let delivered = expectation(description: "state on main")
        delivered.assertForOverFulfill = false
        var received: EngineState?
        engine.onStateChange = { state in
            XCTAssertTrue(Thread.isMainThread)
            received = state
            delivered.fulfill()
        }
        engine.start()
        wait(for: [delivered], timeout: 5)
        XCTAssertEqual(received?.snapshot.processes.map(\.pid), [10])
        XCTAssertEqual(received?.healthScore, 70)
        XCTAssertEqual(received?.history.cpu.first, 0.4)
        XCTAssertEqual(received?.recommendations.map(\.id), ["swap-high"])
        XCTAssertEqual(engine.state.healthScore, 70)
    }

    func testHistoryIsCappedAt120OldestFirst() {
        var n = 0.0
        metrics.next = { n += 1; return snap(0, [], cpu: min(1, n / 1000)) }
        let engine = makeEngine(minInterval: 0.001)
        engine.settings.sampleInterval = 0.001
        engine.start()
        XCTAssertTrue(waitUntil(20) { self.metrics.count >= 140 })
        engine.stop()
        let h = engine.state.history
        XCTAssertEqual(h.cpu.count, 120)
        XCTAssertEqual(h.memory.count, 120)
        XCTAssertEqual(h.swap.count, 120)
        XCTAssertEqual(h.cpu, h.cpu.sorted())
        XCTAssertGreaterThan(h.cpu.first!, 0.015)       // the oldest samples were dropped
    }

    func testAutomaticThrottleIsAppliedRecordedAndJournaled() {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        let state = waitForState(engine) { $0.throttled == [ident(50)] }
        XCTAssertEqual(executor.actions, [.throttle(ident(50))])
        XCTAssertEqual(state?.activity.first?.title, "Throttled Editor")
        XCTAssertEqual(state?.activity.first?.automatic, true)
        XCTAssertEqual(state?.activity.first?.success, true)
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().throttled, [ident(50)])
        // More ticks do not throttle it again.
        let before = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= before + 3 })
        XCTAssertEqual(executor.actions, [.throttle(ident(50))])
    }

    func testUnthrottlesWhenAppComesToFront() {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.throttled == [ident(50)] }
        let nowFront = proc(50, "Editor", app: 50, cpu: 300, front: true, bundle: "com.example.editor", appName: "Editor")
        metrics.next = { snap(0, [nowFront]) }
        let state = waitForState(engine) { $0.throttled.isEmpty }
        XCTAssertEqual(executor.actions, [.throttle(ident(50)), .unthrottle(ident(50))])
        XCTAssertEqual(state?.activity.first?.title, "Restored Editor")
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().throttled, [])
    }

    func testFailedAutomaticActionIsLoggedOnceAndNotRetriedEveryTick() {
        executor.failingPIDs = [50]
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { self.metrics.count >= 5 })
        XCTAssertEqual(executor.actions, [.throttle(ident(50))])
        XCTAssertTrue(engine.state.throttled.isEmpty)
        XCTAssertEqual(engine.state.activity.map(\.title), ["Couldn't throttle Editor"])
        XCTAssertEqual(engine.state.activity.first?.success, false)
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().throttled, [])
    }

    func testDeadProcessesArePrunedFromSetsAndJournal() {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.throttled == [ident(50)] }
        // Missing from one snapshot but still alive according to the kernel: kept.
        alive = [ident(50)]
        metrics.next = { snap(0, [self.front]) }
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 3 })
        XCTAssertEqual(engine.state.throttled, [ident(50)])
        // Really gone: forgotten without touching the pid again.
        alive = []
        waitForState(engine) { $0.throttled.isEmpty }
        XCTAssertEqual(executor.actions, [.throttle(ident(50))])
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().throttled, [])
    }

    func testActivityIsNewestFirstAndCappedAt200() async {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        for _ in 0..<105 {
            await engine.perform(.throttle(ident(50)))
            await engine.perform(.unthrottle(ident(50)))
        }
        let activity = engine.state.activity
        XCTAssertEqual(activity.count, 200)
        XCTAssertTrue(activity[0].title.hasPrefix("Restored"))
        XCTAssertTrue(activity[1].title.hasPrefix("Throttled"))
        XCTAssertTrue(activity.allSatisfy { !$0.automatic })
    }

    // MARK: Stop / restore

    func testStopRestoresEverythingSynchronouslyAndStopsTicking() async {
        var s = store.load()
        s.mode = .aggressive
        s.freezableBundleIDs = ["com.tinyspeck.slackmacgap"]
        store.save(s)
        let slack = proc(20, "Slack", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        let helper = proc(21, "Slack Helper", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        metrics.next = { snap(0, [self.front, self.hog, slack, helper], pressure: .warning) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.throttled == [ident(50)] && $0.frozen == [ident(20), ident(21)] }
        XCTAssertEqual(Set(InterventionJournal(fileURL: journal.fileURL).load().frozen), [ident(20), ident(21)])
        executor.reset()

        engine.stop()                                  // from the main thread, like applicationWillTerminate
        XCTAssertEqual(Set(executor.actions.map { "\($0)" }),
                       Set([OptimizationAction.thaw(ident(20)), .thaw(ident(21)), .unthrottle(ident(50))].map { "\($0)" }))
        XCTAssertTrue(engine.state.throttled.isEmpty)
        XCTAssertTrue(engine.state.frozen.isEmpty)
        let persisted = InterventionJournal(fileURL: journal.fileURL).load()
        XCTAssertEqual(persisted.frozen, [])
        XCTAssertEqual(persisted.throttled, [])
        XCTAssertNil(engine.currentTimerInterval)
        let count = metrics.count
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(metrics.count, count)
        engine.stop()                                  // idempotent
    }

    func testFreezeIsRefusedWhenJournalCannotBeWritten() async throws {
        let blocker = dir.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        journal = InterventionJournal(fileURL: blocker.appendingPathComponent("j.json"))
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        _ = await engine.optimizeNow()                 // loads a snapshot
        executor.reset()
        let r = await engine.perform(.freeze(ident(50)))
        XCTAssertFalse(r.success)
        XCTAssertEqual(executor.actions, [])           // SIGSTOP was never sent
        XCTAssertTrue(engine.state.frozen.isEmpty)
    }

    func testSwitchingToMonitorOnlyRestoresEverything() {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.throttled == [ident(50)] }
        engine.settings.mode = .monitorOnly
        waitForState(engine) { $0.throttled.isEmpty }
        XCTAssertEqual(executor.actions, [.throttle(ident(50)), .unthrottle(ident(50))])
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 3 })
        XCTAssertEqual(executor.actions.count, 2)      // and nothing new is done in monitor-only
    }

    // MARK: Manual actions

    func testManualUnthrottleBecomesUserOverrideAndManualThrottleClearsIt() async {
        metrics.next = { snap(0, [self.front, self.hog]) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.throttled == [ident(50)] }

        let r = await engine.perform(.unthrottle(ident(50)))
        XCTAssertTrue(r.success)
        XCTAssertTrue(engine.state.throttled.isEmpty)
        XCTAssertEqual(engine.state.activity.first?.automatic, false)
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 4 })
        XCTAssertEqual(executor.actions, [.throttle(ident(50)), .unthrottle(ident(50))], "policy must not re-throttle an override")

        await engine.perform(.throttle(ident(50)))
        XCTAssertEqual(engine.state.throttled, [ident(50)])
        await engine.restoreAll()
        XCTAssertTrue(engine.state.throttled.isEmpty)
        let c2 = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c2 + 4 })
        XCTAssertTrue(engine.state.throttled.isEmpty, "restoreAll must stick")
    }

    func testManualFreezeCoversWholeAppAndThawsOnActivation() async {
        let app = proc(20, "Slack", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        let helper = proc(21, "Slack Helper", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        metrics.next = { snap(0, [self.front, app, helper]) }
        let engine = makeEngine()
        engine.start()
        waitForState(engine) { $0.snapshot.processes.count == 3 }

        let r = await engine.perform(.freeze(ident(20)))
        XCTAssertTrue(r.success)
        XCTAssertEqual(engine.state.frozen, [ident(20), ident(21)])
        XCTAssertEqual(executor.actions, [.freeze(ident(20)), .freeze(ident(21))])
        // Balanced mode + normal pressure: the policy wants to thaw, but a manual freeze is respected…
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 4 })
        XCTAssertEqual(engine.state.frozen, [ident(20), ident(21)])
        // …until the app is brought to the front.
        var frontApp = app; frontApp.isFrontmost = true
        var frontHelper = helper; frontHelper.isFrontmost = true
        metrics.next = { snap(0, [frontApp, frontHelper]) }
        waitForState(engine) { $0.frozen.isEmpty }
        XCTAssertEqual(Array(executor.actions.suffix(2)), [.thaw(ident(20)), .thaw(ident(21))])
    }

    func testManualThawThawsWholeAppAndQuitThawsFirst() async {
        let app = proc(20, "Slack", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        let helper = proc(21, "Slack Helper", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
        metrics.next = { snap(0, [self.front, app, helper]) }
        let engine = makeEngine()
        _ = await engine.optimizeNow()
        await engine.perform(.freeze(ident(20)))
        await engine.perform(.thaw(ident(20)))
        XCTAssertTrue(engine.state.frozen.isEmpty)
        XCTAssertEqual(Array(executor.actions.suffix(2)), [.thaw(ident(20)), .thaw(ident(21))])

        await engine.perform(.freeze(ident(20)))
        executor.reset()
        let r = await engine.perform(.quitApp(ident(20), relaunch: true))
        XCTAssertTrue(r.success)
        XCTAssertEqual(executor.actions, [.thaw(ident(20)), .thaw(ident(21)), .quitApp(ident(20), relaunch: true)])
        XCTAssertEqual(engine.state.activity.first?.title, "Quit & reopened Slack")
    }

    func testOptimizeNowThrottlesImmediatelyButNeverFreezes() async {
        var s = store.load()
        s.cpuHogSustainSeconds = 600
        s.mode = .aggressive
        s.freezableBundleIDs = ["com.example.editor"]
        store.save(s)
        metrics.next = { snap(0, [self.front, self.hog], pressure: .critical) }
        let engine = makeEngine()
        let results = await engine.optimizeNow()
        XCTAssertEqual(results.map(\.action), [.throttle(ident(50))])
        XCTAssertEqual(executor.actions, [.throttle(ident(50))])
        XCTAssertEqual(engine.state.throttled, [ident(50)])
        XCTAssertTrue(engine.state.frozen.isEmpty)
        XCTAssertEqual(engine.state.activity.first?.automatic, false)
        let again = await engine.optimizeNow()
        XCTAssertEqual(again, [])
    }

    // MARK: Settings

    func testSettingsPersistAndIntervalChangeAppliesLive() {
        let engine = makeEngine()
        XCTAssertEqual(engine.settings.sampleInterval, 0.05)
        engine.start()
        XCTAssertTrue(waitUntil { engine.currentTimerInterval == 0.05 })
        engine.settings.sampleInterval = 0.2
        XCTAssertEqual(store.load().sampleInterval, 0.2)
        XCTAssertEqual(store.saves, 1)
        XCTAssertTrue(waitUntil { engine.currentTimerInterval == 0.2 })
        // And it really ticks at the new rate.
        engine.settings.sampleInterval = 0.02
        XCTAssertTrue(waitUntil { engine.currentTimerInterval == 0.02 })
        let c = metrics.count
        XCTAssertTrue(waitUntil(3) { self.metrics.count >= c + 20 })
    }

    func testIntervalIsClamped() {
        let engine = makeEngine(minInterval: 1)
        engine.start()
        XCTAssertTrue(waitUntil { engine.currentTimerInterval == 1 })     // 0.05 -> 1
        engine.settings.sampleInterval = 500
        XCTAssertTrue(waitUntil { engine.currentTimerInterval == 30 })
    }

    func testEngineDoesNotLeakWhileRunning() {
        weak var weakEngine: OptimizerEngine?
        autoreleasepool {
            let engine = makeEngine()
            engine.start()
            XCTAssertTrue(waitUntil { self.metrics.count >= 2 })
            weakEngine = engine
            engines.removeAll()
        }
        XCTAssertTrue(waitUntil { weakEngine == nil }, "the timer must not retain the engine")
        let c = metrics.count
        XCTAssertFalse(waitUntil(0.3) { self.metrics.count > c + 1 })
    }

    // MARK: Auto-clean

    func testAutoCleanRunsAtMostOncePerDayAndOnlyWhenEnabled() {
        let old = clock.addingTimeInterval(-30 * 86_400)
        cleaner.items = [
            CleanableItem(category: .appCaches, displayName: "old", url: URL(fileURLWithPath: "/h/Library/Caches/old"),
                          sizeBytes: 5 * MB, lastModified: old, inUse: false),
            CleanableItem(category: .appCaches, displayName: "busy", url: URL(fileURLWithPath: "/h/Library/Caches/busy"),
                          sizeBytes: 5 * MB, lastModified: old, inUse: true),
            CleanableItem(category: .trash, displayName: "Trash", url: URL(fileURLWithPath: "/h/.Trash"),
                          sizeBytes: 5 * MB, lastModified: old, inUse: false),
        ]
        metrics.next = { snap(0, [self.front], diskAvailable: 10 * GB) }      // low disk
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { self.metrics.count >= 4 })
        XCTAssertEqual(cleaner.scans, 0, "off by default")

        engine.settings.autoCleanCaches = true
        waitForState(engine) { $0.activity.first?.title.hasPrefix("Cleaned") == true }
        XCTAssertEqual(cleaner.cleaned.map { $0.map(\.displayName) }, [["old"]])
        XCTAssertEqual(engine.state.activity.first?.automatic, true)
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().lastAutoClean, clock)

        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 5 })
        XCTAssertEqual(cleaner.scans, 1)

        clock = clock.addingTimeInterval(25 * 3600)
        XCTAssertTrue(waitUntil { self.cleaner.scans == 2 })
    }

    func testAutoCleanNeverRunsWhenDiskIsNotLow() {
        metrics.next = { snap(0, [self.front]) }
        var s = store.load(); s.autoCleanCaches = true; store.save(s)
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { self.metrics.count >= 6 })
        XCTAssertEqual(cleaner.scans, 0)
        engine.stop()
    }

    func testLowDiskTriggersHourlyClean() {
        metrics.next = { snap(0, [self.front], diskAvailable: 10 * GB) }      // 2 % free
        var s = store.load(); s.autoCleanCaches = true; store.save(s)
        journal.update { $0.lastAutoClean = self.clock }                        // daily run already happened
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { self.cleaner.scans == 1 })
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + 5 })
        XCTAssertEqual(cleaner.scans, 1)
        clock = clock.addingTimeInterval(3700)
        XCTAssertTrue(waitUntil { self.cleaner.scans == 2 })
    }

    func testManualCleanIsLogged() async {
        let engine = makeEngine()
        let item = CleanableItem(category: .logs, displayName: "x", url: URL(fileURLWithPath: "/h/Library/Logs/x"),
                                 sizeBytes: 3 * MB, lastModified: nil, inUse: false)
        cleaner.items = [item]
        let scanned = await engine.scanStorage()
        XCTAssertEqual(scanned, [item])
        let result = await engine.clean([item])
        XCTAssertEqual(result.removedCount, 1)
        XCTAssertEqual(engine.state.activity.first?.title, "Cleaned 3.0 MB")
        XCTAssertEqual(engine.state.activity.first?.automatic, false)
    }

    // MARK: Crash recovery with real children

    func testStartThawsAndUnthrottlesWhatThePreviousRunLeftBehind() throws {
        let frozenChild = try Child()
        let staleChild = try Child()
        let busyChild = try Child("/usr/bin/yes")
        defer { frozenChild.kill(); staleChild.kill(); busyChild.kill() }

        // Simulate the crashed previous run: it froze two children and throttled one.
        let real = SystemActionExecutor()
        XCTAssertTrue(real.executeSync(.freeze(frozenChild.identity))!.success)
        XCTAssertTrue(real.executeSync(.freeze(staleChild.identity))!.success)
        XCTAssertTrue(real.executeSync(.throttle(busyChild.identity))!.success)
        XCTAssertTrue(waitUntil { frozenChild.isStopped && staleChild.isStopped && busyChild.priority <= 4 })
        // The journal entry for `staleChild` has the right pid but the wrong start time (pid reuse).
        let stale = ProcessIdentity(pid: staleChild.pid, startTime: staleChild.identity.startTime - 500)
        let gone = ProcessIdentity(pid: 99_999_999, startTime: 1)
        journal.update {
            $0.frozen = [frozenChild.identity, stale, gone]
            $0.throttled = [busyChild.identity, gone]
        }

        // "Next launch": fresh journal object from disk, real executor.
        journal = InterventionJournal(fileURL: journal.fileURL)
        let engine = makeEngine(executor: real)
        engine.start()

        XCTAssertTrue(waitUntil { !frozenChild.isStopped }, "frozen child must be resumed on launch")
        XCTAssertTrue(waitUntil { busyChild.priority > 4 }, "throttled child must be restored on launch")
        waitForState(engine) { !$0.activity.isEmpty }
        XCTAssertEqual(engine.state.activity.last?.title, "Recovered from an unclean shutdown")
        XCTAssertTrue(staleChild.isStopped, "an entry whose start time does not match must be ignored")
        let persisted = InterventionJournal(fileURL: journal.fileURL).load()
        XCTAssertEqual(persisted.frozen, [])
        XCTAssertEqual(persisted.throttled, [])
    }

    func testEndToEndFreezeJournalStopWithRealChild() async throws {
        let child = try Child()
        defer { child.kill() }
        let id = child.identity
        let sample = ProcessSample(identity: id, ppid: getpid(), name: "sleep")
        metrics.next = { snap(0, [self.front, sample]) }
        var env = OptimizerEngine.Environment()
        env.minInterval = 0.02
        let engine = OptimizerEngine(metrics: metrics, policy: OptimizationPolicy(), executor: SystemActionExecutor(),
                                     cleaner: cleaner, store: store, journal: journal, environment: env)
        engine.start()
        waitForState(engine) { $0.snapshot.processes.count == 2 }

        let r = await engine.perform(.freeze(id))
        XCTAssertTrue(r.success, r.message)
        XCTAssertTrue(waitUntil { child.isStopped })
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().frozen, [id])   // on disk while frozen

        engine.stop()
        XCTAssertFalse(child.isStopped, "stop() must have resumed the child before returning")
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().frozen, [])
    }
}
