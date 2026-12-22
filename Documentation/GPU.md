# GPU acceleration: plan and status

**Status: experimental, off by default.** Normally Linux guests get
Virtualization.framework's 2D VirtIO GPU, and KDE Plasma renders with Mesa
llvmpipe on the guest vCPUs. A VM can turn on our experimental 3D GPU, which
renders on the Mac's GPU: see [Using it](#using-it). The rest of this page
records how it was built and what has been verified.

## Using it

Needs macOS 27, the macOS 27 SDK, and Fedora with Mesa 26.3.2 or later (the
setup script updates it).

1. **Build the host libraries**, then an app with them inside:

   ```bash
   scripts/build-venus-deps.sh
   HYPERVISOR_GPU_EXPERIMENTAL=1 scripts/build-kosmickrisp.sh
   HYPERVISOR_GPU=1 scripts/build.sh
   ```

   The experimental library build has not been run from scratch yet: the
   tested libraries were built step by step with the same patches.
2. **Turn it on** for one stopped VM: Settings › Experimental 3D GPU in the
   app, or `hvctl gpu NAME on`.
3. **Set up Fedora once**, in a terminal in the VM, then restart the VM:

   ```bash
   sudo mount -t virtiofs hypervisor-gpu /mnt && sudo bash /mnt/gpu-setup.sh install
   ```

`gpu-setup.sh status` shows whether the GPU is in use, and `remove` undoes the
setup. The guest looks for the GPU at every boot, so with the GPU turned off
in the settings it renders in software again. That is also the way out if
the desktop does not come up.

What to expect:

* OpenGL ES 2.0 and OpenGL 2.1 only. Software rendering offers newer versions
  (OpenGL ES 3.2), so a program that needs them does not run on the GPU.
* Up to about 2 GB more memory on the Mac, on top of the VM's own.
* One running VM at a time in the app. A second one should refuse to start
  and say why (not tested yet).
* No saving and restoring of the machine state.
* `/dev/udmabuf` is removed in the guest while the GPU is in use.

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
| 2a | Our own virtio-gpu device model, 2D only, driven by the stock guest driver | ✅ verified 2026-12-21 (below) |
| 2b | Display path decision: replace the framework's display, or render only next to it | ✅ decided 2026-12-21: **render-only** (below) |
| 3a | Blob resources and host memory mapped into the guest through a VirtIO shared memory region | ✅ verified 2026-12-21 (below) |
| 3b | Cost of copying a render-only result to the framework's GPU in the guest | ✅ measured 2026-12-21: copy ≈ 1% of a frame; display paced at 60 Hz (below) |
| 4a | Host stack: virglrenderer with Venus on MoltenVK, built and running on the Mac | ✅ verified 2026-12-21 (below) |
| 4b | Our virtio-gpu drives virglrenderer: Venus capset, CONTEXT_INIT, SUBMIT_3D, fences, host blobs via mapped pointers | ✅ verified 2026-12-21 (below) |
| 4c | Guest Vulkan through Venus: device found, GPU work runs, results correct | ✅ verified 2026-12-21 for transfer work (below); rendering and compute shaders not yet tested |
| 5 | Fedora KDE on venus/Zink; measure against llvmpipe | ◐ 2026-12-22: with experimental patches, the real Plasma session of a live guest composites on the M5 and shows on the VM display: glmark2 2,422 against 149 in software (run 36), and it held up for 12 minutes of opening, loading and killing apps (run 38). OpenGL ES 2.0 / OpenGL 2.1 only. Costs up to 2 GB of host memory |
| 6 | A setting per VM, for installed systems | ◐ 2026-12-22: works in a disposable installed Fedora, under hvctl and in the app (below) |

### Display path (decided in stage 2b)

**Render-only.** The framework's 2D GPU stays as the guest's display:
`VZVirtualMachineView` shows it, resizes it, and feeds the USB keyboard and
pointer. Our virtio-gpu has **no outputs**. The guest renders on it (Venus
later) and presents through the framework's GPU. See stage 2b for why the
other option, replacing the display path, does not work.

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

## Stage 2a: our own virtio-gpu (2D)

The device behaviour is `Sources/HypervisorCore/VirtioGPU/VirtioGPU2D.swift`.
It is plain Swift that works on any platform, and it is unit-tested on Linux
with fake guest memory (`Tests/HypervisorCoreTests/VirtioGPU2DTests.swift`).
`Sources/HypervisorVZ/CustomVirtio/VirtioGPUProbe.swift` connects it to the
framework's queues, and reads guest pages through `guestMemoryMapping`.

* **Commands:** GET_DISPLAY_INFO, RESOURCE_CREATE_2D/UNREF, ATTACH/DETACH_BACKING,
  TRANSFER_TO_HOST_2D, SET_SCANOUT, RESOURCE_FLUSH, and the cursor queue's
  UPDATE/MOVE_CURSOR (the cursor is recorded, not drawn yet). No optional
  features are offered: no virgl, EDID or blob.
* **Untrusted input:** everything the guest sends is checked. IDs, rectangles,
  backing ranges (each must be guest RAM) and overflow are all validated, and
  resources share a 256 MiB host memory cap. The tests cover each rejection.
* **Replaces Apple's GPU:** when enabled, it replaces the framework's GPU,
  because two GPUs would leave the console on whichever one probes first.
  Apple's display view therefore shows nothing. Use `--gpu-snapshot` instead.

```bash
hvctl boot-kernel --kernel Image --initrd initrd.img --memory-mib 2048 \
  --cmdline "console=tty0 console=hvc0" --timeout 40 \
  --probe-virtio gpu --gpu-snapshot fb.png
```

Results on the M5 (macOS 27.3), with the Fedora 45 pxeboot kernel 7.2.11:

* **Detection:** the guest's `virtio_gpu` driver bound to our device at
  `0000:00:07.0` and reported `-virgl -edid -resource_blob -host_visible`,
  1 scanout and 0 capsets. It created `fb0`, and fbcon switched to a
  240×75 colour console.
* **Traffic:** in 40 s, 434 control requests: one GET_DISPLAY_INFO, one
  RESOURCE_CREATE_2D, one ATTACH_BACKING, three SET_SCANOUT, and 214 each of
  TRANSFER_TO_HOST_2D and RESOURCE_FLUSH. Not one error response.
* **Image:** the snapshot was a 1920×1200 B8G8R8X8 image of the guest's boot
  console, with correct colours: systemd's green "OK" and red "***", ending at
  "Job dracut-initqueue.service/start running (33s / no limit)". That is the
  same point the boot reaches with the framework's GPU.
* **Guest memory mapping:** guest framebuffer pages were read through
  `VZCustomVirtioDevice.guestMemoryMapping`, so that API is now exercised.
  Shared memory regions are not yet.

Not measured yet: the host CPU cost per transfer, and the latency from a
guest flush to the screen. Both belong to stage 2b, where there is a screen.

## Stage 2b: the display path

### Tried: replacing the framework's display (`gpu-display`)

* **Built:** `GPUFrameView` draws our scanout and the guest cursor on top of a
  `VZVirtualMachineView`. It ignores events so that input reaches the view
  underneath, and flushes are coalesced to one main-thread refresh at a time.
* **Picture:** headless, through the new `hvctl boot-iso` (a throwaway VM with
  no disk and the live ISO read-only), the Fedora KDE 45 live desktop ran
  entirely on our GPU. In 150 s it sent 804 flushes, 644 SET_SCANOUT
  (page flips), 10 buffers and 6 UPDATE_CURSOR, with no error responses. The
  snapshot shows the full Plasma desktop.
* **Input does not work.** In the app, the guest's picture appeared, but the
  keyboard and mouse did nothing. Over the serial console, the guest still
  had "Apple Inc. Virtual USB Keyboard" and "Virtual USB Digitizer". So the
  framework's view forwards no input to a VM without its own graphics
  device. There is no public API to send input another way.
* **virtio-input is impossible on this API.** The Linux driver queries the
  device by writing `select`/`subsel` into config space and reading back the
  answer. `VZCustomVirtioDevice` gives no notice of config-space writes, and
  its device-specific configuration is static.

