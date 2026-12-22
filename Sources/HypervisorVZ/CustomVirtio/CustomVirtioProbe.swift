import Foundation
import HypervisorCore

// Stage 1 of the GPU work (Documentation/GPU.md): prove that devices we
// implement ourselves with macOS 27's VZCustomVirtioDevice API are found by
// a stock Linux guest, and that data moves both ways through their queues.
// These probes use device types the Fedora kernel already has drivers for,
// so no guest-side changes are needed to test them.

/// Experimental VirtIO devices implemented in this process.
public enum ExperimentalVirtioDevice: String, CaseIterable, Sendable {
    /// virtio-rng (VirtIO device ID 4). The host fills buffers the guest
    /// posts: tests the host → guest data path.
    case rng
    /// virtio-console (VirtIO device ID 3), one port, no multiport. Records
    /// what the guest writes to it: tests the guest → host data path. Put
    /// `console=hvcN` for it on the kernel command line to send kernel
    /// messages through it.
    case console
    /// virtio-gpu (VirtIO device ID 16), 2D only, render-only: no outputs.
    /// The framework's GPU stays and shows the desktop (with working input);
    /// ours is the device that 3D rendering will run on.
    case gpu
    /// virtio-gpu with one output, replacing the framework's GPU. Shows the
    /// guest headless (snapshots) and in the app, but keyboard and pointer
    /// do not work: the framework's view forwards no input to a VM without
    /// its own graphics device (verified 2026-12-21).
    case gpuDisplay = "gpu-display"
    /// Render-only virtio-gpu that also offers blob resources, a 256 MiB
    /// host-visible memory region and bare 3D contexts (stage 3). A test
    /// device: new host blobs start with a marker, and the report logs what
    /// the guest left in each blob. The guest's Mesa may try virgl on it and
    /// fall back to software, as there are no capsets.
    case gpuBlob = "gpu-blob"
    /// Render-only virtio-gpu backed by virglrenderer with Venus: the
    /// guest's Vulkan runs on the host GPU (stages 4 and 5). Needs the
    /// libraries `GPUHostFiles` looks for; a VM with it does not start
    /// without them. This is the device behind the per-VM GPU setting.
    case gpuVenus = "gpu-venus"

    /// The virtio-gpu variants; a VM has at most one.
    public var isGPU: Bool { virtioDeviceID == 16 }

    /// The modern VirtIO PCI device ID the guest sees (0x1040 + device ID),
    /// as printed by the kernel's PCI scan, e.g. `[1af4:1044]`.
    public var pciDeviceID: UInt16 { 0x1040 + virtioDeviceID }

    public var virtioDeviceID: UInt16 {
        switch self {
        case .rng: 4
        case .console: 3
        case .gpu, .gpuDisplay, .gpuBlob, .gpuVenus: 16
        }
    }

    /// Whether this framework build has the custom device API (macOS 27 SDK).
    public static var isCompiledIn: Bool {
        #if canImport(Virtualization) && compiler(>=6.4)
        return true
        #else
        return false
        #endif
    }

    /// The devices for one VM: those asked for at launch, plus gpu-venus when
    /// its configuration turns the GPU on. A VM has one GPU of ours, so one
    /// chosen at launch wins.
    public static func devices(atLaunch: Set<ExperimentalVirtioDevice>,
                               for configuration: VMConfiguration) -> Set<ExperimentalVirtioDevice> {
        guard configuration.devices.gpuAcceleration, !atLaunch.contains(where: \.isGPU) else { return atLaunch }
        return atLaunch.union([.gpuVenus])
    }

    /// Parses a comma-separated list such as "rng,console".
    public static func parseList(_ string: String) throws -> Set<ExperimentalVirtioDevice> {
        var result: Set<ExperimentalVirtioDevice> = []
        for part in string.split(separator: ",") {
            let name = part.trimmingCharacters(in: .whitespaces)
            guard let device = ExperimentalVirtioDevice(rawValue: name) else {
                let known = allCases.map(\.rawValue).joined(separator: ", ")
                throw ParseError(description: "Unknown experimental device '\(name)'. Known: \(known)")
            }
            result.insert(device)
        }
        if result.filter(\.isGPU).count > 1 {
            throw ParseError(description: "Choose one of gpu (render-only), gpu-blob, gpu-venus and gpu-display.")
        }
        return result
    }

