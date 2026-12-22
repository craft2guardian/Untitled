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

/// The virtio-gpu host-visible shared memory region (ID 1). The framework
/// calls completions on the device queue, where the GPU model runs.
@available(macOS 27, *)
final class VZHostVisibleRegion: HostVisibleRegion {
    let region: VZVirtioSharedMemoryRegion
    let log: CustomVirtioProbeLog

    init(_ region: VZVirtioSharedMemoryRegion, log: CustomVirtioProbeLog) {
        self.region = region
        self.log = log
    }

    var size: UInt64 { region.size }

    func map(_ memory: HostMemory, offset: UInt64, completion: @escaping (Bool) -> Void) {
        let start = DispatchTime.now().uptimeNanoseconds
        let size = memory.size
        region.mapMemory(memory.base, atOffset: offset, size: UInt64(size)) { [log] error in
            // `memory` stays alive in the model until the matching unmap is done.
            if let error { log.note("mapMemory at \(offset) (\(size) bytes) failed: \(error.localizedDescription)") }
            log.add("region maps")
            log.add("region map µs", Int((DispatchTime.now().uptimeNanoseconds - start) / 1000))
            completion(error == nil)
        }
    }

    func unmap(offset: UInt64, size: UInt64, completion: @escaping (Bool) -> Void) {
        region.unmapMemory(atOffset: offset, size: size) { [log] error in
            if let error { log.note("unmapMemory at \(offset) failed: \(error.localizedDescription)") }
            log.add("region unmaps")
            completion(error == nil)
        }
    }
}

/// Our own virtio-gpu (Documentation/GPU.md, stages 2 to 4). The device
/// behaviour lives in `VirtioGPU2D`, VirtioGPUBlob.swift and
/// VirtioGPURenderer.swift (portable, unit-tested); this class connects it to
/// the framework's queues, guest memory and shared memory region, and for
/// `gpu-venus` to virglrenderer.
///
/// Queue 0 is the control queue, queue 1 the cursor queue. `gpu` and
/// `gpu-display` offer no optional features (2D commands only); `gpu-blob`
/// offers blob resources and bare 3D contexts; `gpu-venus` adds the Venus
/// capset and CONTEXT_INIT.
@available(macOS 27, *)
final class VirtioGPUProbe: CustomVirtioProbe {
    static let hostVisibleRegionID: UInt8 = 1
    /// Guest-visible window for mapped blobs. Venus maps every host-visible
    /// Vulkan allocation the guest makes into it.
    static func hostVisibleSize(_ kind: ExperimentalVirtioDevice) -> UInt64 {
        kind == .gpuVenus ? 4 << 30 : 256 << 20
    }

    private let memory = VZGuestMemory()
    private let gpu: VirtioGPU2D
    private var loggedErrors = 0
    /// Bumped on device reset: replies for elements taken before it are dropped.
    private var generation = 0
    /// Set once the machine is gone (`retire`); the device then does nothing.
    private var retired = false
    private let renderer: VirglRenderer?
    /// Called on the device queue when the scanout or cursor changes.
    private var changeHandler: (() -> Void)?

    init(_ kind: ExperimentalVirtioDevice, display: DisplayConfiguration) throws {
        precondition(kind.isGPU)
        let pageSize = UInt32(getpagesize())
        var blob: VirtioGPU2D.BlobOptions?
        var renderer: VirglRenderer?
        switch kind {
        case .gpuBlob:
            blob = .init(alignment: pageSize, contexts: true, stamp: true)
        case .gpuVenus:
            blob = .init(alignment: pageSize, contexts: true)
            renderer = try VirglRenderer.acquire()
        default:
            break
        }
        gpu = VirtioGPU2D(memory: memory,
                          displayWidth: UInt32(clamping: display.widthPixels),
                          displayHeight: UInt32(clamping: display.heightPixels),
                          scanoutCount: kind == .gpuDisplay ? 1 : 0,
                          blob: blob, renderer: renderer)
        self.renderer = renderer
        super.init(kind)
        if let renderer {
            renderer.queue = deviceQueue
            renderer.log = log
            let capsets = renderer.capsets.map { "id \($0.id) v\($0.maxVersion) \($0.maxSize) bytes" }
            log.note("virglrenderer loaded from \(VirglRenderer.loadedPath); capsets: \(capsets.joined(separator: ", "))")
        }
        gpu.onFlush = { [unowned self] _ in
            log.add("scanout flushes")
            changeHandler?()
        }
        gpu.onCursorChange = { [unowned self] in changeHandler?() }
        gpu.onBlobEvent = { [unowned self] in log.note($0) }
    }

