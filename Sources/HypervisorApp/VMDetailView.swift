#if os(macOS)
import SwiftUI
import HypervisorCore

struct VMDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case display = "Display", overview = "Overview", console = "Console", monitoring = "Monitoring", settings = "Settings"
        var id: String { rawValue }
    }

    @Environment(AppState.self) private var app
    let id: UUID
    @State private var tab: Tab = .display

    var body: some View {
        if let bundle = app.manager.bundle(id: id) {
            let session = app.manager.session(for: id)
            let state = session?.state ?? .stopped
            VStack(spacing: 0) {
                header(bundle, session: session, state: state)
                Divider()
                Group {
                    switch tab {
                    case .display: VMDisplayContainer(id: id, state: state)
                    case .overview: VMOverviewView(bundle: bundle, session: session)
                    case .console: VMConsoleView(session: session)
                    case .monitoring: PerformanceView(bundle: bundle, session: session)
                    case .settings: VMSettingsView(bundle: bundle, isActive: state.isActive)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(bundle.configuration.name)
            .navigationSubtitle(state.description)
        }
    }

    private func header(_ bundle: VMBundle, session: VMSession?, state: VMState) -> some View {
        HStack(spacing: 12) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            Spacer()
            if !state.isActive,
               FileManager.default.fileExists(atPath: bundle.context.url(for: .savedState).path) {
                Button { app.perform(.restoreState, on: id) } label: {
                    Label("Restore Saved State", systemImage: "clock.arrow.circlepath")
                }
            }
            LifecycleButtons(id: id, state: state)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .overlay(alignment: .bottomLeading) {
            if let error = session?.lastError {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(1).padding(.horizontal, 16).padding(.bottom, 1)
            }
        }
    }
}

/// Live framebuffer. The backend provides the view; the UI only hosts it.
struct VMDisplayContainer: View {
    @Environment(AppState.self) private var app
    let id: UUID
    let state: VMState

    var body: some View {
        if state.isActive, let provider = app.manager.session(for: id)?.backend as? VMDisplayProviding {
            VMDisplayView(provider: provider)
                .background(.black)
        } else {
            ContentUnavailableView {
                Label(state.isActive ? "No Display" : "Not Running", systemImage: "display")
            } description: {
                Text(state.isActive
                     ? "This backend has no graphical display."
                     : "Start the virtual machine to see its display. Click inside the display to give it keyboard focus.")
            } actions: {
                if !state.isActive { Button("Start") { app.perform(.start, on: id) }.buttonStyle(.borderedProminent) }
            }
        }
    }
}

struct VMDisplayView: NSViewRepresentable {
    let provider: VMDisplayProviding

    func makeNSView(context: Context) -> NSView { provider.makeDisplayView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct VMOverviewView: View {
    let bundle: VMBundle
    let session: VMSession?

    var body: some View {
        let c = bundle.configuration
        Form {
            Section("Machine") {
                LabeledContent("Operating system", value: c.guestOS.displayName)
                LabeledContent("Architecture", value: c.architecture.rawValue)
                LabeledContent("Backend", value: c.backend.displayName)
                LabeledContent("vCPUs", value: "\(c.cpuCount)")
                LabeledContent("Memory", value: ByteSize.format(c.memoryBytes))
                LabeledContent("Boot", value: bootDescription(c.boot))
                LabeledContent("Bundle") {
                    Button(bundle.url.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([bundle.url]) }
                        .buttonStyle(.link)
                }
            }
            StorageView(bundle: bundle)
            Section("Network") {
                LabeledContent("Mode", value: c.network.mode.displayName)
                if let mac = c.network.macAddress { LabeledContent("MAC address", value: mac).textSelection(.enabled) }
                Text("The guest gets its address from the host's NAT DHCP server (typically 192.168.64.0/24). Check `ip addr` in the guest.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let session {
                Section("Backend capabilities") {
                    let caps = session.backend.capabilities
                    LabeledContent("Graphics acceleration", value: caps.gpuAcceleration ? "Experimental 3D GPU attached" : "No (software rendering in guest)")
                    LabeledContent("Save/restore state", value: caps.saveRestoreState ? "Available" : "Unavailable for this configuration")
                    LabeledContent("Disk snapshots", value: caps.diskSnapshots ? "Available" : "Not supported")
                    ForEach(caps.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func bootDescription(_ boot: BootConfiguration) -> String {
        switch boot {
        case .efi: "UEFI"
        case let .linuxKernel(kernel, _, _): "Direct kernel (\(URL(fileURLWithPath: kernel).lastPathComponent))"
        }
    }
}

struct StorageView: View {
    let bundle: VMBundle

    var body: some View {
        Section("Storage") {
            ForEach(bundle.configuration.disks) { disk in
                let usage = try? DiskImageManager.usage(at: bundle.context.diskURL(disk))
                LabeledContent("VirtIO disk · \(disk.fileName)") {
                    if let usage {
                        Text("\(ByteSize.format(usage.capacityBytes)) capacity, \(ByteSize.format(usage.allocatedBytes)) used on host")
                    } else {
                        Text("Missing").foregroundStyle(.red)
                    }
                }
            }
            if let media = bundle.configuration.installMedia {
                LabeledContent("USB installation media") {
                    VStack(alignment: .trailing) {
                        Text(URL(fileURLWithPath: media.path).lastPathComponent)
                        Text(media.attached ? "Attached at boot" : "Detached").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct VMConsoleView: View {
    let session: VMSession?
    @State private var input = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(session?.consoleTail.isEmpty == false ? session!.consoleTail : "No serial output yet.\n\nLinux writes here when booted with console=hvc0 on its kernel command line.")
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: session?.consoleTail) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .background(Color(nsColor: .textBackgroundColor))
            Divider()
            HStack {
                TextField("Send a line to the serial console", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(send)
                Button("Send", action: send).disabled(session == nil)
            }
            .padding(10)
        }
    }

    private func send() {
        guard let session else { return }
        session.backend.sendConsoleInput(Data((input + "\n").utf8))
        input = ""
    }
}
#endif
