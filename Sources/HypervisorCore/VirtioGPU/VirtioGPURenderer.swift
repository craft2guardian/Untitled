import Foundation

/// Commands that go to the 3D renderer (stage 4 of Documentation/GPU.md):
/// capsets, contexts with a capset (CONTEXT_INIT), SUBMIT_3D and fences.
/// Blob commands that reach the renderer are in VirtioGPUBlob.swift.
extension VirtioGPU2D {
    func capsetInfo(_ r: inout GPUReader, header: GPUHeader) throws -> [UInt8] {
        let index = try r.u32()
        _ = try r.u32() // padding
        guard let renderer, Int(index) < renderer.capsets.count else {
            return response(.errInvalidParameter, to: header)
        }
        let capset = renderer.capsets[Int(index)]
        var w = GPUWriter()
        header.writeResponse(.okCapsetInfo, into: &w)
        w.u32(capset.id); w.u32(capset.maxVersion); w.u32(capset.maxSize); w.u32(0)
        return w.bytes
    }

    func capsetData(_ r: inout GPUReader, header: GPUHeader) throws -> [UInt8] {
        let id = try r.u32(), version = try r.u32()
        guard let renderer, let capset = renderer.capsets.first(where: { $0.id == id }),
              version <= capset.maxVersion, capset.maxSize <= Self.maxCapsetBytes,
              let data = renderer.capsetData(id: id, version: version), data.count <= Int(capset.maxSize) else {
            return response(.errInvalidParameter, to: header)
        }
        var w = GPUWriter()
        header.writeResponse(.okCapset, into: &w)
        // The driver sized its buffer for maxSize bytes.
        return w.bytes + data + [UInt8](repeating: 0, count: Int(capset.maxSize) - data.count)
    }

    func submit3D(_ r: inout GPUReader, header: GPUHeader) throws -> Response {
        let size = try r.u32()
        _ = try r.u32() // padding
        guard let renderer, let context = rendererContexts[header.contextID] else { return .errInvalidContextID }
        guard size % 4 == 0, size <= Self.maxSubmitBytes else { return .errInvalidParameter }
        // An empty submission only carries a fence.
        guard size > 0 else { return .okNoData }
        let commands = try r.bytes(Int(size))
        return renderer.submit(context: context, commands: commands) ? .okNoData : .errUnspecified
    }

    /// CTX_CREATE when a renderer is attached: `context_init` names the
    /// capset the context speaks.
    func createRendererContext(_ renderer: Renderer3D, id: UInt32, contextInit: UInt32,
                               nameLength: UInt32, _ r: inout GPUReader) throws -> Response {
        let capsetID = contextInit & 0xff
        guard contextInit & ~0xff == 0, renderer.capsets.contains(where: { $0.id == capsetID }) else {
            return .errInvalidParameter
        }
        let name = try r.bytes(Int(nameLength))
        repeat { nextRendererContext &+= 1 } while nextRendererContext == 0 || rendererContextOwners[nextRendererContext] != nil
        let rendererID = nextRendererContext
        guard renderer.createContext(id: rendererID, capsetID: capsetID, name: name) else { return .errUnspecified }
        rendererContexts[id] = rendererID
        rendererContextOwners[rendererID] = id
        return .okNoData
    }

    /// Sends `bytes`, or for a successful fenced command in a renderer
    /// context, holds them until the renderer signals the fence: the
    /// driver treats the reply as "everything before this fence is done".
    func deliver(_ bytes: [UInt8], header: GPUHeader, reply: @escaping ([UInt8]) -> Void) {
        guard let renderer, header.flags & GPUHeader.fenceFlag != 0, header.contextID != 0,
              let context = rendererContexts[header.contextID],
              bytes.count >= 4, bytes[1] == 0x11 // an OK_* response (0x11xx)
        else { return reply(bytes) }
        let ring = header.flags & Self.ringIndexFlag != 0 ? UInt32(header.ringIndex) : 0
        guard ring < Self.maxRings else { return reply(response(.errInvalidParameter, to: header)) }
        pendingFences.append(FenceWait(context: header.contextID, ring: ring, fenceID: header.fenceID) { reply(bytes) })
        if !renderer.createFence(context: context, ring: ring, fenceID: header.fenceID) {
            onBlobEvent?("fence \(header.fenceID) on context \(header.contextID) ring \(ring) was refused")
            completeFences(context: header.contextID) { $0.fenceID == header.fenceID && $0.ring == ring }
        }
    }

    /// The renderer finished `fenceID` (and everything before it) on a ring.
    func contextFenceSignaled(rendererContext: UInt32, ring: UInt32, fenceID: UInt64) {
        guard let context = rendererContextOwners[rendererContext] else { return }
        completeFences(context: context) { $0.ring == ring && $0.fenceID <= fenceID }
    }

    /// Sends the held replies of `context` that match, in the order they came.
    func completeFences(context: UInt32, where matches: (FenceWait) -> Bool = { _ in true }) {
        var ready: [FenceWait] = []
        pendingFences.removeAll { wait in
            guard wait.context == context, matches(wait) else { return false }
            ready.append(wait)
            return true
        }
        for wait in ready { wait.send() }
    }

    public var pendingFenceCount: Int { pendingFences.count }
    public var rendererContextCount: Int { rendererContexts.count }
}
