import Foundation

/// Host memory a blob is mapped from: anonymous pages (`HostPages`) or
/// memory a renderer made (Vulkan memory mapped by virglrenderer). Must stay
/// valid as long as the object lives: the model holds it until the unmap has
/// finished, which can be after the renderer destroyed the blob's context.
public protocol HostMemory: AnyObject {
    var base: UnsafeMutableRawPointer { get }
    var size: Int { get }
}

extension HostPages: HostMemory {}

/// Memory at an address the renderer vouches for: it must stay valid for the
/// life of this object.
public final class RendererMemory: HostMemory {
    public let base: UnsafeMutableRawPointer
    public let size: Int
    public init(base: UnsafeMutableRawPointer, size: Int) {
        self.base = base
        self.size = size
    }
}

/// A 3D renderer behind the virtio-gpu device: virglrenderer with Venus on
/// macOS (HypervisorVZ), a fake in tests. Called only on the device queue;
/// `onContextFence` may be called on any thread, and the owner moves it to
/// the device queue.
///
/// Context IDs are the renderer's own: the model gives every guest context
/// a fresh one, so work still queued for a destroyed context can never hit
/// a new context that reuses the guest's ID. Resource IDs are the guest's,
/// because Venus command streams name resources by them.
public protocol Renderer3D: AnyObject {
    /// Capability sets to offer, in the order the guest enumerates them.
    var capsets: [VirtioGPU2D.Capset] { get }
    /// The bytes of capset `id` at `version`, at most its `maxSize`.
    func capsetData(id: UInt32, version: UInt32) -> [UInt8]?

    func createContext(id: UInt32, capsetID: UInt32, name: [UInt8]) -> Bool
    func destroyContext(id: UInt32)
    func attach(resource: UInt32, toContext context: UInt32)
    func detach(resource: UInt32, fromContext context: UInt32)

    /// SUBMIT_3D: a command buffer for a context (a multiple of 4 bytes).
    func submit(context: UInt32, commands: [UInt8]) -> Bool
    /// Asks for `onContextFence(context, ring, fenceID)` once all work
    /// submitted to that ring before it is done. A later fence may stand
    /// for earlier ones on the same ring.
    func createFence(context: UInt32, ring: UInt32, fenceID: UInt64) -> Bool
    var onContextFence: ((_ context: UInt32, _ ring: UInt32, _ fenceID: UInt64) -> Void)? { get set }

    /// RESOURCE_CREATE_BLOB. `context` is 0 for guest blobs created outside
    /// a context; `backing` is the guest memory of guest blobs.
    func createBlob(resource: UInt32, context: UInt32, memoryType: UInt32, flags: UInt32,
                    blobID: UInt64, size: UInt64, backing: [GuestMemorySpan]) -> Bool
    /// Host memory to map for a mappable blob, and its `VIRTIO_GPU_MAP_CACHE_*`.
    /// The memory must outlive the blob's context: the guest can still use a
    /// blob, through a dma-buf for example, when its context is gone.
    func mapping(of resource: UInt32, size: UInt64) -> (memory: HostMemory, cache: UInt32)?
    /// Called only once the blob's memory is no longer mapped into the guest.
    func unref(resource: UInt32)
}

extension VirtioGPU2D {
    public struct Capset: Equatable, Sendable {
        public var id: UInt32
        public var maxVersion: UInt32
        public var maxSize: UInt32
        public init(id: UInt32, maxVersion: UInt32, maxSize: UInt32) {
            self.id = id; self.maxVersion = maxVersion; self.maxSize = maxSize
        }

        public static let venusID: UInt32 = 4
    }

    /// `VIRTIO_GPU_FLAG_INFO_RING_IDX`: the header's ring index is valid.
    static let ringIndexFlag: UInt32 = 1 << 1
    static let maxRings: UInt32 = 64
    static let maxCapsetBytes: UInt32 = 1 << 16
    static let maxSubmitBytes: UInt32 = 4 << 20

    /// A fenced reply waiting for the renderer.
    struct FenceWait {
        let context: UInt32
        let ring: UInt32
        let fenceID: UInt64
        let send: () -> Void
    }
}
