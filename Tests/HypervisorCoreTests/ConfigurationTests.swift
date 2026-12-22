import XCTest
@testable import HypervisorCore

final class ConfigurationTests: XCTestCase {
    /// A 16 GiB, 10-core host like the target MacBook, with typical VZ limits.
    let m5 = HostLimits(hostCPUCount: 10, hostPhysicalMemoryBytes: 16 * ByteSize.gib,
                        minimumCPUCount: 1, maximumCPUCount: 64,
                        minimumMemoryBytes: 512 * ByteSize.mib, maximumMemoryBytes: 64 * ByteSize.gib)

    func testFedoraDefaultsMatchSpecification() {
        let c = VMConfiguration.fedoraKDE()
        XCTAssertEqual(c.name, "Fedora KDE")
        XCTAssertEqual(c.architecture, .arm64)
        XCTAssertEqual(c.cpuCount, 4)
        XCTAssertEqual(c.memoryBytes, 6 * ByteSize.gib)
        XCTAssertEqual(c.disks.count, 1)
        XCTAssertEqual(c.disks[0].capacityBytes, 80 * ByteSize.gib)
        XCTAssertEqual(c.boot, .efi)
        XCTAssertEqual(c.network.mode, .nat)
        XCTAssertEqual(c.backend, .virtualization)
        XCTAssertTrue(MACAddress.isValid(c.network.macAddress ?? ""))
        XCTAssertTrue(VMConfigurationValidator.validate(c, limits: m5).isValid)
        XCTAssertTrue(VMConfigurationValidator.validate(c, limits: m5).warnings.isEmpty)
    }

    func testCodableRoundTrip() throws {
        var c = VMConfiguration.fedoraKDE(installMediaPath: "/tmp/fedora.iso")
        c.boot = .linuxKernel(kernelPath: "/k", initialRamdiskPath: nil, commandLine: "console=hvc0")
        let data = try VMRegistry.encoder.encode(c)
        let back = try VMRegistry.decoder.decode(VMConfiguration.self, from: data)
        // Dates lose sub-second precision in ISO 8601.
        XCTAssertEqual(back.id, c.id)
        XCTAssertEqual(back.boot, c.boot)
        XCTAssertEqual(back.installMedia, c.installMedia)
        XCTAssertEqual(back.disks, c.disks)
        XCTAssertEqual(back.network, c.network)
    }

