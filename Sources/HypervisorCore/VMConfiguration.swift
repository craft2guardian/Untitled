import Foundation

/// Byte-size helpers. Guest memory and disk sizes are always stored in bytes.
public enum ByteSize {
    public static let kib: UInt64 = 1024
    public static let mib: UInt64 = 1024 * 1024
    public static let gib: UInt64 = 1024 * 1024 * 1024

    public static func format(_ bytes: UInt64) -> String {
        if bytes >= gib, bytes % gib == 0 { return "\(bytes / gib) GiB" }
        if bytes >= gib { return String(format: "%.1f GiB", Double(bytes) / Double(gib)) }
        if bytes >= mib { return "\(bytes / mib) MiB" }
        return "\(bytes) B"
    }
}

/// Which implementation runs the virtual machine.
public enum BackendKind: String, Codable, Sendable, CaseIterable {
    /// Apple Virtualization.framework — the production backend.
    case virtualization
    /// Apple Hypervisor.framework — experimental, not yet implemented.
    case hypervisor

    public var displayName: String {
        switch self {
        case .virtualization: "Virtualization.framework"
        case .hypervisor: "Hypervisor.framework (experimental)"
        }
    }
}

public enum GuestArchitecture: String, Codable, Sendable {
    case arm64
}

public enum GuestOperatingSystem: String, Codable, Sendable, CaseIterable {
    case fedora
    case genericLinux

    public var displayName: String {
        switch self {
        case .fedora: "Fedora Linux"
        case .genericLinux: "Linux"
        }
    }
}

/// How the guest boots.
public enum BootConfiguration: Codable, Sendable, Equatable {
    /// UEFI firmware with a persistent NVRAM variable store in the VM bundle.
    /// Used for installers (ISO) and installed systems.
    case efi
    /// Direct kernel boot. `kernelPath` must be an uncompressed ARM64 `Image`
    /// (Virtualization.framework does not decompress kernels).
    case linuxKernel(kernelPath: String, initialRamdiskPath: String?, commandLine: String)
}

/// Host-side caching policy for a disk image. Mirrors the options
/// Virtualization.framework offers without depending on it.
public enum DiskCachingMode: String, Codable, Sendable, CaseIterable {
    case automatic, cached, uncached
}

/// How guest flush requests reach the host's storage.
public enum DiskSynchronizationMode: String, Codable, Sendable, CaseIterable {
    /// Flush all the way to permanent storage (F_FULLFSYNC). Safest, slowest.
    case full
    /// fsync(2): reaches the drive but may stay in its volatile cache.
    case fsync
    /// Ignore guest flushes. Only for disposable disks.
    case none
}

public struct DiskConfiguration: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// File name, relative to the VM bundle.
    public var fileName: String
    /// Logical capacity in bytes. The image is sparse, so this is not host usage.
    public var capacityBytes: UInt64
    public var readOnly: Bool
    public var cachingMode: DiskCachingMode
    public var synchronizationMode: DiskSynchronizationMode

    public init(id: UUID = UUID(),
                fileName: String,
                capacityBytes: UInt64,
                readOnly: Bool = false,
                cachingMode: DiskCachingMode = .cached,
                synchronizationMode: DiskSynchronizationMode = .fsync) {
        self.id = id
        self.fileName = fileName
        self.capacityBytes = capacityBytes
        self.readOnly = readOnly
        self.cachingMode = cachingMode
        self.synchronizationMode = synchronizationMode
    }
}

/// Removable installation media (an ISO or raw installer image).
public struct InstallMediaConfiguration: Codable, Sendable, Equatable {
    /// Absolute path on the host. Installation media is never copied.
    public var path: String
    /// When false the media stays recorded but is not attached at boot,
    /// which is how an installed system boots from its own disk.
    public var attached: Bool

    public init(path: String, attached: Bool = true) {
        self.path = path
        self.attached = attached
    }
}

public enum NetworkMode: String, Codable, Sendable, CaseIterable {
    /// VirtIO NIC behind the host's NAT. No extra entitlement required.
    case nat
    /// No network device.
    case none

    public var displayName: String {
        switch self {
        case .nat: "NAT (shared host connection)"
        case .none: "No network"
        }
    }
}

public struct NetworkConfiguration: Codable, Sendable, Equatable {
    public var mode: NetworkMode
    /// Locally administered MAC, persisted so the guest keeps its DHCP lease
    /// and interface identity. Generated when the VM is created.
    public var macAddress: String?

    public init(mode: NetworkMode = .nat, macAddress: String? = nil) {
        self.mode = mode
        self.macAddress = macAddress
    }
}

public struct DisplayConfiguration: Codable, Sendable, Equatable {
    /// Initial scanout size. The guest may be resized from the host window
    /// when the backend supports automatic display reconfiguration.
    public var widthPixels: Int
    public var heightPixels: Int
    public var automaticallyReconfigures: Bool

    public init(widthPixels: Int = 1920, heightPixels: Int = 1200, automaticallyReconfigures: Bool = true) {
        self.widthPixels = widthPixels
        self.heightPixels = heightPixels
        self.automaticallyReconfigures = automaticallyReconfigures
    }
}

