# Performance

## Status

**No measurements yet.** No guest has run on the target hardware. This file
records the method, so the first measurements are reproducible and comparable.

## What is measured today

| Metric | Source | Kind |
|---|---|---|
| Start latency (call → `running`) | `VMSession.lastStartDuration`, `hvctl` prints it | measured, host |
| Virtualization service footprint | `proc_pid_rusage` `ri_phys_footprint` of `com.apple.Virtualization.VirtualMachine` | measured, host |
| Virtualization service CPU | `ri_user_time + ri_system_time` delta (Mach ticks converted to ns) | measured, host |
| Host memory, pressure, swap | `host_statistics64`, `kern.memorystatus_vm_pressure_level`, `vm.swapusage` | measured, host |

The UI labels these as host-measured. Guest-internal figures are not shown
until there is a guest agent. They are never estimated.

## Benchmark method (planned)

Every result records: date, HYPERVISOR commit, macOS build, host model, power
source, Low Power Mode, guest kernel version, and the full `config.json` (vCPUs,
memory, disk caching and sync mode, devices). Results from different
configurations are never compared without listing the differences.

| Area | Guest-side tool | Notes |
|---|---|---|
| CPU single and multi-thread | `sysbench cpu`, `7z b` | Compare with the same tools on macOS natively |
| Compilation | Linux kernel `defconfig` build, timed | Sustained load, also logs thermals |
| Memory | `sysbench memory`, `tinymembench` / `lmbench lat_mem_rd` | Bandwidth and latency |
| Storage | `fio`: seq read/write 1 MiB QD32, rand 4 KiB QD1/QD32, fsync-heavy | Run for each `DiskCachingMode` × `DiskSynchronizationMode` |
| Network | `iperf3` guest ↔ host, `ping` RTT | NAT path |
| Boot | start latency; `systemd-analyze`; time to SDDM; time to Plasma desktop | Serial log timestamps where possible |
| Idle | Host CPU% and footprint of the VZ service, 10 min idle at the KDE desktop | Effects on vs. off |

Each test runs 5 times after one warm-up run. Report the median and the spread.

## Decisions awaiting data

* Disk `cachingMode` `.cached` vs `.automatic` vs `.uncached`, and `synchronizationMode` `.fsync` vs `.full`: throughput against durability.
* Memory balloon on vs off: effect on host footprint over time.
* 4 vs 6 vCPUs on an M5 with 16 GB: desktop responsiveness against host contention.
* Display resolution vs llvmpipe CPU cost in KDE Plasma.
* VZ vs the future Hypervisor.framework backend, on identical guests only.
