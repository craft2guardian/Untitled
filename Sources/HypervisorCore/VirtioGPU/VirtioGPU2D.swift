import Foundation

/// A VirtIO GPU device model (VirtIO 1.3 §5.7): the 2D commands, and
/// optionally blob resources, host-visible memory and bare 3D contexts
/// (`BlobOptions`, in VirtioGPUBlob.swift). This is the device behaviour
/// only: a backend feeds it request bytes from the control and cursor queues
/// and writes back the response bytes it returns.
///
/// Everything the guest sends is untrusted. Every size, offset and ID is
/// checked before use, all arithmetic is overflow-checked, and host memory
/// for resources is capped by `Limits`.
///
/// Not thread-safe: call it from one serial queue (the device queue).
public final class VirtioGPU2D {
    // MARK: Protocol constants

    public enum Command: UInt32 {
        case getDisplayInfo = 0x0100
        case resourceCreate2D = 0x0101
        case resourceUnref = 0x0102
        case setScanout = 0x0103
        case resourceFlush = 0x0104
        case transferToHost2D = 0x0105
        case resourceAttachBacking = 0x0106
        case resourceDetachBacking = 0x0107
        case getCapsetInfo = 0x0108
        case getCapset = 0x0109
        case getEDID = 0x010A
        case resourceAssignUUID = 0x010B
        case resourceCreateBlob = 0x010C
        case setScanoutBlob = 0x010D
        case ctxCreate = 0x0200
        case ctxDestroy = 0x0201
        case ctxAttachResource = 0x0202
        case ctxDetachResource = 0x0203
        case resourceCreate3D = 0x0204
        case transferToHost3D = 0x0205
        case transferFromHost3D = 0x0206
        case submit3D = 0x0207
        case resourceMapBlob = 0x0208
        case resourceUnmapBlob = 0x0209
        case updateCursor = 0x0300
        case moveCursor = 0x0301
    }

    public enum Response: UInt32 {
        case okNoData = 0x1100
        case okDisplayInfo = 0x1101
        case okCapsetInfo = 0x1102
        case okCapset = 0x1103
        case okMapInfo = 0x1106
        case errUnspecified = 0x1200
        case errOutOfMemory = 0x1201
        case errInvalidScanoutID = 0x1202
        case errInvalidResourceID = 0x1203
        case errInvalidContextID = 0x1204
        case errInvalidParameter = 0x1205
    }

    /// Pixel formats (`enum virtio_gpu_formats`). All are 4 bytes per pixel;
    /// names give the byte order in memory.
    public enum Format: UInt32, Sendable {
        case b8g8r8a8 = 1
        case b8g8r8x8 = 2
        case a8r8g8b8 = 3
        case x8r8g8b8 = 4
        case r8g8b8a8 = 67
        case x8b8g8r8 = 68
        case a8b8g8r8 = 121
        case r8g8b8x8 = 134

        public static let bytesPerPixel = 4
    }

    public struct Rect: Equatable, Sendable {
        public var x, y, width, height: UInt32
        public init(x: UInt32, y: UInt32, width: UInt32, height: UInt32) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }

