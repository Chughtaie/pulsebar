import XCTest
import OptimizerCore
@testable import SystemMetrics

final class MetricsMathTests: XCTestCase {

    func testTickDeltaNormalWrapAndReset() {
        XCTAssertEqual(MetricsMath.tickDelta(150, 100), 50)
        XCTAssertEqual(MetricsMath.tickDelta(100, 100), 0)
        // 32-bit wrap: 0xFFFF_FFF0 -> 0x10 is 32 ticks
        XCTAssertEqual(MetricsMath.tickDelta(0x10, 0xFFFF_FFF0), 32)
        // reset (counter went far backwards without wrapping) -> 0, not ~4 billion
        XCTAssertEqual(MetricsMath.tickDelta(5, 1_000_000), 0)
    }

    func testCPUFractionsPerCore() {
        let prev = CPUTicks(user: 100, system: 50, idle: 800, nice: 0)
        let cur = CPUTicks(user: 130, system: 60, idle: 850, nice: 10)   // +30 user, +10 nice, +10 sys, +50 idle
        let f = MetricsMath.cpuFractions(prev: prev, cur: cur)
        XCTAssertEqual(f.user, 0.4, accuracy: 1e-9)
        XCTAssertEqual(f.system, 0.1, accuracy: 1e-9)
        XCTAssertEqual(f.usage, 0.5, accuracy: 1e-9)
    }

    func testCPUFractionsZeroIntervalAndReset() {
        let t = CPUTicks(user: 10, system: 10, idle: 10, nice: 0)
        XCTAssertEqual(MetricsMath.cpuFractions(prev: t, cur: t), CPUFractions())
        // all counters reset to small values -> every delta is 0 -> zero usage rather than garbage
        let f = MetricsMath.cpuFractions(prev: CPUTicks(user: 9_000_000, system: 9_000_000, idle: 9_000_000, nice: 0),
                                         cur: CPUTicks(user: 1, system: 1, idle: 1, nice: 0))
        XCTAssertEqual(f.usage, 0)
        // wrap on one counter still yields a sane fraction
        let w = MetricsMath.cpuFractions(prev: CPUTicks(user: UInt32.max - 9, system: 0, idle: 0, nice: 0),
                                         cur: CPUTicks(user: 10, system: 0, idle: 20, nice: 0))
        XCTAssertEqual(w.user, 0.5, accuracy: 1e-9)
    }

    func testCPUFractionsAggregate() {
        let prev = [CPUTicks(user: 0, system: 0, idle: 0, nice: 0), CPUTicks(user: 0, system: 0, idle: 0, nice: 0)]
        let cur = [CPUTicks(user: 100, system: 0, idle: 0, nice: 0), CPUTicks(user: 0, system: 20, idle: 80, nice: 0)]
        let f = MetricsMath.cpuFractions(prev: prev, cur: cur)
        XCTAssertEqual(f.user, 0.5, accuracy: 1e-9)
        XCTAssertEqual(f.system, 0.1, accuracy: 1e-9)
        XCTAssertEqual(f.usage, 0.6, accuracy: 1e-9)
        XCTAssertEqual(MetricsMath.cpuFractions(prev: [], cur: cur), CPUFractions())      // core count changed
        XCTAssertEqual(MetricsMath.cpuFractions(prev: cur, cur: cur), CPUFractions())     // zero interval
    }

    func testCounterDeltaAndRate() {
        XCTAssertEqual(MetricsMath.counterDelta(1500, 1000), 500)
        XCTAssertEqual(MetricsMath.counterDelta(10, 1000), 0)             // reset
        XCTAssertEqual(MetricsMath.rate(delta: 100, unitSize: 16384, interval: 2), 819_200, accuracy: 1e-6)
        XCTAssertEqual(MetricsMath.rate(delta: 100, interval: 0), 0)      // zero interval
        XCTAssertEqual(MetricsMath.rate(delta: 100, interval: -1), 0)
        XCTAssertEqual(MetricsMath.rate(delta: 100, interval: .nan), 0)
        XCTAssertEqual(MetricsMath.rate(delta: 0, interval: 1), 0)
    }

