import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Static facts about the host, gathered once.
public struct SystemInformation: Sendable, Equatable {
    public var machineModel: String
    public var cpuBrand: String
    public var architecture: String
    public var activeProcessorCount: Int
    public var physicalMemoryBytes: UInt64
    public var operatingSystem: String

    public static func current() -> SystemInformation {
        let info = ProcessInfo.processInfo
        #if canImport(Darwin)
        let model = sysctlString("hw.model") ?? "unknown"
        let brand = sysctlString("machdep.cpu.brand_string") ?? "unknown"
        #else
        let model = "unknown"
        let brand = LinuxProc.cpuModel() ?? "unknown"
        #endif
        return SystemInformation(machineModel: model,
                                 cpuBrand: brand,
                                 architecture: currentArchitecture,
                                 activeProcessorCount: info.activeProcessorCount,
                                 physicalMemoryBytes: info.physicalMemory,
                                 operatingSystem: info.operatingSystemVersionString)
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "other"
        #endif
    }

    /// True when this process runs translated by Rosetta 2. A translated
    /// process cannot use hardware virtualisation of ARM64 guests.
    public static var isTranslated: Bool {
        #if canImport(Darwin)
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
        #else
        false
        #endif
    }
}

#if canImport(Darwin)
func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return String(cString: buffer)
}

func sysctlInt(_ name: String) -> Int64? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    // Some sysctls are 32-bit; size tells us how many bytes were written.
    if size == MemoryLayout<Int32>.size { return Int64(Int32(truncatingIfNeeded: value)) }
    return value
}
#endif

enum LinuxProc {
    static func cpuModel() -> String? {
        guard let text = try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("model name") {
            return line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }
}
