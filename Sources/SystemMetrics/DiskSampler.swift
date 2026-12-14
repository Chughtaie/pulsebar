import Darwin
import Foundation
import IOKit
import OptimizerCore

/// Volume capacity is comparatively slow to query, so it is cached and refreshed off the sampling path.
final class DiskCapacityCache: @unchecked Sendable {
    static let refreshIntervalNanos: UInt64 = 10 * 1_000_000_000
    private let lock = NSLock()
    private var total: UInt64 = 0
    private var available: UInt64 = 0
    private var lastRefresh: UInt64 = 0
    private var loaded = false
    private var refreshing = false
    private let queue = DispatchQueue(label: "pulsebar.metrics.disk-capacity", qos: .utility)

    /// First call reads synchronously; afterwards returns the cached value and refreshes in the background when stale.
    func value(now: UInt64) -> (total: UInt64, available: UInt64) {
        lock.lock()
        if !loaded {
            lock.unlock()
            let v = Self.read()
            lock.lock()
            total = v.total; available = v.available; lastRefresh = now; loaded = true
        } else if !refreshing, now &- lastRefresh >= Self.refreshIntervalNanos {
            refreshing = true
            queue.async { [self] in
                let v = Self.read()
                lock.lock()
                if v.total > 0 { total = v.total; available = v.available }
                lastRefresh = uptimeNanos()
                refreshing = false
                lock.unlock()
            }
        }
        let result = (total, available)
        lock.unlock()
        return result
    }

    static func read() -> (total: UInt64, available: UInt64) {
        autoreleasepool {
            for path in ["/System/Volumes/Data", "/"] {
                // A fresh URL each time: URL caches resource values.
                let url = URL(fileURLWithPath: path)
                guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                                .volumeAvailableCapacityForImportantUsageKey,
                                                                .volumeAvailableCapacityKey]),
                      let total = v.volumeTotalCapacity, total > 0 else { continue }
                if let important = v.volumeAvailableCapacityForImportantUsage, important > 0 {
                    return (UInt64(total), min(UInt64(important), UInt64(total)))
                }
                if let plain = v.volumeAvailableCapacity, plain > 0 {
                    return (UInt64(total), min(UInt64(plain), UInt64(total)))
                }
            }
            return statfsCapacity()
        }
    }

    static func statfsCapacity() -> (total: UInt64, available: UInt64) {
        var fs = statfs()
        for path in ["/System/Volumes/Data", "/"] where statfs(path, &fs) == 0 {
            let bs = UInt64(fs.f_bsize)
            return (UInt64(fs.f_blocks) * bs, UInt64(fs.f_bavail) * bs)
        }
        return (0, 0)
    }
}

final class DiskSampler {
    private struct Counters { var read: UInt64; var written: UInt64 }
    private let capacity = DiskCapacityCache()
    private var prev: [UInt64: Counters] = [:]
    private var cur: [UInt64: Counters] = [:]
    private var hasPrev = false
    private let statisticsKey = "Statistics" as CFString

    func sample(now: UInt64, interval: TimeInterval) -> DiskSnapshot {
        let cap = capacity.value(now: now)
        var snap = DiskSnapshot(total: cap.total, available: cap.available)

        guard readCounters(into: &cur) else {
            // Keep `prev` so a transient IOKit failure doesn't produce a spike next time.
            return snap
        }
        if hasPrev {
            var readDelta: UInt64 = 0, writeDelta: UInt64 = 0
            // Per-driver deltas: a drive that appears mid-run contributes nothing until its second reading.
            for (id, c) in cur {
                guard let p = prev[id] else { continue }
                readDelta &+= MetricsMath.counterDelta(c.read, p.read)
                writeDelta &+= MetricsMath.counterDelta(c.written, p.written)
            }
            snap.readBytesPerSec = MetricsMath.rate(delta: readDelta, interval: interval)
            snap.writeBytesPerSec = MetricsMath.rate(delta: writeDelta, interval: interval)
        }
        swap(&prev, &cur)
        hasPrev = true
        return snap
    }

    private func readCounters(into out: inout [UInt64: Counters]) -> Bool {
        out.removeAll(keepingCapacity: true)
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else { return false }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }
        while case let entry = IOIteratorNext(iter), entry != 0 {
            defer { IOObjectRelease(entry) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
                  let stats = IORegistryEntryCreateCFProperty(entry, statisticsKey, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSDictionary else { continue }
            let r = (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            let w = (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            out[id] = Counters(read: r, written: w)
        }
        return true
    }
}
