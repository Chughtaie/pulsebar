import Darwin
import Foundation
import OptimizerCore

/// Samples CPU, memory, disk and per-process metrics straight from Mach / sysctl / libproc / IOKit.
///
/// Stateful: usage and rates are deltas since the previous `sample()`; the first call reports 0 for them.
/// Intended to be driven from one serial queue; an internal lock makes stray concurrent calls safe.
public final class SystemSampler: MetricsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let host: mach_port_t
    private let cpu: CPUSampler
    private let memory: MemorySampler
    private let disk = DiskSampler()
    private let processes = ProcessSampler()
    private var lastNanos: UInt64 = 0

    public init() {
        host = mach_host_self()          // one send right for the sampler's lifetime (not one per sample)
        cpu = CPUSampler(host: host)
        memory = MemorySampler(host: host)
    }

    deinit {
        mach_port_deallocate(mach_task_self_, host)
    }

    public func sample() -> SystemSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return autoreleasepool {
            let now = uptimeNanos()
            let interval: TimeInterval = lastNanos == 0 ? 0 : Double(now &- lastNanos) / 1_000_000_000
            lastNanos = now
            return SystemSnapshot(timestamp: Date(),
                                  cpu: cpu.sample(),
                                  memory: memory.sample(interval: interval),
                                  disk: disk.sample(now: now, interval: interval),
                                  processes: processes.sample())
        }
    }
}