/// Optional paravirtual devices. Each is cheap; they can be switched off for
/// benchmarking minimal configurations.
public struct DeviceOptions: Codable, Sendable, Equatable {
    /// VirtIO console carrying a serial port; output is logged in the bundle.
    public var serialConsole: Bool
    /// VirtIO entropy source (guest /dev/hwrng): speeds up early boot entropy.
    public var entropy: Bool
    /// VirtIO traditional memory balloon.
    public var memoryBalloon: Bool
    /// VirtIO sound output to the host's default device.
    public var audioOutput: Bool
    /// SPICE agent port for clipboard sharing (guest needs spice-vdagent).
    public var clipboardSharing: Bool
    /// Experimental: a second, render-only GPU whose Vulkan and OpenGL work
    /// runs on the host GPU (Documentation/GPU.md). Off unless turned on.
    public var gpuAcceleration: Bool

    public init(serialConsole: Bool = true,
                entropy: Bool = true,
                memoryBalloon: Bool = true,
                audioOutput: Bool = true,
                clipboardSharing: Bool = true,
                gpuAcceleration: Bool = false) {
        self.serialConsole = serialConsole
        self.entropy = entropy
        self.memoryBalloon = memoryBalloon
        self.audioOutput = audioOutput
        self.clipboardSharing = clipboardSharing
        self.gpuAcceleration = gpuAcceleration
    }

    /// `gpuAcceleration` was added after 0.1.0: files without it mean "off".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serialConsole = try c.decode(Bool.self, forKey: .serialConsole)
        entropy = try c.decode(Bool.self, forKey: .entropy)
        memoryBalloon = try c.decode(Bool.self, forKey: .memoryBalloon)
        audioOutput = try c.decode(Bool.self, forKey: .audioOutput)
        clipboardSharing = try c.decode(Bool.self, forKey: .clipboardSharing)
        gpuAcceleration = try c.decodeIfPresent(Bool.self, forKey: .gpuAcceleration) ?? false
    }
}

/// The single source of truth for one virtual machine. Persisted as
/// `config.json` inside the VM bundle. Nothing else in the project hardcodes
/// VM resource values; defaults live in `VMConfiguration.Defaults`.
public struct VMConfiguration: Codable, Sendable, Equatable, Identifiable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var guestOS: GuestOperatingSystem
    public var architecture: GuestArchitecture
    public var backend: BackendKind
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var boot: BootConfiguration
    public var disks: [DiskConfiguration]
    public var installMedia: InstallMediaConfiguration?
    public var network: NetworkConfiguration
    public var display: DisplayConfiguration
    public var devices: DeviceOptions
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String,
                guestOS: GuestOperatingSystem,
                architecture: GuestArchitecture = .arm64,
                backend: BackendKind = .virtualization,
                cpuCount: Int,
                memoryBytes: UInt64,
                boot: BootConfiguration = .efi,
                disks: [DiskConfiguration],
                installMedia: InstallMediaConfiguration? = nil,
                network: NetworkConfiguration = NetworkConfiguration(),
                display: DisplayConfiguration = DisplayConfiguration(),
                devices: DeviceOptions = DeviceOptions(),
                createdAt: Date = Date()) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.name = name
        self.guestOS = guestOS
        self.architecture = architecture
        self.backend = backend
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.boot = boot
        self.disks = disks
        self.installMedia = installMedia
        self.network = network
        self.display = display
        self.devices = devices
        self.createdAt = createdAt
    }

    /// Centralised default values.
    public enum Defaults {
        public static let name = "Fedora KDE"
        public static let cpuCount = 4
        public static let memoryBytes: UInt64 = 6 * ByteSize.gib
        public static let diskCapacityBytes: UInt64 = 80 * ByteSize.gib
        public static let primaryDiskFileName = "disk-0.img"
    }

    /// The default Fedora KDE Plasma (AArch64) machine from the specification:
    /// 4 vCPUs, 6 GiB RAM, 80 GiB sparse VirtIO disk, EFI, VirtIO NAT network,
    /// VirtIO graphics, USB keyboard and pointer.
    public static func fedoraKDE(name: String = Defaults.name,
                                 installMediaPath: String? = nil) -> VMConfiguration {
        VMConfiguration(
            name: name,
            guestOS: .fedora,
            cpuCount: Defaults.cpuCount,
            memoryBytes: Defaults.memoryBytes,
            boot: .efi,
            disks: [DiskConfiguration(fileName: Defaults.primaryDiskFileName,
                                      capacityBytes: Defaults.diskCapacityBytes)],
            installMedia: installMediaPath.map { InstallMediaConfiguration(path: $0) },
            network: NetworkConfiguration(mode: .nat, macAddress: MACAddress.randomLocallyAdministered())
        )
    }

    public var primaryDisk: DiskConfiguration? { disks.first }
}

/// Locally administered unicast MAC address generation and validation.
public enum MACAddress {
    public static func randomLocallyAdministered() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] & 0b1111_1100) | 0b0000_0010 // unicast, locally administered
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    public static func isValid(_ string: String) -> Bool {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return false }
        return parts.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
    }
}
