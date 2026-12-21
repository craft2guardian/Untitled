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

    init() {
        let root = (try? VMRegistry.defaultRootURL()) ?? FileManager.default.temporaryDirectory
        manager = VMManager(registry: VMRegistry(rootURL: root), factory: StandardBackendFactory())
        do { try manager.reload() } catch { startupError = error.localizedDescription }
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
