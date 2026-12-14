import Darwin
import Foundation

/// Small sysctl helpers. `Sysctl.MIB` caches the name -> MIB translation so hot reads are one syscall.
enum Sysctl {
    struct MIB {
        var mib: [Int32]
        init?(_ name: String) {
            var buf = [Int32](repeating: 0, count: Int(CTL_MAXNAME))
            var len = buf.count
            guard sysctlnametomib(name, &buf, &len) == 0 else { return nil }
            mib = Array(buf[0..<len])
        }
        /// Reads a fixed-size value. Returns nil on failure or size mismatch.
        mutating func read<T>(_ initial: T) -> T? {
            var value = initial
            var size = MemoryLayout<T>.size
            let rc = withUnsafeMutableBytes(of: &value) { sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0) }
            return (rc == 0 && size == MemoryLayout<T>.size) ? value : nil
        }
    }

    static func int32(_ name: String) -> Int32? {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
    }

    static func uint64(_ name: String) -> UInt64? {
        var v: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
    }
}

@inline(__always) func uptimeNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
