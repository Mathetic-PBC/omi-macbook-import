import Darwin
import Foundation

/// Memory of this process as the system accounts it.
public struct ProcessMemory: Sendable {
    /// Memory footprint now, in bytes: what Activity Monitor shows as Memory.
    public var footprint: UInt64
    /// The highest the footprint has been since the process started. This is
    /// the "peak memory footprint" line of `/usr/bin/time -l`.
    public var peakFootprint: UInt64
    /// Resident size now. Includes file-backed pages (mapped model files,
    /// the mapped recording) that the system can drop without swapping, so
    /// it reads higher than the footprint.
    public var resident: UInt64
    /// The highest resident size: the "maximum resident set size" line of
    /// `/usr/bin/time -l`.
    public var peakResident: UInt64

    public static func current() -> ProcessMemory {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        guard status == 0 else {
            return ProcessMemory(footprint: 0, peakFootprint: 0, resident: 0, peakResident: UInt64(usage.ru_maxrss))
        }
        return ProcessMemory(
            footprint: info.ri_phys_footprint, peakFootprint: info.ri_lifetime_max_phys_footprint,
            resident: info.ri_resident_size, peakResident: UInt64(usage.ru_maxrss))
    }
}
