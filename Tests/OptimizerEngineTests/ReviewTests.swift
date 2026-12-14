import XCTest
import Darwin
import OptimizerCore
@testable import OptimizerEngine

// Regression tests written during the adversarial safety review. Each one failed before its fix.

// MARK: - Journal

final class ReviewJournalTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = makeTempDir("PulseBarReviewJournal") }
    override func tearDown() {
        chmod(dir.path, 0o755)
        try? FileManager.default.removeItem(at: dir)
    }

    /// A failed write left the entry in the in-memory copy, so the *next* identical mark compared equal
    /// to the cache, skipped the write and reported success — the engine then sent SIGSTOP with
    /// nothing on disk (e.g. disk full: exactly when the Mac is swapping).
    func testMarkIsNotReportedAsPersistedAfterAnEarlierWriteFailed() throws {
        let file = dir.appendingPathComponent("interventions.json")
        let j = InterventionJournal(fileURL: file)
        XCTAssertTrue(j.markThrottled(ident(1)))                 // the file exists from here on
        XCTAssertEqual(chmod(dir.path, 0o555), 0)                // atomic replace now fails
        XCTAssertFalse(j.markFrozen(ident(2)))
        XCTAssertFalse(j.markFrozen(ident(2)), "an unpersisted entry must not be reported as persisted")
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [])

        XCTAssertEqual(chmod(dir.path, 0o755), 0)                // writable again: the retry really writes
        XCTAssertTrue(j.markFrozen(ident(2)))
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [ident(2)])
    }

    /// Removing an entry must also reach the disk once it becomes writable again, even if the
    /// in-memory copy already lost it during the failed attempt.
    func testUnmarkIsRetriedAfterAFailedWrite() throws {
        let file = dir.appendingPathComponent("interventions.json")
        let j = InterventionJournal(fileURL: file)
        XCTAssertTrue(j.markFrozen(ident(3)))
        XCTAssertEqual(chmod(dir.path, 0o555), 0)
        XCTAssertFalse(j.unmarkFrozen(ident(3)))
        XCTAssertEqual(chmod(dir.path, 0o755), 0)
        XCTAssertTrue(j.unmarkFrozen(ident(3)))
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [])
    }
}

// MARK: - Engine

final class ReviewEngineTests: XCTestCase {
    var dir: URL!
    var metrics: FakeMetrics!
    var executor: FakeExecutor!
    var cleaner: FakeCleaner!
    var store: MemoryStore!
    var journal: InterventionJournal!
    var alive: Set<ProcessIdentity> = []
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var engines: [OptimizerEngine] = []

