#if os(macOS)
import SwiftUI
import HypervisorCore

struct MainWindow: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            switch app.selection {
            case let .vm(id) where app.manager.bundle(id: id) != nil:
                VMDetailView(id: id).id(id)
            default:
                DashboardView()
            }
        }
        .navigationSubtitle(app.experimentalNotice ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { app.showingCreateSheet = true } label: { Label("New VM", systemImage: "plus") }
                    .help("Create a virtual machine")
            }
        }
        .sheet(isPresented: $app.showingCreateSheet) {
            CreateVMView().environment(app)
        }
        .alert("HYPERVISOR", isPresented: Binding(get: { app.errorMessage != nil },
                                                  set: { if !$0 { app.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.errorMessage ?? "")
        }
    }
}

struct Sidebar: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        List(selection: $app.selection) {
            Label("Dashboard", systemImage: "square.grid.2x2").tag(SidebarItem.dashboard)
            Section("Virtual Machines") {
                ForEach(app.manager.bundles) { bundle in
                    HStack {
                        Label(bundle.configuration.name, systemImage: "desktopcomputer")
                        Spacer()
                        StatusIndicator(state: app.manager.session(for: bundle.id)?.state ?? .stopped)
                    }
                    .tag(SidebarItem.vm(bundle.id))
                }
            }
            if !app.manager.loadFailures.isEmpty {
                Section("Unreadable") {
                    ForEach(app.manager.loadFailures, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

struct StatusIndicator: View {
    let state: VMState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(state.description)
            .accessibilityLabel(state.description)
    }

    private var color: Color {
        switch state {
        case .running: .green
        case .paused: .yellow
        case .error: .red
        case .stopped: .secondary.opacity(0.4)
        default: .orange
        }
    }
}
#endif
