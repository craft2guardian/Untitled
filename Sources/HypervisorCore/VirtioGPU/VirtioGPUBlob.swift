import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Host memory for one blob: whole pages from `mmap`, zero-filled, returned
/// to the system when the last owner lets go. A blob mapped into the guest
/// is owned by its pending unmap too, so its pages are never freed (or
/// reused by this process) while the guest can still reach them.
public final class HostPages {
    public let base: UnsafeMutableRawPointer
    public let size: Int

    /// Nil when `size` is not a positive multiple of the host page size, or
    /// the system has no memory for it.
    public init?(size: Int) {
        let page = Int(getpagesize())
        guard size > 0, size % page == 0 else { return nil }
        #if canImport(Darwin)
        let flags = MAP_PRIVATE | MAP_ANON
        #else
        let flags = MAP_PRIVATE | MAP_ANONYMOUS
        #endif
        guard let pointer = mmap(nil, size, PROT_READ | PROT_WRITE, flags, -1, 0),
              pointer != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        base = pointer
        self.size = size
    }

    deinit { munmap(base, size) }
}

/// A VirtIO shared memory region the device maps host memory into; for
/// virtio-gpu, region ID 1 (host visible). Completions must arrive on the
/// queue the device model runs on.
public protocol HostVisibleRegion: AnyObject {
    var size: UInt64 { get }
    func map(_ memory: HostMemory, offset: UInt64, completion: @escaping (Bool) -> Void)
    func unmap(offset: UInt64, size: UInt64, completion: @escaping (Bool) -> Void)
}

extension VirtioGPU2D {
    /// Blob resources (VIRTIO_GPU_F_RESOURCE_BLOB). Stage 3 of
    /// Documentation/GPU.md: host memory shared with the guest. Without a
    /// renderer, host blobs are anonymous pages and 3D contexts only keep
    /// track of which resources are attached to them; with one (stage 4),
    /// blobs and contexts live in the renderer.
    public struct BlobOptions: Sendable {
        /// Size and offset alignment for blobs (the host page size), reported
        /// in `blob_alignment`.
        public var alignment: UInt32
        /// Offer bare 3D contexts (VIRTIO_GPU_F_VIRGL, no capsets). Needed
        /// for host blobs, which belong to a context.
        public var contexts: Bool
        /// Most contexts at once.
        public var maxContexts: Int = 64
        /// Write a marker at the start of each new host blob, and log the
        /// first bytes and a checksum when one is unmapped or released. For
        /// tests only: a real device hands out zeroed memory.
        public var stamp: Bool

        public init(alignment: UInt32, contexts: Bool, stamp: Bool = false) {
            self.alignment = alignment
            self.contexts = contexts
            self.stamp = stamp
        }
    }

    /// Blob memory types (`VIRTIO_GPU_BLOB_MEM_*`) and flags.
    enum BlobMemory {
        static let guest: UInt32 = 1
        static let host3D: UInt32 = 2
        static let host3DGuest: UInt32 = 3
        static let flagMappable: UInt32 = 1
        static let flagShareable: UInt32 = 2
        static let flagCrossDevice: UInt32 = 4
    }

    /// `VIRTIO_GPU_MAP_CACHE_CACHED`: host pages are ordinary cached memory.
    static let mapCacheCached: UInt32 = 1

    final class BlobResource {
        let id: UInt32
        let memoryType: UInt32
        let flags: UInt32
        let size: UInt64
        /// Host blobs without a renderer.
        let pages: HostPages?
        /// Guest blobs.
        let backing: [GuestMemorySpan]
        /// The blob is a renderer resource.
        let inRenderer: Bool
        /// The guest context that created it (0 for none).
        let context: UInt32
        /// Where the blob is (or is being) mapped in the host-visible region,
        /// and the memory mapped there.
        var mappedOffset: UInt64?
        var mappedMemory: HostMemory?
        var mapToken: UInt64 = 0

        init(id: UInt32, memoryType: UInt32, flags: UInt32, size: UInt64,
             pages: HostPages?, backing: [GuestMemorySpan], inRenderer: Bool = false, context: UInt32 = 0) {
            self.id = id
            self.memoryType = memoryType
            self.flags = flags
            self.size = size
            self.pages = pages
            self.backing = backing
            self.inRenderer = inRenderer
            self.context = context
        }