    let front = proc(10, "Safari", app: 10, front: true, bundle: "com.apple.Safari", appName: "Safari")
    let hog = proc(50, "Editor", app: 50, cpu: 300, bundle: "com.example.editor", appName: "Editor")
    let slackApp = proc(20, "Slack", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")
    let slackHelper = proc(21, "Slack Helper", app: 20, bundle: "com.tinyspeck.slackmacgap", appName: "Slack")

    override func setUp() {
        dir = makeTempDir("PulseBarReviewEngine")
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
        chmod(dir.path, 0o755)
        try? FileManager.default.removeItem(at: dir)
    }

    func makeEngine() -> OptimizerEngine {
        var env = OptimizerEngine.Environment()
        env.isAlive = { [unowned self] in self.alive.contains($0) }
        env.now = { [unowned self] in self.clock }
        env.minInterval = 0.02
        let e = OptimizerEngine(metrics: metrics, policy: OptimizationPolicy(selfPID: 999), executor: executor,
                                cleaner: cleaner, store: store, journal: journal, environment: env)
        engines.append(e)
        return e
    }

    func waitForTicks(_ n: Int) {
        let c = metrics.count
        XCTAssertTrue(waitUntil { self.metrics.count >= c + n })
    }

    /// Second attempt at freezing after a journal write failure: SIGSTOP must still not be sent.
    func testFreezeStaysRefusedWhileJournalIsUnwritable() async {
        metrics.next = { snap(0, [self.front, self.slackApp]) }
        XCTAssertTrue(journal.markThrottled(ident(99)))          // journal file exists
        let engine = makeEngine()
        _ = await engine.optimizeNow()                           // loads a snapshot
        executor.reset()
        XCTAssertEqual(chmod(dir.path, 0o555), 0)
        let first = await engine.perform(.freeze(ident(20)))
        let second = await engine.perform(.freeze(ident(20)))
        XCTAssertFalse(first.success)
        XCTAssertFalse(second.success, "retry must not slip through with nothing on disk")
        XCTAssertEqual(executor.actions, [])
        XCTAssertTrue(engine.state.frozen.isEmpty)
        chmod(dir.path, 0o755)
    }

    /// Monitor mode: the policy emits nothing at all, so an app the user paused by hand stayed
    /// SIGSTOPped when it was brought to the front — a window that looks hung, forever.
    func testManuallyFrozenAppIsThawedOnActivationEvenInMonitorMode() async {
        var s = store.load(); s.mode = .monitorOnly; store.save(s)
        let (app, helper) = (slackApp, slackHelper)
        metrics.next = { snap(0, [self.front, app, helper]) }
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { engine.state.snapshot.processes.count == 3 })

        let r = await engine.perform(.freeze(ident(20)))
        XCTAssertTrue(r.success)
        waitForTicks(3)
        XCTAssertEqual(engine.state.frozen, [ident(20), ident(21)], "stays paused while in the background")

        var frontApp = app; frontApp.isFrontmost = true
        var frontHelper = helper; frontHelper.isFrontmost = true
        metrics.next = { snap(0, [frontApp, frontHelper]) }
        XCTAssertTrue(waitUntil { engine.state.frozen.isEmpty }, "a frozen app that becomes frontmost must be resumed")
        XCTAssertTrue(executor.actions.contains(.thaw(ident(20))))
        XCTAssertTrue(executor.actions.contains(.thaw(ident(21))))
    }

    /// The flag may sit on the app's sample only (helper sample not flagged): the helper is thawed too.
    func testFrozenHelperIsThawedWhenOnlyItsAppIsFlaggedFrontmost() async {
        var s = store.load(); s.mode = .monitorOnly; store.save(s)
        let (app, helper) = (slackApp, slackHelper)
        metrics.next = { snap(0, [self.front, app, helper]) }
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { engine.state.snapshot.processes.count == 3 })
        _ = await engine.perform(.freeze(ident(20)))
        var frontApp = app; frontApp.isFrontmost = true
        metrics.next = { snap(0, [frontApp, helper]) }
        XCTAssertTrue(waitUntil { engine.state.frozen.isEmpty })
    }

    /// `sustain` is measured with the wall clock of the snapshots. One hog sample before the Mac
    /// sleeps and one after it wakes an hour later counted as "busy for an hour".
    func testTimeSpentAsleepDoesNotCountTowardsSustain() {
        var s = store.load(); s.cpuHogSustainSeconds = 30; store.save(s)
        let base = Date(timeIntervalSince1970: 2_000_000)
        let lock = NSLock()
        var n = 0
        var stepAfterWake = 0.05
        metrics.next = {
            lock.lock(); defer { lock.unlock() }
            n += 1
            // sample 1 at t = 0, then the machine "sleeps" for an hour
            let t = n == 1 ? 0 : 3600 + Double(n) * stepAfterWake
            return snap(0, [self.front, self.hog]).with(timestamp: base.addingTimeInterval(t))
        }
        let engine = makeEngine()
        engine.start()
        waitForTicks(6)
        XCTAssertEqual(executor.actions, [], "one sample before sleep + a few after is not 30 s of sustained load")
        XCTAssertTrue(engine.state.throttled.isEmpty)

        // Control: once it really has been busy for the sustain time, it is throttled.
        lock.lock(); stepAfterWake = 2; lock.unlock()       // 2 s of snapshot time per tick (not a discontinuity)
        XCTAssertTrue(waitUntil { engine.state.throttled == [ident(50)] })
    }

    /// A backwards clock step must not postpone throttling by the size of the step either.
    func testBackwardClockStepDoesNotStallTheHogClock() {
        var s = store.load(); s.cpuHogSustainSeconds = 30; store.save(s)
        let base = Date(timeIntervalSince1970: 2_000_000)
        let lock = NSLock()
        var n = 0
        metrics.next = {
            lock.lock(); defer { lock.unlock() }
            n += 1
            // 2 s per tick; after 10 ticks (20 s of load) the wall clock is set back one hour.
            let t = n <= 10 ? Double(n) * 2 : -3600 + Double(n) * 2
            return snap(0, [self.front, self.hog]).with(timestamp: base.addingTimeInterval(t))
        }
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { self.metrics.count >= 30 })
        XCTAssertEqual(engine.state.throttled, [ident(50)], "20 s before the step + 12 s after it is sustained load")
    }

    /// After stop() nothing watches a frozen process any more (no tick, no thaw-on-activation), and the
    /// app is normally about to exit: a manual action that was still queued must not freeze / throttle.
    func testNoNewInterventionsAfterStop() async {
        metrics.next = { snap(0, [self.front, self.slackApp, self.hog]) }
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(waitUntil { engine.state.snapshot.processes.count == 3 })
        engine.stop()
        executor.reset()
        let f = await engine.perform(.freeze(ident(20)))
        let t = await engine.perform(.throttle(ident(50)))
        let o = await engine.optimizeNow()
        XCTAssertFalse(f.success)
        XCTAssertFalse(t.success)
        XCTAssertTrue(o.isEmpty)
        XCTAssertEqual(executor.actions, [])
        XCTAssertTrue(engine.state.frozen.isEmpty)
        XCTAssertTrue(engine.state.throttled.isEmpty)
        XCTAssertEqual(journal.load().frozen, [])

        // start() re-arms it.
        engine.start()
        XCTAssertTrue(waitUntil { engine.currentTimerInterval != nil })
        let again = await engine.perform(.freeze(ident(20)))
        XCTAssertTrue(again.success)
    }
}

