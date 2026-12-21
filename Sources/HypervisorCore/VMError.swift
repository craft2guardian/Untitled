import Foundation

/// Structured errors surfaced to the UI and CLI.
public enum VMError: Error, Sendable, Equatable, LocalizedError {
    case invalidConfiguration([ValidationIssue])
    case invalidTransition(operation: VMOperation, state: VMState)
    case backendUnavailable(BackendKind, reason: String)
    case capabilityUnavailable(String)
    case notPrepared
    case alreadyExists(path: String)
    case notFound(path: String)
    case diskImage(String)
    case imageInspection(String)
    case persistence(String)
    case backend(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(issues):
            "Invalid configuration:\n" + issues.map { "• \($0.message)" }.joined(separator: "\n")
        case let .invalidTransition(op, state):
            "Cannot \(op.rawValue) while the VM is \(state.description.lowercased())."
        case let .backendUnavailable(kind, reason):
            "\(kind.displayName) is unavailable: \(reason)"
        case let .capabilityUnavailable(what):
            "Not supported by this backend: \(what)"
        case .notPrepared:
            "The virtual machine has not been prepared."
        case let .alreadyExists(path):
            "Refusing to overwrite existing item at \(path)."
        case let .notFound(path):
            "Not found: \(path)"
        case let .diskImage(m): "Disk image error: \(m)"
        case let .imageInspection(m): "Image inspection error: \(m)"
        case let .persistence(m): "Could not save VM data: \(m)"
        case let .backend(m): m
        }
    }
}