        /// Host blobs can be mapped into the host-visible region.
        var isHostBlob: Bool { pages != nil || (inRenderer && memoryType != BlobMemory.guest) }
    }

    /// Map and unmap run one at a time, in the order the guest asked for
    /// them, so an unmap always reaches the region before a later map of
    /// the same range. `call` runs once everything before it has finished:
    /// renderer memory is released only after its unmap.
    enum RegionOp {
        case map(resourceID: UInt32, token: UInt64, memory: HostMemory, offset: UInt64, done: (Bool) -> Void)
        case unmap(offset: UInt64, size: UInt64, memory: HostMemory, done: (Bool) -> Void)
        case call(() -> Void)
    }

    // MARK: Commands

    func createBlob(_ r: inout GPUReader, header: GPUHeader) throws -> Response {
        let id = try r.u32(), memoryType = try r.u32(), flags = try r.u32(), entryCount = try r.u32()
        let blobID = try r.u64(), size = try r.u64()
        guard let options = blobOptions else { return .errUnspecified }
        guard id != 0, resources[id] == nil, blobs[id] == nil, !releasingResources.contains(id) else {
            return .errInvalidResourceID
        }
        let knownFlags = BlobMemory.flagMappable | BlobMemory.flagShareable | BlobMemory.flagCrossDevice
        guard flags & ~knownFlags == 0, size > 0, size % UInt64(options.alignment) == 0 else {
            return .errInvalidParameter
        }

        switch memoryType {
        case BlobMemory.guest:
            guard blobID == 0, entryCount > 0, entryCount <= limits.maxBackingEntries else { return .errInvalidParameter }
            var spans: [GuestMemorySpan] = []
            var total: UInt64 = 0
            for _ in 0..<entryCount {
                let address = try r.u64(), length = try r.u32()
                _ = try r.u32() // padding
                guard length > 0, let span = memory.span(at: address, length: Int(length)), span.length == Int(length) else {
                    return .errInvalidParameter
                }
                spans.append(span)
                total += UInt64(length)
            }
            // Guest blobs are never mapped through the region, so they cost
            // no host memory; the backing must cover the size.
            guard total >= size else { return .errInvalidParameter }
            if let renderer {
                guard renderer.createBlob(resource: id, context: rendererContexts[header.contextID] ?? 0,
                                          memoryType: memoryType, flags: flags, blobID: blobID, size: size,
                                          backing: spans) else { return .errUnspecified }
            }
            blobs[id] = BlobResource(id: id, memoryType: memoryType, flags: flags, size: size, pages: nil,
                                     backing: spans, inRenderer: renderer != nil, context: header.contextID)
            if renderer != nil, contexts[header.contextID] != nil { contexts[header.contextID]?.insert(id) }
            return .okNoData

        case BlobMemory.host3D:
            guard options.contexts, contexts[header.contextID] != nil else { return .errInvalidContextID }
            guard entryCount == 0 else { return .errInvalidParameter }
            if let renderer {
                // The renderer owns the memory (a Vulkan allocation the guest
                // named by blob_id), so the device's own limit does not apply.
                guard let context = rendererContexts[header.contextID] else { return .errInvalidContextID }
                guard renderer.createBlob(resource: id, context: context, memoryType: memoryType, flags: flags,
                                          blobID: blobID, size: size, backing: []) else { return .errInvalidParameter }
                blobs[id] = BlobResource(id: id, memoryType: memoryType, flags: flags, size: size, pages: nil,
                                         backing: [], inRenderer: true, context: header.contextID)
                contexts[header.contextID]?.insert(id)
                return .okNoData
            }
            guard size <= UInt64(limits.maxResourceBytes - resourceBytes) else { return .errOutOfMemory }
            guard let pages = HostPages(size: Int(size)) else { return .errOutOfMemory }
            if options.stamp { stamp(pages, id: id) }
            blobs[id] = BlobResource(id: id, memoryType: memoryType, flags: flags, size: size, pages: pages, backing: [])
            contexts[header.contextID]?.insert(id)
            resourceBytes += Int(size)
            onBlobEvent?("created host blob \(id): \(size) bytes, flags \(flags), ctx \(header.contextID), blob_id \(blobID)")
            return .okNoData

        default:
            // HOST3D_GUEST (host memory kept in sync with guest memory) is
            // not offered.
            return .errInvalidParameter
        }
    }

