import Foundation

/// What a boot image file turned out to be, determined by reading its bytes
/// rather than trusting the file name.
public enum BootImageKind: Sendable, Equatable {
    /// ISO 9660 optical image (Fedora installer / live media).
    case iso9660(ISOInfo)
    /// Raw disk image with a GPT (e.g. Fedora's `*.aarch64.raw.xz` once decompressed).
    case rawGPTDisk
    /// Uncompressed ARM64 Linux kernel `Image` — usable with direct kernel boot.
    case arm64KernelImage
    /// EFI "zboot" compressed kernel. Not usable with direct kernel boot; boot via EFI.
    case efiZBootKernel(compression: String)
    /// gzip data (e.g. a gzip-compressed `Image`). Decompress before direct boot.
    case gzip
    /// xz data (e.g. `*.raw.xz`). Decompress before use.
    case xz
    case unknown
}

public struct ISOInfo: Sendable, Equatable {
    public var volumeIdentifier: String
    /// El Torito boot catalog has an EFI (platform 0xEF) entry.
    public var hasEFIBootEntry: Bool
    /// `/EFI/BOOT/BOOTAA64.EFI` exists in the ISO 9660 tree.
    public var hasARM64EFILoader: Bool
    /// `/EFI/BOOT/BOOTX64.EFI` exists in the ISO 9660 tree.
    public var hasX86_64EFILoader: Bool

    public var architectureVerdict: ArchitectureVerdict {
        if hasARM64EFILoader { return .arm64 }
        if hasX86_64EFILoader { return .wrongArchitecture("x86_64") }
        return .undetermined
    }
}

public enum ArchitectureVerdict: Sendable, Equatable {
    case arm64
    case wrongArchitecture(String)
    case undetermined
}

/// Result of checking a file selected as installation media.
public struct InstallMediaAssessment: Sendable, Equatable {
    public var kind: BootImageKind
    public var usable: Bool
    public var messages: [String]
}

public enum BootImageInspector {
    static let sectorSize = 2048

