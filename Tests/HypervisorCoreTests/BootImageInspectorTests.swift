import XCTest
@testable import HypervisorCore
@testable import HypervisorMonitoring

/// Builds minimal but structurally valid ISO 9660 images with an El Torito
/// EFI boot catalog, mirroring the layout of Fedora installer media.
enum SyntheticISO {
    static let sector = 2048

    /// A file in /EFI/BOOT: ISO 9660 name, optional Rock Ridge name, and the
    /// PE machine type to write into its header (nil = empty file).
    struct File {
        var isoName: String
        var rockRidgeName: String? = nil
        var machine: UInt16? = nil
    }

    static func directoryRecord(name: [UInt8], extent: UInt32, size: UInt32, isDirectory: Bool,
                                rockRidgeName: String? = nil) -> [UInt8] {
        let padding = name.count % 2 == 0 ? 1 : 0
        var su: [UInt8] = []
        if let rr = rockRidgeName { su = Array("NM".utf8) + [UInt8(5 + rr.utf8.count), 1, 0] + Array(rr.utf8) }
        var r = [UInt8](repeating: 0, count: 33 + name.count + padding + su.count)
        r[0] = UInt8(r.count)
        put32(&r, 2, extent); put32BE(&r, 6, extent)
        put32(&r, 10, size); put32BE(&r, 14, size)
        r[25] = isDirectory ? 0x02 : 0x00
        r[32] = UInt8(name.count)
        r.replaceSubrange(33..<(33 + name.count), with: name)
        r.replaceSubrange((33 + name.count + padding)..<r.count, with: su)
        return r
    }

    /// Minimal PE header: "MZ", e_lfanew = 0x40, "PE\0\0", machine.
    static func peStub(machine: UInt16) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x80)
        b[0] = 0x4D; b[1] = 0x5A; b[0x3C] = 0x40
        b.replaceSubrange(0x40..<0x44, with: [0x50, 0x45, 0, 0])
        b[0x44] = UInt8(machine & 0xFF); b[0x45] = UInt8(machine >> 8)
        return b
    }

    static func put32(_ a: inout [UInt8], _ i: Int, _ v: UInt32) {
        for k in 0..<4 { a[i + k] = UInt8((v >> (8 * UInt32(k))) & 0xFF) }
    }

    static func put32BE(_ a: inout [UInt8], _ i: Int, _ v: UInt32) {
        for k in 0..<4 { a[i + 3 - k] = UInt8((v >> (8 * UInt32(k))) & 0xFF) }
    }

    static func directory(_ selfExtent: UInt32, _ parent: UInt32, _ children: [[UInt8]]) -> [UInt8] {
        var d = directoryRecord(name: [0], extent: selfExtent, size: UInt32(sector), isDirectory: true)
        d += directoryRecord(name: [1], extent: parent, size: UInt32(sector), isDirectory: true)
        children.forEach { d += $0 }
        return d
    }

    static func make(loaders: [String], volume: String = "Fedora-KDE-Live-42") -> Data {
        make(files: loaders.map { File(isoName: $0) }, volume: volume)
    }

    static func make(files: [File], volume: String = "Fedora-KDE-Live-42") -> Data {
        var image = [UInt8](repeating: 0, count: sector * (24 + files.count))
        func write(_ bytes: [UInt8], sector s: Int, at offset: Int = 0) {
            image.replaceSubrange((s * sector + offset)..<(s * sector + offset + bytes.count), with: bytes)
        }
        let cd001 = Array("CD001".utf8)
        // 16: Primary volume descriptor
        write([1] + cd001 + [1], sector: 16)
        write(Array(volume.utf8) + [UInt8](repeating: 0x20, count: 32 - volume.utf8.count), sector: 16, at: 40)
        write(directoryRecord(name: [0], extent: 20, size: UInt32(sector), isDirectory: true), sector: 16, at: 156)
        // 17: El Torito boot record → catalog at sector 19
        write([0] + cd001 + [1] + Array("EL TORITO SPECIFICATION".utf8), sector: 17)
        var cat = [UInt8](repeating: 0, count: 4); put32(&cat, 0, 19)
        write(cat, sector: 17, at: 0x47)
        // 18: terminator
        write([255] + cd001 + [1], sector: 18)
        // 19: boot catalog — BIOS validation entry, then a final EFI section header
        write([0x01, 0x00], sector: 19)
        write([0x91, 0xEF, 0x01, 0x00], sector: 19, at: 64)
        // 20: /   21: /EFI   22: /EFI/BOOT
        write(directory(20, 20, [directoryRecord(name: Array("EFI".utf8), extent: 21, size: UInt32(sector), isDirectory: true)]), sector: 20)
        write(directory(21, 20, [directoryRecord(name: Array("BOOT".utf8), extent: 22, size: UInt32(sector), isDirectory: true)]), sector: 21)
        var records: [[UInt8]] = []
        for (i, file) in files.enumerated() {
            let extent = 23 + i
            var size: UInt32 = 0
            if let machine = file.machine {
                let stub = peStub(machine: machine)
                write(stub, sector: extent)
                size = UInt32(stub.count)
            }
            records.append(directoryRecord(name: Array("\(file.isoName);1".utf8), extent: UInt32(extent), size: size,
                                           isDirectory: false, rockRidgeName: file.rockRidgeName))
        }
        write(directory(22, 21, records), sector: 22)
        return Data(image)
    }
}

