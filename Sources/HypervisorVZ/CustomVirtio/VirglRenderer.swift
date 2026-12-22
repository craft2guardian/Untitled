import Foundation
import HypervisorCore
import CVirglShim

/// virglrenderer with Venus as the renderer behind our virtio-gpu (stages 4
/// and 5 of Documentation/GPU.md). The library is opened at run time, from
/// where `GPUHostFiles` finds it.
///
/// virglrenderer keeps process-wide state and is initialised once. An
/// instance of this class is one device's turn with it: there is at most one
/// at a time, and the next begins after `release`. All calls except the fence
/// callback come from that device's queue.
final class VirglRenderer: Renderer3D {
    struct LoadError: Error, LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    private static let lock = NSLock()
    /// The instance in use. Fence callbacks go to it.
    nonisolated(unsafe) private static weak var current: VirglRenderer?
    /// Set once virglrenderer runs in this process.
    nonisolated(unsafe) private static var loaded: (path: String, capsets: [VirtioGPU2D.Capset])?

    /// The library in use, or an empty string before the first `acquire`.
    static var loadedPath: String { lock.withLock { loaded?.path ?? "" } }

    /// Takes the renderer, starting it on first use.
    static func acquire() throws -> VirglRenderer {
        try lock.withLock {
            guard current == nil else {
                throw LoadError(description: "Another running virtual machine is using the experimental 3D GPU, and only one can. Stop it, or turn the GPU off for this one.")
            }
            if loaded == nil { loaded = try start() }
            let renderer = VirglRenderer(capsets: loaded!.capsets)
            current = renderer
            return renderer
        }
    }

    private static func start() throws -> (String, [VirtioGPU2D.Capset]) {
        let files = try GPUHostFiles.locate().get()
        files.setEnvironment()
        let path = files.library.path
        var message = [CChar](repeating: 0, count: 1024)
        guard hv_virgl_open(path, &message, message.count) == 0 else {
            throw LoadError(description: "Cannot load the 3D GPU library: \(String(cString: message))")
        }
        // virglrenderer wants a cookie; the callback finds its target in `current`.
        let result = hv_virgl_init(UnsafeMutableRawPointer(bitPattern: 1)) { _, context, ring, fenceID in
            VirglRenderer.lock.withLock { VirglRenderer.current }?
                .fenceSignaled(context: context, ring: ring, fenceID: fenceID)
        }
        guard result == 0 else { throw LoadError(description: "The 3D GPU library did not start (virgl_renderer_init: \(result)).") }
        var maxVersion: UInt32 = 0, maxSize: UInt32 = 0
        hv_virgl_get_cap_set(VirtioGPU2D.Capset.venusID, &maxVersion, &maxSize)
        guard maxSize > 0 else { throw LoadError(description: "The 3D GPU library offers no Venus capset.") }
        return (path, [VirtioGPU2D.Capset(id: VirtioGPU2D.Capset.venusID, maxVersion: maxVersion, maxSize: maxSize)])
    }

    let capsets: [VirtioGPU2D.Capset]
    var onContextFence: ((UInt32, UInt32, UInt64) -> Void)?
    /// The device queue; fence callbacks are moved there.
    var queue: DispatchQueue?
    var log: CustomVirtioProbeLog?

    /// What the guest has in virglrenderer now, for `release`.
    private var liveContexts: Set<UInt32> = []
    private var liveResources: Set<UInt32> = []
    private var released = false

    /// Guest blobs: the iovec arrays virglrenderer keeps pointers into, and
    /// the guest memory they describe, until the resource is released.
    private var guestBacking: [UInt32: (iovecs: UnsafeMutablePointer<iovec>, spans: [GuestMemorySpan])] = [:]

    private init(capsets: [VirtioGPU2D.Capset]) { self.capsets = capsets }

    deinit { release() }

    /// Takes everything the guest left out of virglrenderer, and lets another
    /// device acquire it. Call on the device queue once the machine is gone;
    /// every call after it does nothing.
    func release() {
        guard !released else { return }
        // Not under the lock: destroying a context waits for its threads, and
        // those may be in the fence callback, which takes it.
        log?.note("releasing the renderer: \(liveContexts.count) contexts and \(liveResources.count) blobs left by the guest")
        for id in liveResources.sorted() { unref(resource: id) }
        for id in liveContexts.sorted() { destroyContext(id: id) }
        released = true
        onContextFence = nil
        Self.lock.withLock { if Self.current === self { Self.current = nil } }
    }

    private func fenceSignaled(context: UInt32, ring: UInt32, fenceID: UInt64) {
        // Called on virglrenderer's threads (and, for ring 0, from inside
        // createFence); the model runs on the device queue.
        queue?.async { [weak self] in
            guard let self, !self.released else { return }
            self.log?.add("fences signaled")
            self.onContextFence?(context, ring, fenceID)
        }
    }

    func capsetData(id: UInt32, version: UInt32) -> [UInt8]? {
        guard let capset = capsets.first(where: { $0.id == id }), version <= capset.maxVersion else { return nil }
        var data = [UInt8](repeating: 0, count: Int(capset.maxSize))
        data.withUnsafeMutableBytes { hv_virgl_fill_caps(id, version, $0.baseAddress) }
        return data
    }

