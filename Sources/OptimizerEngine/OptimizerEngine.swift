import Foundation
import OptimizerCore

/// Samples, decides, acts, publishes. All mutable state lives on one serial queue; the values the UI
/// reads (`state`, `settings`, `onStateChange`) are mirrored behind a lock so the main thread never waits
/// on a tick.
public final class OptimizerEngine: OptimizerEngineProtocol, @unchecked Sendable {
    static let historyCap = 120
    static let activityCap = 200
    static let maxInterval: TimeInterval = 30
    /// A failed automatic throttle / freeze is not retried on the same process for this long.
    static let autoRetryBackoff: TimeInterval = 600
    static let autoCleanInterval: TimeInterval = 24 * 3600
    static let lowDiskCleanInterval: TimeInterval = 3600
    /// Two consecutive snapshots further apart than interval + this (or going backwards) mean the Mac
    /// slept or the wall clock was changed; that time is not counted as observed CPU load.
    static let clockJumpSlack: TimeInterval = 5

    /// Test seams. Production uses the defaults.
    struct Environment {
        /// Is this identity (pid + start time) still a live process? Only asked for processes that are
        /// missing from the latest snapshot.
        var isAlive: (ProcessIdentity) -> Bool = { id in
            guard let facts = DarwinSystemCalls.shared.processFacts(pid: id.pid), !facts.isZombie else { return false }
            return abs(facts.startTime - id.startTime) <= SystemActionExecutor.startTimeTolerance
        }
        var now: () -> Date = { Date() }
        var minInterval: TimeInterval = 1
    }

    // Dependencies
    private let metrics: MetricsProviding
    private let policy: PolicyDeciding
    private let executor: ActionExecuting
    private let cleaner: StorageCleaning
    private let store: SettingsStoring
    private let journal: InterventionJournal
    private let env: Environment

    private let queue = DispatchQueue(label: "pulsebar.engine", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()

    // Shared with other threads — guarded by `lock`.
    private let lock = NSLock()
    private var _settings: OptimizerSettings
    private var _published = EngineState()
    private var _onStateChange: ((EngineState) -> Void)?

    // Queue-confined.
    private var timer: DispatchSourceTimer?
    private var timerInterval: TimeInterval = 0
    private var policyState = PolicyState()
    /// Frozen by an explicit user action: the policy may only thaw these when they come to the front.
    private var manualFrozen: Set<ProcessIdentity> = []
    private var autoFailures: [ProcessIdentity: Date] = [:]
    private var latestSnapshot: SystemSnapshot?
    private var samples: [ProcessIdentity: ProcessSample] = [:]
    private var history = MetricHistory()
    private var activity: [ActivityEntry] = []
    private var recommendations: [Recommendation] = []
    private var healthScore = 100
    private var autoCleanInFlight = false
    private var lastTickTimestamp: Date?
    /// Set by stop(), cleared by start(). While set, nothing new is throttled or frozen: no tick is
    /// left to watch it and the app is normally about to exit.
    private var stopped = false

    public convenience init(metrics: MetricsProviding,
                            policy: PolicyDeciding = OptimizationPolicy(),
                            executor: ActionExecuting = SystemActionExecutor(),
                            cleaner: StorageCleaning = StorageCleaner(),
                            store: SettingsStoring = DefaultsSettingsStore(),
                            journal: InterventionJournal = InterventionJournal()) {
        self.init(metrics: metrics, policy: policy, executor: executor, cleaner: cleaner, store: store,
                  journal: journal, environment: Environment())
    }

    init(metrics: MetricsProviding, policy: PolicyDeciding, executor: ActionExecuting, cleaner: StorageCleaning,
         store: SettingsStoring, journal: InterventionJournal, environment: Environment) {
        self.metrics = metrics
        self.policy = policy
        self.executor = executor
        self.cleaner = cleaner
        self.store = store
        self.journal = journal
        self.env = environment
        self._settings = store.load()
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        timer?.cancel()
        // Last line of defence: never leave anything frozen behind.
        for id in policyState.frozen { _ = runBlocking(.thaw(id)) }
        for id in policyState.throttled { _ = runBlocking(.unthrottle(id)) }
        if !policyState.frozen.isEmpty || !policyState.throttled.isEmpty {
            journal.update { $0.frozen = []; $0.throttled = [] }
        }
    }

    // MARK: Protocol surface

    public var settings: OptimizerSettings {
        get { lock.lock(); defer { lock.unlock() }; return _settings }
        set {
            lock.lock()
            let old = _settings
            _settings = newValue
            lock.unlock()
            guard old != newValue else { return }
            store.save(newValue)
            queue.async { [weak self] in self?.settingsChanged(from: old, to: newValue) }
        }
    }

    public var onStateChange: ((EngineState) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onStateChange }
        set { lock.lock(); _onStateChange = newValue; lock.unlock() }
    }

