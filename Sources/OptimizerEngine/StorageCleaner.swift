import AppKit
import Foundation
import OptimizerCore

/// Finds and removes regenerable junk under the user's home directory.
///
/// Safety model: the cleaner only ever deletes inside its own fixed list of *roots* (below).
/// `clean` re-derives everything from the URL it is handed — it resolves symlinks with realpath(3),
/// requires the result to sit strictly inside a root (and inside home), refuses symlinks, refuses the
/// container roots themselves and refuses deny-listed caches. Nothing in a `CleanableItem` other than
/// its URL is trusted.
public final class StorageCleaner: StorageCleaning, @unchecked Sendable {
    // MARK: Roots

    enum RootMode {
        /// Every top-level entry is its own item (e.g. ~/Library/Caches/*). The root itself is never deletable.
        case children
        /// The directory is one item; cleaning empties it but keeps the directory (e.g. ~/.Trash).
        case whole
    }

    struct Root {
        var relativePath: String
        var category: CleanCategory
        var mode: RootMode
        /// For `.children`: keep the (emptied) item directory instead of removing it.
        var keepItemDirectory = false
        var displayName: String? = nil
    }

    static let roots: [Root] = [
        Root(relativePath: "Library/Caches", category: .appCaches, mode: .children, keepItemDirectory: true),
        Root(relativePath: "Library/Logs", category: .logs, mode: .children),
        Root(relativePath: "Library/Developer/Xcode/DerivedData", category: .xcodeDerivedData, mode: .children),
        Root(relativePath: "Library/Developer/Xcode/iOS DeviceSupport", category: .xcodeDeviceSupport, mode: .children),
        Root(relativePath: "Library/Developer/Xcode/watchOS DeviceSupport", category: .xcodeDeviceSupport, mode: .children),
        Root(relativePath: "Library/Developer/Xcode/tvOS DeviceSupport", category: .xcodeDeviceSupport, mode: .children),
        Root(relativePath: "Library/Developer/Xcode/visionOS DeviceSupport", category: .xcodeDeviceSupport, mode: .children),
        Root(relativePath: "Library/Developer/CoreSimulator/Caches", category: .simulatorCaches, mode: .whole, displayName: "Simulator caches"),
        Root(relativePath: ".npm/_cacache", category: .developerToolCaches, mode: .whole, displayName: "npm cache"),
        Root(relativePath: ".gradle/caches", category: .developerToolCaches, mode: .whole, displayName: "Gradle caches"),
        Root(relativePath: ".cache", category: .developerToolCaches, mode: .children),
        Root(relativePath: ".Trash", category: .trash, mode: .whole, displayName: "Trash"),
    ]

    /// Entries of ~/Library/Caches that are package-manager / build caches: listed as
    /// `.developerToolCaches` instead of `.appCaches` (so nothing is listed twice).
    static let developerCacheNames: Set<String> = [
        "homebrew", "pip", "yarn", "cocoapods", "go-build", "org.swift.swiftpm", "pnpm", "node-gyp",
        "typescript", "ms-playwright", "org.carthage.carthagekit", "bazel", "sccache", "ccache", "pypoetry", "uv",
    ]

    /// Caches that are never listed and never cleaned. Deleting these is known to cause sign-in
    /// prompts, iCloud / CloudKit re-syncs, HomeKit or Safari state loss, or they are protected by
    /// the system anyway. Matched case-insensitively against the top-level entry name under a root.
    static let deniedSubstrings = ["cloudkit", "keychain", "clouddocs", "familycircle", "pulsebar"]
    static let deniedPrefixes = [
        "com.apple.akd", "com.apple.ap.", "com.apple.bird", "com.apple.homekit", "com.apple.homed",
        "com.apple.icloud", "com.apple.safari", "com.apple.appstore", "com.apple.authkit",
        "com.apple.containermanagerd", "com.apple.nsurlsessiond", "com.apple.passd", "com.apple.mobileme",
        "com.apple.imfoundation", "com.apple.messages", "com.apple.findmy",
    ]

    static func isDenied(name: String) -> Bool {
        let n = name.lowercased()
        return deniedSubstrings.contains { n.contains($0) } || deniedPrefixes.contains { n.hasPrefix($0) }
    }

    /// ~/.cache entries that hold large downloaded models: listed, but never auto-cleaned.
    static let expensiveToRegenerate: Set<String> = ["huggingface", "torch", "whisper", "lm-studio", "ollama", "modelscope"]

    // MARK: Init

    private let home: URL
    private let runningBundleIDs: () -> [String]
    private let minItemBytes: UInt64
    private let scanTimeLimit: TimeInterval
    private let fm = FileManager.default

