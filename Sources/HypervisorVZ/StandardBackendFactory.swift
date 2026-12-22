import Foundation
import HypervisorCore

/// The factory the app and CLI use. Virtualization.framework is the
/// production backend; the Hypervisor.framework backend is not implemented
/// and reports itself unavailable rather than pretending.
@MainActor
public struct StandardBackendFactory: VMBackendFactory {
    /// Experimental custom VirtIO devices added to VZ machines this factory
    /// makes. Never persisted: hvctl and the app enable them per run. (The
    /// GPU can also be turned on for one VM, in its configuration.)
    public var experimentalDevices: Set<ExperimentalVirtioDevice>
    /// When set, only VMs with one of these names get the experimental
    /// devices, so a real VM cannot pick them up by accident.
    public var experimentalVMNames: Set<String>?

    public init(experimentalDevices: Set<ExperimentalVirtioDevice> = [], experimentalVMNames: Set<String>? = nil) {
        self.experimentalDevices = experimentalDevices
        self.experimentalVMNames = experimentalVMNames
    }

    /// The devices enabled for this run that one VM gets.
    public func experimentalDevices(for configuration: VMConfiguration) -> Set<ExperimentalVirtioDevice> {
        if let names = experimentalVMNames, !names.contains(configuration.name) { return [] }
        return experimentalDevices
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

    public func makeBackend(for configuration: VMConfiguration) throws -> VMBackend {
        let kind = configuration.backend
        if case let .failure(error) = availability(of: kind) { throw error }
        #if canImport(Virtualization)
        return VZBackend(experimentalDevices: experimentalDevices(for: configuration))
        #else
        throw VMError.backendUnavailable(kind, reason: "Unsupported platform.")
        #endif
    }
}
