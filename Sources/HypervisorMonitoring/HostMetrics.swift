import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// macOS memory pressure as reported by the kernel (kern.memorystatus_vm_pressure_level).
public enum MemoryPressure: String, Sendable {
    case normal, warning, critical, unknown
}

/// One sample of host memory, all measured by the host OS (not estimated).
public struct HostMemorySample: Sendable, Equatable {
    public var physicalBytes: UInt64
    /// Pages the kernel can hand out immediately (free + speculative).
    public var freeBytes: UInt64
    /// Wired (non-pageable) memory.
    public var wiredBytes: UInt64
    /// Memory held by the compressor.
    public var compressedBytes: UInt64
    /// Anonymous + file-backed pages in active/inactive queues.
    public var activeBytes: UInt64
    public var inactiveBytes: UInt64
    public var swapUsedBytes: UInt64
    public var pressure: MemoryPressure

    /// Approximation of Activity Monitor's "Memory Used": physical minus free
    /// minus inactive (reclaimable) pages.
    public var usedBytes: UInt64 {
        let reclaimable = freeBytes + inactiveBytes
        return physicalBytes > reclaimable ? physicalBytes - reclaimable : 0
    }
}

public enum HostMetrics {
    public static func sampleMemory() -> HostMemorySample? {
        #if canImport(Darwin)
        return darwinSample()
        #else
        return linuxSample()
        #endif
    }

    #if canImport(Darwin)
    private static func darwinSample() -> HostMemorySample? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = UInt64(sysctlInt("hw.pagesize") ?? 16384)

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapUsed: UInt64 = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 ? UInt64(swap.xsu_used) : 0

        let pressure: MemoryPressure
        switch sysctlInt("kern.memorystatus_vm_pressure_level") {
        case 1: pressure = .normal
        case 2: pressure = .warning
        case 4: pressure = .critical
        default: pressure = .unknown
        }
        return HostMemorySample(
            physicalBytes: ProcessInfo.processInfo.physicalMemory,
            freeBytes: (UInt64(stats.free_count) + UInt64(stats.speculative_count)) * page,
            wiredBytes: UInt64(stats.wire_count) * page,
            compressedBytes: UInt64(stats.compressor_page_count) * page,
            activeBytes: UInt64(stats.active_count) * page,
            inactiveBytes: UInt64(stats.inactive_count) * page,
            swapUsedBytes: swapUsed,
            pressure: pressure)
    }
    #else
    /// Linux implementation, used by tests and CI on Linux hosts.
    static func linuxSample() -> HostMemorySample? {
        guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else { return nil }
        return parseMeminfo(text)
    }
    #endif

    /// Parse /proc/meminfo (values in kB). Internal for testing.
    static func parseMeminfo(_ text: String) -> HostMemorySample? {
        var values: [String: UInt64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let number = parts[1].split(separator: " ").first.flatMap { UInt64($0) }
            if let number { values[String(parts[0])] = number * 1024 }
        }
        guard let total = values["MemTotal"], let free = values["MemFree"] else { return nil }
        let swapTotal = values["SwapTotal"] ?? 0
        let swapFree = values["SwapFree"] ?? 0
        return HostMemorySample(physicalBytes: total,
                                freeBytes: free,
                                wiredBytes: values["Unevictable"] ?? 0,
                                compressedBytes: 0,
                                activeBytes: values["Active"] ?? 0,
                                inactiveBytes: values["Inactive"] ?? 0,
                                swapUsedBytes: swapTotal > swapFree ? swapTotal - swapFree : 0,
                                pressure: .unknown)
    }
}
