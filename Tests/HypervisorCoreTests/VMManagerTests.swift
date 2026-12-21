import XCTest
@testable import HypervisorCore

/// Test double that follows the lifecycle rules but runs no guest. It lets
/// the manager's orchestration be tested on any platform. It is never used
/// by the application.
@MainActor
final class FakeBackend: VMBackend {
    let kind = BackendKind.virtualization
    var capabilities = BackendCapabilities(canRun: true, pauseResume: true, gracefulStop: true)
    let limits = HostLimits(hostCPUCount: 10, hostPhysicalMemoryBytes: 16 * ByteSize.gib)
    let events: AsyncStream<VMEvent>
    private let continuation: AsyncStream<VMEvent>.Continuation
    private(set) var state: VMState = .stopped { didSet { continuation.yield(.stateChanged(state)) } }
    private(set) var preparedConfiguration: VMConfiguration?
    var failNextStart = false
    /// Console chunks emitted on start (simulates a kernel boot log).
    var bootLog: [String] = ["Linux version 6.x\n"]

    func emitConsole(_ text: String) { continuation.yield(.consoleOutput(Data(text.utf8))) }

    init() { (events, continuation) = AsyncStream.makeStream(of: VMEvent.self) }

    func prepare(configuration: VMConfiguration, bundle: VMBundleContext) throws {
        try VMLifecycle.check(.start, in: state)
        preparedConfiguration = configuration
    }

    func start() async throws {
        try VMLifecycle.check(.start, in: state)
        state = .starting
        if failNextStart { failNextStart = false; state = .error("boom"); throw VMError.backend("boom") }
        for chunk in bootLog { continuation.yield(.consoleOutput(Data(chunk.utf8))) }
        state = .running
    }

    func pause() async throws { try VMLifecycle.check(.pause, in: state); state = .paused }
    func resume() async throws { try VMLifecycle.check(.resume, in: state); state = .running }
    func requestStop() throws {
        try VMLifecycle.check(.requestStop, in: state)
        continuation.yield(.guestStopped)
        state = .stopped
    }
    func forceStop() async throws { try VMLifecycle.check(.forceStop, in: state); state = .stopped }
}

@MainActor
final class FakeFactory: VMBackendFactory {
    var created: [FakeBackend] = []
    func availability(of kind: BackendKind) -> Result<Void, VMError> {
        kind == .virtualization ? .success(()) : .failure(.backendUnavailable(kind, reason: "test"))
    }
    func limits(for kind: BackendKind) -> HostLimits {
        HostLimits(hostCPUCount: 10, hostPhysicalMemoryBytes: 16 * ByteSize.gib)
    }
    func makeBackend(for configuration: VMConfiguration) throws -> VMBackend {
        let kind = configuration.backend
        if case let .failure(e) = availability(of: kind) { throw e }
        let b = FakeBackend(); created.append(b); return b
    }
}

@MainActor
final class VMManagerTests: XCTestCase {
    var root: URL!
    var factory: FakeFactory!
    var manager: VMManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hv-mgr-\(UUID().uuidString)")
        factory = FakeFactory()
        manager = VMManager(registry: VMRegistry(rootURL: root), factory: factory)
        try manager.reload()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func makeVM(_ name: String = "Test VM") throws -> VMBundle {
        var c = VMConfiguration.fedoraKDE(name: name)
        c.disks[0].capacityBytes = 2 * ByteSize.gib
        return try manager.create(c)
    }

    /// Wait (bounded) for the session's event task to deliver a condition.
    func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    func testFullLifecycle() async throws {
        let id = try makeVM().id
        try await manager.perform(.start, on: id)
        XCTAssertEqual(manager.state(of: id), .running)
        let session = try XCTUnwrap(manager.session(for: id))
        await waitUntil { session.state == .running && session.consoleTail.contains("Linux version") }
        XCTAssertNotNil(session.lastStartDuration)

        try await manager.perform(.pause, on: id)
        XCTAssertEqual(manager.state(of: id), .paused)
        try await manager.perform(.resume, on: id)
        try await manager.perform(.restart, on: id)
        XCTAssertEqual(manager.state(of: id), .running)
        XCTAssertEqual(factory.created.count, 1, "restart reuses the session's backend")
        try await manager.perform(.requestStop, on: id)
        XCTAssertEqual(manager.state(of: id), .stopped)
        await waitUntil { session.state == .stopped }

        // Console output was persisted in the bundle.
        let log = try String(contentsOf: session.bundle.context.url(for: .consoleLog), encoding: .utf8)
        XCTAssertTrue(log.contains("Linux version"))
    }