    /// config.json files written before the GPU setting existed must load, with it off.
    func testGPUIsOffByDefaultAndInOldFiles() throws {
        let c = VMConfiguration.fedoraKDE()
        XCTAssertFalse(c.devices.gpuAcceleration)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: VMRegistry.encoder.encode(c)) as? [String: Any])
        var devices = try XCTUnwrap(object["devices"] as? [String: Any])
        XCTAssertNotNil(devices.removeValue(forKey: "gpuAcceleration"))
        object["devices"] = devices
        let old = try VMRegistry.decoder.decode(VMConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.devices, c.devices)
    }

    func testGPUSettingPersistsAndWarns() throws {
        var c = VMConfiguration.fedoraKDE()
        c.devices.gpuAcceleration = true
        let back = try VMRegistry.decoder.decode(VMConfiguration.self, from: VMRegistry.encoder.encode(c))
        XCTAssertTrue(back.devices.gpuAcceleration)
        let r = VMConfigurationValidator.validate(c, limits: m5)
        XCTAssertTrue(r.isValid)
        XCTAssertEqual(r.warnings.map(\.field), [.display])
    }

    func testLibraryFolderOverride() throws {
        XCTAssertEqual(try VMRegistry.defaultRootURL(environment: ["HYPERVISOR_LIBRARY": "/tmp/vms"]).path, "/tmp/vms")
        XCTAssertTrue(try VMRegistry.defaultRootURL(environment: [:]).path.hasSuffix("HYPERVISOR/VMs"))
    }

    func testCPUValidation() {
        var c = VMConfiguration.fedoraKDE()
        c.cpuCount = 0
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid)
        c.cpuCount = 11
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "more vCPUs than host cores")
        c.cpuCount = 10
        let r = VMConfigurationValidator.validate(c, limits: m5)
        XCTAssertTrue(r.isValid)
        XCTAssertEqual(r.warnings.map(\.field), [.cpu])
    }

    func testMemoryValidationOn16GiBHost() {
        var c = VMConfiguration.fedoraKDE()
        c.memoryBytes = 12 * ByteSize.gib + 1 * ByteSize.mib
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "must leave 4 GiB for macOS")
        c.memoryBytes = 10 * ByteSize.gib
        let r = VMConfigurationValidator.validate(c, limits: m5)
        XCTAssertTrue(r.isValid)
        XCTAssertEqual(r.warnings.map(\.field), [.memory], "over half of host memory warns")
        c.memoryBytes = 6 * ByteSize.gib + 1
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "must be whole MiB")
        c.memoryBytes = 256 * ByteSize.mib
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "below framework minimum")
    }

    func testNameValidation() {
        for bad in ["", " lead", "trail ", "a/b", "a:b", ".hidden", String(repeating: "x", count: 65)] {
            var c = VMConfiguration.fedoraKDE()
            c.name = bad
            XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "name '\(bad)' should be rejected")
        }
    }

    func testDiskValidation() {
        var c = VMConfiguration.fedoraKDE()
        c.disks[0].capacityBytes = 100 * ByteSize.mib
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid)
        c = VMConfiguration.fedoraKDE()
        c.disks.append(c.disks[0])
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "duplicate file name")
        c = VMConfiguration.fedoraKDE()
        c.disks[0].fileName = "../escape.img"
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid, "path traversal")
    }

    func testEFIBootNeedsDiskOrMedia() {
        var c = VMConfiguration.fedoraKDE()
        c.disks = []
        XCTAssertFalse(VMConfigurationValidator.validate(c, limits: m5).isValid)
        c.installMedia = InstallMediaConfiguration(path: "/x.iso")
        XCTAssertTrue(VMConfigurationValidator.validate(c, limits: m5).isValid)
    }

    func testHypervisorBackendIsRejectedUntilImplemented() {
        var c = VMConfiguration.fedoraKDE()
        c.backend = .hypervisor
        XCTAssertEqual(VMConfigurationValidator.validate(c, limits: m5).errors.map(\.field), [.backend])
    }

    func testMACAddresses() {
        for _ in 0..<100 {
            let mac = MACAddress.randomLocallyAdministered()
            XCTAssertTrue(MACAddress.isValid(mac))
            let first = UInt8(mac.prefix(2), radix: 16)!
            XCTAssertEqual(first & 0b11, 0b10, "unicast + locally administered")
        }
        XCTAssertFalse(MACAddress.isValid("zz:00:00:00:00:00"))
        XCTAssertFalse(MACAddress.isValid("00:00:00:00:00"))
    }

    func testFileValidation() {
        var c = VMConfiguration.fedoraKDE(installMediaPath: "/definitely/not/here.iso")
        XCTAssertEqual(VMConfigurationValidator.validateFiles(c).map(\.field), [.installMedia])
        c.installMedia?.attached = false
        XCTAssertTrue(VMConfigurationValidator.validateFiles(c).isEmpty, "detached media is not checked")
    }
}

final class LifecycleTests: XCTestCase {
    func testValidTransitions() {
        XCTAssertTrue(VMLifecycle.canPerform(.start, in: .stopped))
        XCTAssertTrue(VMLifecycle.canPerform(.start, in: .error("x")))
        XCTAssertTrue(VMLifecycle.canPerform(.pause, in: .running))
        XCTAssertTrue(VMLifecycle.canPerform(.resume, in: .paused))
        XCTAssertTrue(VMLifecycle.canPerform(.requestStop, in: .running))
        XCTAssertTrue(VMLifecycle.canPerform(.forceStop, in: .running))
        XCTAssertTrue(VMLifecycle.canPerform(.forceStop, in: .paused))
        XCTAssertTrue(VMLifecycle.canPerform(.forceStop, in: .starting))
        XCTAssertTrue(VMLifecycle.canPerform(.saveState, in: .paused))
        XCTAssertTrue(VMLifecycle.canPerform(.restoreState, in: .stopped))
    }

    func testInvalidTransitions() {
        XCTAssertFalse(VMLifecycle.canPerform(.start, in: .running), "cannot start a running VM")
        XCTAssertFalse(VMLifecycle.canPerform(.start, in: .starting))
        XCTAssertFalse(VMLifecycle.canPerform(.pause, in: .paused))
        XCTAssertFalse(VMLifecycle.canPerform(.resume, in: .running))
        XCTAssertFalse(VMLifecycle.canPerform(.requestStop, in: .paused))
        XCTAssertFalse(VMLifecycle.canPerform(.forceStop, in: .stopped))
        XCTAssertFalse(VMLifecycle.canPerform(.forceStop, in: .stopping))
        XCTAssertFalse(VMLifecycle.canPerform(.saveState, in: .running), "VZ saves only paused machines")
        XCTAssertFalse(VMLifecycle.canPerform(.restoreState, in: .running))
        XCTAssertThrowsError(try VMLifecycle.check(.start, in: .running)) { error in
            XCTAssertEqual(error as? VMError, .invalidTransition(operation: .start, state: .running))
        }
    }

    func testEveryOperationHasATransitionalState() {
        for op in VMOperation.allCases {
            XCTAssertTrue(VMLifecycle.transitionalState(for: op).isTransitioning)
        }
    }
}
