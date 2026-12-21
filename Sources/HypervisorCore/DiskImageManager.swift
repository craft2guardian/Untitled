import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Space used by a disk image: logical capacity versus blocks actually allocated.
public struct DiskUsage: Sendable, Equatable {
    public var capacityBytes: UInt64
    public var allocatedBytes: UInt64
}

/// Creates and inspects raw disk images.
///
/// Format decision: Virtualization.framework attaches raw images (and, on
/// recent macOS, ASIF images created by Apple's tools). A raw file extended
/// with ftruncate(2) is sparse on APFS: it reads back as zeros and consumes
/// host storage only as the guest writes. That gives the "dynamically
/// expanding" disk the specification asks for with no format translation in
/// the I/O path.
public enum DiskImageManager {
    /// Create a new sparse raw image. Never overwrites: fails if the file exists.
    public static func createSparseImage(at url: URL, capacityBytes: UInt64) throws {
        guard capacityBytes > 0, capacityBytes % 512 == 0 else {
            throw VMError.diskImage("Capacity must be a positive multiple of 512 bytes.")
        }
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        if fd < 0 {
            let code = errno
            if code == EEXIST { throw VMError.alreadyExists(path: url.path) }
            throw VMError.diskImage("open(\(url.path)) failed: \(String(cString: strerror(code)))")
        }
        defer { close(fd) }
        if ftruncate(fd, off_t(capacityBytes)) != 0 {
            let message = String(cString: strerror(errno))
            unlink(url.path) // we created it above, so removing it is safe
            throw VMError.diskImage("Could not size image to \(ByteSize.format(capacityBytes)): \(message)")
        }
    }

    /// Grow an image. Shrinking is refused: it would destroy guest data.
    /// The guest must still grow its partition and file system itself.
    public static func grow(at url: URL, to newCapacityBytes: UInt64) throws {
        let usage = try self.usage(at: url)
        guard newCapacityBytes >= usage.capacityBytes else {
            throw VMError.diskImage("Shrinking disk images is not supported.")
        }
        guard newCapacityBytes % 512 == 0 else {
            throw VMError.diskImage("Capacity must be a multiple of 512 bytes.")
        }
        if newCapacityBytes == usage.capacityBytes { return }
        guard truncate(url.path, off_t(newCapacityBytes)) == 0 else {
            throw VMError.diskImage("Could not grow image: \(String(cString: strerror(errno)))")
        }
    }

    public static func usage(at url: URL) throws -> DiskUsage {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            if errno == ENOENT { throw VMError.notFound(path: url.path) }
            throw VMError.diskImage("stat(\(url.path)) failed: \(String(cString: strerror(errno)))")
        }
        // st_blocks is always in 512-byte units, regardless of the file system block size.
        return DiskUsage(capacityBytes: UInt64(st.st_size), allocatedBytes: UInt64(st.st_blocks) * 512)
    }
}
