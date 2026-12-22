#if os(macOS)
import SwiftUI
import HypervisorCore
import HypervisorVZ

enum SidebarItem: Hashable {
    case dashboard
    case vm(UUID)
}

/// Application-wide UI state. Owns the VM manager.
@MainActor
@Observable
final class AppState {
    let manager: VMManager
    var selection: SidebarItem? = .dashboard
    var showingCreateSheet = false
    var errorMessage: String?
    var startupError: String?
    /// Shown in the window so an experimental launch is never mistaken for a normal one.
    let experimentalNotice: String?

    init() {
        let root = (try? VMRegistry.defaultRootURL()) ?? FileManager.default.temporaryDirectory
        let factory = Self.makeFactory()
        manager = VMManager(registry: VMRegistry(rootURL: root), factory: factory)
        if let names = factory.experimentalVMNames, !factory.experimentalDevices.isEmpty {
            let devices = factory.experimentalDevices.map(\.rawValue).sorted().joined(separator: ", ")
            experimentalNotice = "Experimental \(devices) for “\(names.sorted().joined(separator: ", "))”"
        } else {
            experimentalNotice = nil
        }
        do { try manager.reload() } catch { startupError = error.localizedDescription }
        // -startVM NAME: select and start this VM as the app opens.
        if let name = UserDefaults.standard.string(forKey: "startVM") {
            if let bundle = manager.bundles.first(where: { $0.configuration.name == name }) {
                selection = .vm(bundle.id)
                perform(.start, on: bundle.id)
            } else {
                errorMessage = "No virtual machine is named “\(name)”."
            }
        }
    }

    /// Experimental devices for this launch only, never saved:
    ///   open HYPERVISOR.app --args -experimentalDevices gpu -experimentalVM "GPU Test"
    /// Both are needed: devices go only to the named VM.
    static func makeFactory() -> StandardBackendFactory {
        let defaults = UserDefaults.standard
        guard let list = defaults.string(forKey: "experimentalDevices"),
              let vm = defaults.string(forKey: "experimentalVM"), !vm.isEmpty,
              let devices = try? ExperimentalVirtioDevice.parseList(list), !devices.isEmpty else {
            return StandardBackendFactory()
        }
        return StandardBackendFactory(experimentalDevices: devices, experimentalVMNames: [vm])
    }

    var hasActiveVMs: Bool { manager.sessions.values.contains { $0.state.isActive } }

    /// Run a lifecycle operation, surfacing failures as an alert.
    func perform(_ op: VMOperation, on id: UUID) {
        Task {
            do { try await manager.perform(op, on: id) } catch { present(error) }
        }
    }

    func present(_ error: Error) {
        errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
#endif
