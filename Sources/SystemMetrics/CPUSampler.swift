import Darwin
import Foundation
import IOKit
import OptimizerCore

final class CPUSampler {
    private let host: mach_port_t
    private var prev: [CPUTicks] = []
    private var cur: [CPUTicks] = []
    private(set) var kinds: [CoreKind] = []

    init(host: mach_port_t) {
        self.host = host
    }

    func sample() -> CPUSnapshot {
        var snap = CPUSnapshot()
        snap.thermal = Self.thermal()
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 { snap.loadAverage = loads }

        guard readTicks(into: &cur) else { return snap }
        if kinds.count != cur.count { kinds = Self.coreKinds(coreCount: cur.count) }

        let havePrev = prev.count == cur.count
        var perCore: [CoreUsage] = []
        perCore.reserveCapacity(cur.count)
        for i in 0..<cur.count {
            let usage = havePrev ? MetricsMath.cpuFractions(prev: prev[i], cur: cur[i]).usage : 0
            perCore.append(CoreUsage(id: i, usage: usage, kind: kinds[i]))
        }
        snap.perCore = perCore
        if havePrev {
            let f = MetricsMath.cpuFractions(prev: prev, cur: cur)
            snap.userUsage = f.user
            snap.systemUsage = f.system
            snap.totalUsage = f.usage
        }
        swap(&prev, &cur)
        return snap
    }

    private func readTicks(into out: inout [CPUTicks]) -> Bool {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info else { return false }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        let n = Int(cpuCount)
        let stride = Int(CPU_STATE_MAX)
        guard n > 0, Int(infoCount) >= n * stride else { return false }
        out.removeAll(keepingCapacity: true)
        for i in 0..<n {
            let base = i * stride
            out.append(CPUTicks(user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                                idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                                nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])))
        }
        return true
    }

    static func thermal() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    // MARK: Core kinds

    /// Authoritative source: IODeviceTree:/cpus/cpuN "cluster-type" ("E"/"P") keyed by "logical-cpu-id".
    /// Fallback: hw.perflevel counts with efficiency cores first. Intel / unknown -> .unknown.
    static func coreKinds(coreCount: Int) -> [CoreKind] {
        if let map = ioRegistryClusterMap(), map.count == coreCount, (0..<coreCount).allSatisfy({ map[$0] != nil }) {
            return (0..<coreCount).map { map[$0] ?? .unknown }
        }
        let (p, e) = perfLevelCounts()
        return MetricsMath.coreKindsFallback(coreCount: coreCount, performance: p, efficiency: e)
    }

    /// (performance, efficiency) logical cpu counts from sysctl; (0, 0) when the machine has no perf levels.
    static func perfLevelCounts() -> (performance: Int, efficiency: Int) {
        guard let levels = Sysctl.int32("hw.nperflevels"), levels >= 2,
              let p = Sysctl.int32("hw.perflevel0.logicalcpu"),
              let e = Sysctl.int32("hw.perflevel1.logicalcpu") else { return (0, 0) }
        return (Int(p), Int(e))
    }

    static func ioRegistryClusterMap() -> [Int: CoreKind]? {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return nil }
        defer { IOObjectRelease(cpus) }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        var map: [Int: CoreKind] = [:]
        while case let child = IOIteratorNext(iter), child != 0 {
            defer { IOObjectRelease(child) }
            guard let idRef = IORegistryEntryCreateCFProperty(child, "logical-cpu-id" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber,
                  let typeRef = IORegistryEntryCreateCFProperty(child, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Data,
                  let first = typeRef.first else { continue }
            switch first {
            case UInt8(ascii: "E"): map[idRef.intValue] = .efficiency
            case UInt8(ascii: "P"): map[idRef.intValue] = .performance
            default: map[idRef.intValue] = .unknown
            }
        }
        return map.isEmpty ? nil : map
    }
}