    func testPressureMapping() {
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: 1), .normal)
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: 2), .warning)
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: 4), .critical)
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: 0), .normal)
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: 3), .normal)
        XCTAssertEqual(MetricsMath.pressure(fromKernelLevel: -1), .normal)
    }

    func testMemoryBreakdown() {
        let page: UInt64 = 16384
        let total: UInt64 = 1000 * page
        let b = MetricsMath.memory(total: total, pageSize: page, internalPages: 400, purgeablePages: 50,
                                   wiredPages: 100, compressorPages: 150, externalPages: 200)
        XCTAssertEqual(b.app, 350 * page)
        XCTAssertEqual(b.wired, 100 * page)
        XCTAssertEqual(b.compressed, 150 * page)
        XCTAssertEqual(b.cached, 250 * page)
        XCTAssertEqual(b.used, 600 * page)
        XCTAssertEqual(b.free, 150 * page)
        XCTAssertEqual(b.used + b.cached + b.free, total)
        // over-committed counts clamp free at 0; purgeable > internal clamps app at 0
        let c = MetricsMath.memory(total: total, pageSize: page, internalPages: 10, purgeablePages: 50,
                                   wiredPages: 900, compressorPages: 200, externalPages: 100)
        XCTAssertEqual(c.app, 0)
        XCTAssertEqual(c.free, 0)
    }

    func testMachToNanos() {
        XCTAssertEqual(MetricsMath.machToNanos(24_000_000, numer: 125, denom: 3), 1_000_000_000)  // Apple Silicon
        XCTAssertEqual(MetricsMath.machToNanos(12345, numer: 1, denom: 1), 12345)                 // Intel
        XCTAssertEqual(MetricsMath.machToNanos(0, numer: 125, denom: 3), 0)
        XCTAssertEqual(MetricsMath.machToNanos(100, numer: 125, denom: 0), 0)
        // ticks * numer overflows 64 bits but the result fits
        let big: UInt64 = 300_000_000_000_000_000
        XCTAssertEqual(MetricsMath.machToNanos(big, numer: 125, denom: 3), big / 3 * 125)
        XCTAssertEqual(MetricsMath.machToNanos(UInt64.max, numer: 125, denom: 3), UInt64.max)     // saturates
    }

    func testCPUPercent() {
        XCTAssertEqual(MetricsMath.cpuPercent(deltaNanos: 1_000_000_000, intervalNanos: 1_000_000_000, maxPercent: 800), 100, accuracy: 1e-9)
        XCTAssertEqual(MetricsMath.cpuPercent(deltaNanos: 3_000_000_000, intervalNanos: 2_000_000_000, maxPercent: 800), 150, accuracy: 1e-9)
        XCTAssertEqual(MetricsMath.cpuPercent(deltaNanos: 1_000_000_000, intervalNanos: 0, maxPercent: 800), 0)   // zero interval
        XCTAssertEqual(MetricsMath.cpuPercent(deltaNanos: 100_000_000_000, intervalNanos: 1_000_000_000, maxPercent: 800), 800)  // clamp
    }

    func testBundleCandidates() {
        XCTAssertEqual(MetricsMath.bundleCandidates(forPath: "/usr/libexec/foo"), [])
        XCTAssertEqual(MetricsMath.bundleCandidates(forPath: "/Applications/Safari.app/Contents/MacOS/Safari"),
                       ["/Applications/Safari.app"])
        XCTAssertEqual(MetricsMath.bundleCandidates(
            forPath: "/Applications/Google Chrome.app/Contents/Frameworks/F.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
            ["/Applications/Google Chrome.app/Contents/Frameworks/F.framework/Helpers/Google Chrome Helper.app",
             "/Applications/Google Chrome.app"])
        XCTAssertEqual(MetricsMath.bundleCandidates(forPath: "/Applications/Foo.app"), [])   // not inside the bundle
        XCTAssertEqual(MetricsMath.bundleCandidates(forPath: "/Applications/Foo.application/x"), [])
    }

    func testCoreKindsFallback() {
        XCTAssertEqual(MetricsMath.coreKindsFallback(coreCount: 4, performance: 2, efficiency: 2),
                       [.efficiency, .efficiency, .performance, .performance])
        XCTAssertEqual(MetricsMath.coreKindsFallback(coreCount: 4, performance: 0, efficiency: 0),
                       [.unknown, .unknown, .unknown, .unknown])
        XCTAssertEqual(MetricsMath.coreKindsFallback(coreCount: 8, performance: 4, efficiency: 2).filter { $0 == .unknown }.count, 8)
        XCTAssertEqual(MetricsMath.coreKindsFallback(coreCount: 0, performance: 0, efficiency: 0), [])
    }
}
