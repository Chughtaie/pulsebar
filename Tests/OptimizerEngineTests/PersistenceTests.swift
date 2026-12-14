import XCTest
import OptimizerCore
@testable import OptimizerEngine

final class SettingsStoreTests: XCTestCase {
    var suite: String!

    override func setUp() { suite = "pulsebar.tests.\(UUID().uuidString)" }
    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        UserDefaults.standard.removeSuite(named: suite)
    }

    func testDefaultsWhenNothingStored() {
        XCTAssertEqual(DefaultsSettingsStore(suiteName: suite).load(), OptimizerSettings())
    }

    func testRoundTrip() {
        var s = OptimizerSettings()
        s.mode = .aggressive
        s.sampleInterval = 5
        s.autoThrottleCPU = false
        s.cpuHogPercent = 55
        s.memoryHogBytes = 3_000_000_000
        s.freezableBundleIDs = ["com.example.a", "com.example.b"]
        s.autoCleanCaches = true
        s.protectedNames = ["ffmpeg"]
        s.menuBarMetrics = [.swap, .disk]
        DefaultsSettingsStore(suiteName: suite).save(s)
        XCTAssertEqual(DefaultsSettingsStore(suiteName: suite).load(), s)     // a second instance reads it back
    }

    func testCustomKeyIsIndependent() {
        var s = OptimizerSettings(); s.cpuHogPercent = 12
        DefaultsSettingsStore(suiteName: suite, key: "other").save(s)
        XCTAssertEqual(DefaultsSettingsStore(suiteName: suite).load(), OptimizerSettings())
        XCTAssertEqual(DefaultsSettingsStore(suiteName: suite, key: "other").load(), s)
    }

    func store(_ json: String) -> OptimizerSettings {
        UserDefaults(suiteName: suite)!.set(Data(json.utf8), forKey: DefaultsSettingsStore.defaultKey)
        return DefaultsSettingsStore(suiteName: suite).load()
    }

    func testPartialOldJSONKeepsDefaultsForMissingKeys() {
        let s = store(#"{"mode":"aggressive","cpuHogPercent":60}"#)
        var expected = OptimizerSettings()
        expected.mode = .aggressive
        expected.cpuHogPercent = 60
        XCTAssertEqual(s, expected)
    }

    func testUnknownKeysAreIgnored() {
        let s = store(#"{"someFutureOption":true,"sampleInterval":4,"nested":{"a":1}}"#)
        XCTAssertEqual(s.sampleInterval, 4)
        XCTAssertEqual(s.mode, .balanced)
    }

    func testInvalidValuesFallBackPerKey() {
        let s = store(#"{"mode":"turbo","cpuHogPercent":"lots","sampleInterval":3,"menuBarMetrics":["cpu","gpu"],"protectedNames":["x"],"autoCleanCaches":null}"#)
        XCTAssertEqual(s.mode, .balanced)                      // unknown enum case
        XCTAssertEqual(s.cpuHogPercent, 80)                    // wrong type
        XCTAssertEqual(s.menuBarMetrics, OptimizerSettings().menuBarMetrics)
        XCTAssertEqual(s.sampleInterval, 3)                    // the good keys survive
        XCTAssertEqual(s.protectedNames, ["x"])
        XCTAssertFalse(s.autoCleanCaches)
    }

    func testGarbageFallsBackToDefaults() {
        XCTAssertEqual(store("not json at all"), OptimizerSettings())
        XCTAssertEqual(store("[1,2,3]"), OptimizerSettings())
    }
}

final class InterventionJournalTests: XCTestCase {
    var dir: URL!
    var file: URL { dir.appendingPathComponent("nested/interventions.json") }

    override func setUp() { dir = makeTempDir("PulseBarJournal") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testMissingFileIsEmpty() {
        XCTAssertEqual(InterventionJournal(fileURL: file).load(), InterventionJournal.Contents())
    }

    func testPersistsAcrossInstances() {
        let j = InterventionJournal(fileURL: file)
        XCTAssertTrue(j.markFrozen(ident(1)))
        XCTAssertTrue(j.markFrozen(ident(1)))                  // no duplicates
        XCTAssertTrue(j.markThrottled(ident(2)))
        j.markThrottled(ident(3))
        j.unmarkThrottled(ident(3))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        j.update { $0.lastAutoClean = date }

        let reread = InterventionJournal(fileURL: file).load()
        XCTAssertEqual(reread.frozen, [ident(1)])
        XCTAssertEqual(reread.throttled, [ident(2)])
        XCTAssertEqual(reread.lastAutoClean, date)
        XCTAssertNil(reread.lastLowDiskClean)

        j.unmarkFrozen(ident(1))
        XCTAssertEqual(InterventionJournal(fileURL: file).load().frozen, [])
    }

    func testCorruptOrPartialFileIsTolerated() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{{{".utf8).write(to: file)
        XCTAssertEqual(InterventionJournal(fileURL: file).load(), InterventionJournal.Contents())
        try Data(#"{"frozen":[{"pid":7,"startTime":12.5}],"future":1}"#.utf8).write(to: file)
        let c = InterventionJournal(fileURL: file).load()
        XCTAssertEqual(c.frozen, [ProcessIdentity(pid: 7, startTime: 12.5)])
        XCTAssertEqual(c.throttled, [])
    }

    func testWriteFailureIsReported() throws {
        // The parent "directory" is a file, so the journal cannot be created.
        let blocker = dir.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let j = InterventionJournal(fileURL: blocker.appendingPathComponent("interventions.json"))
        XCTAssertFalse(j.markFrozen(ident(1)))
    }

    func testDefaultLocation() {
        XCTAssertTrue(InterventionJournal.defaultFileURL.path.hasSuffix("Application Support/PulseBar/interventions.json"))
    }
}