This mode remains as `--probe-virtio gpu-display`, for headless snapshots.

### Chosen: render-only (`gpu`)

`--probe-virtio gpu` now offers **zero scanouts**, next to the framework's GPU.
Verified on the M5 with the live ISO:

* The kernel bound both devices. The framework's is `card0`, with the
  `Virtual-1` output and 1 scanout. Ours is `card1`/`renderD129`, and the
  kernel printed **"KMS disabled"**, its native render-only mode.
* The desktop, resizing and input run on the framework's path, unchanged.
* Confirmed in the app (2026-12-21): with `-experimentalDevices gpu`, the live
  desktop shows, and keyboard and mouse work.

What this means for the next stages: a buffer rendered on our device has to
reach the framework's GPU inside the guest. That is a copy through guest
memory (Mesa/KWin multi-GPU, or PRIME with linear buffers). Its cost is
measured in stage 3, before any Venus work.

## Stage 3a: blob resources and host-visible memory (`gpu-blob`)

`--probe-virtio gpu-blob` is the render-only GPU plus three things:

* **Blob resources** (`VIRTIO_GPU_F_RESOURCE_BLOB`), with `blob_alignment` set
  to the host page size, 16 KiB (`VIRTIO_GPU_F_BLOB_ALIGNMENT`; the config
  space grows to 20 bytes).
* **A 256 MiB host-visible region**, shared memory region ID 1, made with
  `VZVirtioSharedMemoryRegionConfiguration`. The framework allows one region
  per device. Host blobs are anonymous `mmap` pages. MAP_BLOB maps them into
  the region with `mapMemory`, and UNMAP_BLOB takes them out.
* **Bare 3D contexts** (`VIRTIO_GPU_F_VIRGL`, no capsets): CTX_CREATE,
  DESTROY, ATTACH and DETACH only. Host blobs need a context. No commands are
  executed yet (SUBMIT_3D answers an error).

What makes it safe, all covered by `VirtioGPUBlobTests` on Linux:

* Map and unmap run one at a time, in the guest's order, so an unmap always
  reaches the region before a later map of the same range.
* A blob's pages are owned by its pending unmap. They are never freed while
  the guest can still reach them, even when the guest releases a blob that
  is still mapped.
* A device reset takes every mapping out of the region.
* Offsets and sizes are checked for alignment, overflow, the region's end
  and overlap with other mappings.
* MAP_BLOB and UNMAP_BLOB answer when the framework's completion arrives.
  Their queue elements are returned then. Replies after a reset are dropped.

`gpu-blob` is a test device. Every new host blob starts with a marker
(`HVHOST`, 0, 0, resource ID, 4 × 0xA5). The report logs the first bytes and
an FNV-1a checksum of each blob when it is unmapped or released. A real
device would hand out zeroed memory.

### Verified on the M5 (live ISO, 2026-12-21)

A Python script in the guest (`scripts/guest/gpu-blob-test.py`) drove the
stock driver through DRM ioctls on `renderD129`. It was typed in over the serial console and run with `sudo`.

* The kernel printed `Host memory window: 0x180000000 +0x10000000`, then
  `+virgl +resource_blob +host_visible +blob_alignment` and `KMS disabled`.
  The negotiated features were 0x0000000530000029.
* `renderD128` (the framework's GPU) reports no 3D, blob or host-visible
  support. `renderD129` (ours) reports all three, with alignment 16384.
* **Host → guest:** the guest's `mmap` of a new host blob read the host's
  marker with the right resource ID. Two blobs mapped at once each showed
  their own marker.
* **Guest → host:** the guest wrote a 64 KiB pattern with FNV-1a
  `f68fe56f9a742325`. When it closed the blob, the host logged the same
  checksum for the same pages.
* 4 maps, 4 unmaps, 8 deferred replies and 0 error responses. All maps
  together took 1,430 µs on the host, about 0.36 ms each. In the guest,
  creating and mapping a 64 MiB blob took 0.9 ms.
* Copy speed, measured with Python slice copies (so a lower bound, not a
  memcpy figure), 5 passes over 64 MiB:

  | Memory | Write | Read |
  |---|---|---|
  | Host blob through the region | 10.24 GB/s | 3.41 GB/s |
  | Guest anonymous memory | 20.55 GB/s | 5.38 GB/s |

  Host-visible memory is slower than guest RAM in this test, about half the
  write speed. The cause is not yet known. One candidate is that host pages
  are touched for the first time during the first pass.

Not checked in this run: whether the live desktop is affected by `+virgl` on
our device. Mesa may try virgl on `renderD129` and fall back, because it
finds no capsets. `gpu` (without blobs) stays the setting for using the
desktop.

## Stage 3b: getting a frame onto the display

With a render-only GPU, a finished frame lives in our device's memory and has
to reach the framework's GPU (`card0`) inside the guest. Stage 3b measured
that path on the M5. The test is `scripts/guest/frame-copy-test.py`: live
ISO, `gpu-blob`, display manager stopped so the script can drive `card0`.

**Zero copy is not possible.** Our blob exports as a dma-buf, but `card0`
refuses to import it (`ENODEV`). The guest kernel's virtio-gpu cannot import
a foreign buffer on a device without blob support, and the framework's GPU
has none. Every frame is therefore copied once by the guest CPU into a
`card0` scanout buffer. Then the framework's host side takes it with
TRANSFER_TO_HOST_2D and RESOURCE_FLUSH (`DIRTYFB`).

Results, 1920×1200 XRGB (9,216,000 bytes per frame), 60 samples each:

| Step | Median | p90 |
|---|---|---|
| Copy host blob → `card0` scanout buffer (same frame each time, cache-warm) | 0.15 ms | 0.15 ms |
| Copy guest RAM → `card0` scanout buffer (for comparison) | 0.15 ms | 0.15 ms |
| Copy host blob → scanout, rotating through 8 frames (74 MB, cache-cold) | 0.19 ms | 0.97 ms |
| `DIRTYFB`, full frame | 16.57 ms | 19.03 ms |
| `DIRTYFB`, 64×64 area | 16.59 ms | 19.71 ms |
| Copy + `DIRTYFB` in a loop | 60.1 frames/s (16.64 ms per frame) | |

What this shows:

* **The copy is cheap:** about 1% of a 60 Hz frame. Reading from host-visible
  memory costs the same as reading guest RAM here.
* **The display path is paced at 60 Hz, whatever the size.** A 64×64 update
  takes as long as a full frame. So the wait is the framework's refresh, not
  the transfer. The guest kernel waits on each update's fence (up to 50 ms),
  which is why one `DIRTYFB` takes a whole refresh interval.
* **The render-only design is viable.** The display costs one cheap copy per
  frame and is capped at 60 frames/s by the framework, which would cap any
  design that uses its display. 3D rendering speed is decided on our device
  (stages 4 and 5).

Seen along the way: with `gpu-blob`, KWin on the live desktop opened
`renderD129` as well as `card0` and `renderD128`. A Plasma app logged Mesa
falling back after trying Zink and failing to load a driver. Whether the
desktop renders differently than with plain `gpu` was not compared.

## Stage 4a: the host stack

### Prior art

libkrun and krunkit, the VM runtime Podman uses on macOS, already run Venus
on Apple Silicon. They use a virglrenderer fork (`slp/virglrenderer`, tag
`0.10.4e-krunkit`, MIT) built for MoltenVK. On macOS that fork exports a
blob's host-visible Vulkan memory as a **mapped pointer**
(`vkMapMemory`, `virgl_renderer_resource_get_map_ptr`) instead of a dma-buf.
libkrun then maps that pointer into the guest's host-visible region. That is
the operation stage 3a built and verified with `mapMemory`. Upstream
virglrenderer 1.3.0 was also checked: it builds Venus only with a render
server process and has no macOS memory path, so the fork is used.

### Build

`scripts/build-venus-deps.sh` builds everything into the ignored
`build/third_party/prefix`. Nothing is installed into Homebrew or system
folders.

| Component | Version | Source |
|---|---|---|
| meson, ninja | 1.11.2, 1.13.2 | pip, in a venv |
| MoltenVK | v1.4.2 | KhronosGroup release `MoltenVK-macos.tar`, sha256 `f95765a6…c4024e` |
| libepoxy | 1.5.10 (`c84bc94`) | github.com/anholt/libepoxy. virglrenderer requires it even without GL |
| virglrenderer | `0.10.4e-krunkit` (`bfec2d2`) | gitlab.freedesktop.org/slp/virglrenderer, `-Dvenus=true -Drender-server=false`, no GL platforms |

### Verified on the M5

* `scripts/host/vk-probe.c` (MoltenVK directly): **Apple M5, Vulkan
  1.3.357**. Memory type 1 is device-local, host-visible, host-coherent and
  host-cached at once (unified memory), in a 16 GiB heap. It has
  `VK_EXT_external_memory_host`, `VK_EXT_external_memory_metal`,
  `VK_KHR_timeline_semaphore` and `VK_KHR_portability_subset`. It has no
  `VK_KHR_external_memory_fd`, `VK_EXT_external_memory_dma_buf`,
  `VK_EXT_image_drm_format_modifier` or `VK_KHR_external_semaphore_fd`.
* `scripts/host/venus-probe.c`: `virgl_renderer_init(VENUS | NO_VIRGL |
  THREAD_SYNC)` succeeds in-process. The Venus capset (ID 4) is 156 bytes,
  max version 0. A Venus context (`context_create_with_flags`) is created
  and destroyed cleanly.

### Risks for 4b and later

* **No dma-buf or fd export.** Every host blob must go through the fork's
  mapped-pointer path. Blob memory comes from MoltenVK, so its page
  alignment has to be checked before `mapMemory` (which needs 16 KiB
  alignment).
* **No DRM format modifiers.** krunkit's users mostly run Vulkan compute. A
  desktop on Zink/Venus (stage 5) may need image features MoltenVK lacks.
  Compute and offscreen rendering come first.
* **Packaging.** The app will need to ship and sign `libvirglrenderer`,
  `libepoxy` and `libMoltenVK`. The Swift package must keep building
  without them (CI), so the link has to be optional.

## Stage 4b/4c: guest Vulkan on the host GPU (`gpu-venus`)

`--probe-virtio gpu-venus` is the render-only GPU with a 3D renderer behind
it. The device model (`VirtioGPU2D` with a `Renderer3D`,
`Sources/HypervisorCore/VirtioGPU/VirtioGPURenderer.swift`) adds:

* the Venus capset (`num_capsets` 1, GET_CAPSET_INFO, GET_CAPSET) and the
  CONTEXT_INIT feature;
* contexts created with a capset. Every guest context gets a fresh renderer
  context ID, so work queued for a destroyed context can never hit a new one
  that reuses the guest's ID;
* SUBMIT_3D, and fences. A fenced command in a renderer context is answered
  only when the renderer signals that fence on its ring (INFO_RING_IDX). A
  later fence on a ring answers the earlier ones.
* host blobs whose memory is the renderer's (a host pointer from
  `virgl_renderer_resource_get_map_ptr`). The pointer is checked for 16 KiB
  alignment before `mapMemory`. A renderer blob is released only after its
  memory is out of the host-visible region. A destroyed context's blobs stay
  mapped until the guest unmaps or releases them (since run 35). The region
  is 4 GiB for this device.