    /// Real locations under the current user's home directory.
    public convenience init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser,
                  runningBundleIDs: { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) })
    }

    /// - Parameters:
    ///   - home: directory treated as "~" (tests pass a temporary directory).
    ///   - runningBundleIDs: bundle ids of running apps, used for `inUse`.
    ///   - minItemBytes: smaller items are not reported.
    ///   - scanTimeLimit: the scan stops measuring after this long and returns what it has.
    public init(home: URL, runningBundleIDs: @escaping () -> [String],
                minItemBytes: UInt64 = 1_000_000, scanTimeLimit: TimeInterval = 30) {
        self.home = home
        self.runningBundleIDs = runningBundleIDs
        self.minItemBytes = minItemBytes
        self.scanTimeLimit = scanTimeLimit
    }

    // MARK: Scan

    private struct Candidate {
        var url: URL
        var category: CleanCategory
        var displayName: String
        var inUse: Bool
    }

    public func scan() async -> [CleanableItem] {
        let running = Set(runningBundleIDs().map { $0.lowercased() })
        let deadline = Date().addingTimeInterval(scanTimeLimit)
        let minBytes = minItemBytes
        return await Task.detached(priority: .utility) { [self] in
            let candidates = self.candidates(running: running)
            var items: [CleanableItem] = []
            await withTaskGroup(of: CleanableItem?.self) { group in
                var next = 0
                func addNext() {
                    guard next < candidates.count else { return }
                    let c = candidates[next]
                    next += 1
                    group.addTask {
                        if Task.isCancelled { return nil }
                        let m = Self.measure(c.url, deadline: deadline)
                        guard m.bytes >= minBytes else { return nil }
                        return CleanableItem(category: c.category, displayName: c.displayName, url: c.url,
                                             sizeBytes: m.bytes, lastModified: m.newest, inUse: c.inUse)
                    }
                }
                for _ in 0..<4 { addNext() }       // at most 4 directory walks at a time
                while let result = await group.next() {
                    if let result { items.append(result) }
                    if Task.isCancelled { group.cancelAll() } else { addNext() }
                }
            }
            return items.sorted { ($0.sizeBytes, $1.url.path) > ($1.sizeBytes, $0.url.path) }
        }.value
    }

    private func candidates(running: Set<String>) -> [Candidate] {
        let xcodeBusy = running.contains("com.apple.dt.xcode") || running.contains("com.apple.iphonesimulator")
        var out: [Candidate] = []
        for root in Self.roots {
            let rootURL = home.appendingPathComponent(root.relativePath, isDirectory: true)
            guard Self.isRealDirectory(rootURL) else { continue }      // missing, or a symlink: skip
            let devInUse = xcodeBusy && [.xcodeDerivedData, .xcodeDeviceSupport, .simulatorCaches].contains(root.category)
            switch root.mode {
            case .whole:
                // Unreadable (e.g. ~/.Trash without Full Disk Access): silently skipped.
                guard (try? fm.contentsOfDirectory(atPath: rootURL.path)) != nil else { continue }
                out.append(Candidate(url: rootURL, category: root.category,
                                     displayName: root.displayName ?? rootURL.lastPathComponent, inUse: devInUse))
            case .children:
                guard let names = try? fm.contentsOfDirectory(atPath: rootURL.path) else { continue }
                for name in names.sorted() where name != ".DS_Store" && name != ".localized" {
                    if Self.isDenied(name: name) { continue }
                    let url = rootURL.appendingPathComponent(name)
                    if Self.isSymlink(url) { continue }
                    var category = root.category
                    var inUse = devInUse
                    if root.category == .appCaches {
                        let lower = name.lowercased()
                        if Self.developerCacheNames.contains(lower) {
                            category = .developerToolCaches
                        } else {
                            inUse = running.contains(lower) || running.contains { lower.hasPrefix($0 + ".") }
                        }
                    } else if root.category == .logs {
                        inUse = running.contains(name.lowercased())
                    }
                    out.append(Candidate(url: url, category: category, displayName: name, inUse: inUse))
                }
            }
        }
        return out
    }

    // MARK: Measuring

    private static let measureKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey,
    ]

    /// Allocated size on disk of a file or directory tree. Symlinks are never followed.
    /// Stops early (returning the partial total) at `deadline` or when the task is cancelled. A walk
    /// that stopped early has not seen every file, so it reports no `newest` date at all: "unknown age"
    /// keeps the item out of automatic cleaning, whereas a too-old date would get a fresh cache deleted.
    static func measure(_ url: URL, deadline: Date = .distantFuture) -> (bytes: UInt64, newest: Date?) {
        var total: UInt64 = 0
        var newest: Date?
        func add(_ u: URL) {
            guard let v = try? u.resourceValues(forKeys: measureKeys), v.isSymbolicLink != true else { return }
            if let d = v.contentModificationDate, newest == nil || d > newest! { newest = d }
            if v.isRegularFile == true {
                total += UInt64(max(0, v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0))
            }
        }
        if isSymlink(url) { return (0, nil) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, nil) }
        add(url)
        guard isDir.boolValue else { return (total, newest) }
        // FileManager's enumerator does not descend into symlinked directories.
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(measureKeys),
                                                     options: [], errorHandler: { _, _ in true }) else { return (total, newest) }
        var n = 0
        for case let child as URL in e {
            add(child)
            n += 1
            if n % 256 == 0 && (Task.isCancelled || Date() >= deadline) { return (total, nil) }
        }
        return (total, newest)
    }

    static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func realPath(_ url: URL) -> URL? {
        guard let p = realpath(url.path, nil) else { return nil }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p))
    }

    // MARK: Clean

    enum CleanTarget: Equatable {
        /// `removeItemItself`: delete the (emptied) directory / the file too.
        case allowed(resolved: URL, removeItemItself: Bool)
        case refused(String)
    }

    /// The hard safety gate. Decides from the URL alone.
    func cleanTarget(for url: URL) -> CleanTarget {
        guard url.isFileURL else { return .refused("not a file URL") }
        let standardized = url.standardizedFileURL
        if Self.isSymlink(standardized) { return .refused("is a symbolic link") }
        guard let resolved = Self.realPath(standardized) else { return .refused("does not exist") }
        guard let realHome = Self.realPath(home) else { return .refused("home directory is unavailable") }
        let path = resolved.pathComponents
        let homePath = realHome.pathComponents
        guard path.count > homePath.count, Array(path.prefix(homePath.count)) == homePath else {
            return .refused("is outside the home directory")
        }
        for root in Self.roots {
            let rootURL = home.appendingPathComponent(root.relativePath, isDirectory: true)
            // A root that is a symlink, or resolves outside home, is not a root.
            guard Self.isRealDirectory(rootURL), let realRoot = Self.realPath(rootURL) else { continue }
            let rootPath = realRoot.pathComponents
            guard rootPath.count > homePath.count, Array(rootPath.prefix(homePath.count)) == homePath else { continue }
            guard path.count >= rootPath.count, Array(path.prefix(rootPath.count)) == rootPath else { continue }
            if path.count == rootPath.count {
                switch root.mode {
                case .children: return .refused("is a protected folder, not a cleanable item")
                case .whole: return .allowed(resolved: resolved, removeItemItself: false)
                }
            }
            if Self.isDenied(name: path[rootPath.count]) { return .refused("is on the never-clean list") }
            let isTopLevelItem = path.count == rootPath.count + 1
            let keep = root.mode == .children && root.keepItemDirectory && isTopLevelItem
            return .allowed(resolved: resolved, removeItemItself: !keep)
        }
        return .refused("is not inside a cleanable location")
    }

    public func clean(_ items: [CleanableItem]) async -> CleanResult {
        await Task.detached(priority: .utility) { [self] in self.cleanSync(items) }.value
    }

    func cleanSync(_ items: [CleanableItem]) -> CleanResult {
        var result = CleanResult()
        for item in items {
            let name = item.displayName.isEmpty ? item.url.lastPathComponent : item.displayName
            switch cleanTarget(for: item.url) {
            case .refused(let why):
                result.failures.append("\(name): refused — \(why)")
            case .allowed(let target, let removeItemItself):
                let before = Self.measure(target).bytes
                var errors: [String] = []
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: target.path, isDirectory: &isDir)
                if isDir.boolValue {
                    do {
                        // removeItem never follows symlinks: a link is removed, its target is not.
                        for child in try fm.contentsOfDirectory(atPath: target.path) {
                            do { try fm.removeItem(at: target.appendingPathComponent(child)) }
                            catch { errors.append(error.localizedDescription) }
                        }
                        if errors.isEmpty && removeItemItself {
                            do { try fm.removeItem(at: target) } catch { errors.append(error.localizedDescription) }
                        }
                    } catch {
                        errors.append(error.localizedDescription)
                    }
                } else {
                    do { try fm.removeItem(at: target) } catch { errors.append(error.localizedDescription) }
                }
                let after = Self.measure(target).bytes
                if before > after { result.freedBytes += before - after }
                if errors.isEmpty {
                    result.removedCount += 1
                } else {
                    let more = errors.count > 1 ? " (+\(errors.count - 1) more)" : ""
                    result.failures.append("\(name): \(errors[0])\(more)")
                }
            }
        }
        return result
    }

    // MARK: Auto-clean selection

    /// Items that are safe to remove without asking: not in use, untouched for `minAgeDays`,
    /// never the Trash, never big downloaded model stores.
    public static func autoCleanCandidates(_ items: [CleanableItem], minAgeDays: Int, now: Date = Date()) -> [CleanableItem] {
        let minAge = TimeInterval(max(0, minAgeDays)) * 86_400
        return items.filter { item in
            guard !item.inUse, item.category != .trash, let modified = item.lastModified else { return false }
            guard now.timeIntervalSince(modified) >= minAge else { return false }
            if item.url.deletingLastPathComponent().lastPathComponent == ".cache",
               expensiveToRegenerate.contains(item.url.lastPathComponent.lowercased()) { return false }
            return true
        }
    }

    public func autoCleanCandidates(_ items: [CleanableItem], minAgeDays: Int) -> [CleanableItem] {
        Self.autoCleanCandidates(items, minAgeDays: minAgeDays)
    }
}