    override func describe(_ c: VZCustomVirtioDeviceConfiguration) {
        c.pciClassID = 0x03     // display controller
        c.pciSubclassID = 0x80  // other
        c.virtioQueueCount = 2
        c.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: Data(gpu.configurationSpace))
        let features = gpu.offeredFeatures
        if features != 0 {
            c.optionalFeatures.subset0 |= UInt32(truncatingIfNeeded: features)
            c.optionalFeatures.subset1 |= UInt32(truncatingIfNeeded: features >> 32)
        }
        if gpu.blobOptions != nil {
            let size = Self.hostVisibleSize(log.device)
            c.sharedMemoryRegions = [VZVirtioSharedMemoryRegionConfiguration(regionID: Self.hostVisibleRegionID,
                                                                             size: size)]
            log.note("offering features 0x\(String(features, radix: 16)), host-visible region \(size >> 20) MiB, "
                     + "blob alignment \(getpagesize()); framework allows \(VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount) regions")
        }
    }

    override func customVirtioConfiguration(_ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
                                            didCreateDevice device: VZCustomVirtioDevice) {
        super.customVirtioConfiguration(deviceConfiguration, didCreateDevice: device)
        memory.device = device
        if let region = device.sharedMemoryRegions.first(where: { $0.regionID == Self.hostVisibleRegionID }) {
            gpu.hostVisible = VZHostVisibleRegion(region, log: log)
            log.note("host-visible region \(region.regionID): \(region.size) bytes")
        } else if gpu.blobOptions != nil {
            log.note("the framework created no host-visible region; MAP_BLOB will fail")
        }
    }

    override func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        super.customVirtioDeviceWillReset(device)
        guard !retired else { return }
        generation += 1
        // Guest memory spans do not survive a reset; mappings are taken down.
        gpu.reset()
    }

    /// Frees the renderer for the next VM, with everything the guest left in
    /// it, and drops the memory of its blobs.
    override func retire() {
        deviceQueue.sync {
            guard !retired else { return }
            retired = true
            generation += 1
            changeHandler = nil
            renderer?.release()
            gpu.discard()
        }
    }

    override func handle(_ element: VZVirtioQueueElement, queue index: UInt16) -> Bool {
        guard !retired else { return true }
        let length = element.readBuffersAvailableByteCount
        let request: [UInt8]
        do {
            // Read once: the guest can change its buffers while we look.
            request = [UInt8](try element.readBytes(withExactLength: length))
        } catch {
            log.add("read errors")
            return true
        }
        if index != 0 {
            let response = gpu.handleCursor(request)
            count(request: request, response: response, queue: index)
            write(response, to: element)
            return true
        }
        // MAP_BLOB and UNMAP_BLOB answer once the region is done, later on
        // this queue; everything else answers before handleControl returns.
        // Both flags are only touched on the device queue.
        var answered = false
        var handleReturned = false
        let taken = generation
        gpu.handleControl(request) { [weak self] response in
            answered = true
            guard let self else { return }
            self.count(request: request, response: response, queue: index)
            guard self.generation == taken else {
                // The device was reset; the element belongs to the old queue.
                self.log.add("replies dropped after reset")
                return
            }
            self.write(response, to: element)
            // A late reply returns its element itself.
            if handleReturned { element.returnToQueue() }
        }
        handleReturned = true
        if !answered { log.add("deferred replies") }
        return answered
    }

    private func write(_ response: [UInt8], to element: VZVirtioQueueElement) {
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
