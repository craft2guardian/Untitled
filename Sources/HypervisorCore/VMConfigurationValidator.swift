import Foundation

/// Limits that come from the host and the selected backend. Passed into the
/// validator so validation is pure and testable; the VZ backend fills the
/// framework limits from `VZVirtualMachineConfiguration`.
public struct HostLimits: Sendable, Equatable {
    public var hostCPUCount: Int
    public var hostPhysicalMemoryBytes: UInt64
    public var minimumCPUCount: Int
    public var maximumCPUCount: Int
    public var minimumMemoryBytes: UInt64
    public var maximumMemoryBytes: UInt64
    /// Memory left for macOS and other apps before a guest allocation is
    /// considered unsafe. Unified memory is shared with the GPU and host.
    public var hostReserveBytes: UInt64

    public init(hostCPUCount: Int,
                hostPhysicalMemoryBytes: UInt64,
                minimumCPUCount: Int = 1,
                maximumCPUCount: Int = .max,
                minimumMemoryBytes: UInt64 = 128 * ByteSize.mib,
                maximumMemoryBytes: UInt64 = .max,
                hostReserveBytes: UInt64 = 4 * ByteSize.gib) {
        self.hostCPUCount = hostCPUCount
        self.hostPhysicalMemoryBytes = hostPhysicalMemoryBytes
        self.minimumCPUCount = minimumCPUCount
        self.maximumCPUCount = maximumCPUCount
        self.minimumMemoryBytes = minimumMemoryBytes
        self.maximumMemoryBytes = maximumMemoryBytes
        self.hostReserveBytes = hostReserveBytes
    }

    /// Limits from the running process only (no backend limits applied).
    public static var currentHost: HostLimits {
        HostLimits(hostCPUCount: ProcessInfo.processInfo.activeProcessorCount,
                   hostPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
    }

    /// Largest vCPU count worth offering: never more than the host has.
    public var effectiveMaximumCPUCount: Int { min(maximumCPUCount, hostCPUCount) }

    /// Largest guest allocation the validator accepts without an error.
    public var effectiveMaximumMemoryBytes: UInt64 {
        let hostBound = hostPhysicalMemoryBytes > hostReserveBytes ? hostPhysicalMemoryBytes - hostReserveBytes : 0
        return min(maximumMemoryBytes, hostBound)
    }

    /// Above this the validator warns: half of physical memory.
    public var memoryWarningThresholdBytes: UInt64 { hostPhysicalMemoryBytes / 2 }
}

public struct ValidationIssue: Sendable, Equatable, CustomStringConvertible {
    public enum Severity: String, Sendable { case warning, error }
    public enum Field: String, Sendable { case name, cpu, memory, disk, boot, installMedia, network, display, backend }

    public var severity: Severity
    public var field: Field
    public var message: String

    public var description: String { "[\(severity.rawValue)] \(field.rawValue): \(message)" }
}

public struct ValidationReport: Sendable, Equatable {
    public var issues: [ValidationIssue]
    public var errors: [ValidationIssue] { issues.filter { $0.severity == .error } }
    public var warnings: [ValidationIssue] { issues.filter { $0.severity == .warning } }
    public var isValid: Bool { errors.isEmpty }
}

/// Pure validation of a configuration against host and backend limits.
/// File-system checks (does the ISO exist?) are separate: see `validateFiles`.
public enum VMConfigurationValidator {
    public static let minimumDiskBytes: UInt64 = 1 * ByteSize.gib
    public static let maximumDiskBytes: UInt64 = 16 * 1024 * ByteSize.gib
    public static let maximumNameLength = 64

    public static func validate(_ c: VMConfiguration, limits: HostLimits) -> ValidationReport {
        var issues: [ValidationIssue] = []
        func error(_ f: ValidationIssue.Field, _ m: String) { issues.append(.init(severity: .error, field: f, message: m)) }
        func warn(_ f: ValidationIssue.Field, _ m: String) { issues.append(.init(severity: .warning, field: f, message: m)) }

        // Name: used as the bundle directory name, so it must be a safe path component.
        let trimmed = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            error(.name, "Name must not be empty.")
        } else if trimmed != c.name {
            error(.name, "Name must not start or end with whitespace.")
        } else if c.name.count > maximumNameLength {
            error(.name, "Name must be at most \(maximumNameLength) characters.")
        } else if c.name.contains("/") || c.name.contains(":") || c.name.hasPrefix(".") {
            error(.name, "Name must not contain '/' or ':' or start with '.'.")
        }

        // Backend
        if c.backend == .hypervisor {
            error(.backend, "The Hypervisor.framework backend is experimental and cannot run guests yet.")
        }

