# Changelog

## [Unreleased]

## [0.1.0] — 2026-12-21

### Added
- Swift package with `HypervisorCore`, `HypervisorMonitoring`, `HypervisorVZ`, `hvctl` and `HypervisorApp` targets.
- `VMConfiguration` model with the Fedora KDE defaults (4 vCPU, 6 GiB, 80 GiB sparse disk, EFI, VirtIO NAT, VirtIO GPU, USB input).
- Pure validator against host and backend limits (16 GiB-host aware: keeps 4 GiB for macOS).
- Lifecycle state machine shared by manager, backends and UI.
- VM registry: `.hypervm` bundles, atomic config writes, no-overwrite guarantees, move to Trash.
- Sparse raw disk creation and growth (shrinking refused).
- Boot image inspection: ISO 9660 + El Torito, AArch64 vs x86_64 EFI loader detection, raw GPT, ARM64 `Image`, EFI zboot, gzip, xz.
- Virtualization.framework backend: EFI and direct kernel boot, VirtIO block/net/GPU/console/entropy/balloon/sound, USB install media, SPICE clipboard, pause/resume, graceful and forced stop, save/restore state.
- `hvctl`: info, list, create, inspect, extract-kernel, run (headless serial console), detach-media, boot-kernel.
- SwiftUI app: dashboard, live display, console, creation wizard with SHA-256 verification, settings, host-measured monitoring.
- Host metrics: memory pressure, VM statistics, swap, Virtualization service footprint and CPU.
- `scripts/build.sh` (ad-hoc signing with the virtualization entitlement, `.app` bundle) and CI on macOS (Apple silicon) and Linux.
- 37 unit tests.

### Not yet verified
- No guest has been booted. Every runtime path through Virtualization.framework is untested until it runs on Apple-silicon hardware.