    /// Regression: hvctl and the session both iterated the backend stream, so
    /// each saw an interleaved fraction of the console. Subscribers must each
    /// get everything, in order, including output from before they subscribed.
    func testEverySubscriberGetsTheWholeConsoleInOrder() async throws {
        let id = try makeVM().id
        try await manager.perform(.start, on: id) // creates the session
        try await manager.perform(.forceStop, on: id)
        let backend = factory.created[0]
        let lines = (0..<500).map { "[ \($0)] line \($0)\n" }
        backend.bootLog = Array(lines[..<250])

        try await manager.perform(.start, on: id)
        let session = try XCTUnwrap(manager.session(for: id))
        let early = session.subscribe()
        await waitUntil { session.consoleTail.contains("line 249") }
        let late = session.subscribe() // replay brings it up to date
        for line in lines[250...] { backend.emitConsole(line) }
        backend.emitConsole("END\n")

        func collect(_ stream: AsyncStream<VMEvent>) async -> String {
            var text = ""
            for await event in stream {
                if case let .consoleOutput(data) = event { text += String(decoding: data, as: UTF8.self) }
                if text.hasSuffix("END\n") { break }
            }
            return text
        }
        let expected = (lines + ["END\n"]).joined()
        let lateText = await collect(late)
        let earlyText = await collect(early)
        XCTAssertTrue(lateText.hasSuffix(expected), "late subscriber missed or reordered output")
        XCTAssertTrue(earlyText.hasSuffix(expected), "early subscriber missed or reordered output")
        XCTAssertTrue(session.consoleTail.hasSuffix(expected), "session lost output")
    }

    func testInvalidOperationsAreRejected() async throws {
        let id = try makeVM().id
        do { try await manager.perform(.pause, on: id); XCTFail("paused a stopped VM") } catch {}
        try await manager.perform(.start, on: id)
        do {
            try await manager.perform(.start, on: id)
            XCTFail("started a running VM")
        } catch let error as VMError {
            XCTAssertEqual(error, .invalidTransition(operation: .start, state: .running))
        }
    }

    func testSettingsCannotChangeWhileRunning() async throws {
        let bundle = try makeVM()
        try await manager.perform(.start, on: bundle.id)
        var c = bundle.configuration
        c.cpuCount = 2
        XCTAssertThrowsError(try manager.update(c))
        try await manager.perform(.forceStop, on: bundle.id)
        try manager.update(c)
        XCTAssertEqual(manager.bundle(id: bundle.id)?.configuration.cpuCount, 2)
    }

    func testResourceChangesApplyOnNextStart() async throws {
        let bundle = try makeVM()
        var c = bundle.configuration
        c.cpuCount = 6
        c.memoryBytes = 8 * ByteSize.gib
        c.disks[0].capacityBytes = 3 * ByteSize.gib
        try manager.update(c)
        try await manager.perform(.start, on: bundle.id)
        let prepared = try XCTUnwrap(factory.created.last?.preparedConfiguration)
        XCTAssertEqual(prepared.cpuCount, 6)
        XCTAssertEqual(prepared.memoryBytes, 8 * ByteSize.gib)
        XCTAssertEqual(try DiskImageManager.usage(at: bundle.context.diskURL(c.disks[0])).capacityBytes, 3 * ByteSize.gib)
    }

    func testDetachInstallMediaPersists() throws {
        let iso = root.appendingPathComponent("fake.iso")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try SyntheticISO.make(loaders: ["BOOTAA64.EFI"]).write(to: iso)
        var c = VMConfiguration.fedoraKDE(installMediaPath: iso.path)
        c.disks[0].capacityBytes = 2 * ByteSize.gib
        let bundle = try manager.create(c)
        try manager.detachInstallMedia(id: bundle.id)
        let reloaded = try VMRegistry(rootURL: root).load(bundleAt: bundle.url)
        XCTAssertEqual(reloaded.configuration.installMedia?.attached, false)
        XCTAssertEqual(reloaded.configuration.installMedia?.path, iso.path)
    }

    func testMissingInstallMediaFailsBeforeStart() async throws {
        var c = VMConfiguration.fedoraKDE(installMediaPath: "/nope/fedora.iso")
        c.disks[0].capacityBytes = 2 * ByteSize.gib
        let id = try manager.create(c).id
        do { try await manager.perform(.start, on: id); XCTFail("started without media") } catch {}
        XCTAssertTrue(factory.created.isEmpty)
    }

    func testStartFailureIsRecordedAndRetryable() async throws {
        let id = try makeVM().id
        try await manager.perform(.start, on: id)
        try await manager.perform(.forceStop, on: id)
        factory.created[0].failNextStart = true
        do { try await manager.perform(.start, on: id); XCTFail() } catch {}
        XCTAssertNotNil(manager.session(for: id)?.lastError)
        try await manager.perform(.start, on: id) // error state permits retry
        XCTAssertEqual(manager.state(of: id), .running)
    }

    func testUnavailableBackendIsReported() async throws {
        var c = VMConfiguration.fedoraKDE()
        c.backend = .hypervisor
        XCTAssertThrowsError(try manager.create(c), "experimental backend rejected by validation")
    }
}
