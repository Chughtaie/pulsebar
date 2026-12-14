import Darwin
import Foundation
import OptimizerCore

/// Fast actions (throttle / unthrottle / freeze / thaw / terminate) can run synchronously — the engine
/// uses this at app termination so restoring never depends on the Swift concurrency runtime.
protocol SynchronousActionExecuting: AnyObject {
    /// nil when the action cannot be completed synchronously (quitApp, purgeFileCache).
    func executeSync(_ action: OptimizationAction) -> ActionResult?
}

/// Performs actions against real processes. Every action re-validates its `ProcessIdentity` first.
public final class SystemActionExecutor: ActionExecuting, SynchronousActionExecuting, @unchecked Sendable {
    /// Start times within this many seconds are considered the same process.
    static let startTimeTolerance: TimeInterval = 1.0

    private let sys: SystemCalls
    private let quitTimeout: TimeInterval
    private let pollInterval: TimeInterval
    private let relaunchDelay: TimeInterval

    public convenience init() {
        self.init(sys: DarwinSystemCalls.shared)
    }

    init(sys: SystemCalls, quitTimeout: TimeInterval = 15, pollInterval: TimeInterval = 0.25, relaunchDelay: TimeInterval = 0.5) {
        self.sys = sys
        self.quitTimeout = quitTimeout
        self.pollInterval = pollInterval
        self.relaunchDelay = relaunchDelay
    }

    // MARK: Validation

    enum Validation: Equatable {
        case ok
        case refused(String)
    }

    func validate(_ id: ProcessIdentity) -> Validation {
        if id.pid <= 1 { return .refused("Refused: pid \(id.pid) is a system process") }
        if id.pid == sys.currentPID { return .refused("Refused: PulseBar will not act on itself") }
        guard let facts = sys.processFacts(pid: id.pid), !facts.isZombie else {
            return .refused("Process \(id.pid) is no longer running")
        }
        if abs(facts.startTime - id.startTime) > Self.startTimeTolerance {
            return .refused("Refused: pid \(id.pid) now belongs to a different process")
        }
        if facts.uid != sys.currentUID { return .refused("Refused: process \(id.pid) belongs to another user") }
        return .ok
    }

    /// True while the identity still names a live process (used to wait for an app to exit).
    func isRunning(_ id: ProcessIdentity) -> Bool {
        guard let facts = sys.processFacts(pid: id.pid), !facts.isZombie else { return false }
        return abs(facts.startTime - id.startTime) <= Self.startTimeTolerance
    }

    // MARK: Execute

    public func execute(_ action: OptimizationAction) async -> ActionResult {
        if let result = executeSync(action) { return result }
        switch action {
        case .quitApp(let id, let relaunch):
            return await quit(id, relaunch: relaunch, action: action)
        case .purgeFileCache:
            let sys = self.sys
            let outcome = await Task.detached(priority: .userInitiated) { sys.runPurge() }.value
            return ActionResult(action: action, success: outcome.success, message: outcome.message)
        default:
            return ActionResult(action: action, success: false, message: "Unsupported action")
        }
    }

    func executeSync(_ action: OptimizationAction) -> ActionResult? {
        func run(_ id: ProcessIdentity, _ done: String, _ call: () -> Int32) -> ActionResult {
            if case .refused(let why) = validate(id) { return ActionResult(action: action, success: false, message: why) }
            let err = call()
            if err == 0 { return ActionResult(action: action, success: true, message: done) }
            return ActionResult(action: action, success: false, message: "Failed: \(String(cString: strerror(err)))")
        }
        switch action {
        case .throttle(let id):
            return run(id, "Moved to background priority (efficiency cores)") { sys.setDarwinBackground(pid: id.pid, enabled: true) }
        case .unthrottle(let id):
            return run(id, "Restored normal priority") { sys.setDarwinBackground(pid: id.pid, enabled: false) }
        case .freeze(let id):
            return run(id, "Paused") { sys.sendSignal(pid: id.pid, signal: SIGSTOP) }
        case .thaw(let id):
            return run(id, "Resumed") { sys.sendSignal(pid: id.pid, signal: SIGCONT) }
        case .terminate(let id, let force):
            return run(id, force ? "Force-killed" : "Asked to terminate") { sys.sendSignal(pid: id.pid, signal: force ? SIGKILL : SIGTERM) }
        case .quitApp, .purgeFileCache:
            return nil
        }
    }

    private func quit(_ id: ProcessIdentity, relaunch: Bool, action: OptimizationAction) async -> ActionResult {
        if case .refused(let why) = validate(id) { return ActionResult(action: action, success: false, message: why) }
        guard let request = sys.appInfo(pid: id.pid) else {
            return ActionResult(action: action, success: false, message: "Refused: pid \(id.pid) is not an application")
        }
        if relaunch && request.bundleURL == nil {
            return ActionResult(action: action, success: false,
                                message: "\(request.name) has no app bundle to reopen, so it was left running")
        }
        guard sys.requestAppQuit(pid: id.pid) else {
            return ActionResult(action: action, success: false, message: "\(request.name) did not accept the quit request")
        }
        let deadline = Date().addingTimeInterval(quitTimeout)
        while isRunning(id) {
            if Date() >= deadline {
                // Probably an unsaved-changes dialog. Never force.
                return ActionResult(action: action, success: false,
                                    message: "\(request.name) did not quit (it may be asking to save changes). Nothing was forced.")
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        guard relaunch, let url = request.bundleURL else {
            return ActionResult(action: action, success: true, message: "Quit \(request.name)")
        }
        try? await Task.sleep(nanoseconds: UInt64(relaunchDelay * 1_000_000_000))
        if let error = await sys.openApp(at: url) {
            return ActionResult(action: action, success: false, message: "Quit \(request.name), but reopening failed: \(error)")
        }
        return ActionResult(action: action, success: true, message: "Quit and reopened \(request.name)")
    }
}
