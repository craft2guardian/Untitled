import Foundation
import HypervisorCore

/// The factory the app and CLI use. Virtualization.framework is the
/// production backend; the Hypervisor.framework backend is not implemented
/// and reports itself unavailable rather than pretending.
@MainActor
public struct StandardBackendFactory: VMBackendFactory {
    /// Experimental custom VirtIO devices added to every VZ machine this
    /// factory makes. Not persisted; hvctl enables them per run.
    public var experimentalDevices: Set<ExperimentalVirtioDevice>

    public init(experimentalDevices: Set<ExperimentalVirtioDevice> = []) {
        self.experimentalDevices = experimentalDevices
    }

    public func availability(of kind: BackendKind) -> Result<Void, VMError> {
        switch kind {
        case .virtualization:
            #if canImport(Virtualization)
            return VZBackend.isSupported
                ? .success(())
                : .failure(.backendUnavailable(.virtualization, reason: "VZVirtualMachine.isSupported is false. Causes: the binary lacks the com.apple.security.virtualization entitlement (sign with scripts/build.sh), it runs under Rosetta, or macOS itself runs in a VM without nested virtualisation."))
            #else
            return .failure(.backendUnavailable(.virtualization, reason: "Virtualization.framework is only available on macOS."))
            #endif
        case .hypervisor:
            return .failure(.backendUnavailable(.hypervisor, reason: "Not implemented yet. See Documentation/BACKENDS.md."))
        }
    }

    public func limits(for kind: BackendKind) -> HostLimits {
        #if canImport(Virtualization)
        if kind == .virtualization { return VZBackend.frameworkLimits }
        #endif
        return .currentHost
    }

    public func makeBackend(kind: BackendKind) throws -> VMBackend {
        if case let .failure(error) = availability(of: kind) { throw error }
        #if canImport(Virtualization)
        return VZBackend(experimentalDevices: experimentalDevices)
        #else
        throw VMError.backendUnavailable(kind, reason: "Unsupported platform.")
        #endif
    }
}
