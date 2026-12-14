import AppKit
import Foundation

/// Thread-safe cache of the GUI apps NSWorkspace knows about, readable from the sampling queue.
///
/// Refresh strategy:
///  - NSWorkspace launch / terminate / activate notifications (delivered on the main queue) refresh immediately;
///  - a stale cache (> 5 s) triggers one async hop to the main queue — never a blocking one;
///  - if that hop hasn't run after 1 s (main thread busy, or no run loop at all as in unit tests),
///    the list is read synchronously on the calling thread instead. NSRunningApplication properties are
///    atomic, so that read is safe; it just may be as stale as the last main-run-loop turn.
final class AppDirectory: @unchecked Sendable {
    static let shared = AppDirectory()

    struct AppInfo {
        let name: String?
        let bundleID: String?
    }

    final class Snapshot: @unchecked Sendable {
        let byPID: [Int32: AppInfo]
        let byBundlePath: [String: Int32]
        let frontPID: Int32
        init(byPID: [Int32: AppInfo], byBundlePath: [String: Int32], frontPID: Int32) {
            self.byPID = byPID; self.byBundlePath = byBundlePath; self.frontPID = frontPID
        }
    }

    /// `var` only so tests can shorten the windows.
    static var staleNanos: UInt64 = 5 * 1_000_000_000
    static var hopTimeoutNanos: UInt64 = 1 * 1_000_000_000

    private let lock = NSLock()
    private var current: Snapshot?
    private var lastRefresh: UInt64 = 0
    private var hopQueued = false
    private var hopQueuedAt: UInt64 = 0
    private var observersInstalled = false
    /// Serialises `refreshNow` (main thread normally, the sampling thread in the fallback) and guards `cache`.
    private let refreshLock = NSLock()
    private var cache = AppFactsCache()

    private init() {}

    func snapshot() -> Snapshot {
        let now = uptimeNanos()
        lock.lock()
        let installObservers = !observersInstalled
        observersInstalled = true
        guard let cur = current else {
            lock.unlock()
            if installObservers { self.installObservers() }
            return refreshNow()
        }
        let stale = now &- lastRefresh >= Self.staleNanos
        var syncFallback = false
        var queueHop = false
        if stale && !Thread.isMainThread {
            if !hopQueued {
                hopQueued = true
                hopQueuedAt = now
                queueHop = true
            } else if now &- hopQueuedAt >= Self.hopTimeoutNanos {
                syncFallback = true
            }
        }
        lock.unlock()

        if installObservers { self.installObservers() }
        if stale && Thread.isMainThread { return refreshNow() }
        if queueHop {
            DispatchQueue.main.async { [self] in
                lock.lock(); hopQueued = false; lock.unlock()
                refreshNow()
            }
        }
        if syncFallback { return refreshNow() }
        return cur
    }

    private func installObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            // Singleton: observers live for the life of the process.
            _ = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name != NSWorkspace.didActivateApplicationNotification {
                    // The set of apps changed (and a pid may have been reused): ask again.
                    self.refreshLock.lock(); self.cache.invalidate(); self.refreshLock.unlock()
                }
                self.refreshNow()
            }
        }
    }

    /// The pid to report as frontmost. When this process itself is the active app (its menu bar popover
    /// or settings window is open) the app the user was working in keeps counting as frontmost —
    /// otherwise merely opening the popover would make that app a "background" app that may be
    /// throttled or frozen while the user is looking at it.
    static func effectiveFront(reported: Int32, ownPID: Int32, previous: Int32, isRunning: (Int32) -> Bool) -> Int32 {
        guard reported == ownPID, reported > 0 else { return reported }
        return previous > 0 && previous != ownPID && isRunning(previous) ? previous : reported
    }

    @discardableResult
    private func refreshNow() -> Snapshot {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        lock.lock()
        let previousFront = current?.frontPID ?? 0
        lock.unlock()
        let now = uptimeNanos()
        let snap: Snapshot = autoreleasepool {
            let workspace = NSWorkspace.shared
            var byPID: [Int32: AppInfo] = [:]
            var byBundlePath: [String: Int32] = [:]
            let reported = workspace.frontmostApplication?.processIdentifier ?? 0
            var seen: Set<Int32> = []
            for app in workspace.runningApplications {
                let pid = app.processIdentifier
                guard pid > 0 else { continue }
                seen.insert(pid)
                // `activationPolicy` is a synchronous round trip to launchservicesd per app; the answer
                // (and name / bundle) rarely changes, so it is asked once per pid and re-checked rarely.
                // The frontmost app is always re-checked if it is not known as an app yet.
                let facts = cache.facts(pid: pid, now: now, force: pid == reported && cache.isKnownNonApp(pid)) {
                    let policy = app.activationPolicy
                    return AppFactsCache.Facts(isApp: policy == .regular || policy == .accessory,
                                               name: app.localizedName, bundleID: app.bundleIdentifier,
                                               bundlePath: app.bundleURL?.path)
                }
                guard facts.isApp else { continue }
                byPID[pid] = AppInfo(name: facts.name, bundleID: facts.bundleID)
                if let path = facts.bundlePath, path.hasSuffix(".app") {
                    // Two instances of one bundle: keep the older (lower launch order ~ first seen).
                    if byBundlePath[path] == nil { byBundlePath[path] = pid }
                }
            }
            cache.prune(keeping: seen)
            let front = Self.effectiveFront(reported: reported, ownPID: getpid(), previous: previousFront,
                                            isRunning: { byPID[$0] != nil })
            return Snapshot(byPID: byPID, byBundlePath: byBundlePath, frontPID: front > 0 ? front : 0)
        }
        lock.lock()
        current = snap
        lastRefresh = uptimeNanos()
        lock.unlock()
        return snap
    }
}

/// Per-pid memo of what NSRunningApplication said, so a refresh does not cost one XPC round trip per app.
/// Entries expire (an agent can turn itself into a regular app), are dropped when the pid is gone, and
/// the whole cache is invalidated on launch / terminate notifications.
struct AppFactsCache {
    struct Facts: Equatable {
        var isApp: Bool
        var name: String?
        var bundleID: String?
        var bundlePath: String?
    }

    /// Apps are re-checked rarely; processes that were *not* apps a little more often.
    var appTTLNanos: UInt64 = 300 * 1_000_000_000
    var nonAppTTLNanos: UInt64 = 30 * 1_000_000_000
    private var entries: [Int32: (facts: Facts, at: UInt64)] = [:]

    var count: Int { entries.count }

    func isKnownNonApp(_ pid: Int32) -> Bool { entries[pid].map { !$0.facts.isApp } ?? false }

    mutating func facts(pid: Int32, now: UInt64, force: Bool = false, fetch: () -> Facts) -> Facts {
        if !force, let e = entries[pid], now &- e.at < (e.facts.isApp ? appTTLNanos : nonAppTTLNanos) { return e.facts }
        let f = fetch()
        entries[pid] = (f, now)
        return f
    }

    mutating func prune(keeping pids: Set<Int32>) {
        if entries.count != pids.count || entries.keys.contains(where: { !pids.contains($0) }) {
            entries = entries.filter { pids.contains($0.key) }
        }
    }

    mutating func invalidate() { entries.removeAll(keepingCapacity: true) }
}
