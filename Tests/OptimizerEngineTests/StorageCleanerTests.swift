import XCTest
import OptimizerCore
@testable import OptimizerEngine

/// Everything here happens inside one temporary directory that plays the role of "~".
final class StorageCleanerTests: XCTestCase {
    var sandbox: URL!          // parent of home; also holds "outside" files
    var home: URL!
    var running: [String] = []
    let fm = FileManager.default

    override func setUp() {
        sandbox = makeTempDir("PulseBarCleaner")
        home = sandbox.appendingPathComponent("home", isDirectory: true)
        try! fm.createDirectory(at: home, withIntermediateDirectories: true)
        running = []
    }

    override func tearDown() {
        // Restore permissions a test may have dropped, then remove only our own sandbox.
        if let e = fm.enumerator(at: sandbox, includingPropertiesForKeys: nil) {
            for case let u as URL in e { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
        }
        try? fm.removeItem(at: sandbox)
    }

    func cleaner(minItemBytes: UInt64 = 1_000_000) -> StorageCleaner {
        StorageCleaner(home: home, runningBundleIDs: { [unowned self] in self.running }, minItemBytes: minItemBytes)
    }

    @discardableResult
    func write(_ relative: String, bytes: Int, in base: URL? = nil, modified: Date? = nil) -> URL {
        let url = (base ?? home).appendingPathComponent(relative)
        try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(repeating: 0xAB, count: bytes).write(to: url)
        if let modified { try! fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }

    func item(_ relative: String, _ category: CleanCategory = .appCaches) -> CleanableItem {
        CleanableItem(category: category, displayName: relative, url: home.appendingPathComponent(relative),
                      sizeBytes: 0, lastModified: nil, inUse: false)
    }

    let twoMB = 2 * 1024 * 1024

    // MARK: Scan

    func testScanCategoriesSizesAndInUse() async {
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)
        write("Library/Caches/com.example.app/sub/more.bin", bytes: twoMB)
        write("Library/Caches/com.example.running/data.bin", bytes: twoMB)
        write("Library/Caches/com.example.running.helper/data.bin", bytes: twoMB)
        write("Library/Caches/Homebrew/downloads/pkg.tar", bytes: twoMB)
        write("Library/Caches/pip/wheel.whl", bytes: twoMB)
        write("Library/Logs/SomeApp/app.log", bytes: twoMB)
        write("Library/Logs/big.log", bytes: twoMB)
        write("Library/Developer/Xcode/DerivedData/Proj-abc/Build/out.o", bytes: twoMB)
        write("Library/Developer/Xcode/iOS DeviceSupport/17.0/Symbols/dyld", bytes: twoMB)
        write("Library/Developer/CoreSimulator/Caches/dyld/cache", bytes: twoMB)
        write(".npm/_cacache/content/blob", bytes: twoMB)
        write(".gradle/caches/jars/a.jar", bytes: twoMB)
        write(".cache/huggingface/model.bin", bytes: twoMB)
        write(".Trash/old.zip", bytes: twoMB)
        write("Documents/thesis.doc", bytes: twoMB)                 // never listed
        write("Library/Application Support/App/db.sqlite", bytes: twoMB)
        running = ["com.example.Running"]

        let items = await cleaner().scan()
        func find(_ suffix: String) -> CleanableItem? { items.first { $0.url.path.hasSuffix(suffix) } }

        XCTAssertEqual(items.count, 14)
        XCTAssertEqual(find("Caches/com.example.app")?.category, .appCaches)
        XCTAssertEqual(find("Caches/com.example.app")?.displayName, "com.example.app")
        let size = find("Caches/com.example.app")!.sizeBytes
        XCTAssertGreaterThanOrEqual(size, UInt64(2 * twoMB))
        XCTAssertLessThan(size, UInt64(2 * twoMB) + 200_000)        // allocated size, block rounding only
        XCTAssertEqual(find("Caches/com.example.app")?.inUse, false)
        XCTAssertEqual(find("Caches/com.example.running")?.inUse, true)
        XCTAssertEqual(find("Caches/com.example.running.helper")?.inUse, true)
        XCTAssertEqual(find("Caches/Homebrew")?.category, .developerToolCaches)
        XCTAssertEqual(find("Caches/pip")?.category, .developerToolCaches)
        XCTAssertEqual(find("Logs/SomeApp")?.category, .logs)
        XCTAssertEqual(find("Logs/big.log")?.category, .logs)
        XCTAssertEqual(find("DerivedData/Proj-abc")?.category, .xcodeDerivedData)
        XCTAssertEqual(find("iOS DeviceSupport/17.0")?.category, .xcodeDeviceSupport)
        XCTAssertEqual(find("CoreSimulator/Caches")?.category, .simulatorCaches)
        XCTAssertEqual(find(".npm/_cacache")?.category, .developerToolCaches)
        XCTAssertEqual(find(".gradle/caches")?.category, .developerToolCaches)
        XCTAssertEqual(find(".cache/huggingface")?.category, .developerToolCaches)
        XCTAssertEqual(find(".Trash")?.category, .trash)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)     // nothing listed twice
        XCTAssertFalse(items.contains { $0.url.path.contains("Documents") || $0.url.path.contains("Application Support") })
        XCTAssertEqual(items.map(\.sizeBytes), items.map(\.sizeBytes).sorted(by: >))
        XCTAssertNotNil(find("Caches/com.example.app")?.lastModified)
    }

