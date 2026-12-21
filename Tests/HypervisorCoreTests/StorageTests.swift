import XCTest
@testable import HypervisorCore

/// All tests use a disposable temporary directory; nothing touches real VMs.
final class StorageTests: XCTestCase {
    var root: URL!
    let limits = HostLimits(hostCPUCount: 10, hostPhysicalMemoryBytes: 16 * ByteSize.gib)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hv-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSparseImageCreation() throws {
        let url = root.appendingPathComponent("disk.img")
        try DiskImageManager.createSparseImage(at: url, capacityBytes: 80 * ByteSize.gib)
        let usage = try DiskImageManager.usage(at: url)
        XCTAssertEqual(usage.capacityBytes, 80 * ByteSize.gib)
        XCTAssertLessThan(usage.allocatedBytes, 1 * ByteSize.mib, "image must be sparse")
    }

    func testImageCreationNeverOverwrites() throws {
        let url = root.appendingPathComponent("disk.img")
        try Data("guest data".utf8).write(to: url)
        XCTAssertThrowsError(try DiskImageManager.createSparseImage(at: url, capacityBytes: ByteSize.gib)) {
            XCTAssertEqual($0 as? VMError, .alreadyExists(path: url.path))
        }
        XCTAssertEqual(try Data(contentsOf: url), Data("guest data".utf8))
    }

    func testGrowAndRefuseShrink() throws {
        let url = root.appendingPathComponent("disk.img")
        try DiskImageManager.createSparseImage(at: url, capacityBytes: 2 * ByteSize.gib)
        try DiskImageManager.grow(at: url, to: 4 * ByteSize.gib)
        XCTAssertEqual(try DiskImageManager.usage(at: url).capacityBytes, 4 * ByteSize.gib)
        XCTAssertThrowsError(try DiskImageManager.grow(at: url, to: 1 * ByteSize.gib))
        XCTAssertEqual(try DiskImageManager.usage(at: url).capacityBytes, 4 * ByteSize.gib)
    }

    func testRegistryCreateLoadAndPersist() throws {
        let registry = VMRegistry(rootURL: root)
        var config = VMConfiguration.fedoraKDE()
        config.disks[0].capacityBytes = 2 * ByteSize.gib
        let bundle = try registry.create(config, limits: limits)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.context.url(for: .configuration).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.context.diskURL(config.disks[0]).path))

        // Simulate an application restart: a fresh registry sees the same VM.
        let reloaded = try VMRegistry(rootURL: root).loadAll()
        XCTAssertEqual(reloaded.bundles.map(\.id), [config.id])
        XCTAssertTrue(reloaded.failures.isEmpty)
        XCTAssertEqual(reloaded.bundles[0].configuration.cpuCount, 4)
    }

    func testRegistryRefusesToOverwriteExistingVM() throws {
        let registry = VMRegistry(rootURL: root)
        var config = VMConfiguration.fedoraKDE()
        config.disks[0].capacityBytes = 2 * ByteSize.gib
        let original = try registry.create(config, limits: limits)
        let marker = original.context.diskURL(config.disks[0])
        let handle = try FileHandle(forWritingTo: marker)
        try handle.write(contentsOf: Data("installed system".utf8))
        try handle.close()

        var duplicate = VMConfiguration.fedoraKDE()   // same name, new identity
        duplicate.disks[0].capacityBytes = 2 * ByteSize.gib
        XCTAssertThrowsError(try registry.create(duplicate, limits: limits)) {
            guard case .alreadyExists = $0 as? VMError else { return XCTFail("\($0)") }
        }
        // Original untouched.
        let data = try FileHandle(forReadingFrom: marker).read(upToCount: 16)
        XCTAssertEqual(data, Data("installed system".utf8))
        XCTAssertEqual(try registry.load(bundleAt: original.url).id, config.id)

        // Saving a different identity over the bundle is also refused.
        XCTAssertThrowsError(try registry.save(VMBundle(url: original.url, configuration: duplicate)))
    }

    func testRegistryRejectsInvalidConfigurationWithoutCreatingFiles() throws {
        let registry = VMRegistry(rootURL: root)
        var config = VMConfiguration.fedoraKDE()
        config.cpuCount = 0
        XCTAssertThrowsError(try registry.create(config, limits: limits))
        XCTAssertFalse(FileManager.default.fileExists(atPath: registry.bundleURL(forName: config.name).path))
    }

    func testCorruptBundleIsReportedNotHidden() throws {
        let bad = root.appendingPathComponent("Broken.hypervm")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: bad.appendingPathComponent("config.json"))
        let result = try VMRegistry(rootURL: root).loadAll()
        XCTAssertTrue(result.bundles.isEmpty)
        XCTAssertEqual(result.failures.count, 1)
    }
}
