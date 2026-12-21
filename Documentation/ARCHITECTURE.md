# Architecture

## Overview

HYPERVISOR is a Swift package with five targets. Dependencies point inwards:
the UI and CLI depend on the core and backends, and the core depends on no
Apple framework beyond Foundation and Observation.

```
 HypervisorApp (SwiftUI)      hvctl (CLI)
        │   │                    │   │
        │   └──────┬─────────────┘   │
        ▼          ▼                 ▼
 HypervisorMonitoring        HypervisorVZ ──► Virtualization.framework
        │                          │
        └──────────► HypervisorCore ◄┘
```

| Target | Contents | Platforms | Swift mode |
|---|---|---|---|
| `HypervisorCore` | Configuration model, validator, lifecycle state machine, registry, disk images, image inspection, backend protocol, `VMManager` | macOS, Linux | 6 |
| `HypervisorMonitoring` | Host memory and pressure, Virtualization service process metrics, system info | macOS (Linux fallback for tests) | 5 |
| `HypervisorVZ` | `VZBackend`, `VZMachineBuilder`, `StandardBackendFactory` | macOS | 5 |
| `hvctl` | Command-line tool | macOS (Linux: inspection only) | 5 |
| `HypervisorApp` | SwiftUI application | macOS | 5 |

**Why SwiftPM and not an Xcode project?** The package builds from the command
line (`swift build`), in CI, and opens directly in Xcode (`open Package.swift`).
A hand-written `.pbxproj` would be fragile. `scripts/build.sh` turns the
executable into a signed `.app` bundle.

**Why are some targets in Swift 5 mode?** Virtualization.framework and AppKit
are Objective-C frameworks whose concurrency annotations are incomplete.
Strict Swift 6 isolation errors there would not show a real bug. The core,
which holds the logic, stays in Swift 6 mode and is checked strictly.

The specification's directory tree was used as a guide. Where it listed one file
per concept (`VZStorage.swift`, `VZNetworking.swift`, ...), those concerns are
small functions in `VZMachineBuilder.swift` instead of separate near-empty
files. The benchmarking and Hypervisor.framework files are not created until
they have real content.

## Configuration model

`VMConfiguration` (Core) is the single source of truth for a VM and is persisted
as `config.json`. All defaults live in `VMConfiguration.Defaults`, and
`VMConfiguration.fedoraKDE()` builds the reference machine. Nothing else
hardcodes resource values.

Validation is pure: `VMConfigurationValidator.validate(_:limits:)` takes a
`HostLimits` value made from the host (core count, physical memory) and the
backend (`VZVirtualMachineConfiguration.minimum/maximumAllowed*`). Rules:

* vCPUs: within the backend range and never more than the host's cores. A warning when every core is used.
* Memory: a whole number of MiB, within the backend range, and leaving at least 4 GiB for macOS. A warning above half of physical memory.
* Disks: plain file names inside the bundle, 1 GiB–16 TiB, 512-byte aligned.
* Boot: EFI needs a disk or attached media. Direct kernel boot needs a kernel.
* The Hypervisor.framework backend is rejected until it exists.

File checks (does the ISO exist?) are a separate step, `validateFiles`, that runs before start.

## VM bundles and persistence

```
~/Library/Application Support/HYPERVISOR/VMs/
└── Fedora KDE.hypervm/
    ├── config.json              VMConfiguration (atomic writes)
    ├── disk-0.img               sparse raw disk
    ├── efi-vars.fd              UEFI NVRAM (boot entries)
    ├── machine-identifier.bin   VZGenericMachineIdentifier
    ├── console.log              serial console output
    └── state.vzvmsave           saved machine state (optional)
```

Safety rules in `VMRegistry` and `DiskImageManager`:

* Creating a VM fails if the bundle exists. Directory creation is not intermediate, so a race also fails.
* Disk images are opened with `O_CREAT | O_EXCL`, so an existing image is never overwritten.
* Disks can grow but never shrink.
* Saving a configuration with a different `id` over an existing bundle is refused.
* A failed create rolls back only what that call created.
* Deleting a VM moves it to the Trash.
* Unreadable bundles are reported in the UI, not hidden.

## Backend abstraction

