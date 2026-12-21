import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import HypervisorCore

/// A host-visible region that records operations and completes them when
/// the test says so (or at once).
final class FakeRegion: HostVisibleRegion {
    enum Op: Equatable { case map(UInt64, Int), unmap(UInt64, UInt64) }
    let size: UInt64
    var completeAtOnce = true
    var fail = false
    var log: [Op] = []
    /// Memory mapped now, by offset.
    var mapped: [UInt64: HostMemory] = [:]
    private var pending: [() -> Void] = []

    init(size: UInt64) { self.size = size }

    func map(_ memory: HostMemory, offset: UInt64, completion: @escaping (Bool) -> Void) {
        log.append(.map(offset, memory.size))
        run {
            if !self.fail { self.mapped[offset] = memory }
            completion(!self.fail)
        }
    }

    func unmap(offset: UInt64, size: UInt64, completion: @escaping (Bool) -> Void) {
        log.append(.unmap(offset, size))
        run {
            let ok = self.mapped.removeValue(forKey: offset) != nil
            completion(ok)
        }
    }

    private func run(_ work: @escaping () -> Void) {
        if completeAtOnce { work() } else { pending.append(work) }
    }

    /// Completes the oldest pending operation.
    func completeNext() {
        guard !pending.isEmpty else { return XCTFail("nothing pending") }
        pending.removeFirst()()
    }

    var pendingCount: Int { pending.count }
}

final class VirtioGPUBlobTests: XCTestCase {
    typealias GPU = VirtioGPU2D
    let ramBase: UInt64 = 0x4000_0000
    let page = UInt64(getpagesize())
    var memory: BufferGuestMemory!
    var region: FakeRegion!
    var gpu: GPU!
    var events: [String] = []

    override func setUp() {
        memory = BufferGuestMemory(baseAddress: ramBase, size: 1 << 20)
        region = FakeRegion(size: 64 * page)
        gpu = GPU(memory: memory, displayWidth: 1920, displayHeight: 1200, scanoutCount: 0,
                  blob: .init(alignment: UInt32(page), contexts: true, stamp: true))
        gpu.hostVisible = region
        events = []
        gpu.onBlobEvent = { [unowned self] in events.append($0) }
    }

    // MARK: Request builders

    func request(_ command: GPU.Command, context: UInt32 = 0, fence: UInt64? = nil,
                 _ body: (inout GPUWriter) -> Void = { _ in }) -> [UInt8] {
        var w = GPUWriter()
        w.u32(command.rawValue)
        w.u32(fence == nil ? 0 : 1)
        w.u64(fence ?? 0)
        w.u32(context)
        w.u8(0); w.u8(0); w.u8(0); w.u8(0)
        body(&w)
        return w.bytes
    }

    func type(_ bytes: [UInt8]) -> GPU.Response? {
        var r = GPUReader(bytes)
        return GPU.Response(rawValue: (try? r.u32()) ?? 0)
    }

    /// Sends a request and returns the replies delivered so far (0 or 1).
    @discardableResult
    func send(_ bytes: [UInt8], into replies: Box? = nil) -> GPU.Response? {
        var got: [UInt8]?
        gpu.handleControl(bytes) { reply in
            got = reply
            replies?.values.append(reply)
        }
        return got.flatMap(type)
    }

    final class Box { var values: [[UInt8]] = [] }

    func createContext(_ id: UInt32, contextInit: UInt32 = 0) -> GPU.Response? {
        send(request(.ctxCreate, context: id) { w in
            w.u32(4); w.u32(contextInit)
            for _ in 0..<64 { w.u8(0) }
        })
    }

    func createHostBlob(_ id: UInt32, context: UInt32 = 1, size: UInt64, flags: UInt32 = 1,
                        blobID: UInt64 = 0) -> GPU.Response? {
        send(request(.resourceCreateBlob, context: context) { w in
            w.u32(id); w.u32(2); w.u32(flags); w.u32(0); w.u64(blobID); w.u64(size)
        })
    }

    func map(_ id: UInt32, offset: UInt64, into replies: Box? = nil) -> GPU.Response? {
        send(request(.resourceMapBlob) { w in w.u32(id); w.u32(0); w.u64(offset) }, into: replies)
    }

    func unmap(_ id: UInt32, into replies: Box? = nil) -> GPU.Response? {
        send(request(.resourceUnmapBlob) { w in w.u32(id); w.u32(0) }, into: replies)
    }

    func unref(_ id: UInt32) -> GPU.Response? {
        send(request(.resourceUnref) { w in w.u32(id); w.u32(0) })
    }

    // MARK: Tests

    func testConfigurationAndFeatures() {
        XCTAssertEqual(gpu.configurationSpace.count, 20)
        var r = GPUReader(gpu.configurationSpace)
        _ = try? r.skip(16)
        XCTAssertEqual(try? r.u32(), UInt32(page))
        XCTAssertEqual(gpu.offeredFeatures, GPU.Feature.resourceBlob | GPU.Feature.blobAlignment | GPU.Feature.virgl)

        let plain = GPU(memory: memory, displayWidth: 1, displayHeight: 1)
        XCTAssertEqual(plain.configurationSpace.count, 16)
        XCTAssertEqual(plain.offeredFeatures, 0)
    }