    public static func inspect(url: URL) throws -> BootImageKind {
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            throw VMError.notFound(path: url.path)
        }
        defer { try? handle.close() }
        return try inspect(reader: FileReader(handle: handle))
    }

    /// Assess a file for use as EFI installation media in a VM.
    public static func assessInstallMedia(url: URL) -> InstallMediaAssessment {
        let kind: BootImageKind
        do { kind = try inspect(url: url) } catch {
            return InstallMediaAssessment(kind: .unknown, usable: false, messages: [error.localizedDescription])
        }
        switch kind {
        case let .iso9660(info):
            var messages = ["ISO 9660 image, volume \"\(info.volumeIdentifier)\"."]
            switch info.architectureVerdict {
            case .arm64:
                messages.append("Contains an AArch64 UEFI loader (EFI/BOOT/BOOTAA64.EFI).")
                return InstallMediaAssessment(kind: kind, usable: true, messages: messages)
            case let .wrongArchitecture(arch):
                messages.append("This is \(arch) media. Download the aarch64 image instead; x86 guests cannot run on Apple Silicon with hardware virtualisation.")
                return InstallMediaAssessment(kind: kind, usable: false, messages: messages)
            case .undetermined:
                messages.append(info.hasEFIBootEntry
                    ? "Has an EFI boot entry but no EFI/BOOT/BOOTAA64.EFI in the ISO 9660 tree; it may still boot."
                    : "No UEFI boot loader found. The VM firmware is UEFI-only, so this image will probably not boot.")
                return InstallMediaAssessment(kind: kind, usable: info.hasEFIBootEntry, messages: messages)
            }
        case .rawGPTDisk:
            return InstallMediaAssessment(kind: kind, usable: true, messages: [
                "Raw GPT disk image. It can be attached as removable media, or copied to become the VM's disk.",
            ])
        case .xz, .gzip:
            return InstallMediaAssessment(kind: kind, usable: false, messages: [
                "Compressed file. Decompress it first (e.g. `xz -d` / `gunzip`).",
            ])
        case .arm64KernelImage, .efiZBootKernel:
            return InstallMediaAssessment(kind: kind, usable: false, messages: [
                "This is a Linux kernel, not installation media. Use direct kernel boot instead.",
            ])
        case .unknown:
            return InstallMediaAssessment(kind: kind, usable: false, messages: ["Unrecognised file format."])
        }
    }

    /// Location of the compressed kernel inside an EFI zboot image: payload
    /// offset and size are little-endian u32 at bytes 8 and 12 of the header.
    public static func zbootPayload(url: URL) throws -> (offset: UInt64, size: UInt64, compression: String) {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { throw VMError.notFound(path: url.path) }
        defer { try? handle.close() }
        let reader = FileReader(handle: handle)
        guard case let .efiZBootKernel(compression) = try inspect(reader: reader) else {
            throw VMError.imageInspection("\(url.lastPathComponent) is not an EFI zboot kernel.")
        }
        let head = try reader.read(offset: 0, count: 16)
        let offset = UInt64(head.uint32LE(at: 8)), size = UInt64(head.uint32LE(at: 12))
        let fileSize = try handle.seekToEnd()
        guard size > 0, offset + size <= fileSize else {
            throw VMError.imageInspection("zboot header points outside the file.")
        }
        return (offset, size, compression)
    }

    // MARK: - Detection

    static func inspect(reader: some ByteReader) throws -> BootImageKind {
        let head = try reader.read(offset: 0, count: 4096)
        if head.count >= 6, head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if head.count >= 2, head[0] == 0x1F, head[1] == 0x8B { return .gzip }

        // EFI zboot: PE/COFF "MZ" header with "zimg" at offset 4 and the
        // compression algorithm name at offset 24 (linux/drivers/firmware/efi/libstub/zboot-header.S).
        if head.count >= 32, head[0] == 0x4D, head[1] == 0x5A, Array(head[4..<8]) == Array("zimg".utf8) {
            let name = String(decoding: head[24..<32].prefix { $0 != 0 }, as: UTF8.self)
            return .efiZBootKernel(compression: name.isEmpty ? "unknown" : name)
        }
        // ARM64 Image header: magic "ARM\x64" at offset 0x38 (Documentation/arch/arm64/booting.rst).
        if head.count >= 0x3C, Array(head[0x38..<0x3C]) == [0x41, 0x52, 0x4D, 0x64] {
            return .arm64KernelImage
        }

        if let info = try inspectISO(reader: reader) { return .iso9660(info) }

        // GPT header signature at LBA 1 (512-byte sectors).
        if head.count >= 520, Array(head[512..<520]) == Array("EFI PART".utf8) { return .rawGPTDisk }
        return .unknown
    }

    // MARK: - ISO 9660 / El Torito

    static func inspectISO(reader: some ByteReader) throws -> ISOInfo? {
        var primary: Data?
        var bootCatalogSector: UInt32?
        // Volume descriptors start at sector 16 and end with a type-255 terminator.
        for sector in 16..<64 {
            let d = try reader.read(offset: UInt64(sector * sectorSize), count: sectorSize)
            guard d.count == sectorSize, Array(d[1..<6]) == Array("CD001".utf8) else {
                return primary == nil ? nil : makeInfo(primary!, bootCatalogSector, reader)
            }
            switch d[0] {
            case 0: // boot record
                let systemID = String(decoding: d[7..<39], as: UTF8.self)
                if systemID.hasPrefix("EL TORITO SPECIFICATION") {
                    bootCatalogSector = d.uint32LE(at: 0x47)
                }
            case 1: primary = d
            case 255: return primary.flatMap { makeInfo($0, bootCatalogSector, reader) }
            default: break
            }
        }
        return primary.flatMap { makeInfo($0, bootCatalogSector, reader) }
    }

    private static func makeInfo(_ pvd: Data, _ catalog: UInt32?, _ reader: some ByteReader) -> ISOInfo {
        let volumeID = String(decoding: pvd[40..<72], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let hasEFI = (catalog.flatMap { try? catalogHasEFIEntry(sector: $0, reader: reader) }) ?? false
        let root = pvd.subdata(in: 156..<190) // root directory record
        let bootDir = try? findDirectory(path: ["EFI", "BOOT"], fromRecord: root, reader: reader)
        let names = bootDir.flatMap { try? listDirectory(record: $0, reader: reader).map(\.name) } ?? []
        return ISOInfo(volumeIdentifier: volumeID,
                       hasEFIBootEntry: hasEFI,
                       hasARM64EFILoader: names.contains("BOOTAA64.EFI"),
                       hasX86_64EFILoader: names.contains("BOOTX64.EFI"))
    }

    private static func catalogHasEFIEntry(sector: UInt32, reader: some ByteReader) throws -> Bool {
        let cat = try reader.read(offset: UInt64(sector) * UInt64(sectorSize), count: sectorSize)
        guard cat.count == sectorSize, cat[0] == 0x01 else { return false } // validation entry
        if cat[1] == 0xEF { return true }
        // Section headers (0x90 / 0x91) follow the initial entry at offset 32.
        var offset = 64
        while offset + 32 <= cat.count {
            let header = cat[offset]
            guard header == 0x90 || header == 0x91 else { break }
            if cat[offset + 1] == 0xEF { return true }
            let entries = Int(cat.uint16LE(at: offset + 2))
            offset += 32 * (1 + entries)
            if header == 0x91 { break } // final section
        }
        return false
    }

    struct DirectoryEntry {
        var name: String
        var isDirectory: Bool
        var record: Data
    }

    private static func findDirectory(path: [String], fromRecord record: Data, reader: some ByteReader) throws -> Data? {
        var current = record
        for component in path {
            guard let next = try listDirectory(record: current, reader: reader)
                .first(where: { $0.isDirectory && $0.name == component }) else { return nil }
            current = next.record
        }
        return current
    }

    static func listDirectory(record: Data, reader: some ByteReader) throws -> [DirectoryEntry] {
        let extent = UInt64(record.uint32LE(at: 2)) * UInt64(sectorSize)
        let size = Int(min(record.uint32LE(at: 10), 4 * 1024 * 1024)) // sanity cap
        let data = try reader.read(offset: extent, count: size)
        var entries: [DirectoryEntry] = []
        var offset = 0
        while offset < data.count {
            let length = Int(data[offset])
            if length == 0 {
                // Records never span sectors; skip to the next sector boundary.
                let next = (offset / sectorSize + 1) * sectorSize
                if next >= data.count { break }
                offset = next
                continue
            }
            guard offset + length <= data.count, length >= 34 else { break }
            let rec = data.subdata(in: offset..<(offset + length))
            let nameLength = Int(rec[32])
            if 33 + nameLength <= rec.count {
                let raw = rec.subdata(in: 33..<(33 + nameLength))
                if !(nameLength == 1 && (raw[raw.startIndex] == 0 || raw[raw.startIndex] == 1)) { // skip . and ..
                    var name = String(decoding: raw, as: UTF8.self).uppercased()
                    if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
                    if name.hasSuffix(".") { name.removeLast() }
                    entries.append(DirectoryEntry(name: name, isDirectory: rec[25] & 0x02 != 0, record: rec))
                }
            }
            offset += length
        }
        return entries
    }
}

// MARK: - Byte access

protocol ByteReader {
    func read(offset: UInt64, count: Int) throws -> Data
}

struct FileReader: ByteReader {
    let handle: FileHandle
    func read(offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}

struct DataReader: ByteReader {
    let data: Data
    func read(offset: UInt64, count: Int) throws -> Data {
        guard offset < UInt64(data.count) else { return Data() }
        let start = Int(offset)
        return data.subdata(in: start..<min(start + count, data.count))
    }
}

extension Data {
    func uint16LE(at i: Int) -> UInt16 {
        let b = startIndex + i
        return UInt16(self[b]) | UInt16(self[b + 1]) << 8
    }

    func uint32LE(at i: Int) -> UInt32 {
        let b = startIndex + i
        return UInt32(self[b]) | UInt32(self[b + 1]) << 8 | UInt32(self[b + 2]) << 16 | UInt32(self[b + 3]) << 24
    }
}
