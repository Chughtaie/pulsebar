import XCTest
import Darwin
import OptimizerCore
@testable import OptimizerEngine

final class FakeSystemCalls: SystemCalls, @unchecked Sendable {
    var currentPID: Int32 = 4242
    var currentUID: uid_t = 501
    var table: [Int32: ProcessFacts] = [:]
    var apps: [Int32: AppInfo] = [:]
    var quitAccepted = true
    /// When true, a quit request removes the process from the table (the app exits).
    var quitExits = true
    var signalErrno: Int32 = 0
    var openError: String?
    var purgeResult: (success: Bool, message: String) = (true, "ok")

    var calls: [String] = []

    func processFacts(pid: Int32) -> ProcessFacts? { table[pid] }
    func setDarwinBackground(pid: Int32, enabled: Bool) -> Int32 { calls.append("bg \(pid) \(enabled)"); return signalErrno }
    func sendSignal(pid: Int32, signal: Int32) -> Int32 { calls.append("signal \(pid) \(signal)"); return signalErrno }
    func appInfo(pid: Int32) -> AppInfo? { apps[pid] }
    func requestAppQuit(pid: Int32) -> Bool {
        calls.append("quit \(pid)")
        if quitAccepted && quitExits { table[pid] = nil }
        return quitAccepted
    }
    func openApp(at url: URL) async -> String? { calls.append("open \(url.lastPathComponent)"); return openError }
    func runPurge() -> (success: Bool, message: String) { calls.append("purge"); return purgeResult }
}

final class ExecutorValidationTests: XCTestCase {
    var sys: FakeSystemCalls!
    var exec: SystemActionExecutor!
    let good = ProcessIdentity(pid: 100, startTime: 5000.25)

    override func setUp() {
        sys = FakeSystemCalls()
        sys.table[100] = ProcessFacts(startTime: 5000.25, uid: 501, isZombie: false, isStopped: false)
        exec = SystemActionExecutor(sys: sys, quitTimeout: 0.3, pollInterval: 0.02, relaunchDelay: 0)
    }

    func allActions(_ id: ProcessIdentity) -> [OptimizationAction] {
        [.throttle(id), .unthrottle(id), .freeze(id), .thaw(id), .terminate(id, force: false), .terminate(id, force: true),
         .quitApp(id, relaunch: false), .quitApp(id, relaunch: true)]
    }

    func assertAllRefused(_ id: ProcessIdentity, containing text: String, file: StaticString = #filePath, line: UInt = #line) async {
        for action in allActions(id) {
            let r = await exec.execute(action)
            XCTAssertFalse(r.success, "\(action)", file: file, line: line)
            XCTAssertEqual(r.action, action, file: file, line: line)
            XCTAssertTrue(r.message.localizedCaseInsensitiveContains(text), "\(action): \(r.message)", file: file, line: line)
        }
        XCTAssertEqual(sys.calls, [], "nothing may reach the system", file: file, line: line)
    }

    func testValidIdentityPassesAndCallsThrough() async {
        let expectations: [(OptimizationAction, String)] = [
            (.throttle(good), "bg 100 true"), (.unthrottle(good), "bg 100 false"),
            (.freeze(good), "signal 100 \(SIGSTOP)"), (.thaw(good), "signal 100 \(SIGCONT)"),
            (.terminate(good, force: false), "signal 100 \(SIGTERM)"), (.terminate(good, force: true), "signal 100 \(SIGKILL)"),
        ]
        for (action, call) in expectations {
            sys.calls = []
            let r = await exec.execute(action)
            XCTAssertTrue(r.success, r.message)
            XCTAssertEqual(sys.calls, [call])
        }
    }

    func testStartTimeToleranceIsOneSecond() async {
        let close = await exec.execute(.throttle(ProcessIdentity(pid: 100, startTime: 5001.0)))
        XCTAssertTrue(close.success)
        sys.calls = []
        await assertAllRefused(ProcessIdentity(pid: 100, startTime: 5001.5), containing: "different process")
    }

    func testRecycledPidIsRefused() async {
        await assertAllRefused(ProcessIdentity(pid: 100, startTime: 1234), containing: "different process")
    }

    func testMissingProcessIsRefused() async {
        await assertAllRefused(ProcessIdentity(pid: 555, startTime: 5000.25), containing: "no longer running")
    }

    func testZombieIsRefused() async {
        sys.table[100]?.isZombie = true
        await assertAllRefused(good, containing: "no longer running")
    }

    func testPidOneAndBelowAreRefused() async {
        sys.table[1] = ProcessFacts(startTime: 1, uid: 501, isZombie: false, isStopped: false)
        sys.table[0] = ProcessFacts(startTime: 1, uid: 501, isZombie: false, isStopped: false)
        await assertAllRefused(ProcessIdentity(pid: 1, startTime: 1), containing: "system process")
        await assertAllRefused(ProcessIdentity(pid: 0, startTime: 1), containing: "system process")
        await assertAllRefused(ProcessIdentity(pid: -1, startTime: 1), containing: "system process")
    }

    func testOwnPidIsRefused() async {
        sys.table[4242] = ProcessFacts(startTime: 9, uid: 501, isZombie: false, isStopped: false)
        await assertAllRefused(ProcessIdentity(pid: 4242, startTime: 9), containing: "itself")
    }

    func testOtherUsersProcessIsRefused() async {
        sys.table[100]?.uid = 0
        await assertAllRefused(good, containing: "another user")
    }

    func testSyscallFailureIsReported() async {
        sys.signalErrno = EPERM
        let r = await exec.execute(.freeze(good))
        XCTAssertFalse(r.success)
        XCTAssertTrue(r.message.contains("Operation not permitted"), r.message)
    }

