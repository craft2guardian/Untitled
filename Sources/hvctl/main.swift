import Foundation
import HypervisorCore
import HypervisorMonitoring
import HypervisorVZ
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// hvctl — command-line control of HYPERVISOR virtual machines.
// The CLI and the app share the same registry, so VMs created here appear in
// the app and vice versa.

let usage = """
usage: hvctl <command> [options]

  info                         Host, architecture and backend support
  list                         List virtual machines
  create <name> [--cpus N] [--memory-gib N] [--disk-gib N] [--iso PATH]
                               Create a VM (defaults: Fedora KDE profile)
  inspect <path>               Identify an ISO, raw disk or kernel image
  extract-kernel <in> <out>    Turn a gzip or EFI-zboot (gzip/zstd) vmlinuz into an ARM64 Image
  run <name> [--timeout SECONDS]
                               Boot a VM headless; serial console on this terminal
  detach-media <name>          Stop attaching installation media (after install)
  gpu <name> on|off            Experimental 3D GPU for a stopped VM (GPU.md)
  boot-kernel --kernel PATH [--initrd PATH] [--cmdline STR] [--cpus N]
              [--memory-mib N] [--disk PATH] [--timeout SECONDS]
              [--probe-virtio rng,console,gpu|gpu-blob|gpu-venus|gpu-display] [--probe-capture PATH]
              [--gpu-snapshot PATH]
                               Boot an ARM64 kernel Image in a throwaway VM.
                               --timeout force-stops it after SECONDS.
                               --probe-virtio adds experimental custom VirtIO
                               devices (macOS 27) and prints what they saw;
                               --probe-capture saves what the guest wrote to
                               the console probe; --gpu-snapshot saves what
                               the gpu probe showed last, as PNG.
  boot-iso --iso PATH [--cpus N] [--memory-mib N] [--timeout SECONDS]
           [--probe-virtio LIST] [--probe-capture PATH] [--gpu-snapshot PATH]
                               EFI-boot an ISO (read-only) in a throwaway VM
                               with no disk, e.g. a live desktop image.

Console: when attached to a terminal, input is raw. Press Ctrl-] to detach
(a graceful stop is requested; press Ctrl-] again to force stop).
"""

struct Arguments {
    var positional: [String] = []
    var options: [String: String] = [:]

    init(_ args: ArraySlice<String>) throws {
        var it = args.makeIterator()
        while let arg = it.next() {
            if arg.hasPrefix("--") {
                guard let value = it.next() else { throw CLIError("Missing value for \(arg)") }
                options[String(arg.dropFirst(2))] = value
            } else {
                positional.append(arg)
            }
        }
    }

    func int(_ key: String) throws -> Int? {
        guard let s = options[key] else { return nil }
        guard let v = Int(s), v > 0 else { throw CLIError("--\(key) needs a positive integer") }
        return v
    }
}

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

func printErr(_ s: String, terminator: String = "\n") { FileHandle.standardError.write(Data((s + terminator).utf8)) }

@MainActor
func makeManager() throws -> VMManager {
    let manager = VMManager(registry: VMRegistry(rootURL: try VMRegistry.defaultRootURL()),
                            factory: StandardBackendFactory())
    try manager.reload()
    return manager
}

@MainActor
func findBundle(_ manager: VMManager, _ name: String) throws -> VMBundle {
    guard let b = manager.bundles.first(where: { $0.configuration.name == name }) else {
        throw CLIError("No VM named '\(name)'. Run `hvctl list`.")
    }
    return b
}

// MARK: Commands