        // CPU
        if c.cpuCount < limits.minimumCPUCount {
            error(.cpu, "At least \(limits.minimumCPUCount) vCPU(s) required.")
        } else if c.cpuCount > limits.maximumCPUCount {
            error(.cpu, "The backend allows at most \(limits.maximumCPUCount) vCPUs.")
        } else if c.cpuCount > limits.hostCPUCount {
            error(.cpu, "\(c.cpuCount) vCPUs exceeds the host's \(limits.hostCPUCount) cores.")
        } else if c.cpuCount == limits.hostCPUCount {
            warn(.cpu, "Allocating every host core leaves none for macOS; expect host stalls under guest load.")
        }

        // Memory
        if c.memoryBytes % ByteSize.mib != 0 {
            error(.memory, "Memory must be a whole number of MiB.")
        }
        if c.memoryBytes < limits.minimumMemoryBytes {
            error(.memory, "At least \(ByteSize.format(limits.minimumMemoryBytes)) required.")
        } else if c.memoryBytes > limits.maximumMemoryBytes {
            error(.memory, "The backend allows at most \(ByteSize.format(limits.maximumMemoryBytes)).")
        } else if c.memoryBytes > limits.effectiveMaximumMemoryBytes {
            error(.memory, "\(ByteSize.format(c.memoryBytes)) leaves less than \(ByteSize.format(limits.hostReserveBytes)) for macOS on a \(ByteSize.format(limits.hostPhysicalMemoryBytes)) host.")
        } else if c.memoryBytes > limits.memoryWarningThresholdBytes {
            warn(.memory, "\(ByteSize.format(c.memoryBytes)) is more than half of host memory; the host may swap.")
        }
        if c.guestOS == .fedora && c.memoryBytes < 2 * ByteSize.gib {
            warn(.memory, "Fedora KDE Plasma needs at least 2 GiB; 4 GiB or more is recommended.")
        }

        // Disks
        var seenFiles = Set<String>()
        for disk in c.disks {
            if disk.fileName.isEmpty || disk.fileName.contains("/") || disk.fileName.hasPrefix(".") {
                error(.disk, "Disk file name '\(disk.fileName)' must be a plain file name inside the VM bundle.")
            }
            if !seenFiles.insert(disk.fileName).inserted {
                error(.disk, "Disk file '\(disk.fileName)' is listed twice.")
            }
            if disk.capacityBytes < minimumDiskBytes {
                error(.disk, "Disk '\(disk.fileName)' must be at least \(ByteSize.format(minimumDiskBytes)).")
            } else if disk.capacityBytes > maximumDiskBytes {
                error(.disk, "Disk '\(disk.fileName)' exceeds \(ByteSize.format(maximumDiskBytes)).")
            }
            if disk.capacityBytes % 512 != 0 {
                error(.disk, "Disk '\(disk.fileName)' size must be a multiple of 512 bytes.")
            }
            if disk.synchronizationMode == .none && !disk.readOnly {
                warn(.disk, "Disk '\(disk.fileName)' ignores guest flushes; data can be lost if the host crashes.")
            }
        }

        // Boot
        switch c.boot {
        case .efi:
            let hasMedia = c.installMedia?.attached == true
            if c.disks.isEmpty && !hasMedia {
                error(.boot, "EFI boot needs a disk or attached installation media.")
            }
        case let .linuxKernel(kernelPath, _, _):
            if kernelPath.isEmpty { error(.boot, "Direct kernel boot needs a kernel path.") }
        }

        // Install media
        if let media = c.installMedia, media.path.isEmpty {
            error(.installMedia, "Installation media path is empty.")
        }

        // Network
        if c.network.mode != .none, let mac = c.network.macAddress, !MACAddress.isValid(mac) {
            error(.network, "MAC address '\(mac)' is not valid.")
        }

        // Display
        let d = c.display
        if d.widthPixels < 640 || d.heightPixels < 480 || d.widthPixels > 8192 || d.heightPixels > 8192 {
            error(.display, "Display size must be between 640×480 and 8192×8192.")
        }

        // Experimental GPU
        if c.devices.gpuAcceleration {
            warn(.display, "The 3D GPU is experimental. Expect up to 2 GiB more host memory use than the guest's \(ByteSize.format(c.memoryBytes)), and save unsaved work often. Only one running VM can use it.")
        }

        return ValidationReport(issues: issues)
    }

    /// Checks that referenced host files exist. Kept separate so the pure
    /// validator can run before files are chosen.
    public static func validateFiles(_ c: VMConfiguration, fileManager: FileManager = .default) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        if let media = c.installMedia, media.attached, !fileManager.fileExists(atPath: media.path) {
            issues.append(.init(severity: .error, field: .installMedia, message: "Installation media not found at \(media.path)."))
        }
        if case let .linuxKernel(kernel, initrd, _) = c.boot {
            if !fileManager.fileExists(atPath: kernel) {
                issues.append(.init(severity: .error, field: .boot, message: "Kernel not found at \(kernel)."))
            }
            if let initrd, !fileManager.fileExists(atPath: initrd) {
                issues.append(.init(severity: .error, field: .boot, message: "Initial ramdisk not found at \(initrd)."))
            }
        }
        return issues
    }
}