On the host, `VirglRenderer` (HypervisorVZ) opens `libvirglrenderer` with
`dlopen` through a small C shim (`Sources/CVirglShim`). Nothing links it,
so the package builds without it. The library path is
`HYPERVISOR_VIRGL_LIBRARY`, or `build/third_party/prefix/lib/libvirglrenderer.dylib`
under the current directory. Without it, the device offers blobs only and
says why in the report. virglrenderer runs Venus only (`VENUS | NO_VIRGL |
THREAD_SYNC | ASYNC_FENCE_CB`), and fences arrive on its threads and are
moved to the device queue.

### Guest requirement: Mesa 26.3 or later

The device reports a blob alignment of 16 KiB (the host page size). The
guest kernel refuses blobs whose size is not a multiple of it. Mesa 26.2.3,
on the Fedora 45 live ISO, does not read the alignment: it asks for a
128 KiB + 260 byte ring, gets EINVAL, and `vkCreateInstance` fails with
`VK_ERROR_OUT_OF_HOST_MEMORY`. Mesa 26.3 rounds blob sizes up ("venus: honor
the virtio-gpu blob alignment", Mesa MR 44783). Fedora 45 updates ship Mesa
26.3.2, so an updated Fedora 45 needs no changes. The test below ran
`dnf upgrade mesa-vulkan-drivers` in the live session first.

### Verified on the M5 (live ISO, 2026-12-21)

`scripts/guest/venus-vk-test.py` (Python ctypes and the system Vulkan
loader) in the Fedora 45 live session, Mesa 26.3.2, 4 vCPU, 4 GiB:

* Vulkan devices: **Virtio-GPU Venus (Apple M5)**, integrated, API 1.1.357
  as reported to this instance, and llvmpipe. Venus shows one 16 GiB heap and
  the same three memory types as MoltenVK on the host (type 1: device-local,
  host-visible, coherent, cached).
* Device created in 4.7 ms. 64 MiB of host-visible memory allocated and
  mapped in 0.5 ms.
* `vkCmdFillBuffer` over 64 MiB, run on the M5 GPU: the guest reads the
  buffer back through its mapping and **every word is correct**. The first
  fill took 10.15 ms. Over 20 fills the median was 1.56 ms (43 GB/s,
  including submit and fence wait), and every fill's value was visible to
  the guest.
* Empty submit + fence wait round trip: median 73 µs, p90 92 µs (200 runs).
* Guest CPU on the mapped memory: write 48.1 GB/s, read 4.6 GB/s.
* Host report: 469 SUBMIT_3D, 223 fences signaled, 4 renderer blobs (73 MiB)
  mapped and unmapped, 9 contexts created and destroyed, **no error
  responses**.

Not yet tested: graphics pipelines and compute shaders (stage 5 starts
with them), and whether Zink on Venus can run the desktop.

## Stage 5: OpenGL through Zink on Venus

### Runs 1 and 2: Zink has no external memory (live ISO, Mesa 26.3.2, 2026-12-21)

`scripts/guest/zink-gl-test.py` renders offscreen with EGL surfaceless and
OpenGL ES 3. It checks pixels read back and times a fragment-heavy shader
and a blended fill-rate test at 1920×1080.

* With `MESA_LOADER_DRIVER_OVERRIDE=zink` Mesa first logged `ZINK: failed to
  choose pdev`. Zink matches its Vulkan device to the DRM render node
  through `VK_EXT_physical_device_drm` (Venus has it), and it skips the match
  only when there is a single Vulkan device. llvmpipe is a second one.
* With the loader limited to the Venus driver (`VK_DRIVER_FILES=…/virtio_icd.aarch64.json`),
  Zink created its Venus instance and device (the host saw 8 more renderer
  blobs) and then gave up without an error message. Mesa fell back to
  llvmpipe both times.

One cause is in `zink_drm_create_screen` (Mesa 26.3.2): a Zink screen on a
DRM device (GBM, EGL, DRI) **requires `VK_KHR_external_memory_fd`** and
fails silently (`debug_printf`) without it. Venus offers that extension
only when the host Vulkan can export memory as an fd or dma-buf. MoltenVK
cannot. The guest test reported, for the Venus device: no
`VK_KHR_external_memory_fd`, no `VK_EXT_external_memory_dma_buf` and no
`VK_EXT_image_drm_format_modifier` (90 device extensions in all).

### Runs 3 and 4: emulated external memory (`scripts/patches`)

`scripts/patches/virglrenderer-apple-external-memory.patch` changes the
krunkit fork's Venus renderer, on macOS only:

* it adds `VK_KHR_external_memory_fd` and `VK_EXT_external_memory_dma_buf`
  to the extensions the guest sees, and removes them again from the
  guest's `vkCreateDevice` before MoltenVK gets it;
* it answers the guest's external buffer query as exportable (not
  importable);
