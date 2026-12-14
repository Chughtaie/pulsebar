import Foundation
import OptimizerCore

/// Raw per-core tick counters from `host_processor_info` (100 Hz, 32-bit, wrap after ~497 days).
struct CPUTicks: Equatable {
    var user: UInt32 = 0
    var system: UInt32 = 0
    var idle: UInt32 = 0
    var nice: UInt32 = 0
}

struct CPUFractions: Equatable {
    var user: Double = 0      // includes nice
    var system: Double = 0
    var usage: Double { min(1, user + system) }
}

struct MemoryBreakdown: Equatable {
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64
    var cached: UInt64
    var used: UInt64
    var free: UInt64
}

/// Pure arithmetic used by the samplers. No system calls — unit-tested with synthetic input.
enum MetricsMath {

    /// Delta of a 32-bit tick counter. Handles wrap-around (cur < prev by a small modular distance).
    /// A "delta" larger than 2^31 cannot be a real interval, so it is treated as a counter reset -> 0.
    static func tickDelta(_ cur: UInt32, _ prev: UInt32) -> UInt32 {
        let d = cur &- prev
        return d > UInt32(Int32.max) ? 0 : d
    }

    /// Usage fractions (0...1) between two tick readings. Zero elapsed ticks -> all zero.
    static func cpuFractions(prev: CPUTicks, cur: CPUTicks) -> CPUFractions {
        let user = Double(tickDelta(cur.user, prev.user)) + Double(tickDelta(cur.nice, prev.nice))
        let system = Double(tickDelta(cur.system, prev.system))
        let idle = Double(tickDelta(cur.idle, prev.idle))
        let total = user + system + idle
        guard total > 0 else { return CPUFractions() }
        return CPUFractions(user: user / total, system: system / total)
    }

    /// Aggregate fractions across all cores (sums tick deltas, so idle cores weigh in correctly).
    static func cpuFractions(prev: [CPUTicks], cur: [CPUTicks]) -> CPUFractions {
        guard prev.count == cur.count, !cur.isEmpty else { return CPUFractions() }
        var user = 0.0, system = 0.0, idle = 0.0
        for i in 0..<cur.count {
            user += Double(tickDelta(cur[i].user, prev[i].user)) + Double(tickDelta(cur[i].nice, prev[i].nice))
            system += Double(tickDelta(cur[i].system, prev[i].system))
            idle += Double(tickDelta(cur[i].idle, prev[i].idle))
        }
        let total = user + system + idle
        guard total > 0 else { return CPUFractions() }
        return CPUFractions(user: user / total, system: system / total)
    }

    /// Delta of a monotonically increasing 64-bit counter; a decrease means the counter was reset -> 0.
    static func counterDelta(_ cur: UInt64, _ prev: UInt64) -> UInt64 {
        cur >= prev ? cur - prev : 0
    }

    /// units/sec. Zero or negative interval -> 0 (never inf/NaN).
    static func rate(delta: UInt64, unitSize: UInt64 = 1, interval: TimeInterval) -> Double {
        guard interval > 0, interval.isFinite else { return 0 }
        return Double(delta) * Double(unitSize) / interval
    }

    /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical. Anything else -> normal.
    static func pressure(fromKernelLevel level: Int32) -> PressureLevel {
        switch level {
        case 2: return .warning
        case 4: return .critical
        default: return .normal
        }
    }

    /// Activity Monitor's memory breakdown from vm_statistics64 page counts.
    static func memory(total: UInt64, pageSize: UInt64, internalPages: UInt64, purgeablePages: UInt64,
                       wiredPages: UInt64, compressorPages: UInt64, externalPages: UInt64) -> MemoryBreakdown {
        let app = (internalPages > purgeablePages ? internalPages - purgeablePages : 0) * pageSize
        let wired = wiredPages * pageSize
        let compressed = compressorPages * pageSize
        let cached = (externalPages + purgeablePages) * pageSize
        let used = app + wired + compressed
        let taken = used + cached
        let free = total > taken ? total - taken : 0
        return MemoryBreakdown(app: app, wired: wired, compressed: compressed, cached: cached, used: used, free: free)
    }

    /// Mach absolute time units -> nanoseconds (125/3 on Apple Silicon, 1/1 on Intel). Overflow-safe.
    static func machToNanos(_ ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom != 0 else { return 0 }
        if numer == denom { return ticks }
        let (hi, lo) = ticks.multipliedFullWidth(by: UInt64(numer))
        if hi >= UInt64(denom) { return UInt64.max }   // quotient would not fit
        return UInt64(denom).dividingFullWidth((hi, lo)).quotient
    }

    /// 100 == one full core. Zero interval -> 0. Clamped to [0, maxPercent].
    static func cpuPercent(deltaNanos: UInt64, intervalNanos: UInt64, maxPercent: Double) -> Double {
        guard intervalNanos > 0 else { return 0 }
        let p = Double(deltaNanos) / Double(intervalNanos) * 100
        return min(max(0, p), maxPercent)
    }

    /// Every enclosing ".app" bundle path of an executable path, innermost first.
    /// "/Applications/A.app/Contents/Frameworks/H.app/Contents/MacOS/H" -> [".../H.app", "/Applications/A.app"]
    static func bundleCandidates(forPath path: String) -> [String] {
        var result: [String] = []
        var searchStart = path.startIndex
        while let r = path.range(of: ".app/", range: searchStart..<path.endIndex) {
            result.append(String(path[path.startIndex..<path.index(r.upperBound, offsetBy: -1)]))
            searchStart = r.upperBound
        }
        result.reverse()
        return result
    }

    /// Core kinds by index when the IORegistry cluster map is unavailable. On Apple Silicon the
    /// efficiency cluster comes first in logical cpu order (verified on M2: cpu0-3 E, cpu4-7 P).
    static func coreKindsFallback(coreCount: Int, performance: Int, efficiency: Int) -> [CoreKind] {
        guard coreCount > 0 else { return [] }
        guard performance >= 0, efficiency >= 0, performance + efficiency == coreCount, performance + efficiency > 0 else {
            return Array(repeating: .unknown, count: coreCount)
        }
        return Array(repeating: CoreKind.efficiency, count: efficiency) + Array(repeating: CoreKind.performance, count: performance)
    }
}
