#if os(macOS)
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import HypervisorCore

/// Installation wizard: media → resources → review. Creates the bundle and
/// sparse disk, then optionally boots the installer.
struct CreateVMView: View {
    enum Step: Int { case media, resources, review }

    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .media
    @State private var config = VMConfiguration.fedoraKDE()
    @State private var mediaURL: URL?
    @State private var assessment: InstallMediaAssessment?
    @State private var showingImporter = false
    @State private var startAfterCreate = true
    @State private var expectedChecksum = ""
    @State private var checksumState: ChecksumState = .idle

    enum ChecksumState: Equatable { case idle, computing, match, mismatch(String), failed(String) }

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 20)
            Form {
                switch step {
                case .media: mediaStep
                case .resources: resourcesStep
                case .review: reviewStep
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if step != .media { Button("Back") { step = Step(rawValue: step.rawValue - 1)! } }
                if step == .review {
                    Button("Create") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!report.isValid)
                } else {
                    Button("Continue") { step = Step(rawValue: step.rawValue + 1)! }
                        .keyboardShortcut(.defaultAction)
                        .disabled(step == .media && !(assessment?.usable ?? false))
                }
            }
            .padding(16)
        }
        .frame(width: 620, height: 600)
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: [UTType(filenameExtension: "iso") ?? .diskImage, .diskImage, .data]) { result in
            if case let .success(url) = result { select(url) }
        }
    }

    private var title: String {
        switch step {
        case .media: "Installation Media"
        case .resources: "Resources"
        case .review: "Review"
        }
    }

    private var limits: HostLimits { app.manager.limits(for: config.backend) }
    private var report: ValidationReport { VMConfigurationValidator.validate(config, limits: limits) }

    // MARK: Step 1

    @ViewBuilder private var mediaStep: some View {
        Section {
            Text("HYPERVISOR does not ship Fedora. Download the **Fedora KDE Plasma Desktop** image for **ARM® aarch64** from the official site, then select it here.")
            Link("Open fedoraproject.org/kde/download", destination: URL(string: "https://fedoraproject.org/kde/download")!)
        }
        Section("Image") {
            HStack {
                Text(mediaURL?.lastPathComponent ?? "No image selected").foregroundStyle(mediaURL == nil ? .secondary : .primary)
                Spacer()
                Button("Choose…") { showingImporter = true }
            }
            if let assessment {
                ForEach(assessment.messages, id: \.self) { message in
                    Label(message, systemImage: assessment.usable ? "checkmark.circle" : "xmark.octagon")
                        .foregroundStyle(assessment.usable ? Color.primary : Color.red)
                }
            }
        }
        if mediaURL != nil {
            Section {
                TextField("SHA-256 from Fedora's CHECKSUM file", text: $expectedChecksum)
                    .font(.system(.body, design: .monospaced))
                HStack {
                    Button("Verify") { verifyChecksum() }
                        .disabled(expectedChecksum.trimmingCharacters(in: .whitespaces).count != 64 || checksumState == .computing)
                    switch checksumState {
                    case .idle: EmptyView()
                    case .computing: ProgressView().controlSize(.small); Text("Hashing…").foregroundStyle(.secondary)
                    case .match: Label("Checksum matches", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                    case let .mismatch(actual): Label("Mismatch — got \(actual.prefix(16))…", systemImage: "xmark.seal.fill").foregroundStyle(.red)
                    case let .failed(message): Text(message).foregroundStyle(.red)
                    }
                }
            } header: {
                Text("Verify download (recommended)")
            } footer: {
                Text("Also verify the CHECKSUM file's GPG signature with Fedora's published keys (see Documentation/TROUBLESHOOTING.md).")
            }
        }
    }

    private func select(_ url: URL) {
        mediaURL = url
        checksumState = .idle
        assessment = BootImageInspector.assessInstallMedia(url: url)
        config.installMedia = InstallMediaConfiguration(path: url.path)
    }

    private func verifyChecksum() {
        guard let url = mediaURL else { return }
        let expected = expectedChecksum.trimmingCharacters(in: .whitespaces).lowercased()
        checksumState = .computing
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                Result { try sha256(of: url) }
            }.value
            switch result {
            case let .success(actual): checksumState = actual == expected ? .match : .mismatch(actual)
            case let .failure(error): checksumState = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Step 2

    @ViewBuilder private var resourcesStep: some View {
        Section("Machine") {
            TextField("Name", text: $config.name)
            Picker("Operating system", selection: $config.guestOS) {
                ForEach(GuestOperatingSystem.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
        }
        ResourceEditor(config: $config, limits: limits, diskEditable: true)
        Section("Network") {
            Picker("Mode", selection: $config.network.mode) {
                ForEach(NetworkMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
        }
    }

    // MARK: Step 3

    @ViewBuilder private var reviewStep: some View {
        Section("Summary") {
            LabeledContent("Name", value: config.name)
            LabeledContent("Guest", value: "\(config.guestOS.displayName) · \(config.architecture.rawValue)")
            LabeledContent("CPU / Memory", value: "\(config.cpuCount) vCPUs · \(ByteSize.format(config.memoryBytes))")
            LabeledContent("Disk", value: "\(ByteSize.format(config.disks.first?.capacityBytes ?? 0)) sparse VirtIO")
            LabeledContent("Firmware", value: "UEFI")
            LabeledContent("Media", value: mediaURL?.lastPathComponent ?? "None")
            LabeledContent("Network", value: config.network.mode.displayName)
        }
        ValidationSection(report: report)
        Section {
            Toggle("Start the installer after creating", isOn: $startAfterCreate)
            Text("After installing, choose Settings › Detach installation media so the VM boots from its disk.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func create() {
        do {
            let bundle = try app.manager.create(config)
            app.selection = .vm(bundle.id)
            if startAfterCreate { app.perform(.start, on: bundle.id) }
            dismiss()
        } catch {
            app.present(error)
        }
    }
}

/// Streaming SHA-256 so multi-gigabyte images are never loaded into memory.
func sha256(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// CPU, memory and disk controls bounded by host and backend limits.
struct ResourceEditor: View {
    @Binding var config: VMConfiguration
    let limits: HostLimits
    let diskEditable: Bool

    var body: some View {
        Section("Resources") {
            Stepper(value: $config.cpuCount, in: max(1, limits.minimumCPUCount)...max(1, limits.effectiveMaximumCPUCount)) {
                LabeledContent("vCPUs", value: "\(config.cpuCount) of \(limits.hostCPUCount) host cores")
            }
            let maxGiB = max(1, Double(limits.effectiveMaximumMemoryBytes / ByteSize.gib))
            VStack(alignment: .leading) {
                LabeledContent("Memory", value: ByteSize.format(config.memoryBytes))
                Slider(value: Binding(get: { Double(config.memoryBytes / ByteSize.gib) },
                                      set: { config.memoryBytes = UInt64($0) * ByteSize.gib }),
                       in: 1...maxGiB, step: 1) {
                    EmptyView()
                } minimumValueLabel: { Text("1 GiB") } maximumValueLabel: { Text("\(Int(maxGiB)) GiB") }
            }
            if !config.disks.isEmpty {
                Stepper(value: Binding(get: { Int(config.disks[0].capacityBytes / ByteSize.gib) },
                                       set: { config.disks[0].capacityBytes = UInt64($0) * ByteSize.gib }),
                        in: 8...2048, step: 8) {
                    LabeledContent("Disk capacity", value: ByteSize.format(config.disks[0].capacityBytes))
                }
                .disabled(!diskEditable)
                Text(diskEditable
                     ? "The disk is sparse: it uses host storage only as the guest writes data."
                     : "Disks can grow but not shrink. Grow the partition inside the guest afterwards.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct ValidationSection: View {
    let report: ValidationReport

    var body: some View {
        if !report.issues.isEmpty {
            Section("Checks") {
                ForEach(report.issues, id: \.description) { issue in
                    Label(issue.message, systemImage: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(issue.severity == .error ? .red : .orange)
                }
            }
        }
    }
}
#endif