        /// True when the rectangle lies inside a `width` × `height` surface.
        func fits(width w: UInt32, height h: UInt32) -> Bool {
            UInt64(x) + UInt64(width) <= UInt64(w) && UInt64(y) + UInt64(height) <= UInt64(h)
        }
    }

    public struct Limits: Sendable {
        /// Total host memory for all resources together.
        public var maxResourceBytes: Int = 256 << 20
        public var maxDimension: UInt32 = 16384
        /// Most scatter-gather entries in one ATTACH_BACKING.
        public var maxBackingEntries: UInt32 = 16384
        public init() {}
    }

    /// A copy of what the scanout shows, for display or snapshots.
    public struct Frame: Sendable {
        public let width: Int
        public let height: Int
        public let bytesPerRow: Int
        public let format: Format
        public let bytes: [UInt8]
    }

    public struct CursorState: Equatable, Sendable {
        public var resourceID: UInt32 = 0
        public var x: UInt32 = 0
        public var y: UInt32 = 0
        public var hotX: UInt32 = 0
        public var hotY: UInt32 = 0
    }

    final class Resource {
        let id: UInt32
        let format: Format
        let width: UInt32
        let height: UInt32
        let stride: Int
        var pixels: [UInt8]
        var backing: [GuestMemorySpan] = []
        /// Start offset of each backing entry in the concatenated backing.
        var backingOffsets: [Int] = []
        var backingLength = 0

        init(id: UInt32, format: Format, width: UInt32, height: UInt32, stride: Int, byteCount: Int) {
            self.id = id
            self.format = format
            self.width = width
            self.height = height
            self.stride = stride
            pixels = [UInt8](repeating: 0, count: byteCount)
        }
    }

    // MARK: State

    public let limits: Limits
    public private(set) var displayWidth: UInt32
    public private(set) var displayHeight: UInt32
    /// 1 for a display GPU, 0 for a render-only GPU (no outputs; the guest
    /// shows its desktop on another GPU).
    public let scanoutCount: UInt32
    public private(set) var cursor = CursorState()
    let memory: GuestMemory
    var resources: [UInt32: Resource] = [:]
    var resourceBytes = 0
    private var scanout: (resourceID: UInt32, rect: Rect)?

    // Blob state (VirtioGPUBlob.swift).
    /// Nil when blob resources are not offered.
    public let blobOptions: BlobOptions?
    /// The shared memory region with ID 1. The backend sets it once the
    /// device exists; MAP_BLOB fails until then.
    public var hostVisible: HostVisibleRegion?
    /// Called with a line of text for blob events worth logging.
    public var onBlobEvent: ((String) -> Void)?
    var blobs: [UInt32: BlobResource] = [:]
    var contexts: [UInt32: Set<UInt32>] = [:]
    var regionOps: [RegionOp] = []
    var regionBusy = false
    var nextMapToken: UInt64 = 0
    /// Guest blob IDs whose renderer resource is released once an unmap
    /// finishes; they cannot be created again until then.
    var releasingResources: Set<UInt32> = []

    // Renderer state (VirtioGPURenderer.swift).
    /// Nil when no 3D renderer is attached.
    public let renderer: Renderer3D?
    /// Guest context ID to renderer context ID, and back.
    var rendererContexts: [UInt32: UInt32] = [:]
    var rendererContextOwners: [UInt32: UInt32] = [:]
    var nextRendererContext: UInt32 = 0
    var pendingFences: [FenceWait] = []

    /// Called after RESOURCE_FLUSH on the resource shown on the scanout,
    /// with the flushed rectangle in scanout coordinates.
    public var onFlush: ((Rect) -> Void)?
    /// Called after UPDATE_CURSOR or MOVE_CURSOR.
    public var onCursorChange: (() -> Void)?

    public init(memory: GuestMemory, displayWidth: UInt32, displayHeight: UInt32,
                scanoutCount: UInt32 = 1, limits: Limits = Limits(), blob: BlobOptions? = nil,
                renderer: Renderer3D? = nil) {
        precondition(scanoutCount <= 1, "only zero or one scanout is implemented")
        precondition(renderer == nil || blob?.contexts == true, "a renderer needs blobs with contexts")
        self.scanoutCount = scanoutCount
        blobOptions = blob
        self.renderer = renderer
        self.memory = memory
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.limits = limits
        // The renderer calls this on the device queue.
        renderer?.onContextFence = { [weak self] context, ring, fenceID in
            self?.contextFenceSignaled(rendererContext: context, ring: ring, fenceID: fenceID)
        }
    }

    /// `struct virtio_gpu_config`: events_read, events_clear, num_scanouts,
    /// num_capsets, and blob_alignment when blobs are offered.
    public var configurationSpace: [UInt8] {
        var w = GPUWriter()
        w.u32(0); w.u32(0); w.u32(scanoutCount); w.u32(UInt32(renderer?.capsets.count ?? 0))
        if let blobOptions { w.u32(blobOptions.alignment) }
        return w.bytes
    }

    /// Device feature bits to offer, besides VIRTIO_F_VERSION_1.
    public var offeredFeatures: UInt64 {
        guard let blobOptions else { return 0 }
        var bits = Feature.resourceBlob | Feature.blobAlignment
        if blobOptions.contexts { bits |= Feature.virgl }
        if renderer != nil { bits |= Feature.contextInit }
        return bits
    }

    /// Feature bits (`VIRTIO_GPU_F_*`).
    public enum Feature {
        public static let virgl: UInt64 = 1 << 0
        public static let edid: UInt64 = 1 << 1
        public static let resourceUUID: UInt64 = 1 << 2
        public static let resourceBlob: UInt64 = 1 << 3
        public static let contextInit: UInt64 = 1 << 4
        public static let blobAlignment: UInt64 = 1 << 5
    }

    public var resourceCount: Int { resources.count + blobs.count }
    public var hostBytesInUse: Int { resourceBytes }
    public var scanoutResourceID: UInt32? { scanout?.resourceID }

    /// Device reset: the driver starts again from nothing, and guest memory
    /// spans from before the reset are no longer valid.
    public func reset() {
        resetBlobs()
        resources.removeAll()
        resourceBytes = 0
        scanout = nil
        cursor = CursorState()
    }

    /// The virtual machine is gone: forget everything without calling the
    /// renderer or the host-visible region again. Whoever owns the renderer
    /// releases what it still holds.
    public func discard() {
        hostVisible = nil
        regionOps.removeAll()
        releasingResources.removeAll()
        blobs.removeAll()
        contexts.removeAll()
        rendererContexts.removeAll()
        rendererContextOwners.removeAll()
        pendingFences.removeAll()
        resources.removeAll()
        resourceBytes = 0
        scanout = nil
        cursor = CursorState()
    }

    // MARK: Requests

    /// Handles one control-queue request that is answered at once, and
    /// returns the response. Use `handleControl(_:reply:)` when a host-visible
    /// region is set: MAP_BLOB and UNMAP_BLOB answer later.
    public func handleControl(_ request: [UInt8]) -> [UInt8] {
        var result: [UInt8]?
        handleControl(request) { result = $0 }
        guard let result else {
            preconditionFailure("request answered later; use handleControl(_:reply:)")
        }
        return result
    }

    /// Handles one control-queue request. `reply` is called exactly once with
    /// the response: before this returns, or later on the same queue once
    /// the host-visible region has finished a map or unmap.
    public func handleControl(_ request: [UInt8], reply: @escaping ([UInt8]) -> Void) {
        var r = GPUReader(request)
        guard let header = try? GPUHeader(&r) else { return reply(response(.errUnspecified, to: nil)) }
        guard let command = Command(rawValue: header.type) else {
            return reply(response(.errUnspecified, to: header))
        }
        do {
            switch command {
            case .resourceMapBlob:
                return try mapBlob(&r, header: header, reply: reply)
            case .resourceUnmapBlob:
                return try unmapBlob(&r, header: header, reply: reply)
            case .resourceUnref:
                let id = try r.u32()
                if blobs[id] != nil { return unrefBlob(id, header: header, reply: reply) }
                return reply(response(unref2D(id), to: header))
            default:
                return deliver(try handleImmediate(command, header: header, &r), header: header, reply: reply)
            }
        } catch {
            // The request was shorter than its command needs.
            reply(response(.errInvalidParameter, to: header))
        }
    }

    private func handleImmediate(_ command: Command, header: GPUHeader, _ r: inout GPUReader) throws -> [UInt8] {
        switch command {
        case .getDisplayInfo:
            return displayInfo(header)
        case .resourceCreate2D:
            return response(try create2D(&r), to: header)
        case .setScanout:
            return response(try setScanout(&r), to: header)
        case .resourceFlush:
            return response(try flush(&r), to: header)
        case .transferToHost2D:
            return response(try transfer(&r), to: header)
        case .resourceAttachBacking:
            return response(try attachBacking(&r), to: header)
        case .resourceDetachBacking:
            return response(try detachBacking(&r), to: header)
        case .resourceCreateBlob:
            return response(try createBlob(&r, header: header), to: header)
        case .ctxCreate:
            return response(try createContext(&r, header: header), to: header)
        case .ctxDestroy:
            return response(destroyContext(header), to: header)
        case .ctxAttachResource:
            return response(try attachToContext(&r, header: header, attach: true), to: header)
        case .ctxDetachResource:
            return response(try attachToContext(&r, header: header, attach: false), to: header)
        case .getCapsetInfo:
            return try capsetInfo(&r, header: header)
        case .getCapset:
            return try capsetData(&r, header: header)
        case .submit3D:
            return response(try submit3D(&r, header: header), to: header)
        case .resourceMapBlob, .resourceUnmapBlob, .resourceUnref:
            preconditionFailure("handled by handleControl(_:reply:)")
        case .getEDID, .updateCursor, .moveCursor, .resourceAssignUUID, .setScanoutBlob,
             .resourceCreate3D, .transferToHost3D, .transferFromHost3D:
            // Not offered: no EDID, UUIDs, blob scanouts or virgl (Venus
            // uses blobs, not 3D resources). Cursor commands belong on the
            // cursor queue.
            return response(.errUnspecified, to: header)
        }
    }

    /// Handles one cursor-queue request. The driver posts no response buffer
    /// for these, so the result is normally discarded.
    public func handleCursor(_ request: [UInt8]) -> [UInt8] {
        var r = GPUReader(request)
        guard let header = try? GPUHeader(&r) else { return response(.errUnspecified, to: nil) }
        do {
            let scanoutID = try r.u32(), x = try r.u32(), y = try r.u32()
            _ = try r.u32() // padding
            let resourceID = try r.u32(), hotX = try r.u32(), hotY = try r.u32()
            guard scanoutID < scanoutCount else { return response(.errInvalidScanoutID, to: header) }
            switch Command(rawValue: header.type) {
            case .updateCursor?:
                cursor = CursorState(resourceID: resourceID, x: x, y: y, hotX: hotX, hotY: hotY)
            case .moveCursor?:
                cursor.x = x
                cursor.y = y
            default:
                return response(.errUnspecified, to: header)
            }
            onCursorChange?()
            return response(.okNoData, to: header)
        } catch {
            return response(.errInvalidParameter, to: header)
        }
    }

    // MARK: Commands

    private func displayInfo(_ header: GPUHeader) -> [UInt8] {
        var w = GPUWriter()
        header.writeResponse(.okDisplayInfo, into: &w)
        for index in 0..<16 { // VIRTIO_GPU_MAX_SCANOUTS
            let enabled = index < scanoutCount
            w.u32(0); w.u32(0)
            w.u32(enabled ? displayWidth : 0); w.u32(enabled ? displayHeight : 0)
            w.u32(enabled ? 1 : 0); w.u32(0)
        }
        return w.bytes
    }

    private func create2D(_ r: inout GPUReader) throws -> Response {
        let id = try r.u32(), rawFormat = try r.u32(), width = try r.u32(), height = try r.u32()
        guard id != 0, resources[id] == nil, blobs[id] == nil else { return .errInvalidResourceID }
        guard let format = Format(rawValue: rawFormat),
              width > 0, height > 0, width <= limits.maxDimension, height <= limits.maxDimension else {
            return .errInvalidParameter
        }
        let stride = Int(width) * Format.bytesPerPixel
        let (byteCount, overflow) = stride.multipliedReportingOverflow(by: Int(height))
        guard !overflow, byteCount <= limits.maxResourceBytes - resourceBytes else { return .errOutOfMemory }
        resources[id] = Resource(id: id, format: format, width: width, height: height, stride: stride, byteCount: byteCount)
        resourceBytes += byteCount
        return .okNoData
    }

    private func unref2D(_ id: UInt32) -> Response {
        guard let resource = resources.removeValue(forKey: id) else { return .errInvalidResourceID }
        detachFromContexts(id)
        resourceBytes -= resource.pixels.count
        if scanout?.resourceID == id { scanout = nil }
        return .okNoData
    }

    private func setScanout(_ r: inout GPUReader) throws -> Response {
        let rect = try r.rect()
        let scanoutID = try r.u32(), resourceID = try r.u32()
        guard scanoutID < scanoutCount else { return .errInvalidScanoutID }
        if resourceID == 0 {
            scanout = nil
            return .okNoData
        }
        guard let resource = resources[resourceID] else { return .errInvalidResourceID }
        guard rect.width > 0, rect.height > 0, rect.fits(width: resource.width, height: resource.height) else {
            return .errInvalidParameter
        }
        scanout = (resourceID, rect)
        return .okNoData
    }

    private func flush(_ r: inout GPUReader) throws -> Response {
        let rect = try r.rect()
        let resourceID = try r.u32()
        guard let resource = resources[resourceID] else { return .errInvalidResourceID }
        guard rect.fits(width: resource.width, height: resource.height) else { return .errInvalidParameter }
        if let scanout, scanout.resourceID == resourceID {
            onFlush?(scanout.rect)
        }
        return .okNoData
    }

    private func transfer(_ r: inout GPUReader) throws -> Response {
        let rect = try r.rect()
        let offset = try r.u64()
        let resourceID = try r.u32()
        guard let resource = resources[resourceID] else { return .errInvalidResourceID }
        guard !resource.backing.isEmpty else { return .errUnspecified }
        guard rect.fits(width: resource.width, height: resource.height) else { return .errInvalidParameter }
        guard rect.width > 0, rect.height > 0 else { return .okNoData }

        let rowBytes = Int(rect.width) * Format.bytesPerPixel
        // As in the reference implementation: row h of the rectangle starts at
        // `offset + h * stride` in the backing.
        guard offset <= UInt64(Int.max) else { return .errInvalidParameter }
        resource.pixels.withUnsafeMutableBytes { pixels in
            for row in 0..<Int(rect.height) {
                let (rowStart, o1) = Int(offset).addingReportingOverflow(row * resource.stride)
                guard !o1 else { return }
                let destination = (Int(rect.y) + row) * resource.stride + Int(rect.x) * Format.bytesPerPixel
                copyFromBacking(resource, offset: rowStart, count: rowBytes,
                                into: pixels.baseAddress! + destination)
            }
        }
        return .okNoData
    }

    /// Copies `count` bytes from the resource's concatenated backing, starting
    /// at `offset`. Bytes past the end of the backing are left unchanged.
    private func copyFromBacking(_ resource: Resource, offset: Int, count: Int, into destination: UnsafeMutableRawPointer) {
        guard offset < resource.backingLength else { return }
        var remaining = min(count, resource.backingLength - offset)
        var position = offset
        var written = 0
        // Last entry whose start is <= position.
        var index = upperBound(resource.backingOffsets, position) - 1
        while remaining > 0, index < resource.backing.count {
            let span = resource.backing[index]
            let within = position - resource.backingOffsets[index]
            let n = min(remaining, span.length - within)
            if n > 0 {
                (destination + written).copyMemory(from: span.base + within, byteCount: n)
                remaining -= n
                position += n
                written += n
            }
            index += 1
        }
    }

    private func upperBound(_ sorted: [Int], _ value: Int) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func attachBacking(_ r: inout GPUReader) throws -> Response {
        let resourceID = try r.u32(), count = try r.u32()
        guard let resource = resources[resourceID] else { return .errInvalidResourceID }
        guard resource.backing.isEmpty else { return .errUnspecified }
        guard count > 0, count <= limits.maxBackingEntries else { return .errInvalidParameter }
        var spans: [GuestMemorySpan] = []
        var offsets: [Int] = []
        var total = 0
        spans.reserveCapacity(Int(count))
        for _ in 0..<count {
            let address = try r.u64(), length = try r.u32()
            _ = try r.u32() // padding
            guard length > 0, let span = memory.span(at: address, length: Int(length)), span.length == Int(length) else {
                return .errInvalidParameter
            }
            offsets.append(total)
            spans.append(span)
            total += Int(length)
        }
        resource.backing = spans
        resource.backingOffsets = offsets
        resource.backingLength = total
        return .okNoData
    }

    private func detachBacking(_ r: inout GPUReader) throws -> Response {
        let resourceID = try r.u32()
        guard let resource = resources[resourceID] else { return .errInvalidResourceID }
        resource.backing = []
        resource.backingOffsets = []
        resource.backingLength = 0
        return .okNoData
    }

    // MARK: Output

    /// A copy of the visible part of the scanout resource, or nil when no
    /// scanout is set.
    public func snapshot() -> Frame? {
        guard let scanout, let resource = resources[scanout.resourceID] else { return nil }
        let rect = scanout.rect
        let rowBytes = Int(rect.width) * Format.bytesPerPixel
        var bytes = [UInt8](repeating: 0, count: rowBytes * Int(rect.height))
        bytes.withUnsafeMutableBytes { out in
            resource.pixels.withUnsafeBytes { pixels in
                for row in 0..<Int(rect.height) {
                    let source = (Int(rect.y) + row) * resource.stride + Int(rect.x) * Format.bytesPerPixel
                    (out.baseAddress! + row * rowBytes).copyMemory(from: pixels.baseAddress! + source, byteCount: rowBytes)
                }
            }
        }
        return Frame(width: Int(rect.width), height: Int(rect.height), bytesPerRow: rowBytes,
                     format: resource.format, bytes: bytes)
    }

    /// A copy of the cursor image (the whole cursor resource), or nil when
    /// the guest has set none. Position and hot spot are in `cursor`.
    public func cursorImage() -> Frame? {
        guard cursor.resourceID != 0, let resource = resources[cursor.resourceID] else { return nil }
        return Frame(width: Int(resource.width), height: Int(resource.height), bytesPerRow: resource.stride,
                     format: resource.format, bytes: resource.pixels)
    }

    func response(_ type: Response, to header: GPUHeader?) -> [UInt8] {
        var w = GPUWriter()
        (header ?? GPUHeader()).writeResponse(type, into: &w)
        return w.bytes
    }
}

