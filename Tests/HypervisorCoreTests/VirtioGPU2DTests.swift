import XCTest
@testable import HypervisorCore

/// Drives the virtio-gpu device model with byte-exact requests, the way the
/// Linux virtio_gpu driver sends them, against fake guest memory.
final class VirtioGPU2DTests: XCTestCase {
    typealias GPU = VirtioGPU2D
    let ramBase: UInt64 = 0x4000_0000
    var memory: BufferGuestMemory!
    var gpu: GPU!

    override func setUp() {
        memory = BufferGuestMemory(baseAddress: ramBase, size: 1 << 20)
        gpu = GPU(memory: memory, displayWidth: 1920, displayHeight: 1200)
    }

    // MARK: Request builders

    func request(_ command: GPU.Command, fence: UInt64? = nil, _ body: (inout GPUWriter) -> Void = { _ in }) -> [UInt8] {
        var w = GPUWriter()
        w.u32(command.rawValue)
        w.u32(fence == nil ? 0 : 1)
        w.u64(fence ?? 0)
        w.u32(0)
        w.u8(0); w.u8(0); w.u8(0); w.u8(0)
        body(&w)
        return w.bytes
    }

    func responseType(_ bytes: [UInt8]) -> UInt32 {
        var r = GPUReader(bytes)
        return (try? r.u32()) ?? 0
    }

    func send(_ bytes: [UInt8]) -> GPU.Response? {
        GPU.Response(rawValue: responseType(gpu.handleControl(bytes)))
    }

    func create(_ id: UInt32, _ format: GPU.Format = .b8g8r8x8, width: UInt32, height: UInt32) -> GPU.Response? {
        send(request(.resourceCreate2D) { $0.u32(id); $0.u32(format.rawValue); $0.u32(width); $0.u32(height) })
    }

    func attach(_ id: UInt32, _ entries: [(UInt64, UInt32)]) -> GPU.Response? {
        send(request(.resourceAttachBacking) { w in
            w.u32(id); w.u32(UInt32(entries.count))
            for (address, length) in entries { w.u64(address); w.u32(length); w.u32(0) }
        })
    }

    func transfer(_ id: UInt32, x: UInt32 = 0, y: UInt32 = 0, width: UInt32, height: UInt32, offset: UInt64) -> GPU.Response? {
        send(request(.transferToHost2D) { w in
            w.u32(x); w.u32(y); w.u32(width); w.u32(height); w.u64(offset); w.u32(id); w.u32(0)
        })
    }

    func setScanout(_ id: UInt32, width: UInt32, height: UInt32) -> GPU.Response? {
        send(request(.setScanout) { w in
            w.u32(0); w.u32(0); w.u32(width); w.u32(height); w.u32(0); w.u32(id)
        })
    }

    func guestByte(_ address: UInt64) -> UInt8 {
        memory.bytes.load(fromByteOffset: Int(address - ramBase), as: UInt8.self)
    }

    func fillGuest(_ address: UInt64, count: Int, _ value: (Int) -> UInt8) {
        for i in 0..<count {
            memory.bytes.storeBytes(of: value(i), toByteOffset: Int(address - ramBase) + i, as: UInt8.self)
        }
    }

    // MARK: Tests

    func testDisplayInfoReportsOneEnabledScanout() {
        let bytes = gpu.handleControl(request(.getDisplayInfo))
        XCTAssertEqual(bytes.count, 24 + 16 * 24)
        var r = GPUReader(bytes)
        XCTAssertEqual(try r.u32(), GPU.Response.okDisplayInfo.rawValue)
        try? r.skip(20)
        XCTAssertEqual(try r.rect(), GPU.Rect(x: 0, y: 0, width: 1920, height: 1200))
        XCTAssertEqual(try r.u32(), 1) // enabled
        try? r.skip(4)
        XCTAssertEqual(try r.rect(), GPU.Rect(x: 0, y: 0, width: 0, height: 0))
        XCTAssertEqual(try r.u32(), 0)
    }