private extension SystemSnapshot {
    func with(timestamp: Date) -> SystemSnapshot { var s = self; s.timestamp = timestamp; return s }
}

// MARK: - Storage cleaner

final class ReviewCleanerTests: XCTestCase {
    var sandbox: URL!
    var home: URL!
    let fm = FileManager.default

    override func setUp() {
        sandbox = makeTempDir("PulseBarReviewCleaner")
        home = sandbox.appendingPathComponent("home", isDirectory: true)
        try! fm.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? fm.removeItem(at: sandbox) }

    @discardableResult
    func write(_ relative: String, bytes: Int, in base: URL? = nil, modified: Date? = nil) -> URL {
        let url = (base ?? home).appendingPathComponent(relative)
        try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(repeating: 0xAB, count: bytes).write(to: url)
        if let modified { try! fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }

    /// When the scan runs out of time the walk of a big cache stops after a few hundred entries. The
    /// "newest modification" it had seen so far was reported as if it were the whole truth, so
    /// auto-clean ("only items untouched for N days") could delete a cache that was written today.
    func testTruncatedMeasurementIsNeverAnAutoCleanCandidate() async {
        let old = Date().addingTimeInterval(-90 * 86_400)
        for i in 0..<700 { write("Library/Caches/com.example.big/f\(i)", bytes: 4096, modified: old) }
        let big = home.appendingPathComponent("Library/Caches/com.example.big")
        try! fm.setAttributes([.modificationDate: old], ofItemAtPath: big.path)

        let partial = StorageCleaner.measure(big, deadline: .distantPast)
        XCTAssertNil(partial.newest, "an incomplete walk does not know the newest modification date")

        let cleaner = StorageCleaner(home: home, runningBundleIDs: { [] }, minItemBytes: 1, scanTimeLimit: 0)
        let items = await cleaner.scan()
        let item = items.first { $0.displayName == "com.example.big" }
        XCTAssertNotNil(item)
        XCTAssertNil(item?.lastModified)
        XCTAssertEqual(StorageCleaner.autoCleanCandidates(items, minAgeDays: 7), [])

        // A complete walk still reports it.
        let full = await StorageCleaner(home: home, runningBundleIDs: { [] }, minItemBytes: 1).scan()
        XCTAssertEqual(StorageCleaner.autoCleanCandidates(full, minAgeDays: 7).map(\.displayName), ["com.example.big"])
    }

    // --- Escapes that were checked and hold (these passed before any change; kept as regression tests). ---

    func testAdversarialURLsAreRefused() async {
        let outside = write("victim/keep.bin", bytes: 10, in: sandbox)
        let docs = write("Documents/thesis.txt", bytes: 10)
        write("Library/Caches/com.example.app/a.bin", bytes: 10)
        write("Library/Caches/CloudKit/db", bytes: 10)
        write("Library/Logs/x/log.txt", bytes: 10)
        let caches = home.appendingPathComponent("Library/Caches")
        // a symlinked directory inside a cache that leads out of the root
        try! fm.createSymbolicLink(at: caches.appendingPathComponent("com.example.app/out"), withDestinationURL: outside.deletingLastPathComponent())
        try! fm.createSymbolicLink(at: caches.appendingPathComponent("com.example.app/docs"), withDestinationURL: docs.deletingLastPathComponent())
        // a symlink inside a cache that leads to a deny-listed cache
        try! fm.createSymbolicLink(at: caches.appendingPathComponent("com.example.app/ck"), withDestinationURL: caches.appendingPathComponent("CloudKit"))

        let cleaner = StorageCleaner(home: home, runningBundleIDs: { [] })
        func refused(_ url: URL, _ line: UInt = #line) {
            if case .allowed = cleaner.cleanTarget(for: url) { XCTFail("allowed \(url.path)", line: line) }
        }
        refused(caches.appendingPathComponent("com.example.app/out/keep.bin"))        // through a symlink, outside home
        refused(caches.appendingPathComponent("com.example.app/out"))
        refused(caches.appendingPathComponent("com.example.app/docs/thesis.txt"))     // through a symlink, inside home but no root
        refused(caches.appendingPathComponent("com.example.app/ck/db"))               // through a symlink into the deny list
        refused(caches.appendingPathComponent("cloudkit/db"))                         // case-insensitive volume
        refused(caches.appendingPathComponent("CLOUDKIT"))
        refused(URL(fileURLWithPath: caches.path + "/com.example.app/../../../Documents/thesis.txt"))
        refused(URL(fileURLWithPath: caches.path + "/../Caches/../../Documents"))
        refused(URL(fileURLWithPath: caches.path + "/."))                             // the root itself
        refused(URL(fileURLWithPath: caches.path + "/com.example.app/.."))
        refused(URL(fileURLWithPath: home.path + "/Library/Caches/"))
        refused(home)
        refused(home.deletingLastPathComponent())
        refused(URL(fileURLWithPath: "/"))
        refused(URL(string: "https://example.com/Library/Caches/x")!)
        // the firmlink spelling of the same place is not recognised as home: refused (safe direction)
        if let real = StorageCleaner.realPath(caches) {
            refused(URL(fileURLWithPath: "/System/Volumes/Data" + real.path + "/com.example.app"))
        }

        // And cleaning with those URLs deletes nothing it should not.
        let bad = [
            caches.appendingPathComponent("com.example.app/out"),
            caches.appendingPathComponent("com.example.app/docs/thesis.txt"),
            caches.appendingPathComponent("com.example.app/ck"),
            caches.appendingPathComponent("cloudkit"),
            URL(fileURLWithPath: caches.path + "/com.example.app/../../../Documents"),
        ].map { CleanableItem(category: .appCaches, displayName: $0.lastPathComponent, url: $0, sizeBytes: 0, lastModified: nil, inUse: false) }
        let result = await cleaner.clean(bad)
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        XCTAssertTrue(fm.fileExists(atPath: docs.path))
        XCTAssertTrue(fm.fileExists(atPath: caches.appendingPathComponent("CloudKit/db").path))
    }

    /// Home reached through a symlink (and a root reached through a symlinked parent that leaves home).
    func testSymlinkedHomeAndSymlinkedRootParent() async {
        write("Library/Caches/com.example.app/a.bin", bytes: 10)
        let linkHome = sandbox.appendingPathComponent("homelink")
        try! fm.createSymbolicLink(at: linkHome, withDestinationURL: home)
        let viaLink = StorageCleaner(home: linkHome, runningBundleIDs: { [] })
        let target = linkHome.appendingPathComponent("Library/Caches/com.example.app")
        guard case .allowed(let resolved, _) = viaLink.cleanTarget(for: target) else { return XCTFail("not allowed") }
        XCTAssertEqual(resolved, StorageCleaner.realPath(home.appendingPathComponent("Library/Caches/com.example.app")))

        // ~/Library/Developer is a symlink to another volume: DerivedData there is not a root.
        let external = sandbox.appendingPathComponent("external/Developer")
        write("Xcode/DerivedData/App-abc/x.o", bytes: 10, in: external)
        try! fm.createDirectory(at: home.appendingPathComponent("Library"), withIntermediateDirectories: true)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Developer"), withDestinationURL: external)
        let c = StorageCleaner(home: home, runningBundleIDs: { [] })
        let dd = home.appendingPathComponent("Library/Developer/Xcode/DerivedData/App-abc")
        if case .allowed = c.cleanTarget(for: dd) { XCTFail("a root that resolves outside home must not be cleanable") }
        let r = await c.clean([CleanableItem(category: .xcodeDerivedData, displayName: "App", url: dd, sizeBytes: 0, lastModified: nil, inUse: false)])
        XCTAssertEqual(r.removedCount, 0)
        XCTAssertTrue(fm.fileExists(atPath: external.appendingPathComponent("Xcode/DerivedData/App-abc/x.o").path))
    }
}

// MARK: - Real processes (only children spawned here are ever signalled)

final class ReviewRealProcessTests: XCTestCase {
    /// An exited child whose pid is still a zombie, and a pid whose start time is off by > 1 s, are refused.
    func testIdentityChecksAgainstRealChild() async throws {
        let child = try Child()
        defer { child.kill() }
        let exec = SystemActionExecutor()
        let good = child.identity
        let stale = ProcessIdentity(pid: good.pid, startTime: good.startTime - 5)
        for action: OptimizationAction in [.freeze(stale), .throttle(stale), .terminate(stale, force: true)] {
            let r = await exec.execute(action)
            XCTAssertFalse(r.success)
        }
        XCTAssertFalse(child.isStopped)
        XCTAssertTrue(child.process.isRunning)
    }