@MainActor
func cmdInfo() {
    let info = SystemInformation.current()
    print("Host model:      \(info.machineModel)")
    print("CPU:             \(info.cpuBrand) (\(info.activeProcessorCount) cores)")
    print("Architecture:    \(info.architecture)\(SystemInformation.isTranslated ? " (Rosetta — virtualisation unavailable)" : "")")
    print("Memory:          \(ByteSize.format(info.physicalMemoryBytes))")
    print("OS:              \(info.operatingSystem)")
    if let m = HostMetrics.sampleMemory() {
        print("Memory pressure: \(m.pressure.rawValue), used \(ByteSize.format(m.usedBytes)), swap \(ByteSize.format(m.swapUsedBytes))")
    }
    let factory = StandardBackendFactory()
    for kind in BackendKind.allCases {
        switch factory.availability(of: kind) {
        case .success:
            print("\(kind.displayName): available")
            do {
                let l = factory.limits(for: kind)
                print("  vCPUs \(l.minimumCPUCount)…\(l.maximumCPUCount), memory \(ByteSize.format(l.minimumMemoryBytes))…\(ByteSize.format(l.maximumMemoryBytes))")
            }
        case let .failure(e):
            print(e.localizedDescription)
        }
    }
    if let root = try? VMRegistry.defaultRootURL() { print("VM library:      \(root.path)") }
}

@MainActor
func cmdList() throws {
    let manager = try makeManager()
    if manager.bundles.isEmpty { print("No virtual machines. Create one with `hvctl create`.") }
    for b in manager.bundles {
        let c = b.configuration
        var line = "\(c.name)  [\(c.guestOS.displayName), \(c.architecture.rawValue)]  \(c.cpuCount) vCPU, \(ByteSize.format(c.memoryBytes))"
        if let disk = c.primaryDisk, let u = try? DiskImageManager.usage(at: b.context.diskURL(disk)) {
            line += ", disk \(ByteSize.format(u.capacityBytes)) (\(ByteSize.format(u.allocatedBytes)) used)"
        }
        if let m = c.installMedia { line += m.attached ? ", media attached" : ", media detached" }
        print(line)
    }
    for f in manager.loadFailures { printErr("warning: \(f)") }
}

@MainActor
func cmdCreate(_ args: Arguments) throws {
    guard let name = args.positional.first else { throw CLIError("create needs a name") }
    let manager = try makeManager()
    var config = VMConfiguration.fedoraKDE(name: name, installMediaPath: args.options["iso"])
    if let cpus = try args.int("cpus") { config.cpuCount = cpus }
    if let mem = try args.int("memory-gib") { config.memoryBytes = UInt64(mem) * ByteSize.gib }
    if let disk = try args.int("disk-gib") { config.disks[0].capacityBytes = UInt64(disk) * ByteSize.gib }

    if let iso = config.installMedia?.path {
        let a = BootImageInspector.assessInstallMedia(url: URL(fileURLWithPath: iso))
        a.messages.forEach { print("media: \($0)") }
        if !a.usable { throw CLIError("Installation media is not usable.") }
    }
    let report = VMConfigurationValidator.validate(config, limits: manager.limits(for: config.backend))
    report.warnings.forEach { printErr("warning: \($0.message)") }
    let bundle = try manager.create(config)
    print("Created \(bundle.url.path)")
}

func cmdInspect(_ args: Arguments) throws {
    guard let path = args.positional.first else { throw CLIError("inspect needs a path") }
    let url = URL(fileURLWithPath: path)
    print("Kind: \(try BootImageInspector.inspect(url: url))")
    let a = BootImageInspector.assessInstallMedia(url: url)
    a.messages.forEach { print($0) }
    print("Usable as installation media: \(a.usable ? "yes" : "no")")
}

