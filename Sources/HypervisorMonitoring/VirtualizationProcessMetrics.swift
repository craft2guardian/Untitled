import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Host-side measurement of the processes that actually run guests.
///
/// Virtualization.framework runs each VM in an XPC service process
/// (`com.apple.Virtualization.VirtualMachine`). Guest RAM and vCPU time are
/// charged to that process, not to HYPERVISOR, so this is where host cost is
/// visible. These are real kernel counters, but they are host-side numbers:
/// they include device emulation overhead and cannot be split per guest
/// process. If several VMs run, the values cover all of them.
public struct VirtualizationProcessSample: Sendable, Equatable {
    public var processCount: Int
    /// Sum of `ri_phys_footprint`: the figure Activity Monitor shows as Memory.
    /// Guest pages count only once the guest has touched them.
    public var physicalFootprintBytes: UInt64
    /// Cumulative user+system CPU time, in nanoseconds.
    public var cpuTimeNanoseconds: UInt64
    public var timestamp: Date
}

public final class VirtualizationProcessMonitor {
    public static let serviceIdentifier = "com.apple.Virtualization.VirtualMachine"
    private var previous: VirtualizationProcessSample?

    public init() {}

    public struct Reading: Sendable {
        public var sample: VirtualizationProcessSample
        /// CPU use since the previous reading, in "cores" (1.0 = one core busy).
        public var cpuCores: Double?
    }

    /// Take a sample; returns nil on non-Darwin hosts.
    public func read() -> Reading? {
        guard let sample = Self.sample() else { return nil }
        defer { previous = sample }
        guard let prev = previous else { return Reading(sample: sample, cpuCores: nil) }
        let wall = sample.timestamp.timeIntervalSince(prev.timestamp)
        guard wall > 0, sample.cpuTimeNanoseconds >= prev.cpuTimeNanoseconds,
              sample.processCount == prev.processCount else {
            return Reading(sample: sample, cpuCores: nil)
        }
        let cpu = Double(sample.cpuTimeNanoseconds - prev.cpuTimeNanoseconds) / 1e9
        return Reading(sample: sample, cpuCores: cpu / wall)
    }

    public static func sample() -> VirtualizationProcessSample? {
        #if canImport(Darwin)
        let capacity = Int(proc_listallpids(nil, 0)) + 32
        guard capacity > 32 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return nil }

        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)

        var processes = 0
        var footprint: UInt64 = 0
        var ticks: UInt64 = 0
        var pathBuffer = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
        for pid in pids.prefix(count) where pid > 0 {
            guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 else { continue }
            guard String(cString: pathBuffer).contains(serviceIdentifier) else { continue }
            var info = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }
            processes += 1
            footprint += info.ri_phys_footprint
            ticks += info.ri_user_time + info.ri_system_time
        }
        // On Apple silicon rusage CPU times are in Mach absolute-time units.
        let nanos = timebase.denom == 0 ? ticks : ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
        return VirtualizationProcessSample(processCount: processes, physicalFootprintBytes: footprint,
                                           cpuTimeNanoseconds: nanos, timestamp: Date())
        #else
        return nil
        #endif
    }
}