    /// Dropping the last reference to an engine (no stop()) still resumes a real frozen child.
    func testEngineDeinitThawsRealChild() async throws {
        let dir = makeTempDir("PulseBarReviewReal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let child = try Child()
        defer { child.kill() }
        let id = child.identity
        let journal = InterventionJournal(fileURL: dir.appendingPathComponent("j.json"))
        var engine: OptimizerEngine? = OptimizerEngine(
            metrics: FakeMetrics { SystemSnapshot(processes: [ProcessSample(identity: id, ppid: 1, name: "sleep")]) },
            policy: OptimizationPolicy(), executor: SystemActionExecutor(), cleaner: FakeCleaner(),
            store: MemoryStore(), journal: journal)
        let r = await engine!.perform(.freeze(id))
        XCTAssertTrue(r.success)
        XCTAssertTrue(waitUntil { child.isStopped })
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().frozen, [id])
        engine = nil
        XCTAssertTrue(waitUntil { !child.isStopped })
        XCTAssertEqual(InterventionJournal(fileURL: journal.fileURL).load().frozen, [])
    }
}

// MARK: - Items reported by the lead / UI reviewer

final class ReviewLeadItemTests: XCTestCase {
    let policy = OptimizationPolicy(selfPID: 999)
    var settings = OptimizerSettings()
    var state = PolicyState()
    let front = proc(10, "Safari", app: 10, front: true, bundle: "com.apple.Safari", appName: "Safari")