/// Produce an uncompressed ARM64 `Image` for direct kernel boot.
func cmdExtractKernel(_ args: Arguments) throws {
    guard args.positional.count == 2 else { throw CLIError("extract-kernel needs <in> <out>") }
    let input = URL(fileURLWithPath: args.positional[0]), output = URL(fileURLWithPath: args.positional[1])
    guard !FileManager.default.fileExists(atPath: output.path) else { throw CLIError("\(output.path) exists; refusing to overwrite") }

    let compressed: Data
    let tool: String
    switch try BootImageInspector.inspect(url: input) {
    case .arm64KernelImage:
        throw CLIError("\(input.lastPathComponent) is already an uncompressed ARM64 Image; use it directly")
    case .gzip:
        compressed = try Data(contentsOf: input)
        tool = "gzip"
    case let .efiZBootKernel(compression):
        // Fedora 45 aarch64 kernels are zstd zboot images.
        guard compression == "gzip" || compression == "zstd" else {
            throw CLIError("zboot payload is \(compression)-compressed; only gzip and zstd are handled. Boot this kernel via EFI instead.")
        }
        let payload = try BootImageInspector.zbootPayload(url: input)
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        try handle.seek(toOffset: payload.offset)
        compressed = try handle.read(upToCount: Int(payload.size)) ?? Data()
        tool = compression
    default:
        throw CLIError("\(input.lastPathComponent) is not a compressed Linux kernel")
    }

    // gzip ships with macOS and Linux; zstd is a common install (brew install zstd).
    // Using the system tools avoids a decompression dependency.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [tool, "-dc"]
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    do { try process.run() } catch {
        throw CLIError("could not run \(tool): \(error.localizedDescription)")
    }
    let writer = Thread { stdin.fileHandleForWriting.write(compressed); try? stdin.fileHandleForWriting.close() }
    writer.start()
    let image = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    // gzip exits 2 for "trailing garbage ignored", which zboot padding can trigger.
    // env exits 127 when the tool is not installed.
    if process.terminationStatus == 127 {
        throw CLIError("\(tool) is not installed\(tool == "zstd" ? " (install it with `brew install zstd`)" : "")")
    }
    let acceptable: Set<Int32> = tool == "gzip" ? [0, 2] : [0]
    guard acceptable.contains(process.terminationStatus), !image.isEmpty else {
        throw CLIError("\(tool) failed with status \(process.terminationStatus)")
    }
    try image.write(to: output, options: .withoutOverwriting)
    let kind = try BootImageInspector.inspect(url: output)
    guard kind == .arm64KernelImage else { throw CLIError("decompressed data is \(kind), not an ARM64 Image") }
    print("Wrote \(output.path) (\(ByteSize.format(UInt64(image.count)))) — ARM64 Image")
}

@MainActor
func cmdDetach(_ args: Arguments) throws {
    guard let name = args.positional.first else { throw CLIError("detach-media needs a name") }
    let manager = try makeManager()
    try manager.detachInstallMedia(id: try findBundle(manager, name).id)
    print("Installation media detached; \(name) will boot from its disk.")
}

@MainActor
func cmdGPU(_ args: Arguments) throws {
    guard args.positional.count == 2, ["on", "off"].contains(args.positional[1]) else {
        throw CLIError("usage: hvctl gpu <name> on|off")
    }
    let manager = try makeManager()
    var config = try findBundle(manager, args.positional[0]).configuration
    config.devices.gpuAcceleration = args.positional[1] == "on"
    if config.devices.gpuAcceleration {
        if let reason = GPUHostFiles.unavailableReason { throw CLIError(reason) }
        VMConfigurationValidator.validate(config, limits: manager.limits(for: config.backend))
            .warnings.forEach { printErr("warning: \($0.message)") }
    }
    try manager.update(config)
    print("Experimental 3D GPU \(args.positional[1]) for \(config.name).")
    if config.devices.gpuAcceleration { print("Set up the guest once, in its terminal: \(GPUHostFiles.guestSetupCommand)") }
}

@MainActor
func cmdRun(_ args: Arguments) async throws -> Int32 {
    guard let name = args.positional.first else { throw CLIError("run needs a name") }
    let manager = try makeManager()
    let id = try findBundle(manager, name).id
    let status = try await runAttached(manager: manager, id: id, timeout: try args.int("timeout").map(TimeInterval.init))
    if manager.bundle(id: id)?.configuration.devices.gpuAcceleration == true {
        reportProbes(manager.session(for: id)?.backend, capturePath: nil, snapshotPath: nil)
    }
    return status
}

