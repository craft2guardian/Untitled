#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import HypervisorCore
import HypervisorVZ

struct VMSettingsView: View {
    @Environment(AppState.self) private var app
    let bundle: VMBundle
    let isActive: Bool

    @State private var draft: VMConfiguration
    @State private var showingMediaPicker = false
    @State private var confirmingTrash = false

    init(bundle: VMBundle, isActive: Bool) {
        self.bundle = bundle
        self.isActive = isActive
        _draft = State(initialValue: bundle.configuration)
    }

    private var limits: HostLimits { app.manager.limits(for: draft.backend) }
    private var report: ValidationReport { VMConfigurationValidator.validate(draft, limits: limits) }
    private var dirty: Bool { draft != bundle.configuration }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if isActive {
                    Label("Stop the virtual machine to change its settings.", systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                Group {
                    ResourceEditor(config: $draft, limits: limits, diskEditable: true)
                    displaySection
                    gpuSection
                    mediaSection
                    devicesSection
                    Section("Backend") {
                        Picker("Backend", selection: $draft.backend) {
                            ForEach(BackendKind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        if case let .failure(error) = app.manager.availability(of: draft.backend) {
                            Text(error.localizedDescription).font(.caption).foregroundStyle(.red)
                        }
                    }
                    ValidationSection(report: report)
                }
                .disabled(isActive)
                Section("Danger zone") {
                    Button("Move to Trash…", role: .destructive) { confirmingTrash = true }
                        .disabled(isActive)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Revert") { draft = bundle.configuration }.disabled(!dirty)
                Button("Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!dirty || !report.isValid || isActive)
            }
            .padding(12)
        }
        .fileImporter(isPresented: $showingMediaPicker, allowedContentTypes: [.diskImage, .data]) { result in
            if case let .success(url) = result {
                let assessment = BootImageInspector.assessInstallMedia(url: url)
                if assessment.usable {
                    draft.installMedia = InstallMediaConfiguration(path: url.path)
                } else {
                    app.errorMessage = assessment.messages.joined(separator: "\n")
                }
            }
        }
        .confirmationDialog("Move “\(bundle.configuration.name)” to the Trash?", isPresented: $confirmingTrash) {
            Button("Move to Trash", role: .destructive) {
                do {
                    try app.manager.moveToTrash(id: bundle.id)
                    app.selection = .dashboard
                } catch { app.present(error) }
            }
        } message: {
            Text("The VM bundle, including its disk image, is moved to the Trash. You can restore it from there until the Trash is emptied.")
        }
    }

    private var displaySection: some View {
        Section("Display") {
            Picker("Initial resolution", selection: Binding(
                get: { "\(draft.display.widthPixels)x\(draft.display.heightPixels)" },
                set: { value in
                    let parts = value.split(separator: "x").compactMap { Int($0) }
                    if parts.count == 2 { draft.display.widthPixels = parts[0]; draft.display.heightPixels = parts[1] }
                })) {
                ForEach(["1280x800", "1440x900", "1920x1080", "1920x1200", "2560x1600", "3024x1964"], id: \.self) {
                    Text($0.replacingOccurrences(of: "x", with: " × ")).tag($0)
                }
            }
            Toggle("Resize guest display with the window", isOn: $draft.display.automaticallyReconfigures)
        }
    }

    private var gpuSection: some View {
        Section("Experimental 3D GPU") {
            let unavailable = GPUHostFiles.unavailableReason
            Toggle("Run guest graphics on this Mac's GPU", isOn: $draft.devices.gpuAcceleration)
                .disabled(unavailable != nil && !draft.devices.gpuAcceleration)
            if let unavailable {
                Text(unavailable).font(.caption).foregroundStyle(.secondary)
            }
            Text("Off by default. OpenGL ES 2.0 and OpenGL 2.1 only. It can freeze or stop the VM, and its state cannot be saved.")
                .font(.caption).foregroundStyle(.secondary)
            if draft.devices.gpuAcceleration {
                LabeledContent("Set up Fedora once") {
                    Button("Copy command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(GPUHostFiles.guestSetupCommand, forType: .string)
                    }
                }
                Text(GPUHostFiles.guestSetupCommand)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Text("Start the VM with the GPU on, run this in its terminal, then restart the VM. Until then, and whenever the GPU is off, the desktop renders in software as before.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var mediaSection: some View {
        Section("Installation media") {
            if let media = draft.installMedia {
                LabeledContent("Image", value: URL(fileURLWithPath: media.path).lastPathComponent)
                Toggle("Attach at boot", isOn: Binding(get: { draft.installMedia?.attached ?? false },
                                                       set: { draft.installMedia?.attached = $0 }))
                Text("Turn this off after installing so Fedora boots from the virtual disk.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Remove media") { draft.installMedia = nil }
            } else {
                Button("Choose image…") { showingMediaPicker = true }
            }
        }
    }

    private var devicesSection: some View {
        Section("Devices") {
            Toggle("Serial console (hvc0)", isOn: $draft.devices.serialConsole)
            Toggle("Entropy source", isOn: $draft.devices.entropy)
            Toggle("Memory balloon", isOn: $draft.devices.memoryBalloon)
            Toggle("Audio output", isOn: $draft.devices.audioOutput)
            Toggle("Clipboard sharing (needs spice-vdagent in guest)", isOn: $draft.devices.clipboardSharing)
            Picker("Network", selection: $draft.network.mode) {
                ForEach(NetworkMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if !draft.disks.isEmpty {
                Picker("Disk caching", selection: $draft.disks[0].cachingMode) {
                    ForEach(DiskCachingMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                Picker("Disk flush", selection: $draft.disks[0].synchronizationMode) {
                    ForEach(DiskSynchronizationMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
        }
    }

    private func apply() {
        do { try app.manager.update(draft) } catch { app.present(error) }
    }
}
#endif
