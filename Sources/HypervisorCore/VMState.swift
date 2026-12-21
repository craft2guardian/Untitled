import Foundation

/// Lifecycle state of a virtual machine as seen by HYPERVISOR.
public enum VMState: Sendable, Equatable, CustomStringConvertible {
    case stopped
    case starting
    case running
    case pausing
    case paused
    case resuming
    case stopping
    case saving
    case restoring
    case error(String)

    public var description: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: "Running"
        case .pausing: "Pausing"
        case .paused: "Paused"
        case .resuming: "Resuming"
        case .stopping: "Stopping"
        case .saving: "Saving"
        case .restoring: "Restoring"
        case let .error(message): "Error: \(message)"
        }
    }

    /// True while a transition is in flight; no other operation is accepted.
    public var isTransitioning: Bool {
        switch self {
        case .starting, .pausing, .resuming, .stopping, .saving, .restoring: true
        default: false
        }
    }

    /// True when the guest exists in memory (running, paused or transitioning between).
    public var isActive: Bool {
        switch self {
        case .stopped, .error: false
        default: true
        }
    }
}

/// User-visible lifecycle operations.
public enum VMOperation: String, Sendable, CaseIterable {
    case start
    case pause
    case resume
    /// Ask the guest to shut down (ACPI-style power button). The guest may ignore it.
    case requestStop
    /// Immediately terminate the guest. Unsaved guest data is lost.
    case forceStop
    case restart
    case saveState
    case restoreState
}

/// The lifecycle state machine. All backends and the manager go through this
/// so invalid operations (e.g. starting a running VM) are rejected uniformly.
public enum VMLifecycle {
    public static func canPerform(_ op: VMOperation, in state: VMState) -> Bool {
        switch (op, state) {
        case (.start, .stopped), (.start, .error): true
        case (.restoreState, .stopped), (.restoreState, .error): true
        case (.pause, .running): true
        case (.resume, .paused): true
        case (.requestStop, .running): true
        case (.forceStop, let s): s.isActive && s != .stopping
        case (.restart, .running), (.restart, .paused): true
        case (.saveState, .paused): true
        default: false
        }
    }

    /// The transitional state entered when `op` begins.
    public static func transitionalState(for op: VMOperation) -> VMState {
        switch op {
        case .start, .restart: .starting
        case .pause: .pausing
        case .resume: .resuming
        case .requestStop, .forceStop: .stopping
        case .saveState: .saving
        case .restoreState: .restoring
        }
    }

    public static func check(_ op: VMOperation, in state: VMState) throws {
        guard canPerform(op, in: state) else {
            throw VMError.invalidTransition(operation: op, state: state)
        }
    }
}