    @discardableResult
    func run(_ s: SystemSnapshot) -> PolicyDecision { policy.decide(snapshot: s, settings: settings, state: &state) }

    // 3) Weak quit suggestions.

    func testSmallAppsAndSystemAgentsAreNeverQuitCandidates() {
        // 13 GB of swap, critical pressure; the only "background apps" are Siri (113 MB) and a small app.
        let processes = [
            front,
            proc(20, "Siri", app: 20, bundle: "com.apple.Siri", appName: "Siri", resident: 10 * MB, footprint: 113 * MB),
            proc(30, "Tiny", app: 30, bundle: "com.example.tiny", appName: "Tiny", resident: 10 * MB, footprint: 300 * MB),
        ]
        let d = run(snap(0, processes, pressure: .critical, swapUsed: 13 * GB))
        for r in d.recommendations {
            if case .quitApp = r.action { XCTFail("weak quit suggestion: \(r.title) / \(r.actionTitle ?? "")") }
        }
        XCTAssertTrue(d.recommendations.contains { $0.id == "memory-pressure" && $0.action == nil })
    }

    func testSystemAgentsAreExcludedEvenWhenLargeButRegularAppleAppsStayEligible() {
        var processes = [front]
        let agents: [(String, String)] = [
            ("Siri", "com.apple.Siri"), ("Spotlight", "com.apple.Spotlight"), ("Control Center", "com.apple.controlcenter"),
            ("Notification Center", "com.apple.notificationcenterui"), ("WindowManager", "com.apple.WindowManager"),
            ("Wallpaper", "com.apple.wallpaper.agent"), ("AirPlayUIAgent", "com.apple.AirPlayUIAgent"),
            ("CoreServicesUIAgent", "com.apple.coreservices.uiagent"), ("TextInputMenuAgent", "com.apple.TextInputMenuAgent"),
            ("SiriNCService", "com.apple.SiriNCService"),
        ]
        for (i, a) in agents.enumerated() {
            let pid = Int32(100 + i)
            processes.append(proc(pid, a.0, app: pid, bundle: a.1, appName: a.0, resident: 50 * MB, footprint: 3 * GB))
            XCTAssertTrue(OptimizationPolicy.isSystemAgent(bundleID: a.1, appName: a.0), a.1)
        }
        processes.append(proc(300, "Mail", app: 300, bundle: "com.apple.mail", appName: "Mail", resident: 50 * MB, footprint: 2 * GB))
        for b in ["com.apple.Safari", "com.apple.mail", "com.apple.dt.Xcode", "com.apple.Notes", "com.apple.Music",
                  "com.apple.iphonesimulator", "com.google.Chrome", "com.example.agent"] {
            XCTAssertFalse(OptimizationPolicy.isSystemAgent(bundleID: b, appName: nil), b)
        }
        let d = run(snap(0, processes, pressure: .warning, swapUsed: 13 * GB))
        let targets = d.recommendations.compactMap { r -> Int32? in
            if case .quitApp(let id, _) = r.action { return id.pid } else { return nil }
        }
        XCTAssertEqual(targets, [300], "only Mail is a sensible Quit & Reopen target")
    }