    func createContext(id: UInt32, capsetID: UInt32, name: [UInt8]) -> Bool {
        guard !released else { return false }
        let result = name.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) {
                hv_virgl_context_create(id, capsetID, UInt32(name.count), $0.baseAddress)
            }
        }
        if result != 0 { log?.note("virgl context \(id) (capset \(capsetID)) failed: \(result)") }
        else {
            liveContexts.insert(id)
            log?.add("renderer contexts created")
        }
        return result == 0
    }

    func destroyContext(id: UInt32) {
        guard !released, liveContexts.remove(id) != nil else { return }
        hv_virgl_context_destroy(id)
        log?.add("renderer contexts destroyed")
    }

    func attach(resource: UInt32, toContext context: UInt32) {
        if !released { hv_virgl_attach(context, resource) }
    }
    func detach(resource: UInt32, fromContext context: UInt32) {
        if !released { hv_virgl_detach(context, resource) }
    }

    func submit(context: UInt32, commands: [UInt8]) -> Bool {
        guard !released else { return false }
        var copy = commands
        let result = copy.withUnsafeMutableBytes { hv_virgl_submit($0.baseAddress, context, Int32(commands.count / 4)) }
        log?.add("submitted bytes", commands.count)
        if result != 0 { log?.add("submit errors") }
        return result == 0
    }

    func createFence(context: UInt32, ring: UInt32, fenceID: UInt64) -> Bool {
        // VIRGL_RENDERER_FENCE_FLAG_MERGEABLE: Venus merges fences anyway.
        !released && hv_virgl_context_fence(context, 1, ring, fenceID) == 0
    }

    func createBlob(resource: UInt32, context: UInt32, memoryType: UInt32, flags: UInt32,
                    blobID: UInt64, size: UInt64, backing: [GuestMemorySpan]) -> Bool {
        guard !released else { return false }
        var iovecs: UnsafeMutablePointer<iovec>?
        if !backing.isEmpty {
            let array = UnsafeMutablePointer<iovec>.allocate(capacity: backing.count)
            for (index, span) in backing.enumerated() {
                array[index] = iovec(iov_base: span.base, iov_len: span.length)
            }
            iovecs = array
        }
        let result = hv_virgl_create_blob(resource, context, memoryType, flags, blobID, size,
                                          iovecs, UInt32(backing.count))
        guard result == 0 else {
            iovecs?.deallocate()
            log?.note("virgl blob \(resource) (mem \(memoryType), blob_id \(blobID), \(size) bytes) failed: \(result)")
            return false
        }
        if let iovecs { guestBacking[resource] = (iovecs, backing) }
        liveResources.insert(resource)
        log?.add("renderer blobs created")
        log?.add("renderer blob bytes", Int(clamping: size))
        return true
    }

    func mapping(of resource: UInt32, size: UInt64) -> (memory: HostMemory, cache: UInt32)? {
        guard !released else { return nil }
        var pointer: UInt64 = 0
        let result = hv_virgl_map_pointer(resource, &pointer)
        guard result == 0, let base = UnsafeMutableRawPointer(bitPattern: UInt(pointer)), size <= UInt64(Int.max) else {
            log?.note("no host pointer for blob \(resource): \(result)")
            return nil
        }
        var info: UInt32 = 0
        // VIRGL_RENDERER_MAP_CACHE_CACHED when the renderer does not say.
        let cache = hv_virgl_map_info(resource, &info) == 0 ? info & 0x0f : 1
        // The guest may use the mapping after virglrenderer has freed the
        // memory behind `base` (its context was destroyed), so map an alias.
        guard let alias = AliasedMemory(of: base, size: Int(size)) else {
            log?.note("cannot alias \(size) bytes of blob \(resource)")
            return nil
        }
        return (alias, cache)
    }

    func unref(resource: UInt32) {
        guard !released, liveResources.remove(resource) != nil else { return }
        hv_virgl_unref(resource)
        if let backing = guestBacking.removeValue(forKey: resource) { backing.iovecs.deallocate() }
    }
}

/// A second mapping of the same pages (`mach_vm_remap`, shared, not copied).
/// It keeps them alive when the original mapping is unmapped, and is removed
/// with this object.
final class AliasedMemory: HostMemory {
    let base: UnsafeMutableRawPointer
    let size: Int

    /// `source` must be page aligned.
    init?(of source: UnsafeMutableRawPointer, size: Int) {
        guard size > 0, UInt(bitPattern: source) % UInt(getpagesize()) == 0 else { return nil }
        var address: mach_vm_address_t = 0
        var current: vm_prot_t = 0, maximum: vm_prot_t = 0
        let result = mach_vm_remap(mach_task_self_, &address, mach_vm_size_t(size), 0, VM_FLAGS_ANYWHERE,
                                   mach_task_self_, mach_vm_address_t(UInt(bitPattern: source)), 0,
                                   &current, &maximum, VM_INHERIT_NONE)
        guard result == KERN_SUCCESS, let base = UnsafeMutableRawPointer(bitPattern: UInt(address)) else { return nil }
        self.base = base
        self.size = size
    }

    deinit { mach_vm_deallocate(mach_task_self_, mach_vm_address_t(UInt(bitPattern: base)), mach_vm_size_t(size)) }
}