    func testConfigurationSpaceHasOneScanoutNoCapsets() {
        XCTAssertEqual(gpu.configurationSpace, [0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
    }

    func testFenceIsEchoed() {
        let bytes = gpu.handleControl(request(.getDisplayInfo, fence: 0x1234_5678_9ABC))
        var r = GPUReader(bytes)
        _ = try? r.u32()
        XCTAssertEqual(try r.u32(), 1)
        XCTAssertEqual(try r.u64(), 0x1234_5678_9ABC)
    }

    /// Full 2D path: backing split across two guest ranges that are not
    /// adjacent and break in the middle of a row.
    func testTransferSetScanoutFlushAndSnapshot() throws {
        let width: UInt32 = 64, height: UInt32 = 32
        let total = Int(width * height) * 4
        let first: UInt64 = ramBase + 0x1000, firstLength = 1000
        let second: UInt64 = ramBase + 0x8_0000
        fillGuest(first, count: firstLength) { UInt8(truncatingIfNeeded: $0 * 7) }
        fillGuest(second, count: total - firstLength) { UInt8(truncatingIfNeeded: ($0 + firstLength) * 7) }

        XCTAssertEqual(create(1, width: width, height: height), .okNoData)
        XCTAssertEqual(attach(1, [(first, UInt32(firstLength)), (second, UInt32(total - firstLength))]), .okNoData)
        XCTAssertEqual(transfer(1, width: width, height: height, offset: 0), .okNoData)
        XCTAssertEqual(setScanout(1, width: width, height: height), .okNoData)

        var flushed: [GPU.Rect] = []
        gpu.onFlush = { flushed.append($0) }
        XCTAssertEqual(send(request(.resourceFlush) { w in
            w.u32(0); w.u32(0); w.u32(width); w.u32(height); w.u32(1); w.u32(0)
        }), .okNoData)
        XCTAssertEqual(flushed, [GPU.Rect(x: 0, y: 0, width: width, height: height)])

        let frame = try XCTUnwrap(gpu.snapshot())
        XCTAssertEqual(frame.width, 64)
        XCTAssertEqual(frame.height, 32)
        XCTAssertEqual(frame.format, .b8g8r8x8)
        XCTAssertEqual(frame.bytes, (0..<total).map { UInt8(truncatingIfNeeded: $0 * 7) })
    }

    /// The driver sends offset = y * stride + x * 4 for a damaged rectangle.
    func testPartialTransferCopiesOnlyTheRectangle() throws {
        let width: UInt32 = 8, height: UInt32 = 4, stride = 32
        let base: UInt64 = ramBase + 0x2000
        fillGuest(base, count: stride * 4) { _ in 0xAB }
        XCTAssertEqual(create(2, width: width, height: height), .okNoData)
        XCTAssertEqual(attach(2, [(base, UInt32(stride * 4))]), .okNoData)
        XCTAssertEqual(transfer(2, x: 2, y: 1, width: 3, height: 2, offset: UInt64(1 * stride + 2 * 4)), .okNoData)
        XCTAssertEqual(setScanout(2, width: width, height: height), .okNoData)
        let frame = try XCTUnwrap(gpu.snapshot())
        for y in 0..<4 {
            for x in 0..<8 {
                let inside = (1...2).contains(y) && (2...4).contains(x)
                XCTAssertEqual(frame.bytes[y * stride + x * 4], inside ? 0xAB : 0, "pixel \(x),\(y)")
            }
        }
    }

    func testRejectsBadResourceIDs() {
        XCTAssertEqual(create(0, width: 4, height: 4), .errInvalidResourceID)
        XCTAssertEqual(create(5, width: 4, height: 4), .okNoData)
        XCTAssertEqual(create(5, width: 4, height: 4), .errInvalidResourceID)
        XCTAssertEqual(setScanout(9, width: 4, height: 4), .errInvalidResourceID)
        XCTAssertEqual(transfer(9, width: 1, height: 1, offset: 0), .errInvalidResourceID)
    }

    func testRejectsBadSizesAndFormats() {
        XCTAssertEqual(create(1, width: 0, height: 4), .errInvalidParameter)
        XCTAssertEqual(create(1, width: 16385, height: 4), .errInvalidParameter)
        XCTAssertEqual(send(request(.resourceCreate2D) { $0.u32(1); $0.u32(999); $0.u32(4); $0.u32(4) }), .errInvalidParameter)
        // 16384 × 16384 × 4 = 1 GiB, over the 256 MiB cap.
        XCTAssertEqual(create(1, width: 16384, height: 16384), .errOutOfMemory)
        XCTAssertEqual(gpu.hostBytesInUse, 0)
    }

    func testMemoryCapCountsAllResourcesAndUnrefReleases() {
        var limits = GPU.Limits()
        limits.maxResourceBytes = 1000
        gpu = GPU(memory: memory, displayWidth: 64, displayHeight: 64, limits: limits)
        XCTAssertEqual(create(1, width: 10, height: 20), .okNoData) // 800 bytes
        XCTAssertEqual(create(2, width: 10, height: 10), .errOutOfMemory)
        XCTAssertEqual(send(request(.resourceUnref) { $0.u32(1); $0.u32(0) }), .okNoData)
        XCTAssertEqual(create(2, width: 10, height: 10), .okNoData)
        XCTAssertEqual(gpu.hostBytesInUse, 400)
    }

    func testBackingOutsideGuestRAMIsRejected() {
        XCTAssertEqual(create(1, width: 4, height: 4), .okNoData)
        XCTAssertEqual(attach(1, [(0x1000, 64)]), .errInvalidParameter)
        XCTAssertEqual(attach(1, [(ramBase + (1 << 20) - 32, 64)]), .errInvalidParameter)
        XCTAssertEqual(attach(1, [(UInt64.max - 8, 64)]), .errInvalidParameter)
        XCTAssertEqual(attach(1, []), .errInvalidParameter)
        // Nothing was attached, so a transfer has no source.
        XCTAssertEqual(transfer(1, width: 4, height: 4, offset: 0), .errUnspecified)
    }

    func testRectanglesOutsideTheResourceAreRejected() {
        XCTAssertEqual(create(1, width: 8, height: 8), .okNoData)
        XCTAssertEqual(attach(1, [(ramBase, 256)]), .okNoData)
        XCTAssertEqual(transfer(1, x: 4, y: 0, width: 5, height: 1, offset: 0), .errInvalidParameter)
        XCTAssertEqual(transfer(1, x: UInt32.max, y: 0, width: 2, height: 1, offset: 0), .errInvalidParameter)
        XCTAssertEqual(setScanout(1, width: 9, height: 8), .errInvalidParameter)
    }

    /// A transfer that reaches past the end of the backing copies what exists
    /// and leaves the rest of the resource unchanged.
    func testTransferBeyondBackingIsClamped() throws {
        fillGuest(ramBase, count: 16) { _ in 0x11 }
        XCTAssertEqual(create(1, width: 4, height: 2), .okNoData)
        XCTAssertEqual(attach(1, [(ramBase, 16)]), .okNoData)
        XCTAssertEqual(transfer(1, width: 4, height: 2, offset: UInt64(Int.max)), .okNoData)
        XCTAssertEqual(transfer(1, width: 4, height: 2, offset: UInt64.max), .errInvalidParameter)
        XCTAssertEqual(transfer(1, width: 4, height: 2, offset: 0), .okNoData)
        XCTAssertEqual(setScanout(1, width: 4, height: 2), .okNoData)
        let frame = try XCTUnwrap(gpu.snapshot())
        XCTAssertEqual(Array(frame.bytes[0..<16]), [UInt8](repeating: 0x11, count: 16))
        XCTAssertEqual(Array(frame.bytes[16..<32]), [UInt8](repeating: 0, count: 16))
    }

    func testTruncatedAndUnknownRequests() {
        XCTAssertEqual(GPU.Response(rawValue: responseType(gpu.handleControl([1, 2, 3]))), .errUnspecified)
        XCTAssertEqual(send(request(.resourceCreate2D) { $0.u32(1) }), .errInvalidParameter)
        var w = GPUWriter()
        w.u32(0x0999); w.u32(0); w.u64(0); w.u32(0); w.u32(0)
        XCTAssertEqual(send(w.bytes), .errUnspecified)
        XCTAssertEqual(send(request(.getEDID)), .errUnspecified)
    }

    func testUnrefAndResetClearTheScanout() {
        XCTAssertEqual(create(1, width: 4, height: 4), .okNoData)
        XCTAssertEqual(setScanout(1, width: 4, height: 4), .okNoData)
        XCTAssertEqual(gpu.scanoutResourceID, 1)
        XCTAssertEqual(send(request(.resourceUnref) { $0.u32(1); $0.u32(0) }), .okNoData)
        XCTAssertNil(gpu.scanoutResourceID)
        XCTAssertNil(gpu.snapshot())

        XCTAssertEqual(create(2, width: 4, height: 4), .okNoData)
        XCTAssertEqual(setScanout(2, width: 4, height: 4), .okNoData)
        gpu.reset()
        XCTAssertNil(gpu.scanoutResourceID)
        XCTAssertEqual(gpu.resourceCount, 0)
        XCTAssertEqual(gpu.hostBytesInUse, 0)
    }

    func testRenderOnlyGPUHasNoScanouts() {
        gpu = GPU(memory: memory, displayWidth: 1920, displayHeight: 1200, scanoutCount: 0)
        XCTAssertEqual(gpu.configurationSpace[8], 0)
        var r = GPUReader(gpu.handleControl(request(.getDisplayInfo)))
        XCTAssertEqual(try r.u32(), GPU.Response.okDisplayInfo.rawValue)
        try? r.skip(20)
        XCTAssertEqual(try r.rect(), GPU.Rect(x: 0, y: 0, width: 0, height: 0))
        XCTAssertEqual(try r.u32(), 0)
        // Resources still work; scanouts do not exist.
        XCTAssertEqual(create(1, width: 4, height: 4), .okNoData)
        XCTAssertEqual(setScanout(1, width: 4, height: 4), .errInvalidScanoutID)
    }

    func testCursorQueue() {
        var w = GPUWriter()
        w.u32(GPU.Command.updateCursor.rawValue); w.u32(0); w.u64(0); w.u32(0); w.u32(0)
        w.u32(0); w.u32(100); w.u32(200); w.u32(0); w.u32(7); w.u32(1); w.u32(2); w.u32(0)
        var changes = 0
        gpu.onCursorChange = { changes += 1 }
        XCTAssertEqual(responseType(gpu.handleCursor(w.bytes)), GPU.Response.okNoData.rawValue)
        XCTAssertEqual(gpu.cursor, GPU.CursorState(resourceID: 7, x: 100, y: 200, hotX: 1, hotY: 2))
        XCTAssertEqual(changes, 1)
        XCTAssertNil(gpu.cursorImage(), "resource 7 does not exist")

        XCTAssertEqual(create(7, .b8g8r8a8, width: 64, height: 64), .okNoData)
        let image = gpu.cursorImage()
        XCTAssertEqual(image?.width, 64)
        XCTAssertEqual(image?.format, .b8g8r8a8)

        var move = GPUWriter()
        move.u32(GPU.Command.moveCursor.rawValue); move.u32(0); move.u64(0); move.u32(0); move.u32(0)
        move.u32(0); move.u32(5); move.u32(6); move.u32(0); move.u32(0); move.u32(0); move.u32(0); move.u32(0)
        _ = gpu.handleCursor(move.bytes)
        XCTAssertEqual(gpu.cursor, GPU.CursorState(resourceID: 7, x: 5, y: 6, hotX: 1, hotY: 2))
        XCTAssertEqual(changes, 2)
    }
}
