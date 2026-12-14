// SHARED CONTRACT — owned by the lead. Agents: do not change existing declarations.
// If you need something added, add it in your own file via an extension, or report it.
import Foundation

// MARK: - CPU

public enum CoreKind: String, Codable, Sendable { case performance, efficiency, unknown }

public struct CoreUsage: Identifiable, Equatable, Sendable {
    public let id: Int
    public let usage: Double          // 0...1 over the last sample interval
    public let kind: CoreKind
    public init(id: Int, usage: Double, kind: CoreKind) { self.id = id; self.usage = usage; self.kind = kind }
}

public enum ThermalLevel: Int, Codable, Sendable, Comparable {
    case nominal = 0, fair, serious, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct CPUSnapshot: Equatable, Sendable {
    public var totalUsage: Double     // 0...1 across all cores
    public var userUsage: Double      // 0...1
    public var systemUsage: Double    // 0...1
    public var perCore: [CoreUsage]
    public var loadAverage: [Double]  // 1, 5, 15 min
    public var thermal: ThermalLevel
    public init(totalUsage: Double = 0, userUsage: Double = 0, systemUsage: Double = 0,
                perCore: [CoreUsage] = [], loadAverage: [Double] = [0, 0, 0], thermal: ThermalLevel = .nominal) {
        self.totalUsage = totalUsage; self.userUsage = userUsage; self.systemUsage = systemUsage
        self.perCore = perCore; self.loadAverage = loadAverage; self.thermal = thermal
    }
}

// MARK: - Memory

public enum PressureLevel: Int, Codable, Sendable, Comparable {
    case normal = 0, warning, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// All sizes in bytes. Mirrors Activity Monitor's Memory tab.
public struct MemorySnapshot: Equatable, Sendable {
    public var total: UInt64
    public var used: UInt64           // app + wired + compressed
    public var appMemory: UInt64
    public var wired: UInt64
    public var compressed: UInt64     // physical RAM occupied by the compressor
    public var cachedFiles: UInt64    // reclaimable file cache
    public var free: UInt64
    public var pressure: PressureLevel
    public var swapTotal: UInt64
    public var swapUsed: UInt64
    /// Bytes/sec written to / read from swap over the last interval (0 on first sample).
    public var swapOutRate: Double
    public var swapInRate: Double
    public init(total: UInt64 = 0, used: UInt64 = 0, appMemory: UInt64 = 0, wired: UInt64 = 0,
                compressed: UInt64 = 0, cachedFiles: UInt64 = 0, free: UInt64 = 0,
                pressure: PressureLevel = .normal, swapTotal: UInt64 = 0, swapUsed: UInt64 = 0,
                swapOutRate: Double = 0, swapInRate: Double = 0) {
        self.total = total; self.used = used; self.appMemory = appMemory; self.wired = wired
        self.compressed = compressed; self.cachedFiles = cachedFiles; self.free = free
        self.pressure = pressure; self.swapTotal = swapTotal; self.swapUsed = swapUsed
        self.swapOutRate = swapOutRate; self.swapInRate = swapInRate
    }
    public var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
    public var swapFraction: Double { swapTotal == 0 ? 0 : Double(swapUsed) / Double(swapTotal) }
}

// MARK: - Disk

public struct DiskSnapshot: Equatable, Sendable {
    public var total: UInt64
    /// Space available for important usage (includes purgeable), like Finder shows.
    public var available: UInt64
    public var readBytesPerSec: Double
    public var writeBytesPerSec: Double
    public init(total: UInt64 = 0, available: UInt64 = 0, readBytesPerSec: Double = 0, writeBytesPerSec: Double = 0) {
        self.total = total; self.available = available
        self.readBytesPerSec = readBytesPerSec; self.writeBytesPerSec = writeBytesPerSec
    }
    public var usedFraction: Double { total == 0 ? 0 : 1 - Double(available) / Double(total) }
}

// MARK: - Processes

/// pid + start time, so a recycled pid is never mistaken for the original process.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public let pid: Int32
    public let startTime: TimeInterval   // seconds since 1970
    public init(pid: Int32, startTime: TimeInterval) { self.pid = pid; self.startTime = startTime }
}

public struct ProcessSample: Identifiable, Equatable, Sendable {
    public var identity: ProcessIdentity
    public var id: ProcessIdentity { identity }
    public var pid: Int32 { identity.pid }
    public var ppid: Int32
    public var name: String              // executable name
    /// pid of the GUI app this process belongs to (itself if it is the app; 0 if none, e.g. daemons / CLI tools).
    public var appPID: Int32
    public var appName: String?          // localized name of the owning app, if any
    public var bundleID: String?         // bundle id of the owning app, if any
    public var isOwnedByCurrentUser: Bool
    /// True if this process or its owning app is the frontmost app.
    public var isFrontmost: Bool
    public var cpuPercent: Double        // 100 == one full core
    public var residentBytes: UInt64
    /// phys_footprint: what Activity Monitor calls "Memory". footprint - resident ≈ compressed + swapped.
    public var footprintBytes: UInt64
    public init(identity: ProcessIdentity, ppid: Int32, name: String, appPID: Int32 = 0, appName: String? = nil,
                bundleID: String? = nil, isOwnedByCurrentUser: Bool = true, isFrontmost: Bool = false,
                cpuPercent: Double = 0, residentBytes: UInt64 = 0, footprintBytes: UInt64 = 0) {
        self.identity = identity; self.ppid = ppid; self.name = name; self.appPID = appPID
        self.appName = appName; self.bundleID = bundleID; self.isOwnedByCurrentUser = isOwnedByCurrentUser
        self.isFrontmost = isFrontmost; self.cpuPercent = cpuPercent
        self.residentBytes = residentBytes; self.footprintBytes = footprintBytes
    }
    /// Memory not currently resident (compressed or swapped out). Clamped at 0.
    public var nonResidentBytes: UInt64 { footprintBytes > residentBytes ? footprintBytes - residentBytes : 0 }
}

// MARK: - Whole system

public struct SystemSnapshot: Equatable, Sendable {
    public var timestamp: Date
    public var cpu: CPUSnapshot
    public var memory: MemorySnapshot
    public var disk: DiskSnapshot
    /// Every process visible to the current user (unsorted).
    public var processes: [ProcessSample]
    public init(timestamp: Date = Date(), cpu: CPUSnapshot = .init(), memory: MemorySnapshot = .init(),
                disk: DiskSnapshot = .init(), processes: [ProcessSample] = []) {
        self.timestamp = timestamp; self.cpu = cpu; self.memory = memory; self.disk = disk; self.processes = processes
    }
}

// MARK: - Settings

public enum OptimizerMode: String, Codable, CaseIterable, Sendable {
    case monitorOnly   // never act automatically
    case balanced      // reversible automatic actions only (throttle / unthrottle)
    case aggressive    // lower thresholds, plus freeze of user-chosen apps under memory pressure
}

public enum MenuBarMetric: String, Codable, CaseIterable, Sendable { case cpu, memory, swap, disk, pressureDot }

public struct OptimizerSettings: Codable, Equatable, Sendable {
    public var mode: OptimizerMode = .balanced
    public var sampleInterval: TimeInterval = 2.0
    // CPU: move sustained background hogs to efficiency cores (reversible).
    public var autoThrottleCPU: Bool = true
    public var cpuHogPercent: Double = 80          // of one core
    public var cpuHogSustainSeconds: TimeInterval = 30
    // Memory
    public var memoryHogBytes: UInt64 = 1_500_000_000
    /// Bundle ids the user allows to be frozen (SIGSTOP) while in the background under memory pressure.
    public var freezableBundleIDs: [String] = []
    // Storage: deleting is never on by default.
    public var autoCleanCaches: Bool = false
    public var autoCleanMinAgeDays: Int = 7
    public var lowDiskFraction: Double = 0.10      // warn / auto-clean when available < this fraction
    /// Process names or bundle ids that must never be touched automatically.
    public var protectedNames: [String] = []
    public var notificationsEnabled: Bool = true
    public var menuBarMetrics: [MenuBarMetric] = [.pressureDot, .cpu, .memory, .swap]
    public init() {}
}

// MARK: - Actions

public enum OptimizationAction: Equatable, Sendable {
    /// Put process in Darwin background QoS (efficiency cores, low IO priority). Reversible.
    case throttle(ProcessIdentity)
    case unthrottle(ProcessIdentity)
    /// SIGSTOP / SIGCONT.
    case freeze(ProcessIdentity)
    case thaw(ProcessIdentity)
    /// Graceful quit of a GUI app (pid of the app). `relaunch` reopens it afterwards — this is the
    /// only real way to get an app's swapped memory back.
    case quitApp(ProcessIdentity, relaunch: Bool)
    /// SIGTERM, or SIGKILL when force. Manual only — never issued by policy.
    case terminate(ProcessIdentity, force: Bool)
    /// Runs /usr/sbin/purge through a macOS administrator prompt. Manual only.
    case purgeFileCache
}

public struct ActionResult: Equatable, Sendable {
    public var action: OptimizationAction
    public var success: Bool
    public var message: String
    public init(action: OptimizationAction, success: Bool, message: String) {
        self.action = action; self.success = success; self.message = message
    }
}

public struct ActivityEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var date: Date
    public var title: String        // e.g. "Throttled Google Chrome Helper"
    public var detail: String
    public var automatic: Bool
    public var success: Bool
    public init(id: UUID = UUID(), date: Date = Date(), title: String, detail: String, automatic: Bool, success: Bool) {
        self.id = id; self.date = date; self.title = title; self.detail = detail
        self.automatic = automatic; self.success = success
    }
}