    func testSwapHeavyNeedsAMeaningfulAmountAndRanksByNonResident() {
        func app(_ pid: Int32, _ name: String, resident: UInt64, footprint: UInt64) -> ProcessSample {
            proc(pid, name, app: pid, bundle: "com.example.\(name.lowercased())", appName: name, resident: resident, footprint: footprint)
        }
        // 32 GB of RAM: 5 % = 1.6 GB.
        var s = snap(0, [front,
                         app(100, "A", resident: 6 * GB, footprint: 7 * GB),            // 1 GB out: below 5 % of RAM
                         app(200, "B", resident: 100 * MB, footprint: 2 * GB),          // 1.9 GB out
                         app(300, "C", resident: 1 * GB, footprint: 5 * GB),            // 4 GB out
                         proc(301, "C Helper", app: 300, bundle: "com.example.c", appName: "C", resident: 0, footprint: 1 * GB)],
                     swapUsed: 13 * GB)
        s.memory.total = 32 * GB
        XCTAssertEqual(OptimizationPolicy.minimumQuitCandidateBytes(totalMemory: 32 * GB), 32 * GB / 20)
        XCTAssertGreaterThanOrEqual(OptimizationPolicy.minimumQuitCandidateBytes(totalMemory: 8 * GB), 500_000_000)
        XCTAssertEqual(run(s).recommendations.map(\.id), ["swap-heavy-300", "swap-heavy-200"])
    }

    // 4) Simulators.

    func simulatorProcesses(cpu: Double = 0) -> [ProcessSample] {
        [
            proc(500, "launchd_sim", app: 0, resident: 10 * MB, footprint: 20 * MB),
            proc(501, "SpringBoard", app: 0, ppid: 500, resident: 100 * MB, footprint: 600 * MB),
            proc(502, "MoovieMe", app: 0, cpu: cpu, ppid: 500, resident: 400 * MB, footprint: 2600 * MB),
            proc(503, "WebContent", app: 0, ppid: 502, resident: 50 * MB, footprint: 500 * MB),      // grandchild
            proc(510, "SimRenderServer", app: 0, resident: 300 * MB, footprint: 1800 * MB),
            proc(511, "com.apple.CoreSimulator.CoreSimulatorService", app: 0, resident: 20 * MB, footprint: 80 * MB),
            proc(520, "theirs", app: 0, owned: false, ppid: 500, footprint: 9 * GB),                // not ours: not counted
            proc(600, "postgres", app: 0, resident: 10 * MB, footprint: 3 * GB),                    // unrelated
        ]
    }