* it clears the fd and dma-buf handle types from buffer, image and
  allocation requests before they reach MoltenVK. An exported allocation
  then goes through the fork's existing macOS path: the memory is mapped
  and the mapping becomes the blob's host pointer.

Only host-visible memory can be exported this way. MoltenVK's memory type
0 (device-local only) cannot. `scripts/build-venus-deps.sh` applies the
patch and rebuilds when needed.

`scripts/guest/zink-req-test.py` asks the Venus device for what Zink
checks. Run 4 (patched renderer, Venus driver only):

| Check | Result |
|---|---|
| physical devices | 1 |
| DRM node reported | render 226:129 (renderD129, our GPU), primary 226:1 |
| `vkCreateDevice` with `VK_KHR_external_memory_fd`, `VK_EXT_external_memory_dma_buf`, `VK_KHR_external_semaphore_fd` | succeeds |
| external buffer query, dma-buf and opaque fd | exportable |
| 4 MiB buffer, exportable allocation, `vkGetMemoryFdKHR` (dma-buf) | succeeds; the dma-buf is 4 MiB |
| dma-buf mapped in the guest | **matches the bytes written through `vkMapMemory`** |
| timeline semaphores | yes |
| calibrated time domains | device, clock_monotonic, clock_monotonic_raw |
| **robustness2 `nullDescriptor`** | **0 — fails** |

So the guest can now export Venus memory as a dma-buf. Zink still fell
back to llvmpipe in runs 3 and 4, without an error message.

### Blocked on MoltenVK: no `nullDescriptor`

