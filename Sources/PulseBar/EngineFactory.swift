import Foundation
import OptimizerCore
#if !PULSE_PREVIEW
import SystemMetrics
import OptimizerEngine
#endif

/// The one place where the concrete engine is chosen.
enum EngineFactory {
    enum Purpose {
        /// The running menu bar app. `monitorOnly` (`--monitor-only`) forces Monitor mode and disables
        /// automatic cleaning for this session without changing what is stored for the next launch.
        case app(monitorOnly: Bool)
        /// `--snapshot`: real metrics for rendering, but completely inert — see `make`.
        case snapshot
    }

    static func make(_ purpose: Purpose = .app(monitorOnly: false)) -> OptimizerEngineProtocol {
        #if PULSE_PREVIEW
        return PreviewEngine()
        #else
        switch purpose {
        case .app(let monitorOnly):
            if monitorOnly {
                return OptimizerEngine(metrics: SystemSampler(), store: SessionOverrideStore(base: DefaultsSettingsStore()))
            }
            return OptimizerEngine(metrics: SystemSampler())
        case .snapshot:
            // A snapshot run may happen while the real app is running. It must not act on any process,
            // must not persist settings, and above all must not "recover" (and wipe) the running
            // instance's crash-recovery journal — so it gets a no-op executor, an in-memory settings
            // store and a private journal file that is removed again.
            let journalURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("pulsebar-snapshot-\(ProcessInfo.processInfo.processIdentifier)-interventions.json")
            try? FileManager.default.removeItem(at: journalURL)
            return OptimizerEngine(metrics: SystemSampler(),
                                   executor: InertExecutor(),
                                   store: SessionOverrideStore(base: DefaultsSettingsStore(), persists: false),
                                   journal: InterventionJournal(fileURL: journalURL))
        }
        #endif
    }

    /// Removes the private journal a snapshot engine may have written.
    static func cleanUpSnapshotFiles() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pulsebar-snapshot-\(ProcessInfo.processInfo.processIdentifier)-interventions.json")
        try? FileManager.default.removeItem(at: url)
    }
}

#if !PULSE_PREVIEW
/// Loads the user's settings but forces Monitor mode with automatic cleaning off for this session.
/// What the user changes in Settings during the session is still saved (unless `persists` is false),
/// except that the stored mode / auto-clean switch stay as they were before the session.
private final class SessionOverrideStore: SettingsStoring {
    private let base: SettingsStoring
    private let persists: Bool
    private var storedMode: OptimizerMode = .balanced
    private var storedAutoClean = false

    init(base: SettingsStoring, persists: Bool = true) {
        self.base = base
        self.persists = persists
    }

    func load() -> OptimizerSettings {
        var s = base.load()
        storedMode = s.mode
        storedAutoClean = s.autoCleanCaches
        s.mode = .monitorOnly
        s.autoCleanCaches = false
        return s
    }

    func save(_ settings: OptimizerSettings) {
        guard persists else { return }
        var s = settings
        s.mode = storedMode
        s.autoCleanCaches = storedAutoClean
        base.save(s)
    }
}

/// Refuses everything. Used by `--snapshot` so that mode can never touch a process.
private final class InertExecutor: ActionExecuting {
    func execute(_ action: OptimizationAction) async -> ActionResult {
        ActionResult(action: action, success: false, message: "Snapshot mode: no actions are performed")
    }
}
#endif
