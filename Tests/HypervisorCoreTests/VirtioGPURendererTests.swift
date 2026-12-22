import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import HypervisorCore

/// A renderer that records calls and hands out anonymous pages for host blobs.
final class FakeRenderer: Renderer3D {
    var capsets = [VirtioGPU2D.Capset(id: VirtioGPU2D.Capset.venusID, maxVersion: 0, maxSize: 16)]
    var onContextFence: ((UInt32, UInt32, UInt64) -> Void)?
    var log: [String] = []
    var contexts: Set<UInt32> = []
    var fences: [(context: UInt32, ring: UInt32, fenceID: UInt64)] = []
    var memory: [UInt32: HostPages] = [:]
    var failSubmit = false
    var failFence = false
    /// Bytes to shift mapped memory by, to test the alignment check.
    var misalign = 0

    func capsetData(id: UInt32, version: UInt32) -> [UInt8]? { id == 4 ? [1, 2, 3, 4, 5] : nil }

    func createContext(id: UInt32, capsetID: UInt32, name: [UInt8]) -> Bool {
        log.append("create \(id) capset \(capsetID) \(String(decoding: name, as: UTF8.self))")
        contexts.insert(id)
        return true
    }

    func destroyContext(id: UInt32) {
        log.append("destroy \(id)")
        contexts.remove(id)
    }

    func attach(resource: UInt32, toContext context: UInt32) { log.append("attach \(resource) \(context)") }
    func detach(resource: UInt32, fromContext context: UInt32) { log.append("detach \(resource) \(context)") }

    func submit(context: UInt32, commands: [UInt8]) -> Bool {
        log.append("submit \(context) \(commands.count)")
        return !failSubmit
    }

    func createFence(context: UInt32, ring: UInt32, fenceID: UInt64) -> Bool {
        guard !failFence else { return false }
        fences.append((context, ring, fenceID))
        return true
    }

    func createBlob(resource: UInt32, context: UInt32, memoryType: UInt32, flags: UInt32,
                    blobID: UInt64, size: UInt64, backing: [GuestMemorySpan]) -> Bool {
        log.append("blob \(resource) ctx \(context) mem \(memoryType) id \(blobID) iovs \(backing.count)")
        if memoryType == 2 { memory[resource] = HostPages(size: Int(size) + Int(getpagesize())) }
        return true
    }

    func mapping(of resource: UInt32, size: UInt64) -> (memory: HostMemory, cache: UInt32)? {
        guard let pages = memory[resource] else { return nil }
        return (RendererMemory(base: pages.base + misalign, size: Int(size)), 3)
    }

    func unref(resource: UInt32) {
        log.append("unref \(resource)")
        memory[resource] = nil
    }

    func signal(_ context: UInt32, ring: UInt32, _ fenceID: UInt64) { onContextFence?(context, ring, fenceID) }
}

final class VirtioGPURendererTests: XCTestCase {
    typealias GPU = VirtioGPU2D
    let ramBase: UInt64 = 0x4000_0000
    let page = UInt64(getpagesize())
    var memory: BufferGuestMemory!
    var region: FakeRegion!
    var renderer: FakeRenderer!
    var gpu: GPU!

    override func setUp() {
        memory = BufferGuestMemory(baseAddress: ramBase, size: 1 << 20)
        region = FakeRegion(size: 64 * page)
        renderer = FakeRenderer()
        gpu = GPU(memory: memory, displayWidth: 1, displayHeight: 1, scanoutCount: 0,
                  blob: .init(alignment: UInt32(page), contexts: true), renderer: renderer)
        gpu.hostVisible = region
    }

    // MARK: Helpers

    final class Box { var values: [[UInt8]] = [] }

    func request(_ command: GPU.Command, context: UInt32 = 0, fence: UInt64? = nil, ring: UInt8? = nil,
                 _ body: (inout GPUWriter) -> Void = { _ in }) -> [UInt8] {
        var w = GPUWriter()
        w.u32(command.rawValue)
        w.u32((fence == nil ? 0 : 1) | (ring == nil ? 0 : 2))
        w.u64(fence ?? 0)
        w.u32(context)
        w.u8(ring ?? 0); w.u8(0); w.u8(0); w.u8(0)
        body(&w)
        return w.bytes
    }

    func type(_ bytes: [UInt8]) -> GPU.Response? {
        var r = GPUReader(bytes)
        return GPU.Response(rawValue: (try? r.u32()) ?? 0)
    }