@MainActor
func cmdBootKernel(_ args: Arguments) async throws -> Int32 {
    guard let kernel = args.options["kernel"] else { throw CLIError("boot-kernel needs --kernel") }
    let abs = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
    // Throwaway VM in a temporary registry: nothing touches the user's library.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hvctl-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let probes = try args.options["probe-virtio"].map(ExperimentalVirtioDevice.parseList) ?? []
    let timeout = try args.int("timeout").map(TimeInterval.init)
    let manager = VMManager(registry: VMRegistry(rootURL: root),
                            factory: StandardBackendFactory(experimentalDevices: probes))

    var config = VMConfiguration(
        name: "kernel-test",
        guestOS: .genericLinux,
        cpuCount: try args.int("cpus") ?? 2,
        memoryBytes: UInt64(try args.int("memory-mib") ?? 1024) * ByteSize.mib,
        boot: .linuxKernel(kernelPath: abs(kernel),
                           initialRamdiskPath: args.options["initrd"].map(abs),
                           commandLine: args.options["cmdline"] ?? "console=hvc0"),
        disks: [],
        network: NetworkConfiguration(mode: .nat, macAddress: MACAddress.randomLocallyAdministered()),
        devices: DeviceOptions(serialConsole: true, entropy: true, memoryBalloon: false, audioOutput: false, clipboardSharing: false))
    let bundle = try manager.create(config)
    if let disk = args.options["disk"] {
        // Attach an existing image read-only, referenced by absolute path via a symlink in the bundle.
        let link = bundle.url.appendingPathComponent("external.img")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: abs(disk))
        config.disks = [DiskConfiguration(fileName: "external.img",
                                          capacityBytes: (try DiskImageManager.usage(at: link)).capacityBytes,
                                          readOnly: true)]
        try manager.update(config)
    }
    let status = try await runAttached(manager: manager, id: bundle.id, timeout: timeout)
    if !probes.isEmpty {
        reportProbes(manager.session(for: bundle.id)?.backend, capturePath: args.options["probe-capture"],
                     snapshotPath: args.options["gpu-snapshot"])
    }
    return status
}

@MainActor
func cmdBootISO(_ args: Arguments) async throws -> Int32 {
    guard let iso = args.options["iso"] else { throw CLIError("boot-iso needs --iso") }
    let isoPath = URL(fileURLWithPath: iso).standardizedFileURL.path
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hvctl-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let probes = try args.options["probe-virtio"].map(ExperimentalVirtioDevice.parseList) ?? []
    let timeout = try args.int("timeout").map(TimeInterval.init)
    let manager = VMManager(registry: VMRegistry(rootURL: root),
                            factory: StandardBackendFactory(experimentalDevices: probes))
    let config = VMConfiguration(
        name: "iso-test",
        guestOS: .genericLinux,
        cpuCount: try args.int("cpus") ?? 4,
        memoryBytes: UInt64(try args.int("memory-mib") ?? 4096) * ByteSize.mib,
        boot: .efi,
        disks: [],
        installMedia: InstallMediaConfiguration(path: isoPath, attached: true),
        network: NetworkConfiguration(mode: .nat, macAddress: MACAddress.randomLocallyAdministered()),
        devices: DeviceOptions(serialConsole: true, entropy: true, memoryBalloon: false, audioOutput: false, clipboardSharing: false))
    let bundle = try manager.create(config)
    let status = try await runAttached(manager: manager, id: bundle.id, timeout: timeout)
    if !probes.isEmpty {
        reportProbes(manager.session(for: bundle.id)?.backend, capturePath: args.options["probe-capture"],
                     snapshotPath: args.options["gpu-snapshot"])
    }
    return status
}

@MainActor
func reportProbes(_ backend: VMBackend?, capturePath: String?, snapshotPath: String?) {
    #if canImport(Virtualization)
    guard let logs = (backend as? VZBackend)?.probeLogs, !logs.isEmpty else {
        printErr("[hvctl] no probe devices were created")
        return
    }
    for log in logs {
        printErr(log.report(), terminator: "")
        if log.device == .console, let path = capturePath {
            do {
                try log.capturedData.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
                printErr("  captured guest output saved to \(path)")
            } catch {
                printErr("  could not save captured output: \(error.localizedDescription)")
            }
        }
        if log.device == .gpuDisplay, let path = snapshotPath {
            guard let frame = (backend as? VZBackend)?.experimentalGPUFrame() else {
                printErr("  no snapshot: the guest never set a scanout")
                continue
            }
            do {
                try FrameImage.writePNG(frame, to: URL(fileURLWithPath: path))
                printErr("  scanout \(frame.width)x\(frame.height) \(frame.format) saved to \(path)")
            } catch {
                printErr("  could not save snapshot: \(error.localizedDescription)")
            }
        }
    }
    #endif
}

// MARK: Attached console

