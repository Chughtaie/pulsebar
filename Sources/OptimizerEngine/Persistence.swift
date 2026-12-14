import Foundation
import OptimizerCore

// MARK: - Settings

/// Settings as one JSON blob in UserDefaults. Decoding is tolerant: keys missing from the stored
/// JSON (older versions) take their defaults, unknown keys are ignored, and a key whose stored value
/// no longer decodes (e.g. a removed enum case) falls back to its default without losing the rest.
public final class DefaultsSettingsStore: SettingsStoring, @unchecked Sendable {
    public static let defaultKey = "pulsebar.settings"
    private let defaults: UserDefaults
    private let key: String

    /// - Parameter suiteName: nil = `UserDefaults.standard`.
    public init(suiteName: String? = nil, key: String = DefaultsSettingsStore.defaultKey) {
        self.defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.key = key
    }

    public func load() -> OptimizerSettings {
        guard let data = defaults.data(forKey: key) else { return OptimizerSettings() }
        return Self.decodeTolerantly(data)
    }

    public func save(_ settings: OptimizerSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    static func decodeTolerantly(_ data: Data) -> OptimizerSettings {
        let fallback = OptimizerSettings()
        guard let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let baseData = try? JSONEncoder().encode(fallback),
              let base = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any] else { return fallback }
        func decode(_ object: [String: Any]) -> OptimizerSettings? {
            guard let d = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return try? JSONDecoder().decode(OptimizerSettings.self, from: d)
        }
        var merged = base
        for (k, v) in stored where base[k] != nil && !(v is NSNull) { merged[k] = v }
        if let all = decode(merged) { return all }
        // Something does not decode: apply keys one at a time and keep the ones that work.
        var good = base
        for (k, v) in stored where base[k] != nil && !(v is NSNull) {
            var trial = good
            trial[k] = v
            if decode(trial) != nil { good = trial }
        }
        return decode(good) ?? fallback
    }
}

// MARK: - Intervention journal

/// On-disk record of the processes PulseBar has throttled or frozen, so a crash can never leave an
/// app frozen forever: the next launch reads this and thaws / unthrottles whatever still matches
/// (pid + start time). The engine writes the journal BEFORE it sends SIGSTOP.
/// Also carries the engine's tiny bit of persistent bookkeeping (last auto-clean dates).
public final class InterventionJournal: @unchecked Sendable {
    public struct Contents: Codable, Equatable, Sendable {
        public var throttled: [ProcessIdentity] = []
        public var frozen: [ProcessIdentity] = []
        public var lastAutoClean: Date?
        public var lastLowDiskClean: Date?
        public init() {}
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            throttled = (try? c.decodeIfPresent([ProcessIdentity].self, forKey: .throttled)) ?? []
            frozen = (try? c.decodeIfPresent([ProcessIdentity].self, forKey: .frozen)) ?? []
            lastAutoClean = (try? c.decodeIfPresent(Date.self, forKey: .lastAutoClean)) ?? nil
            lastLowDiskClean = (try? c.decodeIfPresent(Date.self, forKey: .lastLowDiskClean)) ?? nil
        }
    }

    public let fileURL: URL
    private let lock = NSLock()
    private var cached: Contents?
    /// The in-memory copy holds changes that never reached the disk (the last write failed).
    private var unpersisted = false

    /// ~/Library/Application Support/PulseBar/interventions.json
    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("PulseBar", isDirectory: true).appendingPathComponent("interventions.json")
    }

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
    }

    deinit {
        if lockFD >= 0 { close(lockFD) }      // closing the descriptor releases the flock
    }

    private var lockFD: Int32 = -1
    /// Set when another live journal object (normally another process) holds the ownership lock.
    private var readOnly = false

    /// Takes an advisory lock (`<file>.lock`, flock) that is held until this object is deallocated or the
    /// process dies. The engine calls this once on start. Returns false when someone else holds it; from
    /// then on this object never writes the file (every `update` reports failure, so nothing is frozen on
    /// the strength of a record that was not persisted). If the lock file cannot even be created the
    /// journal behaves as before (true): the write itself will report the problem.
    @discardableResult
    public func claimOwnership() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if lockFD >= 0 { return true }
        if readOnly { return false }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(fileURL.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            readOnly = true
            return false
        }
        lockFD = fd
        return true
    }

    public func load() -> Contents {
        lock.lock(); defer { lock.unlock() }
        return loadLocked()
    }

    /// Mutates and persists atomically. Returns false if the file could not be written
    /// (the in-memory copy is still updated).
    @discardableResult
    public func update(_ body: (inout Contents) -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var contents = loadLocked()
        let before = contents
        body(&contents)
        // Skipping the write is only correct while the file is known to hold `before`. After a failed
        // write it does not, so "nothing changed" must not be reported as "persisted".
        if contents == before && !unpersisted && FileManager.default.fileExists(atPath: fileURL.path) { return true }
        cached = contents
        if readOnly { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(contents).write(to: fileURL, options: .atomic)
            unpersisted = false
            return true
        } catch {
            unpersisted = true
            return false
        }
    }

    @discardableResult public func markThrottled(_ id: ProcessIdentity) -> Bool {
        update { if !$0.throttled.contains(id) { $0.throttled.append(id) } }
    }
    @discardableResult public func unmarkThrottled(_ id: ProcessIdentity) -> Bool {
        update { $0.throttled.removeAll { $0 == id } }
    }
    @discardableResult public func markFrozen(_ id: ProcessIdentity) -> Bool {
        update { if !$0.frozen.contains(id) { $0.frozen.append(id) } }
    }
    @discardableResult public func unmarkFrozen(_ id: ProcessIdentity) -> Bool {
        update { $0.frozen.removeAll { $0 == id } }
    }

    private func loadLocked() -> Contents {
        if let cached { return cached }
        var contents = Contents()
        if let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode(Contents.self, from: data) {
            contents = decoded
        }
        cached = contents
        return contents
    }
}
