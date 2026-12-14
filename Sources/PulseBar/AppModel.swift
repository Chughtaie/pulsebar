import SwiftUI
import AppKit
import OptimizerCore

struct Confirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirmTitle: String
    var destructive: Bool
    var perform: () -> Void
}

struct Toast: Equatable {
    var id = UUID()
    var text: String
    var success: Bool
}

enum Route: Equatable { case dashboard, cleaner }

/// Single source of truth for the UI. Talks only to `OptimizerEngineProtocol`.
@MainActor
final class AppModel: ObservableObject {
    let engine: OptimizerEngineProtocol
    let cleaner: CleanerModel
    let notifier = Notifier()

    /// The state the SwiftUI dashboard renders. Only refreshed while the popover is visible.
    @Published private(set) var state: EngineState
    @Published var settings: OptimizerSettings {
        didSet {
            guard settings != oldValue else { return }
            engine.settings = settings
            onStatusInputsChange?(latest, settings)
        }
    }
    /// Live CPU / memory widgets on the desktop (a UI preference, kept in UserDefaults).
    @Published var desktopWidgetsEnabled = DesktopWidgetController.enabledByDefault {
        didSet {
            guard desktopWidgetsEnabled != oldValue else { return }
            UserDefaults.standard.set(desktopWidgetsEnabled, forKey: DesktopWidgetController.defaultsKey)
            onDesktopWidgetsChange?(desktopWidgetsEnabled)
        }
    }
    var onDesktopWidgetsChange: ((Bool) -> Void)?
    @Published var confirmation: Confirmation?
    @Published var toast: Toast?
    @Published var route: Route = .dashboard
    @Published var optimizing = false

    /// Called for every engine update (and settings change) so the status item can refresh cheaply.
    var onStatusInputsChange: ((EngineState, OptimizerSettings) -> Void)?
    var openSettings: () -> Void = {}

    /// Most recent engine state, published to SwiftUI only when someone is looking.
    private(set) var latest: EngineState
    private var publishScheduled = false
    private var toastTask: Task<Void, Never>?

    var dashboardVisible = false {
        didSet { if dashboardVisible && !oldValue { publishNow() } }
    }

    init(engine: OptimizerEngineProtocol) {
        self.engine = engine
        self.state = engine.state
        self.latest = engine.state
        self.settings = engine.settings
        self.cleaner = CleanerModel(engine: engine)
        engine.onStateChange = { [weak self] s in
            MainActor.assumeIsolated { self?.ingest(s) }
        }
    }

    // MARK: State flow