    /// A renderer blob that is still mapped is answered only once its unmap
    /// has finished and the renderer has let it go, so the guest cannot reuse
    /// its ID too early. Pages of a mapped blob without a renderer stay alive
    /// until the unmap is done, so that blob is answered at once.
    func unrefBlob(_ id: UInt32, header: GPUHeader, reply: @escaping ([UInt8]) -> Void) {
        guard let blob = blobs.removeValue(forKey: id) else { return reply(response(.errInvalidResourceID, to: header)) }
        detachFromContexts(id)
        if let pages = blob.pages {
            resourceBytes -= pages.size
            if blob.mappedOffset != nil { enqueueUnmap(blob, reason: "released") }
            else if blobOptions?.stamp == true { onBlobEvent?("released host blob \(id): \(describe(pages))") }
        } else if blob.inRenderer {
            guard blob.mappedOffset != nil else {
                renderer?.unref(resource: id)
                return reply(response(.okNoData, to: header))
            }
            return releaseMappedRendererBlob(blob, reason: "released") { [weak self] in
                guard let self else { return }
                reply(self.response(.okNoData, to: header))
            }
        }
        reply(response(.okNoData, to: header))
    }

    /// Unmaps a renderer blob, then releases it in the renderer. If the unmap
    /// fails the guest may still reach the memory, so it is never released.
    private func releaseMappedRendererBlob(_ blob: BlobResource, reason: String, done: (() -> Void)? = nil) {
        let id = blob.id
        releasingResources.insert(id)
        enqueueUnmap(blob, reason: reason) { [weak self] ok in
            guard let self else { return }
            self.releasingResources.remove(id)
            if ok { self.renderer?.unref(resource: id) }
            else { self.onBlobEvent?("renderer blob \(id) kept: its unmap failed") }
            done?()
        }
    }

    func mapBlob(_ r: inout GPUReader, header: GPUHeader, reply: @escaping ([UInt8]) -> Void) throws {
        let id = try r.u32()
        _ = try r.u32() // padding
        let offset = try r.u64()
        guard let blob = blobs[id], blob.isHostBlob else {
            return reply(response(.errInvalidResourceID, to: header))
        }
        guard let region = hostVisible, blob.flags & BlobMemory.flagMappable != 0, blob.mappedOffset == nil,
              let alignment = blobOptions?.alignment, offset % UInt64(alignment) == 0,
              offset <= region.size, blob.size <= region.size - offset,
              !overlapsMapping(offset: offset, size: blob.size) else {
            return reply(response(.errInvalidParameter, to: header))
        }
        let memory: HostMemory, cache: UInt32
        if let pages = blob.pages {
            memory = pages
            cache = Self.mapCacheCached
        } else {
            // The memory of a destroyed context may be gone.
            guard rendererContexts[blob.context] != nil,
                  let mapping = renderer?.mapping(of: id, size: blob.size),
                  mapping.memory.size == Int(blob.size),
                  UInt(bitPattern: mapping.memory.base) % UInt(alignment) == 0 else {
                onBlobEvent?("renderer blob \(id) has no page-aligned memory to map")
                return reply(response(.errUnspecified, to: header))
            }
            memory = mapping.memory
            cache = mapping.cache
        }
        nextMapToken += 1
        let token = nextMapToken
        blob.mappedOffset = offset
        blob.mappedMemory = memory
        blob.mapToken = token
        regionOps.append(.map(resourceID: id, token: token, memory: memory, offset: offset) { [weak self] ok in
            guard let self else { return }
            if ok {
                var w = GPUWriter()
                header.writeResponse(.okMapInfo, into: &w)
                w.u32(cache)
                w.u32(0)
                reply(w.bytes)
            } else {
                // Give the range back, unless the blob has moved on.
                if let current = self.blobs[id], current.mapToken == token {
                    current.mappedOffset = nil
                    current.mappedMemory = nil
                }
                self.onBlobEvent?("map of blob \(id) at \(offset) failed")
                reply(self.response(.errUnspecified, to: header))
            }
        })
        runRegionOps()
    }

