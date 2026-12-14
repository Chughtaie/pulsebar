// SHARED CONTRACT — owned by the lead. Agents: do not change existing declarations.
import Foundation

/// Implemented by `SystemSampler` (SystemMetrics target). Stateful: rates and CPU usage are deltas since the previous call.
/// Called from one serial background queue every `sampleInterval`. Must be cheap (< ~30 ms, no subprocesses).
public protocol MetricsProviding: AnyObject {
    func sample() -> SystemSnapshot
}

/// Mutable facts the policy needs between samples. Owned by the engine.
public struct PolicyState: Equatable, Sendable {
    /// When each process first exceeded the CPU hog threshold (cleared once it drops below).
    public var hogSince: [ProcessIdentity: Date] = [:]
    public var throttled: Set<ProcessIdentity> = []
    public var frozen: Set<ProcessIdentity> = []
    /// Identities the user manually un-throttled / thawed: policy must not touch them again.
    public var userOverrides: Set<ProcessIdentity> = []
    public init() {}
}

public struct PolicyDecision: Equatable, Sendable {
    public var actions: [OptimizationAction] = []
    public var recommendations: [Recommendation] = []
    public var healthScore: Int = 100
    public init() {}
}

/// Pure decision logic — no side effects, no system calls. Implemented by `OptimizationPolicy` (OptimizerEngine target).
public protocol PolicyDeciding {
    /// May update `state.hogSince`. Must NOT add to throttled/frozen — the engine does that after the action succeeds.
    func decide(snapshot: SystemSnapshot, settings: OptimizerSettings, state: inout PolicyState) -> PolicyDecision
}

/// Performs actions against the real system. Implemented by `SystemActionExecutor` (OptimizerEngine target).
public protocol ActionExecuting: AnyObject {
    func execute(_ action: OptimizationAction) async -> ActionResult
}

/// Implemented by `StorageCleaner` (OptimizerEngine target). `roots` are injectable so tests never touch real user data.
public protocol StorageCleaning: AnyObject {
    func scan() async -> [CleanableItem]
    func clean(_ items: [CleanableItem]) async -> CleanResult
}

/// Persists settings and crash-recovery state. Implemented by `DefaultsSettingsStore` (OptimizerEngine target).
public protocol SettingsStoring: AnyObject {
    func load() -> OptimizerSettings
    func save(_ settings: OptimizerSettings)
}

/// The single object the UI talks to. Implemented by `OptimizerEngine` (OptimizerEngine target).
/// All methods are safe to call from the main thread; `onStateChange` is always delivered on the main queue.
public protocol OptimizerEngineProtocol: AnyObject {
    var settings: OptimizerSettings { get set }      // setting persists and applies immediately
    var onStateChange: ((EngineState) -> Void)? { get set }
    var state: EngineState { get }
    func start()
    /// Stops sampling AND restores everything (unthrottle + thaw). Call on app termination.
    func stop()
    /// Manual action from the UI. Marks unthrottle/thaw as a user override.
    @discardableResult func perform(_ action: OptimizationAction) async -> ActionResult
    /// One-click: run the policy right now with aggressive thresholds and apply all reversible actions.
    @discardableResult func optimizeNow() async -> [ActionResult]
    /// Unthrottle and thaw everything this app has touched.
    func restoreAll() async
    func scanStorage() async -> [CleanableItem]
    func clean(_ items: [CleanableItem]) async -> CleanResult
}

// The concrete engine is wired in Sources/PulseBar/EngineFactory.swift (lead-owned).

// MARK: - Formatting helpers shared by engine messages and UI

public enum Fmt {
    public static func bytes(_ b: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(b); var i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return i < 2 ? String(format: "%.0f %@", v, units[i]) : String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }
    public static func percent(_ fraction: Double) -> String { String(format: "%.0f%%", max(0, fraction) * 100) }
}