    @discardableResult
    func send(_ bytes: [UInt8], into replies: Box? = nil) -> GPU.Response? {
        var got: [UInt8]?
        gpu.handleControl(bytes) { reply in
            got = reply
            replies?.values.append(reply)
        }
        return got.flatMap(type)
    }

    func createContext(_ id: UInt32, contextInit: UInt32 = 4, name: String = "vk") -> GPU.Response? {
        send(request(.ctxCreate, context: id) { w in
            w.u32(UInt32(name.utf8.count)); w.u32(contextInit)
            let bytes = Array(name.utf8)
            for i in 0..<64 { w.u8(i < bytes.count ? bytes[i] : 0) }
        })
    }

    func submit(_ context: UInt32, words: Int = 2, fence: UInt64? = nil, ring: UInt8? = nil,
                into replies: Box? = nil) -> GPU.Response? {
        send(request(.submit3D, context: context, fence: fence, ring: ring) { w in
            w.u32(UInt32(words * 4)); w.u32(0)
            for i in 0..<words { w.u32(UInt32(i)) }
        }, into: replies)
    }

    func createHostBlob(_ id: UInt32, context: UInt32 = 1, size: UInt64, blobID: UInt64 = 7) -> GPU.Response? {
        send(request(.resourceCreateBlob, context: context) { w in
            w.u32(id); w.u32(2); w.u32(1); w.u32(0); w.u64(blobID); w.u64(size)
        })
    }

    func map(_ id: UInt32, offset: UInt64, into replies: Box? = nil) -> GPU.Response? {
        send(request(.resourceMapBlob) { w in w.u32(id); w.u32(0); w.u64(offset) }, into: replies)
    }

    func unref(_ id: UInt32, into replies: Box? = nil) -> GPU.Response? {
        send(request(.resourceUnref) { w in w.u32(id); w.u32(0) }, into: replies)
    }

    // MARK: Tests

    func testConfigurationOffersCapsetsAndContextInit() {
        var r = GPUReader(gpu.configurationSpace)
        _ = try? r.skip(12)
        XCTAssertEqual(try? r.u32(), 1, "num_capsets")
        XCTAssertEqual(gpu.offeredFeatures & GPU.Feature.contextInit, GPU.Feature.contextInit)
        XCTAssertEqual(gpu.offeredFeatures & GPU.Feature.virgl, GPU.Feature.virgl)
    }

    func testCapsetInfoAndData() throws {
        let info = Box()
        XCTAssertEqual(send(request(.getCapsetInfo) { w in w.u32(0); w.u32(0) }, into: info), .okCapsetInfo)
        var r = GPUReader(info.values[0])
        try r.skip(24)
        XCTAssertEqual([try r.u32(), try r.u32(), try r.u32()], [4, 0, 16])
        XCTAssertEqual(send(request(.getCapsetInfo) { w in w.u32(1); w.u32(0) }), .errInvalidParameter)

        let data = Box()
        XCTAssertEqual(send(request(.getCapset) { w in w.u32(4); w.u32(0) }, into: data), .okCapset)
        XCTAssertEqual(data.values[0].count, 24 + 16, "padded to max_size")
        XCTAssertEqual(Array(data.values[0][24..<30]), [1, 2, 3, 4, 5, 0])
        XCTAssertEqual(send(request(.getCapset) { w in w.u32(4); w.u32(1) }), .errInvalidParameter, "version")
        XCTAssertEqual(send(request(.getCapset) { w in w.u32(5); w.u32(0) }), .errInvalidParameter, "unknown")
    }

