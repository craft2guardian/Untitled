import Foundation
import Observation

/// A VM that has a live backend attached. Created on first start, kept while
/// the app runs so the display and console survive pause/resume.
@MainActor
@Observable
public final class VMSession {
    public private(set) var bundle: VMBundle
    public let backend: VMBackend
    public private(set) var state: VMState = .stopped
    public private(set) var startedAt: Date?
    /// Wall-clock time from `start()` call until the framework reported running.
    public private(set) var lastStartDuration: TimeInterval?
    /// Most recent console output (bounded). Full output is in console.log.
    public private(set) var consoleTail = ""
    public private(set) var lastError: String?

    static let consoleTailLimit = 64 * 1024
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var consoleLog: FileHandle?
    /// Raw recent console bytes, replayed to new subscribers. Kept as bytes so
    /// a UTF-8 sequence split across chunks is not corrupted.
    @ObservationIgnored private var consoleBuffer = Data()
    @ObservationIgnored private var subscribers: [UUID: AsyncStream<VMEvent>.Continuation] = [:]

    init(bundle: VMBundle, backend: VMBackend) {
        self.bundle = bundle
        self.backend = backend
        // The session is the backend stream's only consumer: an AsyncStream
        // gives each element to just one iterator, so a second reader would
        // see an interleaved fraction. Others read via `subscribe()`.
        eventTask = Task { [weak self] in
            for await event in backend.events {
                self?.handle(event)
            }
        }
    }

    /// A stream of every event from now on. With `replayConsole`, it first
    /// yields the console output already received (up to the tail limit), so a
    /// subscriber that attaches after start still sees the boot log.
    public func subscribe(replayConsole: Bool = true) -> AsyncStream<VMEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: VMEvent.self)
        if replayConsole, !consoleBuffer.isEmpty { continuation.yield(.consoleOutput(consoleBuffer)) }
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        return stream
    }

    func update(bundle: VMBundle) { self.bundle = bundle }

    func markStarting() { lastError = nil }

    func markStarted(duration: TimeInterval) {
        startedAt = Date()
        lastStartDuration = duration
    }

    func record(error: Error) { lastError = error.localizedDescription }

    public var uptime: TimeInterval? {
        guard state.isActive, let startedAt else { return nil }
        return Date().timeIntervalSince(startedAt)
    }

    private func handle(_ event: VMEvent) {
        switch event {
        case let .stateChanged(newState):
            state = newState
            if !newState.isActive { startedAt = nil }
        case let .consoleOutput(data):
            appendConsole(data)
        case .guestStopped:
            state = .stopped
            startedAt = nil
        case let .stoppedWithError(message):
            lastError = message
            state = .error(message)
            startedAt = nil
        case let .networkDisconnected(message):
            lastError = "Network disconnected: \(message)"
        }
        for subscriber in subscribers.values { subscriber.yield(event) }
    }

    private func appendConsole(_ data: Data) {
        consoleBuffer.append(data)
        if consoleBuffer.count > Self.consoleTailLimit {
            consoleBuffer = Data(consoleBuffer.suffix(Self.consoleTailLimit / 2))
        }
        consoleTail = String(decoding: consoleBuffer, as: UTF8.self)
        if consoleLog == nil {
            let url = bundle.context.url(for: .consoleLog)
            if !FileManager.default.fileExists(atPath: url.path) {
                _ = FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            consoleLog = FileHandle(forWritingAtPath: url.path)
            _ = try? consoleLog?.seekToEnd()
        }
        try? consoleLog?.write(contentsOf: data)
    }
}

/// Owns the registry and live sessions. The UI talks only to this type.
@MainActor
@Observable
public final class VMManager {
    public private(set) var bundles: [VMBundle] = []
    public private(set) var sessions: [UUID: VMSession] = [:]
    public private(set) var loadFailures: [String] = []

    @ObservationIgnored public let registry: VMRegistry
    @ObservationIgnored private let factory: VMBackendFactory

    public init(registry: VMRegistry, factory: VMBackendFactory) {
        self.registry = registry
        self.factory = factory
    }

    public func reload() throws {
        let result = try registry.loadAll()
        bundles = result.bundles
        loadFailures = result.failures.map { "\($0.0.lastPathComponent): \($0.1.localizedDescription)" }
        for bundle in bundles { sessions[bundle.id]?.update(bundle: bundle) }
    }

    public func bundle(id: UUID) -> VMBundle? { bundles.first { $0.id == id } }

    /// Authoritative state, read from the backend (session.state is the
    /// observable mirror the UI binds to, updated from the event stream).
    public func state(of id: UUID) -> VMState { sessions[id]?.backend.state ?? .stopped }