    func testContexts() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createContext(1), .errInvalidContextID, "duplicate")
        XCTAssertEqual(createContext(0), .errInvalidContextID)
        XCTAssertEqual(createContext(2, contextInit: 4), .errInvalidParameter, "no capsets are offered")
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .okNoData)
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .errInvalidContextID)
    }

    func testContextsAreCapped() {
        for id in 1...64 { XCTAssertEqual(createContext(UInt32(id)), .okNoData) }
        XCTAssertEqual(createContext(65), .errOutOfMemory)
    }

    func testHostBlobNeedsContextAlignedSizeAndMemory() {
        XCTAssertEqual(createHostBlob(1, size: page), .errInvalidContextID)
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page + 1), .errInvalidParameter, "not aligned")
        XCTAssertEqual(createHostBlob(1, size: 0), .errInvalidParameter)
        XCTAssertEqual(createHostBlob(1, size: page, flags: 8), .errInvalidParameter, "unknown flag")
        XCTAssertEqual(createHostBlob(1, size: UInt64(512 << 20)), .errOutOfMemory, "over the cap")
        XCTAssertEqual(createHostBlob(1, size: 2 * page), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .errInvalidResourceID, "duplicate")
        XCTAssertEqual(gpu.hostBytesInUse, Int(2 * page))
        XCTAssertEqual(gpu.resourceCount, 1)
    }

    func testHostBlobIsStampedThenZero() throws {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(7, size: page), .okNoData)
        let pages = try XCTUnwrap(gpu.hostPages(of: 7))
        let head = [UInt8](UnsafeRawBufferPointer(start: pages.base, count: 16))
        XCTAssertEqual(head, GPU.stampBytes(id: 7))
        XCTAssertEqual(pages.base.load(fromByteOffset: 16, as: UInt64.self), 0)
        XCTAssertEqual(Int(bitPattern: pages.base) % Int(page), 0, "page aligned")
    }

    func testMapUnmapRoundTrip() throws {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(3, size: 2 * page), .okNoData)

        let replies = Box()
        XCTAssertEqual(map(3, offset: 4 * page, into: replies), .okMapInfo)
        var r = GPUReader(replies.values[0])
        _ = try r.skip(24)
        XCTAssertEqual(try r.u32(), GPU.mapCacheCached)
        XCTAssertEqual(replies.values[0].count, 32)
        XCTAssertEqual(region.log, [.map(4 * page, Int(2 * page))])

        // The guest writes through its mapping; the host sees it in the pages.
        let mappedPages = try XCTUnwrap(region.mapped[4 * page])
        mappedPages.base.storeBytes(of: 0xDEAD_BEEF, toByteOffset: 32, as: UInt32.self)
        XCTAssertEqual(gpu.hostPages(of: 3)?.base.load(fromByteOffset: 32, as: UInt32.self), 0xDEAD_BEEF)

        XCTAssertEqual(map(3, offset: 8 * page), .errInvalidParameter, "already mapped")
        XCTAssertEqual(unmap(3), .okNoData)
        XCTAssertEqual(region.log.last, .unmap(4 * page, 2 * page))
        XCTAssertTrue(region.mapped.isEmpty)
        XCTAssertEqual(unmap(3), .errInvalidParameter, "not mapped")
        XCTAssertTrue(events.contains { $0.hasPrefix("unmapped host blob 3: head 4856484f5354") })
    }

    func testMapRejectsBadRequests() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: 2 * page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page, flags: 0), .okNoData)
        XCTAssertEqual(map(9, offset: 0), .errInvalidResourceID)
        XCTAssertEqual(map(2, offset: 0), .errInvalidParameter, "not mappable")
        XCTAssertEqual(map(1, offset: 1), .errInvalidParameter, "unaligned")
        XCTAssertEqual(map(1, offset: 63 * page), .errInvalidParameter, "runs past the region")
        XCTAssertEqual(map(1, offset: UInt64.max - page + 1), .errInvalidParameter, "overflow")
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        XCTAssertEqual(createHostBlob(3, size: page), .okNoData)
        XCTAssertEqual(map(3, offset: page), .errInvalidParameter, "overlaps blob 1")
        XCTAssertEqual(map(3, offset: 2 * page), .okMapInfo)
        XCTAssertEqual(region.log.count, 2)
    }

    func testMapWithoutRegionFails() {
        gpu.hostVisible = nil
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .errInvalidParameter)
    }

    func testFailedMapGivesTheRangeBack() {
        region.fail = true
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .errUnspecified)
        region.fail = false
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
    }

    func testAsyncRepliesComeInOrderAndUnmapPrecedesRemap() {
        region.completeAtOnce = false
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page), .okNoData)
        let replies = Box()
        XCTAssertNil(map(1, offset: 0, into: replies), "answered later")
        // Released while the map is still in flight: an unmap is queued.
        XCTAssertEqual(unref(1), .okNoData)
        // The guest reuses the range at once.
        XCTAssertNil(map(2, offset: 0, into: replies))
        XCTAssertEqual(region.pendingCount, 1, "one operation at a time")
        XCTAssertEqual(gpu.pendingRegionOperations, 3)

        region.completeNext() // map 1
        XCTAssertEqual(replies.values.count, 1)
        region.completeNext() // unmap 1
        region.completeNext() // map 2
        XCTAssertEqual(replies.values.map(type), [.okMapInfo, .okMapInfo])
        XCTAssertEqual(region.log, [.map(0, Int(page)), .unmap(0, page), .map(0, Int(page))])
        XCTAssertEqual(region.mapped.count, 1)
        XCTAssertEqual(gpu.pendingRegionOperations, 0)
    }

    func testPagesOutliveReleaseUntilUnmapped() {
        region.completeAtOnce = false
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertNil(map(1, offset: 0))
        region.completeNext()
        weak var pages: HostPages?
        pages = gpu.hostPages(of: 1)
        XCTAssertNotNil(pages)
        XCTAssertEqual(unref(1), .okNoData)
        XCTAssertEqual(gpu.hostBytesInUse, 0)
        XCTAssertNotNil(pages, "still mapped into the guest")
        region.completeNext()
        XCTAssertNil(pages, "freed once unmapped")
    }

    func testResetUnmapsEverything() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        XCTAssertEqual(map(2, offset: 4 * page), .okMapInfo)
        gpu.reset()
        XCTAssertTrue(region.mapped.isEmpty)
        XCTAssertEqual(gpu.resourceCount, 0)
        XCTAssertEqual(createHostBlob(3, size: page), .errInvalidContextID, "contexts are gone")
    }

    func testGuestBlob() {
        let entries: [(UInt64, UInt32)] = [(ramBase, UInt32(page)), (ramBase + 2 * page, UInt32(page))]
        func create(_ id: UInt32, size: UInt64, blobID: UInt64 = 0, _ list: [(UInt64, UInt32)]) -> GPU.Response? {
            send(request(.resourceCreateBlob) { w in
                w.u32(id); w.u32(1); w.u32(0); w.u32(UInt32(list.count)); w.u64(blobID); w.u64(size)
                for (address, length) in list { w.u64(address); w.u32(length); w.u32(0) }
            })
        }
        XCTAssertEqual(create(1, size: 2 * page, blobID: 5, entries), .errInvalidParameter, "blob_id must be 0")
        XCTAssertEqual(create(1, size: 3 * page, entries), .errInvalidParameter, "backing too small")
        XCTAssertEqual(create(1, size: page, [(0x10, UInt32(page))]), .errInvalidParameter, "outside RAM")
        XCTAssertEqual(create(1, size: 2 * page, entries), .okNoData)
        XCTAssertEqual(gpu.hostBytesInUse, 0, "guest memory, not host")
        XCTAssertEqual(map(1, offset: 0), .errInvalidResourceID, "guest blobs are not mapped through the region")
        XCTAssertEqual(unref(1), .okNoData)
    }

    func testAttachDetachAndUnref() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        let attach = request(.ctxAttachResource, context: 1) { w in w.u32(1); w.u32(0) }
        let detach = request(.ctxDetachResource, context: 1) { w in w.u32(1); w.u32(0) }
        XCTAssertEqual(send(attach), .okNoData)
        XCTAssertEqual(send(detach), .okNoData)
        XCTAssertEqual(send(request(.ctxAttachResource, context: 9) { w in w.u32(1); w.u32(0) }), .errInvalidContextID)
        XCTAssertEqual(send(request(.ctxAttachResource, context: 1) { w in w.u32(9); w.u32(0) }), .errInvalidResourceID)
        XCTAssertEqual(unref(1), .okNoData)
        XCTAssertEqual(unref(1), .errInvalidResourceID)
    }

    func testBlobCommandsRefusedWhenNotOffered() {
        let plain = GPU(memory: memory, displayWidth: 1, displayHeight: 1, scanoutCount: 0)
        gpu = plain
        XCTAssertEqual(createContext(1), .errUnspecified)
        XCTAssertEqual(createHostBlob(1, size: page), .errUnspecified)
        XCTAssertEqual(map(1, offset: 0), .errInvalidResourceID)
        XCTAssertEqual(send(request(.submit3D, context: 1) { w in w.u32(0); w.u32(0) }), .errInvalidContextID)
        XCTAssertEqual(send(request(.getCapsetInfo) { w in w.u32(0); w.u32(0) }), .errInvalidParameter)
    }

    func testTruncatedBlobRequests() {
        XCTAssertEqual(send(request(.resourceCreateBlob) { w in w.u32(1) }), .errInvalidParameter)
        XCTAssertEqual(send(request(.resourceMapBlob) { w in w.u32(1) }), .errInvalidParameter)
        XCTAssertEqual(send(request(.ctxCreate, context: 1)), .errInvalidParameter)
    }
}