    func testContextsGetFreshRendererIDs() {
        XCTAssertEqual(createContext(1, contextInit: 0), .errInvalidParameter, "no virgl capset")
        XCTAssertEqual(createContext(1, contextInit: 5), .errInvalidParameter)
        XCTAssertEqual(createContext(1, contextInit: 0x104), .errInvalidParameter)
        XCTAssertEqual(createContext(1, name: "vkcube"), .okNoData)
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .okNoData)
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(renderer.log, ["create 1 capset 4 vkcube", "destroy 1", "create 2 capset 4 vk"])
        XCTAssertEqual(gpu.rendererContextCount, 1)
    }

    func testSubmit() {
        XCTAssertEqual(submit(1), .errInvalidContextID)
        XCTAssertEqual(createContext(3), .okNoData)
        XCTAssertEqual(submit(3, words: 4), .okNoData)
        XCTAssertEqual(submit(3, words: 0), .okNoData)
        XCTAssertEqual(renderer.log.last, "submit 1 16", "empty submissions do not reach the renderer")
        XCTAssertEqual(send(request(.submit3D, context: 3) { w in w.u32(6); w.u32(0); w.u32(0); w.u32(0) }),
                       .errInvalidParameter, "not whole words")
        XCTAssertEqual(send(request(.submit3D, context: 3) { w in w.u32(64); w.u32(0); w.u32(0) }),
                       .errInvalidParameter, "shorter than its size")
        renderer.failSubmit = true
        XCTAssertEqual(submit(3), .errUnspecified)
    }

    func testFencedRepliesWaitForTheRenderer() throws {
        XCTAssertEqual(createContext(1), .okNoData)
        let replies = Box()
        XCTAssertNil(submit(1, fence: 10, ring: 1, into: replies))
        XCTAssertNil(submit(1, fence: 11, ring: 1, into: replies))
        XCTAssertNil(submit(1, fence: 12, ring: 2, into: replies))
        XCTAssertEqual(submit(1, fence: 13, into: Box()), nil, "ring 0")
        XCTAssertEqual(renderer.fences.map(\.ring), [1, 1, 2, 0])
        XCTAssertEqual(gpu.pendingFenceCount, 4)

        renderer.signal(1, ring: 1, 11) // merged: stands for 10 too
        XCTAssertEqual(replies.values.count, 2)
        var r = GPUReader(replies.values[0])
        XCTAssertEqual(try r.u32(), GPU.Response.okNoData.rawValue)
        XCTAssertEqual(try r.u32(), 3, "fence and ring flags echoed")
        XCTAssertEqual(try r.u64(), 10)
        XCTAssertEqual(try r.u32(), 1)
        XCTAssertEqual(try r.u8(), 1)

        renderer.signal(9, ring: 2, 12) // no such context
        renderer.signal(1, ring: 2, 11) // older than the wait
        XCTAssertEqual(replies.values.count, 2)
        renderer.signal(1, ring: 2, 12)
        XCTAssertEqual(replies.values.count, 3)
        XCTAssertEqual(gpu.pendingFenceCount, 1)
    }

    func testFencesThatNeedNoWait() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(send(request(.getCapsetInfo, fence: 1) { w in w.u32(0); w.u32(0) }), .okCapsetInfo, "context 0")
        XCTAssertEqual(submit(2, fence: 2), .errInvalidContextID, "errors are answered at once")
        renderer.failSubmit = true
        XCTAssertEqual(submit(1, fence: 3), .errUnspecified)
        renderer.failSubmit = false
        XCTAssertEqual(submit(1, fence: 4, ring: 64), .errInvalidParameter, "ring out of range")
        renderer.failFence = true
        XCTAssertEqual(submit(1, fence: 5), .okNoData, "a refused fence is answered at once")
        XCTAssertEqual(gpu.pendingFenceCount, 0)
    }

    func testDestroyingAContextAnswersItsFences() {
        XCTAssertEqual(createContext(1), .okNoData)
        let replies = Box()
        XCTAssertNil(submit(1, fence: 1, ring: 1, into: replies))
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .okNoData)
        XCTAssertEqual(replies.values.count, 1)
        renderer.signal(1, ring: 1, 1)
        XCTAssertEqual(replies.values.count, 1)
    }

    func testRendererHostBlobMapAndRelease() throws {
        XCTAssertEqual(createHostBlob(1, size: page), .errInvalidContextID)
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: 2 * page, blobID: 9), .okNoData)
        XCTAssertEqual(gpu.hostBytesInUse, 0, "the renderer owns the memory")
        XCTAssertEqual(renderer.log.last, "blob 1 ctx 1 mem 2 id 9 iovs 0")

        let replies = Box()
        XCTAssertEqual(map(1, offset: 2 * page, into: replies), .okMapInfo)
        var r = GPUReader(replies.values[0])
        try r.skip(24)
        XCTAssertEqual(try r.u32(), 3, "the renderer's cache type")
        let mapped = try XCTUnwrap(region.mapped[2 * page])
        XCTAssertEqual(mapped.base, renderer.memory[1]?.base)
        XCTAssertEqual(mapped.size, Int(2 * page))

        region.completeAtOnce = false
        let unrefReply = Box()
        XCTAssertNil(unref(1, into: unrefReply), "answered once the memory is out of the guest")
        XCTAssertEqual(createHostBlob(1, size: page), .errInvalidResourceID, "still being released")
        XCTAssertFalse(renderer.log.contains("unref 1"))
        region.completeNext()
        XCTAssertEqual(renderer.log.last, "unref 1")
        XCTAssertEqual(unrefReply.values.map(type), [.okNoData])
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(unref(1), .okNoData, "unmapped: released at once")
        XCTAssertEqual(renderer.log.last, "unref 1")
    }

    func testUnalignedRendererMemoryIsNotMapped() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        renderer.misalign = 64
        XCTAssertEqual(map(1, offset: 0), .errUnspecified)
        XCTAssertTrue(region.log.isEmpty)
        renderer.misalign = 0
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
    }

    /// A compositor may still use a client's buffer when the client is gone.
    func testBlobsOfADestroyedContextStayMapped() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .okNoData)
        XCTAssertEqual(renderer.log.last, "destroy 1")
        XCTAssertNotNil(region.mapped[0], "only the guest takes it out")
        XCTAssertEqual(map(2, offset: page), .errUnspecified, "its memory may be gone")

        let unmap = request(.resourceUnmapBlob) { w in w.u32(1); w.u32(0) }
        XCTAssertEqual(send(unmap), .okNoData)
        XCTAssertTrue(region.mapped.isEmpty)
        XCTAssertEqual(send(unmap), .errInvalidParameter, "already unmapped")
        XCTAssertEqual(unref(1), .okNoData)
        XCTAssertEqual(renderer.log.last, "unref 1")
    }

    func testReleasingAMappedBlobOfADestroyedContext() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        XCTAssertEqual(send(request(.ctxDestroy, context: 1)), .okNoData)
        XCTAssertEqual(unref(1), .okNoData)
        XCTAssertTrue(region.mapped.isEmpty)
        XCTAssertEqual(renderer.log.last, "unref 1")
    }

    func testResetReleasesEverythingInOrder() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        let replies = Box()
        XCTAssertNil(submit(1, fence: 1, ring: 1, into: replies))
        region.completeAtOnce = false
        renderer.log = []
        gpu.reset()
        XCTAssertEqual(renderer.log, ["unref 2"])
        region.completeNext()
        XCTAssertEqual(renderer.log, ["unref 2", "unref 1", "destroy 1"])
        XCTAssertTrue(replies.values.isEmpty, "the driver no longer waits")
        XCTAssertEqual(gpu.pendingFenceCount, 0)
        XCTAssertEqual(gpu.rendererContextCount, 0)
    }

    /// When the machine is gone, the renderer's owner cleans up: the model
    /// must not call the renderer or the region again, even if an unmap that
    /// was under way finishes later.
    func testDiscardLeavesTheRendererAndRegionAlone() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(createHostBlob(1, size: page), .okNoData)
        XCTAssertEqual(createHostBlob(2, size: page), .okNoData)
        XCTAssertEqual(map(1, offset: 0), .okMapInfo)
        XCTAssertEqual(map(2, offset: page), .okMapInfo)
        region.completeAtOnce = false
        XCTAssertNil(unref(1))
        XCTAssertNil(unref(2), "waits behind the first unmap")
        renderer.log = []
        let calls = region.log.count
        gpu.discard()
        XCTAssertTrue(renderer.log.isEmpty)
        XCTAssertEqual(region.log.count, calls)
        XCTAssertEqual(gpu.resourceCount, 0)
        XCTAssertEqual(gpu.rendererContextCount, 0)
        region.completeNext()
        XCTAssertEqual(region.log.count, calls, "the second unmap was dropped")
        XCTAssertFalse(renderer.log.contains("unref 2"))
    }

    func testGuestBlobAndAttachGoToTheRenderer() {
        XCTAssertEqual(createContext(1), .okNoData)
        XCTAssertEqual(send(request(.resourceCreateBlob, context: 1) { w in
            w.u32(5); w.u32(1); w.u32(0); w.u32(2); w.u64(0); w.u64(2 * page)
            w.u64(ramBase); w.u32(UInt32(page)); w.u32(0)
            w.u64(ramBase + 4 * page); w.u32(UInt32(page)); w.u32(0)
        }), .okNoData)
        XCTAssertEqual(renderer.log.last, "blob 5 ctx 1 mem 1 id 0 iovs 2")
        XCTAssertEqual(send(request(.ctxDetachResource, context: 1) { w in w.u32(5); w.u32(0) }), .okNoData)
        XCTAssertEqual(send(request(.ctxAttachResource, context: 1) { w in w.u32(5); w.u32(0) }), .okNoData)
        XCTAssertEqual(Array(renderer.log.suffix(2)), ["detach 5 1", "attach 5 1"])
        XCTAssertEqual(map(5, offset: 0), .errInvalidResourceID)
        XCTAssertEqual(unref(5), .okNoData)
        XCTAssertEqual(renderer.log.last, "unref 5")
    }
}
