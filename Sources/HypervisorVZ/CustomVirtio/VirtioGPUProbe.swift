#if canImport(Virtualization) && compiler(>=6.4)
import Foundation
@preconcurrency import Virtualization
import HypervisorCore

/// Guest RAM through `VZCustomVirtioDevice.guestMemoryMapping`. Used only on
/// the device queue.
@available(macOS 27, *)
final class VZGuestMemory: GuestMemory {
    weak var device: VZCustomVirtioDevice?

    func span(at address: UInt64, length: Int) -> GuestMemorySpan? {
        guard let device, length > 0,
              let mapping = device.guestMemoryMapping(atPhysicalAddress: address, length: length) else { return nil }
        // Do not assume the mapping starts exactly at `address`.
        guard address >= mapping.physicalAddress else { return nil }
        let offset = address - mapping.physicalAddress
        guard offset <= UInt64(mapping.length), UInt64(length) <= UInt64(mapping.length) - offset else { return nil }
        return GuestMemorySpan(base: mapping.mutableBytes + Int(offset), length: length, owner: mapping)
    }
}

/// Stage 2 (Documentation/GPU.md): our own virtio-gpu, 2D only. The device
/// behaviour lives in `VirtioGPU2D` (portable, unit-tested); this class
/// connects it to the framework's queues and guest memory.
///
/// Queue 0 is the control queue, queue 1 the cursor queue. No optional
/// features are offered, so the guest driver uses 2D commands only.
@available(macOS 27, *)
final class VirtioGPUProbe: CustomVirtioProbe {
    private let memory = VZGuestMemory()
    private let gpu: VirtioGPU2D
    private var loggedErrors = 0
    /// Called on the device queue when the scanout or cursor changes.
    private var changeHandler: (() -> Void)?

    init(display: DisplayConfiguration, renderOnly: Bool) {
        gpu = VirtioGPU2D(memory: memory,
                          displayWidth: UInt32(clamping: display.widthPixels),
                          displayHeight: UInt32(clamping: display.heightPixels),
                          scanoutCount: renderOnly ? 0 : 1)
        super.init(renderOnly ? .gpu : .gpuDisplay)
        gpu.onFlush = { [unowned self] _ in
            log.add("scanout flushes")
            changeHandler?()
        }
        gpu.onCursorChange = { [unowned self] in changeHandler?() }
    }

    override func describe(_ c: VZCustomVirtioDeviceConfiguration) {
        c.pciClassID = 0x03     // display controller
        c.pciSubclassID = 0x80  // other
        c.virtioQueueCount = 2
        c.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: Data(gpu.configurationSpace))
    }

    override func customVirtioConfiguration(_ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
                                            didCreateDevice device: VZCustomVirtioDevice) {
        super.customVirtioConfiguration(deviceConfiguration, didCreateDevice: device)
        memory.device = device
    }

    override func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        super.customVirtioDeviceWillReset(device)
        // Guest memory spans do not survive a reset.
        gpu.reset()
    }

    override func handle(_ element: VZVirtioQueueElement, queue index: UInt16) {
        let length = element.readBuffersAvailableByteCount
        let request: [UInt8]
        do {
            // Read once: the guest can change its buffers while we look.
            request = [UInt8](try element.readBytes(withExactLength: length))
        } catch {
            log.add("read errors")
            return
        }
        let response = index == 0 ? gpu.handleControl(request) : gpu.handleCursor(request)
        count(request: request, response: response, queue: index)

        let room = min(element.writeBuffersAvailableByteCount, response.count)
        guard room > 0 else { return }
        do {
            try response.withUnsafeBytes { bytes in
                try element.writeBuffer(UnsafeMutableRawPointer(mutating: bytes.baseAddress!), exactLength: room)
            }
        } catch {
            log.add("write errors")
        }
    }

    private func count(request: [UInt8], response: [UInt8], queue: UInt16) {
        let type = Self.u32(request)
        let name = VirtioGPU2D.Command(rawValue: type).map { "\($0)" } ?? String(format: "0x%04x", type)
        log.add("q\(queue) \(name)")
        let result = Self.u32(response)
        if result >= VirtioGPU2D.Response.errUnspecified.rawValue {
            log.add("error responses")
            if loggedErrors < 10 {
                loggedErrors += 1
                let reason = VirtioGPU2D.Response(rawValue: result).map { "\($0)" } ?? String(format: "0x%04x", result)
                log.note("\(name) -> \(reason)")
            }
        }
    }

    private static func u32(_ bytes: [UInt8]) -> UInt32 {
        guard bytes.count >= 4 else { return 0 }
        return UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    }

    /// A copy of the scanout, taken on the device queue.
    func snapshot() -> VirtioGPU2D.Frame? {
        deviceQueue.sync { gpu.snapshot() }
    }

    /// Scanout, cursor image and cursor state, copied together.
    func snapshotWithCursor() -> (frame: VirtioGPU2D.Frame?, cursor: VirtioGPU2D.Frame?, state: VirtioGPU2D.CursorState) {
        deviceQueue.sync { (gpu.snapshot(), gpu.cursorImage(), gpu.cursor) }
    }

    /// Sets the handler called (on the device queue) after each scanout
    /// flush or cursor change. The display coalesces these.
    func setChangeHandler(_ handler: (() -> Void)?) {
        deviceQueue.async { self.changeHandler = handler }
    }

    /// Adds a host-measured display statistic to the report.
    func record(_ key: String, _ amount: Int = 1) {
        log.add(key, amount)
    }
}
#endif