    public struct ParseError: Error, CustomStringConvertible {
        public let description: String
    }
}

/// What one probe device saw. Written from the device's dispatch queue and
/// read from anywhere, so every access takes the lock. Nothing here is
/// estimated: each count is incremented where the event happens.
public final class CustomVirtioProbeLog: @unchecked Sendable {
    public let device: ExperimentalVirtioDevice
    private let lock = NSLock()
    private let start = Date()
    private var events: [String] = []
    private var counters: [String: Int] = [:]
    private var captured = Data()
    private static let captureLimit = 1 << 20

    init(device: ExperimentalVirtioDevice) {
        self.device = device
    }

    func note(_ message: String) {
        let elapsed = String(format: "%8.3f s", Date().timeIntervalSince(start))
        lock.withLock { events.append("\(elapsed)  \(message)") }
    }

    func add(_ key: String, _ amount: Int = 1) {
        lock.withLock { counters[key, default: 0] += amount }
    }

    func capture(_ data: Data) {
        lock.withLock {
            let room = Self.captureLimit - captured.count
            if room > 0 { captured.append(data.prefix(room)) }
        }
    }

    public func count(_ key: String) -> Int {
        lock.withLock { counters[key] ?? 0 }
    }

    /// Bytes the guest wrote to the device (console probe only; capped at 1 MiB).
    public var capturedData: Data {
        lock.withLock { captured }
    }

    public func report() -> String {
        lock.withLock {
            var out = "[probe \(device.rawValue)] VirtIO device ID \(device.virtioDeviceID), PCI 1af4:\(String(device.pciDeviceID, radix: 16))\n"
            out += events.map { "  \($0)\n" }.joined()
            if events.isEmpty { out += "  (no device events: the framework never created the device)\n" }
            for key in counters.keys.sorted() {
                out += "  \(key): \(counters[key]!)\n"
            }
            return out
        }
    }
}

#if canImport(Virtualization) && compiler(>=6.4)
@preconcurrency import Virtualization

/// Base class: owns the device's dispatch queue and the bookkeeping common to
/// all probes. Subclasses describe the device and handle queue elements.
/// All delegate methods run on `deviceQueue`.
@available(macOS 27, *)
class CustomVirtioProbe: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate {
    let log: CustomVirtioProbeLog
    let deviceQueue: DispatchQueue
    /// Set on `deviceQueue` when the framework creates the device.
    private(set) var device: VZCustomVirtioDevice?

    init(_ kind: ExperimentalVirtioDevice) {
        log = CustomVirtioProbeLog(device: kind)
        deviceQueue = DispatchQueue(label: "hypervisor.probe.\(kind.rawValue)")
        super.init()
    }

    static func make(_ kind: ExperimentalVirtioDevice, display: DisplayConfiguration) throws -> CustomVirtioProbe {
        switch kind {
        case .rng: VirtioRNGProbe(kind)
        case .console: VirtioConsoleProbe(kind)
        case .gpu, .gpuDisplay, .gpuBlob, .gpuVenus: try VirtioGPUProbe(kind, display: display)
        }
    }

