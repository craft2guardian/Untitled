#if os(macOS)
import SwiftUI
import HypervisorCore

@main
struct HypervisorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("HYPERVISOR") {
            MainWindow()
                .environment(appState)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear { appDelegate.appState = appState }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Virtual Machine…") { appState.showingCreateSheet = true }
                    .keyboardShortcut("n")
            }
        }

        Settings {
            AboutHostView().environment(appState).padding().frame(width: 460)
        }
    }
}

/// Keeps running guests from being killed silently when the app quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = appState, state.hasActiveVMs else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Virtual machines are still running"
        alert.informativeText = "Quitting will force them to stop, which can lose unsaved guest data. Shut the guests down first if you can."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Force Stop and Quit")
        alert.alertStyle = .warning
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.hasActiveVMs ?? false)
    }
}
#else
@main
struct HypervisorApp {
    static func main() {
        print("The HYPERVISOR app requires macOS. Use hvctl for portable functionality.")
    }
}
#endif
