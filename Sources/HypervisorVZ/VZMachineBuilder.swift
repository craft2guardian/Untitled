#if canImport(Virtualization)
import Foundation
@preconcurrency import Virtualization
import HypervisorCore

/// Translates a framework-free `VMConfiguration` into a
/// `VZVirtualMachineConfiguration`. This is the only place that knows how
/// HYPERVISOR devices map onto Virtualization.framework devices.
enum VZMachineBuilder {
    struct Output {
        let configuration: VZVirtualMachineConfiguration
        /// Host → guest serial input (we write to `fileHandleForWriting`).
        let serialInput: Pipe?
        /// Guest → host serial output (we read `fileHandleForReading`).
        let serialOutput: Pipe?
        /// Experimental custom devices. The framework holds their delegates
        /// weakly, so the backend keeps these alive with the machine.
        var probes: [AnyObject] = []
        var probeLogs: [CustomVirtioProbeLog] = []
    }

    static func build(_ c: VMConfiguration, bundle: VMBundleContext,
                      experimental: Set<ExperimentalVirtioDevice> = []) throws -> Output {
        let vz = VZVirtualMachineConfiguration()
        vz.cpuCount = c.cpuCount
        vz.memorySize = c.memoryBytes
        vz.platform = try makePlatform(bundle: bundle)
        vz.bootLoader = try makeBootLoader(c.boot, bundle: bundle)
        vz.storageDevices = try makeStorage(c, bundle: bundle)
        vz.networkDevices = makeNetwork(c.network)
        // A display GPU of ours replaces the framework's: two display GPUs
        // would leave the guest's console on whichever probes first. A
        // render-only one (.gpu) sits next to it.
        vz.graphicsDevices = experimental.contains(.gpuDisplay) ? [] : [makeGraphics(c.display)]
        vz.keyboards = [VZUSBKeyboardConfiguration()]
        vz.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]

        // A custom virtio-rng probe replaces the framework's entropy device,
        // so the guest's hwrng core is sure to read from ours.
        if c.devices.entropy && !experimental.contains(.rng) {
            vz.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        }
        if c.devices.memoryBalloon {
            vz.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        }
        if c.devices.audioOutput {
            let output = VZVirtioSoundDeviceOutputStreamConfiguration()
            output.sink = VZHostAudioOutputStreamSink()
            let sound = VZVirtioSoundDeviceConfiguration()
            sound.streams = [output]
            vz.audioDevices = [sound]
        }
        if c.devices.clipboardSharing {
            // SPICE agent channel; the guest's spice-vdagent provides clipboard sync.
            let spice = VZSpiceAgentPortAttachment()
            spice.sharesClipboard = true
            let port = VZVirtioConsolePortConfiguration()
            port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
            port.attachment = spice
            let console = VZVirtioConsoleDeviceConfiguration()
            console.ports[0] = port
            vz.consoleDevices = [console]
        }