    func testSimulatorRecommendation() {
        let d = run(snap(0, [front] + simulatorProcesses(), swapUsed: 13 * GB))
        let r = d.recommendations.first { $0.id == "simulators" }
        XCTAssertNotNil(r)
        XCTAssertEqual(r?.severity, .warning)
        XCTAssertNil(r?.action)
        XCTAssertNil(r?.actionTitle)
        let total: UInt64 = (20 + 600 + 2600 + 500 + 1800 + 80) * MB
        XCTAssertEqual(r?.title, "iOS Simulators are holding \(Fmt.bytes(total))")
        XCTAssertTrue(r?.detail.contains("xcrun simctl shutdown all") == true)
        XCTAssertTrue(r?.detail.contains("Device > Shutdown") == true)
        XCTAssertEqual(d.actions, [])

        // Below 1 GB in total: nothing.
        let small = [proc(500, "launchd_sim", app: 0, footprint: 20 * MB),
                     proc(501, "SpringBoard", app: 0, ppid: 500, footprint: 600 * MB)]
        XCTAssertFalse(run(snap(0, [front] + small, swapUsed: 13 * GB)).recommendations.contains { $0.id == "simulators" })
        // No simulators at all.
        XCTAssertFalse(run(snap(0, [front, proc(600, "postgres", footprint: 3 * GB)])).recommendations.contains { $0.id == "simulators" })
    }

    func testSimulatorProcessesAreNeverActedOnAutomatically() {
        settings.cpuHogSustainSeconds = 0
        // Attribute them to a (freezable, non-developer) GUI app on purpose: the worst case for the old rules.
        var sims = simulatorProcesses(cpu: 400).map { p -> ProcessSample in
            var q = p; q.appPID = 700; q.bundleID = "com.example.host"; q.appName = "Host"; return q
        }
        sims.append(proc(700, "Host", app: 700, cpu: 400, bundle: "com.example.host", appName: "Host"))
        sims.append(proc(800, "ffmpeg", app: 0, cpu: 400))
        let simPIDs: Set<Int32> = [500, 501, 502, 503, 510, 511, 520]
        for mode in [OptimizerMode.balanced, .aggressive] {
            state = PolicyState()
            settings.mode = mode
            settings.freezableBundleIDs = ["com.example.host"]
            var p = policy
            for override in [false, true] {
                p.aggressiveOverride = override
                let d = p.decide(snapshot: snap(0, [front] + sims, pressure: .critical), settings: settings, state: &state)
                for a in d.actions {
                    switch a {
                    case .throttle(let id), .freeze(let id):
                        XCTAssertFalse(simPIDs.contains(id.pid), "\(mode) override=\(override): \(a)")
                    default: break
                    }
                }
                XCTAssertTrue(d.actions.contains(.throttle(ident(700))), "the host app itself is still handled (\(mode))")
                if mode == .aggressive { XCTAssertTrue(d.actions.contains(.throttle(ident(800)))) }
            }
        }
        // The busy simulator app is still offered as a manual throttle.
        settings.mode = .balanced
        state = PolicyState()
        let d = run(snap(0, [front] + simulatorProcesses(cpu: 400)))
        XCTAssertTrue(d.recommendations.contains { $0.id == "cpu-hog-502" && $0.action == .throttle(ident(502)) })
    }
}

final class ReviewLeadEngineTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = makeTempDir("PulseBarReviewLead") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // 1) Monitor mode never deletes.
    func testAutoCleanNeverRunsInMonitorMode() {
        var s = OptimizerSettings()
        s.sampleInterval = 0.05; s.mode = .monitorOnly; s.autoCleanCaches = true
        let store = MemoryStore(s)
        let cleaner = FakeCleaner()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        cleaner.items = [CleanableItem(category: .appCaches, displayName: "old", url: URL(fileURLWithPath: "/h/Library/Caches/old"),
                                       sizeBytes: 5 * MB, lastModified: old, inUse: false)]
        let metrics = FakeMetrics { snap(0, [], diskAvailable: 5 * GB) }          // 1 % free: both triggers due
        var env = OptimizerEngine.Environment()
        env.isAlive = { _ in false }
        env.minInterval = 0.02
        let engine = OptimizerEngine(metrics: metrics, policy: OptimizationPolicy(selfPID: 999), executor: FakeExecutor(),
                                     cleaner: cleaner, store: store,
                                     journal: InterventionJournal(fileURL: dir.appendingPathComponent("j.json")), environment: env)
        defer { engine.stop() }
        engine.start()
        XCTAssertTrue(waitUntil { metrics.count >= 6 })
        XCTAssertEqual(cleaner.scans, 0)
        XCTAssertEqual(cleaner.cleaned.count, 0)

        engine.settings.mode = .balanced                                           // leaving Monitor mode re-enables it
        XCTAssertTrue(waitUntil { cleaner.cleaned.count == 1 })
        engine.settings.mode = .monitorOnly
        let scans = cleaner.scans
        let c = metrics.count
        XCTAssertTrue(waitUntil { metrics.count >= c + 5 })
        XCTAssertEqual(cleaner.scans, scans)
    }