Zink refuses to create a screen without the `nullDescriptor` feature of
`VK_EXT_robustness2` (`zink_screen.c`: "Zink requires the nullDescriptor
feature of KHR/EXT robustness2"). The host probe (`scripts/host/vk-probe.c`)
shows that **MoltenVK 1.4.2 on the M5 does not offer it**:
`robustBufferAccess2 0 robustImageAccess2 1 nullDescriptor 0`. Venus only
passes on what the host driver has.

The renderer cannot work around that by claiming the feature. Zink binds
null descriptors for unused slots all the time, and MoltenVK does not
handle them, so the result would be undefined. That was not done.

Zink also printed no `nullDescriptor` message in runs 3 and 4, so it may
stop at an earlier check as well. Release builds of Mesa compile out
Zink's `debug_printf`, and that was not narrowed down further.

**So, with MoltenVK as the host driver, OpenGL and the KDE desktop cannot
use the host GPU through Zink. Only Vulkan programs can (stage 4c).**

### llvmpipe baseline (for later comparison)

All runs below rendered on llvmpipe, including those that asked for Zink.
They are a CPU-rendering baseline only, 4 vCPU:

| Run | Heavy shader, 1920×1080 | 20 blended layers, 1920×1080 | `glReadPixels` 1920×1080 |
|---|---|---|---|
| 1: asked for Zink, fell back | 44.5 frames/s | 25.3 frames/s | 0.24 ms |
| 2: asked for Zink, Venus driver only, fell back | 45.5 / 44.2 frames/s | 25.8 / 25.1 frames/s | 0.25 ms |
| 2: `LIBGL_ALWAYS_SOFTWARE=1` | 43.5 / 38.8 frames/s | 24.5 / 21.5 frames/s | 0.25 ms |
| 3 (patched): asked for Zink, fell back | 34.1 frames/s | 17.0 frames/s | 0.25 ms |
| 3 (patched): `LIBGL_ALWAYS_SOFTWARE=1` | 34.8 frames/s | 16.3 frames/s | 0.27 ms |
| 4 (patched): asked for Zink, fell back | 45.5 frames/s | 25.8 frames/s | 0.24 ms |

Every run read back correct pixels. These runs used the same renderer, so
the spread between them (34.1–45.5 frames/s) is run-to-run variation. Run
3 was slower throughout, including its software-only rows.

## Stage 5 on KosmicKrisp

KosmicKrisp is Mesa's own Vulkan driver for Metal. It is an ICD, so it
needs the Khronos Vulkan loader. `scripts/build-kosmickrisp.sh` builds
Mesa 26.3.2's KosmicKrisp, Vulkan-Headers and Vulkan-Loader v1.4.372 and
virglrenderer into `build/third_party/prefix-kk` and `prefix-kk13`.

### Host probe (`scripts/host/vk-probe.c`)

| | MoltenVK 1.4.2 | KosmicKrisp (Mesa 26.3.2) |
|---|---|---|
| Vulkan version | 1.3 | 1.4.363 |
| robustness2 | robustBufferAccess2 0, robustImageAccess2 1, **nullDescriptor 0** | robustBufferAccess2 1, robustImageAccess2 1, **nullDescriptor 1** |
| memory types | 3 (0x1, 0xf, 0x11) | 1 (0xf: device-local, host-visible, coherent, cached; 12124 MiB heap) |
| device extensions | — | 146 |

KosmicKrisp also has no `VK_KHR_portability_subset`. It **does not
advertise `VK_EXT_transform_feedback`**: not in 26.3.2, and not in Mesa
main as of 2026-12-16 (00db82fb). `VK_EXT_custom_border_color` is only
offered with `MESA_KK_EXPERIMENTAL=custom_border`.

### Run 5: the krunkit fork on KosmicKrisp

The krunkit fork links MoltenVK directly. With
`scripts/patches/virglrenderer-vulkan-library.patch` it linked the loader
instead (the host probe: init 0, capset 156 bytes, context created).

In the guest, `zink-req-test.py` passed every check, `nullDescriptor`
included. Venus reported Vulkan 1.3.0, 99 device extensions and a single
12124 MiB memory type (0xf). Vulkan workloads ran:

| Measure | Run 5 (fork, KosmicKrisp) | Stage 4c (fork, MoltenVK) |
|---|---|---|
| 64 MiB GPU fill, first (correct) | 31.44 ms | — |
| 64 MiB GPU fill, median | 1.19 ms (56.5 GB/s) | 1.56 ms |
| submit to fence, median / p90 | 70 / 80 µs | 73 µs |
| CPU write / read, mapped memory | 38.5 / 3.4 GB/s | — |

Zink still fell back to llvmpipe without a message. A gdb session in
the guest to find where was not possible: gdb stops at `run` with "Unable
to fetch SVE/SSVE vector length". Reading Mesa 26.3.2's `zink_screen.c`
showed that Zink also requires `VK_KHR_maintenance5` unless the device
reports Vulkan 1.4. The fork's Venus protocol is older than
maintenance5, so Venus could not offer it.

### Runs 8–11: virglrenderer 1.3.0 with the in-process Venus context

Upstream virglrenderer 1.3.0 knows maintenance5 and Vulkan 1.4, but runs
Venus only in its separate render server, which shares memory by fd.
`scripts/patches/virglrenderer-1.3.0-macos/` ports the fork onto 1.3.0
as seven patches (`git am`):

1. a `render-server` meson option, so Venus builds without it (ours);
2. – 5. the krunkit fork's nanosleep, in-process Venus context, macOS
   map-sharing model and a cast (Sergio Lopez, conflicts resolved);
6. the API changes between the fork and 1.3.0: the capset ID, the
   two-argument `vkr_get_capset`, no SHM import on macOS, and Map/Unmap
   through the device's dispatch table (ours);
7. the external-memory emulation of runs 3 and 4 (ours).

It is built with `-Dvulkan-dload=false` (the default dlopens
`libvulkan.so.1`, a Linux name) and linked to the loader. The series
was checked to reproduce the tested tree exactly. Host probe: init 0,
capset 160 bytes (Venus protocol 1.4.334), context created.

Run 8, in the guest:

* `zink-req-test.py`: every check passed. Venus now reports Vulkan
  1.4.334 and 137 device extensions.
* Vulkan workloads: 64 MiB fill first 13.75 ms (correct), median 1.46 ms
  (46.0 GB/s); submit to fence median 70 µs, p90 78 µs; CPU write / read
  50.6 / 4.7 GB/s.
* **Zink created a screen on Venus.** It warned that
  `VK_EXT_custom_border_color` was missing. Creating an OpenGL ES 3
  context failed (`EGL_BAD_MATCH`, 0x3009).

Run 9 added `MESA_KK_EXPERIMENTAL=custom_border` on the host, and the
warning went away. The renderer string was `zink Vulkan 1.4(Virtio-GPU
Venus (Apple M5) (MESA_KOSMICKRISP))`. Zink offered OpenGL ES 2.0
(GLSL ES 1.0.16) and OpenGL 2.1 (GLSL 1.20). ES 3 still failed.

The cause is transform feedback. Without `VK_EXT_transform_feedback`
Zink has no stream-output buffers, so it limits itself to OpenGL 2.1 and
ES 2.0. KosmicKrisp does not offer the extension, so this limit holds on
this host stack until KosmicKrisp adds it.

### Zink against llvmpipe, OpenGL ES 2.0 (run 11)

`zink-gl-test.py` now falls back to an ES 2.0 workload (GLSL ES 1.00)
when there is no ES 3 context. Every frame it times can be checked
against a CPU reference: the heavy shader at 8 points, and 20 blended
layers against the exact sum. In run 11 **every check matched**, for
both Zink runs and both llvmpipe runs. 1920×1080, 4 vCPU:

| Measure | Zink run 1 | Zink run 2 | llvmpipe run 1 | llvmpipe run 2 |
|---|---|---|---|---|
| heavy shader, one frame at a time including readback (median of 20) | **3.22 ms** | **3.17 ms** | 117.46 ms | 122.03 ms |
| 20 blended layers, per frame | **0.77 ms** | **0.44 ms** | 38.40 ms | 39.21 ms |
| `glReadPixels` | 0.77 ms | 0.76 ms | 0.25 ms | 0.24 ms |

So the heavy shader runs about 37 times faster on the M5 than on
llvmpipe, and blending about 50–90 times faster. Reading pixels back
costs 0.5 ms more through Venus.

The test also times the heavy shader as a batch of 60 frames with no
readback between them. Zink took 0.07–0.09 ms per frame there, against
21–23 ms for llvmpipe. **That Zink number is not a valid measure.** Each
of those frames is one opaque full-screen draw. Apple's tile-based GPU
can discard hidden surfaces, so it probably shades only the last of the
60 draws. The one-frame-at-a-time row is the one to use.

Host counters for run 11: 329 SUBMIT_3D, 126 fences, 19 renderer blobs
(61,964,288 bytes), 10 contexts created and destroyed, no error lines.

## Stage 5: KWin on Zink, OpenGL ES 2.0 (runs 12–17)

Can KDE's compositor run on Zink with ES 2.0? KWin 6.8.1 asks for an
ES 2.0 context and accepts it. `scripts/guest/kwin-zink-test.sh` starts
a nested headless KWin (`kwin_wayland --virtual`, 1920×1080) in the live
ISO with Mesa 26.3.2, once on Zink (`KWIN_RENDER_NODES=/dev/dri/renderD129`,
`MESA_LOADER_DRIVER_OVERRIDE=zink`) and once on llvmpipe. In each it opens
Konsole and takes Spectacle screenshots. It runs glmark2-es2-wayland as a
client and counts the frames KWin presents (`KWIN_LOG_PERFORMANCE_DATA`).
`scripts/guest/zink-gbm-test.py` tests the buffer path alone: it
allocates a GBM buffer on renderD129, renders into it, exports it as a
dma-buf and imports it again.

**Result: KWin composites on Zink but shows nothing.** KWin picks
renderD129, initialises OpenGL ES 2.0 compositing on
"zink Vulkan 1.4(Virtio-GPU Venus (Apple M5) (MESA_KOSMICKRISP))" and
reports it in `supportInformation`. Every frame then fails with "Failed
to find a working output layer configuration: Rendering a layer failed".
It presented **0 frames** in every Zink run that counted them (13, 15 and 17). Spectacle's screenshots come
from an offscreen render, so they look normal and do not show this.

Each run removed one cause and exposed the next:

| Run | virglrenderer | What failed | Change |
|---|---|---|---|
| 12 | 0001–0007 | The host cannot import a resource that another context exported (on macOS it is a mapped pointer, not a dma-buf) | 0008: import such resources through the Metal heap behind the pointer (`VK_EXT_external_memory_metal`) |
| 13, 14 | + 0008 | Zink turns off dma-buf import and export without `VK_EXT_queue_family_foreign`. EGL then has no `EGL_EXT_image_dma_buf_import`, KWin's dma-buf format table is empty, and glmark2's `eglInitialize` fails (0x3001) | 0009: offer the extension to the guest and turn `VK_QUEUE_FAMILY_FOREIGN_EXT` into `VK_QUEUE_FAMILY_EXTERNAL` in barriers |
| 15 | + 0009 | Import now works (66 dma-buf formats, glmark2 starts). Export does not: `gbm_bo_get_fd` returns −1. Zink exports a shared image only if it was allocated LINEAR, or if the driver has `VK_EXT_image_drm_format_modifier` | 0010 (experimental, below): offer the extension with `DRM_FORMAT_MOD_LINEAR` only |
| 16, 17 | + 0010 | Zink now has the extension, and KWin's Vulkan path accepts the Venus device. Export still fails | none: a host driver limit (below) |

**The blocker.** A shared buffer that KWin or a client renders into
must be a LINEAR colour attachment on the host. KosmicKrisp refuses that
on purpose. Measured with `scripts/host/kk-linear-probe.c` on the M5, no
format tested (B8G8R8A8, R8G8B8A8, B8G8R8A8_SRGB, A2R10G10B10,
R16G16B16A16_SFLOAT, R8) has the colour-attachment feature with LINEAR
tiling. With OPTIMAL tiling they all have it. A LINEAR image with colour-attachment usage returns
`VK_ERROR_FORMAT_NOT_SUPPORTED`. The driver's source gives the reason:
it implements input attachments as texture arrays, Vulkan ties colour
attachments to input attachments, and Metal allows no arrays of linear
textures (`kk_image.c`, Mesa 26.3.2).

**What does work on Zink, in a nested KWin (run 15, repeated in run 17).**
glmark2-es2-wayland renders on Zink, and `--validate` passes every scene
it can check. Six scenes cannot be checked and report "Unknown": cel,
ideas, jellyfish, terrain, shadow and refract. llvmpipe gives the same
six. KWin then disconnects glmark2 with "importing the supplied dmabufs
failed", so the timed run ends in its first scene. The glmark2 scores
printed in those Zink runs (622, 570) are therefore **not valid
measures**.

**llvmpipe baseline (run 13), same nested KWin, 1920×1080, 4 vCPU.**
`--validate`: the same pass and "Unknown" results as Zink.

| glmark2-es2-wayland, fullscreen, no vsync | FPS | ms per frame |
|---|---|---|
| build (use-vbo=true) | 242 | 4.148 |
| texture | 231 | 4.329 |
| effect2d | 131 | 7.679 |
| desktop | 26 | 39.811 |
| score | 156 | |

During that run, KWin on llvmpipe presented 1,497 frames in 33.8 s
(44.2 per second) and used 26.4 s of CPU (78% of one core).

**Run 16 anomaly (not explained).** With 0010, run 16 stopped after
about 510 s. In that time, the host saw 750,480 renderer blobs of
1,998,848 bytes each (1.5 TB in all) created, mapped, unmapped and
freed. The last guest output before the stop was the start of the
nested-KWin Zink test. Then `mapMemory` for a blob failed ("An unsupported
operation") and Virtualization.framework stopped the VM with "Internal
Virtualization error". Mapped regions never piled up: maps and unmaps
differed by 39. The guest's output was lost because the test piped it
through a block-buffered `grep`, which is now line-buffered. Run 17 used
the same libraries and command with virtio-gpu command tracing
(`TRACE=1`). It saw no churn. With KWin alone, 141 commands were queued in
8 s, most of them the live session's own display updates. During
glmark2 `--validate`, 1,285 were queued, and the whole run created 140
blobs. Because
of this run, 0010 is kept out of the default patch series.

Host counters, runs 15 and 17: 700 and 652 SUBMIT_3D, 139 and 140
renderer blobs, 14 contexts, no error lines.

**The real session would need more.** This was a nested KWin. A KWin
driving the real display renders on the display's own device (card0).
In KWin 6.8.1's source (`findCompatibleRenderDevice`), a render node is
paired with a display only if both are on the same PCI device. So even
a working Zink would not be used for card0 without changes to KWin.
This comes from reading the source; it was not tested.

### Patches 0008–0010

* `0008` and `0009` are in `scripts/patches/virglrenderer-1.3.0-macos`
  and `scripts/build-kosmickrisp.sh` applies them. Applying 0001–0009 to
  1.3.0 gives exactly the tested tree.
* `0010` is in its `experimental/` folder, which the build script does
  not apply. It does what it claims: Zink and KWin see
  `VK_EXT_image_drm_format_modifier` with LINEAR. It cannot help until
  the host driver renders to linear images, and run 16 ended as described
  above while it was applied.

### Runs 18 and 19: linear render targets in KosmicKrisp (experimental)

`scripts/patches/mesa-26.3.2-kosmickrisp/0001-kosmickrisp-experimental-linear-render-targets.diff`
adds a KosmicKrisp experimental flag, `linear_render_target`
(`MESA_KK_EXPERIMENTAL=custom_border,linear_render_target`). With the
flag set, LINEAR images get `COLOR_ATTACHMENT` and blending, and image
views of linear images skip the 2D-array view that input attachments
use. LINEAR is still refused for depth/stencil and input attachments.
Zink does not ask for input-attachment usage on shared linear images.
`scripts/build-kosmickrisp.sh` does **not** apply this patch; it was
applied by hand to the Mac's Mesa tree for these runs.

`kk-linear-probe` on the patched driver, with the flag set:

| Query | Stock | Patched, flag on |
|---|---|---|
| LINEAR format features (B8G8R8A8_UNORM) | 0x1d403, no colour attachment | 0x1dd83, colour attachment and blend |
| LINEAR colour + sampled + transfer image | −11 (format not supported) | 0 (supported) |
| Same, mutable format | −11 | 0 |
| Same, plus input attachment | −11 | −11 |

Runs 18 and 19 used virglrenderer 0001–0010 with this driver.

* `zink-gbm-test.py`: `gbm_bo_get_fd` still **fails**. Why is not known
  yet.
* glmark2 `--validate` on Zink passes, and the KWin log no longer shows
  "importing the supplied dmabufs failed". Client buffers allocated with
  modifiers now import into KWin.
* KWin still presented no frames before glmark2 started.
* In both runs the guest stopped producing output at the start of the
  timed fullscreen glmark2 run (about 5 minutes in). In run 18 `hvctl`
  ended with SIGKILL (exit 137) before its own timeout. The sender is
  not known, and the macOS log has no memory-pressure (jetsam) entry for
  it. In run 19, `sample` of `hvctl` during the stall showed every thread
  idle. The main thread was in its run loop, and every Venus ring, ring
  monitor and queue thread was waiting on a condition variable, so the
  host had no work queued. The Virtualization.framework process was at
  27% CPU, so the guest was still running. Run 19 ended at its 600 s
  timeout, with no error lines on the host. Host counters: 9,256
  SUBMIT_3D (652 in run 17), 145 renderer blobs (208 MB), 15 contexts,
  4,489 fences signalled. No guest output after the stall says what the
  guest was doing.

**Run 16, crash report.** The macOS crash report for run 16 shows
EXC_BREAKPOINT (SIGTRAP) in Virtualization.framework's VM XPC process,
inside an XPC event handler. That is a framework assertion, not a crash
in our code or in virglrenderer.

### Runs 20–26: the export works, KWin still presents nothing

Host stack: virglrenderer 1.3.0 with 0001–0012 (0010 from `experimental/`)
and KosmicKrisp with the second version of the linear-render-target diff,
run with `MESA_KK_EXPERIMENTAL=custom_border,linear_render_target`.
`HYPERVISOR_GPU_EXPERIMENTAL=1 scripts/build-kosmickrisp.sh` builds this
stack into separate folders.

* **No Venus log reached stderr before.** The in-process Venus context
  dropped every log message, so `VIRGL_LOG_LEVEL` had no effect on it.
  Patch 0012 prints them.
* **Why the export failed (run 20).** On export Zink re-creates the image
  as LINEAR with usage 0x80097, which includes INPUT_ATTACHMENT. With the
  first diff, KosmicKrisp refused every LINEAR query with that usage
  (`VK_ERROR_FORMAT_NOT_SUPPORTED`).
* **Run 21.** Allowing that usage reached a Metal assertion: KosmicKrisp
  makes images with INPUT_ATTACHMENT usage 2D-array textures, and Metal
  has no linear array textures. Under the flag, the second diff keeps
  linear images 2D. Reading such an image as an input attachment is not
  supported. `scripts/host/kk-linear-render.c` clears a LINEAR colour
  attachment with that usage and reads it back on the CPU. On the M5 it
  passes with the second diff (0 of 65,536 pixels differ) and aborts at
  bind without it.
* **Run 22.** `zink-gbm-test.py` passes every check ("ZG done: 0 failed").
  `gbm_bo_get_fd` gives a dma-buf with stride 1024 and modifier LINEAR.
  EGL imports it, and a child process with its own Venus context imports
  it and reads the right colour.
* **Runs 23 and 24, KWin crash.** "cannot import res_id 33: no Metal heap
  recorded". The exporting context freed its memory (vkFreeMemory) before
  the importer looked the heap up, and the recorded mapping went with it.
  Patch 0011 keeps an exported memory's mapping and heap alive until both
  the memory and its blob resource are released.
* **Runs 25 and 26.** KWin no longer crashes, and glmark2 `--validate`
  runs (1,237 commands). KWin still presents 0 frames. In the timed
  fullscreen glmark2 run, glmark2 waits in the kernel in
  `drm_syncobj_timeline_wait` (a watchdog in `kwin-zink-test.sh` now
  prints the kernel stacks). The KWin log has
  `ZINK: vkCreateImage failed (VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT)`
  three times, and the host logged the same three times: "linear image
  layout mismatch: wanted offset 0 pitch 3328, host offset 0 pitch 3200".
  An 800-pixel-wide BGRA buffer has 3,200-byte rows. 3,328 is 3,200
  rounded up to 256, which matches the stride alignment Mesa's Vulkan WSI
  uses for linear buffers it shares (not checked against the source in
  this session). Patch 0010 drops the requested layout and checks the
  host one, and KosmicKrisp always picks its own pitch, so KWin cannot
  import these client buffers.

### Run 27: KWin presents frames rendered on the M5

Two changes, both experimental:

* The KosmicKrisp diff (third version) lets a single-plane LINEAR image
  take the row pitch of a chained
  `VkImageDrmFormatModifierExplicitCreateInfoEXT` (modifier LINEAR,
  offset 0), under the `linear_render_target` flag. The pitch must be at
  least KosmicKrisp's own and a multiple of Metal's linear alignment.
  KosmicKrisp does not offer `VK_EXT_image_drm_format_modifier`, so only
  a host that chains this struct itself, like 0013, uses it.
* virglrenderer 0013 (`experimental/`, needs 0010) keeps that struct
  chained when it turns a DRM-modifier image into a LINEAR one. 0010's
  layout check stays: a driver that ignores the struct still gets
  refused.

On the host, `kk-linear-render 1280` and `kk-linear-render 3328` (256×256
image) get the requested pitch and pass the readback with 0 of 65,536
pixels wrong. `kk-linear-render 1028` is refused with
`VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT`.

In the guest (run 27):

* `zink-gbm-test.py`: 0 failed. The host logged no layout mismatch.
* glmark2 `--validate` ran (1,294 commands).
* **In the timed fullscreen glmark2 run, the nested KWin presented 105
  frames in 180.4 s (0.6 per second)**, using 13.59 s of CPU. Its
  screenshot (1920×1080) shows glmark2's first scene, the horse of
  `build`, composited by KWin. This is the first time a client frame
  rendered on the M5 through Zink, Venus and KosmicKrisp was composited
  by KWin on the same path.
* glmark2 got no further than that first scene. After 150 s, glmark2's
  main thread and Zink's threads waited on futexes, and its WSI thread
  (`vn_wsi`) was in `poll`. KWin's log has
  `zink: couldn't allocate memory: heap=0 size=1743872` twice. The host
  logged no error for it (virglrenderer does not log failed
  allocations), so the cause is not known yet. The Venus shared memory
  region is 4 GiB and held 249 MB of blobs (154 created, 141 released).
* Before glmark2, the test counted 0 presented frames with only Konsole.
  That was a counting error (run 33, below).
* Host counters: 35,505 SUBMIT_3D, 17,414 fences signalled, 14 contexts.
  The run ended at its 720 s timeout.

### Runs 28 and 29: where the allocation fails, and a host memory kill

*Runs 31 to 33 below explain most of this. The guess about undersized
buffers was wrong.*

* **The failing allocation is refused in the guest.** With a host build
  that logs every failed `vkAllocateMemory` (and the exporter's size for
  imports), run 28 logged none, while Zink in KWin logged
  `couldn't allocate memory: heap=0 size=1743872` four times. So the
  guest's Venus driver refuses it before anything reaches the host.
  1,743,872 = 3,328 × 524. `VN_DEBUG=result` printed nothing in this
  guest (Mesa probably filters its info-level messages). Run 28's ZG
  test ran on llvmpipe because the feed skipped the guest's Mesa
  upgrade step; that failure was the test setup, not the stack.
* **Host trace (run 29, `VKR_APPLE_TRACE=1`).** KWin asked the host for
  two 800×524 images with pitch 3328, which need 1,743,872 bytes. The
  host logged no 1,743,872-byte export. The closest were two exports of
  1,736,704 bytes, 7,168 bytes short. Mesa's Venus driver refuses a
  dma-buf import whose blob is smaller than the requested size, which
  fits, but which client made those buffers is not confirmed: Konsole's
  Wayland log (now in `kwin-zink-test.sh`, `KONSOLE_WAYLAND_DEBUG=1`)
  was lost when the run was killed.
* **Frames.** In run 29, KWin presented 213 frames in 197 s (1.1 per
  second) during the glmark2 run, with 0.82 s of KWin CPU. Run 28
  presented none. Like run 27, glmark2 did not get past its first scene.
* **Run 29 was killed by macOS.** At about 12 minutes, the kernel killed
  hvctl "due to low-swap": hvctl had "greater than 50% of compressed
  memory". Safari's WebKit processes restarted in the same second. So
  this stack leaks host memory, a lot of it, and runs must not go on
  without a memory guard. Where the memory goes is not measured yet.
  Run 27 ran its full 720 s and was not killed.

### Runs 30 to 33: the fence bug, and KWin at full speed

From run 30 on, a script on the Mac samples hvctl's memory about every
5 s and stops it above 6 GB. It never had to.

**Run 30: hvctl crashed** (SIGSEGV) at about 230 s, at 421 MB. The crash
report shows a write to address 0 in `venus_state_cb_retire_fence`, on a
Venus queue thread. The in-process Venus context (patch 0003, ported from
krunkit) had two bugs there:

* Its fence lists had no lock, although fences are queued on the device's
  thread and retired on the Venus queue threads.
* Each queued fence has a per-ring sequence number, but the retire
  callback compared it with the global fence ID. One finished fence could
  therefore also signal later ones that were still pending.

Patch **0014** (main series) locks the lists and hands the sequence number
to vkr. The lock is never held across calls into vkr or the device.

**Timings taken before 0014 may be too short** where they relied on
fences, because a fence could signal early. That covers this file's
earlier Zink and Venus numbers on virglrenderer 1.3.0. They have not been
measured again. Pixel checks are not affected.

**Runs 31 and 32, with 0014.** Same nested KWin and scenes as the llvmpipe
baseline (run 13), 1920×1080, 4 vCPU:

| glmark2-es2-wayland, fullscreen, no vsync | Run 31 FPS | Run 32 FPS | llvmpipe FPS (run 13) |
|---|---|---|---|
| build (use-vbo=true) | 2,756 | 2,892 | 242 |
| texture | 2,500 | 2,535 | 231 |
| effect2d | 2,592 | 2,661 | 131 |
| desktop | 870 | 905 | 26 |
| score | 2,178 | 2,247 | 156 |
| KWin frames presented | 1,726 in 33.3 s (51.9/s) | 1,829 in 33.3 s (54.9/s) | 1,497 in 33.8 s (44.2/s) |
| KWin CPU | 15% of one core | 16% of one core | 78% of one core |

* FPS is what glmark2 rendered; KWin shows at most 60 frames per second.
* Both runs lasted the full 720 s. hvctl peaked at 408 MB and 266 MB and
  did not grow over time. Run 31 signalled 143,503 fences.
* glmark2's stall and the ~1 frame per second of runs 27 to 29 are gone.
* The memory growth of run 29 did not come back. The unlocked lists are a
  likely cause but this is not proven: run 29 left no memory profile.
* Run 31's glmark2 screenshot shows the effect2d scene. Its lower part is
  black and its checksum does not match, so it was probably damaged on
  the serial console.

**The failing 800×524 allocation is harmless.** Konsole's Wayland log
shows two `wl_shm` (shared memory) buffers of exactly 800×524 with stride
3,328. KWin tries to import them through `/dev/udmabuf`; that is guest
memory, which Venus cannot import. Without `/dev/udmabuf` (run 32,
`NO_UDMABUF=1`) the error is gone. In both cases Konsole is drawn, so
KWin falls back to copying the window.

**Run 33: Konsole's frames were always counted wrong.** KWin buffers its
frame log. With only Konsole, the test counted 0 frames while KWin ran and
20 after it had exited (llvmpipe: 0, then 13), with no "Rendering a layer
failed" in the log. So the zero counts before glmark2 in earlier runs say
nothing, and other small counts can be too low. Runs 13 to 17 really did
fail: their KWin logs have the layer error for every frame.

### Runs 34 to 36: the real Plasma session

`scripts/guest/plasma-session-test.sh` restarts a live guest's own Plasma
session with KWin and the apps on Zink. KWin renders on our GPU
(`KWIN_RENDER_NODES=/dev/dri/renderD129`) and shows on `card0`. By its source,
it then reads each frame back and copies it into a `card0` buffer. The
test counts display flushes in the guest kernel, and `scanout-grab.py` reads
the picture from `card0`'s own framebuffer.

* **Run 34 measured nothing.** The serial login kept the old session's KWin
  alive. The script now stops it and checks for a new one.
* **Software baseline (run 35),** real session, 1920×1200, 4 vCPU: glmark2
  score 149, 39.1 display flushes per second during glmark2, KWin at 66% of
  one core. No flushes while the desktop was idle.
* **Run 35, Zink: wrong device.** KWin ran on
  "zink Vulkan 1.4(llvmpipe ...)", not on the M5. Forcing Zink also applies
  to KWin's software device (`/dev/udmabuf`), which then probably no longer
  counts as software and is the one KWin pairs with `card0`. The script now
  removes `/dev/udmabuf` for the Zink session.
* **Run 35: the VM crashed** during that session. Apple's VM process stopped
  with SIGTRAP while its four vCPU threads reported an error in the same
  millisecond. Our device had taken 39 blobs out of the host-visible region,
  but the guest had asked for only 32. When a guest process exits, the device
  removed all blobs of its context at once, although another process can
  still use them.

**The fix.** Blobs of a destroyed context stay mapped until the guest unmaps
or releases them. Each mapping is now an alias of the renderer's pages
(`mach_vm_remap`), so it outlives the renderer's own.

**Run 36, with both changes: it works.** KWin, plasmashell and the apps ran
on the M5 through Zink, and KWin showed its frames on `card0` ("chose cpu
import"). Same boot steps and scenes as the baseline, 1920×1200, 4 vCPU:

| Real Plasma session | Zink on the M5 (run 36) | Software (run 35) |
|---|---|---|
| build (use-vbo=true) | 2,920 FPS | 208 FPS |
| texture | 2,886 FPS | 235 FPS |
| effect2d | 2,898 FPS | 135 FPS |
| desktop | 988 FPS | 25 FPS |
| glmark2 score | 2,422 | 149 |
| Display flushes during glmark2 | 53.8/s | 39.1/s |
| KWin CPU | 12% of one core | 66% of one core |

* The pictures read from `card0`'s framebuffer show the wallpaper, panel,
  Konsole and glmark2's cube. (Their banding is the tool's 4 bits per
  channel.)
* No crash. 19 contexts were created and destroyed, 188 blobs were mapped and
  188 unmapped, all at the guest's request, and the guest powered off
  normally. That supports the diagnosis of run 35's crash, but it is one
  run, with a different device choice than run 35.
* hvctl's memory peaked at 1,870 MB, far above the 408 MB of the nested test,
  and was still 1,332 MB seconds before the VM stopped. Whether it grows
  over a longer session is not measured.
* The Zink session lasted under two minutes. Runs 37 and 38 are longer.

### Runs 37 and 38: 12 minutes of use

`SOAK=720 plasma-session-test.sh zink`: every 22 to 29 s, open Konsole,
Dolphin and KWrite, run glmark2 for 10 s, close the apps. Every third round
kills them with SIGKILL.

**Run 38** (screen kept on), 31 rounds, 10 of them with SIGKILL:

* No crash of the VM, hvctl, KWin or plasmashell; no core dump and no GPU
  error in the guest's kernel log. The guest powered off normally.
* 53 to 59 display flushes per second during glmark2 in most rounds (lowest
  40, in round 1). glmark2's desktop scene ran at 1,014 to 1,200 FPS in most
  rounds, with single dips to 681 and 869 early on. The last rounds were as
  fast as the first.
* hvctl's memory did not grow over the 12 minutes: 1.8 to 1.98 GB (peak
  1,976 MB), plus up to 0.37 GB listed as compressed. Nearly all of it is
  there once the desktop is up. KWin stayed at 137 to 144 MB and plasmashell
  shrank from 244 to 228 MB.
* 1,050 blobs mapped and 1,050 unmapped, 51 contexts created and destroyed,
  1,562,199 fences signalled.
* The picture read from `card0` after the test shows an intact desktop.

**Run 37** also survived its 31 rounds, but from about round 10 the screen
was probably locked and off: nobody moves the mouse in this test, `card0`
had no framebuffer at the end, and glmark2 became faster. So it only tests
the display for about 4 minutes. hvctl's memory jumped once at that moment,
from about 2.0 to 2.6 GB, and did not come back down until the guest shut
down. The lock screen is the likely cause; it was not tested on its own.

**Open: where the memory goes.** In run 37, `footprint` listed 1.5 of 1.9 GB
as IOAccelerator (Metal) memory in about 6,800 regions. All blobs of run 36
together were 0.76 GB. 1.3 GB was still held seconds before the VM stopped
(run 38). The user of a 16 GB Mac pays this on top of the VM's own memory.

## Stage 6: a setting for each VM

`DeviceOptions.gpuAcceleration` in config.json, false by default and in files
from before it existed.

* **Host libraries.** `scripts/bundle-gpu.sh` copies virglrenderer, libepoxy,
  the Vulkan loader, KosmicKrisp and SPIRV-Tools into the app and points them
  at each other, so nothing comes from the build folder or Homebrew.
  `GPUHostFiles` finds them, for hvctl too when it sits next to the app. An
  ad-hoc signed program with the hardened runtime loads them on macOS 27.3
  with only the virtualization entitlement, so no exception to library
  validation is needed.
* **No silent fallback.** Without the libraries, or with the GPU already in use
  by another VM, the VM does not start and the error says why.
* **One renderer per process.** virglrenderer can be initialised only once.
  `VirglRenderer` is now one VM's turn with it: when the machine stops, all it
  left in the renderer is released, and the next VM (or the same one again)
  takes over.
* **The guest** (`scripts/guest/gpu-setup.sh`, shared read-only over virtiofs):
  a boot service finds a virtio-gpu that has no outputs and negotiated
  CONTEXT_INIT, and a systemd environment generator points the user's session
  at it.

### Verified on the M5 (2026-12-22)

A new disposable VM: Fedora 45 KDE copied from the live image to a virtual
disk with ext4, booted through EFI, SELinux enforcing, 4 vCPUs, 4 GiB, run by
`hvctl run`.

| Step | Result |
|---|---|
| GPU on, guest not set up | Desktop works in software (llvmpipe) as before |
| One setup command, restart in the guest | KWin and plasmashell run on "zink Vulkan 1.4(Virtio-GPU Venus (Apple M5))"; no failed units, no crashes |
| glmark2-es2, full screen | 2,437 and 2,479 |
| Restart in the guest while glmark2 runs | Comes back on the GPU |
| Power off | hvctl exits normally; 283 blobs mapped and unmapped |
| GPU off, same guest | Back to llvmpipe by itself, no failed units; glmark2 189 |
| Same VM started again in one process | Starts. hvctl's memory had dropped from 1,045 to 320 MB after the first run |

In the **app** (`-startVM`), the same guest also ran Plasma on the GPU without
crashes and powered off from inside. glmark2 scored 1,296 there against about 2,450 under hvctl, because the app
gave the guest a display of 3416×1754 instead of 1920×1200: hvctl scores
1,394 at that size.

**Day-to-day use** (`scripts/guest/desktop-feel-test.sh`, counting frames
flushed to the guest's display; a moving Konsole window, 1080p60 VP9 video,
and a long page scrolling):

| | hvctl, 1920×1200 | hvctl, 3416×1754 | app, 3416×1754 |
|---|---|---|---|
| Window move | 60.1/s, 0 late | 60.0/s, 0 late | 60.4/s, 0 late |
| mpv full screen | 59.8/s, 2 late | 59.8/s, 3 late | 60.2/s, 1 late |
| Firefox video | 60.0/s, 1 late | 60.2/s, 0 late | 60.0/s, 3 late |
| Firefox scrolling | 60.0/s, 1 late | 60.1/s, 0 late | 60.2/s, 0 late |

"Late" is a gap over 25 ms in 10 to 12 s. KWin used 6 to 14% of one core.
Firefox used 0.6 to 0.9 of a core, so it draws mostly on the CPU. mpv dropped
3 to 8 frames in some runs. What the app's view then shows on the Mac's own
screen was not measured.

With Mesa's shader cache deleted before the boot (hvctl, 3416×1754), window
moves gave 60.2/s and Firefox scrolling 60.2, 60.0 and 59.7/s, with 0, 1 and 5
late frames. An earlier run gave 15.3/s for scrolling while the screen locker
was running; the script now marks such results as invalid.

### Not yet tested

* **Input, resizing and the Settings section in the app's window** by hand,
  and benchmark results from the second run in one process (the guest used the
  GPU, but the Mac slept during the run).
* **An installation made by Fedora's own installer**, or an existing one with
  the user's own settings.
* **The cost of the copy to the framework's display (card0).** Frames are copied through the CPU, about 0.15 ms per
  1920×1200 frame (stage 3b).
* **Stability over hours, video, games, suspend, and the lock screen.** The
  longest test was 12 minutes. Custom
  border colours are an experimental option in KosmicKrisp.

### Ways forward

1. **Linear render targets in KosmicKrisp.** Make LINEAR colour attachments
   possible, with input attachments that do not use texture arrays for
   them. This is driver work in Mesa. A first experimental patch is described above
   (runs 18–33). With it, 0010, 0013 and 0014, a nested KWin composites
   on the GPU at 52 to 55 frames per second.
2. **Optimal images behind the LINEAR modifier.** Every user of these
   buffers is a Venus context in the same host process with the same
   driver. The host could therefore back LINEAR-modifier images with
   optimal tiling. That would break CPU access to such buffers
   (`gbm_bo_map`, mmap of the dma-buf). Untested idea.
3. **Transform feedback.** GL 3 / ES 3 needs `VK_EXT_transform_feedback`
   in KosmicKrisp, which is upstream Mesa work, not ours.
4. **Vulkan-only use** works now on either driver: compute and offscreen
   Vulkan programs (for example llama.cpp's Vulkan backend) run on the M5.
