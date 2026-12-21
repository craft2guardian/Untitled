# HYPERVISOR

A native macOS virtualisation app for Apple silicon that runs **Fedora Linux
AArch64 (KDE Plasma)** in hardware-assisted virtual machines. Written in Swift
and SwiftUI. The production backend uses Apple's **Virtualization.framework**,
and an experimental **Hypervisor.framework** backend is planned.

This is a real VM. There is no x86 emulation, no containers and no QEMU
wrapper. The guest is a native ARM64 Linux kernel running on the M-series CPU
through the hypervisor.

## Status (v0.1.0, work in progress)

| Area | State |
|---|---|
| Configuration model, validation, lifecycle state machine | ✅ Implemented, unit-tested (37 tests, Linux and macOS CI) |
| VM library (bundles, sparse disks, no-overwrite guarantees) | ✅ Implemented, tested |
| ISO / raw disk / kernel image detection (rejects x86 media) | ✅ Implemented, tested |
| Virtualization.framework backend (EFI, VirtIO disk/net/GPU/input/console, save/restore) | ✅ Implemented, **compiles on macOS CI**. ⏳ **not yet run against a guest** |
| `hvctl` CLI (create, list, inspect, extract-kernel, run headless, boot-kernel) | ✅ Implemented. ⏳ boot commands need a Mac |
| SwiftUI app (dashboard, live display, console, wizard, settings, monitoring) | ✅ Implemented, compiles. ⏳ not yet exercised by hand |
| Benchmark subsystem | ⏳ Not started |
| Hypervisor.framework backend | ⏳ Research only (see [BACKENDS.md](Documentation/BACKENDS.md)) |

**Important:** the code was written in a Linux container. The macOS parts are
compiled and their unit tests run by GitHub Actions on an Apple-silicon macOS
runner, but those runners cannot run nested VMs. **No guest has been booted
yet.** The first boot needs the target MacBook (see "First boot" below).

## Requirements

* A Mac with Apple silicon (target: MacBook, M5, 16 GB)
* macOS 14 Sonoma or later
* Xcode 16 or later (Swift 6 toolchain), or the matching Command Line Tools

## Build

```bash
scripts/build.sh
```

This builds in release mode, ad-hoc signs both binaries with the
`com.apple.security.virtualization` entitlement (required, and no paid
developer account is needed), and produces:

* `build/HYPERVISOR.app`, the app (`open build/HYPERVISOR.app`)
* `build/hvctl`, the command-line tool

To develop in Xcode, run `open Package.swift`. Builds started from Xcode are
not signed with the entitlement, so use `scripts/build.sh` to run VMs (see
[DEVELOPMENT.md](Documentation/DEVELOPMENT.md)).

Tests (no VM needed, and they run on Linux too):

```bash
swift test
```

## First boot: a real ARM64 kernel (headless)

This is the smallest end-to-end check. It needs no disk and no installer.

1. Download Fedora's AArch64 network-boot kernel and initrd from the official mirror. Replace `<release>` with the current Fedora release:
   `https://dl.fedoraproject.org/pub/fedora/linux/releases/<release>/Everything/aarch64/os/images/pxeboot/vmlinuz` and `initrd.img` from the same directory.
2. Direct kernel boot needs an uncompressed `Image`:
   ```bash
   build/hvctl inspect vmlinuz
   ```
   ```bash
   build/hvctl extract-kernel vmlinuz Image
   ```
3. Boot it, with the serial console on your terminal:
   ```bash
   build/hvctl boot-kernel --kernel Image --initrd initrd.img --cmdline "console=hvc0" --cpus 2 --memory-mib 2048
   ```
   You should see the Linux boot log. Fedora's installer initrd then waits for its installer image, which is expected. Press `Ctrl-]` to stop (press it twice to force).

## Installing Fedora KDE Plasma (graphical)

1. Download the **Fedora KDE Plasma Desktop, ARM aarch64** image from <https://fedoraproject.org/kde/download> along with its `CHECKSUM` file. HYPERVISOR does not ship Fedora.
2. In the app, choose **File › New Virtual Machine…**, select the image, and paste its SHA-256 to verify it. The wizard rejects x86_64 media.
3. Keep the defaults (4 vCPUs, 6 GiB, 80 GiB sparse disk, NAT) and create. The installer starts in the **Display** tab.
4. Install to the VirtIO disk, then shut down.
5. Go to **Settings**, turn off **Installation media › Attach at boot**, and apply. Start the VM again to boot from disk.

If the KDE download is a raw disk image (`.raw.xz`) rather than an ISO, see
[TROUBLESHOOTING.md](Documentation/TROUBLESHOOTING.md#fedora-raw-images).

From the CLI, the equivalent steps are:

```bash
build/hvctl create "Fedora KDE" --iso ~/Downloads/Fedora-KDE-….aarch64.iso
```
```bash
build/hvctl run "Fedora KDE"
```
```bash
build/hvctl detach-media "Fedora KDE"
```

(`run` is headless. Use the app to see the graphical installer.)

## Known limitations

* No 3D acceleration for Linux guests in Virtualization.framework. KDE renders with llvmpipe.
* No disk snapshots. Only save/restore of the whole paused machine is available.
* NAT networking only. Bridged mode needs a restricted entitlement.
* Guest-internal metrics (CPU, disk and network inside the guest) are not collected. Monitoring shows host-measured values only.

More detail: [ARCHITECTURE](Documentation/ARCHITECTURE.md) ·
[BACKENDS](Documentation/BACKENDS.md) · [PERFORMANCE](Documentation/PERFORMANCE.md) ·
[DEVELOPMENT](Documentation/DEVELOPMENT.md) · [TROUBLESHOOTING](Documentation/TROUBLESHOOTING.md) ·
[CHANGELOG](CHANGELOG.md)