```swift
@MainActor protocol VMBackend: AnyObject {
    var kind: BackendKind { get }
    var capabilities: BackendCapabilities { get }
    var state: VMState { get }
    var limits: HostLimits { get }
    var events: AsyncStream<VMEvent> { get }
    func prepare(configuration:bundle:) throws
    func start() async throws; func pause() async throws; func resume() async throws
    func requestStop() throws; func forceStop() async throws
    func saveState(to:) async throws; func restoreState(from:) async throws
    func sendConsoleInput(_:)
}
protocol VMDisplayProviding: VMBackend { func makeDisplayView() -> NSView }
protocol VMBackendFactory { availability(of:), limits(for:), makeBackend(kind:) }
```

* **Capabilities are explicit.** `BackendCapabilities` says whether save/restore, disk snapshots, GPU acceleration and so on exist. The default `saveState` throws `capabilityUnavailable`. VZ reports `diskSnapshots: false` and `gpuAcceleration: false` because the framework offers neither.
* **Isolation.** Backends are main-actor-bound. Virtualization.framework requires a VM to be driven from the queue it was created on, and we use the main queue. Guest execution happens in Apple's XPC service process, not on our main thread.
* **Events.** Backends publish state changes, console bytes, guest power-off and errors on an `AsyncStream`. `VMSession` mirrors them into observable properties for SwiftUI.
* **The UI never imports Virtualization.** It hosts whatever `NSView` a `VMDisplayProviding` backend returns.

## Lifecycle

`VMLifecycle.canPerform(_:in:)` is the single state machine used by the
manager, both backends and the UI (to enable buttons):

```
          start                    pause
 stopped ───────► starting ──► running ◄──────► paused ──saveState──► (paused)
    ▲  ▲                          │     resume     │
    │  └──── guest powers off ────┤                │
    │        (requestStop)        │ forceStop      │ forceStop
    └─────────── stopping ◄───────┴────────────────┘
 error ──start──► starting           stopped ──restoreState──► paused
```

`restart` is `forceStop` followed by `start`. Settings can only change while stopped.

## Data flow: starting a VM

1. The UI calls `AppState.perform(.start, on: id)`, which calls `VMManager.perform`.
2. The manager checks the lifecycle and validates files, then gets or creates a `VMSession` whose backend comes from the factory.
3. It validates against `backend.limits` and calls `backend.prepare(configuration:bundle:)`.
4. `VZBackend.prepare` builds the `VZVirtualMachineConfiguration` (see BACKENDS.md), calls `validate()`, creates the `VZVirtualMachine`, attaches the delegate and KVO, and starts the serial reader.
5. `backend.start()` wraps `VZVirtualMachine.start`. The time it takes is recorded as `lastStartDuration`.
6. KVO and delegate callbacks become `VMEvent`s, which update `VMSession`, which SwiftUI observes.

## Virtual device architecture (VZ backend)

| Guest sees | Configured with | Notes |
|---|---|---|
| UEFI firmware | `VZEFIBootLoader` + `VZEFIVariableStore` | NVRAM persists in the bundle |
| Generic ARM64 platform | `VZGenericPlatformConfiguration` | Persistent machine identifier |
| VirtIO block (`/dev/vda`) | `VZVirtioBlockDeviceConfiguration` | Raw sparse image, caching/flush configurable |
| USB mass storage | `VZUSBMassStorageDeviceConfiguration` | Installation media, read-only |
| VirtIO net | `VZVirtioNetworkDeviceConfiguration` + `VZNATNetworkDeviceAttachment` | Persistent MAC |
| VirtIO GPU (2D) | `VZVirtioGraphicsDeviceConfiguration` | One scanout, resizable |
| USB keyboard, USB tablet | `VZUSBKeyboardConfiguration`, `VZUSBScreenCoordinatePointingDeviceConfiguration` | |
| VirtIO console `hvc0` | `VZVirtioConsoleDeviceSerialPortConfiguration` | Pipes into the app and CLI |
| VirtIO RNG, balloon, sound | entropy / traditional balloon / sound output | Optional |
| SPICE agent port | `VZSpiceAgentPortAttachment` | Clipboard (guest needs spice-vdagent) |