public enum Severity: Int, Codable, Sendable, Comparable {
    case info = 0, warning, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Something the user should look at; optionally with a one-click fix.
public struct Recommendation: Identifiable, Equatable, Sendable {
    public var id: String           // stable across samples, e.g. "swap-heavy-<pid>"
    public var severity: Severity
    public var title: String
    public var detail: String
    public var actionTitle: String?
    public var action: OptimizationAction?
    public init(id: String, severity: Severity, title: String, detail: String,
                actionTitle: String? = nil, action: OptimizationAction? = nil) {
        self.id = id; self.severity = severity; self.title = title; self.detail = detail
        self.actionTitle = actionTitle; self.action = action
    }
}

// MARK: - Storage cleaning

public enum CleanCategory: String, Codable, CaseIterable, Sendable {
    case appCaches, logs, xcodeDerivedData, xcodeDeviceSupport, simulatorCaches, developerToolCaches, trash
}

public struct CleanableItem: Identifiable, Equatable, Sendable {
    public var id: String { url.path }
    public var category: CleanCategory
    public var displayName: String
    public var url: URL
    public var sizeBytes: UInt64
    public var lastModified: Date?
    /// True when the owning app is running — such items are skipped by automatic cleaning.
    public var inUse: Bool
    public init(category: CleanCategory, displayName: String, url: URL, sizeBytes: UInt64, lastModified: Date?, inUse: Bool) {
        self.category = category; self.displayName = displayName; self.url = url
        self.sizeBytes = sizeBytes; self.lastModified = lastModified; self.inUse = inUse
    }
}

public struct CleanResult: Equatable, Sendable {
    public var freedBytes: UInt64
    public var removedCount: Int
    public var failures: [String]   // human readable, one per failed item
    public init(freedBytes: UInt64 = 0, removedCount: Int = 0, failures: [String] = []) {
        self.freedBytes = freedBytes; self.removedCount = removedCount; self.failures = failures
    }
}

// MARK: - Engine state (what the UI renders)

public struct MetricHistory: Equatable, Sendable {
    /// Oldest first, capped (120 points). Values 0...1.
    public var cpu: [Double] = []
    public var memory: [Double] = []
    public var swap: [Double] = []
    public init() {}
}

public struct EngineState: Equatable, Sendable {
    public var snapshot: SystemSnapshot = .init()
    public var history: MetricHistory = .init()
    public var throttled: Set<ProcessIdentity> = []
    public var frozen: Set<ProcessIdentity> = []
    /// Newest first, capped (200).
    public var activity: [ActivityEntry] = []
    /// Most severe first.
    public var recommendations: [Recommendation] = []
    /// 0 (bad) ... 100 (great).
    public var healthScore: Int = 100
    public init() {}
}
