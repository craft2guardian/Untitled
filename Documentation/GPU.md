# GPU acceleration: plan and status

**Status: no GPU acceleration yet.** Linux guests get Virtualization.framework's
2D VirtIO GPU, and KDE Plasma renders with Mesa llvmpipe on the guest vCPUs.
This page tracks the work to change that and records what has been verified.

## Why a route exists now

`VZVirtioGraphicsDeviceConfiguration` has no acceleration options (scanouts
only, at most one), and that is still true in the macOS 27.3 SDK.

The macOS 27 SDK adds a **custom VirtIO device** API: the app implements a
device's behaviour in its own process, and the framework provides the PCI
transport, feature negotiation and queues:

| API (macOS 27) | Role |
|---|---|
| `VZCustomVirtioDeviceConfiguration` | device ID, PCI class/subclass, queue count, mandatory/optional feature bits, device-specific config bytes, shared memory regions, save/restore opt-in |
| `VZVirtualMachineConfiguration.customVirtioDevices` | attaches them to a VM |
| `VZCustomVirtioDeviceDelegateProvider(deviceQueue:delegate:)` | where the implementation runs (a dispatch queue we own) |
| `VZCustomVirtioDevice` | live device: negotiated features, `queue(at:)`, `guestMemoryMapping(atPhysicalAddress:length:)`, shared memory regions, config updates, reset requests |
| `VZVirtioQueue` / `VZVirtioQueueElement` | pop descriptor chains, read guest buffers, write device buffers, return to the guest |
| `VZVirtioSharedMemoryRegion` | map host memory into a device's shared memory window (page aligned) |

A shared memory window is the piece virtio-gpu needs for blob resources, and
blob resources are what Mesa's **Venus** (Vulkan) driver needs. On the host,
Venus commands can run on **virglrenderer** + **MoltenVK** (Vulkan on Metal).
In the guest, Mesa venus provides Vulkan, and Zink provides OpenGL on top of
it. Both ship in Fedora. libkrun/krunkit run this stack on Hypervisor.framework.
Nobody has shown it on Virtualization.framework yet.

## Stages

Each stage is verified on the M5 before the next one starts.

| # | Stage | Status |
|---|---|---|
| 1 | Custom devices are found by a stock Fedora kernel; data moves both ways through their queues | ✅ verified 2026-12-21 (below) |
| 2 | Our own virtio-gpu, 2D only, drawn in our own Metal view with our own input path | not started |
| 3 | Blob resources through a shared memory region; guest memory mappings | not started |
| 4 | Venus context: virglrenderer + MoltenVK on the host | not started |
| 5 | Fedora KDE on venus/Zink; measure against llvmpipe | not started |

### Display path decision (stage 2)

`VZVirtualMachineView` only shows the framework's own graphics device. A
custom GPU therefore either:

* **replaces the display path**: our Metal view, keyboard and pointer
  forwarding, and resize handling (most work, full control), or
* **renders only**, next to the framework's 2D scanout, copying finished
  frames into it (less work, an extra copy per frame).

The decision will be made with measurements from stage 2.

## Stage 1: what was built and verified

`Sources/HypervisorVZ/CustomVirtio/CustomVirtioProbe.swift` implements two
devices that the Fedora kernel already has drivers for, so the guest needs no
changes:

* **virtio-rng** (device ID 4, PCI `1af4:1044`): fills the buffers the guest
  posts with random bytes, which tests the host → guest path.
* **virtio-console** (device ID 3, PCI `1af4:1043`, one port): records what
  the guest writes, which tests the guest → host path.

They are enabled per run, are never saved in a VM's configuration, and need a
build made with the macOS 27 SDK (Xcode 27):

```bash
hvctl boot-kernel --kernel Image --initrd initrd.img --memory-mib 2048 \
  --timeout 60 --probe-virtio rng,console --probe-capture hvc.txt
```

Results on the M5 (macOS 27.3), with the Fedora 45 pxeboot kernel 7.2.11-300.fc45:

* Both devices were created, and the guest drivers reached DRIVER_OK about
  0.42 s after VM start. Each device negotiated features `0x0000000530000000`:
  bits 28 (indirect descriptors), 29 (event index), 32 (VERSION_1) and
  34 (packed ring). The framework set these itself, apart from VERSION_1,
  which the header documents as always on.
* With `console=hvc1 console=hvc0`, the kernel log went through **our**
  console device: 7900 bytes in 553 queue elements, through to the end of
  boot. That run panicked at the root mount because 1 GiB was too little to
  unpack the 300 MB initramfs ("Initramfs unpacking failed: write error").
  This was a problem with the test setup, not with the devices.
* With 2 GiB, the guest reached systemd and the dracut initqueue, as in the
  boot without probes, and ran for 60 s until the timeout stopped it. The
  rng probe served 768 bytes over 12 requests.
* Learned: the framework's serial console stays `hvc0` and our console
  becomes `hvc1`. Linux attaches its single hvc kernel console to the first
  `console=hvcN` listed.

Not yet exercised: shared memory regions, `guestMemoryMapping`, configuration
updates, save/restore of custom devices. Stage 3 covers them.
