import Foundation
import HypervisorCore
import CVirglShim

/// virglrenderer with Venus (Vulkan on MoltenVK) as the renderer behind our
/// virtio-gpu (stage 4 of Documentation/GPU.md). The library is built by
/// scripts/build-venus-deps.sh and opened at run time.
///
/// virglrenderer keeps process-wide state and can be initialised once, so
/// there is at most one instance, for one device. All calls except the fence
/// callback come from that device's queue.
final class VirglRenderer: Renderer3D {
    struct LoadError: Error, CustomStringConvertible {
        let description: String
    }

    /// `HYPERVISOR_VIRGL_LIBRARY`, or the build script's output under the
    /// current directory.
    static var libraryPath: String {
        if let path = ProcessInfo.processInfo.environment["HYPERVISOR_VIRGL_LIBRARY"], !path.isEmpty { return path }
        return FileManager.default.currentDirectoryPath + "/build/third_party/prefix/lib/libvirglrenderer.dylib"
    }

    private static let lock = NSLock()
    private static var instance: VirglRenderer?

    /// Loads and initialises virglrenderer, once per process.
    static func load() throws -> VirglRenderer {
        try lock.withLock {
            if instance != nil { throw LoadError(description: "virglrenderer is already in use by another device") }
            let path = libraryPath
            var message = [CChar](repeating: 0, count: 512)
            guard hv_virgl_open(path, &message, message.count) == 0 else {
                throw LoadError(description: "cannot load \(path): \(String(cString: message))")
            }
            let renderer = VirglRenderer()
            // The renderer lives as long as the process: virglrenderer keeps the cookie.
            let cookie = Unmanaged.passRetained(renderer).toOpaque()
            let result = hv_virgl_init(cookie) { cookie, context, ring, fenceID in
                guard let cookie else { return }
                Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue()
                    .fenceSignaled(context: context, ring: ring, fenceID: fenceID)
            }
            guard result == 0 else {
                Unmanaged<VirglRenderer>.fromOpaque(cookie).release()
                throw LoadError(description: "virgl_renderer_init failed: \(result)")
            }
            var maxVersion: UInt32 = 0, maxSize: UInt32 = 0
            hv_virgl_get_cap_set(VirtioGPU2D.Capset.venusID, &maxVersion, &maxSize)
            guard maxSize > 0 else { throw LoadError(description: "virglrenderer offers no Venus capset") }
            renderer.capsets = [VirtioGPU2D.Capset(id: VirtioGPU2D.Capset.venusID, maxVersion: maxVersion, maxSize: maxSize)]
            instance = renderer
            return renderer
        }
    }

    private(set) var capsets: [VirtioGPU2D.Capset] = []
    var onContextFence: ((UInt32, UInt32, UInt64) -> Void)?
    /// The device queue; fence callbacks are moved there.
    var queue: DispatchQueue?
    var log: CustomVirtioProbeLog?

    /// Guest blobs: the iovec arrays virglrenderer keeps pointers into, and
    /// the guest memory they describe, until the resource is released.
    private var guestBacking: [UInt32: (iovecs: UnsafeMutablePointer<iovec>, spans: [GuestMemorySpan])] = [:]

    private init() {}

    private func fenceSignaled(context: UInt32, ring: UInt32, fenceID: UInt64) {
        // Called on virglrenderer's threads (and, for ring 0, from inside
        // createFence); the model runs on the device queue.
        queue?.async { [self] in
            log?.add("fences signaled")
            onContextFence?(context, ring, fenceID)
        }
    }

    func capsetData(id: UInt32, version: UInt32) -> [UInt8]? {
        guard let capset = capsets.first(where: { $0.id == id }), version <= capset.maxVersion else { return nil }
        var data = [UInt8](repeating: 0, count: Int(capset.maxSize))
        data.withUnsafeMutableBytes { hv_virgl_fill_caps(id, version, $0.baseAddress) }
        return data
    }

    func createContext(id: UInt32, capsetID: UInt32, name: [UInt8]) -> Bool {
        let result = name.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) {
                hv_virgl_context_create(id, capsetID, UInt32(name.count), $0.baseAddress)
            }
        }
        if result != 0 { log?.note("virgl context \(id) (capset \(capsetID)) failed: \(result)") }
        else { log?.add("renderer contexts created") }
        return result == 0
    }

    func destroyContext(id: UInt32) {
        hv_virgl_context_destroy(id)
        log?.add("renderer contexts destroyed")
    }

    func attach(resource: UInt32, toContext context: UInt32) { hv_virgl_attach(context, resource) }
    func detach(resource: UInt32, fromContext context: UInt32) { hv_virgl_detach(context, resource) }

    func submit(context: UInt32, commands: [UInt8]) -> Bool {
        var copy = commands
        let result = copy.withUnsafeMutableBytes { hv_virgl_submit($0.baseAddress, context, Int32(commands.count / 4)) }
        log?.add("submitted bytes", commands.count)
        if result != 0 { log?.add("submit errors") }
        return result == 0
    }

    func createFence(context: UInt32, ring: UInt32, fenceID: UInt64) -> Bool {
        // VIRGL_RENDERER_FENCE_FLAG_MERGEABLE: Venus merges fences anyway.
        hv_virgl_context_fence(context, 1, ring, fenceID) == 0
    }

    func createBlob(resource: UInt32, context: UInt32, memoryType: UInt32, flags: UInt32,
                    blobID: UInt64, size: UInt64, backing: [GuestMemorySpan]) -> Bool {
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
        log?.add("renderer blobs created")
        log?.add("renderer blob bytes", Int(clamping: size))
        return true
    }

    func mapping(of resource: UInt32, size: UInt64) -> (memory: HostMemory, cache: UInt32)? {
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