    func unmapBlob(_ r: inout GPUReader, header: GPUHeader, reply: @escaping ([UInt8]) -> Void) throws {
        let id = try r.u32()
        guard let blob = blobs[id], blob.isHostBlob else {
            return reply(response(.errInvalidResourceID, to: header))
        }
        guard blob.mappedOffset != nil else {
            // The guest destroys a context before it unmaps the context's
            // blobs; destroyContext has already taken them out of the region.
            let contextGone = blob.inRenderer && rendererContexts[blob.context] == nil
            return reply(response(contextGone ? .okNoData : .errInvalidParameter, to: header))
        }
        enqueueUnmap(blob, reason: "unmapped") { [weak self] ok in
            guard let self else { return }
            reply(self.response(ok ? .okNoData : .errUnspecified, to: header))
        }
    }

    func createContext(_ r: inout GPUReader, header: GPUHeader) throws -> Response {
        let nameLength = try r.u32(), contextInit = try r.u32()
        guard let options = blobOptions, options.contexts else { return .errUnspecified }
        guard nameLength <= 64 else { return .errInvalidParameter }
        let id = header.contextID
        guard id != 0, contexts[id] == nil else { return .errInvalidContextID }
        guard contexts.count < options.maxContexts else { return .errOutOfMemory }
        if let renderer {
            let result = try createRendererContext(renderer, id: id, contextInit: contextInit,
                                                   nameLength: nameLength, &r)
            guard result == .okNoData else { return result }
        } else {
            // No capsets are offered, so a context cannot ask for one.
            guard contextInit == 0 else { return .errInvalidParameter }
        }
        contexts[id] = []
        return .okNoData
    }

    /// A renderer context is destroyed once the blobs it made are out of the
    /// region: destroying it frees their memory.
    func destroyContext(_ header: GPUHeader) -> Response {
        let id = header.contextID
        guard contexts.removeValue(forKey: id) != nil else { return .errInvalidContextID }
        completeFences(context: id)
        if let rendererID = rendererContexts.removeValue(forKey: id) {
            rendererContextOwners[rendererID] = nil
            for blob in blobs.values.sorted(by: { $0.id < $1.id })
            where blob.inRenderer && blob.context == id && blob.mappedOffset != nil {
                enqueueUnmap(blob, reason: "context destroyed")
            }
            regionOps.append(.call { [weak self] in self?.renderer?.destroyContext(id: rendererID) })
            runRegionOps()
        }
        return .okNoData
    }

    func attachToContext(_ r: inout GPUReader, header: GPUHeader, attach: Bool) throws -> Response {
        let id = try r.u32()
        guard contexts[header.contextID] != nil else { return .errInvalidContextID }
        guard resources[id] != nil || blobs[id] != nil else { return .errInvalidResourceID }
        if attach { contexts[header.contextID]?.insert(id) } else { contexts[header.contextID]?.remove(id) }
        if let renderer, blobs[id]?.inRenderer == true, let context = rendererContexts[header.contextID] {
            if attach { renderer.attach(resource: id, toContext: context) }
            else { renderer.detach(resource: id, fromContext: context) }
        }
        return .okNoData
    }

    func detachFromContexts(_ id: UInt32) {
        for key in contexts.keys { contexts[key]?.remove(id) }
    }

    /// On device reset: forget every blob and context, and take every
    /// mapping out of the region. Pages stay alive until their unmap is done;
    /// renderer blobs and contexts are released after it. Held fence replies
    /// are dropped: the driver no longer waits for them.
    func resetBlobs() {
        for blob in blobs.values.sorted(by: { $0.id < $1.id }) {
            if blob.inRenderer {
                if blob.mappedOffset != nil { releaseMappedRendererBlob(blob, reason: "reset") }
                else { renderer?.unref(resource: blob.id) }
            } else if blob.mappedOffset != nil {
                enqueueUnmap(blob, reason: "reset")
            }
        }
        for rendererID in rendererContexts.values.sorted() {
            regionOps.append(.call { [weak self] in self?.renderer?.destroyContext(id: rendererID) })
        }
        runRegionOps()
        blobs.removeAll()
        contexts.removeAll()
        rendererContexts.removeAll()
        rendererContextOwners.removeAll()
        pendingFences.removeAll()
    }