// MARK: Wire format

/// `struct virtio_gpu_ctrl_hdr` (24 bytes).
struct GPUHeader {
    static let fenceFlag: UInt32 = 1
    var type: UInt32 = 0
    var flags: UInt32 = 0
    var fenceID: UInt64 = 0
    var contextID: UInt32 = 0
    var ringIndex: UInt8 = 0

    init() {}

    init(_ r: inout GPUReader) throws {
        type = try r.u32()
        flags = try r.u32()
        fenceID = try r.u64()
        contextID = try r.u32()
        ringIndex = try r.u8()
        try r.skip(3)
    }

    /// Responses echo the fence (and its ring) so the driver can signal it.
    func writeResponse(_ response: VirtioGPU2D.Response, into w: inout GPUWriter) {
        let fenced = flags & Self.fenceFlag != 0
        w.u32(response.rawValue)
        w.u32(fenced ? flags & (Self.fenceFlag | VirtioGPU2D.ringIndexFlag) : 0)
        w.u64(fenced ? fenceID : 0)
        w.u32(contextID)
        w.u8(fenced ? ringIndex : 0)
        w.u8(0); w.u8(0); w.u8(0)
    }
}

struct GPUReader {
    struct Truncated: Error {}
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func u8() throws -> UInt8 {
        guard offset < bytes.count else { throw Truncated() }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u32() throws -> UInt32 {
        guard bytes.count - offset >= 4 else { throw Truncated() }
        defer { offset += 4 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    mutating func u64() throws -> UInt64 {
        let low = try u32(), high = try u32()
        return UInt64(low) | UInt64(high) << 32
    }

    mutating func bytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, bytes.count - offset >= n else { throw Truncated() }
        defer { offset += n }
        return Array(bytes[offset..<offset + n])
    }

    mutating func skip(_ n: Int) throws {
        guard bytes.count - offset >= n else { throw Truncated() }
        offset += n
    }

    mutating func rect() throws -> VirtioGPU2D.Rect {
        VirtioGPU2D.Rect(x: try u32(), y: try u32(), width: try u32(), height: try u32())
    }
}

struct GPUWriter {
    private(set) var bytes: [UInt8] = []
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u32(_ v: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: v)); bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v >> 16)); bytes.append(UInt8(truncatingIfNeeded: v >> 24))
    }
    mutating func u64(_ v: UInt64) {
        u32(UInt32(truncatingIfNeeded: v)); u32(UInt32(truncatingIfNeeded: v >> 32))
    }
}
