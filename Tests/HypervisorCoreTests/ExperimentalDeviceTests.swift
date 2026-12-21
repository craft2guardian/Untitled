import XCTest
import HypervisorVZ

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
}
