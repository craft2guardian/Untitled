# Changelog

## [Unreleased]

### Verified
- First real boot on the target M5 (macOS 27.3): Fedora 45 aarch64 kernel to systemd in 5.6 s, VM start 0.13 s.

### Fixed
- `hvctl` crashed on start (`MainActor.assumeIsolated` trap): it parked the main thread with `dispatchMain()`. It now runs `RunLoop.main`.
- VZ callbacks no longer assume they arrive on the main thread.
- Scrambled console: the backend event stream had two consumers. `VMSession` is now the only one and fans out through `subscribe()` (with console replay); the VZ stream no longer drops events.

### Added
- `extract-kernel` handles zstd EFI zboot kernels (Fedora 45).
- GPU work, stage 1 (Documentation/GPU.md): experimental custom VirtIO devices on macOS 27's `VZCustomVirtioDevice` API. They are rng and console probes, enabled per run with `hvctl boot-kernel --probe-virtio rng,console` and never saved. Verified on the M5: a stock Fedora 45 kernel finds both, its log arrives through our console device, and our rng device fills its buffers.
- GPU work, stage 2a: our own virtio-gpu device model (2D, `VirtioGPU2D`, unit-tested with hostile inputs) on the custom-device API, plus `hvctl boot-kernel --probe-virtio gpu --gpu-snapshot PNG`. Verified on the M5: Fedora's `virtio_gpu` driver runs its 1920×1200 console on it with no error responses.
- GPU work, stage 2b: the experimental GPU is now render-only (`--probe-virtio gpu`, zero scanouts, next to the framework GPU). The display variant is kept as `gpu-display`, which `GPUFrameView` shows live in the app. Its input does not work: the framework's view forwards none without its own GPU. `hvctl boot-iso` boots an ISO in a throwaway diskless VM. The app takes experimental devices per launch for one named VM only (`-experimentalDevices gpu -experimentalVM NAME`).
- GPU work, stage 3a: `--probe-virtio gpu-blob` adds blob resources, a 256 MiB host-visible shared memory region (mapped with `mapMemory`) and bare 3D contexts to the render-only GPU. Verified on the M5: the stock guest driver maps host blobs, and data moves both ways through them, confirmed by matching checksums.
- GPU work, stage 3b: measured getting a frame from our render-only GPU to the framework's display in the guest at 1920×1200: the copy takes about 0.15 ms, and the display is paced at 60 Hz whatever the update size. Zero-copy import is refused by the guest kernel. Guest test scripts are in `scripts/guest/`.
- GPU work, stage 4a: `scripts/build-venus-deps.sh` builds MoltenVK, libepoxy and virglrenderer (krunkit fork, Venus only) into `build/third_party`. Verified on the M5: MoltenVK reports the Apple M5 with Vulkan 1.3, and virglrenderer starts Venus and creates a Venus context (`scripts/host/`).
- GPU work, stages 4b and 4c: `--probe-virtio gpu-venus` connects our virtio-gpu to virglrenderer (Venus), which is loaded at run time. It adds capsets, CONTEXT_INIT, SUBMIT_3D, fenced replies and renderer-backed host blobs. Verified on the M5: guest Vulkan (Mesa 26.3.2) finds "Virtio-GPU Venus (Apple M5)". A 64 MiB GPU fill reads back correctly in the guest (median 1.56 ms). The submit-to-fence round trip is 73 µs. The guest needs Mesa 26.3 or later (blob alignment).
- GPU work, stage 5 (blocked): OpenGL through Zink on Venus does not start in the guest. Zink needs `VK_KHR_external_memory_fd` for any DRM screen, and Venus cannot offer it on MoltenVK. Mesa falls back to llvmpipe; llvmpipe baselines are recorded in Documentation/GPU.md. Guest test: `scripts/guest/zink-gl-test.py`.
- GPU work, stage 5: `scripts/patches/virglrenderer-apple-external-memory.patch` (applied by `scripts/build-venus-deps.sh`) emulates fd and dma-buf external memory in the Venus renderer on macOS. Verified in the guest: Venus now offers `VK_KHR_external_memory_fd` and `VK_EXT_external_memory_dma_buf`, and an exported 4 MiB buffer maps as a dma-buf with the same bytes. Zink still does not start: it also needs robustness2 `nullDescriptor`, which MoltenVK 1.4.2 does not offer on the M5 (`scripts/host/vk-probe.c` now prints it). Guest test: `scripts/guest/zink-req-test.py`.
- GPU work, stage 5 on KosmicKrisp: `scripts/build-kosmickrisp.sh` builds Mesa's KosmicKrisp Vulkan driver, the Khronos loader and virglrenderer 1.3.0 with `scripts/patches/virglrenderer-1.3.0-macos` (the krunkit in-process Venus context ported to 1.3.0, plus the external-memory emulation). KosmicKrisp has `nullDescriptor` on the M5; 1.3.0 adds `VK_KHR_maintenance5` to Venus. Verified in the guest: Zink renders on the M5 ("zink Vulkan 1.4(Virtio-GPU Venus (Apple M5) (MESA_KOSMICKRISP))") and every pixel check matches a CPU reference. At 1920×1080 a heavy shader takes 3.2 ms per frame with readback against 117–122 ms on llvmpipe, and 20 blended layers take 0.44–0.77 ms against 38–39 ms. Only OpenGL ES 2.0 and OpenGL 2.1 are available: KosmicKrisp has no `VK_EXT_transform_feedback`. The KDE desktop on it is not tried yet. `zink-gl-test.py` falls back to ES 2.0 and checks the frames it times.
- GPU work, stage 5, KWin on Zink (OpenGL ES 2.0): `scripts/guest/kwin-zink-test.sh` runs a nested headless KWin 6.8.1 on Zink and on llvmpipe, with glmark2-es2-wayland as a client. `scripts/guest/zink-gbm-test.py` tests GBM allocation and dma-buf export and import on Zink. Two new virglrenderer patches are added. 0008 imports resources from other contexts through their Metal heap. 0009 emulates `VK_EXT_queue_family_foreign`, which Zink needs for dma-buf. Verified in the guest: KWin initialises ES 2.0 compositing on Zink and EGL dma-buf import works. glmark2 renders on Zink and passes `--validate` on every scene it can check. KWin still presents no frames: buffers rendered on Zink cannot be exported. The reason is that KosmicKrisp refuses LINEAR colour attachments, measured with `scripts/host/kk-linear-probe.c`. A third patch (0010, LINEAR-only `VK_EXT_image_drm_format_modifier`) is kept in `experimental/` and not applied. It cannot fix that, and one run with it ended with Virtualization.framework stopping the VM after 750,480 blob map cycles. A llvmpipe baseline for the nested KWin is in Documentation/GPU.md.
- GPU work, stage 5, experimental: `scripts/patches/mesa-26.3.2-kosmickrisp/0001-kosmickrisp-experimental-linear-render-targets.diff` adds a `linear_render_target` experimental flag to KosmicKrisp. The build script does not apply it. With the flag set, `kk-linear-probe` shows LINEAR colour attachments supported. In the guest, glmark2's buffers now import into KWin. Zink's dma-buf export still fails, and KWin presents no frames. In two runs the guest stalled at glmark2's timed fullscreen run while the host had no work queued. Details are in Documentation/GPU.md (runs 18 and 19).
- GPU work, stage 5, runs 20–26 (Documentation/GPU.md): the second version of the KosmicKrisp diff keeps linear images 2D, so LINEAR colour attachments with input-attachment usage work (`scripts/host/kk-linear-render.c` passes on the M5). Zink's dma-buf export now works, and `zink-gbm-test.py` passes every check. Two new virglrenderer patches: 0011 keeps exported memory alive until its blob resource is released, which fixes a KWin crash, and 0012 prints the in-process Venus context's log, which was dropped before. `HYPERVISOR_GPU_EXPERIMENTAL=1 scripts/build-kosmickrisp.sh` builds this experimental stack in separate folders. KWin still presents no frames: it cannot import client buffers with a 3,328-byte row pitch, because KosmicKrisp always uses its own (3,200).
- GPU work, stage 5, run 27: with the third version of the KosmicKrisp diff (a LINEAR image takes the requested row pitch) and virglrenderer `experimental/0013` (passes the guest's layout on), the nested KWin composites glmark2's frames rendered on the M5 for the first time: 105 frames in 180 s (0.6 per second). glmark2 stalls after its first scene, and Zink logs two failed memory allocations whose cause is not known yet. `kk-linear-render ROWPITCH` tests the requested pitch on the host.
- `hvctl boot-kernel --timeout SECONDS` force-stops the throwaway VM, for unattended runs.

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
