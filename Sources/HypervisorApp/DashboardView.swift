#if os(macOS)
import SwiftUI
import HypervisorCore
import HypervisorMonitoring

struct DashboardView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error = app.startupError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                ResourceOverview()
                if app.manager.bundles.isEmpty {
                    ContentUnavailableView {
                        Label("No Virtual Machines", systemImage: "desktopcomputer")
                    } description: {
                        Text("Create a Fedora KDE Plasma (AArch64) machine to get started.")
                    } actions: {
                        Button("New Virtual Machine…") { app.showingCreateSheet = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16)], spacing: 16) {
                        ForEach(app.manager.bundles) { VMCard(bundle: $0) }
                    }
                }
            }
            .padding(24)
        }
        .navigationTitle("Dashboard")
    }
}

struct VMCard: View {
    @Environment(AppState.self) private var app
    let bundle: VMBundle

    var body: some View {
        let c = bundle.configuration
        let state = app.manager.session(for: bundle.id)?.state ?? .stopped
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text(c.name).font(.headline)
                    Text("\(c.guestOS.displayName) · \(c.architecture.rawValue)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                StatusIndicator(state: state)
                Text(state.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow { Text("CPU").foregroundStyle(.secondary); Text("\(c.cpuCount) vCPUs") }
                GridRow { Text("Memory").foregroundStyle(.secondary); Text(ByteSize.format(c.memoryBytes)) }
                GridRow { Text("Disk").foregroundStyle(.secondary); Text(diskSummary) }
                GridRow { Text("Backend").foregroundStyle(.secondary); Text(c.backend.displayName).lineLimit(1) }
            }
            .font(.callout)
            HStack {
                LifecycleButtons(id: bundle.id, state: state, compact: true)
                Spacer()
                Button("Open") { app.selection = .vm(bundle.id) }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }

    private var diskSummary: String {
        guard let disk = bundle.configuration.primaryDisk else { return "None" }
        guard let usage = try? DiskImageManager.usage(at: bundle.context.diskURL(disk)) else {
            return ByteSize.format(disk.capacityBytes) + " (missing)"
        }
        return "\(ByteSize.format(usage.capacityBytes)), \(ByteSize.format(usage.allocatedBytes)) on host"
    }
}

/// Host memory versus what running guests have been allotted.
struct ResourceOverview: View {
    @Environment(AppState.self) private var app
    @State private var sample: HostMemorySample?

    var body: some View {
        let info = SystemInformation.current()
        let allotted = app.manager.sessions.values
            .filter { $0.state.isActive }
            .reduce(UInt64(0)) { $0 + $1.bundle.configuration.memoryBytes }
        GroupBox {
            HStack(alignment: .top, spacing: 32) {
                metric("Host", "\(info.cpuBrand)\n\(info.activeProcessorCount) cores · \(ByteSize.format(info.physicalMemoryBytes))")
                metric("Memory pressure", sample.map { $0.pressure.rawValue.capitalized } ?? "—")
                metric("Host memory used", sample.map { ByteSize.format($0.usedBytes) } ?? "—")
                metric("Allotted to running guests", ByteSize.format(allotted))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("Guest allotments are maximums: guest RAM is consumed on the host only as the guest touches it.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Host Resources", systemImage: "memorychip")
        }
        .task {
            while !Task.isCancelled {
                sample = HostMetrics.sampleMemory()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }
    }
}

/// Start / pause / resume / stop controls, enabled from the lifecycle state
/// machine and backend capabilities.
struct LifecycleButtons: View {
    @Environment(AppState.self) private var app
    let id: UUID
    let state: VMState
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .stopped, .error:
                button(.start, "Start", "play.fill")
            case .running:
                button(.pause, "Pause", "pause.fill")
                button(.requestStop, "Shut Down", "power")
                if !compact { button(.restart, "Restart", "arrow.clockwise") }
            case .paused:
                button(.resume, "Resume", "play.fill")
                if !compact { button(.saveState, "Save State", "square.and.arrow.down") }
            default:
                ProgressView().controlSize(.small)
            }
            if state.isActive && !compact {
                button(.forceStop, "Force Stop", "stop.fill", role: .destructive)
            }
        }
    }

    private func button(_ op: VMOperation, _ title: String, _ symbol: String, role: ButtonRole? = nil) -> some View {
        Button(role: role) { app.perform(op, on: id) } label: { Label(title, systemImage: symbol) }
            .disabled(!VMLifecycle.canPerform(op, in: state))
            .help(title)
    }
}
#endif