    func testXcodeItemsAreInUseWhileXcodeRuns() async {
        write("Library/Developer/Xcode/DerivedData/Proj/x.o", bytes: twoMB)
        write("Library/Developer/CoreSimulator/Caches/c", bytes: twoMB)
        running = ["com.apple.dt.Xcode"]
        let items = await cleaner().scan()
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy(\.inUse))
    }

    func testSmallItemsAreSkipped() async {
        write("Library/Caches/com.example.tiny/data.bin", bytes: 100_000)
        write("Library/Caches/com.example.big/data.bin", bytes: twoMB)
        let names = await cleaner().scan().map(\.displayName)
        XCTAssertEqual(names, ["com.example.big"])
        let all = await cleaner(minItemBytes: 1).scan().map(\.displayName).sorted()
        XCTAssertEqual(all, ["com.example.big", "com.example.tiny"])
    }

    func testDenyListedCachesAreNeverListedOrCleaned() async {
        let denied = ["CloudKit", "com.apple.CloudKit.foo", "com.apple.akd", "com.apple.ap.adprivacyd", "com.apple.bird",
                      "com.apple.HomeKit", "com.apple.Safari", "com.example.KeychainThing"]
        for d in denied { write("Library/Caches/\(d)/data.bin", bytes: twoMB) }
        write("Library/Caches/com.apple.dt.Xcode/data.bin", bytes: twoMB)
        let c = cleaner()
        let items = await c.scan()
        XCTAssertEqual(items.map(\.displayName), ["com.apple.dt.Xcode"])
        let result = await c.clean(denied.map { item("Library/Caches/\($0)") } + [item("Library/Caches/com.apple.akd/data.bin")])
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(result.failures.count, denied.count + 1)
        for d in denied { XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Library/Caches/\(d)/data.bin").path), d) }
    }

    func testEmptyHomeScansToNothing() async {
        let items = await cleaner().scan()
        XCTAssertEqual(items, [])
    }

    func testSymlinksAreNotFollowedWhenMeasuringOrListing() async {
        let outside = write("outside/huge.bin", bytes: 4 * twoMB, in: sandbox).deletingLastPathComponent()
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.example.app/link"), withDestinationURL: outside)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.example.linked"), withDestinationURL: outside)
        let items = await cleaner().scan()
        XCTAssertEqual(items.map(\.displayName), ["com.example.app"])
        XCTAssertLessThan(items[0].sizeBytes, UInt64(twoMB) + 200_000)
    }

    // MARK: Clean

    func testCleanRemovesContentsAndMeasuresFreedBytes() async {
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)
        write("Library/Caches/com.example.app/sub/more.bin", bytes: twoMB)
        write("Library/Developer/Xcode/DerivedData/Proj/x.o", bytes: twoMB)
        write("Library/Logs/big.log", bytes: twoMB)
        write(".Trash/old.zip", bytes: twoMB)
        write("Library/Caches/com.example.keep/data.bin", bytes: twoMB)
        let c = cleaner()
        let items = await c.scan()
        let toClean = items.filter { $0.displayName != "com.example.keep" }
        let expected = toClean.reduce(0) { $0 + $1.sizeBytes }
        let result = await c.clean(toClean)
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(result.removedCount, 4)
        XCTAssertEqual(result.freedBytes, expected)
        // Cache folder and Trash stay (empty); DerivedData project folder and log file go.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Caches/com.example.app").path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent(".Trash").path), [])
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/Proj").path))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Library/Logs/big.log").path))
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Library/Developer/Xcode/DerivedData").path))
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Library/Caches/com.example.keep/data.bin").path))
        let after = await c.scan()
        XCTAssertEqual(after.map(\.displayName), ["com.example.keep"])
    }

    func testSymlinkInsideCacheIsRemovedButItsTargetSurvives() async {
        let precious = write("outside/precious.txt", bytes: 5000, in: sandbox)
        let outsideDir = precious.deletingLastPathComponent()
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.example.app/link"), withDestinationURL: outsideDir)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.example.app/filelink"), withDestinationURL: precious)
        let result = await cleaner().clean([item("Library/Caches/com.example.app")])
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Caches/com.example.app").path), [])
        XCTAssertTrue(fm.fileExists(atPath: precious.path))
        XCTAssertEqual(try Data(contentsOf: precious).count, 5000)
    }

    func testTopLevelSymlinkItemIsRefusedAndTargetSurvives() async {
        let precious = write("outside/precious.txt", bytes: 5000, in: sandbox)
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)       // makes the root exist
        let link = home.appendingPathComponent("Library/Caches/com.example.linked")
        try! fm.createSymbolicLink(at: link, withDestinationURL: precious.deletingLastPathComponent())
        let result = await cleaner().clean([item("Library/Caches/com.example.linked"),
                                            item("Library/Caches/com.example.linked/precious.txt")])
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertTrue(fm.fileExists(atPath: precious.path))
    }

    func testPathEscapesAreRefused() async {
        write("Library/Caches/com.example.app/data.bin", bytes: twoMB)
        write("Library/Logs/x.log", bytes: twoMB)
        let doc = write("Documents/thesis.doc", bytes: twoMB)
        let outside = write("outside/precious.txt", bytes: 5000, in: sandbox)
        let prefs = write("Library/Preferences/com.example.plist", bytes: 5000)
        let lookalike = write("Library/CachesEvil/data.bin", bytes: 5000)

        let attempts: [URL] = [
            home.appendingPathComponent("Library/Caches/../../Documents"),
            home.appendingPathComponent("Library/Caches/../../Documents/thesis.doc"),
            home.appendingPathComponent("Library/Caches/com.example.app/../../Preferences/com.example.plist"),
            home.appendingPathComponent("Library/Caches"),                    // a root itself
            home.appendingPathComponent("Library/Caches/"),
            home.appendingPathComponent("Library/Caches/com.example.app/.."),
            home.appendingPathComponent("Library/Logs"),
            home.appendingPathComponent("Library/Developer/Xcode/DerivedData"),
            home.appendingPathComponent("Library"),
            home,
            home.deletingLastPathComponent(),
            doc, outside, prefs, lookalike, lookalike.deletingLastPathComponent(),
            URL(fileURLWithPath: "/"),
            URL(fileURLWithPath: "/tmp"),
            home.appendingPathComponent("Library/Caches/does-not-exist"),
            URL(string: "https://example.com/Library/Caches/x")!,
        ]
        let c = cleaner()
        for url in attempts {
            if case .allowed = c.cleanTarget(for: url) { XCTFail("must be refused: \(url.path)") }
        }
        let items = attempts.map { CleanableItem(category: .appCaches, displayName: $0.lastPathComponent, url: $0,
                                                 sizeBytes: 1, lastModified: nil, inUse: false) }
        let result = await c.clean(items)
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(result.failures.count, attempts.count)
        for survivor in [doc, outside, prefs, lookalike,
                         home.appendingPathComponent("Library/Caches/com.example.app/data.bin"),
                         home.appendingPathComponent("Library/Logs/x.log")] {
            XCTAssertTrue(fm.fileExists(atPath: survivor.path), survivor.path)
        }
    }

    func testRootThatIsASymlinkIsNotARoot() async {
        // ~/Library/Logs -> somewhere outside home: nothing there may be listed or deleted.
        let outsideLogs = sandbox.appendingPathComponent("elsewhere", isDirectory: true)
        let victim = write("elsewhere/App/app.log", bytes: twoMB, in: sandbox)
        try! fm.createDirectory(at: home.appendingPathComponent("Library"), withIntermediateDirectories: true)
        try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Logs"), withDestinationURL: outsideLogs)
        let c = cleaner()
        let items = await c.scan()
        XCTAssertEqual(items, [])
        let result = await c.clean([item("Library/Logs/App", .logs)])
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertTrue(fm.fileExists(atPath: victim.path))
    }

    func testWholeRootIsEmptiedButKept() async {
        write(".npm/_cacache/content/blob", bytes: twoMB)
        write(".npm/keep.json", bytes: 100)
        let result = await cleaner().clean([item(".npm/_cacache", .developerToolCaches)])
        XCTAssertEqual(result.removedCount, 1)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent(".npm/_cacache").path), [])
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent(".npm/keep.json").path))
        if case .allowed = cleaner().cleanTarget(for: home.appendingPathComponent(".npm")) { XCTFail(".npm itself is not cleanable") }
    }

    func testPerFileFailuresAreReportedAndTheRestIsCleaned() async {
        write("Library/Caches/com.example.app/ok.bin", bytes: twoMB)
        let locked = write("Library/Caches/com.example.app/locked/stuck.bin", bytes: twoMB).deletingLastPathComponent()
        write("Library/Caches/com.example.other/data.bin", bytes: twoMB)
        try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)     // children cannot be unlinked

        let result = await cleaner().clean([item("Library/Caches/com.example.app"), item("Library/Caches/com.example.other")])
        XCTAssertEqual(result.removedCount, 1)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures[0].hasPrefix("Library/Caches/com.example.app"), result.failures[0])
        XCTAssertGreaterThanOrEqual(result.freedBytes, UInt64(2 * twoMB))                // ok.bin + the other app
        XCTAssertLessThan(result.freedBytes, UInt64(3 * twoMB))
        XCTAssertTrue(fm.fileExists(atPath: locked.appendingPathComponent("stuck.bin").path))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Library/Caches/com.example.app/ok.bin").path))
    }

    // MARK: Auto-clean selection

    func testAutoCleanCandidates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func make(_ name: String, _ category: CleanCategory, ageDays: Double?, inUse: Bool = false, path: String? = nil) -> CleanableItem {
            CleanableItem(category: category, displayName: name, url: URL(fileURLWithPath: path ?? "/h/Library/Caches/\(name)"),
                          sizeBytes: 5_000_000, lastModified: ageDays.map { now.addingTimeInterval(-$0 * 86_400) }, inUse: inUse)
        }
        let items = [
            make("old", .appCaches, ageDays: 30),
            make("fresh", .appCaches, ageDays: 2),
            make("exactly", .logs, ageDays: 7),
            make("running", .appCaches, ageDays: 30, inUse: true),
            make("Trash", .trash, ageDays: 300),
            make("undated", .appCaches, ageDays: nil),
            make("huggingface", .developerToolCaches, ageDays: 300, path: "/h/.cache/huggingface"),
            make("pre-commit", .developerToolCaches, ageDays: 300, path: "/h/.cache/pre-commit"),
            make("derived", .xcodeDerivedData, ageDays: 8),
        ]
        XCTAssertEqual(StorageCleaner.autoCleanCandidates(items, minAgeDays: 7, now: now).map(\.displayName),
                       ["old", "exactly", "pre-commit", "derived"])
        XCTAssertEqual(StorageCleaner.autoCleanCandidates(items, minAgeDays: 60, now: now).map(\.displayName), ["pre-commit"])
    }

    func testScanReportsNewestModificationDateForAging() async {
        let old = Date().addingTimeInterval(-40 * 86_400)
        let dir = home.appendingPathComponent("Library/Caches/com.example.old")
        write("Library/Caches/com.example.old/data.bin", bytes: twoMB, modified: old)
        try! fm.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        write("Library/Caches/com.example.mixed/old.bin", bytes: twoMB, modified: old)
        write("Library/Caches/com.example.mixed/new.bin", bytes: twoMB)
        let c = cleaner()
        let items = await c.scan()
        XCTAssertEqual(c.autoCleanCandidates(items, minAgeDays: 7).map(\.displayName), ["com.example.old"])
    }
}

