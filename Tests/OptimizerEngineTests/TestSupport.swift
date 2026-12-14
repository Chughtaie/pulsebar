import XCTest
import Darwin
import OptimizerCore
@testable import OptimizerEngine

/// A child process owned by the test. Always killed on `kill()` / deinit.
final class Child {
    let process = Process()
    var pid: Int32 { process.processIdentifier }

    init(_ path: String = "/bin/sleep", _ args: [String] = ["300"]) throws {
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    var identity: ProcessIdentity {
        ProcessIdentity(pid: pid, startTime: DarwinSystemCalls.shared.processFacts(pid: pid)?.startTime ?? 0)
    }
    var isStopped: Bool { DarwinSystemCalls.shared.processFacts(pid: pid)?.isStopped ?? false }

    /// Scheduler priority as shown by `ps -o pri`.
    var priority: Int {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "pri=", "-p", "\(pid)"]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return Int(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? -1
    }

    func kill() {
        guard process.isRunning else { return }
        Darwin.kill(pid, SIGKILL)      // works on stopped processes too
        process.waitUntilExit()
    }
    deinit { kill() }
}

func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return condition()
}

func makeTempDir(_ name: String = "PulseBarTests") -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