    /// The configuration to put in `VZVirtualMachineConfiguration.customVirtioDevices`.
    /// The provider holds its delegate weakly: keep this probe alive for the
    /// lifetime of the virtual machine.
    func makeConfiguration() -> VZCustomVirtioDeviceConfiguration {
        let c = VZCustomVirtioDeviceConfiguration()
        c.deviceID = log.device.virtioDeviceID
        describe(c)
        c.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: deviceQueue, delegate: self)
        return c
    }

    /// The virtual machine has stopped, or never started: give up everything
    /// the device holds outside itself. Called on the main thread.
    func retire() {}

    /// Subclasses set PCI class, queue count, features and device config.
    func describe(_ c: VZCustomVirtioDeviceConfiguration) {}

    /// Subclasses return false for queues whose elements they must not consume.
    func drains(queue index: UInt16) -> Bool { true }

    /// Handle one element. Return true to have the caller return it to the
    /// queue now, false to return it yourself later (on `deviceQueue`).
    func handle(_ element: VZVirtioQueueElement, queue index: UInt16) -> Bool { true }

    // MARK: VZCustomVirtioDeviceConfigurationDelegate

    func customVirtioConfiguration(_ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
                                   didCreateDevice device: VZCustomVirtioDevice) {
        self.device = device
        device.delegate = self
        log.note("device created")
    }

    // MARK: VZCustomVirtioDeviceDelegate

    func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        let f = device.negotiatedFeatures
        let features = f.map { String(format: "0x%08x%08x", $0.subset1, $0.subset0) } ?? "unknown"
        var queues: [String] = []
        var index: UInt16 = 0
        while let q = device.queue(at: index) {
            queues.append("q\(q.queueIndex) size \(q.queueSize)")
            index += 1
        }
        log.note("guest driver set DRIVER_OK; negotiated features \(features); \(queues.joined(separator: ", "))")
    }

    func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        log.note("device reset")
    }

    func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) {
        log.note("device stopping")
    }

    func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        let index = queue.queueIndex
        log.add("q\(index) notifications")
        guard drains(queue: index) else { return }
        while let element = queue.nextElement() {
            log.add("q\(index) elements")
            if handle(element, queue: index) {
                element.returnToQueue()
            }
        }
    }
}

/// virtio-rng: one request queue; the guest posts write-only buffers and the
/// device fills them with random bytes.
@available(macOS 27, *)
final class VirtioRNGProbe: CustomVirtioProbe {
    override func describe(_ c: VZCustomVirtioDeviceConfiguration) {
        c.pciClassID = 0xFF // unclassified device, as other VMMs use for virtio-rng
        c.pciSubclassID = 0x00
        c.virtioQueueCount = 1
    }

    override func handle(_ element: VZVirtioQueueElement, queue index: UInt16) -> Bool {
        let length = element.writeBuffersAvailableByteCount
        guard length > 0 else { return true }
        var bytes = [UInt8](repeating: 0, count: length)
        arc4random_buf(&bytes, length)
        do {
            try bytes.withUnsafeMutableBytes { buffer in
                try element.writeBuffer(buffer.baseAddress!, exactLength: length)
            }
            log.add("bytes supplied to guest", length)
        } catch {
            log.add("write errors")
            log.note("write of \(length) bytes failed: \(error.localizedDescription)")
        }
        return true
    }
}

/// virtio-console without VIRTIO_CONSOLE_F_MULTIPORT: queue 0 is port 0's
/// receive queue (host → guest), queue 1 its transmit queue (guest → host).
@available(macOS 27, *)
final class VirtioConsoleProbe: CustomVirtioProbe {
    override func describe(_ c: VZCustomVirtioDeviceConfiguration) {
        c.pciClassID = 0x07     // simple communication controller
        c.pciSubclassID = 0x80  // other
        c.virtioQueueCount = 2
        // struct virtio_console_config { le16 cols, rows; le32 max_nr_ports, emerg_wr; }
        // No optional features are offered, so the driver need not read it.
        c.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: Data(count: 12))
    }

    /// Receive buffers stay posted until there is input for the guest. This
    /// probe sends none: returning an empty buffer would make the driver
    /// re-post it and notify again, forever.
    override func drains(queue index: UInt16) -> Bool { index == 1 }

    override func handle(_ element: VZVirtioQueueElement, queue index: UInt16) -> Bool {
        // Read the guest's buffers once (the guest can change them while we look).
        let length = element.readBuffersAvailableByteCount
        guard length > 0 else { return true }
        do {
            let data = try element.readBytes(withExactLength: length)
            log.capture(data)
            log.add("bytes received from guest", data.count)
        } catch {
            log.add("read errors")
            log.note("read of \(length) bytes failed: \(error.localizedDescription)")
        }
        return true
    }
}
#endif