/// Read-only sanity check against the real home directory. Never cleans. Opt-in:
/// `PULSE_REAL_SCAN=1 PULSE_ONLY=engine swift test --scratch-path .build-engine --filter RealHomeScan`
final class RealHomeScanTests: XCTestCase {
    func testRealHomeScanReport() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PULSE_REAL_SCAN"] == "1", "opt-in")
        let started = Date()
        let items = await StorageCleaner().scan()
        print(String(format: "REAL SCAN: %d items in %.1fs", items.count, Date().timeIntervalSince(started)))
        for category in CleanCategory.allCases {
            let group = items.filter { $0.category == category }
            let total = group.reduce(0) { $0 + $1.sizeBytes }
            let top = group.prefix(3).map { "\($0.displayName) \(Fmt.bytes($0.sizeBytes))\($0.inUse ? " [in use]" : "")" }.joined(separator: ", ")
            print("REAL SCAN: \(category.rawValue): \(group.count) items, \(Fmt.bytes(total)) — \(top)")
        }
        let auto = StorageCleaner.autoCleanCandidates(items, minAgeDays: 7)
        print("REAL SCAN: auto-clean candidates (7 days): \(auto.count) items, \(Fmt.bytes(auto.reduce(0) { $0 + $1.sizeBytes }))")
        XCTAssertFalse(items.contains { StorageCleaner.isDenied(name: $0.url.lastPathComponent) })
    }
}
