#if canImport(Virtualization)
import AppKit
import Foundation
@preconcurrency import Virtualization
import HypervisorCore

/// Production backend on Apple's Virtualization.framework.
///
/// Every `VZVirtualMachine` is created on, and driven from, the main queue
/// (the framework's default). The guest itself runs in Apple's
/// `com.apple.Virtualization.VirtualMachine` XPC process, so main-queue use
/// does not put guest execution on the UI thread.
@MainActor
public final class VZBackend: NSObject, VMBackend, VMDisplayProviding {
    public let kind = BackendKind.virtualization
    public let events: AsyncStream<VMEvent>
    public private(set) var state: VMState = .stopped {
        didSet { if oldValue != state { continuation.yield(.stateChanged(state)) } }
    }

    private let continuation: AsyncStream<VMEvent>.Continuation
    private var machine: VZVirtualMachine?
    private var configuration: VMConfiguration?
    private var serialInput: Pipe?
    private var serialOutput: Pipe?
    private var stateObservation: NSKeyValueObservation?
    private var lastStopError: String?
    private var saveRestoreSupported = false
    private let displayViews = NSHashTable<VZVirtualMachineView>.weakObjects()
    /// Our virtio-gpu's frame views (GPUFrameView, macOS 27), one per display view.
    private let gpuOverlays = NSHashTable<NSView>.weakObjects()
    /// Devices enabled for this run, whatever the VM's configuration says.
    private let launchDevices: Set<ExperimentalVirtioDevice>
    /// What the prepared machine has.
    private var experimentalDevices: Set<ExperimentalVirtioDevice> = []
    /// The machine has left the stopped state since it was prepared.
    private var machineRan = false
    private var probes: [AnyObject] = []
    /// What each experimental custom device saw (empty unless enabled).
    public private(set) var probeLogs: [CustomVirtioProbeLog] = []

    public init(experimentalDevices: Set<ExperimentalVirtioDevice> = []) {
        launchDevices = experimentalDevices
        (events, continuation) = AsyncStream.makeStream(of: VMEvent.self, bufferingPolicy: .unbounded)
        super.init()
    }

    public static var isSupported: Bool { VZVirtualMachine.isSupported }

    public var limits: HostLimits { Self.frameworkLimits }