    /// Validation limits for a configuration: backend limits where available.
    public func limits(for kind: BackendKind) -> HostLimits {
        factory.limits(for: kind)
    }

    public func availability(of kind: BackendKind) -> Result<Void, VMError> { factory.availability(of: kind) }

    // MARK: Creation and editing

    @discardableResult
    public func create(_ configuration: VMConfiguration) throws -> VMBundle {
        let bundle = try registry.create(configuration, limits: limits(for: configuration.backend))
        try reload()
        return bundle
    }

    /// Apply edited settings. Resource changes require the VM to be stopped.
    public func update(_ configuration: VMConfiguration) throws {
        guard var bundle = bundle(id: configuration.id) else {
            throw VMError.notFound(path: configuration.name)
        }
        guard !state(of: configuration.id).isActive else {
            throw VMError.backend("Stop the virtual machine before changing its settings.")
        }
        guard configuration.name == bundle.configuration.name else {
            throw VMError.backend("Renaming a VM is not supported yet.")
        }
        let report = VMConfigurationValidator.validate(configuration, limits: limits(for: configuration.backend))
        guard report.isValid else { throw VMError.invalidConfiguration(report.errors) }

        // Grow disks whose capacity increased; shrinking is refused by DiskImageManager.
        for disk in configuration.disks {
            if let old = bundle.configuration.disks.first(where: { $0.id == disk.id }), old.capacityBytes != disk.capacityBytes {
                try DiskImageManager.grow(at: bundle.context.diskURL(disk), to: disk.capacityBytes)
            }
        }
        bundle.configuration = configuration
        try registry.save(bundle)
        try reload()
    }

    /// After installation: keep the media path but stop attaching it.
    public func detachInstallMedia(id: UUID) throws {
        guard var config = bundle(id: id)?.configuration, config.installMedia != nil else { return }
        config.installMedia?.attached = false
        try update(config)
    }

    public func moveToTrash(id: UUID) throws {
        guard let bundle = bundle(id: id) else { return }
        guard !state(of: id).isActive else { throw VMError.backend("Stop the virtual machine before deleting it.") }
        sessions[id] = nil
        try registry.moveToTrash(bundle)
        try reload()
    }

    // MARK: Lifecycle

    public func session(for id: UUID) -> VMSession? { sessions[id] }

    public func perform(_ op: VMOperation, on id: UUID) async throws {
        guard let bundle = bundle(id: id) else { throw VMError.notFound(path: id.uuidString) }
        let current = state(of: id)
        try VMLifecycle.check(op, in: current)

        switch op {
        case .start:
            let session = try prepareSession(for: bundle)
            session.markStarting()
            let begin = Date()
            do {
                try await session.backend.start()
                session.markStarted(duration: Date().timeIntervalSince(begin))
            } catch {
                session.record(error: error)
                throw error
            }
        case .pause: try await requireSession(id).backend.pause()
        case .resume: try await requireSession(id).backend.resume()
        case .requestStop: try requireSession(id).backend.requestStop()
        case .forceStop: try await requireSession(id).backend.forceStop()
        case .restart:
            let session = try requireSession(id)
            try await session.backend.forceStop()
            try await perform(.start, on: id)
        case .saveState:
            try await requireSession(id).backend.saveState(to: bundle.context.url(for: .savedState))
        case .restoreState:
            let session = try prepareSession(for: bundle)
            try await session.backend.restoreState(from: bundle.context.url(for: .savedState))
        }
    }

    private func requireSession(_ id: UUID) throws -> VMSession {
        guard let session = sessions[id] else { throw VMError.notPrepared }
        return session
    }

    /// (Re)build the backend's machine from the current configuration.
    private func prepareSession(for bundle: VMBundle) throws -> VMSession {
        let config = bundle.configuration
        let fileIssues = VMConfigurationValidator.validateFiles(config)
        if !fileIssues.isEmpty { throw VMError.invalidConfiguration(fileIssues) }

        let session: VMSession
        if let existing = sessions[bundle.id], existing.backend.kind == config.backend {
            session = existing
            session.update(bundle: bundle)
        } else {
            if case let .failure(error) = factory.availability(of: config.backend) { throw error }
            session = VMSession(bundle: bundle, backend: try factory.makeBackend(kind: config.backend))
            sessions[bundle.id] = session
        }
        let report = VMConfigurationValidator.validate(config, limits: session.backend.limits)
        guard report.isValid else { throw VMError.invalidConfiguration(report.errors) }
        try session.backend.prepare(configuration: config, bundle: bundle.context)
        return session
    }
}