    public var state: EngineState {
        lock.lock(); defer { lock.unlock() }
        return _published
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.stopped = false
            self.lastTickTimestamp = nil
            self.recoverFromJournal()
            self.installTimer(interval: self.clampedInterval(self.settings.sampleInterval))
        }
    }

    public func stop() {
        onQueueSync {
            self.timer?.cancel()
            self.timer = nil
            self.stopped = true
            self.restoreAllOnQueue(markOverrides: false, automatic: true)
            self.publish()
        }
    }

    @discardableResult
    public func perform(_ action: OptimizationAction) async -> ActionResult {
        switch action {
        case .throttle, .unthrottle, .freeze, .thaw:
            return await onQueue {
                let result = self.performManualOnQueue(action)
                self.publish()
                return result
            }
        case .quitApp(let id, _), .terminate(let id, _):
            // A stopped process cannot respond to a quit request or SIGTERM: resume it first.
            await onQueue { self.thawGroupOnQueue(of: id) }
            let name = await onQueue { self.displayName(id) }
            let result = await executor.execute(action)
            await onQueue {
                self.log(action, name: name, result: result, automatic: false)
                self.publish()
            }
            return result
        case .purgeFileCache:
            let result = await executor.execute(action)
            await onQueue {
                self.log(action, name: "", result: result, automatic: false)
                self.publish()
            }
            return result
        }
    }

    @discardableResult
    public func optimizeNow() async -> [ActionResult] {
        await onQueue {
            guard !self.stopped else { return [] }
            let snapshot = self.latestSnapshot ?? self.metrics.sample()
            if self.latestSnapshot == nil { self.ingest(snapshot) }
            var decider: PolicyDeciding = self.policy
            if var p = decider as? OptimizationPolicy {
                p.aggressiveOverride = true
                decider = p
            }
            var scratch = self.policyState          // do not let the override's thresholds pollute the hog clocks
            let decision = decider.decide(snapshot: snapshot, settings: self.settings, state: &scratch)
            var results: [ActionResult] = []
            for action in decision.actions {
                // Reversible CPU actions only; freezing is never part of "Optimize Now".
                switch action {
                case .throttle, .unthrottle: results.append(self.applyOnQueue(action, automatic: false))
                default: continue
                }
            }
            if results.isEmpty {
                self.appendActivity(title: "Optimize Now", detail: "Nothing needed throttling.", automatic: false, success: true)
            }
            self.publish()
            return results
        }
    }

    public func restoreAll() async {
        await onQueue {
            self.restoreAllOnQueue(markOverrides: true, automatic: false)
            self.publish()
        }
    }

    public func scanStorage() async -> [CleanableItem] {
        await cleaner.scan()
    }

    public func clean(_ items: [CleanableItem]) async -> CleanResult {
        let result = await cleaner.clean(items)
        await onQueue {
            self.logClean(result, automatic: false)
            self.publish()
        }
        return result
    }

    // MARK: Queue helpers

    private var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) == true }

    private func onQueueSync(_ body: () -> Void) {
        if isOnQueue { body() } else { queue.sync(execute: body) }
    }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            queue.async { c.resume(returning: body()) }
        }
    }

    /// Runs a fast action to completion on the current thread.
    private func runBlocking(_ action: OptimizationAction) -> ActionResult {
        if let sync = executor as? SynchronousActionExecuting, let result = sync.executeSync(action) { return result }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        let executor = self.executor
        Task.detached(priority: .userInitiated) {
            box.set(await executor.execute(action))
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        return box.get() ?? ActionResult(action: action, success: false, message: "Timed out")
    }

    // MARK: Timer

    private func clampedInterval(_ interval: TimeInterval) -> TimeInterval {
        let v = interval.isFinite ? interval : 2
        return min(Self.maxInterval, max(env.minInterval, v))
    }

    private func installTimer(interval: TimeInterval) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        schedule(t, interval: interval, firstFire: 0)
        t.resume()
    }

    private func schedule(_ t: DispatchSourceTimer, interval: TimeInterval, firstFire: TimeInterval) {
        timerInterval = interval
        // 10 % leeway lets the system coalesce wake-ups.
        t.schedule(deadline: .now() + firstFire, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
    }

    /// For tests.
    var currentTimerInterval: TimeInterval? {
        var v: TimeInterval?
        onQueueSync { v = self.timer == nil ? nil : self.timerInterval }
        return v
    }

    private func settingsChanged(from old: OptimizerSettings, to new: OptimizerSettings) {
        let interval = clampedInterval(new.sampleInterval)
        if let timer, interval != timerInterval {
            schedule(timer, interval: interval, firstFire: interval)
        }
        if new.mode == .monitorOnly && old.mode != .monitorOnly {
            restoreAllOnQueue(markOverrides: false, automatic: true)
            publish()
        }
    }

    // MARK: Tick

    private func tick() {
        let settings = self.settings
        let snapshot = metrics.sample()
        ingest(snapshot)
        pruneDead(snapshot: snapshot)
        discountClockJump(to: snapshot.timestamp)

        // The policy gets a copy: it may move the hog clocks and prune overrides, but only this
        // class adds to / removes from throttled and frozen, after the action really happened.
        var state = policyState
        let decision = policy.decide(snapshot: snapshot, settings: settings, state: &state)
        policyState.hogSince = state.hogSince
        policyState.userOverrides = state.userOverrides

        let now = env.now()
        for action in decision.actions {
            switch action {
            case .throttle(let id), .freeze(let id):
                if let failed = autoFailures[id], now.timeIntervalSince(failed) < Self.autoRetryBackoff { continue }
                if policyState.throttled.contains(id), case .throttle = action { continue }
                if policyState.frozen.contains(id), case .freeze = action { continue }
                let result = applyOnQueue(action, automatic: true)
                if !result.success { autoFailures[id] = now }
            case .thaw(let id):
                // A manual freeze is only undone automatically when the app comes to the front.
                if manualFrozen.contains(id), samples[id]?.isFrontmost != true { continue }
                applyOnQueue(action, automatic: true)
            case .unthrottle:
                applyOnQueue(action, automatic: true)
            case .quitApp, .terminate, .purgeFileCache:
                continue    // never automatic
            }
        }

        // Safety net, independent of mode and policy: nothing we froze stays frozen once the user
        // brings it to the front (in Monitor mode the policy emits no actions at all).
        if !policyState.frozen.isEmpty {
            let frontPIDs = Set(snapshot.processes.lazy.filter(\.isFrontmost).map(\.pid))
            if !frontPIDs.isEmpty {
                for id in policyState.frozen.sorted(by: OptimizationPolicy.identityOrder) {
                    guard let s = samples[id], s.isFrontmost || (s.appPID != 0 && frontPIDs.contains(s.appPID)) else { continue }
                    applyOnQueue(.thaw(id), automatic: true)
                }
            }
        }

        recommendations = decision.recommendations
        healthScore = decision.healthScore
        autoCleanIfNeeded(snapshot: snapshot, settings: settings, now: now)
        publish()
    }

    private func ingest(_ snapshot: SystemSnapshot) {
        latestSnapshot = snapshot
        samples = Dictionary(snapshot.processes.map { ($0.identity, $0) }, uniquingKeysWith: { a, _ in a })
        func push(_ array: inout [Double], _ v: Double) {
            array.append(min(1, max(0, v.isNaN ? 0 : v)))
            if array.count > Self.historyCap { array.removeFirst(array.count - Self.historyCap) }
        }
        push(&history.cpu, snapshot.cpu.totalUsage)
        push(&history.memory, snapshot.memory.usedFraction)
        push(&history.swap, snapshot.memory.swapFraction)
    }

    /// The policy measures "sustained" with snapshot timestamps (wall clock). Time during which nobody
    /// was sampling — sleep, a clock change — is moved out of the hog clocks, in either direction.
    private func discountClockJump(to timestamp: Date) {
        defer { lastTickTimestamp = timestamp }
        guard let last = lastTickTimestamp, !policyState.hogSince.isEmpty else { return }
        let gap = timestamp.timeIntervalSince(last)
        guard gap < 0 || gap > timerInterval + Self.clockJumpSlack else { return }
        let shift = gap - timerInterval
        policyState.hogSince = policyState.hogSince.mapValues { $0.addingTimeInterval(shift) }
    }

    private func pruneDead(snapshot: SystemSnapshot) {
        let tracked = policyState.throttled.union(policyState.frozen)
        for id in tracked where samples[id] == nil && !env.isAlive(id) {
            forget(id)
        }
        if !autoFailures.isEmpty {
            autoFailures = autoFailures.filter { samples[$0.key] != nil }
        }
    }

    private func forget(_ id: ProcessIdentity) {
        let wasThrottled = policyState.throttled.remove(id) != nil
        let wasFrozen = policyState.frozen.remove(id) != nil
        manualFrozen.remove(id)
        if wasThrottled || wasFrozen {
            journal.update { c in
                c.throttled.removeAll { $0 == id }
                c.frozen.removeAll { $0 == id }
            }
        }
    }

    // MARK: Applying actions (queue only)

    /// Executes one throttle / unthrottle / freeze / thaw with journal + state bookkeeping and logging.
    @discardableResult
    private func applyOnQueue(_ action: OptimizationAction, automatic: Bool) -> ActionResult {
        let result: ActionResult
        let id: ProcessIdentity
        switch action {
        case .throttle(let target):
            id = target
            journal.markThrottled(id)
            result = runBlocking(action)
            if result.success { policyState.throttled.insert(id) }
            else if !policyState.throttled.contains(id) { journal.unmarkThrottled(id) }
        case .unthrottle(let target):
            id = target
            result = runBlocking(action)
            // Whatever happened, stop tracking: either it is restored or it is not ours any more.
            policyState.throttled.remove(id)
            journal.unmarkThrottled(id)
        case .freeze(let target):
            id = target
            // Journal first: if we crash right after SIGSTOP the next launch must know about it.
            guard journal.markFrozen(id) else {
                // Drop the entry from the journal's in-memory copy again, or a later successful write
                // would record a process as frozen that never was.
                if !policyState.frozen.contains(id) { journal.unmarkFrozen(id) }
                result = ActionResult(action: action, success: false,
                                      message: "Not paused: the recovery journal could not be written")
                break
            }
            result = runBlocking(action)
            if result.success { policyState.frozen.insert(id) }
            else if !policyState.frozen.contains(id) { journal.unmarkFrozen(id) }
        case .thaw(let target):
            id = target
            result = runBlocking(action)
            if result.success || !env.isAlive(id) {
                policyState.frozen.remove(id)
                manualFrozen.remove(id)
                journal.unmarkFrozen(id)
            }   // else: still alive and still stopped — keep it tracked so the next tick retries.
        default:
            return ActionResult(action: action, success: false, message: "Unsupported here")
        }
        log(action, name: displayName(id), result: result, automatic: automatic)
        return result
    }

    private func performManualOnQueue(_ action: OptimizationAction) -> ActionResult {
        if stopped {
            switch action {
            case .throttle, .freeze:
                return ActionResult(action: action, success: false, message: "PulseBar is shutting down")
            default: break
            }
        }
        switch action {
        case .throttle(let id):
            policyState.userOverrides.remove(id)
            autoFailures[id] = nil
            return applyOnQueue(action, automatic: false)
        case .unthrottle(let id):
            policyState.userOverrides.insert(id)
            return applyOnQueue(action, automatic: false)
        case .freeze(let id):
            // Freezing an app means the app and every process attributed to it.
            var primary: ActionResult?
            for member in group(of: id) {
                policyState.userOverrides.remove(member)
                let r = applyOnQueue(.freeze(member), automatic: false)
                if r.success { manualFrozen.insert(member) }
                if member == id { primary = r }
            }
            return primary ?? ActionResult(action: action, success: false, message: "Process not found")
        case .thaw(let id):
            var primary: ActionResult?
            var members = group(of: id).filter { $0 == id || policyState.frozen.contains($0) }
            if !members.contains(id) { members.insert(id, at: 0) }
            for member in members {
                policyState.userOverrides.insert(member)
                let r = applyOnQueue(.thaw(member), automatic: false)
                if member == id { primary = r }
            }
            return primary ?? ActionResult(action: action, success: false, message: "Process not found")
        default:
            return ActionResult(action: action, success: false, message: "Unsupported here")
        }
    }

    /// `id` itself first, then — when `id` is an app's main process — everything attributed to that app.
    private func group(of id: ProcessIdentity) -> [ProcessIdentity] {
        var out = [id]
        guard let sample = samples[id], sample.appPID == sample.pid, sample.appPID != 0 else { return out }
        let members = samples.values
            .filter { $0.appPID == sample.pid && $0.identity != id }
            .sorted { $0.pid < $1.pid }
        out.append(contentsOf: members.map(\.identity))
        return out
    }

    private func thawGroupOnQueue(of id: ProcessIdentity) {
        var targets = group(of: id).filter { policyState.frozen.contains($0) }
        if let sample = samples[id] {
            // Also anything frozen that we know belonged to the same app.
            for frozen in policyState.frozen where samples[frozen]?.appPID == sample.pid && !targets.contains(frozen) {
                targets.append(frozen)
            }
        }
        for target in targets { applyOnQueue(.thaw(target), automatic: false) }
    }

    private func restoreAllOnQueue(markOverrides: Bool, automatic: Bool) {
        for id in policyState.frozen.sorted(by: OptimizationPolicy.identityOrder) {
            if markOverrides { policyState.userOverrides.insert(id) }
            let r = applyOnQueue(.thaw(id), automatic: automatic)
            if !r.success && policyState.frozen.contains(id) {
                // Still alive but could not be resumed (should not happen for our own user's processes).
                // Keep it in the journal so the next launch tries again.
                continue
            }
        }
        for id in policyState.throttled.sorted(by: OptimizationPolicy.identityOrder) {
            if markOverrides { policyState.userOverrides.insert(id) }
            applyOnQueue(.unthrottle(id), automatic: automatic)
        }
    }

    private func recoverFromJournal() {
        // Another live engine (a second copy of the app) owns this journal: its entries describe
        // processes that engine is managing right now. Do not thaw them and do not wipe its records.
        guard journal.claimOwnership() else {
            appendActivity(title: "Another PulseBar is running",
                           detail: "This copy will not pause apps, and leaves the other copy's recovery records alone.",
                           automatic: true, success: false)
            return
        }
        let contents = journal.load()
        guard !contents.frozen.isEmpty || !contents.throttled.isEmpty else { return }
        var resumed = 0, restored = 0
        // The executor refuses anything whose pid + start time no longer match, so stale entries are no-ops.
        for id in contents.frozen where runBlocking(.thaw(id)).success { resumed += 1 }
        for id in contents.throttled where runBlocking(.unthrottle(id)).success { restored += 1 }
        journal.update { $0.frozen = []; $0.throttled = [] }
        if resumed + restored > 0 {
            appendActivity(title: "Recovered from an unclean shutdown",
                           detail: "Resumed \(resumed) paused and restored \(restored) throttled process(es) left over from the previous run.",
                           automatic: true, success: true)
        }
    }

    // MARK: Auto-clean

    private func autoCleanIfNeeded(snapshot: SystemSnapshot, settings: OptimizerSettings, now: Date) {
        // Monitor mode never changes anything by itself — deleting files least of all.
        guard settings.autoCleanCaches, settings.mode != .monitorOnly, !autoCleanInFlight else { return }
        let persisted = journal.load()
        let lowDisk = snapshot.disk.total > 0
            && Double(snapshot.disk.available) / Double(snapshot.disk.total) < settings.lowDiskFraction
        let dailyDue = persisted.lastAutoClean.map { now.timeIntervalSince($0) >= Self.autoCleanInterval } ?? true
        let lowDiskDue = lowDisk && (persisted.lastLowDiskClean.map { now.timeIntervalSince($0) >= Self.lowDiskCleanInterval } ?? true)
        // Deletion only ever happens when disk space is actually low (matches the Settings text).
        guard lowDiskDue else { return }
        autoCleanInFlight = true
        journal.update { c in
            if dailyDue { c.lastAutoClean = now }
            if lowDisk { c.lastLowDiskClean = now }
        }
        let cleaner = self.cleaner
        let minAge = settings.autoCleanMinAgeDays
        Task.detached(priority: .utility) { [weak self] in
            let items = await cleaner.scan()
            let candidates = StorageCleaner.autoCleanCandidates(items, minAgeDays: minAge, now: now)
            let result = candidates.isEmpty ? CleanResult() : await cleaner.clean(candidates)
            guard let self else { return }
            self.queue.async {
                self.autoCleanInFlight = false
                if !candidates.isEmpty {
                    self.logClean(result, automatic: true)
                    self.publish()
                }
            }
        }
    }

    // MARK: Activity + publishing

    private func displayName(_ id: ProcessIdentity) -> String {
        guard let s = samples[id] else { return "pid \(id.pid)" }
        if let app = s.appName, s.pid == s.appPID { return app }
        return s.name
    }

    private func log(_ action: OptimizationAction, name: String, result: ActionResult, automatic: Bool) {
        let (ok, fail): (String, String)
        switch action {
        case .throttle: (ok, fail) = ("Throttled \(name)", "Couldn't throttle \(name)")
        case .unthrottle: (ok, fail) = ("Restored \(name)", "Couldn't restore \(name)")
        case .freeze: (ok, fail) = ("Paused \(name)", "Couldn't pause \(name)")
        case .thaw: (ok, fail) = ("Resumed \(name)", "Couldn't resume \(name)")
        case .quitApp(_, let relaunch):
            (ok, fail) = (relaunch ? "Quit & reopened \(name)" : "Quit \(name)", "Couldn't quit \(name)")
        case .terminate(_, let force):
            (ok, fail) = (force ? "Force-quit \(name)" : "Terminated \(name)", "Couldn't terminate \(name)")
        case .purgeFileCache: (ok, fail) = ("Purged file cache", "File cache not purged")
        }
        appendActivity(title: result.success ? ok : fail, detail: result.message, automatic: automatic, success: result.success)
    }

    private func logClean(_ result: CleanResult, automatic: Bool) {
        var detail = "\(result.removedCount) item(s) removed."
        if !result.failures.isEmpty { detail += " \(result.failures.count) could not be removed." }
        appendActivity(title: "Cleaned \(Fmt.bytes(result.freedBytes))", detail: detail, automatic: automatic,
                       success: result.failures.isEmpty)
    }

    private func appendActivity(title: String, detail: String, automatic: Bool, success: Bool) {
        activity.insert(ActivityEntry(date: env.now(), title: title, detail: detail, automatic: automatic, success: success), at: 0)
        if activity.count > Self.activityCap { activity.removeLast(activity.count - Self.activityCap) }
    }

    private func publish() {
        var s = EngineState()
        s.snapshot = latestSnapshot ?? SystemSnapshot()
        s.history = history
        s.throttled = policyState.throttled
        s.frozen = policyState.frozen
        s.activity = activity
        s.recommendations = recommendations
        s.healthScore = healthScore
        lock.lock()
        _published = s
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(s)
        }
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ActionResult?
    func set(_ v: ActionResult) { lock.lock(); value = v; lock.unlock() }
    func get() -> ActionResult? { lock.lock(); defer { lock.unlock() }; return value }
}
