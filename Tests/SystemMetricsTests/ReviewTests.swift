import XCTest
import OptimizerCore
@testable import SystemMetrics

final class ReviewSamplerTests: XCTestCase {
    /// PulseBar activates itself to show its popover / settings window. That made it the frontmost app,
    /// so the app the user had been working in was sampled as a background app: its hog clock started,
    /// and in aggressive mode under memory pressure a freezable app was SIGSTOPped the moment the
    /// user opened the popover to look at it.
    func testOwnActivationDoesNotDemoteTheUsersApp() {
        let me: Int32 = 500
        let running: (Int32) -> Bool = { [100, 200, 500].contains($0) }
        func front(_ reported: Int32, previous: Int32) -> Int32 {
            AppDirectory.effectiveFront(reported: reported, ownPID: me, previous: previous, isRunning: running)
        }
        XCTAssertEqual(front(100, previous: 0), 100)
        XCTAssertEqual(front(200, previous: 100), 200, "a real app switch is followed")
        XCTAssertEqual(front(me, previous: 100), 100, "our own popover keeps the user's app in front")
        XCTAssertEqual(front(me, previous: 100), 100, "…for as long as we stay active")
        XCTAssertEqual(front(me, previous: 300), me, "the previous app has quit")
        XCTAssertEqual(front(me, previous: 0), me)
        XCTAssertEqual(front(me, previous: me), me)
        XCTAssertEqual(front(0, previous: 100), 0, "no frontmost app (login window) stays 'none'")
    }

    /// Lead item: `activationPolicy` (sync XPC) was asked for every app on every refresh.
    func testAppFactsAreAskedOncePerPidAndReaskedWhenTheyCanHaveChanged() {
        var cache = AppFactsCache()
        cache.appTTLNanos = 1000; cache.nonAppTTLNanos = 100
        var fetches = 0
        func get(_ pid: Int32, _ now: UInt64, isApp: Bool = true, force: Bool = false) -> AppFactsCache.Facts {
            cache.facts(pid: pid, now: now, force: force) {
                fetches += 1
                return .init(isApp: isApp, name: "n\(fetches)", bundleID: "b", bundlePath: "/A.app")
            }
        }
        let first = get(1, 0)
        for t in 1..<50 { XCTAssertEqual(get(1, UInt64(t)), first) }
        XCTAssertEqual(fetches, 1, "one lookup per pid, not one per refresh")
        _ = get(1, 1000)
        XCTAssertEqual(fetches, 2, "re-checked after the TTL")

        _ = get(2, 0, isApp: false)
        XCTAssertTrue(cache.isKnownNonApp(2))
        _ = get(2, 50, isApp: false)
        XCTAssertEqual(fetches, 3)
        XCTAssertTrue(get(2, 60, isApp: true, force: true).isApp, "forced (it became frontmost)")
        XCTAssertFalse(cache.isKnownNonApp(2))
        XCTAssertEqual(fetches, 4)

        cache.prune(keeping: [2])                    // pid 1 quit; a new process with pid 1 is asked again
        XCTAssertEqual(cache.count, 1)
        _ = get(1, 61)
        XCTAssertEqual(fetches, 5)
        cache.invalidate()                           // launch / terminate notification
        _ = get(1, 62); _ = get(2, 62)
        XCTAssertEqual(fetches, 7)
    }

    /// Refreshing the live directory repeatedly is cheap once the cache is warm.
    func testWarmRefreshIsCheap() {
        let old = AppDirectory.staleNanos
        AppDirectory.staleNanos = 0                  // every snapshot() on the main thread refreshes
        defer { AppDirectory.staleNanos = old }
        let a = AppDirectory.shared.snapshot()
        let start = uptimeNanos()
        var b = a
        for _ in 0..<50 { b = AppDirectory.shared.snapshot() }
        let perRefreshMs = Double(uptimeNanos() - start) / 50 / 1_000_000
        print("METRIC warm AppDirectory refresh: \(String(format: "%.3f", perRefreshMs)) ms, \(b.byPID.count) apps")
        XCTAssertEqual(Set(a.byPID.keys), Set(b.byPID.keys))
        XCTAssertLessThan(perRefreshMs, 1.0)
    }

    /// The live directory never reports a frontmost pid that is not a running app or ourselves.
    func testLiveFrontPIDIsARunningApp() {
        let snap = AppDirectory.shared.snapshot()
        if snap.frontPID != 0 && snap.frontPID != getpid() { XCTAssertNotNil(snap.byPID[snap.frontPID]) }
    }

    /// Checked and fine: back-to-back samples (interval of a few ms) must not report absurd CPU for a
    /// single-threaded busy child.
    func testBackToBackSamplesDoNotSpike() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        let sampler = SystemSampler()
        usleep(200_000)
        _ = sampler.sample()
        var readings: [Double] = []
        var worstAny = 0.0
        for i in 0..<60 {
            if i % 2 == 0 { usleep(150_000) }      // every other sample follows the previous one immediately
            let s = sampler.sample()
            if let c = s.processes.first(where: { $0.pid == p.processIdentifier }) { readings.append(c.cpuPercent) }
            worstAny = max(worstAny, s.processes.map(\.cpuPercent).max() ?? 0)
        }
        print("METRIC back-to-back readings: \(readings.map { String(format: "%.0f", $0) }) worstAny=\(worstAny)")
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 130)
    }
}