@MainActor
func runAttached(manager: VMManager, id: UUID, timeout: TimeInterval? = nil) async throws -> Int32 {
    let begin = Date()
    try await manager.perform(.start, on: id)
    guard let session = manager.session(for: id) else { return 1 }
    printErr("[hvctl] started in \(String(format: "%.3f", Date().timeIntervalSince(begin))) s; Ctrl-] to detach")
    if let timeout {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            guard manager.state(of: id).isActive else { return }
            printErr("\r\n[hvctl] timeout after \(Int(timeout)) s: forcing stop\r")
            do { try await manager.perform(.forceStop, on: id) } catch { printErr("[hvctl] \(error.localizedDescription)\r") }
        }
    }

    let terminal = RawTerminal()
    defer { terminal.restore() }

    final class Counter { var value = 0 }
    let escapes = Counter()
    FileHandle.standardInput.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else { handle.readabilityHandler = nil; return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if terminal.isRaw, data.contains(0x1D) { // Ctrl-]
                    escapes.value += 1
                    let op: VMOperation = escapes.value == 1 && manager.state(of: id) == .running ? .requestStop : .forceStop
                    printErr("\r\n[hvctl] \(op == .requestStop ? "requesting guest shutdown (Ctrl-] again to force)" : "forcing stop")\r")
                    Task { @MainActor in
                        do { try await manager.perform(op, on: id) } catch { printErr("[hvctl] \(error.localizedDescription)\r") }
                    }
                } else {
                    session.backend.sendConsoleInput(data)
                }
            }
        }
    }
    defer { FileHandle.standardInput.readabilityHandler = nil }

    for await event in session.subscribe() {
        switch event {
        case let .consoleOutput(data):
            FileHandle.standardOutput.write(data)
        case .guestStopped:
            printErr("\r\n[hvctl] guest powered off\r")
            return 0
        case let .stoppedWithError(message):
            printErr("\r\n[hvctl] stopped with error: \(message)\r")
            return 2
        case let .stateChanged(state):
            if state == .stopped { printErr("\r\n[hvctl] stopped\r"); return 0 }
        case let .networkDisconnected(message):
            printErr("\r\n[hvctl] network disconnected: \(message)\r")
        }
    }
    return 0
}

/// Puts the controlling terminal into raw mode so keystrokes go straight to the guest.
final class RawTerminal {
    private var original = termios()
    let isRaw: Bool

    init() {
        guard isatty(STDIN_FILENO) != 0, tcgetattr(STDIN_FILENO, &original) == 0 else { isRaw = false; return }
        var raw = original
        cfmakeraw(&raw)
        isRaw = tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0
    }

    func restore() {
        if isRaw { tcsetattr(STDIN_FILENO, TCSANOW, &original) }
    }
}

// MARK: Entry point

let argv = CommandLine.arguments
guard argv.count >= 2 else { print(usage); exit(0) }

Task { @MainActor in
    var status: Int32 = 0
    do {
        let args = try Arguments(argv.dropFirst(2))
        switch argv[1] {
        case "info": cmdInfo()
        case "list": try cmdList()
        case "create": try cmdCreate(args)
        case "inspect": try cmdInspect(args)
        case "extract-kernel": try cmdExtractKernel(args)
        case "detach-media": try cmdDetach(args)
        case "gpu": try cmdGPU(args)
        case "run": status = try await cmdRun(args)
        case "boot-kernel": status = try await cmdBootKernel(args)
        case "boot-iso": status = try await cmdBootISO(args)
        case "help", "-h", "--help": print(usage)
        default: printErr("unknown command '\(argv[1])'\n"); print(usage); status = 64
        }
    } catch {
        printErr("error: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))")
        status = 1
    }
    exit(status)
}
// Keep the real main thread serving the main queue. dispatchMain() would
// park the main thread and drain the main queue on a worker thread, which
// breaks main-actor isolation checks (MainActor.assumeIsolated traps).
// Virtualization.framework drives the VM on the main queue, so this matters.
// A far-future timer keeps the run loop from returning (and spinning) when it
// has no other sources; the process ends via exit() in the task above.
RunLoop.main.add(Timer(timeInterval: 1e9, repeats: true) { _ in }, forMode: .default)
while true { RunLoop.main.run() }
