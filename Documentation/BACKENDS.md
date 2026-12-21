# Backends

## VZBackend — Virtualization.framework (production)

Status: implemented. **Compiled on macOS by CI. Not yet run against a real
guest** (see "Verification status" below).

### Configuration mapping (`VZMachineBuilder`)

| HYPERVISOR setting | Virtualization.framework |
|---|---|
| `cpuCount`, `memoryBytes` | `VZVirtualMachineConfiguration.cpuCount`, `.memorySize` |
| `.efi` boot | `VZEFIBootLoader`, NVRAM `VZEFIVariableStore(creatingVariableStoreAt:)` on first boot, then `VZEFIVariableStore(url:)` |
| `.linuxKernel` boot | `VZLinuxBootLoader(kernelURL:)`, `initialRamdiskURL`, `commandLine` |
| platform | `VZGenericPlatformConfiguration` with a persisted `VZGenericMachineIdentifier` |
| disks | `VZDiskImageStorageDeviceAttachment(url:readOnly:cachingMode:synchronizationMode:)` → `VZVirtioBlockDeviceConfiguration` |
| install media | read-only attachment → `VZUSBMassStorageDeviceConfiguration` |
| NAT network | `VZVirtioNetworkDeviceConfiguration` + `VZNATNetworkDeviceAttachment`, `VZMACAddress(string:)` |
| display | `VZVirtioGraphicsDeviceConfiguration` + `VZVirtioGraphicsScanoutConfiguration(widthInPixels:heightInPixels:)` |
| input | `VZUSBKeyboardConfiguration`, `VZUSBScreenCoordinatePointingDeviceConfiguration` |
| serial console | `VZVirtioConsoleDeviceSerialPortConfiguration` + `VZFileHandleSerialPortAttachment` (pipes) |
| entropy / balloon / audio | `VZVirtioEntropyDeviceConfiguration`, `VZVirtioTraditionalMemoryBalloonDeviceConfiguration`, `VZVirtioSoundDeviceConfiguration` + `VZHostAudioOutputStreamSink` |
| clipboard | `VZVirtioConsoleDeviceConfiguration` port named `VZSpiceAgentPortAttachment.spiceAgentPortName` |

The minimum deployment target is macOS 14. It provides
`VZVirtualMachineView.automaticallyReconfiguresDisplay` (window-driven guest
resolution) and machine state save/restore. Every API used exists on macOS 14.

### Lifecycle mapping

| Operation | API | Guard |
|---|---|---|
| start | `start(completionHandler:)` | `canStart` |
| pause / resume | `pause` / `resume` | `canPause` / `canResume` |
| graceful stop | `requestStop()` (guest receives a power-button event) | `canRequestStop` |
| force stop | `stop(completionHandler:)` | `canStop` |
| save state | `saveMachineStateTo(url:)` while paused, into a temp file, then atomic replace | `validateSaveRestoreSupport()` |
| restore state | `restoreMachineStateFrom(url:)` while stopped; the VM ends paused | same |

State comes from KVO on `VZVirtualMachine.state`. Errors come from
`VZVirtualMachineDelegate`.

### Decisions

* **Sparse raw disks.** Created with `ftruncate`. APFS stores them sparsely, and VZ attaches them with no format layer in the I/O path. ASIF images (newer macOS) are not used yet so that macOS 14 keeps working.
* **Disk caching defaults to `.cached` with `.fsync` flushes.** Community reports (e.g. from UTM users) describe Linux file-system corruption with some caching modes on earlier macOS releases. `.cached` is the commonly recommended choice. This is **not yet verified by us**. It can be changed per disk in Settings and needs a measured comparison (PERFORMANCE.md).
* **Installation media as USB mass storage.** Installers see a removable drive. The installed system lives on VirtIO `/dev/vda`.
* **Main-queue VM.** Simpler than a private queue, and the guest does not run on our thread.

### Known limitations

* **No GPU acceleration for Linux guests (yet).** The built-in VirtIO GPU is 2D only, so KDE Plasma renders with Mesa's llvmpipe on the guest vCPUs. Expect desktop effects to cost CPU. Consider fewer effects, or a lower resolution. macOS 27 adds custom VirtIO devices (`VZCustomVirtioDevice`), which makes our own accelerated virtio-gpu possible. The staged plan and verified results are in [GPU.md](GPU.md).
* **No disk snapshots.** Virtualization.framework has no copy-on-write disk snapshot API. Save/restore captures RAM and device state only, and assumes the disk has not changed since.
* **No guest-internal metrics.** Guest CPU, disk and network counters are not exposed. A guest agent (e.g. over vsock) is future work.
* **NAT only.** Bridged networking needs the restricted `com.apple.vm.networking` entitlement.
* **Direct kernel boot needs an uncompressed `Image`.** Fedora's aarch64 `vmlinuz` may be gzip or EFI zboot. `BootImageInspector` detects both and explains what to do. Use EFI boot for Fedora.

### Verification status

| Item | Status |
|---|---|
| Core logic (validation, lifecycle, registry, disks, ISO detection, manager) | 36 unit tests, passing on Linux and macOS CI |
| VZ backend, app and CLI compile against the macOS SDK | CI (`macos-15`, Apple silicon) |
| Booting a guest | **Not yet done.** GitHub's Apple-silicon runners cannot run nested VMs. This needs the target MacBook. |

## HVBackend — Hypervisor.framework (experimental, not started)

Per the specification, work starts only after the VZ backend boots Fedora. The
factory reports this backend as unavailable, and the validator rejects
configurations that select it.

What a Hypervisor.framework backend must supply itself (none of it comes with the framework):

* **vCPU execution:** `hv_vm_create`, `hv_vcpu_create`, `hv_vcpu_run` loops (one thread per vCPU, because a vCPU is bound to the thread that created it), and register state through `hv_vcpu_get/set_reg` / `hv_vcpu_get/set_sys_reg`.
* **Memory:** host allocations mapped with `hv_vm_map`. Guest RAM layout and the device tree or ACPI tables that describe it.
* **Exits:** decoding `HV_EXIT_REASON_EXCEPTION` syndromes (ESR_EL2), data aborts for MMIO, HVC/SMC for PSCI (CPU on/off, system reset).
* **Interrupts:** a GIC. macOS 15 added `hv_gic_*` APIs for an in-kernel GICv3. Earlier releases need an emulated GIC. The current SDK headers must be checked before choosing.
* **Timers:** the virtual timer (`hv_vcpu_set_vtimer_mask`, vtimer exits).
* **Firmware or boot protocol:** either load an ARM64 Linux `Image` directly with a generated device tree (simplest first target), or run EDK2 UEFI firmware (needed for the Fedora installer).
* **Devices:** VirtIO-MMIO or PCI transport, then virtio-blk, virtio-net (with a host networking path, which is the hardest part without vmnet entitlements), virtio-gpu, input and console. All are userspace device models.

Planned increments:

1. A bare-metal AArch64 test payload that writes to an emulated PL011 UART.
2. A Linux `Image` with an initramfs and a generated FDT, on a serial console.
3. VirtIO-blk, then a root file system on disk.
4. Only then, any Fedora compatibility work.

Benchmarks (PERFORMANCE.md) must compare it with VZ on identical guest
configurations before any claims are made. If it cannot beat VZ, or matches
it only at large cost, it stays a research artifact and VZ remains the
product.