    // MARK: Region operations

    private func overlapsMapping(offset: UInt64, size: UInt64) -> Bool {
        blobs.values.contains { blob in
            guard let start = blob.mappedOffset else { return false }
            return offset < start + blob.size && start < offset + size
        }
    }

    private func enqueueUnmap(_ blob: BlobResource, reason: String, done: ((Bool) -> Void)? = nil) {
        guard let offset = blob.mappedOffset, let memory = blob.mappedMemory else { return }
        blob.mappedOffset = nil
        blob.mappedMemory = nil
        let id = blob.id, size = blob.size, pages = blob.pages
        regionOps.append(.unmap(offset: offset, size: size, memory: memory) { [weak self] ok in
            guard let self else { return }
            if let pages, self.blobOptions?.stamp == true {
                self.onBlobEvent?("\(reason) host blob \(id)\(ok ? "" : " (unmap failed)"): \(self.describe(pages))")
            } else if !ok {
                self.onBlobEvent?("unmap of blob \(id) at \(offset) failed")
            }
            done?(ok)
        })
        runRegionOps()
    }

    func runRegionOps() {
        while !regionBusy, !regionOps.isEmpty {
            let op = regionOps.removeFirst()
            if case let .call(body) = op {
                body()
                continue
            }
            guard let region = hostVisible else {
                finish(op, ok: false)
                continue
            }
            regionBusy = true
            switch op {
            case let .map(_, _, memory, offset, _):
                region.map(memory, offset: offset) { [weak self] ok in self?.completed(op, ok: ok) }
            case let .unmap(offset, size, _, _):
                region.unmap(offset: offset, size: size) { [weak self] ok in self?.completed(op, ok: ok) }
            case .call:
                break
            }
        }
    }

    private func completed(_ op: RegionOp, ok: Bool) {
        regionBusy = false
        finish(op, ok: ok)
        runRegionOps()
    }

    private func finish(_ op: RegionOp, ok: Bool) {
        switch op {
        case let .map(_, _, _, _, done): done(ok)
        case let .unmap(_, _, _, done): done(ok)
        case let .call(body): body()
        }
    }

    /// Ranges in the host-visible region that are mapped or about to be.
    public var mappedBlobCount: Int { blobs.values.filter { $0.mappedOffset != nil }.count }
    public var pendingRegionOperations: Int { regionOps.count + (regionBusy ? 1 : 0) }

    // MARK: Test marker

    /// "HVHOST" + 0, 0 + resource ID (little endian) + 4 × 0xA5.
    static func stampBytes(id: UInt32) -> [UInt8] {
        Array("HVHOST".utf8) + [0, 0]
            + [UInt8(truncatingIfNeeded: id), UInt8(truncatingIfNeeded: id >> 8),
               UInt8(truncatingIfNeeded: id >> 16), UInt8(truncatingIfNeeded: id >> 24)]
            + [0xA5, 0xA5, 0xA5, 0xA5]
    }

    private func stamp(_ pages: HostPages, id: UInt32) {
        let bytes = Self.stampBytes(id: id)
        pages.base.copyMemory(from: bytes, byteCount: min(bytes.count, pages.size))
    }

    /// First 16 bytes in hex and an FNV-1a 64 checksum of the whole blob.
    func describe(_ pages: HostPages) -> String {
        let head = UnsafeRawBufferPointer(start: pages.base, count: min(16, pages.size))
        let hex = head.map { String(format: "%02x", $0) }.joined()
        return "head \(hex) fnv1a64 \(String(format: "%016llx", Self.fnv1a64(UnsafeRawBufferPointer(start: pages.base, count: pages.size))))"
    }

    static func fnv1a64(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// The host pages of blob `id`, for tests and tools.
    func hostPages(of id: UInt32) -> HostPages? { blobs[id]?.pages }
}
