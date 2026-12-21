import Foundation

/// What a backend can actually do. The UI enables controls from this rather
/// than assuming; unsupported operations throw `capabilityUnavailable`.
public struct BackendCapabilities: Sendable, Equatable {
    public var canRun: Bool
    public var efiBoot: Bool
    public var directKernelBoot: Bool
    public var graphicalDisplay: Bool
    public var automaticDisplayResize: Bool
    public var serialConsole: Bool
    public var natNetworking: Bool
    public var pauseResume: Bool
    public var gracefulStop: Bool
    /// Save/restore of a paused machine's full state to a file (macOS 14+ in VZ).
    /// This is not a disk snapshot: disk contents are not versioned.
    public var saveRestoreState: Bool
    /// Copy-on-write disk snapshots. Not offered by Virtualization.framework.
    public var diskSnapshots: Bool
    public var gpuAcceleration: Bool
    public var clipboardSharing: Bool
    public var audioOutput: Bool
    /// Free-form notes for the UI ("why is this disabled?").
    public var notes: [String]

    public init(canRun: Bool = false, efiBoot: Bool = false, directKernelBoot: Bool = false,
                graphicalDisplay: Bool = false, automaticDisplayResize: Bool = false,
                serialConsole: Bool = false, natNetworking: Bool = false, pauseResume: Bool = false,
                gracefulStop: Bool = false, saveRestoreState: Bool = false, diskSnapshots: Bool = false,
                gpuAcceleration: Bool = false, clipboardSharing: Bool = false, audioOutput: Bool = false,
                notes: [String] = []) {
        self.canRun = canRun
        self.efiBoot = efiBoot
        self.directKernelBoot = directKernelBoot
        self.graphicalDisplay = graphicalDisplay
        self.automaticDisplayResize = automaticDisplayResize
        self.serialConsole = serialConsole
        self.natNetworking = natNetworking
        self.pauseResume = pauseResume
        self.gracefulStop = gracefulStop
        self.saveRestoreState = saveRestoreState
        self.diskSnapshots = diskSnapshots
        self.gpuAcceleration = gpuAcceleration
        self.clipboardSharing = clipboardSharing
        self.audioOutput = audioOutput
        self.notes = notes
    }

    public static let none = BackendCapabilities()

    public func supports(_ op: VMOperation) -> Bool {
        switch op {
        case .start, .forceStop, .restart: canRun
        case .pause, .resume: canRun && pauseResume
        case .requestStop: canRun && gracefulStop
        case .saveState, .restoreState: canRun && saveRestoreState
        }
    }
}

/// Asynchronous notifications from a running backend.
public enum VMEvent: Sendable {
    case stateChanged(VMState)
    /// Bytes written by the guest to its serial console.
    case consoleOutput(Data)
    /// The guest powered itself off.
    case guestStopped
    /// The VM stopped because of an error.
    case stoppedWithError(String)
    case networkDisconnected(String)
}

/// Where a backend may keep per-VM files (NVRAM, machine identifier, logs).
public struct VMBundleContext: Sendable {
    public var bundleURL: URL
    public init(bundleURL: URL) { self.bundleURL = bundleURL }

    public func url(for file: VMBundleFile) -> URL { bundleURL.appendingPathComponent(file.rawValue) }
    public func diskURL(_ disk: DiskConfiguration) -> URL { bundleURL.appendingPathComponent(disk.fileName) }
}

public enum VMBundleFile: String, Sendable {
    case configuration = "config.json"
    case efiVariableStore = "efi-vars.fd"
    case machineIdentifier = "machine-identifier.bin"
    case consoleLog = "console.log"
    case savedState = "state.vzvmsave"
}

/// A virtualisation implementation. One instance drives one VM.
///
/// Isolation: all calls happen on the main actor. Virtualization.framework
/// requires a VM to be driven from the queue it was created on; using the main
/// queue keeps that invariant without locks. Work that is actually heavy runs
/// inside the framework's own XPC process, not on our main thread.
@MainActor
public protocol VMBackend: AnyObject {
    var kind: BackendKind { get }
    var capabilities: BackendCapabilities { get }
    var state: VMState { get }
    /// Backend-specific limits used for validation (vCPU, memory ranges).
    var limits: HostLimits { get }
    /// Event stream. A backend yields to it for its whole lifetime. It has a
    /// single consumer, the owning `VMSession`; everyone else uses
    /// `VMSession.subscribe()`. Backends must not drop events.
    var events: AsyncStream<VMEvent> { get }

    /// Build and validate the backend's machine description. Must be called
    /// (successfully) before `start`. Re-callable while stopped to apply changes.
    func prepare(configuration: VMConfiguration, bundle: VMBundleContext) throws

    func start() async throws
    func pause() async throws
    func resume() async throws
    /// Ask the guest to power off. Returns once the request is delivered, not
    /// when the guest has stopped; watch `events` for `.guestStopped`.
    func requestStop() throws
    /// Terminate immediately.
    func forceStop() async throws

    /// Save the full machine state of a paused VM.
    func saveState(to url: URL) async throws
    /// Restore a saved state into a stopped VM; the VM ends paused.
    func restoreState(from url: URL) async throws

    /// Write bytes to the guest serial console.
    func sendConsoleInput(_ data: Data)
}

public extension VMBackend {
    func saveState(to url: URL) async throws { throw VMError.capabilityUnavailable("save machine state") }
    func restoreState(from url: URL) async throws { throw VMError.capabilityUnavailable("restore machine state") }
    func sendConsoleInput(_ data: Data) {}
}

#if canImport(AppKit)
import AppKit

/// Backends that can render the guest's framebuffer into an AppKit view.
/// The UI only sees this protocol, never the framework types.
@MainActor
public protocol VMDisplayProviding: VMBackend {
    func makeDisplayView() -> NSView
}
#endif

/// Creates backend instances. The app injects the real factory; tests inject mocks.
@MainActor
public protocol VMBackendFactory {
    func availability(of kind: BackendKind) -> Result<Void, VMError>
    /// Validation limits for a backend, without instantiating it.
    func limits(for kind: BackendKind) -> HostLimits
    /// A backend for `configuration.backend`. The configuration lets a
    /// factory vary devices per VM (for example experimental ones).
    func makeBackend(for configuration: VMConfiguration) throws -> VMBackend
}