    // MARK: Quit

    func testQuitWithRelaunchReopensAfterExit() async {
        sys.apps[100] = AppInfo(name: "Editor", bundleURL: URL(fileURLWithPath: "/Applications/Editor.app"))
        let r = await exec.execute(.quitApp(good, relaunch: true))
        XCTAssertTrue(r.success, r.message)
        XCTAssertEqual(sys.calls, ["quit 100", "open Editor.app"])
    }

    func testQuitWithoutRelaunchDoesNotReopen() async {
        sys.apps[100] = AppInfo(name: "Editor", bundleURL: URL(fileURLWithPath: "/Applications/Editor.app"))
        let r = await exec.execute(.quitApp(good, relaunch: false))
        XCTAssertTrue(r.success)
        XCTAssertEqual(sys.calls, ["quit 100"])
    }

    func testAppThatDoesNotQuitIsNeverForcedOrReopened() async {
        sys.apps[100] = AppInfo(name: "Editor", bundleURL: URL(fileURLWithPath: "/Applications/Editor.app"))
        sys.quitExits = false                                   // unsaved-changes dialog
        let r = await exec.execute(.quitApp(good, relaunch: true))
        XCTAssertFalse(r.success)
        XCTAssertTrue(r.message.contains("did not quit"), r.message)
        XCTAssertEqual(sys.calls, ["quit 100"])                 // no signal, no reopen
    }

    func testQuitRefusesNonApps() async {
        let r = await exec.execute(.quitApp(good, relaunch: true))
        XCTAssertFalse(r.success)
        XCTAssertEqual(sys.calls, [])
    }

    func testRelaunchWithoutBundleLeavesAppRunning() async {
        sys.apps[100] = AppInfo(name: "Odd", bundleURL: nil)
        let r = await exec.execute(.quitApp(good, relaunch: true))
        XCTAssertFalse(r.success)
        XCTAssertEqual(sys.calls, [])
    }

    func testReopenFailureIsReported() async {
        sys.apps[100] = AppInfo(name: "Editor", bundleURL: URL(fileURLWithPath: "/Applications/Editor.app"))
        sys.openError = "boom"
        let r = await exec.execute(.quitApp(good, relaunch: true))
        XCTAssertFalse(r.success)
        XCTAssertTrue(r.message.contains("boom"))
    }

    func testPurgeResultIsPassedThrough() async {
        sys.purgeResult = (false, "Cancelled")
        let r = await exec.execute(.purgeFileCache)
        XCTAssertEqual(r, ActionResult(action: .purgeFileCache, success: false, message: "Cancelled"))
        XCTAssertEqual(sys.calls, ["purge"])
    }
}

/// Against real processes — only ever children spawned by this test.
final class ExecutorIntegrationTests: XCTestCase {
    let exec = SystemActionExecutor()

    func testThrottleAndUnthrottleRealChild() async throws {
        let child = try Child("/usr/bin/yes")
        defer { child.kill() }
        let id = child.identity
        XCTAssertGreaterThan(id.startTime, 0)
        XCTAssertTrue(waitUntil { child.priority > 4 })

        let throttled = await exec.execute(.throttle(id))
        XCTAssertTrue(throttled.success, throttled.message)
        XCTAssertTrue(waitUntil { child.priority <= 4 }, "priority after throttle: \(child.priority)")

        let restored = await exec.execute(.unthrottle(id))
        XCTAssertTrue(restored.success, restored.message)
        XCTAssertTrue(waitUntil { child.priority > 4 }, "priority after unthrottle: \(child.priority)")
    }

    func testFreezeAndThawRealChild() async throws {
        let child = try Child()
        defer { child.kill() }
        let id = child.identity
        XCTAssertFalse(child.isStopped)

        let frozen = await exec.execute(.freeze(id))
        XCTAssertTrue(frozen.success, frozen.message)
        XCTAssertTrue(waitUntil { child.isStopped })

        let thawed = await exec.execute(.thaw(id))
        XCTAssertTrue(thawed.success, thawed.message)
        XCTAssertTrue(waitUntil { !child.isStopped })
    }

    func testWrongStartTimeLeavesRealChildAlone() async throws {
        let child = try Child()
        defer { child.kill() }
        let stale = ProcessIdentity(pid: child.pid, startTime: child.identity.startTime - 3600)
        for action in [OptimizationAction.freeze(stale), .throttle(stale), .terminate(stale, force: true)] {
            let r = await exec.execute(action)
            XCTAssertFalse(r.success)
        }
        XCTAssertFalse(child.isStopped)
        XCTAssertTrue(child.process.isRunning)
    }

    func testTerminateRealChild() async throws {
        let child = try Child()
        defer { child.kill() }
        let r = await exec.execute(.terminate(child.identity, force: false))
        XCTAssertTrue(r.success)
        XCTAssertTrue(waitUntil { !child.process.isRunning })
    }

    func testExitedChildIsRefused() async throws {
        let child = try Child()
        let id = child.identity
        child.kill()
        let r = await exec.execute(.thaw(id))
        XCTAssertFalse(r.success)
    }

    func testRefusesSelfAndLaunchd() async {
        let me = ProcessIdentity(pid: getpid(), startTime: DarwinSystemCalls.shared.processFacts(pid: getpid())!.startTime)
        let mine = await exec.execute(.freeze(me))
        XCTAssertFalse(mine.success)
        let launchd = await exec.execute(.throttle(ProcessIdentity(pid: 1, startTime: 0)))
        XCTAssertFalse(launchd.success)
    }
}
