import Foundation
import UserNotifications
import OptimizerCore

/// Posts user notifications for notable transitions. Rate limited: one per kind per 10 minutes.
/// Inert when the process is not running from a real .app bundle (UNUserNotificationCenter would crash).
@MainActor
final class Notifier {
    enum Kind: String { case pressure, critical, automatic }

    static var isRealAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }
    /// `--no-notifications` keeps test runs from triggering the system permission prompt.
    static let isAvailable: Bool = isRealAppBundle && !CommandLine.arguments.contains("--no-notifications")

    private var lastPosted: [Kind: Date] = [:]
    private var authRequested = false
    private var authorized = false
    private var primed = false
    private var lastPressure: PressureLevel = .normal
    private var knownCritical: Set<String> = []
    private var lastActivityDate = Date.distantPast
    private var lastManaged = 0
    private let minInterval: TimeInterval = 600

    func evaluate(new: EngineState, settings: OptimizerSettings) {
        let pressure = new.snapshot.memory.pressure
        let critical = Set(new.recommendations.filter { $0.severity == .critical }.map(\.id))
        let managed = new.throttled.count + new.frozen.count
        let newestActivity = new.activity.first?.date ?? lastActivityDate
        defer {
            lastPressure = pressure; knownCritical = critical; lastManaged = managed
            lastActivityDate = max(lastActivityDate, newestActivity); primed = true
        }
        // First state only establishes the baseline.
        guard primed, settings.notificationsEnabled, Self.isAvailable else { return }

        if pressure > lastPressure, pressure >= .warning {
            post(.pressure,
                 title: pressure == .critical ? "Memory pressure is critical" : "Memory pressure is rising",
                 body: "Swap in use: \(Fmt.bytes(new.snapshot.memory.swapUsed)). Open PulseBar to see what is holding memory.")
        }
        if let rec = new.recommendations.first(where: { $0.severity == .critical && !knownCritical.contains($0.id) }) {
            post(.critical, title: rec.title, body: rec.detail)
        }
        if managed > lastManaged,
           let entry = new.activity.first(where: { $0.automatic && $0.success && $0.date > lastActivityDate }) {
            post(.automatic, title: entry.title, body: entry.detail)
        }
    }

    private func post(_ kind: Kind, title: String, body: String) {
        let now = Date()
        if let last = lastPosted[kind], now.timeIntervalSince(last) < minInterval { return }
        lastPosted[kind] = now
        let center = UNUserNotificationCenter.current()
        let send: @Sendable () -> Void = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: "pulsebar.\(kind.rawValue)", content: content, trigger: nil))
        }
        if authorized { send(); return }
        guard !authRequested else { return }
        authRequested = true
        // Lazy: the permission prompt appears the first time there is something to say, never at launch.
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in
                self.authorized = granted
                if granted { send() }
            }
        }
    }
}