    private func ingest(_ s: EngineState) {
        notifier.evaluate(new: s, settings: settings)
        latest = s
        onStatusInputsChange?(s, settings)
        guard dashboardVisible, !publishScheduled else { return }
        // Coalesce bursts (several callbacks in one runloop turn) into a single SwiftUI update.
        publishScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishScheduled = false
            if self.dashboardVisible { self.publishNow() }
        }
    }

    func publishNow() {
        if state != latest { state = latest }
    }

    /// Pull the current engine state synchronously (used by snapshots and at launch).
    func refreshFromEngine() {
        latest = engine.state
        publishNow()
        onStatusInputsChange?(latest, settings)
    }

    // MARK: Names

    func displayName(for id: ProcessIdentity) -> String {
        guard let p = latest.snapshot.processes.first(where: { $0.identity == id }) else { return "process \(id.pid)" }
        if p.appPID == p.pid, let n = p.appName { return n }
        return p.name
    }

    // MARK: Actions

    /// Entry point for every user-initiated action: asks first when the action is not reversible.
    func request(_ action: OptimizationAction, title: String? = nil) {
        switch action {
        case .quitApp(let id, let relaunch):
            let n = displayName(for: id)
            confirmation = Confirmation(
                title: relaunch ? "Quit and relaunch “\(n)”?" : "Quit “\(n)”?",
                message: relaunch
                    ? "\(n) will be asked to quit and is then reopened. Unsaved changes may be lost if it does not offer to save them."
                    : "\(n) will be asked to quit. Unsaved changes may be lost if it does not offer to save them.",
                confirmTitle: relaunch ? "Quit & Relaunch" : "Quit", destructive: false,
                perform: { [weak self] in self?.run([action]) })
        case .terminate(let id, let force):
            let n = displayName(for: id)
            confirmation = Confirmation(
                title: force ? "Force quit “\(n)”?" : "Terminate “\(n)”?",
                message: force
                    ? "\(n) is killed immediately. Any unsaved changes are lost."
                    : "\(n) is asked to terminate. Unsaved changes may be lost.",
                confirmTitle: force ? "Force Quit" : "Terminate", destructive: true,
                perform: { [weak self] in self?.run([action]) })
        case .purgeFileCache:
            confirmation = Confirmation(
                title: "Free the file cache?",
                message: "macOS will ask for an administrator password, then runs /usr/sbin/purge. "
                    + "Cached files are simply re-read from disk when needed, so apps may feel slower for a moment.",
                confirmTitle: "Continue", destructive: false,
                perform: { [weak self] in self?.run([action]) })
        default:
            run([action])
        }
    }

    /// Runs actions without confirmation (reversible ones, or after the user confirmed).
    func run(_ actions: [OptimizationAction]) {
        guard !actions.isEmpty else { return }
        let engine = self.engine
        Task { @MainActor in
            var results: [ActionResult] = []
            for a in actions { results.append(await engine.perform(a)) }
            let failed = results.filter { !$0.success }
            if let f = failed.first {
                self.show(failed.count == 1 ? f.message : "\(failed.count) of \(results.count) actions failed. \(f.message)", success: false)
            } else if results.count == 1 {
                self.show(results[0].message, success: true)
            } else {
                self.show("Done — \(results.count) processes updated.", success: true)
            }
        }
    }

    func optimizeNow() {
        guard !optimizing else { return }
        optimizing = true
        let engine = self.engine
        Task { @MainActor in
            let results = await engine.optimizeNow()
            self.optimizing = false
            let ok = results.filter(\.success).count
            if results.isEmpty {
                self.show("Nothing to do — no background process needs taming right now.", success: true)
            } else if ok == results.count {
                self.show("Optimized: \(ok) action\(ok == 1 ? "" : "s") applied. \(results[0].message)\(ok > 1 ? " and more" : "").", success: true)
            } else {
                self.show("\(ok) of \(results.count) actions applied. \(results.first { !$0.success }?.message ?? "")", success: false)
            }
        }
    }

    func restoreAll() {
        let engine = self.engine
        Task { @MainActor in
            await engine.restoreAll()
            self.show("Restored all throttled and frozen processes.", success: true)
        }
    }

    func show(_ text: String, success: Bool) {
        let t = Toast(text: text, success: success)
        toast = t
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled, self?.toast?.id == t.id { self?.toast = nil }
        }
    }
}

// MARK: - Storage cleaner state

@MainActor
final class CleanerModel: ObservableObject {
    enum Phase: Equatable { case idle, scanning, results, cleaning, done(CleanResult) }

    @Published var phase: Phase = .idle
    @Published var items: [CleanableItem] = []
    @Published var selected: Set<String> = []
    private let engine: OptimizerEngineProtocol

    init(engine: OptimizerEngineProtocol) { self.engine = engine }

    var grouped: [(category: CleanCategory, items: [CleanableItem])] {
        CleanCategory.allCases.compactMap { c in
            let its = items.filter { $0.category == c }.sorted { $0.sizeBytes > $1.sizeBytes }
            return its.isEmpty ? nil : (c, its)
        }
    }
    var selectedItems: [CleanableItem] { items.filter { selected.contains($0.id) } }
    var selectedBytes: UInt64 { selectedItems.map(\.sizeBytes).reduce(0, +) }
    var totalBytes: UInt64 { items.map(\.sizeBytes).reduce(0, +) }

    func scan() async {
        guard phase != .scanning, phase != .cleaning else { return }
        phase = .scanning
        let found = await engine.scanStorage()
        items = found
        // Items whose owning app is running are never preselected.
        selected = Set(found.filter { !$0.inUse }.map(\.id))
        phase = .results
    }

    func clean() async {
        let toClean = selectedItems
        guard !toClean.isEmpty, phase == .results else { return }
        phase = .cleaning
        let result = await engine.clean(toClean)
        phase = .done(result)
    }

    func toggle(_ item: CleanableItem) {
        if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
    }

    func setCategory(_ items: [CleanableItem], on: Bool) {
        for i in items { if on { selected.insert(i.id) } else { selected.remove(i.id) } }
    }
}