    public static var frameworkLimits: HostLimits {
        HostLimits(hostCPUCount: ProcessInfo.processInfo.activeProcessorCount,
                   hostPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                   minimumCPUCount: VZVirtualMachineConfiguration.minimumAllowedCPUCount,
                   maximumCPUCount: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                   minimumMemoryBytes: VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                   maximumMemoryBytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    }

    public var capabilities: BackendCapabilities {
        BackendCapabilities(
            canRun: Self.isSupported,
            efiBoot: true,
            directKernelBoot: true,
            graphicalDisplay: true,
            automaticDisplayResize: true,
            serialConsole: true,
            natNetworking: true,
            pauseResume: true,
            gracefulStop: true,
            saveRestoreState: saveRestoreSupported,
            diskSnapshots: false,
            gpuAcceleration: experimentalDevices.contains(.gpuVenus),
            clipboardSharing: true,
            audioOutput: true,
            notes: [
                graphicsNote,
                "Snapshots: whole-machine save/restore of a paused VM only; disk contents are not versioned.",
            ])
    }

    private var graphicsNote: String {
        guard experimentalDevices.contains(.gpuVenus) else {
            return "Graphics: 2D VirtIO GPU. The SDK exposes no 3D acceleration for Linux guests, so KDE Plasma renders with Mesa llvmpipe on the guest CPUs."
        }
        let used = probeLogs.first { $0.device == .gpuVenus }?.count("renderer contexts created") ?? 0
        return "Graphics: 2D VirtIO GPU for the display, plus our experimental 3D GPU. "
            + (used == 0
               ? "The guest has not used the 3D GPU in this run. It needs a one-time setup in the guest."
               : "Guest programs have opened the 3D GPU \(used) time\(used == 1 ? "" : "s") in this run.")
    }

    // MARK: Preparation

    public func prepare(configuration: VMConfiguration, bundle: VMBundleContext) throws {
        guard !state.isActive else { throw VMError.invalidTransition(operation: .start, state: state) }
        guard Self.isSupported else {
            throw VMError.backendUnavailable(.virtualization, reason: "VZVirtualMachine.isSupported is false. Causes: the binary lacks the com.apple.security.virtualization entitlement (sign with scripts/build.sh), it runs under Rosetta, or macOS itself runs in a VM without nested virtualisation.")
        }
        // The previous machine's GPU must let go of the renderer first: there
        // is one per process.
        retireDevices()
        let devices = ExperimentalVirtioDevice.devices(atLaunch: launchDevices, for: configuration)
        let output = try VZMachineBuilder.build(configuration, bundle: bundle, experimental: devices)
        experimentalDevices = devices
        // What a guest has in the 3D GPU cannot be saved.
        saveRestoreSupported = !devices.contains(.gpuVenus)
            && (try? output.configuration.validateSaveRestoreSupport()) != nil

        tearDownSerial()
        let vm = VZVirtualMachine(configuration: output.configuration) // main queue
        vm.delegate = self
        stateObservation = vm.observe(\.state, options: [.new]) { [weak self] _, _ in
            // Do not assume which thread KVO arrives on: hop before touching
            // main-actor state or reading VM properties (which must be read on
            // the VM's queue, the main queue).
            guard let backend = self else { return }
            Self.onMain { backend.syncMachineState() }
        }
        machine = vm
        machineRan = false
        probes = output.probes
        probeLogs = output.probeLogs
        self.configuration = configuration
        serialInput = output.serialInput
        serialOutput = output.serialOutput
        startSerialReader()
        lastStopError = nil
        state = .stopped
        for view in displayViews.allObjects { view.virtualMachine = vm }
        attachGPUOverlays()
    }

    // MARK: Lifecycle

    public func start() async throws {
        let vm = try requireMachine()
        try VMLifecycle.check(.start, in: state)
        guard vm.canStart else {
            retireDevices()
            throw VMError.backend("The virtual machine cannot start in its current state.")
        }
        state = .starting
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                vm.start { c.resume(with: $0) }
            }
        } catch {
            state = .error(error.localizedDescription)
            retireDevices()
            throw VMError.backend("Start failed: \(Self.describe(error))")
        }
        syncState(vm.state)
    }

    public func pause() async throws {
        let vm = try requireMachine()
        try VMLifecycle.check(.pause, in: state)
        guard vm.canPause else { throw VMError.backend("The virtual machine cannot be paused now.") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            vm.pause { c.resume(with: $0) }
        }
        syncState(vm.state)
    }

    public func resume() async throws {
        let vm = try requireMachine()
        try VMLifecycle.check(.resume, in: state)
        guard vm.canResume else { throw VMError.backend("The virtual machine cannot be resumed now.") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            vm.resume { c.resume(with: $0) }
        }
        syncState(vm.state)
    }

    public func requestStop() throws {
        let vm = try requireMachine()
        try VMLifecycle.check(.requestStop, in: state)
        guard vm.canRequestStop else { throw VMError.backend("The guest cannot receive a stop request now.") }
        do { try vm.requestStop() } catch {
            throw VMError.backend("Stop request failed: \(Self.describe(error))")
        }
    }

    public func forceStop() async throws {
        let vm = try requireMachine()
        try VMLifecycle.check(.forceStop, in: state)
        guard vm.canStop else { throw VMError.backend("The virtual machine cannot be stopped now.") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            vm.stop { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        syncState(vm.state)
    }

    // MARK: Save / restore

    public func saveState(to url: URL) async throws {
        let vm = try requireMachine()
        guard saveRestoreSupported else { throw VMError.capabilityUnavailable("save machine state for this configuration") }
        try VMLifecycle.check(.saveState, in: state)
        // Write to a temporary file first so a failed save never destroys the previous one.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).partial")
        try? FileManager.default.removeItem(at: temporary)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            vm.saveMachineStateTo(url: temporary) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        syncState(vm.state)
    }

    public func restoreState(from url: URL) async throws {
        let vm = try requireMachine()
        guard saveRestoreSupported else {
            retireDevices()
            throw VMError.capabilityUnavailable("restore machine state for this configuration")
        }
        try VMLifecycle.check(.restoreState, in: state)
        guard FileManager.default.fileExists(atPath: url.path) else { throw VMError.notFound(path: url.path) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            vm.restoreMachineStateFrom(url: url) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        syncState(vm.state)
    }

    // MARK: Console

    public func sendConsoleInput(_ data: Data) {
        try? serialInput?.fileHandleForWriting.write(contentsOf: data)
    }

    private func startSerialReader() {
        guard let handle = serialOutput?.fileHandleForReading else { return }
        let continuation = self.continuation
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                continuation.yield(.consoleOutput(data))
            }
        }
    }

    private func tearDownSerial() {
        serialOutput?.fileHandleForReading.readabilityHandler = nil
        serialInput = nil
        serialOutput = nil
    }

    /// What our experimental virtio-gpu shows, or nil when it is not enabled,
    /// the build lacks the macOS 27 SDK, or the guest has set no scanout.
    public func experimentalGPUFrame() -> VirtioGPU2D.Frame? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            for case let gpu as VirtioGPUProbe in probes { return gpu.snapshot() }
        }
        #endif
        return nil
    }

    // MARK: Display

    public func makeDisplayView() -> NSView {
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = configuration?.display.automaticallyReconfigures ?? true
        displayViews.add(view)
        addGPUOverlay(to: view)
        return view
    }

    /// With our experimental virtio-gpu, the framework's view shows no image
    /// (the framework has no GPU), but it still takes keyboard and pointer
    /// input. Our frames are drawn on top of it.
    private func addGPUOverlay(to view: VZVirtualMachineView) {
        #if compiler(>=6.4)
        guard #available(macOS 27, *), experimentalDevices.contains(.gpuDisplay) else { return }
        let overlay = GPUFrameView(frame: view.bounds)
        overlay.autoresizingMask = [.width, .height]
        view.addSubview(overlay)
        gpuOverlays.add(overlay)
        overlay.attach(probes.lazy.compactMap { $0 as? VirtioGPUProbe }.first)
        #endif
    }

    /// Points existing overlays at the GPU of a newly prepared machine.
    private func attachGPUOverlays() {
        #if compiler(>=6.4)
        guard #available(macOS 27, *) else { return }
        let gpu = probes.lazy.compactMap { $0 as? VirtioGPUProbe }.first
        for case let overlay as GPUFrameView in gpuOverlays.allObjects { overlay.attach(gpu) }
        #endif
    }

    // MARK: Helpers

    private func requireMachine() throws -> VZVirtualMachine {
        guard let machine else { throw VMError.notPrepared }
        return machine
    }

    /// Custom devices give up what they hold in this process: the 3D GPU
    /// frees the renderer and the guest's graphics memory.
    private func retireDevices() {
        #if compiler(>=6.4)
        guard #available(macOS 27, *) else { return }
        for case let probe as CustomVirtioProbe in probes { probe.retire() }
        #endif
    }

    /// Re-read the machine's state. Call on the main actor (the VM's queue).
    private func syncMachineState() {
        if let machine { syncState(machine.state) }
    }

    private func syncState(_ s: VZVirtualMachine.State) {
        switch s {
        case .stopped: state = .stopped
        case .running: state = .running
        case .paused: state = .paused
        case .error: state = .error(lastStopError ?? "The virtual machine stopped because of an internal error.")
        case .starting: state = .starting
        case .pausing: state = .pausing
        case .resuming: state = .resuming
        case .stopping: state = .stopping
        case .saving: state = .saving
        case .restoring: state = .restoring
        @unknown default: break
        }
        if state.isActive {
            machineRan = true
        } else if machineRan {
            // Not before the machine ran: a late notification from the
            // previous one must not take this one's devices away.
            retireDevices()
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = ns.localizedDescription
        if let reason = ns.localizedFailureReason { text += " (\(reason))" }
        if ns.domain == VZErrorDomain { text += " [VZError \(ns.code)]" }
        return text
    }
}

extension VZBackend: VZVirtualMachineDelegate {
    /// Run `body` on the main actor: inline when already on the main thread,
    /// otherwise asynchronously on the main queue. Framework callbacks are not
    /// guaranteed to arrive on the main thread, so never assume it.
    nonisolated static func onMain(_ body: @escaping @Sendable @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    nonisolated public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Self.onMain { [weak self] in
            guard let self else { return }
            continuation.yield(.guestStopped)
            syncMachineState()
        }
    }

    nonisolated public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let message = Self.describe(error)
        Self.onMain { [weak self] in
            guard let self else { return }
            lastStopError = message
            continuation.yield(.stoppedWithError(message))
            syncMachineState()
        }
    }

    nonisolated public func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                           networkDevice: VZNetworkDevice,
                                           attachmentWasDisconnectedWithError error: Error) {
        let message = error.localizedDescription
        Self.onMain { [weak self] in _ = self?.continuation.yield(.networkDisconnected(message)) }
    }
}
#endif
