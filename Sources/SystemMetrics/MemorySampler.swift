import Darwin
import Foundation
import OptimizerCore

final class MemorySampler {
    private let host: mach_port_t
    let total: UInt64
    let pageSize: UInt64
    private var pressureMIB = Sysctl.MIB("kern.memorystatus_vm_pressure_level")
    private var swapMIB = Sysctl.MIB("vm.swapusage")
    private var prevSwapIns: UInt64 = 0
    private var prevSwapOuts: UInt64 = 0
    private var hasPrev = false

    init(host: mach_port_t) {
        self.host = host
        total = Sysctl.uint64("hw.memsize") ?? ProcessInfo.processInfo.physicalMemory
        var ps: vm_size_t = 0
        if host_page_size(host, &ps) == KERN_SUCCESS, ps > 0 { pageSize = UInt64(ps) } else { pageSize = UInt64(vm_kernel_page_size) }
    }

    func sample(interval: TimeInterval) -> MemorySnapshot {
        var snap = MemorySnapshot(total: total)

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let b = MetricsMath.memory(total: total, pageSize: pageSize,
                                       internalPages: UInt64(stats.internal_page_count),
                                       purgeablePages: UInt64(stats.purgeable_count),
                                       wiredPages: UInt64(stats.wire_count),
                                       compressorPages: UInt64(stats.compressor_page_count),
                                       externalPages: UInt64(stats.external_page_count))
            snap.appMemory = b.app; snap.wired = b.wired; snap.compressed = b.compressed
            snap.cachedFiles = b.cached; snap.used = b.used; snap.free = b.free

            if hasPrev {
                snap.swapInRate = MetricsMath.rate(delta: MetricsMath.counterDelta(stats.swapins, prevSwapIns),
                                                   unitSize: pageSize, interval: interval)
                snap.swapOutRate = MetricsMath.rate(delta: MetricsMath.counterDelta(stats.swapouts, prevSwapOuts),
                                                    unitSize: pageSize, interval: interval)
            }
            prevSwapIns = stats.swapins
            prevSwapOuts = stats.swapouts
            hasPrev = true
        }

        if let level = pressureMIB?.read(Int32(0)) { snap.pressure = MetricsMath.pressure(fromKernelLevel: level) }
        if let sw = swapMIB?.read(xsw_usage()) {
            snap.swapTotal = sw.xsu_total
            snap.swapUsed = sw.xsu_used
        }
        return snap
    }
}