final class BootImageInspectorTests: XCTestCase {
    func inspect(_ data: Data) throws -> BootImageKind {
        try BootImageInspector.inspect(reader: DataReader(data: data))
    }

    func testARM64FedoraStyleISO() throws {
        guard case let .iso9660(info) = try inspect(SyntheticISO.make(loaders: ["BOOTAA64.EFI", "GRUBAA64.EFI", "MMAA64.EFI"])) else {
            return XCTFail("not detected as ISO")
        }
        XCTAssertEqual(info.volumeIdentifier, "Fedora-KDE-Live-42")
        XCTAssertTrue(info.hasEFIBootEntry)
        XCTAssertTrue(info.hasARM64EFILoader)
        XCTAssertEqual(info.architectureVerdict, .arm64)
    }

    /// Regression from the real Fedora 45 KDE aarch64 ISO: Rock Ridge holds the
    /// real names (BOOTAA64.EFI is mangled to BOOTAA640.EFI in ISO 9660), and
    /// a "bootx64.efi" ships that is really an ARM64 binary.
    func testFedora45StyleISOWithRockRidgeAndMisnamedLoader() throws {
        let iso = SyntheticISO.make(files: [
            .init(isoName: "BOOTAA640.EFI", rockRidgeName: "BOOTAA64.EFI", machine: EFILoader.arm64),
            .init(isoName: "BOOTAA641.EFI", rockRidgeName: "bootaa64.efi", machine: EFILoader.arm64),
            .init(isoName: "BOOTX64.EFI", rockRidgeName: "bootx64.efi", machine: EFILoader.arm64),
            .init(isoName: "GRUBAA64.EFI", rockRidgeName: "grubaa64.efi", machine: EFILoader.arm64),
        ], volume: "Fedora-KDE-Live-45")
        guard case let .iso9660(info) = try inspect(iso) else { return XCTFail("not detected as ISO") }
        XCTAssertEqual(info.architectureVerdict, .arm64)
        XCTAssertFalse(info.hasX86_64EFILoader, "bootx64.efi is an ARM64 binary")
        XCTAssertEqual(Set(info.efiLoaders.map(\.name)), ["BOOTAA64.EFI", "BOOTX64.EFI"])
    }

    func testX86LoaderJudgedByPEMachine() throws {
        let iso = SyntheticISO.make(files: [.init(isoName: "BOOTX64.EFI", machine: EFILoader.x86_64)])
        guard case let .iso9660(info) = try inspect(iso) else { return XCTFail("not detected as ISO") }
        XCTAssertEqual(info.architectureVerdict, .wrongArchitecture("x86_64"))
    }

    func testX86ISOIsRejected() throws {
        guard case let .iso9660(info) = try inspect(SyntheticISO.make(loaders: ["BOOTX64.EFI", "GRUBX64.EFI"])) else {
            return XCTFail("not detected as ISO")
        }
        XCTAssertEqual(info.architectureVerdict, .wrongArchitecture("x86_64"))
    }

