import Foundation

/// Guest physical memory as a device model sees it. Backends implement it
/// (Virtualization.framework: `VZCustomVirtioDevice.guestMemoryMapping`);
/// tests use `BufferGuestMemory`.
public protocol GuestMemory: AnyObject {
    /// The host view of guest physical range `[address, address + length)`,
    /// or nil when the range is not entirely guest RAM.
    func span(at address: UInt64, length: Int) -> GuestMemorySpan?
}

/// A host pointer into guest RAM. `owner` keeps the mapping alive; the span
/// is invalid after the guest reboots or stops, so device models drop spans
/// on reset.
///
/// The guest can change this memory at any time. Device models must copy out
/// what they need once and never re-read a value they have validated.
public struct GuestMemorySpan {
    public let base: UnsafeMutableRawPointer
    public let length: Int
    public let owner: AnyObject?

    public init(base: UnsafeMutableRawPointer, length: Int, owner: AnyObject?) {
        self.base = base
        self.length = length
        self.owner = owner
    }
}

/// Guest memory backed by one host buffer, starting at a fixed guest physical
/// address. For tests and tools.
public final class BufferGuestMemory: GuestMemory {
    public let baseAddress: UInt64
    public let size: Int
    public let bytes: UnsafeMutableRawPointer

    public init(baseAddress: UInt64, size: Int) {
        self.baseAddress = baseAddress
        self.size = size
        bytes = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    }

    deinit { bytes.deallocate() }

    public func span(at address: UInt64, length: Int) -> GuestMemorySpan? {
        guard length >= 0, address >= baseAddress else { return nil }
        let offset = address - baseAddress
        guard offset <= UInt64(size), UInt64(length) <= UInt64(size) - offset else { return nil }
        return GuestMemorySpan(base: bytes + Int(offset), length: length, owner: self)
    }
}
