import AppKit
import ServiceManagement

/// Registers SimLease.app to open at login via `SMAppService`. Only works from
/// the bundled app (`make app`); a bare `swift run` binary can't be registered.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status: SMAppService.Status = SMAppService.mainApp.status

    var isEnabled: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("SimLease: launch at login %@ failed: %@", enabled ? "register" : "unregister", "\(error)")
        }
        refresh()
        // The user turned it off under System Settings › Login Items; send them there to approve.
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