    func testAssessmentFromFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hv-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let arm = dir.appendingPathComponent("arm.iso"), x86 = dir.appendingPathComponent("x86.iso")
        try SyntheticISO.make(loaders: ["BOOTAA64.EFI"]).write(to: arm)
        try SyntheticISO.make(loaders: ["BOOTX64.EFI"]).write(to: x86)
        XCTAssertTrue(BootImageInspector.assessInstallMedia(url: arm).usable)
        XCTAssertFalse(BootImageInspector.assessInstallMedia(url: x86).usable)
        XCTAssertFalse(BootImageInspector.assessInstallMedia(url: dir.appendingPathComponent("missing.iso")).usable)
    }

    func testKernelFormats() throws {
        var image = Data(count: 4096)
        image[0x38] = 0x41; image[0x39] = 0x52; image[0x3A] = 0x4D; image[0x3B] = 0x64 // "ARM\x64"
        XCTAssertEqual(try inspect(image), .arm64KernelImage)

        var zboot = Data(count: 4096)
        zboot.replaceSubrange(0..<2, with: Array("MZ".utf8))
        zboot.replaceSubrange(4..<8, with: Array("zimg".utf8))
        zboot.replaceSubrange(24..<28, with: Array("gzip".utf8))
        XCTAssertEqual(try inspect(zboot), .efiZBootKernel(compression: "gzip"))

        XCTAssertEqual(try inspect(Data([0x1F, 0x8B, 0x08, 0x00] + [UInt8](repeating: 0, count: 100))), .gzip)
        XCTAssertEqual(try inspect(Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0, 0])), .xz)
    }

    func testZBootPayloadLocation() throws {
        var file = Data(count: 1024)
        file.replaceSubrange(0..<2, with: Array("MZ".utf8))
        file.replaceSubrange(4..<8, with: Array("zimg".utf8))
        file.replaceSubrange(8..<16, with: [0x00, 0x02, 0, 0, 0x2C, 0x01, 0, 0]) // offset 512, size 300
        file.replaceSubrange(24..<28, with: Array("gzip".utf8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zboot-\(UUID().uuidString)")
        try file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let payload = try BootImageInspector.zbootPayload(url: url)
        XCTAssertEqual(payload.offset, 512)
        XCTAssertEqual(payload.size, 300)
        XCTAssertEqual(payload.compression, "gzip")

        file.replaceSubrange(12..<16, with: [0xFF, 0xFF, 0, 0]) // runs past end of file
        try file.write(to: url)
        XCTAssertThrowsError(try BootImageInspector.zbootPayload(url: url))
    }

    func testRawGPTDisk() throws {
        var disk = Data(count: 64 * 1024)
        disk.replaceSubrange(512..<520, with: Array("EFI PART".utf8))
        XCTAssertEqual(try inspect(disk), .rawGPTDisk)
    }

    func testUnknownAndTruncated() throws {
        XCTAssertEqual(try inspect(Data(count: 100)), .unknown)
        XCTAssertEqual(try inspect(Data()), .unknown)
    }
}

final class HostMetricsTests: XCTestCase {
    func testMeminfoParsing() throws {
        let text = """
        MemTotal:       16384000 kB
        MemFree:         8192000 kB
        Active:          4096000 kB
        Inactive:        2048000 kB
        Unevictable:        1000 kB
        SwapTotal:       1000000 kB
        SwapFree:         400000 kB
        """
        let s = try XCTUnwrap(HostMetrics.parseMeminfo(text))
        XCTAssertEqual(s.physicalBytes, 16_384_000 * 1024)
        XCTAssertEqual(s.freeBytes, 8_192_000 * 1024)
        XCTAssertEqual(s.swapUsedBytes, 600_000 * 1024)
        XCTAssertEqual(s.usedBytes, (16_384_000 - 8_192_000 - 2_048_000) * 1024)
    }

    func testLiveSampleIsPlausible() throws {
        let s = try XCTUnwrap(HostMetrics.sampleMemory())
        XCTAssertGreaterThan(s.physicalBytes, 0)
        XCTAssertLessThanOrEqual(s.freeBytes, s.physicalBytes)
    }
}
