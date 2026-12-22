import XCTest
import HypervisorCore
@testable import HypervisorVZ

final class ExperimentalDeviceTests: XCTestCase {
    func testParseList() throws {
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList("rng,console"), [.rng, .console])
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList(" console "), [.console])
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList("gpu"), [.gpu])
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList("gpu-display"), [.gpuDisplay])
        XCTAssertThrowsError(try ExperimentalVirtioDevice.parseList("gpu,gpu-display"))
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList("gpu-blob"), [.gpuBlob])
        XCTAssertThrowsError(try ExperimentalVirtioDevice.parseList("gpu,gpu-blob"))
        XCTAssertThrowsError(try ExperimentalVirtioDevice.parseList("gpu-blob,gpu-display"))
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList("gpu-venus"), [.gpuVenus])
        XCTAssertThrowsError(try ExperimentalVirtioDevice.parseList("gpu-venus,gpu"))
        XCTAssertEqual(try ExperimentalVirtioDevice.parseList(""), [])
        XCTAssertThrowsError(try ExperimentalVirtioDevice.parseList("rng,vulkan"))
    }

    /// Modern VirtIO PCI IDs are 0x1040 + the VirtIO device ID (VirtIO 1.x §4.1.2);
    /// these are what the guest kernel prints when it finds the devices.
    func testPCIDeviceIDs() {
        XCTAssertEqual(ExperimentalVirtioDevice.rng.pciDeviceID, 0x1044)
        XCTAssertEqual(ExperimentalVirtioDevice.console.pciDeviceID, 0x1043)
        XCTAssertEqual(ExperimentalVirtioDevice.gpu.pciDeviceID, 0x1050)
        XCTAssertEqual(ExperimentalVirtioDevice.gpuBlob.pciDeviceID, 0x1050)
    }

    func testDevicesFollowTheVMConfiguration() {
        var c = VMConfiguration.fedoraKDE()
        XCTAssertEqual(ExperimentalVirtioDevice.devices(atLaunch: [], for: c), [])
        XCTAssertEqual(ExperimentalVirtioDevice.devices(atLaunch: [.rng], for: c), [.rng])
        c.devices.gpuAcceleration = true
        XCTAssertEqual(ExperimentalVirtioDevice.devices(atLaunch: [], for: c), [.gpuVenus])
        XCTAssertEqual(ExperimentalVirtioDevice.devices(atLaunch: [.rng], for: c), [.rng, .gpuVenus])
        // A VM has at most one GPU of ours.
        XCTAssertEqual(ExperimentalVirtioDevice.devices(atLaunch: [.gpu], for: c), [.gpu])
    }

    func testGPUHostFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gpu-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("HYPERVISOR.app")
        XCTAssertThrowsError(try GPUHostFiles.locate(environment: [:], bundles: [app]).get())
        XCTAssertNil(GPUHostFiles.guestTools(bundles: [app]))

        let library = app.appendingPathComponent(GPUHostFiles.libraryName)
        let manifest = app.appendingPathComponent(GPUHostFiles.manifestName)
        let script = app.appendingPathComponent(GPUHostFiles.guestToolsName).appendingPathComponent("gpu-setup.sh")
        for (index, file) in [library, manifest, script].enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
            if index == 0 { XCTAssertThrowsError(try GPUHostFiles.locate(environment: [:], bundles: [app]).get(), "no manifest") }
        }
        let found = try GPUHostFiles.locate(environment: [:], bundles: [root, app]).get()
        XCTAssertEqual(found.library.path, library.path)
        XCTAssertEqual(found.driverManifest?.path, manifest.path)
        XCTAssertNotNil(GPUHostFiles.guestTools(bundles: [app]))

        // The variable wins, and a wrong path is an error, not a fallback.
        let named = try GPUHostFiles.locate(environment: ["HYPERVISOR_VIRGL_LIBRARY": script.path], bundles: [app]).get()
        XCTAssertEqual(named, GPUHostFiles(library: URL(fileURLWithPath: script.path), driverManifest: nil))
        XCTAssertThrowsError(try GPUHostFiles.locate(environment: ["HYPERVISOR_VIRGL_LIBRARY": "/nonexistent.dylib"], bundles: [app]).get())
    }
}
