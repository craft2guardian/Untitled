# Development

## Environment record

| Where | Toolchain | Verified |
|---|---|---|
| Authoring container | Ubuntu 24.04 x86_64, Swift 6.4.4 (official `swift:latest` image) | Core and monitoring build, 37 tests pass. macOS code is excluded by `#if` |
| GitHub Actions `macos-15` | macOS 15.8.3, Xcode 16.4, Apple Swift 6.1.2, virtual Apple M1 (3 cores, 7 GiB) | Full build with `-warnings-as-errors`, 37 tests, `scripts/build.sh`, entitlement present, `hvctl create/list` |
| Target MacBook `Mac17,3` (M5, 10 cores, 16 GB), via Remote Control | macOS 27.3 (26C5047e), Xcode 27.3, Swift 6.4.4 | `scripts/build.sh`; `hvctl info` (VZ available, 1–64 vCPUs); Fedora 45 kernel boots headless to systemd |

On the CI runner `VZVirtualMachine.isSupported` is `false`, because the runner
is itself a VM without nested virtualisation. That is expected.

## Layout

```
Package.swift
Sources/
  HypervisorCore/        VMConfiguration, VMConfigurationValidator, VMState (+ VMLifecycle),
                         VMError, VMBackend (protocols, capabilities, events), VMRegistry,
                         DiskImageManager, BootImageInspector, VMManager (+ VMSession)
  HypervisorMonitoring/  SystemInformation, HostMetrics, VirtualizationProcessMetrics
  HypervisorVZ/          VZBackend, VZMachineBuilder, StandardBackendFactory
  hvctl/                 main.swift
  HypervisorApp/         HypervisorApp, AppState, MainWindow, DashboardView, VMDetailView,
                         CreateVMView, VMSettingsView, PerformanceView
Tests/HypervisorCoreTests/
Resources/               HYPERVISOR.entitlements, Info.plist
scripts/build.sh
Documentation/
```

## Workflow

```bash
swift build
```
```bash
swift test
```
```bash
scripts/build.sh
```

`swift test` needs no VM and no entitlement. Run it before every commit.

On Linux, through Docker:

```bash
docker run --rm -v "$PWD":/src -w /src swift:latest swift test
```

### Running from Xcode

Open `Package.swift`. Xcode's SwiftPM run scheme does not apply
`Resources/HYPERVISOR.entitlements`, so `VZVirtualMachine.isSupported` is false
in a binary launched from Xcode. Either run `scripts/build.sh` and launch
`build/HYPERVISOR.app`, or add a post-build step that runs
`codesign --force --sign - --entitlements Resources/HYPERVISOR.entitlements <binary>`.

## Conventions

* The UI and CLI talk to `VMManager` only. Only `HypervisorVZ` imports `Virtualization`.
* New VM settings go in `VMConfiguration` with defaults in `VMConfiguration.Defaults`, validation in `VMConfigurationValidator`, and a mapping in `VZMachineBuilder`.
* Lifecycle checks go through `VMLifecycle`. Never add an ad-hoc state check in the UI.
* Tests use temporary directories only, and never the user's VM library.
* Unsupported features throw `VMError.capabilityUnavailable` and are reported as `false` in `BackendCapabilities`.
* Keep `CHANGELOG.md` updated.

## Next engineering tasks (in order)

1. ~~Headless kernel boot on the M5~~: done 2026-12-21 (PERFORMANCE.md).
2. Boot the Fedora KDE installer in the app. Verify the display, keyboard, pointer, NAT, installation, detach-media, reboot from disk, and restart persistence.
3. Fix whatever (2) exposes. The EFI boot path, disks, display and the app have not yet run.
4. Integration tests that boot a disposable kernel or initramfs (skipped when `isSupported` is false).
5. Benchmark subsystem (PERFORMANCE.md plan).
6. In-app download of official Fedora images with CHECKSUM and GPG verification.
7. Hypervisor.framework research backend (BACKENDS.md).
