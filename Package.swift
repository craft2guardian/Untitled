// swift-tools-version: 6.0
//
// HYPERVISOR — native Apple Silicon virtualisation platform.
//
// Target layout (see Documentation/ARCHITECTURE.md):
//   HypervisorCore        Portable, framework-free model: configuration, validation,
//                         lifecycle state machine, registry, disk images, image
//                         inspection, backend protocol, VM manager. Swift 6 mode.
//                         Builds and is unit-tested on Linux as well as macOS.
//   HypervisorMonitoring  Host metrics (memory pressure, VZ process footprint).
//   HypervisorVZ          Production backend on Apple's Virtualization.framework.
//   CVirglShim            Loads virglrenderer at run time (dlopen) for the
//                         experimental gpu-venus device; nothing links it.
//   hvctl                 Command-line tool: create/list VMs, inspect images, boot
//                         headless VMs with a serial console.
//   HypervisorApp         SwiftUI application (macOS only).
//
// Targets that talk to Apple Objective-C frameworks use Swift 5 language mode:
// those frameworks' concurrency annotations are incomplete and Swift 6 strict
// isolation errors on them are not something we can verify off-Mac. The core,
// which carries the logic, stays in Swift 6 mode.
import PackageDescription

let legacyMode: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "HYPERVISOR",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "hvctl", targets: ["hvctl"]),
        .executable(name: "HYPERVISOR", targets: ["HypervisorApp"]),
        .library(name: "HypervisorCore", targets: ["HypervisorCore"]),
    ],
    targets: [
        .target(name: "HypervisorCore"),
        .target(name: "HypervisorMonitoring",
                dependencies: ["HypervisorCore"],
                swiftSettings: legacyMode),
        .target(name: "CVirglShim"),
        .target(name: "HypervisorVZ",
                dependencies: ["HypervisorCore", "CVirglShim"],
                swiftSettings: legacyMode),
        .executableTarget(name: "hvctl",
                          dependencies: ["HypervisorCore", "HypervisorMonitoring", "HypervisorVZ"],
                          swiftSettings: legacyMode),
        .executableTarget(name: "HypervisorApp",
                          dependencies: ["HypervisorCore", "HypervisorMonitoring", "HypervisorVZ"],
                          swiftSettings: legacyMode),
        .testTarget(name: "HypervisorCoreTests",
                    dependencies: ["HypervisorCore", "HypervisorMonitoring", "HypervisorVZ"]),
    ]
)