        var serialInput: Pipe?
        var serialOutput: Pipe?
        if c.devices.serialConsole {
            // Appears in the guest as /dev/hvc0 (use console=hvc0 on the kernel command line).
            let input = Pipe(), output = Pipe()
            let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
            serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: input.fileHandleForReading,
                                                                 fileHandleForWriting: output.fileHandleForWriting)
            vz.serialPorts = [serial]
            serialInput = input
            serialOutput = output
        }

        var output = Output(configuration: vz, serialInput: serialInput, serialOutput: serialOutput)
        if !experimental.isEmpty {
            try addExperimentalDevices(experimental, display: c.display, to: &output)
        }

        do {
            try vz.validate()
        } catch {
            throw VMError.backend("Virtualization.framework rejected the configuration: \(error.localizedDescription)")
        }
        return output
    }

    // MARK: Experimental custom VirtIO devices

    static func addExperimentalDevices(_ devices: Set<ExperimentalVirtioDevice>, display: DisplayConfiguration,
                                      to output: inout Output) throws {
        #if compiler(>=6.4)
        guard #available(macOS 27, *) else {
            throw VMError.capabilityUnavailable("custom VirtIO devices (they need macOS 27 or later)")
        }
        // Stable order so PCI slot assignment is the same on every boot.
        let probes = try ExperimentalVirtioDevice.allCases.filter(devices.contains).map {
            try CustomVirtioProbe.make($0, display: display)
        }
        if devices.contains(.gpuVenus), let tools = GPUHostFiles.guestTools() {
            output.configuration.directorySharingDevices = [makeGuestToolsShare(tools)]
        }
        output.configuration.customVirtioDevices = probes.map { $0.makeConfiguration() }
        output.probes = probes
        output.probeLogs = probes.map(\.log)
        #else
        throw VMError.capabilityUnavailable("custom VirtIO devices (this build used an SDK older than macOS 27; rebuild with Xcode 27)")
        #endif
    }

    /// The GPU's guest setup script, shared read-only. In the guest:
    /// `mount -t virtiofs hypervisor-gpu /mnt`.
    static func makeGuestToolsShare(_ folder: URL) -> VZDirectorySharingDeviceConfiguration {
        let device = VZVirtioFileSystemDeviceConfiguration(tag: GPUHostFiles.guestToolsTag)
        device.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: folder, readOnly: true))
        return device
    }

    // MARK: Platform

    /// A stable machine identifier is required for save/restore and keeps the
    /// guest's view of the hardware consistent across boots.
    static func makePlatform(bundle: VMBundleContext) throws -> VZGenericPlatformConfiguration {
        let url = bundle.url(for: .machineIdentifier)
        let platform = VZGenericPlatformConfiguration()
        if let data = try? Data(contentsOf: url) {
            guard let identifier = VZGenericMachineIdentifier(dataRepresentation: data) else {
                throw VMError.backend("\(url.lastPathComponent) is corrupt. Refusing to replace it automatically.")
            }
            platform.machineIdentifier = identifier
        } else {
            let identifier = VZGenericMachineIdentifier()
            do {
                try identifier.dataRepresentation.write(to: url, options: .withoutOverwriting)
            } catch {
                throw VMError.persistence("Could not save machine identifier: \(error.localizedDescription)")
            }
            platform.machineIdentifier = identifier
        }
        return platform
    }

    // MARK: Boot

    static func makeBootLoader(_ boot: BootConfiguration, bundle: VMBundleContext) throws -> VZBootLoader {
        switch boot {
        case .efi:
            let url = bundle.url(for: .efiVariableStore)
            let store: VZEFIVariableStore
            if FileManager.default.fileExists(atPath: url.path) {
                store = VZEFIVariableStore(url: url)
            } else {
                do {
                    store = try VZEFIVariableStore(creatingVariableStoreAt: url)
                } catch {
                    throw VMError.backend("Could not create the EFI variable store: \(error.localizedDescription)")
                }
            }
            let loader = VZEFIBootLoader()
            loader.variableStore = store
            return loader

        case let .linuxKernel(kernelPath, initrdPath, commandLine):
            let kernelURL = URL(fileURLWithPath: kernelPath)
            // VZLinuxBootLoader needs an uncompressed ARM64 Image; catch the
            // common mistakes before the framework fails with a vague error.
            switch try BootImageInspector.inspect(url: kernelURL) {
            case .arm64KernelImage: break
            case .gzip:
                throw VMError.backend("The kernel is gzip-compressed. Decompress it (gunzip) to get an ARM64 Image.")
            case let .efiZBootKernel(compression):
                throw VMError.backend("The kernel is an EFI zboot image (\(compression)). Boot it through EFI instead of direct kernel boot.")
            default:
                throw VMError.backend("\(kernelURL.lastPathComponent) is not an ARM64 Linux kernel Image.")
            }
            let loader = VZLinuxBootLoader(kernelURL: kernelURL)
            loader.initialRamdiskURL = initrdPath.map { URL(fileURLWithPath: $0) }
            loader.commandLine = commandLine
            return loader
        }
    }

    // MARK: Storage

    static func makeStorage(_ c: VMConfiguration, bundle: VMBundleContext) throws -> [VZStorageDeviceConfiguration] {
        var devices: [VZStorageDeviceConfiguration] = []
        for disk in c.disks {
            let attachment: VZDiskImageStorageDeviceAttachment
            do {
                attachment = try VZDiskImageStorageDeviceAttachment(
                    url: bundle.diskURL(disk),
                    readOnly: disk.readOnly,
                    cachingMode: cachingMode(disk.cachingMode),
                    synchronizationMode: synchronizationMode(disk.synchronizationMode))
            } catch {
                throw VMError.backend("Could not attach \(disk.fileName): \(error.localizedDescription)")
            }
            devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
        }
        if let media = c.installMedia, media.attached {
            do {
                let attachment = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: media.path), readOnly: true)
                // USB mass storage gives the guest removable-media semantics,
                // which installers expect for their boot medium.
                devices.append(VZUSBMassStorageDeviceConfiguration(attachment: attachment))
            } catch {
                throw VMError.backend("Could not attach installation media: \(error.localizedDescription)")
            }
        }
        return devices
    }

    static func cachingMode(_ m: DiskCachingMode) -> VZDiskImageCachingMode {
        switch m {
        case .automatic: .automatic
        case .cached: .cached
        case .uncached: .uncached
        }
    }

    static func synchronizationMode(_ m: DiskSynchronizationMode) -> VZDiskImageSynchronizationMode {
        switch m {
        case .full: .full
        case .fsync: .fsync
        case .none: .none
        }
    }

    // MARK: Network, display

    static func makeNetwork(_ n: NetworkConfiguration) -> [VZNetworkDeviceConfiguration] {
        guard n.mode == .nat else { return [] }
        let device = VZVirtioNetworkDeviceConfiguration()
        device.attachment = VZNATNetworkDeviceAttachment()
        if let string = n.macAddress, let mac = VZMACAddress(string: string) {
            device.macAddress = mac
        }
        return [device]
    }

    static func makeGraphics(_ d: DisplayConfiguration) -> VZGraphicsDeviceConfiguration {
        let gpu = VZVirtioGraphicsDeviceConfiguration()
        gpu.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: d.widthPixels, heightInPixels: d.heightPixels)]
        return gpu
    }
}
#endif