    // Journal is single-owner.
    func testSecondEngineOnTheSameJournalNeitherRecoversNorWipesNorFreezes() async throws {
        let file = dir.appendingPathComponent("interventions.json")
        let child = try Child()
        defer { child.kill() }
        let id = child.identity
        let snapshot = SystemSnapshot(processes: [ProcessSample(identity: id, ppid: 1, name: "sleep")])
        func makeEngine(_ journal: InterventionJournal, executor: ActionExecuting) -> OptimizerEngine {
            var s = OptimizerSettings(); s.sampleInterval = 0.05; s.mode = .monitorOnly
            var env = OptimizerEngine.Environment(); env.minInterval = 0.02
            return OptimizerEngine(metrics: FakeMetrics { snapshot }, policy: OptimizationPolicy(), executor: executor,
                                   cleaner: FakeCleaner(), store: MemoryStore(s), journal: journal, environment: env)
        }
        // First (owning) engine freezes a real child.
        let first = makeEngine(InterventionJournal(fileURL: file), executor: SystemActionExecutor())
        first.start()
        XCTAssertTrue(waitUntil { first.currentTimerInterval != nil })
        let frozen = await first.perform(.freeze(id))
        XCTAssertTrue(frozen.success)
        XCTAssertTrue(waitUntil { child.isStopped })

        // A second engine starts on the same file (second copy of the app).
        let intruderExecutor = FakeExecutor()
        let second = makeEngine(InterventionJournal(fileURL: file), executor: intruderExecutor)
        second.start()
        XCTAssertTrue(waitUntil { second.currentTimerInterval != nil })
        XCTAssertEqual(intruderExecutor.actions, [], "must not 'recover' (thaw) what the live owner froze")
        XCTAssertTrue(child.isStopped)
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [id], "must not wipe the owner's records")
        let attempt = await second.perform(.freeze(ident(4242)))
        XCTAssertFalse(attempt.success, "a non-owner cannot journal, so it must not freeze")
        XCTAssertEqual(intruderExecutor.actions, [])
        second.stop()
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [id])
        XCTAssertTrue(child.isStopped)

        first.stop()
        XCTAssertTrue(waitUntil { !child.isStopped })
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [])
    }

    func testOwnershipIsReleasedWithTheJournalObject() {
        let file = dir.appendingPathComponent("interventions.json")
        var a: InterventionJournal? = InterventionJournal(fileURL: file)
        XCTAssertTrue(a!.claimOwnership())
        XCTAssertTrue(a!.claimOwnership())
        let b = InterventionJournal(fileURL: file)
        XCTAssertFalse(b.claimOwnership())
        XCTAssertFalse(b.markFrozen(ident(1)))
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [])
        a = nil
        let c = InterventionJournal(fileURL: file)
        XCTAssertTrue(c.claimOwnership())
        XCTAssertTrue(c.markFrozen(ident(1)))
    }
}
